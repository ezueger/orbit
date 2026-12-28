import base64
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ed25519

SCRIPT = Path(__file__).with_name("generate_custom_client.py")
ENV_NAMES = (
    "CUSTOM_CLIENT_ED25519_SEED",
    "CUSTOM_CLIENT_ED25519_PUBLIC_KEY",
    "CUSTOM_CLIENT_CONFIG",
)
CONFIG = {
    "app-name": "Example",
    "override-settings": {
        "custom-rendezvous-server": "rs.example.com",
        "key": "c2VydmVyLWtleQ==",
        "api-server": "https://api.example.com",
    },
    "default-settings": {"theme": "dark"},
    "conn-type": "incoming",
}


def new_key():
    private_key = ed25519.Ed25519PrivateKey.generate()
    seed = private_key.private_bytes(
        serialization.Encoding.Raw,
        serialization.PrivateFormat.Raw,
        serialization.NoEncryption(),
    )
    public_key = private_key.public_key().public_bytes(
        serialization.Encoding.Raw,
        serialization.PublicFormat.Raw,
    )
    return (
        base64.b64encode(seed).decode("ascii"),
        base64.b64encode(public_key).decode("ascii"),
    )


class GenerateCustomClientTest(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.temp_dir.name)
        self.output = self.root / "out" / "custom.txt"
        self.seed, self.public_key = new_key()

    def tearDown(self):
        self.temp_dir.cleanup()

    def run_script(self, *args, seed=None, public_key=None, config=None):
        env = os.environ.copy()
        for name in ENV_NAMES:
            env.pop(name, None)
        if seed is not None:
            env["CUSTOM_CLIENT_ED25519_SEED"] = seed
        if public_key is not None:
            env["CUSTOM_CLIENT_ED25519_PUBLIC_KEY"] = public_key
        if config is not None:
            env["CUSTOM_CLIENT_CONFIG"] = config
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )

    def sign(self, config=CONFIG, **kwargs):
        kwargs.setdefault("seed", self.seed)
        extra = kwargs.pop("extra", ())
        return self.run_script(
            "sign", "--output", str(self.output), *extra, config=json.dumps(config), **kwargs
        )

    def test_signed_config_is_signature_followed_by_json(self):
        result = self.sign()
        self.assertEqual(result.returncode, 0, result.stderr)

        signed = base64.b64decode(self.output.read_text(encoding="ascii"), validate=True)
        signature, message = signed[:64], signed[64:]
        self.assertEqual(json.loads(message), CONFIG)
        public_key = ed25519.Ed25519PublicKey.from_public_bytes(
            base64.b64decode(self.public_key)
        )
        public_key.verify(signature, message)

    def test_sign_reads_the_config_from_a_file(self):
        config_file = self.root / "config.json"
        config_file.write_text(json.dumps(CONFIG), encoding="utf-8")
        result = self.run_script(
            "sign", "--config", str(config_file), "--output", str(self.output), seed=self.seed
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.run_script("verify", "--input", str(self.output),
                            public_key=self.public_key).returncode,
            0,
        )

    def test_sign_keeps_text_outside_ascii(self):
        config = {"app-name": "Example", "default-settings": {"preset-device-group-name": "Büro"}}
        self.assertEqual(self.sign(config).returncode, 0)
        result = self.run_script("verify", "--input", str(self.output),
                                 public_key=self.public_key)
        self.assertEqual(result.returncode, 0, result.stderr)
        signed = base64.b64decode(self.output.read_text(encoding="ascii"))
        self.assertIn("Büro".encode("utf-8"), signed)
        self.assertEqual(json.loads(signed[64:].decode("utf-8")), config)

    def test_sign_adds_defaults_the_config_does_not_set(self):
        result = self.sign(
            {"app-name": "Example", "website-url": "https://example.com"},
            extra=("--default", "source-url=https://example.com/source?a=b",
                   "--default", "website-url=https://other.example.com"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        signed = base64.b64decode(self.output.read_text(encoding="ascii"))
        self.assertEqual(
            json.loads(signed[64:]),
            {
                "app-name": "Example",
                "website-url": "https://example.com",
                "source-url": "https://example.com/source?a=b",
            },
        )

    def test_config_for_updates_has_no_preset_password(self):
        update = self.root / "update.txt"
        ended = {"app-name": "Example", "password": ""}
        for config, for_updates in (
            ({"app-name": "Example", "password": "secret", "salt": "abc"}, {"app-name": "Example"}),
            (ended, ended),
        ):
            result = self.sign(config, extra=("--update-output", str(update)))
            self.assertEqual(result.returncode, 0, result.stderr)
            for path, expected in ((self.output, config), (update, for_updates)):
                signed = base64.b64decode(path.read_text(encoding="ascii"))
                self.assertEqual(json.loads(signed[64:]), expected)
                result = self.run_script("verify", "--input", str(path), public_key=self.public_key)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_sign_takes_manufacturer_and_pairing_keys(self):
        _, other_public_key = new_key()
        config = {
            "manufacturer": "Exämple Ltd.",
            "pairing-keys": f"2026-1:{self.public_key} 2026-2:{other_public_key}",
            "update-keys": f"2026-1:{self.public_key}",
            "update-hours": "2-5",
        }
        result = self.sign(config)
        self.assertEqual(result.returncode, 0, result.stderr)
        signed = base64.b64decode(self.output.read_text(encoding="ascii"))
        self.assertEqual(json.loads(signed[64:]), config)

    def test_sign_rejects_defaults_it_cannot_apply(self):
        for default in ("source-url", "=value", "override-settings=x",
                        "source-url=http://example.com", "app-name=Example App"):
            with self.subTest(default=default):
                result = self.sign({}, extra=("--default", default))
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.output.exists())

    def test_sign_prints_neither_config_nor_seed(self):
        result = self.sign()
        self.assertEqual(result.returncode, 0, result.stderr)
        output = result.stdout + result.stderr
        self.assertNotIn("rs.example.com", output)
        self.assertNotIn(self.seed, output)

    def test_sign_requires_seed_and_config(self):
        result = self.run_script("sign", "--output", str(self.output), config=json.dumps(CONFIG))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CUSTOM_CLIENT_ED25519_SEED", result.stderr)

        result = self.run_script("sign", "--output", str(self.output), seed=self.seed)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CUSTOM_CLIENT_CONFIG", result.stderr)
        self.assertFalse(self.output.exists())

    def test_sign_rejects_a_seed_that_does_not_match_the_public_key(self):
        _, other_public_key = new_key()
        result = self.sign(public_key=other_public_key)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match", result.stderr)
        self.assertFalse(self.output.exists())

        self.assertEqual(self.sign(public_key=self.public_key).returncode, 0)

    def test_sign_rejects_malformed_keys(self):
        for seed in ("not base64!", base64.b64encode(b"short").decode("ascii")):
            with self.subTest(seed=seed):
                result = self.sign(seed=seed)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.output.exists())

    def test_sign_rejects_values_the_client_would_skip(self):
        rejected = (
            ["not", "an", "object"],
            {"app-name": 5},
            {"app-name": " "},
            {"app-name": ""},
            {"app-name": "Example App"},
            {"app-name": "Exämple"},
            {"app-name": "Example.exe"},
            {"source-url": "http://example.com"},
            {"privacy-url": "javascript:alert(1)"},
            {"website-url": "https://example.com/a b"},
            {"manufacturer": ""},
            {"manufacturer": 'Example "Ltd."'},
            {"manufacturer": "100% Example"},
            {"manufacturer": "Example & Sons"},
            {"pairing-keys": " "},
            {"pairing-keys": self.public_key},
            {"pairing-keys": f"dev:{self.public_key}"},
            {"pairing-keys": f"a:{self.public_key} b:c2hvcnQ="},
            {"update-keys": self.public_key},
            {"update-keys": ""},
            {"update-hours": ""},
            {"update-hours": "2"},
            {"update-hours": "5-5"},
            {"update-hours": "2-25"},
            {"update-hours": "02:00-05:00"},
            {"conn-type": True},
            {"override-settings": "key=value"},
            {"override-settings": {"enable-audio": False}},
            {"default-settings": {"theme": None}},
        )
        for config in rejected:
            with self.subTest(config=config):
                result = self.sign(config)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.output.exists())

    def test_sign_does_not_quote_invalid_json(self):
        result = self.run_script(
            "sign", "--output", str(self.output), seed=self.seed,
            config='{"app-name": "rs.example.com"',
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not valid JSON", result.stderr)
        self.assertNotIn("rs.example.com", result.stderr)

    def test_verify_rejects_another_key_and_changed_content(self):
        self.assertEqual(self.sign().returncode, 0)
        _, other_public_key = new_key()
        result = self.run_script("verify", "--input", str(self.output),
                                 public_key=other_public_key)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("signature does not match", result.stderr)

        signed = bytearray(base64.b64decode(self.output.read_text(encoding="ascii")))
        signed[-2] ^= 1
        self.output.write_bytes(base64.b64encode(bytes(signed)))
        result = self.run_script("verify", "--input", str(self.output),
                                 public_key=self.public_key)
        self.assertNotEqual(result.returncode, 0)

    def test_verify_prints_the_app_name(self):
        self.assertEqual(self.sign().returncode, 0)
        result = self.run_script(
            "verify", "--input", str(self.output), "--print-app-name", public_key=self.public_key
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "Example")

    def test_check_key(self):
        result = self.run_script("check-key", seed=self.seed, public_key=self.public_key)
        self.assertEqual(result.returncode, 0, result.stderr)

        _, other_public_key = new_key()
        result = self.run_script("check-key", seed=self.seed, public_key=other_public_key)
        self.assertNotEqual(result.returncode, 0)

    def test_generate_key_writes_the_seed_to_the_file_only(self):
        seed_file = self.root / "seed"
        result = self.run_script("generate-key", "--seed-file", str(seed_file))
        self.assertEqual(result.returncode, 0, result.stderr)
        seed = seed_file.read_text(encoding="ascii")
        public_key = result.stdout.strip()
        self.assertNotIn(seed, result.stdout + result.stderr)
        self.assertEqual(
            self.run_script("check-key", seed=seed, public_key=public_key).returncode, 0
        )

        result = self.run_script("generate-key", "--seed-file", str(seed_file))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(seed_file.read_text(encoding="ascii"), seed)


if __name__ == "__main__":
    unittest.main()
