//! What a device remembers about whom it belongs to.

use super::{display_name, document, to_base64, Device, ServerKeys, Via, NONCE_LEN};
use hbb_common::{bail, sodiumoxide::crypto::sign, ResultType};
use serde_derive::{Deserialize, Serialize};

/// How many requests since a release on the device may still be answered.
const MAX_REQUESTS: usize = 8;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Status {
    #[default]
    Unpaired,
    Paired,
    Released,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Owner {
    #[serde(rename = "ref")]
    pub reference: String,
    pub name: String,
    /// The team the owner shares the device with, for display.
    pub team: Option<String>,
}

/// How a session began. Only the server decides what that is good for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Auth {
    PermanentPassword,
    Grant,
    OneTimePassword,
    Approval,
    /// No session: somebody asks in the main window of the device itself.
    Local,
}

impl Auth {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::PermanentPassword => "permanent_password",
            Self::Grant => "grant",
            Self::OneTimePassword => "one_time_password",
            Self::Approval => "approval",
            Self::Local => "local",
        }
    }
}

/// Which sessions opened with a grant are over after a change.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ending {
    /// The owner no longer shares the device.
    Team,
    OwnerAndTeam,
    All,
}

impl Ending {
    pub fn includes(self, via: Via) -> bool {
        match via {
            Via::Team => true,
            Via::Owner => self != Self::Team,
            Via::Support => self == Self::All,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct State {
    /// The highest running number seen.
    seq: u64,
    status: Status,
    owner: Option<Owner>,
    /// What the owner calls this device, for display.
    name: Option<String>,
    /// The password this build came with is off. Nothing turns it on again.
    preset_password_off: bool,
    /// The last document named another key: the server knows this id with an earlier or another
    /// configuration.
    foreign_key: bool,
    /// Released on the device itself: no grant counts until the device is paired again.
    refuses_grants: bool,
    /// The server has not confirmed that release yet.
    release_open: bool,
    /// Pairing requests signed since that release.
    requests: Vec<String>,
}

#[derive(Deserialize)]
struct Pairing {
    id: String,
    pk: String,
    seq: u64,
    state: PairingState,
    owner: Option<Owner>,
    name: Option<String>,
    req: Option<String>,
}

#[derive(Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum PairingState {
    Paired,
    Released,
    ReleasedAtDevice,
}

#[derive(Serialize)]
struct Request<'a> {
    id: &'a str,
    uuid: &'a str,
    nonce: String,
    auth: Auth,
    seq: u64,
}

#[derive(Serialize)]
struct Release<'a> {
    id: &'a str,
    seq: u64,
}

impl State {
    /// For a file that is there but cannot be read: the server tells the rest again.
    pub fn unreadable() -> Self {
        Self {
            preset_password_off: true,
            ..Default::default()
        }
    }

    pub fn seq(&self) -> u64 {
        self.seq
    }

    pub fn owner(&self) -> Option<&Owner> {
        self.owner.as_ref()
    }

    pub fn name(&self) -> Option<&str> {
        self.name.as_deref()
    }

    pub fn is_paired(&self) -> bool {
        self.status == Status::Paired
    }

    pub fn preset_password_off(&self) -> bool {
        self.preset_password_off
    }

    pub fn refuses_grants(&self) -> bool {
        self.refuses_grants
    }

    /// Whether there is anything on the device that a release would end.
    pub fn can_release(&self) -> bool {
        !self.refuses_grants && (self.is_paired() || self.foreign_key)
    }

