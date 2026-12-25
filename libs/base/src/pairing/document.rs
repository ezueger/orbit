//! Signed documents: one line of text, `<type>.<kid>.<payload>.<signature>`.

use hbb_common::{
    anyhow::anyhow,
    bail,
    sodiumoxide::{base64, crypto::sign},
    ResultType,
};
use serde::{de::DeserializeOwned, Serialize};

pub const MAX_LEN: usize = 4096;
/// The key id of documents a device signs with its own key.
const DEVICE_KID: &str = "dev";

/// The public keys of the API server that this build accepts, by key id.
#[derive(Clone, Default)]
pub struct ServerKeys(Vec<(String, sign::PublicKey)>);

impl ServerKeys {
    /// `<kid>:<base64 of the public key>`, several of them separated by spaces.
    pub fn parse(text: &str) -> ResultType<Self> {
        let mut keys = Vec::new();
        for entry in text.split_whitespace() {
            let Some((kid, key)) = entry.split_once(':') else {
                bail!("A pairing key needs the form <kid>:<key>");
            };
            let valid = |c: char| c.is_ascii_alphanumeric() || c == '-' || c == '_';
            if kid.is_empty() || kid == DEVICE_KID || !kid.chars().all(valid) {
                bail!("Invalid id of a pairing key");
            }
            let key = base64::decode(key, base64::Variant::Original)
                .ok()
                .and_then(|key| sign::PublicKey::from_slice(&key))
                .ok_or_else(|| anyhow!("Invalid pairing key {kid}"))?;
            keys.push((kid.to_owned(), key));
        }
        Ok(Self(keys))
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    /// The payload of a document of this type signed by the API server.
    pub(super) fn open<T: DeserializeOwned>(&self, kind: &str, line: &str) -> ResultType<T> {
        open(kind, line, |kid| {
            self.0
                .iter()
                .find_map(|(id, key)| (id == kid).then_some(key))
        })
    }
}

fn open<'a, T: DeserializeOwned>(
    kind: &str,
    line: &str,
    key: impl FnOnce(&str) -> Option<&'a sign::PublicKey>,
) -> ResultType<T> {
    if line.len() > MAX_LEN {
        bail!("Signed document is too long");
    }
    let Some((signed, signature)) = line.rsplit_once('.') else {
        bail!("Not a signed document");
    };
    let mut parts = signed.split('.');
    let (Some(found), Some(kid), Some(payload), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        bail!("Not a signed document");
    };
    if found != kind {
        bail!("Expected a document of type {kind}");
    }
    let key = key(kid).ok_or_else(|| anyhow!("Document signed with an unknown key"))?;
    let signature = sign::Signature::from_bytes(&decode(signature)?)
        .map_err(|_| anyhow!("Invalid length of the signature"))?;
    // Nothing of the payload is looked at before the signature has been checked.
    if !sign::verify_detached(&signature, signed.as_bytes(), key) {
        bail!("Invalid signature");
    }
    Ok(serde_json::from_slice(&decode(payload)?)?)
}

fn decode(text: &str) -> ResultType<Vec<u8>> {
    base64::decode(text, base64::Variant::UrlSafeNoPadding)
        .map_err(|_| anyhow!("Signed document is not valid base64url"))
}

fn sign_with(
    kind: &str,
    kid: &str,
    payload: &impl Serialize,
    key: &sign::SecretKey,
) -> ResultType<String> {
    let encode = |bytes: &[u8]| base64::encode(bytes, base64::Variant::UrlSafeNoPadding);
    let signed = format!("{kind}.{kid}.{}", encode(&serde_json::to_vec(payload)?));
    let signature = sign::sign_detached(signed.as_bytes(), key);
    Ok(format!("{signed}.{}", encode(signature.as_ref())))
}

