#!/usr/bin/env python3
"""Gives a Windows build the name and the look of its custom client config.

The client takes its name from custom.txt at run time. This script carries the
name to what is fixed when the build is made: the resources of the
executables, the file name of the executable and the icons. The installer
takes the name as --app-name of res/msi/preprocess.py.

Commands, in the order a build runs them:

  env      print CUSTOM_CLIENT_APP_NAME and CUSTOM_CLIENT_FILE_NAME for the
           following steps; prints nothing when the config names no app
  source   before the build: resources of the executables and their icons
  output   after the build: file name of the executable and the images the
           client loads from its assets

Icons and logos come from a directory of brand assets. Every file is optional:

  icon.ico         executables, installer, shortcuts
  icon.png         window and tray icon
  logo.png         logo on the main window, at most 300 x 96
  logo_light.png   logo for the light theme
  logo_dark.png    logo for the dark theme
                   Each logo may be an .svg instead. The client shows it as
                   large as its view box, and it goes before the .png
  License.rtf      text the installer asks the user to accept

Without icon.ico and icon.png the build keeps the stock icon. Without
License.rtf the installer shows the stock text under the name of the app.
"""
import argparse
import base64
import binascii
import json
import re
import shutil
import sys
from pathlib import Path

SIGNATURE_SIZE = 64
STOCK_APP_NAME = "RustDesk"
STOCK_EXECUTABLE = "rustdesk.exe"
# The client puts its name into file names and shell commands without quoting.
APP_NAME_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*\Z")
DEFAULT_ASSETS = "res/custom-client/branding"
RUNNER_RC = "flutter/windows/runner/Runner.rc"
PORTABLE_MANIFEST = "libs/portable/Cargo.toml"
# Where the build takes the icon of an executable or of the installer from.
ICON_TARGETS = (
    "res/icon.ico",
    "res/tray-icon.ico",
    "flutter/windows/runner/resources/app_icon.ico",
)
# What the client loads from its assets when the file is there.
CLIENT_ASSETS = ("icon.ico", "icon.png") + tuple(
    logo + suffix for logo in ("logo", "logo_light", "logo_dark") for suffix in (".svg", ".png")
)
CLIENT_ASSETS_DIR = "data/flutter_assets/assets"
INSTALLER_LICENSE = "res/msi/Package/License.rtf"


def fail(message):
    raise SystemExit(message)


def read_config(path):
    """Returns the config of a custom.txt. The client checks the signature."""
    try:
        signed = base64.b64decode(Path(path).read_text(encoding="ascii").strip(), validate=True)
    except OSError as error:
        fail(f"cannot read {path}: {error}")
    except (binascii.Error, ValueError):
        fail(f"{path} is not valid base64")
    try:
        config = json.loads(signed[SIGNATURE_SIZE:])
    except (UnicodeDecodeError, json.JSONDecodeError):
        fail(f"{path} does not hold a config")
    return config if isinstance(config, dict) else {}


def read_app_name(path):
    """Returns the app name of a custom.txt, or None if it names no app."""
    config = read_config(path)
    app_name = config.get("app-name")
    if not app_name or app_name == STOCK_APP_NAME:
        return None
    if not isinstance(app_name, str) or not APP_NAME_PATTERN.match(app_name):
        fail("app-name must consist of letters, digits and hyphens")
    return app_name


def require_app_name(path):
    app_name = read_app_name(path)
    if app_name is None:
        fail("the config names no app")
    return app_name


def check_resource_text(name, value):
    # The value ends up inside a quoted string of a resource script, and the
    # installer writes it into XML as it is.
    if not value.strip() or any(char in '"\\<>&' or ord(char) < 32 for char in value):
        fail(f"{name} must be plain text without quotes, backslashes, <, > and &")
    return value


def replace_once(text, pattern, replacement, what):
    result, count = re.subn(pattern, replacement, text, flags=re.MULTILINE)
    if count != 1:
        fail(f"expected one {what}, found {count}")
    return result


def set_values(path, values, pattern, describe):
    # newline="" keeps the line endings of the file.
    with open(path, encoding="utf-8", newline="") as file:
        text = file.read()
    for key, value in values.items():
        text = replace_once(
            text,
            pattern(key),
            lambda match, value=value: match.group(1) + value + match.group(2),
            f"{describe} {key} in {path}",
        )
    with open(path, "w", encoding="utf-8", newline="") as file:
        file.write(text)


