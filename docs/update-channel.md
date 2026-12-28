# Update channel

A build that verifies its custom client config against its own key cannot take the stock updates: they
would lose its config. It gets its updates from its API server instead, with the mechanism of the stock
client: same metadata, same checks, same installation.

The channel is off unless the signed custom client config has the fixed setting `update-keys` and the API
server is reached over https.

| Fixed setting | |
|---|---|
| `update-keys` | public keys the update metadata may be signed with, `<key id>:<base64>`, separated by spaces |
| `update-hours` | hours of the day, local time, in which the client updates itself: `2-5` is 2:00 to 4:59. Without it any time |

`allow-auto-update` stays what it is, the option of the device. A config that wants updates without a
question sets it in `default-settings`.

Whoever holds a private key of `update-keys` can install software on every device. It belongs on neither
the API server nor a build server. A second key that is never used takes over if the first one is lost.

## API

All paths are below the API server. The client accepts no other address, neither for a release nor for a
file.

`POST /api/version/latest` with `{"typ": "rustdesk-client", "os", "arch", "id", "version"}` answers
`{"url"}`. `os` and `arch` are those of the metadata (`windows`, `linux`, `macos`; `x86_64`, `aarch64`),
`id` lets a server offer a release to some devices first. `url` is
`<api server>/api/releases/tag/<release>`, or empty if there is nothing for this device. The client looks
at the version in it and ignores one that is not newer than its own.

`GET /api/releases/tag/<release>` is a page for people: where to get the release.

`GET /api/releases/download/<release>/<file>` returns a file of the release, or redirects to it.
`rustdesk-update.json` is the metadata, `rustdesk-update.json.sig` its signature.

## Release

`<release>` is the version: `1.5.5`, or `1.5.5-2` for the second build of its own on top of 1.5.5. The
number after the dash goes from 1 to 9 and comes from `BUILD_REVISION` at build time. A build without it is
older than every build with it.

`res/update/generate_update_metadata.py` describes the format of the metadata. In a channel of its own

- `version` and `release_id` are both `<release>`,
- `package_id` is the app name, with `-` for everything but ASCII letters, digits, `.` and `-`,
- `signature_key_id` is one of the ids in `update-keys`,
- the `url` of an artifact is its download address from above.

The package carries its config (`custom.txt`), and that one replaces the config of the installation.

Everybody can download the package, so its config must not have a preset password (`password`, `salt`): the
hash in it is enough to connect. An installation keeps the preset password it has, until a config sets
`password` to an empty text. For new installations there is a package with the password, handed out in another
way.

## When

The installed client on Windows asks 30 seconds after its service has started, then once a day. If there is
something for it, it asks every half hour until it has updated itself:

- within `update-hours`, and never while somebody is connected in either direction,
- at any time once it has known of the release for three days. A computer that is off at night would
  otherwise stay behind forever.

It asks again right before the download, so a release that has been withdrawn is not installed any more.

If the device does not update itself, because `allow-auto-update` is off or the client is not installed, the
main window offers the release. So does the client on Linux and macOS, with a link to the page of the
release.
