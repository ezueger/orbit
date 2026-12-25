//! The side that is controlled: whom the device belongs to, and what opens it without a password.

use super::{keys, LOG_INTERVAL};
use base::pairing::{Auth, Device, Ending, Grant, GuestAccess, Rights, State, Via, NONCE_LEN};
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::{self, Config},
    log,
    sodiumoxide::{crypto::sign, randombytes::randombytes_into},
    ResultType,
};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    convert::TryInto,
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
    time::{Duration, Instant},
};

const GRANT_TIMEOUT: Duration = Duration::from_secs(120);

lazy_static::lazy_static! {
    static ref HOST: Mutex<Host> = Mutex::new(Host::load());
}

struct Host {
    state: State,
    /// The file does not hold the state yet.
    unsaved: bool,
    guest: GuestAccess,
    /// The connections opened with a grant.
    connections: HashMap<i32, Via>,
    /// Counts the endings, so that no grant from before one is taken after it.
    endings: u64,
}

struct Identity {
    id: String,
    pk: Vec<u8>,
    sk: sign::SecretKey,
}

impl Identity {
    fn get() -> ResultType<Self> {
        let (sk, pk) = Config::get_key_pair();
        Ok(Self {
            id: Config::get_id(),
            pk,
            sk: sign::SecretKey::from_slice(&sk).ok_or_else(|| anyhow!("Invalid device key"))?,
        })
    }

    fn device(&self) -> Device<'_> {
        Device {
            id: &self.id,
            pk: &self.pk,
        }
    }
}

fn host() -> MutexGuard<'static, Host> {
    HOST.lock().unwrap()
}

/// Has to come before the first connection: the preset password may be off.
pub fn start() {
    if is_preset_password_off() {
        turn_off_preset_password();
    }
}

pub fn is_preset_password_off() -> bool {
    host().state.preset_password_off()
}

/// Takes over what a copy that ran without installation knows. `config` is its config file.
pub fn import(config: &Path) -> ResultType<()> {
    let from = config.with_file_name(Host::file_name());
    let to = Host::path();
    if from.exists() && !to.exists() {
        std::fs::copy(from, to)?;
    }
    Ok(())
}

fn turn_off_preset_password() {
    let mut settings = config::HARD_SETTINGS.write().unwrap();
    settings.remove("password");
    settings.remove("salt");
}

impl Host {
    fn file_name() -> String {
        format!("{}_pairing.json", config::APP_NAME.read().unwrap())
    }

    fn path() -> PathBuf {
        Config::path(Self::file_name())
    }

    fn load() -> Self {
        let read = || -> ResultType<State> {
            match std::fs::read(Self::path()) {
                Ok(text) => Ok(serde_json::from_slice(&text)?),
                Err(error) if error.kind() == ErrorKind::NotFound => Ok(State::default()),
                Err(error) => Err(error.into()),
            }
        };
        Self {
            state: read().unwrap_or_else(|error| {
                log::error!("Failed to read the pairing of this device: {error}");
                State::unreadable()
            }),
            unsaved: false,
            guest: Default::default(),
            connections: Default::default(),
            endings: 0,
        }
    }

    /// What cannot be written now is tried again with every heartbeat.
    fn store(&mut self) {
        let write = || -> ResultType<()> {
            let path = Self::path();
            if let Some(directory) = path.parent() {
                std::fs::create_dir_all(directory)?;
            }
            let new = path.with_extension("new");
            let mut file = std::fs::File::create(&new)?;
            file.write_all(&serde_json::to_vec(&self.state)?)?;
            // Otherwise a power cut could leave an empty file under the new name.
            file.sync_all()?;
            drop(file);
            Ok(std::fs::rename(&new, &path)?)
        };
        let result = write();
        self.unsaved = result.is_err();
        if let Err(error) = result {
            hbb_common::throttled_log!(
                LOG_INTERVAL,
                error,
                "Failed to write the pairing of this device: {error}"
            );
        }
    }

    /// Changes the state and does what follows from it.
    fn change<T>(&mut self, change: impl FnOnce(&mut State) -> T) -> T {
        let before = self.state.clone();
        let result = change(&mut self.state);
        if self.state == before {
            return result;
        }
        self.store();
        if self.state.preset_password_off() {
            turn_off_preset_password();
        }
        let owner = |state: &State| state.owner().map(|owner| owner.reference.clone());
        if owner(&before) != owner(&self.state) || self.state.refuses_grants() {
            self.guest.withdraw();
        }
        result
    }

    fn end(&mut self, ending: Ending) {
        self.endings += 1;
        let over: Vec<_> = self
            .connections
            .iter()
            .filter(|(_, via)| ending == Ending::All || **via != Via::Support)
            .map(|(id, _)| *id)
            .collect();
        for id in &over {
            self.connections.remove(id);
        }
        if !over.is_empty() {
            log::info!("The access of the connections {over:?} is over");
            crate::hbbs_http::sync::disconnect(over);
        }
    }
}

/// Takes what the server signed about this device, whoever brings it.
pub fn apply(document: &str) -> ResultType<()> {
    let keys = keys();
    let identity = Identity::get()?;
    let mut host = host();
    let ending = host.change(|state| state.apply(&keys, document, identity.device()))?;
    if let Some(ending) = ending {
        host.end(ending);
    }
    Ok(())
}

