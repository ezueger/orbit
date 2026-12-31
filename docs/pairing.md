# Pairing

A device can belong to an account of the API server. Whoever the server lets in then opens the device
without knowing its password, and the password a build came with is off.

In the user interface this is called "Grant easy access". It does not sign anybody in: a device belongs to an
account whether or not somebody is signed in on it.

This is the contract between client and API server. The client only knows a server that signs whom a
device belongs to and who may connect. Which accounts these are is the business of the server.

The feature is off unless the build has the fixed setting `pairing-keys` (see
`res/custom-client/generate_custom_client.py`) with the public keys of the server.

| | |
|---|---|
| `libs/base/src/pairing` | documents, grants and the state of a device, without I/O |
| `src/pairing/host.rs` | the side that is controlled |
| `src/pairing/client.rs` | the side that controls |

## Documents

One line of text, at most 4096 characters:

```
<type>.<kid>.<payload>.<signature>
```

- `type` names format and version: `pairing1`, `grant1`, `guest1` from the server, `pairreq1`, `release1`
  from a device. A receiver takes only the type it expects at that place.
- `kid` names the key: one of `pairing-keys`, or `dev` for the key of the device.
- `payload` is a JSON object, base64url without padding. Unknown members are ignored.
- `signature` is Ed25519 over everything before the last dot, base64url without padding. It is checked
  before the payload is decoded.

Keys, nonces and other binary members are standard base64.

`signed_id_pk` is what the rendezvous server returns for a device: its id and public key (`IdPk`), signed
with the key of the rendezvous server. The API server believes nobody else about the key of a device.

**Only in an encrypted session with a verified key.** A client that cannot verify the other side may go
on unencrypted. Whoever sits in between could have a grant issued for a session of their own. Therefore
the side that controls asks for a grant or a pairing only if the session is encrypted for the very key in
the `signed_id_pk` it sends, and a device takes part only in an encrypted session.

## Connecting with a grant

1. The device sends 32 random bytes with its password challenge (`Hash.grant_nonce`).
2. The other side, if its user is signed in, calls `POST /api/orbit/connect` with
   `{"id", "signed_id_pk", "nonce", "accept_new_key"}` and gets `{"grant": "grant1.…", "name"}`. `name` is
   what the device is called (see "The name").
3. The grant goes out in `LoginRequest.connection_grant`. If the client knows a password too, it sends
   both, and the device tries the grant first.

`409 key_changed` means that the server knows the device with another key. The user decides, as with
ssh. The call is repeated with `accept_new_key: true`, and once the remote desktop shows, the client offers
to pair the device again. Tunnels and builds without the Flutter interface cannot ask and go on with
passwords, as the client does on any other error. If the server does not answer at all, the session goes
without grants for a minute.

`grant1`:

| Member | |
|---|---|
| `id`, `pk`, `nonce` | the device, its public key, its random number. The device takes only its own |
| `name` | who connects, for display |
| `via` | by which right: `owner`, `team` or `support`. The device shows it in its own words |
| `ref` | id of the entry in the log of the server |
| `rights` | names of `ControlPermissions` in lower case with underscores. An upper limit: what is missing is denied, the rest follows the settings of the device |
| `agent_control` | whether an AI agent may control the device in this session (see "AI agents"). Missing means no |
| `agent_view` | whether an AI agent may see the screen. `agent_control` includes it. Missing means no |
| `agent_consent` | for how many seconds one yes of the user counts for an agent: `0` or missing for one connection, `-1` if the user need not be asked |

The number ends with its first use, with the connection and after two minutes. No clock is needed.

A grant stands for the password and nothing else. Two-factor code, address whitelist and confirmation by
click stay in force. A trusted device does not replace the two-factor code here.

### AI agents