    /// Takes a `pairing1` document. One that is not newer than what is known changes nothing.
    pub fn apply(
        &mut self,
        keys: &ServerKeys,
        line: &str,
        device: Device,
    ) -> ResultType<Option<Ending>> {
        let pairing: Pairing = keys.open("pairing1", line)?;
        device.check_id(&pairing.id)?;
        if pairing.seq <= self.seq {
            return Ok(None);
        }
        let own_key = device.has_key(&pairing.pk)?;
        // Before the name is cleaned: nothing may be left of it.
        let is_shared = matches!(&pairing.owner, Some(owner) if owner.team.is_some());
        let owner = match (pairing.state, pairing.owner) {
            (PairingState::Paired, Some(owner)) => Some(Owner {
                name: display_name(&owner.name),
                team: owner
                    .team
                    .map(|team| display_name(&team))
                    .filter(|team| !team.is_empty()),
                ..owner
            }),
            (PairingState::Paired, None) => bail!("Paired without an owner"),
            _ => None,
        };

        self.seq = pairing.seq;
        self.preset_password_off = true;
        self.foreign_key = !own_key;
        let released = pairing.state != PairingState::Paired;
        if self.foreign_key {
            return Ok(released.then_some(Ending::OwnerAndTeam));
        }
        if self.refuses_grants {
            let answers = |req: String| self.requests.contains(&req);
            if !pairing.req.map_or(false, answers) {
                self.release_open = pairing.state != PairingState::ReleasedAtDevice;
                return Ok(None);
            }
        }

        // A device that does not know its owner may still have let them in with a grant.
        let is_over = self.owner.as_ref().map_or(released, |former| {
            owner.as_ref().map(|owner| &owner.reference) != Some(&former.reference)
        });
        self.status = match pairing.state {
            PairingState::Paired => Status::Paired,
            _ => Status::Released,
        };
        self.name = pairing
            .name
            .map(|name| display_name(&name))
            .filter(|name| owner.is_some() && !name.is_empty());
        self.owner = owner;
        // Also when this device no longer knew about its release.
        self.refuses_grants = pairing.state == PairingState::ReleasedAtDevice;
        self.release_open = false;
        self.requests.clear();
        Ok(if self.refuses_grants {
            Some(Ending::All)
        } else if is_over {
            Some(Ending::OwnerAndTeam)
        } else {
            (!is_shared).then_some(Ending::Team)
        })
    }

    /// Ends the pairing on the device itself, whatever the server says until the next one.
    pub fn release(&mut self) -> Ending {
        self.status = Status::Released;
        self.owner = None;
        self.name = None;
        self.refuses_grants = true;
        self.release_open = true;
        self.requests.clear();
        Ending::All
    }

    /// The answer to the number a pairing starts with: `pairreq1`.
    pub fn sign_request(
        &mut self,
        device: Device,
        uuid: &str,
        nonce: &[u8; NONCE_LEN],
        auth: Auth,
        key: &sign::SecretKey,
    ) -> ResultType<String> {
        let nonce = to_base64(nonce);
        let request = document::sign_as_device(
            "pairreq1",
            &Request {
                id: device.id,
                uuid,
                nonce: nonce.clone(),
                auth,
                seq: self.seq,
            },
            key,
        )?;
        if self.refuses_grants && matches!(auth, Auth::PermanentPassword | Auth::Local) {
            if self.requests.len() >= MAX_REQUESTS {
                self.requests.remove(0);
            }
            self.requests.push(nonce);
        }
        Ok(request)
    }

    /// `release1` for the heartbeat, as long as the server has not confirmed it. A server that
    /// knows this id with another key would not take it.
    pub fn sign_release(
        &self,
        device: Device,
        key: &sign::SecretKey,
    ) -> ResultType<Option<String>> {
        if !self.release_open || self.foreign_key {
            return Ok(None);
        }
        let release = Release {
            id: device.id,
            seq: self.seq,
        };
        document::sign_as_device("release1", &release, key).map(Some)
    }
}

#[cfg(test)]
mod tests {
    use super::super::document::tests::{open_from_device, server, sign_as_server};
    use super::*;
    use serde_json::{json, Value};

    const ID: &str = "123456789";
    const NONCE: [u8; NONCE_LEN] = [7; NONCE_LEN];

    struct Setup {
        keys: ServerKeys,
        server: sign::SecretKey,
        pk: sign::PublicKey,
        sk: sign::SecretKey,
        state: State,
    }

    impl Setup {
        fn new() -> Self {
            let (keys, server) = server();
            let (pk, sk) = sign::gen_keypair();
            let state = State::default();
            Self {
                keys,
                server,
                pk,
                sk,
                state,
            }
        }