/// A document signed with the key of this device.
pub(super) fn sign_as_device(
    kind: &str,
    payload: &impl Serialize,
    key: &sign::SecretKey,
) -> ResultType<String> {
    sign_with(kind, DEVICE_KID, payload, key)
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use serde_json::{json, Value};

    /// What the API server does.
    pub fn sign_as_server(kind: &str, payload: &Value, key: &sign::SecretKey) -> String {
        sign_with(kind, "test-1", payload, key).unwrap()
    }

    pub fn open_from_device(kind: &str, line: &str, key: &sign::PublicKey) -> Value {
        open(kind, line, |kid| (kid == DEVICE_KID).then_some(key)).unwrap()
    }

    pub fn server() -> (ServerKeys, sign::SecretKey) {
        let (pk, sk) = sign::gen_keypair();
        let pk = base64::encode(pk, base64::Variant::Original);
        (ServerKeys::parse(&format!("test-1:{pk}")).unwrap(), sk)
    }

    #[test]
    fn a_document_opens_with_its_type_and_key() {
        let (keys, sk) = server();
        let line = sign_as_server("grant1", &json!({"id": "1"}), &sk);
        assert_eq!(keys.open::<Value>("grant1", &line).unwrap()["id"], "1");
        assert!(keys.open::<Value>("pairing1", &line).is_err());
        assert!(server().0.open::<Value>("grant1", &line).is_err());
        assert!(ServerKeys::default()
            .open::<Value>("grant1", &line)
            .is_err());
    }

    #[test]
    fn a_changed_document_does_not_open() {
        let (keys, sk) = server();
        let line = sign_as_server("grant1", &json!({"id": "1"}), &sk);
        let other = sign_as_server("grant1", &json!({"id": "2"}), &sk);
        let parts: Vec<_> = line.split('.').collect();
        let others: Vec<_> = other.split('.').collect();
        for changed in [
            format!("grant1.test-1.{}.{}", others[2], parts[3]),
            format!("grant1.test-1.{}.{}", parts[2], others[3]),
            format!("grant1.test-2.{}.{}", parts[2], parts[3]),
            format!("pairing1.test-1.{}.{}", parts[2], parts[3]),
            format!("grant1.test-1.{}", parts[2]),
            format!("grant1.test-1.{}.", parts[2]),
            format!("{line}."),
            format!(".{line}"),
            format!("{line}="),
            format!("grant1.test-1.x.{}.{}", parts[2], parts[3]),
            String::new(),
        ] {
            assert!(
                keys.open::<Value>("grant1", &changed).is_err(),
                "{}",
                changed
            );
        }
        // A receiver of another type is told apart by the signature, not by the name alone.
        assert!(keys
            .open::<Value>(
                "pairing1",
                &format!("pairing1.test-1.{}.{}", parts[2], parts[3])
            )
            .is_err());
    }

    #[test]
    fn a_long_document_does_not_open() {
        let (keys, sk) = server();
        let line = sign_as_server("grant1", &json!({"id": "1".repeat(MAX_LEN)}), &sk);
        assert!(keys.open::<Value>("grant1", &line).is_err());
    }

    #[test]
    fn a_device_cannot_speak_for_the_server() {
        let (pk, sk) = sign::gen_keypair();
        let line = sign_as_device("grant1", &json!({}), &sk).unwrap();
        assert!(server().0.open::<Value>("grant1", &line).is_err());
        let pk = base64::encode(pk, base64::Variant::Original);
        assert!(ServerKeys::parse(&format!("dev:{pk}")).is_err());
    }

    #[test]
    fn keys_are_read_strictly() {
        let key = |i: u8| base64::encode([i; 32], base64::Variant::Original);
        assert!(ServerKeys::parse("").unwrap().is_empty());
        assert!(ServerKeys::parse("  ").unwrap().is_empty());
        let two = format!("2026-1:{} 2026-2:{}", key(1), key(2));
        assert_eq!(ServerKeys::parse(&two).unwrap().0.len(), 2);
        for wrong in [
            key(1),
            format!(":{}", key(1)),
            format!("a.b:{}", key(1)),
            "2026-1:AAAA".to_owned(),
            "2026-1:".to_owned(),
            format!("2026-1:{} x", key(1)),
        ] {
            assert!(ServerKeys::parse(&wrong).is_err(), "{}", wrong);
        }
    }
}