An MCP client on the computer of the user can control a device through this client, if the user has switched the MCP
server on and agrees to the connection. In a build with `pairing-keys` the API server has a say, too: an agent gets
the input of a session only if its grant has `agent_control`, the screen only if it has `agent_view` or `agent_control`,
and either only if the device has let the user in with that very grant. A session that began with a password or by a click
is not enough, and neither is an unsigned answer: the client checks the grant as the device does.

With `agent_view` alone the agent watches: it gets screenshots, and mouse and keyboard stay with the user.

`agent_consent` says how often the user is asked before an agent opens the device:

- A yes that counts longer than one connection is for this device and for what was asked, watching or control. It is kept
  in memory only and never counts for more than 24 hours. Without a window the client goes on hidden while such a yes
  counts or an MCP client is connected.
- The user is always asked if they opened the session themselves, or have taken it back from the agent. Taking it back also
  ends a yes that still counted.
- To ask the right question before there is a session, the client reads the same three members, unsigned, from `agent` in
  the answer of `/api/orbit/device`. Without them it asks for control of one connection. What counts is the grant: if it
  gives less than the user agreed to, the agent gets less, and if it wants a question that nobody was asked, the agent
  loses the session until the user agrees.

For which devices and accounts that is, is up to the server. The client says so each time a session begins, so a change
counts from the next connection on, and a reconnect asks again. A session that is not open to agents stays open for the
user. The agent reads `not_allowed` as its state, and why.

A session that began with a grant or a guest password cannot switch sides: the session that comes back
begins without a login and would know neither the limits nor the end of the access. The client says so
itself where it knows that it got in with a grant.

## Pairing

The device tells in `LoginResponse` how the session began (`session_auth`) and whether it is paired. The
client offers a pairing in a remote desktop session that began with a permanent password or a grant.

1. `POST /api/orbit/pair/start` with `{"id", "signed_id_pk"}` returns
   `{"mode", "nonce", "team", "name", "pending"}`.
   `mode` is `pair`, or `renew` if the device belongs to somebody already and only its key is new. `team` is
   the team the device can be shared with, or `null`. `name` is what the device is called, for `renew` only,
   else `null`. `pending` is what an earlier pairing of this account
   still waits for (see below), or `null`; the client does not offer the pairing again then.
2. The client sends the nonce to the device (`Misc.pairing.start`), which answers with `pairreq1`:
   `id`, `uuid`, `nonce`, `auth` and `seq`, the highest running number it has seen. `auth` is
   `permanent_password`, `grant`, `one_time_password` or `approval`, or `local` without a session (see
   below). What each is good for is up to the server; whoever was let in once should not leave as the
   owner.
3. `POST /api/orbit/pair/complete` with `{"nonce", "request", "share_with_team", "name"}` returns
   `{"pairing": "pairing1.…"}`, which the client passes on (`Misc.pairing.document`), or `{"pending"}`.

The server may want somebody's yes before the device gets an owner. Then it answers with `pending` instead of
a document: `confirmation` if the account has to confirm an e-mail, `owner` if the previous owner has to agree.
Until then nothing changes on the device, and the preset password stays on. After the yes the device gets the
document with a heartbeat. It takes it although the request may be days old, because it remembers the last eight
requests it signed (`req`).

`pairing1`:

| Member | |
|---|---|
| `id`, `pk` | the device and its public key |
| `seq` | running number, higher with every change of what the document says |
| `state` | `paired`, `released` or `released_at_device`, which confirms a release on the device |
| `owner` | `{"ref", "name", "team"}`, `null` when released. `team` is the name of the team the owner shares the device with, `null` without one. Names are for display only |
| `name` | what the owner calls the device, for display. `null` when released |
| `req` | the nonce of the last pairing request, or `null` |

The device takes the document from the session or from a heartbeat, whichever comes first:

1. Signature, type and `id` have to fit and `seq` has to be higher than the stored one.
2. From the first valid document on the preset password is off for good. A password set on the device and
   the one-time password stay valid. The preset password cannot be set as the password of the device:
   while it is on, setting it removes the password of the device, and once it is off the device refuses it.