/// Ends the pairing here, without asking the server.
pub fn release() {
    let mut host = host();
    if !host.state.can_release() {
        return;
    }
    log::info!("The pairing of this device was ended on the device");
    let ending = host.change(State::release);
    host.end(ending);
}

pub fn is_paired() -> bool {
    host().state.is_paired()
}

/// For the settings page.
pub fn status() -> Option<String> {
    if !super::enabled() {
        return None;
    }
    let host = host();
    let status = json!({
        "owner": host.state.owner().map(|owner| &owner.name),
        "can_release": host.state.can_release(),
        "refuses_grants": host.state.refuses_grants(),
    });
    Some(status.to_string())
}

/// The answer to the number a pairing starts with. `auth` says how the session began in which
/// it came.
pub fn sign_request(nonce: &[u8], auth: Auth) -> ResultType<String> {
    let nonce: &[u8; NONCE_LEN] = nonce
        .try_into()
        .map_err(|_| anyhow!("Invalid pairing request"))?;
    let identity = Identity::get()?;
    let uuid = crate::encode64(hbb_common::get_uuid());
    host().change(|state| state.sign_request(identity.device(), &uuid, nonce, auth, &identity.sk))
}

pub fn heartbeat() -> Option<Value> {
    if !super::enabled() {
        return None;
    }
    let release = |state: &State| -> ResultType<Option<String>> {
        let identity = Identity::get()?;
        state.sign_release(identity.device(), &identity.sk)
    };
    let mut host = host();
    if host.unsaved {
        host.store();
    }
    let mut pairing = json!({
        "seq": host.state.seq(),
        "own_password": Config::has_local_permanent_password(),
        "guest_seq": host.guest.seq(),
    });
    match release(&host.state) {
        Ok(Some(release)) => pairing["release"] = json!(release),
        Ok(None) => {}
        Err(error) => {
            hbb_common::throttled_log!(LOG_INTERVAL, error, "Failed to sign the release: {error}")
        }
    }
    Some(pairing)
}

pub fn handle_heartbeat(pairing: Option<Value>, guest: Option<Value>) {
    if !super::enabled() {
        return;
    }
    let take = |document: Option<Value>, apply: fn(&str) -> ResultType<()>| {
        let Some(document) = document else {
            return;
        };
        if let Err(error) = document
            .as_str()
            .ok_or_else(|| anyhow!("Not a text"))
            .and_then(apply)
        {
            hbb_common::throttled_log!(
                LOG_INTERVAL,
                warn,
                "Ignoring a document in the heartbeat: {error}"
            );
        }
    };
    // The guest access belongs to the owner the pairing names.
    take(pairing, apply);
    take(guest, apply_guest);
}

fn apply_guest(document: &str) -> ResultType<()> {
    let keys = keys();
    let identity = Identity::get()?;
    let mut host = host();
    if host.state.refuses_grants() {
        bail!("The pairing was ended on the device");
    }
    host.guest
        .apply(&keys, document, identity.device(), &identity.sk)
}

pub fn has_guest_access() -> bool {
    host().guest.password().is_some()
}

/// What the password for guests opens, if `matches` says that this is the one.
pub fn guest_rights(matches: impl FnOnce(&str) -> bool) -> Option<Rights> {
    let host = host();
    let (password, rights) = host.guest.password()?;
    matches(password).then_some(rights)
}

/// The random number of one connection. It is gone with its first use.
pub struct Challenge {
    nonce: [u8; NONCE_LEN],
    created: Instant,
    endings: u64,
}

/// Lives as long as a connection that was opened with a grant.
pub struct Access {
    connection: i32,
    pub grant: Grant,
}

impl Challenge {
    /// Only for an encrypted connection: on any other the grant could be meant for somebody in
    /// between.
    pub fn new(secured: bool) -> Option<Self> {
        if !secured || !super::enabled() {
            return None;
        }
        let mut nonce = [0; NONCE_LEN];
        randombytes_into(&mut nonce);
        Some(Self {
            nonce,
            created: Instant::now(),
            endings: host().endings,
        })
    }

    pub fn nonce(&self) -> &[u8] {
        &self.nonce
    }

    pub fn redeem(self, grant: &str, connection: i32) -> ResultType<Access> {
        if self.created.elapsed() > GRANT_TIMEOUT {
            bail!("Too late");
        }
        let identity = Identity::get()?;
        let grant = Grant::open(&keys(), grant, identity.device(), &self.nonce)?;
        let mut host = host();
        if host.state.refuses_grants() {
            bail!("The pairing was ended on the device");
        }
        if host.endings != self.endings && grant.via != Via::Support {
            bail!("The owner has changed meanwhile");
        }
        host.connections.insert(connection, grant.via);
        Ok(Access { connection, grant })
    }
}

impl Access {
    /// Whether this is why the connection is to be closed.
    pub fn is_over(&self) -> bool {
        !host().connections.contains_key(&self.connection)
    }
}

impl Drop for Access {
    fn drop(&mut self) {
        host().connections.remove(&self.connection);
    }
}
