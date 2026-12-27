import base64
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("apply_branding.py")
REPOSITORY = Path(__file__).resolve().parents[2]
RUNNER_RC = "flutter/windows/runner/Runner.rc"
PORTABLE_MANIFEST = "libs/portable/Cargo.toml"
ICON_TARGETS = (
    "res/icon.ico",
    "res/tray-icon.ico",
    "flutter/windows/runner/resources/app_icon.ico",
)
ASSETS = "data/flutter_assets/assets"
INSTALLER_LICENSE = "res/msi/Package/License.rtf"


def custom_txt(config):
    # The script does not check the signature, the client does.
    message = json.dumps(config, ensure_ascii=False).encode("utf-8")
    return base64.b64encode(bytes(64) + message).decode("ascii")


class ApplyBrandingTest(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.temp = Path(self.temp_dir.name)
        self.config = self.temp / "custom.txt"
        self.config.write_text(custom_txt({"app-name": "Example-App"}), encoding="ascii")
        self.assets = self.temp / "assets"
        self.assets.mkdir()

    def tearDown(self):
        self.temp_dir.cleanup()

    def run_script(self, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )

    def write_config(self, config):
        self.config.write_text(custom_txt(config), encoding="ascii")

    def source_tree(self):
        # The real files: a change upstream that the script cannot follow
        # shows here and not in a build.
        root = self.temp / "root"
        for relative in (RUNNER_RC, PORTABLE_MANIFEST):
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(REPOSITORY / relative, target)
        for relative in ICON_TARGETS:
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(b"stock icon")
        license_text = root / INSTALLER_LICENSE
        license_text.parent.mkdir(parents=True, exist_ok=True)
        license_text.write_bytes(b"stock text")
        return root

    def source(self, root, *args):
        return self.run_script(
            "source", "--config", str(self.config), "--root", str(root),
            "--assets", str(self.assets), *args,
        )

    def dist_folder(self):
        dist = self.temp / "dist"
        (dist / ASSETS).mkdir(parents=True)
        (dist / "rustdesk.exe").write_bytes(b"executable")
        return dist

    def output(self, dist):
        return self.run_script(
            "output", "--config", str(self.config), "--dist", str(dist),
            "--assets", str(self.assets),
        )

    def test_env_prints_the_names(self):
        result = self.run_script("env", "--config", str(self.config))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["CUSTOM_CLIENT_APP_NAME=Example-App", "CUSTOM_CLIENT_FILE_NAME=example-app"],
        )

    def test_env_prints_nothing_without_an_app_name(self):
        for config in ({}, {"app-name": "RustDesk"}, {"conn-type": "incoming"}):
            with self.subTest(config=config):
                self.write_config(config)
                result = self.run_script("env", "--config", str(self.config))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, "")

    def test_app_names_that_do_not_fit_a_file_name_are_rejected(self):
        for app_name in ("Example App", "Example.exe", "-Example", "Exämple", "a&b", "a\nB=1"):
            with self.subTest(app_name=app_name):
                self.write_config({"app-name": app_name})
                result = self.run_script("env", "--config", str(self.config))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")

    def test_a_file_that_is_no_custom_txt_is_rejected(self):
        for content in ("not base64!", base64.b64encode(b"short").decode("ascii")):
            with self.subTest(content=content):
                self.config.write_text(content, encoding="ascii")
                self.assertNotEqual(
                    self.run_script("env", "--config", str(self.config)).returncode, 0
                )

    def test_source_names_the_executables(self):
        root = self.source_tree()
        result = self.source(root, "--manufacturer", "Example Ltd.")
        self.assertEqual(result.returncode, 0, result.stderr)

        runner = (root / RUNNER_RC).read_bytes().decode("utf-8")
        for line in (
            'VALUE "CompanyName", "Example Ltd." "\\0"',
            'VALUE "FileDescription", "Example-App Remote Desktop" "\\0"',
            'VALUE "InternalName", "Example-App" "\\0"',
            'VALUE "OriginalFilename", "Example-App.exe" "\\0"',
            'VALUE "ProductName", "Example-App" "\\0"',
            # Not ours to change.
            'VALUE "FileVersion", VERSION_AS_STRING "\\0"',
        ):
            self.assertIn(line, runner)
        self.assertIn("LegalCopyright", runner)
        self.assertNotIn('"RustDesk', runner)
        stock = (REPOSITORY / RUNNER_RC).read_bytes()
        self.assertEqual(runner.count("\r\n"), stock.count(b"\r\n"))
        self.assertEqual(runner.count("\n"), stock.count(b"\n"))

        manifest = (root / PORTABLE_MANIFEST).read_text(encoding="utf-8")
        for line in (
            'CompanyName = "Example Ltd."',
            'ProductName = "Example-App"',
            'OriginalFilename = "Example-App.exe"',
            'FileDescription = "Example-App Remote Desktop"',
        ):
            self.assertIn(line, manifest)
        self.assertIn("LegalCopyright", manifest)

    def test_source_takes_the_app_name_as_manufacturer(self):
        root = self.source_tree()
        self.assertEqual(self.source(root).returncode, 0)
        runner = (root / RUNNER_RC).read_bytes().decode("utf-8")
        self.assertIn('VALUE "CompanyName", "Example-App" "\\0"', runner)

    def test_source_rejects_a_manufacturer_that_breaks_the_resource_script(self):
        for manufacturer in ('Example "Ltd."', "Example\\Ltd", "Example\nLtd", " ",
                             "Example & Sons", "<Example>"):
            with self.subTest(manufacturer=manufacturer):
                root = self.source_tree()
                result = self.source(root, "--manufacturer", manufacturer)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(
                    (root / RUNNER_RC).read_bytes(), (REPOSITORY / RUNNER_RC).read_bytes()
                )

    def test_source_fails_when_the_resources_look_different(self):
        root = self.source_tree()
        runner = root / RUNNER_RC
        runner.write_bytes(runner.read_bytes().replace(b'VALUE "ProductName"', b'VALUE "Product"'))
        result = self.source(root)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ProductName", result.stderr)

    def test_source_replaces_the_icons(self):
        (self.assets / "icon.ico").write_bytes(b"brand icon")
        root = self.source_tree()
        self.assertEqual(self.source(root).returncode, 0)
        for relative in ICON_TARGETS:
            self.assertEqual((root / relative).read_bytes(), b"brand icon")

    def test_source_replaces_the_text_of_the_installer(self):
        (self.assets / "License.rtf").write_bytes(b"brand text")
        root = self.source_tree()
        self.assertEqual(self.source(root).returncode, 0)
        self.assertEqual((root / INSTALLER_LICENSE).read_bytes(), b"brand text")

    def test_source_keeps_icons_and_text_without_brand_assets(self):
        root = self.source_tree()
        result = self.source(root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("stock icon", result.stdout)
        self.assertIn("stock text", result.stdout)
        for relative in ICON_TARGETS:
            self.assertEqual((root / relative).read_bytes(), b"stock icon")
        self.assertEqual((root / INSTALLER_LICENSE).read_bytes(), b"stock text")

    def test_source_requires_an_app_name(self):
        self.write_config({})
        root = self.source_tree()
        self.assertNotEqual(self.source(root).returncode, 0)
        self.assertEqual((root / RUNNER_RC).read_bytes(), (REPOSITORY / RUNNER_RC).read_bytes())

    def test_output_renames_the_executable_and_adds_the_assets(self):
        for name in ("icon.ico", "icon.png", "logo.png", "logo_dark.svg", "unrelated.txt"):
            (self.assets / name).write_bytes(name.encode("ascii"))
        dist = self.dist_folder()
        result = self.output(dist)
        self.assertEqual(result.returncode, 0, result.stderr)

        self.assertFalse((dist / "rustdesk.exe").exists())
        self.assertEqual((dist / "Example-App.exe").read_bytes(), b"executable")
        self.assertEqual(
            sorted(path.name for path in (dist / ASSETS).iterdir()),
            ["icon.ico", "icon.png", "logo.png", "logo_dark.svg"],
        )
        self.assertEqual((dist / ASSETS / "logo.png").read_bytes(), b"logo.png")

    def test_output_without_brand_assets(self):
        dist = self.dist_folder()
        result = self.run_script(
            "output", "--config", str(self.config), "--dist", str(dist),
            "--assets", str(self.temp / "missing"),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("stock icon", result.stdout)
        self.assertTrue((dist / "Example-App.exe").is_file())
        self.assertEqual(list((dist / ASSETS).iterdir()), [])

    def test_output_requires_the_built_app(self):
        dist = self.dist_folder()
        (dist / "rustdesk.exe").unlink()
        self.assertNotEqual(self.output(dist).returncode, 0)


if __name__ == "__main__":
    unittest.main()
