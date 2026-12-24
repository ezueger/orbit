//! Peer passwords kept by the API server instead of on this machine.
//!
//! A build whose fixed settings set `server-side-passwords` to `Y` stores no peer password
//! locally. Remembering a password writes it to the signed-in user's address book, and to log in
//! to a peer the client asks the API server to answer that peer's challenge:
//!
//! ```text
//! POST <api-server>/api/orbit/connect
//! Authorization: Bearer <access token>
//!
//! {"id": "<this device>", "uuid": "<this device>", "peer_id": "<the peer>",
//!  "salt": "<salt of the peer>", "challenge": "<challenge of this connection>"}
//! ```
//!
//! With status 200 and `{"response": "<base64>"}` the server has answered. The 32 bytes are
//! `SHA256(SHA256(password + salt) + challenge)`, what the client would otherwise compute from
//! the password, so they are good for this connection only. Any other answer means the server has
//! nothing to offer for this peer, and the user is asked for the password as usual. Whom the
//! server answers, and for which peer, is up to the server.
//!
//! The request carries the access token, so it goes to an `https` API server only.

use base::message_proto::Hash;
use hbb_common::{
    config::{Config, LocalConfig},
    log,
    sodiumoxide::base64,
    timeout,
};

/// The fixed setting that keeps peer passwords on the API server.
const OPTION_SERVER_SIDE_PASSWORDS: &str = "server-side-passwords";
const PATH: &str = "/api/orbit/connect";
/// In milliseconds. The peer is waiting for the login in the meantime.
const TIMEOUT: u64 = 8_000;
const ANSWER_LEN: usize = 32;

pub(super) fn enabled() -> bool {
    crate::ui_interface::get_hard_option(OPTION_SERVER_SIDE_PASSWORDS.to_owned()) == "Y"
}

/// The API server's answer to the challenge of `peer_id`, if it gives one.
pub(super) async fn answer(peer_id: &str, hash: &Hash) -> Option<Vec<u8>> {
    if !enabled() {
        return None;
    }
    let token = LocalConfig::get_option("access_token");
    if token.is_empty() {
        return None;
    }
    let url = endpoint(&crate::ui_interface::get_api_server())?;
    let uuid = crate::encode64(hbb_common::get_uuid());
    let body = request_body(&Config::get_id(), &uuid, peer_id, hash);
    let header = format!("Authorization: Bearer {token}");
    match timeout(TIMEOUT, crate::post_request_with_status(url, body, &header)).await {
        Ok(Ok((status, text))) => {
            let answer = parse_answer(status, &text);
            if answer.is_none() {
                log::info!("the API server has no password for {peer_id} (status {status})");
            }
            answer
        }
        Ok(Err(err)) => {
            log::warn!("asking the API server for the password of {peer_id} failed: {err}");
            None
        }
        Err(_) => {
            log::warn!("asking the API server for the password of {peer_id} timed out");
            None
        }
    }
}

fn endpoint(api_server: &str) -> Option<String> {
    api_server
        .starts_with("https://")
        .then(|| format!("{api_server}{PATH}"))
}

fn request_body(id: &str, uuid: &str, peer_id: &str, hash: &Hash) -> String {
    serde_json::json!({
        "id": id,
        "uuid": uuid,
        "peer_id": peer_id,
        "salt": hash.salt,
        "challenge": hash.challenge,
    })
    .to_string()
}

fn parse_answer(status: u16, body: &str) -> Option<Vec<u8>> {
    if status != 200 {
        return None;
    }
    let value: serde_json::Value = serde_json::from_str(body).ok()?;
    let response = value.get("response")?.as_str()?;
    let answer = base64::decode(response, base64::Variant::Original).ok()?;
    (answer.len() == ANSWER_LEN).then_some(answer)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_an_https_api_server_is_asked() {
        assert_eq!(
            endpoint("https://api.example.com").as_deref(),
            Some("https://api.example.com/api/orbit/connect")
        );
        assert_eq!(endpoint("http://api.example.com"), None);
        assert_eq!(endpoint(""), None);
    }

    #[test]
    fn the_request_names_the_peer_and_its_challenge() {
        let hash = Hash {
            salt: "salt".to_owned(),
            challenge: "challenge".to_owned(),
            ..Default::default()
        };
        let body: serde_json::Value =
            serde_json::from_str(&request_body("111", "dXVpZA==", "222", &hash)).unwrap();
        assert_eq!(
            body,
            serde_json::json!({
                "id": "111",
                "uuid": "dXVpZA==",
                "peer_id": "222",
                "salt": "salt",
                "challenge": "challenge",
            })
        );
    }

    #[test]
    fn an_answer_is_32_bytes_with_status_200() {
        let bytes = [7u8; ANSWER_LEN];
        let encoded = base64::encode(bytes, base64::Variant::Original);
        let body = serde_json::json!({ "response": encoded }).to_string();
        assert_eq!(parse_answer(200, &body), Some(bytes.to_vec()));
        assert_eq!(parse_answer(403, &body), None);
        assert_eq!(parse_answer(404, &body), None);
    }

    #[test]
    fn anything_else_is_no_answer() {
        let short = base64::encode([7u8; 16], base64::Variant::Original);
        for body in [
            "",
            "not json",
            "{}",
            r#"{"error":"no password"}"#,
            r#"{"response":32}"#,
            r#"{"response":"not base64!"}"#,
            &serde_json::json!({ "response": short }).to_string(),
        ] {
            assert_eq!(parse_answer(200, body), None, "{body}");
        }
    }
}
