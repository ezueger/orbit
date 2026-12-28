//! Updates of a build with its own custom client config. See `docs/update-channel.md`.

use hbb_common::{
    bail,
    chrono::{Local, Timelike},
    config::{Config, Status, HARD_SETTINGS},
    log,
    sodiumoxide::base64,
    ResultType,
};
use serde_json::{json, Value};
use std::{collections::HashMap, path::Path};

/// A computer that is off within `update-hours` waits no longer than this.
const LONGEST_WAIT_SECS: i64 = 3 * 24 * 60 * 60;
/// An installation that did not work is not repeated before this.
const RETRY_INSTALL_SECS: i64 = 20 * 60 * 60;
/// The config an update has replaced, kept for its preset password.
const FORMER_CONFIG: &str = "custom-former.txt";
const STATUS_WAITING_SINCE: &str = "update_waiting_since";
const STATUS_INSTALL_AT: &str = "update_install_at";

/// Whether this build gets its updates from its API server.
pub fn enabled() -> bool {
    crate::common::has_own_config_key() && !keys().is_empty() && releases_url().is_some()
}

fn fixed_setting(name: &str) -> String {
    HARD_SETTINGS
        .read()
        .unwrap()
        .get(name)
        .cloned()
        .unwrap_or_default()
}

/// The keys the metadata of a release may be signed with.
pub fn keys() -> Vec<(String, [u8; 32])> {
    parse_keys(&fixed_setting("update-keys")).unwrap_or_else(|error| {
        log::error!("No updates: {error}");
        Vec::new()
    })
}

fn parse_keys(text: &str) -> ResultType<Vec<(String, [u8; 32])>> {
    let mut keys = Vec::new();
    for entry in text.split_whitespace() {
        let key = entry.split_once(':').and_then(|(id, key)| {
            let key = base64::decode(key, base64::Variant::Original).ok()?;
            Some((id.to_owned(), <[u8; 32]>::try_from(key).ok()?))
        });
        match key {
            Some((id, key)) if !id.is_empty() => keys.push((id, key)),
            _ => bail!("invalid entry in update-keys"),
        }
    }
    Ok(keys)
}

/// Metadata names the package it is for, so that a release of one client never ends up on another.
pub fn package_id() -> String {
    package_id_of(&crate::get_app_name())
}

fn package_id_of(app_name: &str) -> String {
    let valid = |c: char| c.is_ascii_alphanumeric() || c == '.' || c == '-';
    app_name.replace(|c| !valid(c), "-")
}

fn api_server() -> Option<String> {
    if cfg!(any(target_os = "android", target_os = "ios")) {
        return None;
    }
    let server = crate::get_api_server(
        Config::get_option("api-server"),
        Config::get_option("custom-rendezvous-server"),
    );
    (server.starts_with("https://") && !crate::is_public(&server)).then_some(server)
}

fn releases_url() -> Option<String> {
    Some(format!("{}/api/releases", api_server()?))
}

/// Request and address of the question for the latest release.
pub fn version_request() -> Option<(Value, String)> {
    let request = json!({
        "typ": hbb_common::VER_TYPE_RUSTDESK_CLIENT,
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "id": Config::get_id(),
        "version": crate::VERSION,
    });
    Some((request, format!("{}/api/version/latest", api_server()?)))
}

pub fn release_of_page(url: &str) -> ResultType<String> {
    let Some(releases) = releases_url() else {
        bail!("No API server to update from");
    };
    release_below(&releases, url)
}

fn release_below(releases: &str, url: &str) -> ResultType<String> {
    match url
        .strip_prefix(releases)
        .and_then(|rest| rest.strip_prefix("/tag/"))
    {
        Some(release) if is_release(release) => Ok(release.to_owned()),
        _ => bail!("Not a release of the API server: {url}"),
    }
}

/// `1.5.5`, or `1.5.5-2` for the second build on top of it.
fn is_release(release: &str) -> bool {
    let (version, revision) = match release.split_once('-') {
        Some((version, revision)) => (version, Some(revision)),
        None => (release, None),
    };
    let numbers = version.split('.').collect::<Vec<_>>();
    numbers.len() == 3
        && numbers
            .iter()
            .all(|n| n.bytes().all(|b| b.is_ascii_digit()) && n.parse::<u16>().is_ok())
        && revision.map_or(true, |n| matches!(n.as_bytes(), [b'1'..=b'9']))
}

/// Where the files of a release are, with the slash at the end.
pub fn download_prefix(release: &str) -> ResultType<String> {
    match releases_url() {
        Some(releases) => Ok(format!("{releases}/download/{release}/")),
        None => bail!("No API server to update from"),
    }
}

