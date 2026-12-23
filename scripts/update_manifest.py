#!/usr/bin/env python3
"""Writes updates/preview.json, the file installed copies read to learn about a new version, from a finished DMG.

    python3 scripts/update_manifest.py ~/Downloads/Hyperglide-0.6.0-preview.8-arm64.dmg \\
        --name "0.6.0 Preview 8" \\
        --url https://github.com/Szewowsky/Hyperglide/releases/download/v0.6.0-preview.8/Hyperglide-0.6.0-preview.8-arm64.dmg \\
        --release-url https://github.com/Szewowsky/Hyperglide/releases/tag/v0.6.0-preview.8 \\
        --pl "Pierwszy punkt" --pl "Drugi punkt" --en "First point" --en "Second point"

Version, build and the oldest macOS come from the app in the image, size and SHA-256 from the file itself. Nothing
is sent anywhere. Publish the DMG first, download it from --url and compare it, and only then push the JSON.

The rules for each field are those of UpdateManifest in Sources/GlideCore/UpdateManifest.swift.
"""
import argparse
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import unicodedata
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "app.hyperglide.mac"
TEAM_ID = "QR2UBZTURX"
SIZE_LIMIT = 200 * 1024 * 1024
VERSION = re.compile(r"[0-9]{1,9}(\.[0-9]{1,9}){0,3}")
# What the installed app demands of a package, so a dry-run DMG can't be announced by mistake.
REQUIREMENT = (f'=anchor apple generic and identifier "{BUNDLE_ID}"'
               " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
               " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
               f' and certificate leaf[subject.OU] = "{TEAM_ID}" and notarized')


def numbers(text):
    """[0, 6, 0, 0] for "0.6.0", padded so that 0.6 equals 0.6.0."""
    if not isinstance(text, str) or not VERSION.fullmatch(text):
        sys.exit(f"error: not a version number: {text!r}")
    parts = [int(part) for part in text.split(".")]
    return parts + [0] * (4 - len(parts))


def plain(text, limit, what):
    """Text for a small window: not blank, not endless, without line breaks or invisible marks."""
    if not text.strip() or len(text) > limit or any(unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp") for c in text):
        sys.exit(f"error: {what} must be one line of 1 to {limit} characters: {text!r}")
    return text


def address(text, what):
    try:
        url = urlsplit(text)
        trusted = (url.scheme == "https" and url.username is None and url.password is None and url.port in (None, 443)
                   and url.hostname == "github.com" and url.path.startswith("/Szewowsky/Hyperglide/releases/")
                   and not {".", ".."} & set(unquote(url.path).split("/")))
    except ValueError:
        trusted = False
    if not trusted or not re.fullmatch(r"[!-~]+", text):
        sys.exit(f"error: {what} must be an address of a release of Szewowsky/Hyperglide on github.com: {text!r}")
    return text


def read_app(dmg, check_signature):
    """The Info.plist of the one app in the image."""
    with tempfile.TemporaryDirectory(prefix="hyperglide-manifest-") as folder:
        attached = subprocess.run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                                   "-mountrandom", folder, "-plist", str(dmg)], capture_output=True, stdin=subprocess.DEVNULL)
        if attached.returncode != 0:
            sys.exit(f"error: can't open {dmg}: {attached.stderr.decode(errors='replace').strip()}")
        entities = plistlib.loads(attached.stdout)["system-entities"]
        device = min((entity["dev-entry"] for entity in entities), key=len)
        try:
            mounted = [entity["mount-point"] for entity in entities if "mount-point" in entity]
            apps = [app for volume in mounted for app in Path(volume).glob("*.app") if not app.is_symlink()]
            if len(apps) != 1:
                sys.exit(f"error: {len(apps)} apps in the image instead of one")
            if check_signature:
                result = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", "-R", REQUIREMENT, str(apps[0])],
                                        capture_output=True)
                if result.returncode != 0:
                    sys.exit("error: the app isn't signed with Developer ID and notarized, installed copies would refuse it. "
                             "Build it with scripts/release_dmg.sh --notarize")
            return plistlib.loads((apps[0] / "Contents/Info.plist").read_bytes())
        finally:
            subprocess.run(["/usr/bin/hdiutil", "detach", device, "-force", "-quiet"], capture_output=True)


