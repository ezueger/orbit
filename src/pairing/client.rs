//! The side that controls: it gets in with a grant of the API server instead of a password, and
//! offers to pair the device at the other end.

use super::names;
use crate::{
    client::{Data, Interface, LoginConfigHandler},
    hbbs_http::user_api,
    trusted_devices::client::Session,
};
use base::{
    message_proto::{self, Hash, LoginResponse, Message, Misc, Pairing},
    pairing::{self, display_name, AgentTerms, Auth, Grant},
};
use hbb_common::{
    anyhow::{self, anyhow},
    bail, config, log,
    protobuf::Message as _,
    rendezvous_proto::IdPk,
    sodiumoxide::crypto::sign,
    timeout,
    tokio::{self, sync::oneshot},
    ResultType,
};
use serde::de::DeserializeOwned;
use serde_derive::Deserialize;
use serde_json::{json, Value};
use std::{
    fmt,
    sync::RwLock,
    time::{Duration, Instant},
};

const PATH_CONNECT: &str = "/api/orbit/connect";
const PATH_START: &str = "/api/orbit/pair/start";
const PATH_COMPLETE: &str = "/api/orbit/pair/complete";
/// The option of a peer whose user does not want to be asked again.
const OPTION_DO_NOT_ASK: &str = "pairing-do-not-ask";
/// In milliseconds. Every connection waits for the grant, also one that has a password.
const CONNECT_TIMEOUT: u64 = 4_000;
const START_TIMEOUT: u64 = 10_000;
/// The API server may have to send an e-mail before it answers.
const COMPLETE_TIMEOUT: u64 = 30_000;
const DEVICE_TIMEOUT: u64 = 20_000;
/// How long a session goes without grants after the API server did not answer. A window with many
/// tunnels would wait for each of them.
const PAUSE: Duration = Duration::from_secs(60);

/// What a session knows about the device at the other end.
#[derive(Default)]
pub struct Peer {
    /// Its id and key, signed by the rendezvous server.
    pub signed_id_pk: Vec<u8>,
    /// Goes out with the next login.
    pub grant: String,
    /// What the API server calls it.
    pub name: String,
    /// What the last grant lets an AI agent do.
    agent: AgentTerms,
    /// The key the user went on with although the API server knows the device with another one.
    accepted_key: Option<Vec<u8>>,
    /// When the API server did not answer.
    failed: Option<Instant>,
    /// Whether the user was asked. A session that reconnects does not ask again.
    asked: bool,
    /// How the session began and whether the device was paired then, in the words of the device.
    auth: String,
    paired: bool,
}

impl Peer {
    pub fn accept_new_key(&mut self, trust: &Session) {
        self.accepted_key = trust.verified_key().map(|pk| pk.to_vec());
    }

    pub fn login_answered(&mut self, response: &LoginResponse) {
        self.auth = response.session_auth.clone();
        self.paired = response.paired;
    }

    /// Whoever got in with a one-time password or by a click on the other side was let in once.
    fn can_be_paired(&self) -> bool {
        !self.paired && (self.has_auth(Auth::PermanentPassword) || self.has_auth(Auth::Grant))
    }

    fn has_auth(&self, auth: Auth) -> bool {
        self.auth == auth.as_str()
    }

    /// What an AI agent may do in this session: only what the API server has signed, and only if the
    /// device has let the user in with that very grant. A build without pairing leaves it to the
    /// user alone, who is asked before every connection.
    pub fn agent_terms(&self) -> AgentTerms {
        if super::enabled() {
            self.granted_agent_terms()
        } else {
            AgentTerms {
                view: true,
                control: true,
                consent: 0,
            }
        }
    }

    fn granted_agent_terms(&self) -> AgentTerms {
        if self.has_auth(Auth::Grant) {
            self.agent
        } else {
            AgentTerms::default()
        }
    }

    /// Such a session cannot switch sides, and the device would say so too late.
    pub fn is_opened_by_grant(&self) -> bool {
        self.has_auth(Auth::Grant)
    }
}

