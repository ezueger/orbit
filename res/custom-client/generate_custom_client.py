#!/usr/bin/env python3
"""Signs the custom client config that a build ships as custom.txt.

custom.txt is the base64 of an Ed25519 signed message: the 64 byte signature
followed by the config as JSON. The client verifies it against the public key
it was built with (CUSTOM_CLIENT_ED25519_PUBLIC_KEY at build time) and ignores
the file when the signature does not match.

The config is a JSON object:

  app-name            name of the client: letters, digits and hyphens, as the
                      client puts it into file names and shell commands
  default-settings    object of options the user can change
  override-settings   object of options the user cannot change
  any other key       a fixed setting of the build; its value must be a string

All option values are strings. The server a build talks to goes into
default-settings or override-settings as custom-rendezvous-server, key,
api-server and relay-server.

The client shows these fixed settings as links, each an https address:

  source-url          where to get the source code of the build
  privacy-url         privacy statement
  website-url         website

It shows this one on its About page and where Windows lists the installed
programs:

  manufacturer        name of the company, without characters a shell command
                      or a resource script gives a meaning to

And these as switches:

  websocket-fallback  Y lets the client go to its servers over wss on its own
                      when the native ports are blocked; it needs a server
                      name, not an address, and an api-server with https
  server-side-passwords
                      Y keeps no peer password on the machine: a remembered
                      password goes to the user's address book, and the API
                      server answers a peer's challenge for the signed-in user
  ab-refresh-interval seconds after which the address books are pulled again,
                      60 at least; without it only when the user asks
  pairing-keys        the keys the API server signs with: <kid>:<base64> of an
                      Ed25519 public key, several separated by spaces. With
                      them a device can belong to an account, see
                      docs/pairing.md
  update-keys         the keys update metadata is signed with, written like
                      pairing-keys. With them the client gets its updates from
                      the API server, see docs/update-channel.md
  update-hours        hours of the day in which it updates itself: 2-5

sign --default KEY=VALUE adds a fixed setting the config does not set itself;
a build uses it to name its own source.
"""
import argparse
import base64
import binascii
import json
import os
import re
import sys
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

SEED_ENV = "CUSTOM_CLIENT_ED25519_SEED"
PUBLIC_KEY_ENV = "CUSTOM_CLIENT_ED25519_PUBLIC_KEY"
CONFIG_ENV = "CUSTOM_CLIENT_CONFIG"
SIGNATURE_SIZE = 64
PASSWORD_KEYS = ("password", "salt")
SETTINGS_KEYS = ("default-settings", "override-settings")
APP_NAME_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*\Z")
URL_KEYS = ("source-url", "privacy-url", "website-url")
URL_PATTERN = re.compile(r"https://[^\s\"<>\\]+\Z")
MANUFACTURER_PATTERN = re.compile(r"[^\s\"<>\\&|^%](?:[^\"<>\\&|^%\x00-\x1f]*)\Z")
PAIRING_KID_PATTERN = re.compile(r"[A-Za-z0-9_-]+\Z")
UPDATE_HOURS_PATTERN = re.compile(r"([0-9]{1,2})-([0-9]{1,2})\Z")
# The id a device signs with.
PAIRING_KID_OF_DEVICES = "dev"


def fail(message):
    raise SystemExit(message)


def decode_key(name, encoded, expected_size):
    try:
        value = base64.b64decode(encoded.strip(), validate=True)
    except (binascii.Error, ValueError):
        fail(f"{name} is not valid base64")
    if len(value) != expected_size:
        fail(f"{name} must decode to {expected_size} bytes")
    return value


def decode_env(name, expected_size):
    encoded = os.environ.get(name)
    if not encoded:
        fail(f"missing environment variable: {name}")
    return decode_key(name, encoded, expected_size)


def public_key_bytes(private_key):
    return private_key.public_key().public_bytes(
        serialization.Encoding.Raw,
        serialization.PublicFormat.Raw,
    )


def check_derived_key(private_key):
    # Only when the build's key is known here: a config signed with another
    # seed would be dropped by the client without any error at build time.
    if os.environ.get(PUBLIC_KEY_ENV):
        if public_key_bytes(private_key) != decode_env(PUBLIC_KEY_ENV, 32):
            fail(f"{SEED_ENV} does not match {PUBLIC_KEY_ENV}")


def validate_config(config):
    # The client skips what it cannot read, so a wrong type would only show
    # as a setting that silently has no effect.
    if not isinstance(config, dict):
        fail("config must be a JSON object")
    for key, value in config.items():
        if key in SETTINGS_KEYS:
            if not isinstance(value, dict):
                fail(f"{key} must be an object")
            for option, option_value in value.items():
                if not isinstance(option_value, str):
                    fail(f"{key}.{option} must be a string")
        elif not isinstance(value, str):
            fail(f"{key} must be a string")
    if not APP_NAME_PATTERN.match(config.get("app-name", "x")):
        fail("app-name must consist of letters, digits and hyphens")
    for key in URL_KEYS:
        if key in config and not URL_PATTERN.match(config[key]):
            fail(f"{key} must be an https address")
    if not MANUFACTURER_PATTERN.match(config.get("manufacturer", "x")):
        fail("manufacturer must be plain text")
    if "pairing-keys" in config:
        validate_keys("pairing-keys", config["pairing-keys"])
    if "update-keys" in config:
        validate_keys("update-keys", config["update-keys"])
    if "update-hours" in config:
        hours = UPDATE_HOURS_PATTERN.match(config["update-hours"])
        if not hours or hours[1] == hours[2] or max(map(int, hours.groups())) > 24:
            fail("update-hours must be two hours of the day like 2-5")


