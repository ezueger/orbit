//! A grant stands for the password of one connection, and for nothing else.

use super::{display_name, from_base64, Device, ServerKeys, NONCE_LEN};
use hbb_common::{
    bail, protobuf::Enum, rendezvous_proto::control_permissions::Permission, ResultType,
};
use serde_derive::{Deserialize, Serialize};

/// By which right somebody opens the device.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Via {
    Owner,
    Team,
    Support,
}

/// An upper limit: what is not listed is denied, the rest follows the settings of the device.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rights {
    denied: u64,
}

impl Rights {
    /// Names of `ControlPermissions.Permission`. Unknown ones have nothing to allow here.
    pub(super) fn parse(names: &[String]) -> Self {
        let denied = Permission::VALUES
            .iter()
            .filter(|permission| {
                !names
                    .iter()
                    .any(|name| Permission::from_str(name).as_ref() == Some(*permission))
            })
            .fold(0, |mask, permission| mask | bits(*permission, 0b01));
        Self { denied }
    }

    /// The same limit on top of `ControlPermissions.permissions`, two bits for each permission.
    pub fn limit(&self, permissions: u64) -> u64 {
        Permission::VALUES
            .iter()
            .fold(permissions, |all, permission| {
                if self.denied & bits(*permission, 0b01) == 0 {
                    all
                } else {
                    all & !bits(*permission, 0b11) | bits(*permission, 0b01)
                }
            })
    }
}

fn bits(permission: Permission, value: u64) -> u64 {
    value << (permission.value() * 2)
}

/// What the side that controls may let an AI agent do.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct AgentTerms {
    /// It may see the screen.
    pub view: bool,
    /// It may see the screen and use mouse and keyboard.
    pub control: bool,
    /// How long one yes of the user counts, in seconds. 0 for one connection only, less than 0 if
    /// none is needed.
    pub consent: i32,
}

#[derive(Clone, Debug)]
pub struct Grant {
    /// Who connects, for display.
    pub name: String,
    pub via: Via,
    /// What the server calls this grant in its own log.
    pub reference: String,
    pub rights: Rights,
    pub agent: AgentTerms,
}

#[derive(Deserialize)]
struct Payload {
    id: String,
    pk: String,
    nonce: String,
    name: String,
    via: Via,
    #[serde(rename = "ref", default)]
    reference: String,
    rights: Vec<String>,
    #[serde(default)]
    agent_control: bool,
    #[serde(default)]
    agent_view: bool,
    #[serde(default)]
    agent_consent: i32,
}

impl Grant {
    /// `nonce` is the number this device sent on this very connection. That it is used up
    /// afterwards is up to the caller.
    pub fn open(
        keys: &ServerKeys,
        line: &str,
        device: Device,
        nonce: &[u8; NONCE_LEN],
    ) -> ResultType<Self> {
        let payload: Payload = keys.open("grant1", line)?;
        device.check_id(&payload.id)?;
        if !device.has_key(&payload.pk)? {
            bail!("Grant is for another key of this device");
        }
        if from_base64(&payload.nonce)? != nonce {
            bail!("Grant is for another connection");
        }
        Ok(Self {
            name: display_name(&payload.name),
            via: payload.via,
            reference: payload.reference,
            rights: Rights::parse(&payload.rights),
            agent: AgentTerms {
                view: payload.agent_view || payload.agent_control,
                control: payload.agent_control,
                consent: payload.agent_consent,
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::super::{
        document::tests::{server, sign_as_server},
        to_base64,
    };
    use super::*;
    use serde_json::{json, Value};

    const NONCE: [u8; NONCE_LEN] = [7; NONCE_LEN];
    const DEVICE: Device = Device {
        id: "123456789",
        pk: &[1; 32],
    };

    fn payload() -> Value {
        json!({
            "id": "123456789",
            "pk": to_base64([1; 32]),
            "nonce": to_base64(NONCE),
            "name": "Jane",
            "via": "team",
            "ref": "01-a",
            "rights": ["keyboard", "file", "something_new"],
            "added_later": true,
        })
    }

    #[test]
    fn a_grant_is_for_one_device_key_and_connection() {
        let (keys, sk) = server();
        let open = |payload: &Value| {
            Grant::open(
                &keys,
                &sign_as_server("grant1", payload, &sk),
                DEVICE,
                &NONCE,
            )
        };
        let grant = open(&payload()).unwrap();
        assert_eq!((grant.name.as_str(), grant.via), ("Jane", Via::Team));
        assert_eq!(grant.reference, "01-a");
        assert_eq!(grant.agent, AgentTerms::default());
        for (members, view, control, consent) in [
            (json!({"agent_control": true}), true, true, 0),
            (json!({"agent_view": true}), true, false, 0),
            (json!({"agent_view": true, "agent_consent": -1}), true, false, -1),
            (json!({"agent_control": true, "agent_view": true, "agent_consent": 60}), true, true, 60),
        ] {
            let mut for_agents = payload();
            for_agents
                .as_object_mut()
                .unwrap()
                .extend(members.as_object().unwrap().clone());
            assert_eq!(
                open(&for_agents).unwrap().agent,
                AgentTerms { view, control, consent }
            );
        }
        for (member, value) in [
            ("id", json!("987654321")),
            ("id", json!("")),
            ("pk", json!(to_base64([2; 32]))),
            ("pk", json!("")),
            ("nonce", json!(to_base64([8; NONCE_LEN]))),
            ("nonce", json!("")),
            ("via", json!("somebody")),
            ("rights", Value::Null),
        ] {
            let mut changed = payload();
            changed[member] = value;
            assert!(open(&changed).is_err(), "{}", member);
        }
        let nobody = Device { id: "", pk: &[] };
        let mut empty = payload();
        empty["id"] = json!("");
        empty["pk"] = json!("");
        let line = sign_as_server("grant1", &empty, &sk);
        assert!(Grant::open(&keys, &line, nobody, &NONCE).is_err());
    }

    #[test]
    fn rights_only_take_away() {
        let rights = Rights::parse(&["keyboard".to_owned(), "file".to_owned()]);
        let enable_all = Permission::VALUES
            .iter()
            .fold(0, |mask, permission| mask | bits(*permission, 0b10));
        let state = |mask: u64, permission: Permission| mask >> (permission.value() * 2) & 0b11;
        // Nothing was set: what is listed stays unset and so follows the device.
        assert_eq!(state(rights.limit(0), Permission::keyboard), 0);
        assert_eq!(state(rights.limit(0), Permission::audio), 1);
        assert_eq!(state(rights.limit(enable_all), Permission::file), 2);
        assert_eq!(state(rights.limit(enable_all), Permission::terminal), 1);
        // What was denied before stays denied.
        let deny_file = bits(Permission::file, 0b01);
        assert_eq!(state(rights.limit(deny_file), Permission::file), 1);

        let all: Vec<_> = Permission::VALUES
            .iter()
            .map(|permission| format!("{permission:?}"))
            .collect();
        assert_eq!(Rights::parse(&all).limit(enable_all), enable_all);
        assert_eq!(Rights::parse(&all), Rights::default());
        let nothing = Rights::parse(&[]).limit(enable_all);
        assert!(Permission::VALUES
            .iter()
            .all(|permission| state(nothing, *permission) == 1));
    }
}
