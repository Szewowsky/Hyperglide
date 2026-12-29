# Helper library for Hyperglide DMG release packaging and verification.
# Intentionally defines functions only and executes nothing when sourced.

dmg_filename() {
    local version="${1:-}"
    if [[ -z "$version" ]]; then
        echo "error: version is required to build DMG filename." >&2
        return 1
    fi
    local normalized="${version// /-}"
    printf 'Hyperglide-%s-arm64.dmg\n' "$normalized"
}

extract_developer_id_identity() {
    local codesign_output="${1:-}"
    local identity
    identity="$(printf '%s\n' "$codesign_output" | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p' | head -n 1)"
    if [[ -z "$identity" ]]; then
        echo "error: app is not signed with a Developer ID Application certificate." >&2
        return 1
    fi
    printf '%s\n' "$identity"
}

validate_notary_profile() {
    local profile="${1:-}"
    if [[ -z "$profile" ]]; then
        echo "error: notarytool keychain profile name is empty." >&2
        return 1
    fi
    if ! command -v xcrun >/dev/null 2>&1; then
        echo "error: 'xcrun' not found. Install Xcode command line tools." >&2
        return 1
    fi
    local output
    if ! output="$(xcrun notarytool history --keychain-profile "$profile" </dev/null 2>&1)"; then
        echo "error: notarytool keychain profile '$profile' could not be validated." >&2
        if [[ -n "$output" ]]; then
            printf '%s\n' "$output" >&2
        fi
        return 1
    fi
}

verify_release_app_signature() {
    local app_path="${1:-}"
    local expected_bundle_id="${2:-app.hyperglide.mac}"
    local executable_path="$app_path/Contents/MacOS/Glide"
    local info_plist="$app_path/Contents/Info.plist"

    if [[ ! -d "$app_path" || ! -x "$executable_path" || ! -f "$info_plist" ]]; then
        echo "error: incomplete app bundle at $app_path" >&2
        return 1
    fi

    local archs
    archs="$(lipo -archs "$executable_path")"
    if [[ "$archs" != "arm64" ]]; then
        echo "error: expected arm64-only app binary, got '$archs'" >&2
        return 1
    fi

    local bundle_id
    bundle_id="$(plutil -extract CFBundleIdentifier raw "$info_plist")"
    if [[ "$bundle_id" != "$expected_bundle_id" ]]; then
        echo "error: expected CFBundleIdentifier '$expected_bundle_id', got '$bundle_id'" >&2
        return 1
    fi

    local sig
    sig="$(codesign -dvv "$app_path" 2>&1)"
    if ! is_developer_id_identity "$sig"; then
        echo "error: release build must be signed with Developer ID Application." >&2
        return 1
    fi
    if [[ "$sig" != *"flags=0x10000(runtime)"* ]]; then
        echo "error: release build is missing Hardened Runtime (flags=0x10000(runtime))." >&2
        return 1
    fi
    if [[ "$sig" != *"Timestamp="* ]]; then
        echo "error: release build is missing a secure timestamp." >&2
        return 1
    fi

    local helper="$app_path/Contents/Helpers/hyperglide-mcp"
    if [[ ! -x "$helper" || -L "$helper" || "$(lipo -archs "$helper")" != "arm64" ]]; then
        echo "error: missing or invalid arm64 MCP helper" >&2
        return 1
    fi
    local helper_sig team
    helper_sig="$(codesign -dvv "$helper" 2>&1)" || return 1
    team="$(sed -n 's/^TeamIdentifier=//p' <<<"$sig")"
    if [[ -z "$team" || "$helper_sig" != *"flags=0x10000(runtime)"* || "$helper_sig" != *"Timestamp="* ]] ||
       ! is_developer_id_identity "$helper_sig" ||
       ! grep -Fxq "TeamIdentifier=$team" <<<"$helper_sig" ||
       ! grep -Fxq "Identifier=$expected_bundle_id.mcp" <<<"$helper_sig"; then
        echo "error: MCP helper signature does not match the release" >&2
        return 1
    fi
    local helper_entitlements
    helper_entitlements="$(codesign -d --entitlements :- "$helper" 2>/dev/null)" || return 1
    if [[ -n "$helper_entitlements" ]]; then
        echo "error: MCP helper must have no entitlements" >&2
        return 1
    fi
    codesign --verify --strict "$helper" || return 1
    codesign --verify --deep --strict "$app_path" || return 1

    local entitlements
    entitlements="$(codesign -d --entitlements :- "$app_path" 2>/dev/null || true)"
    if [[ "$entitlements" != *"com.apple.security.device.audio-input"* ]]; then
        echo "error: release build is missing expected audio-input entitlement." >&2
        return 1
    fi
    if [[ "$entitlements" != *"com.apple.security.automation.apple-events"* ]]; then
        echo "error: release build is missing expected apple-events entitlement." >&2
        return 1
    fi
}

check_gatekeeper_output() {
    local spctl_output="${1:-}"
    [[ "$spctl_output" == *"source=Notarized Developer ID"* ]]
}

redact_spctl_output() {
    local spctl_output="${1:-}"
    printf '%s\n' "$spctl_output" | sed -E 's/^origin=Developer ID Application:.*$/origin=Developer ID Application/'
}
