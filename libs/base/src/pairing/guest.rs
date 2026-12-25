//! A password for a limited time that the server hands to the device.

use super::{from_base64, Device, Rights, ServerKeys};
use hbb_common::{
    anyhow::anyhow,
    bail,
    sodiumoxide::crypto::{sealedbox, sign},
    ResultType,
};
use serde_derive::Deserialize;
use std::time::{Duration, Instant};

/// Kept in memory only. After a restart the server hands out what is still valid.
#[derive(Default)]
pub struct GuestAccess {
    seq: u64,
    password: Option<Password>,
}

struct Password {
    text: String,
    received: Instant,
    ttl: Duration,
    rights: Rights,
}

#[derive(Deserialize)]
struct Payload {
    id: String,
    pk: String,
    seq: u64,
    #[serde(rename = "box", default)]
    sealed: String,
    ttl: u64,
    #[serde(default)]
    rights: Vec<String>,
}

#[derive(Deserialize)]
struct Content {
    password: String,
}

impl GuestAccess {
    pub fn seq(&self) -> u64 {
        self.seq
    }

    pub fn apply(
        &mut self,
        keys: &ServerKeys,
        line: &str,
        device: Device,
        key: &sign::SecretKey,
    ) -> ResultType<()> {
        let payload: Payload = keys.open("guest1", line)?;
        device.check_id(&payload.id)?;
        if !device.has_key(&payload.pk)? {
            bail!("Guest access is for another key of this device");
        }
        if payload.seq <= self.seq {
            return Ok(());
        }
        // From here on the former password is over, whatever becomes of the new one.
        self.seq = payload.seq;
        self.password = None;
        if payload.ttl == 0 {
            return Ok(());
        }
        let Content { password } = serde_json::from_slice(&open_box(&payload.sealed, key)?)
            .map_err(|_| anyhow!("Invalid content of the guest access"))?;
        if password.is_empty() {
            bail!("Guest access without a password");
        }
        self.password = Some(Password {
            text: password,
            received: Instant::now(),
            ttl: Duration::from_secs(payload.ttl),
            rights: Rights::parse(&payload.rights),
        });
        Ok(())
    }

    /// The password that is valid now, and what it opens.
    pub fn password(&self) -> Option<(&str, Rights)> {
        self.password
            .as_ref()
            .filter(|password| password.received.elapsed() < password.ttl)
            .map(|password| (password.text.as_str(), password.rights))
    }

    pub fn withdraw(&mut self) {
        self.password = None;
    }
}

fn open_box(sealed: &str, key: &sign::SecretKey) -> ResultType<Vec<u8>> {
    let invalid = |_| anyhow!("Guest access is sealed for another key");
    let pk = sign::ed25519::to_curve25519_pk(&key.public_key()).map_err(invalid)?;
    let sk = sign::ed25519::to_curve25519_sk(key).map_err(invalid)?;
    sealedbox::open(&from_base64(sealed)?, &pk, &sk).map_err(invalid)
}

#[cfg(test)]
mod tests {
    use super::super::{
        document::tests::{server, sign_as_server},
        to_base64,
    };
    use super::*;
    use serde_json::json;

    struct Setup {
        keys: ServerKeys,
        server: sign::SecretKey,
        pk: sign::PublicKey,
        sk: sign::SecretKey,
        guest: GuestAccess,
    }

    impl Setup {
        fn new() -> Self {
            let (keys, server) = server();
            let (pk, sk) = sign::gen_keypair();
            Self {
                keys,
                server,
                pk,
                sk,
                guest: GuestAccess::default(),
            }
        }

        fn apply(&mut self, seq: u64, ttl: u64, password: &str, to: &sign::PublicKey) -> bool {
            let content = json!({ "password": password }).to_string();
            let to = sign::ed25519::to_curve25519_pk(to).unwrap();
            let line = sign_as_server(
                "guest1",
                &json!({
                    "id": "1",
                    "pk": to_base64(self.pk),
                    "seq": seq,
                    "box": to_base64(sealedbox::seal(content.as_bytes(), &to)),
                    "ttl": ttl,
                    "rights": ["keyboard"],
                }),
                &self.server,
            );
            let device = Device {
                id: "1",
                pk: self.pk.as_ref(),
            };
            self.guest
                .apply(&self.keys, &line, device, &self.sk)
                .is_ok()
        }

        fn password(&self) -> Option<&str> {
            self.guest.password().map(|(password, _)| password)
        }
    }

    #[test]
    fn a_guest_password_is_replaced_and_withdrawn() {
        let mut setup = Setup::new();
        let pk = setup.pk;
        assert!(setup.password().is_none());
        assert!(setup.apply(3, 60, "first", &pk));
        assert_eq!(setup.password(), Some("first"));
        // An old one changes nothing.
        assert!(setup.apply(3, 60, "again", &pk));
        assert!(setup.apply(2, 0, "", &pk));
        assert_eq!(setup.password(), Some("first"));
        assert!(setup.apply(4, 60, "second", &pk));
        assert_eq!(setup.password(), Some("second"));
        assert!(setup.apply(5, 0, "", &pk));
        assert!(setup.password().is_none());
        assert_eq!(setup.guest.seq(), 5);
        assert!(setup.apply(6, 60, "third", &pk));
        setup.guest.withdraw();
        assert!(setup.password().is_none());
        assert_eq!(setup.guest.seq(), 6);
    }

    #[test]
    fn a_guest_password_ends_with_its_time() {
        let mut setup = Setup::new();
        let pk = setup.pk;
        assert!(setup.apply(1, 60, "guest", &pk));
        let password = setup.guest.password.as_mut().unwrap();
        password.ttl = Duration::from_millis(1);
        std::thread::sleep(Duration::from_millis(5));
        assert!(setup.password().is_none());
        assert!(setup.apply(2, u64::MAX, "guest", &pk));
        assert_eq!(setup.password(), Some("guest"));
    }

    #[test]
    fn a_box_for_somebody_else_only_ends_the_former_password() {
        let mut setup = Setup::new();
        let (pk, other) = (setup.pk, sign::gen_keypair().0);
        assert!(setup.apply(1, 60, "guest", &pk));
        assert!(!setup.apply(2, 60, "guest", &other));
        assert!(setup.password().is_none());
        assert!(!setup.apply(3, 60, "", &pk));
        assert!(setup.password().is_none());
    }
}