/// The file name in the address of a file, if it is one of a release of the API server.
pub fn file_of_download(url: &str) -> Option<String> {
    file_below(&releases_url()?, url)
}

fn file_below(releases: &str, url: &str) -> Option<String> {
    let rest = url.strip_prefix(releases)?.strip_prefix("/download/")?;
    let (release, file) = rest.split_once('/')?;
    let valid = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    (is_release(release) && !file.starts_with('.') && !file.is_empty() && file.bytes().all(valid))
        .then(|| file.to_owned())
}

/// Whether the client, running on its own, may take this release now. Without one it forgets how
/// long it has been waiting.
pub fn may_update_now(update_url: &str) -> bool {
    if !enabled() {
        return true;
    }
    if update_url.is_empty() {
        Status::set(STATUS_WAITING_SINCE, String::new());
        return true;
    }
    let now = Local::now();
    let mut waiting_since = status_time(STATUS_WAITING_SINCE);
    if !(1..=now.timestamp()).contains(&waiting_since) {
        waiting_since = now.timestamp();
        Status::set(STATUS_WAITING_SINCE, waiting_since.to_string());
    }
    let may = is_time(
        &fixed_setting("update-hours"),
        now.hour(),
        now.timestamp(),
        waiting_since,
        status_time(STATUS_INSTALL_AT),
    );
    if !may {
        log::info!("{update_url} waits for its time");
    }
    may
}

/// Whether there is a release the client has not taken yet.
pub fn is_waiting() -> bool {
    enabled() && status_time(STATUS_WAITING_SINCE) > 0
}

pub fn note_installation() {
    if enabled() {
        Status::set(STATUS_INSTALL_AT, Local::now().timestamp().to_string());
    }
}

/// A package of the channel is public and has no preset password, as whoever has the package could
/// connect with it. The installation keeps the one it has. Called before the package is copied to `dir`.
pub fn keep_password(dir: &Path) -> ResultType<()> {
    let installed = dir.join("custom.txt");
    let former = dir.join(FORMER_CONFIG);
    let Some(config) = read_config(&installed) else {
        return Ok(());
    };
    if preset_password(&config).is_some() {
        std::fs::copy(installed, former)?;
    } else if config.contains_key("password") && former.exists() {
        std::fs::remove_file(former)?;
    }
    Ok(())
}

fn read_config(path: &Path) -> Option<HashMap<String, Value>> {
    crate::common::verify_custom_client(std::fs::read_to_string(path).ok()?.trim())
}

/// Takes the kept password into a config that says nothing about it. An empty one ends it.
pub fn add_kept_password(config: &mut HashMap<String, Value>) {
    if !crate::common::has_own_config_key() || config.contains_key("password") {
        return;
    }
    let former = std::env::current_exe()
        .ok()
        .and_then(|exe| read_config(&exe.with_file_name(FORMER_CONFIG)));
    if let Some((password, salt)) = former.as_ref().and_then(preset_password) {
        config.insert("password".to_owned(), password.clone());
        config.insert("salt".to_owned(), salt.clone());
    }
}

fn preset_password(config: &HashMap<String, Value>) -> Option<(&Value, &Value)> {
    let password = config.get("password")?;
    (password.as_str() != Some("")).then_some((password, config.get("salt")?))
}

fn status_time(name: &str) -> i64 {
    Status::get(name).parse().unwrap_or(0)
}

fn is_time(hours: &str, hour: u32, now: i64, waiting_since: i64, install_at: i64) -> bool {
    if (install_at..install_at.saturating_add(RETRY_INSTALL_SECS)).contains(&now) {
        return false;
    }
    now - waiting_since >= LONGEST_WAIT_SECS || is_within(hours, hour)
}

