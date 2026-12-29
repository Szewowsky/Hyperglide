#!/usr/bin/env bash
# Builds Hyperglide in release mode and assembles a signed app bundle at build/Hyperglide.app.
#
#   scripts/build_app.sh             build and sign build/Hyperglide.app
#   scripts/build_app.sh --install   also copy the app to ~/Applications
#
# Signing: set CODESIGN_IDENTITY to choose an identity. Otherwise the first valid
# "Apple Development" or "Developer ID Application" identity in your keychain is used, and
# failing that the app is signed ad hoc.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# The bundle id uses `app.hyperglide.mac` so Hyperglide does not collide with an existing Glide install.
# The executable stays `Glide`.
APP_NAME="Hyperglide"
EXECUTABLE_NAME="Glide"
HELPER_NAME="hyperglide-mcp"
BUNDLE_ID="app.hyperglide.mac"
VERSION="0.6.0"
BUILD_NUMBER="45"

BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
APP_DIR="$BUILD_DIR/$APP_NAME.app"
HELPER="$APP_DIR/Contents/Helpers/$HELPER_NAME"
ICON_CACHE="${ICON_CACHE:-$ROOT/build/cache/AppIcon.icns}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"

usage() {
    echo "usage: $(basename "$0") [--install]"
    echo "  --install   copy the built app to ~/Applications"
}

install_app=0
for arg in "$@"; do
    case "$arg" in
        --install) install_app=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown option: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

for tool in swift codesign iconutil lipo plutil security strip; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "error: '$tool' not found. Install the Xcode command line tools: xcode-select --install" >&2
        exit 1
    fi
done

source "$SCRIPT_DIR/lib/arch.sh"
require_apple_silicon

source "$SCRIPT_DIR/lib/swift_version.sh"
require_swift_version "6.2"

cd "$ROOT"

# --- Compile ---------------------------------------------------------------------------

echo "==> Building $APP_NAME (release, arm64)"
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
for product in "$EXECUTABLE_NAME" "$HELPER_NAME"; do
    swift build -c release --arch arm64 --jobs 1 -Xswiftc -num-threads -Xswiftc 1 --product "$product"
    if [[ ! -x "$BIN_DIR/$product" || "$(lipo -archs "$BIN_DIR/$product")" != "arm64" ]]; then
        echo "error: expected an arm64-only executable at $BIN_DIR/$product" >&2
        exit 1
    fi
done

# --- Icon (cached; delete build/cache to regenerate) ------------------------------------

if [[ ! -f "$ICON_CACHE" || "$SCRIPT_DIR/make_icon.swift" -nt "$ICON_CACHE" || "$SCRIPT_DIR/logo.png" -nt "$ICON_CACHE" ]]; then
    echo "==> Drawing app icon"
    icon_tmp="$(mktemp -d "${TMPDIR:-/tmp}/glide-icon.XXXXXX")"
    trap 'rm -rf "$icon_tmp"' EXIT
    swift "$SCRIPT_DIR/make_icon.swift" "$icon_tmp/AppIcon.iconset"
    mkdir -p "$(dirname "$ICON_CACHE")"
    iconutil -c icns "$icon_tmp/AppIcon.iconset" -o "$ICON_CACHE"
fi

# --- Bundle ----------------------------------------------------------------------------

echo "==> Assembling $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$APP_DIR/Contents/Helpers"
cp "$BIN_DIR/$EXECUTABLE_NAME" "$APP_DIR/Contents/MacOS/$EXECUTABLE_NAME"
cp "$BIN_DIR/$HELPER_NAME" "$HELPER"
cp "$ICON_CACHE" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$ROOT/LICENSE" "$APP_DIR/Contents/Resources/LICENSE"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP_DIR/Contents/Resources/THIRD_PARTY_NOTICES.md"
for lang in en pl; do
    mkdir -p "$APP_DIR/Contents/Resources/$lang.lproj"
    cp "$ROOT/Sources/Glide/Resources/$lang.lproj/InfoPlist.strings" "$APP_DIR/Contents/Resources/$lang.lproj/InfoPlist.strings"
    cp "$ROOT/Sources/GlideCore/Resources/$lang.lproj/Localizable.strings" "$APP_DIR/Contents/Resources/$lang.lproj/Localizable.strings"
    plutil -lint -s "$APP_DIR/Contents/Resources/$lang.lproj/InfoPlist.strings"
    plutil -lint -s "$APP_DIR/Contents/Resources/$lang.lproj/Localizable.strings"