        fn pairing(&self, seq: u64, state: &str, owner: Option<&str>) -> Value {
            json!({
                "id": ID,
                "pk": to_base64(self.pk),
                "seq": seq,
                "state": state,
                "owner": owner.map(|owner| json!({"ref": owner, "name": "Jane"})),
                "req": null,
                "iat": 1,
            })
        }

        fn apply(&mut self, pairing: &Value) -> ResultType<Option<Ending>> {
            let line = sign_as_server("pairing1", pairing, &self.server);
            let pk = self.pk;
            let device = Device {
                id: ID,
                pk: pk.as_ref(),
            };
            let before = self.state.clone();
            let result = self.state.apply(&self.keys, &line, device);
            if result.is_err() {
                assert_eq!(self.state, before);
            }
            result
        }

        fn request(&mut self, nonce: [u8; NONCE_LEN], auth: Auth) -> Value {
            let pk = self.pk;
            let device = Device {
                id: ID,
                pk: pk.as_ref(),
            };
            let line = self
                .state
                .sign_request(device, "uuid", &nonce, auth, &self.sk)
                .unwrap();
            open_from_device("pairreq1", &line, &self.pk)
        }

        fn release(&self) -> Option<Value> {
            let device = Device {
                id: ID,
                pk: self.pk.as_ref(),
            };
            self.state
                .sign_release(device, &self.sk)
                .unwrap()
                .map(|line| open_from_device("release1", &line, &self.pk))
        }
    }

    #[test]
    fn pairing_names_the_owner_and_turns_the_preset_password_off() {
        let mut setup = Setup::new();
        assert!(!setup.state.preset_password_off());
        let pairing = setup.pairing(3, "paired", Some("a"));
        assert_eq!(setup.apply(&pairing).unwrap(), Some(Ending::Team));
        assert!(setup.state.is_paired() && setup.state.preset_password_off());
        assert_eq!(setup.state.owner().unwrap().name, "Jane");
        assert_eq!(setup.state.seq(), 3);

        let released = setup.pairing(4, "released", None);
        assert_eq!(setup.apply(&released).unwrap(), Some(Ending::OwnerAndTeam));
        assert!(!setup.state.is_paired() && setup.state.owner().is_none());
        assert!(setup.state.preset_password_off() && !setup.state.refuses_grants());
    }

    #[test]
    fn sessions_end_only_when_the_owner_changes() {
        let mut setup = Setup::new();
        for (seq, owner, ending) in [
            (1, "a", None),
            (2, "a", None),
            (3, "b", Some(Ending::OwnerAndTeam)),
            (4, "b", None),
        ] {
            let mut pairing = setup.pairing(seq, "paired", Some(owner));
            pairing["owner"]["team"] = json!("ACME");
            assert_eq!(setup.apply(&pairing).unwrap(), ending, "{}", seq);
        }
    }

    #[test]
    fn an_ending_leaves_the_sessions_it_does_not_concern() {
        let over = |ending: Ending| {
            [Via::Owner, Via::Team, Via::Support].map(|via| ending.includes(via))
        };
        assert_eq!(over(Ending::Team), [false, true, false]);
        assert_eq!(over(Ending::OwnerAndTeam), [true, true, false]);
        assert_eq!(over(Ending::All), [true, true, true]);
    }

    #[test]
    fn only_the_end_of_sharing_ends_the_sessions_of_the_team() {
        let mut setup = Setup::new();
        for (seq, team, shown, ending) in [
            (1, json!("ACME\n"), Some("ACME"), None),
            (2, json!("ACME Domes"), Some("ACME Domes"), None),
            // Shared all the same, only without a name that can be shown.
            (3, json!("\n"), None, None),
            (4, Value::Null, None, Some(Ending::Team)),
            // The device may have missed that it was shared for a moment.
            (5, Value::Null, None, Some(Ending::Team)),
        ] {
            let mut pairing = setup.pairing(seq, "paired", Some("a"));
            pairing["owner"]["team"] = team;
            assert_eq!(setup.apply(&pairing).unwrap(), ending, "{}", seq);
            assert_eq!(setup.state.owner().unwrap().team.as_deref(), shown);
        }
    }