def check_newer(output, short, build):
    if not output.exists():
        return
    try:
        current = json.loads(output.read_text(encoding="utf-8"))
        current_short, current_build = current["shortVersion"], int(current["build"])
    except (ValueError, KeyError, TypeError) as error:
        sys.exit(f"error: can't read the current {output}: {error!r}")
    if build <= current_build:
        sys.exit(f"error: build {build} is not greater than {current_build} in {output}")
    if numbers(short) < numbers(current_short):
        sys.exit(f"error: version {short} is lower than {current_short} in {output}")


def main():
    parser = argparse.ArgumentParser(description="Writes updates/preview.json from a finished DMG. Sends nothing.")
    parser.add_argument("dmg", type=Path)
    parser.add_argument("--name", required=True, help='the version as people see it, such as "0.6.0 Preview 8"')
    parser.add_argument("--url", required=True, help="where the DMG can be downloaded")
    parser.add_argument("--release-url", required=True, help="the page with the full list of changes")
    parser.add_argument("--pl", action="append", default=[], help="a point of what's new in Polish; give it 2 or 3 times")
    parser.add_argument("--en", action="append", default=[], help="the same in English")
    parser.add_argument("--output", type=Path, default=ROOT / "updates/preview.json")
    parser.add_argument("--skip-signature-check", action="store_true", help="for tests with made-up apps")
    use = parser.parse_args()

    for language, points in (("--pl", use.pl), ("--en", use.en)):
        if len(points) not in (2, 3):
            sys.exit(f"error: give {language} two or three times")
        for point in points:
            plain(point, 140, language)
    plain(use.name, 60, "--name")
    address(use.url, "--url")
    address(use.release_url, "--release-url")
    if not use.dmg.is_file():
        sys.exit(f"error: no such file: {use.dmg}")
    size = use.dmg.stat().st_size
    if not 0 < size <= SIZE_LIMIT:
        sys.exit(f"error: {size} bytes, installed copies accept up to {SIZE_LIMIT}")

    info = read_app(use.dmg, check_signature=not use.skip_signature_check)
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        sys.exit(f"error: the app is {info.get('CFBundleIdentifier')}, not {BUNDLE_ID}")
    short, build = info.get("CFBundleShortVersionString"), info.get("CFBundleVersion")
    system = info.get("LSMinimumSystemVersion")
    numbers(short), numbers(system)
    if not isinstance(build, str) or not re.fullmatch(r"[0-9]{1,9}", build) or int(build) == 0:
        sys.exit(f"error: not a build number: {build!r}")
    check_newer(use.output, short, int(build))

    digest = hashlib.sha256()
    with use.dmg.open("rb") as file:
        while chunk := file.read(1 << 20):
            digest.update(chunk)
    manifest = {
        "shortVersion": short,
        "build": int(build),
        "displayVersion": use.name,
        "url": use.url,
        "sha256": digest.hexdigest(),
        "size": size,
        "minimumSystemVersion": system,
        "notes": {"pl": use.pl, "en": use.en},
        "releaseURL": use.release_url,
    }
    use.output.parent.mkdir(parents=True, exist_ok=True)
    part = use.output.with_name(use.output.name + ".part")
    part.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(part, use.output)
    print(f"{use.output}: {use.name}, {short} ({build}), {size} bytes, SHA-256 {digest.hexdigest()}")
    print("Nothing was sent. Push this file only after the DMG at --url downloads and has this SHA-256.")


if __name__ == "__main__":
    main()