pub(super) struct Device {
    id: String,
    pk: Vec<u8>,
    signed_id_pk: Vec<u8>,
}

impl Device {
    /// Only if the connection is encrypted for the very key that goes to the API server.
    /// Otherwise the answer could be meant for somebody in between.
    fn verified(login: &LoginConfigHandler, trust: &Session) -> Option<Self> {
        if login.other_server.is_some() {
            return None;
        }
        let pk = trust.verified_key()?;
        let device = Self::signed(login.pairing.signed_id_pk.clone())?;
        (device.id == login.get_id() && device.pk[..] == pk[..]).then(|| device)
    }

    /// The device a signed `IdPk` is about. Whose signature that is, the API server checks.
    pub(super) fn signed(signed_id_pk: Vec<u8>) -> Option<Self> {
        let signed = IdPk::parse_from_bytes(signed_id_pk.get(sign::SIGNATUREBYTES..)?).ok()?;
        Some(Self {
            id: signed.id,
            pk: signed.pk.to_vec(),
            signed_id_pk,
        })
    }

    fn signed_id_pk(&self) -> String {
        crate::encode64(&self.signed_id_pk)
    }

    /// What this grant lets an AI agent do. It is checked as the device checks it: an answer that
    /// is not signed must not be enough.
    fn agent_terms(&self, keys: &pairing::ServerKeys, grant: &str, nonce: &[u8]) -> AgentTerms {
        let device = pairing::Device {
            id: &self.id,
            pk: &self.pk,
        };
        nonce
            .try_into()
            .ok()
            .and_then(|nonce| Grant::open(keys, grant, device, nonce).ok())
            .map(|grant| grant.agent)
            .unwrap_or_default()
    }
}

/// The server does not do what it was asked for.
#[derive(Debug, Deserialize)]
struct Refusal {
    error: String,
    #[serde(default)]
    message: String,
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.message.is_empty() {
            f.write_str(&self.error)
        } else {
            f.write_str(&self.message)
        }
    }
}

impl std::error::Error for Refusal {}

fn is_refused_with(error: &anyhow::Error, code: &str) -> bool {
    refusal(error) == Some(code)
}

/// The code with which the server refused, if it did.
pub(super) fn refusal(error: &anyhow::Error) -> Option<&str> {
    error
        .downcast_ref::<Refusal>()
        .map(|refusal| refusal.error.as_str())
}

async fn call<T: DeserializeOwned>(
    path: &str,
    body: Value,
    milliseconds: u64,
) -> ResultType<T> {
    let (status, answer) = user_api::post(path, body.to_string(), milliseconds).await?;
    parse_answer(status, &answer)
}

fn parse_answer<T: DeserializeOwned>(status: u16, answer: &str) -> ResultType<T> {
    if status == 200 {
        return Ok(serde_json::from_str(answer)?);
    }
    match serde_json::from_str::<Refusal>(answer) {
        Ok(refusal) => Err(refusal.into()),
        Err(_) => bail!("The API server answered with status {status}"),
    }
}

#[derive(Deserialize)]
struct Connect {
    grant: String,
    name: Option<String>,
}

