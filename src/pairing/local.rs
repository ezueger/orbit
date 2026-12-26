//! Pairing the device this program runs on, in its own main window. There is no session: the main
//! window speaks to the API server for the account that is signed in, and the process that holds
//! the key of the device speaks for the device. See `docs/pairing.md`.

use super::{client, host};
use crate::hbbs_http::user_api;
use base::pairing::Auth;
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::{Config, CONNECT_TIMEOUT},
    log,
    rendezvous_proto::{rendezvous_message, RelayResponse, RendezvousMessage, RequestRelay},
    socket_client::connect_tcp,
    tokio, ResultType,
};
use serde_derive::{Deserialize, Serialize};
use serde_json::json;
use std::sync::Mutex;

/// The name under which the main window reaches the process that holds the key.
pub const IPC_NAME: &str = "pairing-local";
/// In milliseconds. The rendezvous server passes the request on to this device and its answer back.
const PROOF_TIMEOUT: u64 = 10_000;
/// In milliseconds. The proof needs a connection and an answer.
#[cfg(not(target_os = "android"))]
const ANSWER_TIMEOUT: u64 = CONNECT_TIMEOUT + PROOF_TIMEOUT + 2_000;

lazy_static::lazy_static! {
    /// The relay request with which this device asks the rendezvous server about itself.
    static ref PROBE: Mutex<Option<String>> = Default::default();
    /// The number of the API server while the main window waits for the user's yes.
    static ref NONCE: Mutex<Option<String>> = Default::default();
}

/// What the main window asks the process that holds the key of the device.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Question {
    /// Id and key of the device, signed by the rendezvous server.
    Proof,
    /// `pairreq1` for a number of the API server.
    Request(String),
    /// Takes `pairing1`.
    Document(String),
    /// `release1`, empty unless the pairing was ended here and the API server may not know yet.
    Release,
}

impl Question {
    /// Whether it goes on only if nobody controls the device. What the API server decided does.
    fn is_for_the_user(&self) -> bool {
        matches!(self, Question::Proof | Question::Request(_))
    }
}

// ------------------------------------------------------------------ the main window

/// Asks the API server whether the account that is signed in may pair this device. The answer is
/// JSON for the main window: `renew`, `team` and the `name` to begin with, or `error` with its
/// `code`.
#[tokio::main(flavor = "current_thread")]
pub async fn start() -> String {
    if !user_api::is_signed_in() {
        return json!({ "error": "Please sign in", "code": "unauthenticated" }).to_string();
    }
    let answer = match ask_server().await {
        Ok(start) => {
            *NONCE.lock().unwrap() = Some(start.nonce);
            json!({
                "renew": start.mode == client::Mode::Renew,
                "team": start.team.unwrap_or_default(),
                "name": start.name.unwrap_or_else(crate::hostname),
            })
        }
        Err(error) => {
            log::info!("This device cannot be paired here: {error}");
            json!({ "error": error.to_string(), "code": client::refusal(&error) })
        }
    };
    answer.to_string()
}

async fn ask_server() -> ResultType<client::Start> {
    if !super::enabled() {
        bail!("Pairing is off");
    }
    let proof = crate::decode64(ask(Question::Proof).await?)?;
    let device = client::Device::signed(proof)
        .ok_or_else(|| anyhow!("Invalid answer about this device"))?;
    // Without it the server knows only after the next heartbeat that the previous owner is gone.
    let release = ask(Question::Release).await?;
    client::start(&device, Some(release).filter(|release| !release.is_empty())).await
}

/// Pairs the device, after the user's yes. The answer is JSON for the main window: `done` if it is
/// paired now, else `pending` with what the user has to know, or `error`. `choice` is JSON as well.
#[tokio::main(flavor = "current_thread")]
pub async fn complete(choice: &str) -> String {
    let answer = match pair(choice).await {
        Ok(None) => json!({ "done": true }),
        Ok(Some(pending)) => json!({ "pending": pending }),
        Err(error) => {
            log::error!("Failed to pair this device: {error}");
            json!({ "error": error.to_string() })
        }
    };
    answer.to_string()
}

async fn pair(choice: &str) -> ResultType<Option<&'static str>> {
    let choice: client::Choice = serde_json::from_str(choice)?;
    let Some(nonce) = NONCE.lock().unwrap().take() else {
        bail!("Nothing to pair");
    };
    let request = ask(Question::Request(nonce.clone())).await?;
    match client::complete(&nonce, &request, &choice).await? {
        client::Outcome::Paired(document) => {
            // If this fails, the device gets the document with its next heartbeat.
            ask(Question::Document(document)).await?;
            Ok(None)
        }
        client::Outcome::Pending(tip) => Ok(Some(tip)),
    }
}

async fn ask(question: Question) -> ResultType<String> {
    let question = serde_json::to_string(&question)?;
    #[cfg(target_os = "android")]
    let answer = answer(&question).await;
    #[cfg(not(target_os = "android"))]
    let answer = {
        use crate::ipc::{connect, Data};
        let mut ipc = connect(1_000, "").await?;
        ipc.send(&Data::Config((IPC_NAME.to_owned(), Some(question))))
            .await?;
        match ipc.next_timeout(ANSWER_TIMEOUT).await? {
            Some(Data::Config((_, Some(answer)))) => answer,
            _ => bail!("No answer about this device"),
        }
    };
    serde_json::from_str::<Result<String, String>>(&answer)?.map_err(|error| anyhow!(error))
}