3. If `pk` is not its key, it stores `seq` and nothing else: it lost its configuration and has to be
   paired again.
4. After a release on the device only a document counts whose `req` answers a request signed since then.
5. Sessions that began with a grant of the owner or the team end when the owner changes or the device is
   released, those of the team also when `team` is `null`. After a release on the device all sessions with a grant end.

The state is in `<app name>_pairing.json` next to the configuration. If the file cannot be read, the preset
password stays off and the server sends the rest again. On Linux and macOS each profile has its own file.
Installing a copy that ran without installation takes its file along.

### The name

People recognize their devices by a name, not by the id. Whoever pairs one has to give it a name. The field
starts with the host name of the device, and the pairing cannot be confirmed while it is empty. A device that is
only paired again (`renew`) keeps its name: the client shows it and sends none.

- The server keeps up to 100 characters, answers `422` if the name is empty, and takes the host name from a
  client that sends none.
- The device gets the name with `pairing1` and shows it in its main window.
- Every client that connects gets it with the grant and uses it as the name of the device in its lists and
  window titles (`alias` in the options of the device). A new name replaces the old one, but not one that the
  user of this client has given the device (`pairing-name` holds what the server said last). Whoever pairs the
  device under another name than its host name has named it here too.
- In the list of accessible devices it is `info.name`, next to `info.hostname`.

In the same list `device_group_names` may hold several device groups, for example one for the devices of the user and one
for those shared with others. The client shows the device in all of them. Without it `device_group_name` counts.

### The account

The user object of the sign-in and of `/api/currentUser` may have two more texts for the menu next to the window buttons:
`plan`, shown as it is, and `profile_url`, the page of the server for the account. It is opened in the browser, and only
with `https`. Without them the menu shows the name of the account and the way to sign out.

### The properties

The menu of a device in the lists ends with its properties. A client that is signed in asks for them with
`POST /api/orbit/device` and `{"id"}`:

```json
{
  "name": "Left", "may_change": true, "team": "ACME", "shared_with_team": true, "manage_url": "https://…",
  "details": [
    { "name": "Operating system", "value": "Windows 11 Pro" },
    { "name": "Permanent password", "value": true },
    { "name": "Last seen", "time": 1798495200 }
  ]
}
```

- `details` are shown one below the other as they come. `value` is a text, or `true` or `false` for yes and no, `time` is in
  Unix seconds. The names are translated if the client knows them. Next to the folders stand only `Owner` and, while
  the device is offline, `Last seen`, together with `hostname` and `username` from the list of devices.
- `team` is the team the owner shares the device with or, for the owner, could share it with. `null` without one.
- With `may_change` the name and the sharing can be changed: `POST /api/orbit/device/change` with `{"id", "name",
  "share_with_team"}`, only what has changed. The answer is the same as above.
- `agent` says what an AI agent may do with the device, unsigned (see "AI agents").
- `manage_url` is the page of the server for this device, for all that the client cannot do. It is opened in the
  browser, and only with `https`.
- A refusal has a `message`. If the server does not know the device or the request, the client shows what stands in
  its list.

### Folders

A server may keep the devices in folders. The client asks for them after the list of accessible devices, with
`GET /api/orbit/folders`:

```json
{
  "manage_url": "https://…",
  "places": [
    { "place": "own", "name": "", "folders": [{ "folder": "f1", "name": "Dome", "may_delete": true }], "contacts": [] },
    { "place": "team", "name": "ACME", "folders": [],
      "contacts": [{ "contact": "c1", "id": "123456789", "name": "Workshop", "folder": "" }] }
  ]
}
```

- A place is a list that others see (`team`) or only the user (`own`). It has one level of folders. `folder` and
  `contact` are ids of the server that mean nothing to the client.
- A contact is a device without easy access, noted with its id and a name. It asks for a password like any other.
- In the list of accessible devices every device has its `place` and its `folder`, empty without one, and `own` if it
  belongs to the user. So a device is in exactly one folder.