    #[test]
    fn the_name_lasts_as_long_as_the_owner() {
        let mut setup = Setup::new();
        for (seq, state, name, shown) in [
            // A server that does not name devices.
            (1, "paired", Value::Null, None),
            (2, "paired", json!("Left\n"), Some("Left")),
            (3, "paired", json!("Right"), Some("Right")),
            (4, "released", json!("Right"), None),
            (5, "paired", json!(" "), None),
            (6, "paired", json!("Left"), Some("Left")),
        ] {
            let owner = (state == "paired").then_some("a");
            let mut pairing = setup.pairing(seq, state, owner);
            pairing["name"] = name;
            setup.apply(&pairing).unwrap();
            assert_eq!(setup.state.name(), shown, "{}", seq);
        }
        setup.state.release();
        assert_eq!(setup.state.name(), None);
    }

    #[test]
    fn what_is_not_for_this_device_or_not_newer_is_ignored() {
        let mut setup = Setup::new();
        let mut other = setup.pairing(3, "paired", Some("a"));
        other["id"] = json!("987654321");
        assert!(setup.apply(&other).is_err());
        let nobody = setup.pairing(3, "paired", None);
        assert!(setup.apply(&nobody).is_err());
        let unknown = setup.pairing(3, "lent", Some("a"));
        assert!(setup.apply(&unknown).is_err());
        assert_eq!(setup.state, State::default());

        let pairing = setup.pairing(3, "paired", Some("a"));
        setup.apply(&pairing).unwrap();
        let before = setup.state.clone();
        for seq in [3, 2, 0] {
            let old = setup.pairing(seq, "released", None);
            assert_eq!(setup.apply(&old).unwrap(), None);
            assert_eq!(setup.state, before);
        }
    }

    #[test]
    fn another_key_only_counts_the_number() {
        let mut setup = Setup::new();
        let mut pairing = setup.pairing(5, "paired", Some("a"));
        pairing["pk"] = json!(to_base64([9; 32]));
        assert_eq!(setup.apply(&pairing).unwrap(), None);
        assert!(!setup.state.is_paired() && setup.state.owner().is_none());
        assert!(setup.state.preset_password_off() && setup.state.can_release());
        assert_eq!(setup.state.seq(), 5);
        assert_eq!(setup.request(NONCE, Auth::Grant)["seq"], 5);
        pairing["seq"] = json!(6);
        pairing["state"] = json!("released");
        pairing["owner"] = Value::Null;
        assert_eq!(setup.apply(&pairing).unwrap(), Some(Ending::OwnerAndTeam));
        // The server would not know the key of a release.
        setup.state.release();
        assert!(setup.state.refuses_grants() && setup.release().is_none());
    }

    #[test]
    fn a_release_on_the_device_lasts_until_it_is_paired_again() {
        let mut setup = Setup::new();
        let pairing = setup.pairing(3, "paired", Some("a"));
        setup.apply(&pairing).unwrap();
        setup.request(NONCE, Auth::PermanentPassword);
        assert!(setup.release().is_none());

        assert_eq!(setup.state.release(), Ending::All);
        assert!(setup.state.refuses_grants() && setup.state.owner().is_none());
        assert_eq!(setup.release().unwrap(), json!({"id": ID, "seq": 3}));

        // The answer to a request from before the release does not count.
        let mut late = setup.pairing(4, "paired", Some("b"));
        late["req"] = json!(to_base64(NONCE));
        assert_eq!(setup.apply(&late).unwrap(), None);
        assert!(setup.state.refuses_grants() && setup.state.owner().is_none());
        assert_eq!(setup.release().unwrap()["seq"], 4);

        let confirmed = setup.pairing(5, "released_at_device", None);
        setup.apply(&confirmed).unwrap();
        assert!(setup.state.refuses_grants() && setup.release().is_none());

        // Neither does one from a session that did not begin with the password.
        for (seq, auth) in [
            (6, Auth::Grant),
            (7, Auth::OneTimePassword),
            (8, Auth::Approval),
        ] {
            setup.request([seq as u8; NONCE_LEN], auth);
            let mut answer = setup.pairing(seq, "paired", Some("b"));
            answer["req"] = json!(to_base64([seq as u8; NONCE_LEN]));
            setup.apply(&answer).unwrap();
            assert!(setup.state.refuses_grants(), "{:?}", auth);
        }

        setup.request([1; NONCE_LEN], Auth::PermanentPassword);
        setup.request([2; NONCE_LEN], Auth::PermanentPassword);
        let mut answer = setup.pairing(10, "paired", Some("b"));
        answer["req"] = json!(to_base64([1; NONCE_LEN]));
        setup.apply(&answer).unwrap();
        assert!(setup.state.is_paired() && !setup.state.refuses_grants());
        assert_eq!(setup.state.owner().unwrap().reference, "b");
        assert!(setup.release().is_none());
    }

