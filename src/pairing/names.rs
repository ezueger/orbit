//! What a device is called. Whoever pairs one gives it a name, and the clients that may open it
//! call it so: people recognize their devices by the name, not by the id.

use base::pairing::display_name;
use std::collections::HashMap;

/// What a device is called in the lists and window titles of this client.
const OPTION_ALIAS: &str = "alias";
/// What the API server called it last.
const OPTION_NAME: &str = "pairing-name";

/// Calls the device as the API server does, unless the user has renamed it here.
pub fn learn(options: &mut HashMap<String, String>, name: &str) {
    let name = display_name(name);
    let last = options.get(OPTION_NAME);
    if name.is_empty() || last == Some(&name) {
        return;
    }
    let alias = options.get(OPTION_ALIAS).filter(|alias| !alias.is_empty());
    if alias.is_none() || alias == last {
        options.insert(OPTION_ALIAS.to_owned(), name.clone());
    }
    options.insert(OPTION_NAME.to_owned(), name);
}

/// The user of this client has named the device for everybody. Whoever left it at the host name,
/// which the question begins with, has not: what the device is called here stays.
pub fn give(options: &mut HashMap<String, String>, name: &str, hostname: &str) {
    if display_name(name) != display_name(hostname) {
        options.remove(OPTION_ALIAS);
        options.remove(OPTION_NAME);
    }
    learn(options, name);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_device_follows_its_name_until_it_is_renamed_here() {
        let mut options = HashMap::new();
        let alias = |options: &HashMap<String, String>| options.get(OPTION_ALIAS).cloned();
        learn(&mut options, "");
        assert!(options.is_empty());
        learn(&mut options, "Left");
        assert_eq!(alias(&options).as_deref(), Some("Left"));
        learn(&mut options, "Right");
        assert_eq!(alias(&options).as_deref(), Some("Right"));

        options.insert(OPTION_ALIAS.to_owned(), "Mine".to_owned());
        learn(&mut options, "Middle");
        assert_eq!(alias(&options).as_deref(), Some("Mine"));

        give(&mut options, " Ours\n", "MEDIA-1");
        assert_eq!(alias(&options).as_deref(), Some("Ours"));
        learn(&mut options, "Theirs");
        assert_eq!(alias(&options).as_deref(), Some("Theirs"));

        // Whoever removes the name here wants to see the id.
        options.remove(OPTION_ALIAS);
        learn(&mut options, "Theirs");
        assert_eq!(alias(&options), None);
    }

    #[test]
    fn the_host_name_does_not_replace_a_name_given_here() {
        let mut options = HashMap::new();
        let alias = |options: &HashMap<String, String>| options.get(OPTION_ALIAS).cloned();
        give(&mut options, "MEDIA-1", "MEDIA-1");
        assert_eq!(alias(&options).as_deref(), Some("MEDIA-1"));
        learn(&mut options, "Left");
        give(&mut options, "MEDIA-1", "MEDIA-1");
        assert_eq!(alias(&options).as_deref(), Some("MEDIA-1"));

        options.insert(OPTION_ALIAS.to_owned(), "Mine".to_owned());
        give(&mut options, " MEDIA-1 ", "MEDIA-1");
        assert_eq!(alias(&options).as_deref(), Some("Mine"));
        give(&mut options, "Right", "MEDIA-1");
        assert_eq!(alias(&options).as_deref(), Some("Right"));
    }
}