/// `2-5` is 2:00 to 4:59, `22-4` goes over midnight. Anything else is the whole day.
fn is_within(hours: &str, hour: u32) -> bool {
    let parsed = hours
        .split_once('-')
        .and_then(|(from, to)| Some((from.parse::<u32>().ok()?, to.parse::<u32>().ok()?)));
    match parsed {
        Some((from, to)) if from < to => (from..to).contains(&hour),
        Some((from, to)) if from > to => hour >= from || hour < to,
        _ => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RELEASES: &str = "https://api.example.com/api/releases";
    const DAY: i64 = 24 * 60 * 60;

    #[test]
    fn keys_have_an_id_and_32_bytes() {
        let key = base64::encode([7u8; 32], base64::Variant::Original);
        let keys = parse_keys(&format!("2026-1:{key}  2026-2:{key}")).unwrap();
        assert_eq!(
            keys,
            [("2026-1".to_owned(), [7; 32]), ("2026-2".to_owned(), [7; 32])]
        );
        assert!(parse_keys("").unwrap().is_empty());
        for text in [&key, ":c2hvcnQ=", "a:c2hvcnQ=", &format!(":{key}"), "a:"] {
            assert!(parse_keys(text).is_err(), "{text}");
        }
    }

    #[test]
    fn package_id_has_no_special_characters() {
        assert_eq!(package_id_of("Example-Client"), "Example-Client");
        assert_eq!(package_id_of("Exämple 2"), "Ex-mple-2");
    }

    #[test]
    fn release_is_below_the_api_server() {
        for release in ["1.5.5", "1.5.5-1", "1.5.5-9", "2.10.0"] {
            let url = format!("{RELEASES}/tag/{release}");
            assert_eq!(release_below(RELEASES, &url).unwrap(), release);
        }
        for url in [
            "",
            "https://api.example.com/api/releases/tag/",
            "https://api.example.com/api/releases/tag/1.5",
            "https://api.example.com/api/releases/tag/1.5.5.1",
            "https://api.example.com/api/releases/tag/v1.5.5",
            "https://api.example.com/api/releases/tag/1.5.5-0",
            "https://api.example.com/api/releases/tag/1.5.5-10",
            "https://api.example.com/api/releases/tag/1.5.5/",
            "https://api.example.com/api/releases/tag/1.5.5?a=b",
            "https://api.example.com/api/releases/tag/1.5.+5",
            "https://api.example.com/api/releases/tag/1..5",
            "https://api.example.com/api/releases/download/1.5.5",
            "http://api.example.com/api/releases/tag/1.5.5",
            "https://api.example.com.example.org/api/releases/tag/1.5.5",
        ] {
            assert!(release_below(RELEASES, url).is_err(), "{url}");
        }
    }

    #[test]
    fn revision_counts_as_newer() {
        use hbb_common::get_version_number;
        assert!(get_version_number("1.5.5-1") > get_version_number("1.5.5"));
        assert!(get_version_number("1.5.5-2") > get_version_number("1.5.5-1"));
        assert!(get_version_number("1.5.6") > get_version_number("1.5.5-9"));
    }

    #[test]
    fn download_is_a_file_of_a_release() {
        assert_eq!(
            file_below(
                RELEASES,
                "https://api.example.com/api/releases/download/1.5.5-2/Example-1.5.5-2-x86_64.exe"
            )
            .as_deref(),
            Some("Example-1.5.5-2-x86_64.exe")
        );
        for url in [
            "https://api.example.com/api/releases/download/1.5.5/",
            "https://api.example.com/api/releases/download/1.5.5/..",
            "https://api.example.com/api/releases/download/1.5.5/a/b.exe",
            "https://api.example.com/api/releases/download/1.5.5/a\\b.exe",
            "https://api.example.com/api/releases/download/1.5.5/C:a.exe",
            "https://api.example.com/api/releases/download/1.5.5/a%2fb.exe",
            "https://api.example.com/api/releases/download/1.5.5/a.exe?b",
            "https://api.example.com/api/releases/download/x/a.exe",
            "https://example.org/api/releases/download/1.5.5/a.exe",
        ] {
            assert!(file_below(RELEASES, url).is_none(), "{url}");
        }
    }

    #[test]
    fn updates_within_the_hours() {
        assert!(!is_within("2-5", 1));
        assert!(is_within("2-5", 2));
        assert!(is_within("2-5", 4));
        assert!(!is_within("2-5", 5));
        assert!(is_within("22-4", 23));
        assert!(is_within("22-4", 0));
        assert!(!is_within("22-4", 12));
        for hours in ["", "x", "2", "5-5"] {
            assert!(is_within(hours, 12), "{hours}");
        }
    }

    #[test]
    fn updates_at_any_time_after_three_days() {
        let now = 1_000 * DAY;
        assert!(!is_time("2-5", 12, now, now - 3 * DAY + 1, 0));
        assert!(is_time("2-5", 12, now, now - 3 * DAY, 0));
        assert!(is_time("2-5", 3, now, now, 0));
    }

    #[test]
    fn failed_installation_waits_for_the_next_night() {
        let now = 1_000 * DAY;
        assert!(!is_time("2-5", 3, now, now, now - 60));
        assert!(!is_time("2-5", 12, now, now - 9 * DAY, now - 60));
        assert!(is_time("2-5", 3, now, now, now - 23 * 60 * 60));
        // The clock was wrong.
        assert!(is_time("2-5", 3, now, now, now + DAY));
    }
}