- With this answer the slim list shows places and folders as a tree. Every other view, and a server that answers
  `404`, has the list as before.

Changes are `POST` requests. Those for folders and contacts answer with the document above:

| Request | |
|---|---|
| `/api/orbit/folder/save` | `{"place", "name"}` for a new folder, `{"folder", "name"}` for another name |
| `/api/orbit/folder/delete` | `{"folder"}`. What is in it stays, without a folder |
| `/api/orbit/contact/save` | `{"place", "folder", "id", "name"}`, with `contact` for one that exists |
| `/api/orbit/contact/delete` | `{"contact"}` |
| `/api/orbit/device/change` | takes `folder`, too. With another place also `share_with_team`, because the place decides who has the device |

The client asks before a device or a contact changes its place. What is allowed is up to the server: a refusal has a
`message`, the client shows it and asks for the list again.

### At the device

A device that belongs to nobody offers the pairing in its main window, on Windows only once the program is installed. Whoever can unlock the security
settings and has an account pairs it with the same two calls, without a session. Somebody who is not signed in
signs in for this one step, and the client signs out again whatever comes of it (`temporary-sign-in` in the
local options, which the next start obeys if the program ends before). Signing out ends the token at the server.
An account that stays signed in would open other devices from a computer that may be somebody else's. The same
goes for the browser: the client sends `"once": true` with `POST /api/oidc/auth`, and the server ends the session
it opened there. If the browser is the only way to sign in, it opens without a dialog in between, and the main window
says what it waits for.

- The device gets its own `signed_id_pk`. It sends the rendezvous server a `RequestRelay` for its own id
  and answers the request it then receives with a `RelayResponse` that names its id. The server adds the
  signed `IdPk` to that answer and passes it back. Nobody connects to a relay. A device that the request
  does not reach, because it is not registered over UDP, is paired from a session.
- `auth` in `pairreq1` is `local`.
- If the pairing was just ended here, `pair/start` carries the `release1` for it in `release`. The server
  would otherwise not know before the next heartbeat.

While another computer controls the device nobody grants or ends easy access in its main window, not even the
user in front of it: the process that holds the key refuses both, and nothing tells the two apart there. A
session without control, such as a file transfer, does not count. What the API server decides still arrives, and
the pairing from a session (above) stays possible.

## Release

The main window shows whom the device belongs to, the team it is shared with and its name. The server can release a device; the device learns it
with the next heartbeat. On the device somebody who can unlock the security settings ends the pairing, unless the device is being controlled: the device refuses every grant at once and sends
`release1` with `{"id", "seq"}` in each heartbeat until a document confirms it. Only a new pairing ends
that state, from a session that began with a permanent password or at the device.

## Heartbeat

`POST /api/heartbeat` carries

```json
{ "pairing": { "seq": 7, "guest_seq": 2, "own_password": true, "release": "release1.…" } }
```

`own_password` tells whether a password was set on the device. If the server has a higher number, it
answers with `{"pairing": "pairing1.…"}`, and for guests with `{"guest": "guest1.…"}`.

While a pairing waits for somebody's yes, every answer carries `{"pairing_pending": "confirmation"}` or
`{"pairing_pending": "owner"}` (see `pending` above), and the main window shows it. An answer without it means
that nothing waits. It is for display only.

`guest1` is a password for a limited time that the owner hands to anybody, also to users of another
client:

| Member | |
|---|---|
| `id`, `pk`, `seq` | the device, its key, a running number of its own |
| `box` | libsodium sealed box to the key of the device converted to X25519. In it `{"password"}` |
| `ttl` | seconds from receipt, `0` withdraws |
| `rights` | as in a grant |

The device keeps one such password, in memory only. It counts as `one_time_password`.

## Errors

`{"error": "<code>", "message": "<text>"}`. The client acts on `key_changed` and `unauthenticated` and shows
the text of the others where the user asked for something.