#[derive(Deserialize)]
pub(super) struct Start {
    pub(super) mode: Mode,
    pub(super) nonce: String,
    /// The team the device can be shared with.
    pub(super) team: Option<String>,
    /// What a device that belongs to somebody is called.
    pub(super) name: Option<String>,
    /// Who still has to agree to what this account asked for before.
    pub(super) pending: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Mode {
    Pair,
    /// The device belongs to somebody already, only its key is new.
    Renew,
}

#[derive(Deserialize)]
struct Complete {
    pairing: Option<String>,
    pending: Option<String>,
}

/// What came of a pairing.
#[derive(Debug, PartialEq)]
pub(super) enum Outcome {
    /// The document for the device.
    Paired(String),
    /// Somebody has to agree first. Until then the device stays as it is, and it gets the document
    /// with a heartbeat. The text for the user.
    Pending(&'static str),
}

impl Complete {
    fn outcome(self) -> ResultType<Outcome> {
        match (self.pairing, self.pending.as_deref()) {
            (Some(pairing), _) => Ok(Outcome::Paired(pairing)),
            (None, Some("owner")) => Ok(Outcome::Pending("pairing_ask_owner_tip")),
            (None, Some(_)) => Ok(Outcome::Pending("pairing_confirm_tip")),
            (None, None) => bail!("Invalid answer of the API server"),
        }
    }
}

/// `release` is what the device signed when its pairing was ended there, if the caller has it.
pub(super) async fn start(device: &Device, release: Option<String>) -> ResultType<Start> {
    let body =
        json!({ "id": device.id, "signed_id_pk": device.signed_id_pk(), "release": release });
    call(PATH_START, body, START_TIMEOUT).await
}

/// `request` is the answer of the device to `nonce`.
pub(super) async fn complete(nonce: &str, request: &str, choice: &Choice) -> ResultType<Outcome> {
    let body = json!({
        "nonce": nonce,
        "request": request,
        "share_with_team": choice.share_with_team,
        "name": choice.name,
    });
    call::<Complete>(PATH_COMPLETE, body, COMPLETE_TIMEOUT)
        .await?
        .outcome()
}

pub enum Access {
    /// The grant goes out with the next login.
    Granted,
    /// The API server knows the device with another key. The user has to decide.
    KeyChanged,
    Denied,
}

pub async fn request_access(
    login: &RwLock<LoginConfigHandler>,
    hash: &Hash,
    trust: &Session,
) -> Access {
    let (device, accept_new_key) = {
        let mut login = login.write().unwrap();
        login.pairing.grant.clear();
        login.pairing.agent = AgentTerms::default();
        if hash.grant_nonce.is_empty() || !super::enabled() || !user_api::is_signed_in() {
            return Access::Denied;
        }
        if login
            .pairing
            .failed
            .map_or(false, |at| at.elapsed() < PAUSE)
        {
            return Access::Denied;
        }
        let Some(device) = Device::verified(&login, trust) else {
            return Access::Denied;
        };
        let accept_new_key = login.pairing.accepted_key.as_ref() == Some(&device.pk);
        (device, accept_new_key)
    };
    let body = json!({
        "id": device.id,
        "signed_id_pk": device.signed_id_pk(),
        "nonce": crate::encode64(&hash.grant_nonce),
        "accept_new_key": accept_new_key,
    });
    let answer = call::<Connect>(PATH_CONNECT, body, CONNECT_TIMEOUT).await;
    let failed = matches!(&answer, Err(error) if !error.is::<Refusal>());
    login.write().unwrap().pairing.failed = failed.then(Instant::now);
    match answer {
        Ok(answer) => {
            let agent = device.agent_terms(&super::keys(), &answer.grant, &hash.grant_nonce);
            let mut login = login.write().unwrap();
            login.pairing.agent = agent;
            login.pairing.grant = answer.grant;
            login.pairing.name = answer.name.unwrap_or_default();
            Access::Granted
        }
        Err(error) if is_refused_with(&error, "key_changed") => Access::KeyChanged,
        Err(error) => {
            log::info!("No grant for {}: {error}", device.id);
            Access::Denied
        }
    }
}

/// Asks the user, after the login, whether to pair the device, if it belongs to nobody or its key
/// has changed.
pub fn offer(interface: &impl Interface, trust: &Session) {
    // The other user interface does not know these questions.
    if !cfg!(feature = "flutter") || !super::enabled() {
        return;
    }
    let login = interface.get_lch();
    let (device, new_key, can_sign_in, hostname) = {
        let mut login = login.write().unwrap();
        let Some(device) = Device::verified(&login, trust) else {
            return;
        };
        let new_key = login.pairing.accepted_key.as_ref() == Some(&device.pk);
        let wanted = login.pairing.can_be_paired() && login.get_option(OPTION_DO_NOT_ASK) != "Y";
        if login.pairing.asked || !(new_key || wanted) {
            return;
        }
        login.pairing.asked = true;
        let can_sign_in =
            login.pairing.has_auth(Auth::PermanentPassword) && !config::is_disable_account();
        (device, new_key, can_sign_in, display_name(&login.info.hostname))
    };
    let interface = interface.clone();
    let ask = move |msgtype: &str, text: &str| interface.msgbox(msgtype, "Easy access", text, "");
    if !user_api::is_signed_in() {
        if can_sign_in {
            ask("pairing-sign-in", "");
        }
        return;
    }
    tokio::spawn(async move {
        match start(&device, None).await {
            // The user has asked for it already.
            Ok(Start {
                pending: Some(_), ..
            }) => {}
            Ok(Start {
                mode, team, name, ..
            }) if mode == Mode::Pair || new_key => {
                let msgtype = match mode {
                    Mode::Pair => "pairing-offer",
                    Mode::Renew => "pairing-renew",
                };
                let name = name.unwrap_or(hostname);
                ask(msgtype, &json!({ "team": team, "name": name }).to_string());
            }
            // The device has lost its pairing and gets it back from the server.
            Ok(_) => {}
            Err(error) if can_sign_in && is_refused_with(&error, "unauthenticated") => {
                ask("pairing-sign-in", "")
            }
            Err(error) => log::info!("{} cannot be paired: {error}", device.id),
        }
    });
}

/// What the user answers.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Answer {
    AcceptNewKey,
    Pair(Choice),
    DoNotAskAgain,
}

/// How the user wants a device to be paired.
#[derive(Clone, Debug, PartialEq, Deserialize)]
pub struct Choice {
    share_with_team: bool,
    /// What to call it. A device that belongs to somebody already keeps its name.
    name: Option<String>,
}

impl Answer {
    /// The device goes by the name here from now on, also if the pairing comes to nothing.
    pub fn keep_name(&self, login: &mut LoginConfigHandler) {
        if let Self::Pair(Choice {
            name: Some(name), ..
        }) = self
        {
            let mut config = login.load_config();
            names::give(&mut config.options, name, &config.info.hostname);
            login.save_config(config);
        }
    }
}

pub fn do_not_ask_again(interface: &impl Interface) {
    interface
        .get_lch()
        .write()
        .unwrap()
        .set_option(OPTION_DO_NOT_ASK.to_owned(), "Y".to_owned());
}

/// Pairs the device and tells the user how it went. What the device answers goes into the
/// returned channel.
pub fn pair(
    interface: &impl Interface,
    trust: &Session,
    choice: Choice,
) -> Option<oneshot::Sender<Pairing>> {
    let failed = |interface: &_, error: &str| {
        Interface::msgbox(interface, "custom-error-pairing", "Easy access", error, "")
    };
    let device = {
        let login = interface.get_lch();
        let mut login = login.write().unwrap();
        // If this comes to nothing, the next connection asks again.
        login.pairing.asked = false;
        Device::verified(&login, trust)
    };
    let Some(device) = device else {
        failed(interface, "The connection is not encrypted for this device");
        return None;
    };
    let (sender, answer) = oneshot::channel();
    let interface = interface.clone();
    tokio::spawn(async move {
        match run(interface.clone(), &device, &choice, answer).await {
            Ok(Some(pending)) => {
                interface.msgbox("custom-nocancel-info", "Easy access", pending, "");
            }
            Ok(None) => {
                interface.get_lch().write().unwrap().pairing.accepted_key = None;
                interface.msgbox(
                    "custom-nocancel-success",
                    "Easy access",
                    "pairing_done_tip",
                    "",
                );
            }
            Err(error) => {
                log::error!("Failed to pair {}: {error}", device.id);
                failed(&interface, &error.to_string());
            }
        }
    });
    Some(sender)
}

/// Returns what the user has to know if somebody has to agree first.
async fn run(
    interface: impl Interface,
    device: &Device,
    choice: &Choice,
    answer: oneshot::Receiver<Pairing>,
) -> ResultType<Option<&'static str>> {
    use message_proto::pairing::Union;
    let Start { nonce, .. } = start(device, None).await?;
    send(&interface, Union::Start(crate::decode64(&nonce)?.into()));
    let answer = timeout(DEVICE_TIMEOUT, answer)
        .await
        .map_err(|_| anyhow!("The remote device does not answer"))??;
    let request = match answer.union {
        Some(Union::Request(request)) => request,
        Some(Union::Error(error)) => bail!("The remote device refused: {error}"),
        _ => bail!("Unexpected answer from the remote device"),
    };
    match complete(&nonce, &request, choice).await? {
        Outcome::Paired(document) => {
            send(&interface, Union::Document(document));
            Ok(None)
        }
        Outcome::Pending(tip) => Ok(Some(tip)),
    }
}

