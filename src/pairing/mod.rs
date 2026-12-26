//! Devices that belong to an account of the API server. See `docs/pairing.md`.

pub mod client;
#[cfg(not(target_os = "ios"))]
pub mod host;
#[cfg(not(target_os = "ios"))]
pub mod local;
pub mod names;

use base::pairing::ServerKeys;
use hbb_common::config;

const LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);

/// The keys of the API server come with the signed configuration of the build. Without them
/// nothing of this module does anything.
fn keys() -> ServerKeys {
    let keys = config::HARD_SETTINGS
        .read()
        .unwrap()
        .get("pairing-keys")
        .cloned()
        .unwrap_or_default();
    ServerKeys::parse(&keys).unwrap_or_else(|error| {
        hbb_common::throttled_log!(LOG_INTERVAL, error, "Pairing is off: {error}");
        ServerKeys::default()
    })
}

pub fn enabled() -> bool {
    !keys().is_empty()
}