// ------------------------------------------------------------------ the process with the key

/// Answers the main window. Nothing here gives the device away: who becomes its owner is up to
/// the API server, which hears from the device itself how the request came.
pub async fn answer(question: &str) -> String {
    let answer = if !super::enabled() {
        Err(anyhow!("Pairing is off"))
    } else {
        match serde_json::from_str(question) {
            Ok(question) => answer_question(question).await,
            Err(error) => Err(error.into()),
        }
    };
    if let Err(error) = &answer {
        log::warn!("Pairing in the main window: {error}");
    }
    serde_json::to_string(&answer.map_err(|error| error.to_string())).unwrap_or_default()
}

async fn answer_question(question: Question) -> ResultType<String> {
    if question.is_for_the_user() {
        host::ensure_not_controlled()?;
    }
    match question {
        Question::Proof => proof().await.map(crate::encode64),
        Question::Request(nonce) => sign_request(&nonce),
        Question::Document(document) => host::apply(&document).map(|()| String::new()),
        Question::Release => host::open_release().map(Option::unwrap_or_default),
    }
}

fn sign_request(nonce: &str) -> ResultType<String> {
    host::sign_request(&crate::decode64(nonce)?, Auth::Local)
}

/// Id and key of this device, signed by the rendezvous server. The server hands that out with the
/// answer to a relay request, so the device asks for a relay to itself and answers with its id.
/// Nobody goes to the relay.
async fn proof() -> ResultType<Vec<u8>> {
    let (id, pk) = host::identity()?;
    let Some(server_key) = crate::get_rs_pk(&crate::get_key(true).await) else {
        bail!("The key of the rendezvous server is not set");
    };
    let uuid = uuid::Uuid::new_v4().to_string();
    let mut request = RendezvousMessage::new();
    request.set_request_relay(RequestRelay {
        id: id.clone(),
        uuid: uuid.clone(),
        ..Default::default()
    });
    let mut socket = connect_tcp(&*Config::get_rendezvous_server(), CONNECT_TIMEOUT).await?;
    *PROBE.lock().unwrap() = Some(uuid);
    socket.send(&request).await?;
    let answer = crate::get_next_nonkeyexchange_msg(&mut socket, Some(PROOF_TIMEOUT)).await;
    PROBE.lock().unwrap().take();
    let Some(rendezvous_message::Union::RelayResponse(answer)) =
        answer.and_then(|answer| answer.union)
    else {
        bail!("The rendezvous server did not answer for this device");
    };
    let proof = answer.pk().to_vec();
    let (signed_id, signed_pk) = crate::decode_id_pk(&proof, &server_key)
        .map_err(|_| anyhow!("The rendezvous server did not confirm the key of this device"))?;
    if signed_id != id || signed_pk[..] != pk[..] {
        bail!("The rendezvous server knows this device with another key");
    }
    Ok(proof)
}

/// The answer to a relay request, if it is the one this device sent to itself. The rendezvous
/// server adds what it signs about the id.
pub fn own_relay_request(request: &RequestRelay) -> Option<RendezvousMessage> {
    if !takes(&request.uuid) {
        return None;
    }
    let mut answer = RelayResponse {
        socket_addr: request.socket_addr.clone(),
        uuid: request.uuid.clone(),
        version: crate::VERSION.to_owned(),
        ..Default::default()
    };
    answer.set_id(Config::get_id());
    let mut message = RendezvousMessage::new();
    message.set_relay_response(answer);
    Some(message)
}

/// Whether a relay request is the one this device sent to itself. It counts once.
fn takes(uuid: &str) -> bool {
    let mut probe = PROBE.lock().unwrap();
    let own = probe.as_deref() == Some(uuid);
    if own {
        *probe = None;
    }
    own
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_own_relay_request_counts_once() {
        assert!(!takes(""));
        *PROBE.lock().unwrap() = Some("own".to_owned());
        assert!(!takes("other"));
        assert!(takes("own"));
        assert!(!takes("own"));
    }

    #[test]
    fn a_question_has_one_spelling() {
        for (question, text) in [
            (Question::Proof, r#""proof""#),
            (Question::Request("n".to_owned()), r#"{"request":"n"}"#),
            (Question::Document("d".to_owned()), r#"{"document":"d"}"#),
            (Question::Release, r#""release""#),
        ] {
            assert_eq!(serde_json::to_string(&question).unwrap(), text);
            assert_eq!(serde_json::from_str::<Question>(text).unwrap(), question);
        }
    }

    #[test]
    fn only_what_the_server_decided_goes_on_during_a_session() {
        assert!(Question::Proof.is_for_the_user());
        assert!(Question::Request("n".to_owned()).is_for_the_user());
        assert!(!Question::Document("d".to_owned()).is_for_the_user());
        assert!(!Question::Release.is_for_the_user());
    }
}