fn send(interface: &impl Interface, union: message_proto::pairing::Union) {
    let mut misc = Misc::new();
    misc.set_pairing(Pairing {
        union: Some(union),
        ..Default::default()
    });
    let mut message = Message::new();
    message.set_misc(misc);
    interface.send(Data::Message(message));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_refusal_keeps_its_code() {
        let error = parse_answer::<Connect>(
            409,
            r#"{"error":"key_changed","message":"The device has another key."}"#,
        )
        .err()
        .unwrap();
        assert!(is_refused_with(&error, "key_changed"));
        assert!(!is_refused_with(&error, "no_access"));
        assert_eq!(error.to_string(), "The device has another key.");
    }

    #[test]
    fn anything_else_is_an_error_without_a_code() {
        for (status, answer) in [(502, "<html>"), (404, "{}"), (200, "{}"), (200, "")] {
            let error = parse_answer::<Connect>(status, answer).err().unwrap();
            assert!(error.downcast_ref::<Refusal>().is_none(), "{}", answer);
        }
    }

    #[test]
    fn answers_are_read() {
        let start: Start = parse_answer(
            200,
            r#"{"mode":"renew","nonce":"bm9uY2U=","expires_in":300,"team":null}"#,
        )
        .unwrap();
        assert_eq!(start.mode, Mode::Renew);
        assert!(start.team.is_none() && start.name.is_none() && start.pending.is_none());
        let connect: Connect = parse_answer(200, r#"{"grant":"g","via":"team"}"#).unwrap();
        assert!(connect.name.is_none());
    }

    #[test]
    fn the_answer_of_the_user_has_one_spelling() {
        let pair = |share_with_team, name: Option<&str>| {
            Answer::Pair(Choice {
                share_with_team,
                name: name.map(str::to_owned),
            })
        };
        for (text, answer) in [
            (r#""accept-new-key""#, Answer::AcceptNewKey),
            (r#""do-not-ask-again""#, Answer::DoNotAskAgain),
            (
                r#"{"pair":{"share_with_team":true,"name":"Left \"1\""}}"#,
                pair(true, Some("Left \"1\"")),
            ),
            (r#"{"pair":{"share_with_team":false}}"#, pair(false, None)),
        ] {
            assert_eq!(serde_json::from_str::<Answer>(text).unwrap(), answer);
        }
        assert!(serde_json::from_str::<Answer>("pair").is_err());
    }

    #[test]
    fn a_pairing_is_done_or_waits_for_somebody() {
        let outcome = |answer: &str| {
            parse_answer::<Complete>(200, answer)
                .unwrap()
                .outcome()
                .ok()
        };
        assert_eq!(
            outcome(r#"{"pairing":"pairing1.k.p.s","device":{"owner":"Jane"}}"#),
            Some(Outcome::Paired("pairing1.k.p.s".to_owned()))
        );
        assert_eq!(
            outcome(r#"{"pending":"confirmation"}"#),
            Some(Outcome::Pending("pairing_confirm_tip"))
        );
        assert_eq!(
            outcome(r#"{"pending":"owner"}"#),
            Some(Outcome::Pending("pairing_ask_owner_tip"))
        );
        assert_eq!(outcome("{}"), None);
    }

    #[test]
    fn only_a_way_in_that_lasts_leads_to_an_offer() {
        let peer = |auth: &str, paired| {
            let mut peer = Peer::default();
            peer.login_answered(&LoginResponse {
                session_auth: auth.to_owned(),
                paired,
                ..Default::default()
            });
            peer.can_be_paired()
        };
        assert!(peer("permanent_password", false));
        assert!(peer("grant", false));
        assert!(!peer("permanent_password", true));
        assert!(!peer("one_time_password", false));
        assert!(!peer("approval", false));
        assert!(!peer("", false));

        let mut by_grant = Peer::default();
        assert!(!by_grant.is_opened_by_grant());
        by_grant.login_answered(&LoginResponse {
            session_auth: "grant".to_owned(),
            ..Default::default()
        });
        assert!(by_grant.is_opened_by_grant());
    }

    #[test]
    fn an_agent_needs_a_grant_that_says_so_and_is_signed() {
        use hbb_common::sodiumoxide::base64::{encode, Variant::UrlSafeNoPadding};
        let (pk, sk) = sign::gen_keypair();
        let keys = pairing::ServerKeys::parse(&format!("k:{}", crate::encode64(pk))).unwrap();
        let device = Device {
            id: "123456789".to_owned(),
            pk: vec![1; 32],
            signed_id_pk: Vec::new(),
        };
        let nonce = [7; pairing::NONCE_LEN];
        let payload = json!({
            "id": "123456789",
            "pk": crate::encode64([1; 32]),
            "nonce": crate::encode64(nonce),
            "name": "Jane",
            "via": "owner",
            "rights": ["keyboard"],
            "agent_control": true,
        });
        let is_open = |payload: &Value, sk: &sign::SecretKey, nonce: &[u8]| {
            let signed = format!("grant1.k.{}", encode(payload.to_string(), UrlSafeNoPadding));
            let signature = sign::sign_detached(signed.as_bytes(), sk);
            let grant = format!("{signed}.{}", encode(signature, UrlSafeNoPadding));
            device.agent_terms(&keys, &grant, nonce).control
        };
        assert!(is_open(&payload, &sk, &nonce));
        assert!(!is_open(&payload, &sign::gen_keypair().1, &nonce));
        assert!(!is_open(&payload, &sk, &[8; pairing::NONCE_LEN]));
        assert!(!is_open(&payload, &sk, &[]));
        for (member, value) in [
            ("agent_control", json!(false)),
            ("agent_control", json!("true")),
            ("id", json!("987654321")),
            ("pk", json!(crate::encode64([2; 32]))),
        ] {
            let mut changed = payload.clone();
            changed[member] = value;
            assert!(!is_open(&changed, &sk, &nonce), "{}", member);
        }
        let mut without = payload.clone();
        without.as_object_mut().unwrap().remove("agent_control");
        assert!(!is_open(&without, &sk, &nonce));
    }

    #[test]
    fn an_agent_needs_a_session_that_began_with_the_grant() {
        let terms = AgentTerms {
            view: true,
            control: false,
            consent: -1,
        };
        let peer = |auth: &str| {
            let mut peer = Peer {
                agent: terms,
                ..Default::default()
            };
            peer.login_answered(&LoginResponse {
                session_auth: auth.to_owned(),
                ..Default::default()
            });
            peer.granted_agent_terms()
        };
        assert_eq!(peer("grant"), terms);
        for auth in ["permanent_password", "one_time_password", "approval", ""] {
            assert_eq!(peer(auth), AgentTerms::default(), "{}", auth);
        }
    }
}
