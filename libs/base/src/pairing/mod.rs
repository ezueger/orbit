//! A device can belong to an account of the API server. The server signs whose it is and who may
//! open it; this module checks what it signed and keeps what the device has to remember.
//! The contract is written down in `docs/pairing.md`.

mod document;
mod grant;
mod guest;
mod state;

pub use document::ServerKeys;
pub use grant::{AgentTerms, Grant, Rights, Via};
pub use guest::GuestAccess;
pub use state::{Auth, Ending, Owner, State, Status};

use hbb_common::{anyhow::anyhow, bail, sodiumoxide::base64, ResultType};

/// The length of every random number this protocol uses.
pub const NONCE_LEN: usize = 32;

/// What a signed document has to name to be meant for this device.
#[derive(Clone, Copy)]
pub struct Device<'a> {
    pub id: &'a str,
    pub pk: &'a [u8],
}

impl Device<'_> {
    fn check_id(&self, id: &str) -> ResultType<()> {
        if self.id.is_empty() || self.id != id {
            bail!("Signed document is for another device");
        }
        Ok(())
    }

    fn has_key(&self, pk: &str) -> ResultType<bool> {
        Ok(!self.pk.is_empty() && from_base64(pk)? == self.pk)
    }
}

fn from_base64(text: &str) -> ResultType<Vec<u8>> {
    base64::decode(text, base64::Variant::Original).map_err(|_| anyhow!("Invalid base64"))
}

fn to_base64(bytes: impl AsRef<[u8]>) -> String {
    base64::encode(bytes, base64::Variant::Original)
}

/// Names are chosen by their account and shown on the device next to words of its own, so they
/// must not be able to rearrange what stands around them.
pub fn display_name(name: &str) -> String {
    const MAX_CHARS: usize = 100;
    let reorders = |c: char| matches!(c, '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}');
    name.chars()
        .filter(|c| !c.is_control() && !reorders(*c))
        .take(MAX_CHARS)
        .collect::<String>()
        .trim()
        .to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_cannot_rearrange_its_surroundings() {
        assert_eq!(display_name(" Jane\n\u{202e}Doe\u{200b} "), "JaneDoe");
        assert_eq!(display_name("Zoë 李"), "Zoë 李");
        assert_eq!(display_name(&"x".repeat(500)).len(), 100);
    }
}