def brand_runner_resources(root, app_name, manufacturer):
    set_values(
        root / RUNNER_RC,
        {
            "CompanyName": manufacturer,
            "FileDescription": f"{app_name} Remote Desktop",
            "InternalName": app_name,
            "OriginalFilename": f"{app_name}.exe",
            "ProductName": app_name,
        },
        lambda key: rf'^([ \t]*VALUE "{key}", ")[^"\r\n]*(" "\\0"[ \t]*\r?)$',
        "VALUE",
    )


def brand_portable_resources(root, app_name, manufacturer):
    # The stock manifest names no company, so its entry is new.
    set_values(
        root / PORTABLE_MANIFEST,
        {"LegalCopyright": f'CompanyName = "{manufacturer}"\n'},
        lambda key: rf'^()({key} = ")',
        "entry",
    )
    set_values(
        root / PORTABLE_MANIFEST,
        {
            "ProductName": app_name,
            "OriginalFilename": f"{app_name}.exe",
            "FileDescription": f"{app_name} Remote Desktop",
        },
        lambda key: rf'^({key} = ")[^"\r\n]*("[ \t]*\r?)$',
        "entry",
    )


def command_env(args):
    app_name = read_app_name(args.config)
    if app_name is None:
        return
    print(f"CUSTOM_CLIENT_APP_NAME={app_name}")
    print(f"CUSTOM_CLIENT_FILE_NAME={app_name.lower()}")


def command_source(args):
    root = Path(args.root)
    app_name = require_app_name(args.config)
    manufacturer = check_resource_text("manufacturer", args.manufacturer or app_name)
    brand_runner_resources(root, app_name, manufacturer)
    brand_portable_resources(root, app_name, manufacturer)
    icon = Path(args.assets) / "icon.ico"
    if icon.is_file():
        for target in ICON_TARGETS:
            shutil.copyfile(icon, root / target)
        print(f"icon of the executables: {icon}")
    else:
        print("no icon.ico in the brand assets, the executables keep the stock icon")
    license_text = Path(args.assets) / "License.rtf"
    if license_text.is_file():
        shutil.copyfile(license_text, root / INSTALLER_LICENSE)
        print(f"text of the installer: {license_text}")
    else:
        print("no License.rtf in the brand assets, the installer keeps the stock text")


def command_output(args):
    dist = Path(args.dist)
    app_name = require_app_name(args.config)
    executable = dist / STOCK_EXECUTABLE
    if not executable.is_file():
        fail(f"{executable} not found")
    assets_dir = dist / CLIENT_ASSETS_DIR
    if not assets_dir.is_dir():
        fail(f"{assets_dir} not found")
    copied = []
    for name in CLIENT_ASSETS:
        source = Path(args.assets) / name
        if source.is_file():
            shutil.copyfile(source, assets_dir / name)
            copied.append(name)
    executable.rename(dist / f"{app_name}.exe")
    print("brand assets: " + (", ".join(copied) if copied else "none"))
    if "icon.png" not in copied:
        print("no icon.png in the brand assets, the client keeps the stock icon")


def build_parser():
    parser = argparse.ArgumentParser(description="Brand a Windows build after its custom.txt")
    commands = parser.add_subparsers(dest="command", required=True)

    env = commands.add_parser("env", help="print the variables for the following build steps")
    env.add_argument("--config", required=True, help="path of custom.txt")
    env.set_defaults(function=command_env)

    source = commands.add_parser("source", help="brand the sources before the build")
    source.add_argument("--config", required=True, help="path of custom.txt")
    source.add_argument("--root", default=".", help="root of the source tree")
    source.add_argument("--assets", default=DEFAULT_ASSETS, help="directory of brand assets")
    source.add_argument("--manufacturer", default="",
                        help="company name in the resources; defaults to the app name")
    source.set_defaults(function=command_source)

    output = commands.add_parser("output", help="brand the built app folder")
    output.add_argument("--config", required=True, help="path of custom.txt")
    output.add_argument("--dist", required=True, help="the built app folder")
    output.add_argument("--assets", default=DEFAULT_ASSETS, help="directory of brand assets")
    output.set_defaults(function=command_output)
    return parser


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    args = build_parser().parse_args()
    args.function(args)


if __name__ == "__main__":
    sys.exit(main())