done
printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>pl</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Hyperglide uses the microphone when you talk to it. A model on this Mac or Apple turns your speech into text, depending on your choice.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>When you hold the Astra clip shortcut, Hyperglide captures up to 10 seconds of Mac audio with screen frames for analysis by OpenAI.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Apple turns your speech into text. Audio may be sent to Apple's servers. Hyperglide uses this only with your consent.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Before Hyperglide deletes files at your request, it asks Finder which ones are selected, to show you the full list.</string>
</dict>
</plist>
PLIST
plutil -lint -s "$APP_DIR/Contents/Info.plist"

# Debug symbols carry source paths from the build machine. This changes the files, so it has to come before signing.
strip -S "$APP_DIR/Contents/MacOS/$EXECUTABLE_NAME" "$HELPER"

# --- Sign ------------------------------------------------------------------------------

source "$SCRIPT_DIR/lib/signing.sh"

ENTITLEMENTS_PLIST="$SCRIPT_DIR/Hyperglide.entitlements"
identity="${CODESIGN_IDENTITY:-}"
identity_label=""
if [[ -z "$identity" ]]; then
    # Lines look like:  1) 0123...ABCD "Developer ID Application: Name (TEAMID)"
    # Revoked or otherwise broken certificates carry CSSMERR_* and are skipped.
    # Prefer Developer ID Application when available so distribution builds get Hardened Runtime + timestamp.
    identities="$(security find-identity -v -p codesigning 2>/dev/null | grep -v 'CSSMERR')" || true
    match="$(grep -E '"Developer ID Application:' <<<"$identities" | head -n 1)" || true
    if [[ -z "$match" ]]; then
        match="$(grep -E '"Apple Development:' <<<"$identities" | head -n 1)" || true
    fi
    if [[ -n "$match" ]]; then
        identity="$(awk '{ print $2 }' <<<"$match")"
        identity_label="$(sed -E 's/^[^"]*"(.*)"[^"]*$/\1/' <<<"$match")"
    fi
else
    identity_label="$(resolve_signing_identity_label "$identity" || printf '%s' "$identity")"
fi

if [[ -z "$identity" ]]; then
    identity="-"
    identity_label="ad hoc"
    echo "warning: no Apple Development or Developer ID identity found; signing ad hoc." >&2
    echo "warning: macOS ties privacy permissions to the signature, so with an ad hoc signature" >&2
    echo "warning: it will ask for Screen Recording, Accessibility and Microphone again after every rebuild." >&2
    echo "warning: Set CODESIGN_IDENTITY or create a free Apple Development certificate in Xcode to avoid this." >&2
fi

display_identity="$(redact_identity_label "$identity" "$identity_label")"
# Sign inside out. The stdio helper must never inherit the app's microphone or Apple Events entitlements.
if is_developer_id_identity "$identity_label"; then
    plutil -lint -s "$ENTITLEMENTS_PLIST"
    echo "==> Signing with $display_identity (Hardened Runtime)"
    codesign --force --options runtime --timestamp --identifier "$BUNDLE_ID.mcp" --sign "$identity" "$HELPER"
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS_PLIST" --sign "$identity" "$APP_DIR"
else
    echo "==> Signing with $display_identity"
    codesign --force --options runtime --identifier "$BUNDLE_ID.mcp" --sign "$identity" "$HELPER"
    codesign --force --sign "$identity" "$APP_DIR"
fi
codesign --verify --strict "$HELPER"
codesign --verify --deep --strict "$APP_DIR"

# --- Install (optional) ----------------------------------------------------------------

final_app="$APP_DIR"
if [[ "$install_app" -eq 1 ]]; then
    mkdir -p "$INSTALL_DIR"
    rm -rf "$INSTALL_DIR/$APP_NAME.app"
    ditto "$APP_DIR" "$INSTALL_DIR/$APP_NAME.app"
    final_app="$INSTALL_DIR/$APP_NAME.app"
    echo "==> Installed to $final_app"
fi

echo
echo "Built $final_app"
echo "Run it with:"
echo "  open \"$final_app\""
echo "Hyperglide has no Dock icon. Press Control-Option-Space (the default shortcut) to show the command bar."
