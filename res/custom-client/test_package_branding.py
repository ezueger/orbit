import base64
import hashlib
import json
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

DIRECTORY = Path(__file__).resolve().parent
SCRIPT = DIRECTORY / "package_branding.py"
REPOSITORY = DIRECTORY.parents[1]
sys.path.insert(0, str(DIRECTORY))

import package_branding  # noqa: E402

CONTROL = """Package: rustdesk
Section: net
Priority: optional
Version: 1.5.5
Architecture: amd64
Maintainer: rustdesk <info@rustdesk.com>
Homepage: https://rustdesk.com
Depends: libgtk-3-0t64 | libgtk-3-0, curl
Recommends: libegl1
Conflicts: rustdesk-unattended-wayland
Replaces: rustdesk-unattended-wayland
Description: A remote control software.

"""


def custom_txt(config):
    # The script does not check the signature, the client does.
    return base64.b64encode(bytes(64) + json.dumps(config).encode("utf-8")).decode("ascii")


class PackageBrandingTest(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.temp = Path(self.temp_dir.name)
        self.config = self.temp / "custom.txt"
        self.write_config({"app-name": "Example-App"})
        self.assets = self.temp / "assets"
        self.assets.mkdir()

    def tearDown(self):
        self.temp_dir.cleanup()

    def write_config(self, config):
        self.config.write_text(custom_txt(config), encoding="ascii")

    def run_script(self, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args], capture_output=True, text=True, encoding="utf-8"
        )

    # Linux sources. The real files: a change upstream that the script cannot
    # follow shows here and not in a build.

    def linux_sources(self):
        root = self.temp / "root"
        for relative in (
            package_branding.LINUX_RUNNER,
            package_branding.DRMTAP_LOADER,
            package_branding.BUILD_SCRIPT,
        ):
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(REPOSITORY / relative, target)
        return root

    def test_linux_source_names_window_icon_and_library(self):
        root = self.linux_sources()
        result = self.run_script("linux-source", "--config", str(self.config), "--root", str(root))
        self.assertEqual(result.returncode, 0, result.stderr)
        runner = (root / package_branding.LINUX_RUNNER).read_text(encoding="utf-8")
        self.assertIn('gtk_icon_theme_load_icon(theme, "example-app"', runner)
        self.assertIn('gtk_header_bar_set_title(header_bar, "Example-App")', runner)
        self.assertIn('gtk_window_set_title(window, "Example-App")', runner)
        self.assertNotIn('"rustdesk"', runner)
        path = "/usr/lib/example-app/libdrmtap.so.0"
        self.assertIn(
            f'const INSTALLED: &str = "{path}";',
            (root / package_branding.DRMTAP_LOADER).read_text(encoding="utf-8"),
        )
        self.assertIn(
            f"DRMTAP_DLOPEN_MARKER = b'{path}'",
            (root / package_branding.BUILD_SCRIPT).read_text(encoding="utf-8"),
        )

    def test_linux_source_without_a_name_changes_nothing(self):
        self.write_config({"api-server": "https://api.example.com"})
        root = self.linux_sources()
        result = self.run_script("linux-source", "--config", str(self.config), "--root", str(root))
        self.assertEqual(result.returncode, 0, result.stderr)
        for relative in (package_branding.LINUX_RUNNER, package_branding.BUILD_SCRIPT):
            self.assertEqual((root / relative).read_bytes(), (REPOSITORY / relative).read_bytes())

    # Debian package

    def deb_tree(self):
        tree = self.temp / "tree"
        share = tree / "usr/share"
        for relative in (
            "rustdesk/files/systemd",
            "rustdesk/lib",
            f"rustdesk/{package_branding.FLUTTER_ASSETS}",
            "applications",
            "icons/hicolor/256x256/apps",
            "icons/hicolor/scalable/apps",
        ):
            (share / relative).mkdir(parents=True)
        (share / "rustdesk/rustdesk").write_bytes(b"executable")
        (share / "rustdesk/lib/librustdesk.so").write_bytes(b"library")
        shutil.copyfile(
            REPOSITORY / "res/rustdesk.service", share / "rustdesk/files/systemd/rustdesk.service"
        )
        for name in ("rustdesk.desktop", "rustdesk-link.desktop"):
            shutil.copyfile(REPOSITORY / "res" / name, share / "applications" / name)
        (share / "icons/hicolor/256x256/apps/rustdesk.png").write_bytes(b"stock png")
        (share / "icons/hicolor/scalable/apps/rustdesk.svg").write_bytes(b"stock svg")
        (tree / "usr/lib/rustdesk").mkdir(parents=True)
        (tree / "usr/lib/rustdesk/libdrmtap.so.0.6.0").write_bytes(b"drmtap")
        (tree / "DEBIAN").mkdir()
        for name in ("preinst", "postinst", "prerm", "postrm"):
            shutil.copyfile(REPOSITORY / "res/DEBIAN" / name, tree / "DEBIAN" / name)
        (tree / "DEBIAN/control").write_bytes(CONTROL.encode("utf-8"))
        return tree

    def brand_deb(self, tree, manufacturer=""):
        package_branding.brand_deb_tree(tree, self.config, self.assets, manufacturer)

    def test_deb_is_renamed(self):
        tree = self.deb_tree()
        self.brand_deb(tree)
        app = tree / "usr/share/example-app"
        self.assertEqual((app / "example-app").read_bytes(), b"executable")
        self.assertTrue((app / "lib/librustdesk.so").is_file())
        self.assertEqual((app / "custom.txt").read_bytes(), self.config.read_bytes())
        self.assertTrue((tree / "usr/lib/example-app/libdrmtap.so.0.6.0").is_file())
        self.assertFalse((tree / "usr/share/rustdesk").exists())
        service = (app / "files/systemd/example-app.service").read_text(encoding="utf-8")
        self.assertIn("ExecStart=/usr/bin/example-app --service", service)
        self.assertIn("Description=Example-App", service)
        link = (tree / "usr/share/applications/example-app-link.desktop").read_text(encoding="utf-8")
        self.assertIn("MimeType=x-scheme-handler/example-app;", link)
        self.assertIn("Name=Example-App", link)
        postinst = (tree / "DEBIAN/postinst").read_text(encoding="utf-8")
        self.assertIn("ln -f -s /usr/share/example-app/example-app /usr/bin/example-app", postinst)
        for path in [*(tree / "DEBIAN").iterdir(), *(tree / "usr/share/applications").iterdir()]:
            if path.name != "md5sums":
                self.assertNotIn("rustdesk", path.read_text(encoding="utf-8").lower(), path.name)

    def test_control_names_the_app(self):
        self.write_config({"app-name": "Example-App", "source-url": "https://example.com/source"})
        tree = self.deb_tree()
        self.brand_deb(tree, "Example Ltd")
        lines = (tree / "DEBIAN/control").read_text(encoding="utf-8").splitlines()
        self.assertEqual(lines[0], "Package: example-app")
        self.assertIn("Maintainer: Example Ltd", lines)
        self.assertIn("Homepage: https://example.com/source", lines)
        self.assertIn("Depends: libgtk-3-0t64 | libgtk-3-0, curl", lines)
        self.assertFalse([line for line in lines if line.startswith(("Conflicts", "Replaces"))])

    def test_control_without_source_url_has_no_homepage(self):
        tree = self.deb_tree()
        self.brand_deb(tree)
        self.assertNotIn("Homepage", (tree / "DEBIAN/control").read_text(encoding="utf-8"))

    def test_md5sums_match_the_files(self):
        tree = self.deb_tree()
        self.brand_deb(tree)
        lines = (tree / "DEBIAN/md5sums").read_text(encoding="utf-8").splitlines()
        self.assertIn("usr/share/example-app/custom.txt", [line.split("  ")[1] for line in lines])
        for line in lines:
            digest, relative = line.split("  ")
            self.assertEqual(hashlib.md5((tree / relative).read_bytes()).hexdigest(), digest)

    def test_deb_icon(self):
        (self.assets / "icon.png").write_bytes(b"brand png")
        tree = self.deb_tree()
        self.brand_deb(tree)
        icons = tree / "usr/share/icons/hicolor"
        self.assertEqual((icons / "256x256/apps/example-app.png").read_bytes(), b"brand png")
        self.assertFalse((icons / "scalable").exists())
        asset = tree / "usr/share/example-app" / package_branding.FLUTTER_ASSETS / "icon.png"
        self.assertEqual(asset.read_bytes(), b"brand png")

    def test_deb_refuses_a_new_file_with_the_stock_name(self):
        tree = self.deb_tree()
        (tree / "usr/share/metainfo").mkdir()
        (tree / "usr/share/metainfo/rustdesk.xml").write_bytes(b"")
        with self.assertRaisesRegex(SystemExit, "still has the stock name"):
            self.brand_deb(tree)

    def test_deb_without_a_name_only_gets_the_config(self):
        self.write_config({"api-server": "https://api.example.com"})
        tree = self.deb_tree()
        self.brand_deb(tree)
        self.assertTrue((tree / "usr/share/rustdesk/custom.txt").is_file())
        self.assertEqual((tree / "DEBIAN/control").read_bytes(), CONTROL.encode("utf-8"))

    # macOS app

    def macos_app(self, **changes):
        app = self.temp / "RustDesk.app"
        for relative in ("MacOS", "Resources"):
            (app / "Contents" / relative).mkdir(parents=True)
        (app / package_branding.MACOS_FLUTTER_ASSETS).mkdir(parents=True)
        (app / "Contents/MacOS/RustDesk").write_bytes(b"executable")
        (app / "Contents/MacOS/service").write_bytes(b"service")
        (app / "Contents/Resources/AppIcon.icns").write_bytes(b"stock icon")
        # The real file with what Xcode fills in.
        info = plistlib.loads((REPOSITORY / "flutter/macos/Runner/Info.plist").read_bytes())
        info["CFBundleExecutable"] = info["CFBundleName"] = "RustDesk"
        info["CFBundleIdentifier"] = package_branding.STOCK_BUNDLE_ID
        info.update(changes)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        return app

    def brand_app(self, app, *args):
        return self.run_script(
            "macos-app", "--config", str(self.config), "--app", str(app),
            "--assets", str(self.assets), *args,
        )

    def test_macos_app_is_renamed(self):
        (self.assets / "icon.icns").write_bytes(b"brand icon")
        result = self.brand_app(self.macos_app())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.temp / "RustDesk.app").exists())
        contents = self.temp / "Example-App.app/Contents"
        self.assertEqual((contents / "MacOS/Example-App").read_bytes(), b"executable")
        self.assertTrue((contents / "MacOS/service").is_file())
        self.assertEqual((contents / "Resources/custom.txt").read_bytes(), self.config.read_bytes())
        self.assertEqual((contents / "Resources/AppIcon.icns").read_bytes(), b"brand icon")
        info = plistlib.loads((contents / "Info.plist").read_bytes())
        self.assertEqual(info["CFBundleExecutable"], "Example-App")
        self.assertEqual(info["CFBundleIdentifier"], "com.carriez.example-app")
        self.assertEqual(info["CFBundleURLTypes"][0]["CFBundleURLSchemes"], ["example-app"])
        self.assertNotIn(b"rustdesk", (contents / "Info.plist").read_bytes().lower())

    def test_macos_bundle_id(self):
        result = self.brand_app(self.macos_app(), "--bundle-id", "com.example.app")
        self.assertEqual(result.returncode, 0, result.stderr)
        info = plistlib.loads((self.temp / "Example-App.app/Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleIdentifier"], "com.example.app")

    def test_macos_refuses_a_bad_bundle_id(self):
        app = self.macos_app()
        for bundle_id in ("example", "com.example app", "com.carriez.rustdesk", "com.rustdesk.app"):
            result = self.brand_app(app, "--bundle-id", bundle_id)
            self.assertNotEqual(result.returncode, 0, bundle_id)
            self.assertTrue(app.is_dir())

    def test_macos_refuses_another_app(self):
        result = self.brand_app(self.macos_app(CFBundleExecutable="Other"))
        self.assertNotEqual(result.returncode, 0)

    def test_macos_app_without_a_name_only_gets_the_config(self):
        self.write_config({"api-server": "https://api.example.com"})
        app = self.macos_app()
        result = self.brand_app(app)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((app / "Contents/Resources/custom.txt").is_file())
        self.assertTrue((app / "Contents/MacOS/RustDesk").is_file())


if __name__ == "__main__":
    unittest.main()