    #[test]
    fn a_release_on_the_device_ends_with_a_pairing_on_the_device() {
        let mut setup = Setup::new();
        let pairing = setup.pairing(3, "paired", Some("a"));
        setup.apply(&pairing).unwrap();
        setup.state.release();

        setup.request(NONCE, Auth::Local);
        let mut answer = setup.pairing(4, "paired", Some("b"));
        answer["req"] = json!(to_base64(NONCE));
        setup.apply(&answer).unwrap();
        assert!(setup.state.is_paired() && !setup.state.refuses_grants());
        assert_eq!(setup.state.owner().unwrap().reference, "b");
    }

    #[test]
    fn a_device_that_forgot_its_release_is_reminded() {
        let mut setup = Setup::new();
        let released = setup.pairing(5, "released_at_device", None);
        assert_eq!(setup.apply(&released).unwrap(), Some(Ending::All));
        assert!(setup.state.refuses_grants() && setup.release().is_none());
    }

    #[test]
    fn a_device_that_forgot_its_owner_ends_their_sessions() {
        let mut setup = Setup::new();
        let released = setup.pairing(5, "released", None);
        assert_eq!(setup.apply(&released).unwrap(), Some(Ending::OwnerAndTeam));
    }

    #[test]
    fn only_the_latest_requests_are_remembered() {
        let mut setup = Setup::new();
        setup.request(NONCE, Auth::PermanentPassword);
        assert!(setup.state.requests.is_empty());
        setup.state.release();
        for i in 0..20 {
            setup.request([i; NONCE_LEN], Auth::PermanentPassword);
        }
        assert_eq!(setup.state.requests.len(), MAX_REQUESTS);
        assert!(setup.state.requests.contains(&to_base64([19; NONCE_LEN])));
    }

    #[test]
    fn a_request_says_how_the_session_began() {
        let mut setup = Setup::new();
        assert_eq!(
            setup.request(NONCE, Auth::OneTimePassword),
            json!({
                "id": ID,
                "uuid": "uuid",
                "nonce": to_base64(NONCE),
                "auth": "one_time_password",
                "seq": 0,
            })
        );
    }

    #[test]
    fn an_auth_has_one_name() {
        for auth in [
            Auth::PermanentPassword,
            Auth::Grant,
            Auth::OneTimePassword,
            Auth::Approval,
            Auth::Local,
        ] {
            assert_eq!(json!(auth), auth.as_str());
        }
    }

    #[test]
    fn the_state_survives_being_written_down() {
        let mut setup = Setup::new();
        let pairing = setup.pairing(3, "paired", Some("a"));
        setup.apply(&pairing).unwrap();
        setup.state.release();
        setup.request(NONCE, Auth::PermanentPassword);
        let text = serde_json::to_string(&setup.state).unwrap();
        assert_eq!(serde_json::from_str::<State>(&text).unwrap(), setup.state);
        // Members of a later or an earlier version do no harm.
        let state: State = serde_json::from_str(
            r#"{"seq": 4, "added_later": 1, "owner": {"ref": "a", "name": "Jane"}}"#,
        )
        .unwrap();
        assert_eq!(state.seq(), 4);
        assert_eq!(state.owner().unwrap().team, None);
        assert!(State::unreadable().preset_password_off());
    }
}