def validate_keys(setting, keys):
    if not keys.split():
        fail(f"{setting} names no key")
    for entry in keys.split():
        kid, _, key = entry.partition(":")
        if not PAIRING_KID_PATTERN.match(kid) or kid == PAIRING_KID_OF_DEVICES:
            fail(f"{setting} must consist of <kid>:<base64>")
        decode_key(f"{setting} {kid}", key, 32)


def load_config(path):
    if path:
        try:
            text = Path(path).read_text(encoding="utf-8")
        except OSError as error:
            fail(f"cannot read config: {error}")
    else:
        text = os.environ.get(CONFIG_ENV)
        if not text:
            fail(f"missing environment variable: {CONFIG_ENV}")
    try:
        config = json.loads(text)
    except json.JSONDecodeError as error:
        # Not the error text: it can quote the config.
        fail(f"config is not valid JSON (line {error.lineno}, column {error.colno})")
    validate_config(config)
    return config


def apply_defaults(config, defaults):
    for default in defaults:
        key, separator, value = default.partition("=")
        if not key or not separator or key in SETTINGS_KEYS:
            fail("--default takes KEY=VALUE with the key of a fixed setting")
        config.setdefault(key, value)
    validate_config(config)


def command_sign(args):
    config = load_config(args.config)
    apply_defaults(config, args.default)
    private_key = ed25519.Ed25519PrivateKey.from_private_bytes(decode_env(SEED_ENV, 32))
    check_derived_key(private_key)
    write_signed(config, private_key, args.output)
    if args.update_output:
        # An empty password stays: it ends the one the installations have.
        if config.get("password"):
            for key in PASSWORD_KEYS:
                config.pop(key, None)
        write_signed(config, private_key, args.update_output)


def write_signed(config, private_key, path):
    message = json.dumps(config, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    signed = private_key.sign(message) + message
    output = Path(path)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(base64.b64encode(signed))
    print(f"wrote {output}")


def read_signed(path):
    try:
        signed = base64.b64decode(Path(path).read_text(encoding="ascii").strip(), validate=True)
    except OSError as error:
        fail(f"cannot read {path}: {error}")
    except (binascii.Error, ValueError):
        fail(f"{path} is not valid base64")
    if len(signed) <= SIGNATURE_SIZE:
        fail(f"{path} is too short")
    return signed[:SIGNATURE_SIZE], signed[SIGNATURE_SIZE:]


def command_verify(args):
    signature, message = read_signed(args.input)
    public_key = ed25519.Ed25519PublicKey.from_public_bytes(decode_env(PUBLIC_KEY_ENV, 32))
    try:
        public_key.verify(signature, message)
    except InvalidSignature:
        fail("signature does not match")
    try:
        config = json.loads(message)
    except (UnicodeDecodeError, json.JSONDecodeError):
        fail("signed config is not valid JSON")
    validate_config(config)
    if args.print_app_name:
        print(config.get("app-name", ""))
    else:
        print("signature ok")


def command_check_key(_args):
    private_key = ed25519.Ed25519PrivateKey.from_private_bytes(decode_env(SEED_ENV, 32))
    if public_key_bytes(private_key) != decode_env(PUBLIC_KEY_ENV, 32):
        fail(f"{SEED_ENV} does not match {PUBLIC_KEY_ENV}")
    print("keys match")


def command_generate_key(args):
    seed_file = Path(args.seed_file)
    if seed_file.exists():
        fail(f"{seed_file} exists")
    private_key = ed25519.Ed25519PrivateKey.generate()
    seed = private_key.private_bytes(
        serialization.Encoding.Raw,
        serialization.PrivateFormat.Raw,
        serialization.NoEncryption(),
    )
    seed_file.write_bytes(base64.b64encode(seed))
    # The seed goes to the file only; the public key is not a secret.
    print(base64.b64encode(public_key_bytes(private_key)).decode("ascii"))


def build_parser():
    parser = argparse.ArgumentParser(description="Sign and check a custom client config")
    commands = parser.add_subparsers(dest="command", required=True)

    sign = commands.add_parser("sign", help=f"sign the config with {SEED_ENV}")
    sign.add_argument("--config", help=f"config file; defaults to {CONFIG_ENV}")
    sign.add_argument("--default", action="append", default=[], metavar="KEY=VALUE",
                      help="fixed setting to add unless the config sets it")
    sign.add_argument("--output", required=True, help="path of custom.txt")
    sign.add_argument("--update-output", help="path of a second one without the preset password, for "
                                              "the packages of an update channel")
    sign.set_defaults(function=command_sign)

    verify = commands.add_parser("verify", help=f"check custom.txt against {PUBLIC_KEY_ENV}")
    verify.add_argument("--input", required=True, help="path of custom.txt")
    verify.add_argument("--print-app-name", action="store_true",
                        help="print the app name instead of the result")
    verify.set_defaults(function=command_verify)

    check_key = commands.add_parser("check-key", help=f"check that {SEED_ENV} and "
                                                      f"{PUBLIC_KEY_ENV} belong together")
    check_key.set_defaults(function=command_check_key)

    generate_key = commands.add_parser("generate-key", help="create a key pair")
    generate_key.add_argument("--seed-file", required=True,
                              help="new file that receives the seed as base64")
    generate_key.set_defaults(function=command_generate_key)
    return parser


def main():
    # Do not depend on the console's code page.
    sys.stdout.reconfigure(encoding="utf-8")
    args = build_parser().parse_args()
    args.function(args)


if __name__ == "__main__":
    sys.exit(main())
