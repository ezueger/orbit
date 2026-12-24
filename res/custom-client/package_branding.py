#!/usr/bin/env python3
"""Gives a Debian package or a macOS app the name of its custom client config.

On Linux and macOS the client derives the names of its service, its files and
its URL scheme from the app name in custom.txt. The build makes a package
named after the stock client, so this script renames what the client looks
for, and adds custom.txt where the client reads it. A config that names no
app only gets its custom.txt added.

Commands:

  linux-source  before a Linux build: window title and icon, and the place of
                the bundled libdrmtap, which are compiled in
  deb           after the build: turn the stock .deb into one of the app
  macos-app     after the build: turn RustDesk.app into the app. The app has
                to be signed again afterwards.

Beside the assets apply_branding.py describes, icon.png also becomes the icon
of the Linux desktop entry (256 x 256), and icon.icns the icon of the macOS
app. Without them the packages keep the stock icon.
"""
import argparse
import hashlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from apply_branding import (
    CLIENT_ASSETS,
    DEFAULT_ASSETS,
    STOCK_APP_NAME,
    check_resource_text,
    fail,
    read_app_name,
    read_config,
    replace_once,
)

STOCK_NAME = "rustdesk"
STOCK_BUNDLE_ID = "com.carriez.rustdesk"
# The names of the launchd jobs of the client start with this as well.
BUNDLE_ID_PREFIX = "com.carriez"
BUNDLE_ID_PATTERN = re.compile(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\Z")
LINUX_RUNNER = "flutter/linux/my_application.cc"
DRMTAP_LOADER = "libs/scrap/src/common/drmtap_dl.rs"
BUILD_SCRIPT = "build.py"
FLUTTER_ASSETS = "data/flutter_assets/assets"
MACOS_FLUTTER_ASSETS = "Contents/Frameworks/App.framework/Resources/flutter_assets/assets"


def edit(path, replacements):
    # newline="" keeps the line endings of the file.
    with open(path, encoding="utf-8", newline="") as file:
        text = file.read()
    for pattern, value, what in replacements:
        text = replace_once(
            text,
            pattern,
            lambda match, value=value: match.group(1) + value + match.group(2),
            f"{what} in {path}",
        )
    with open(path, "w", encoding="utf-8", newline="") as file:
        file.write(text)


def move(source, target):
    if not source.exists():
        fail(f"{source} not found")
    if source != target:
        if target.exists():
            fail(f"{target} is already there")
        source.rename(target)


def rename_text(text, app_name):
    return text.replace(STOCK_NAME, app_name.lower()).replace(STOCK_APP_NAME, app_name)


def rename_in_file(path, app_name):
    text = path.read_bytes().decode("utf-8")
    path.write_bytes(rename_text(text, app_name).encode("utf-8"))


def copy_client_assets(assets, target):
    if not target.is_dir():
        fail(f"{target} not found")
    copied = [name for name in CLIENT_ASSETS if (assets / name).is_file()]
    for name in copied:
        shutil.copyfile(assets / name, target / name)
    print("brand assets: " + (", ".join(copied) if copied else "none"))


def command_linux_source(args):
    app_name = read_app_name(args.config)
    if app_name is None:
        return
    root = Path(args.root)
    name = app_name.lower()
    edit(
        root / LINUX_RUNNER,
        (
            (r'(gtk_icon_theme_load_icon\(theme, ")rustdesk(")', name, "icon name"),
            (r'(gtk_header_bar_set_title\(header_bar, ")rustdesk(")', app_name, "header title"),
            (r'(gtk_window_set_title\(window, ")rustdesk(")', app_name, "window title"),
        ),
    )
    # Two packages cannot own the same file, and the root service loads the
    # library from this path only.
    edit(
        root / DRMTAP_LOADER,
        ((r'(const INSTALLED: &str = "/usr/lib/)rustdesk(/)', name, "path of libdrmtap"),),
    )
    # The build refuses a package whose binary does not carry that path.
    edit(
        root / BUILD_SCRIPT,
        ((r"^(DRMTAP_DLOPEN_MARKER = b'/usr/lib/)rustdesk(/)", name, "path of libdrmtap"),),
    )
    print(f"the Linux build names itself {app_name}")


def brand_control(text, app_name, maintainer, homepage):
    fields = []
    for line in text.rstrip("\n").split("\n"):
        # The description, the last field, goes on in the lines that follow.
        if not line or line[0] in " \t":
            fields.append((None, line))
            continue
        key, _, value = line.partition(":")
        if key in ("Conflicts", "Replaces"):
            # They name variants of the stock package.
            continue
        if key == "Package":
            value = " " + app_name.lower()
        elif key == "Maintainer":
            value = " " + maintainer
        elif key == "Homepage":
            if not homepage:
                continue
            value = " " + homepage
        fields.append((key, f"{key}:{value}"))
    keys = [key for key, _ in fields if key]
    for key in ("Package", "Version", "Architecture", "Maintainer", "Description"):
        if keys.count(key) != 1:
            fail(f"expected one field {key} in the control file, found {keys.count(key)}")
    return "\n".join(line for _, line in fields).rstrip("\n") + "\n"


def write_md5sums(tree):
    lines = []
    for path in sorted(tree.rglob("*")):
        relative = path.relative_to(tree)
        if relative.parts[0] == "DEBIAN" or path.is_symlink() or not path.is_file():
            continue
        lines.append(f"{hashlib.md5(path.read_bytes()).hexdigest()}  {relative.as_posix()}\n")
    (tree / "DEBIAN/md5sums").write_bytes("".join(lines).encode("utf-8"))


def brand_deb_tree(tree, config_path, assets, manufacturer):
    """Renames an unpacked stock package in place."""
    app_name = read_app_name(config_path)
    share = tree / "usr/share"
    if app_name is not None:
        name = app_name.lower()
        homepage = read_config(config_path).get("source-url", "")
        if not isinstance(homepage, str) or not re.match(r"https://\S+\Z", homepage):
            homepage = ""
        move(share / STOCK_NAME, share / name)
        move(share / name / STOCK_NAME, share / name / name)
        services = share / name / "files/systemd"
        move(services / f"{STOCK_NAME}.service", services / f"{name}.service")
        rename_in_file(services / f"{name}.service", app_name)
        for suffix in ("", "-link"):
            entry = share / f"applications/{name}{suffix}.desktop"
            move(share / f"applications/{STOCK_NAME}{suffix}.desktop", entry)
            rename_in_file(entry, app_name)
        icons = share / "icons/hicolor"
        bitmap = icons / f"256x256/apps/{name}.png"
        scalable = icons / f"scalable/apps/{name}.svg"
        move(icons / f"256x256/apps/{STOCK_NAME}.png", bitmap)
        move(icons / f"scalable/apps/{STOCK_NAME}.svg", scalable)
        if (assets / "icon.png").is_file():
            shutil.copyfile(assets / "icon.png", bitmap)
            # Desktops prefer it, and it is the stock icon.
            shutil.rmtree(icons / "scalable")
        if (tree / "usr/lib" / STOCK_NAME).is_dir():
            move(tree / "usr/lib" / STOCK_NAME, tree / "usr/lib" / name)
        for script in ("preinst", "postinst", "prerm", "postrm"):
            rename_in_file(tree / "DEBIAN" / script, app_name)
        control = tree / "DEBIAN/control"
        control.write_bytes(
            brand_control(
                control.read_bytes().decode("utf-8"), app_name, manufacturer or app_name, homepage
            ).encode("utf-8")
        )
        # What a new version of the stock package adds has to be renamed too.
        for path in tree.rglob("*"):
            relative = path.relative_to(tree)
            if relative.parts[:3] == ("usr", "share", name) and len(relative.parts) > 3:
                continue
            if STOCK_NAME in relative.as_posix().lower():
                fail(f"{relative.as_posix()} still has the stock name")
    app_dir = share / (app_name or STOCK_NAME).lower()
    if not app_dir.is_dir():
        fail(f"{app_dir} not found")
    copy_client_assets(assets, app_dir / FLUTTER_ASSETS)
    shutil.copyfile(config_path, app_dir / "custom.txt")
    (app_dir / "custom.txt").chmod(0o644)
    write_md5sums(tree)


def command_deb(args):
    manufacturer = check_resource_text("manufacturer", args.manufacturer) if args.manufacturer else ""
    with tempfile.TemporaryDirectory() as temp:
        tree = Path(temp) / "tree"
        subprocess.run(["dpkg-deb", "-R", args.deb, str(tree)], check=True)
        brand_deb_tree(tree, args.config, Path(args.assets), manufacturer)
        # Ubuntu compresses with zstd by default, which older Debian releases
        # cannot unpack.
        subprocess.run(
            ["dpkg-deb", "--root-owner-group", "-Zxz", "-b", str(tree), args.output], check=True
        )


def command_macos_app(args):
    app = Path(args.app)
    app_name = read_app_name(args.config)
    contents = app / "Contents"
    if app_name is not None:
        name = app_name.lower()
        bundle_id = args.bundle_id or f"{BUNDLE_ID_PREFIX}.{name}"
        if not BUNDLE_ID_PATTERN.match(bundle_id) or bundle_id == STOCK_BUNDLE_ID:
            fail("bundle-id must be a name of its own like com.example.app")
        # The client replaces the stock name in its launchd jobs after it has
        # filled in the bundle id.
        if STOCK_NAME in bundle_id.lower():
            fail("bundle-id must not contain the stock name")
        info_path = contents / "Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        if info.get("CFBundleExecutable") != STOCK_APP_NAME:
            fail(f"{info_path} does not belong to the stock app")
        url_types = info.get("CFBundleURLTypes")
        if not url_types or len(url_types) != 1 or url_types[0].get("CFBundleURLSchemes") != [STOCK_NAME]:
            fail(f"expected the URL scheme {STOCK_NAME} in {info_path}")
        info["CFBundleExecutable"] = app_name
        info["CFBundleName"] = app_name
        info["CFBundleIdentifier"] = bundle_id
        url_types[0]["CFBundleURLName"] = bundle_id
        url_types[0]["CFBundleURLSchemes"] = [name]
        move(contents / "MacOS" / STOCK_APP_NAME, contents / "MacOS" / app_name)
        info_path.write_bytes(plistlib.dumps(info, sort_keys=False))
    icon = Path(args.assets) / "icon.icns"
    if icon.is_file():
        shutil.copyfile(icon, contents / "Resources/AppIcon.icns")
    copy_client_assets(Path(args.assets), app / MACOS_FLUTTER_ASSETS)
    shutil.copyfile(args.config, contents / "Resources/custom.txt")
    if app_name is not None:
        move(app, app.with_name(f"{app_name}.app"))


def build_parser():
    parser = argparse.ArgumentParser(description="Brand a Linux or macOS build after its custom.txt")
    commands = parser.add_subparsers(dest="command", required=True)

    source = commands.add_parser("linux-source", help="brand the sources before a Linux build")
    source.add_argument("--config", required=True, help="path of custom.txt")
    source.add_argument("--root", default=".", help="root of the source tree")
    source.set_defaults(function=command_linux_source)

    deb = commands.add_parser("deb", help="brand a built Debian package")
    deb.add_argument("--config", required=True, help="path of custom.txt")
    deb.add_argument("--deb", required=True, help="the stock package")
    deb.add_argument("--output", required=True, help="path of the new package")
    deb.add_argument("--assets", default=DEFAULT_ASSETS, help="directory of brand assets")
    deb.add_argument("--manufacturer", default="",
                     help="maintainer of the package; defaults to the app name")
    deb.set_defaults(function=command_deb)

    app = commands.add_parser("macos-app", help="brand a built macOS app")
    app.add_argument("--config", required=True, help="path of custom.txt")
    app.add_argument("--app", required=True, help="path of RustDesk.app")
    app.add_argument("--assets", default=DEFAULT_ASSETS, help="directory of brand assets")
    app.add_argument("--bundle-id", default="",
                     help=f"defaults to {BUNDLE_ID_PREFIX}.<app name>")
    app.set_defaults(function=command_macos_app)
    return parser


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    args = build_parser().parse_args()
    args.function(args)


if __name__ == "__main__":
    sys.exit(main())
