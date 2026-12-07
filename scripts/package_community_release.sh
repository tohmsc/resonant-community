#!/bin/zsh
# Package a distributable Resonant Community Edition DMG for macOS.
#
# Usage:
#   scripts/package_community_release.sh [--plain-dmg | --styled-dmg]
#                                         [--output-dir <dir>] [--skip-notarize]
#
# Options:
#   --plain-dmg       Build a plain UDZO DMG with hdiutil only. Safe in headless
#                     shells and CI. This is the default when CI is set.
#   --styled-dmg      Build a Finder-styled DMG (background and icon layout) when
#                     scripts/dmg_background.png exists. Needs a logged-in GUI
#                     session because Finder lays out the window.
#   --output-dir DIR  Where to write the DMG and SHA256SUMS.txt (default: release).
#   --skip-notarize   Sign with Developer ID but do not submit to Apple.
#
# Signing (all optional; nothing in this script is tied to one developer):
#   RESONANT_CODESIGN_IDENTITY   Signing identity. When unset, the first
#                                "Developer ID Application:" identity in the
#                                keychain is used, else ad-hoc ("-").
#   APPLE_API_KEY                App Store Connect API key: a path to the .p8
#                                file or the key contents.
#   APPLE_API_KEY_ID, APPLE_API_ISSUER
#   or APPLE_ID, APPLE_APP_SPECIFIC_PASSWORD, APPLE_TEAM_ID
#
# Without a Developer ID identity the DMG is ad-hoc signed and not notarized.
# That is fine for local testing; macOS Gatekeeper will block it on other Macs.
#
# Remote service configuration (Convex, auth, PostHog, Sentry, Sparkle) is
# scrubbed from the environment unless RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_INPUT="release"
DMG_STYLE=""
SKIP_NOTARIZE=0
APP_BUNDLE_NAME="Resonant Community.app"
VOLUME_NAME="Resonant Community"
OPERATOR_PLIST_KEYS=(
    ResonantAuthBaseURL
    ResonantConvexCloudURL
    ResonantPostHogAPIKey
    ResonantSentryDSN
    ResonantSentryProject
    SUFeedURL
    SUPublicEDKey
)
EXPECTED_THIRD_PARTY_LICENSES=14

log() { print -u2 -- "==> $*"; }
note() { print -u2 -- "    $*"; }
warn() { print -u2 -- "Warning: $*"; }
fail() { print -u2 -- "Error: $*"; exit 1; }

usage() {
    sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
}

while (( $# > 0 )); do
    case "$1" in
        --plain-dmg) DMG_STYLE="plain"; shift ;;
        --styled-dmg) DMG_STYLE="styled"; shift ;;
        --output-dir)
            (( $# >= 2 )) || fail "--output-dir needs a directory"
            OUTPUT_INPUT="$2"
            shift 2
            ;;
        --output-dir=*) OUTPUT_INPUT="${1#--output-dir=}"; shift ;;
        --skip-notarize) SKIP_NOTARIZE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; fail "unknown option '$1'" ;;
    esac
done

if [[ -z "$DMG_STYLE" ]]; then
    if [[ -n "${CI:-}" ]]; then
        DMG_STYLE="plain"
    else
        DMG_STYLE="styled"
    fi
fi
if [[ "$DMG_STYLE" == "styled" && ! -f "$ROOT_DIR/scripts/dmg_background.png" ]]; then
    note "scripts/dmg_background.png not found; building a plain DMG."
    DMG_STYLE="plain"
fi

for tool in codesign ditto hdiutil shasum security plutil; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool '$tool' is not available"
done

mkdir -p -- "$OUTPUT_INPUT"
OUTPUT_DIR="$(cd "$OUTPUT_INPUT" && pwd)"
case "$OUTPUT_DIR/" in
    "$ROOT_DIR/.build/"*) fail "choose an output directory outside .build" ;;
esac

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/resonant-community-release.XXXXXX")"
MOUNT_POINT=""
cleanup() {
    if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]]; then
        hdiutil detach "$MOUNT_POINT" -force >/dev/null 2>&1 || true
    fi
    /bin/rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT INT TERM

# --- Clean-room Community configuration -------------------------------------

export RESONANT_DISTRIBUTION=community
export RESONANT_RELEASE_BUILD=1
export RESONANT_REQUIRE_POSTHOG_API_KEY=false
export RESONANT_REQUIRE_SENTRY_DSN=false
export RESONANT_SKIP_SENTRY_UPLOAD=1

ALLOW_REMOTE_CONFIG="${RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG:-0}"
if [[ "$ALLOW_REMOTE_CONFIG" == "1" ]]; then
    warn "RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1: embedding the caller's remote-service configuration."
    warn "You are responsible for those services, their privacy policy and their costs."
else
    unset RESONANT_CONVEX_CLOUD_URL RESONANT_DEV_CONVEX_CLOUD_URL RESONANT_AUTH_BASE_URL
    unset RESONANT_POSTHOG_API_KEY POSTHOG_API_KEY RESONANT_POSTHOG_HOST POSTHOG_HOST
    unset RESONANT_SENTRY_DSN SENTRY_DSN RESONANT_SENTRY_PROJECT SENTRY_PROJECT
    unset RESONANT_SPARKLE_FEED_URL RESONANT_SPARKLE_PUBLIC_ED_KEY
fi

# --- Plist hygiene ------------------------------------------------------------

read_plist() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
}

verify_plist_hygiene() {
    local plist="$1"
    local label="$2"
    local key value
    local -a problems=()

    [[ -f "$plist" ]] || fail "$label: Info.plist not found at $plist"

    if [[ "$ALLOW_REMOTE_CONFIG" != "1" ]]; then
        for key in "${OPERATOR_PLIST_KEYS[@]}"; do
            value="$(read_plist "$plist" "$key")"
            if [[ -n "$value" ]]; then
                problems+=("$key is not empty")
            else
                note "$label: $key = (empty)"
            fi
        done
    fi

    value="$(read_plist "$plist" SUEnableAutomaticChecks)"
    [[ "$value" == "false" ]] || problems+=("SUEnableAutomaticChecks is '$value', expected false")
    value="$(read_plist "$plist" SUAutomaticallyUpdate)"
    [[ "$value" == "false" ]] || problems+=("SUAutomaticallyUpdate is '$value', expected false")
    note "$label: SUEnableAutomaticChecks = false, SUAutomaticallyUpdate = false"

    value="$(read_plist "$plist" CFBundleIdentifier)"
    [[ "$value" != "com.resonance.resonant"* ]] || problems+=("CFBundleIdentifier '$value' belongs to the official edition")
    note "$label: CFBundleIdentifier = ${value:-(unset)}"

    if (( ${#problems[@]} > 0 )); then
        printf '  %s\n' "${problems[@]}" >&2
        fail "$label failed Community plist hygiene"
    fi
}

verify_app_bundle() {
    local app_dir="$1"
    local label="$2"
    local resources="$app_dir/Contents/Resources"
    local document license_count

    verify_plist_hygiene "$app_dir/Contents/Info.plist" "$label"

    for document in LICENSE NOTICE MODEL-LICENSES.md; do
        [[ -f "$resources/$document" ]] || fail "$label: missing Resources/$document"
    done
    license_count="$(find "$resources/ThirdPartyLicenses" -type f 2>/dev/null | wc -l | tr -d ' ')"
    [[ "$license_count" == "$EXPECTED_THIRD_PARTY_LICENSES" ]] \
        || fail "$label: expected $EXPECTED_THIRD_PARTY_LICENSES ThirdPartyLicenses files, found $license_count"
    note "$label: LICENSE, NOTICE, MODEL-LICENSES.md and $license_count ThirdPartyLicenses present"
}

# --- Signing identity -----------------------------------------------------------

SIGNING_IDENTITY="${RESONANT_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
    SIGNING_IDENTITY="-"
fi

IS_DEVELOPER_ID=0
if [[ "$SIGNING_IDENTITY" == "Developer ID Application:"* ]]; then
    IS_DEVELOPER_ID=1
elif [[ "$SIGNING_IDENTITY" != "-" ]]; then
    # The identity may be given as a SHA-1 hash; look up its certificate name.
    identity_line="$(security find-identity -v -p codesigning 2>/dev/null | grep -F -- "$SIGNING_IDENTITY" || true)"
    if [[ "$identity_line" == *"Developer ID Application:"* ]]; then
        IS_DEVELOPER_ID=1
    fi
fi

if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    warn "No Developer ID Application identity found. Building an ad-hoc signed DMG."
    warn "Ad-hoc builds are not notarized; Gatekeeper blocks them on other Macs."
elif [[ "$IS_DEVELOPER_ID" != "1" ]]; then
    warn "Signing identity is not a Developer ID Application certificate."
    warn "The DMG is suitable for local testing only and will not be notarized."
fi
export RESONANT_CODESIGN_IDENTITY="$SIGNING_IDENTITY"

# --- Notarization credentials ---------------------------------------------------

NOTARY_ARGS=()
NOTARY_MODE=""
if [[ -n "${APPLE_API_KEY:-}" && -n "${APPLE_API_KEY_ID:-}" && -n "${APPLE_API_ISSUER:-}" ]]; then
    api_key_path="$APPLE_API_KEY"
    if [[ ! -f "$api_key_path" ]]; then
        # Key contents rather than a path: write them to a private temp file.
        api_key_path="$WORK_DIR/AuthKey.p8"
        ( umask 077; print -rn -- "$APPLE_API_KEY" > "$api_key_path" )
    fi
    NOTARY_ARGS=(--key "$api_key_path" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
    NOTARY_MODE="App Store Connect API key"
elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" && -n "${APPLE_TEAM_ID:-}" ]]; then
    NOTARY_ARGS=(--apple-id "$APPLE_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD" --team-id "$APPLE_TEAM_ID")
    NOTARY_MODE="Apple ID app-specific password"
fi

NOTARIZE=0
if [[ "$IS_DEVELOPER_ID" == "1" ]]; then
    if [[ "$SKIP_NOTARIZE" == "1" ]]; then
        note "Notarization skipped (--skip-notarize)."
    elif [[ -z "$NOTARY_MODE" ]]; then
        note "Notarization skipped: credentials not set (APPLE_API_KEY + APPLE_API_KEY_ID + APPLE_API_ISSUER,"
        note "or APPLE_ID + APPLE_APP_SPECIFIC_PASSWORD + APPLE_TEAM_ID). The DMG is signed but not notarized."
    else
        command -v xcrun >/dev/null 2>&1 || fail "xcrun is required for notarization"
        NOTARIZE=1
    fi
fi

notary_submit() {
    local upload_path="$1"
    local label="$2"
    local response="$WORK_DIR/notary-$label.json"
    local notary_status submission_id

    log "Submitting $label to Apple notary service ($NOTARY_MODE)"
    if ! xcrun notarytool submit "$upload_path" "${NOTARY_ARGS[@]}" \
            --wait --output-format json > "$response"; then
        cat "$response" >&2 2>/dev/null || true
        fail "notarytool submit failed for $label"
    fi

    notary_status="$(plutil -extract status raw -o - "$response" 2>/dev/null || echo Unknown)"
    submission_id="$(plutil -extract id raw -o - "$response" 2>/dev/null || true)"
    note "$label notarization: $notary_status${submission_id:+ (submission $submission_id)}"
    if [[ "$notary_status" != "Accepted" ]]; then
        if [[ -n "$submission_id" ]]; then
            xcrun notarytool log "$submission_id" "${NOTARY_ARGS[@]}" >&2 || true
        fi
        fail "notarization was not accepted for $label (status: $notary_status)"
    fi
}

# --- Tracked configuration ------------------------------------------------------

log "Checking tracked Info.plist"
verify_plist_hygiene "$ROOT_DIR/Sources/Resonant/Info.plist" "tracked Info.plist"

# --- Build and package the app ---------------------------------------------------

APP_STAGE_DIR="$WORK_DIR/app"
mkdir -p "$APP_STAGE_DIR"
log "Packaging $APP_BUNDLE_NAME (release, signing identity: $([[ "$SIGNING_IDENTITY" == "-" ]] && echo ad-hoc || echo "$SIGNING_IDENTITY"))"
RESONANT_APP_OUTPUT_DIR="$APP_STAGE_DIR" "$ROOT_DIR/scripts/package_app.sh" release >&2

APP_DIR="$APP_STAGE_DIR/$APP_BUNDLE_NAME"
[[ -d "$APP_DIR" ]] || fail "package_app.sh did not produce $APP_DIR"

log "Checking packaged app"
verify_app_bundle "$APP_DIR" "packaged app"
codesign --verify --deep --strict "$APP_DIR"
note "codesign --verify --deep --strict: ok"

APP_VERSION="$(read_plist "$APP_DIR/Contents/Info.plist" CFBundleShortVersionString)"
[[ -n "$APP_VERSION" ]] || fail "packaged app has no CFBundleShortVersionString"
[[ "$APP_VERSION" =~ ^[0-9A-Za-z][0-9A-Za-z.+-]*$ ]] || fail "unexpected app version '$APP_VERSION'"
ARCH="${RESONANT_RELEASE_ARCH:-$(uname -m)}"
DMG_NAME="Resonant-Community-${APP_VERSION}-${ARCH}.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"

# --- Notarize the app ----------------------------------------------------------------

if [[ "$NOTARIZE" == "1" ]]; then
    APP_ZIP="$WORK_DIR/Resonant-Community-app.zip"
    ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$APP_ZIP"
    notary_submit "$APP_ZIP" "app"
    xcrun stapler staple "$APP_DIR"
    xcrun stapler validate "$APP_DIR"
    spctl -a -vvv -t execute "$APP_DIR"
    /bin/rm -f -- "$APP_ZIP"
fi

# --- Build the DMG ---------------------------------------------------------------------

create_plain_dmg() {
    local source_dir="$WORK_DIR/dmg-source"
    /bin/rm -rf -- "$source_dir"
    mkdir -p "$source_dir"
    ditto "$APP_DIR" "$source_dir/$APP_BUNDLE_NAME"
    ln -s /Applications "$source_dir/Applications"
    hdiutil create -srcfolder "$source_dir" -volname "$VOLUME_NAME" -fs HFS+ \
        -format UDZO -imagekey zlib-level=9 -ov "$DMG_PATH" >/dev/null
    /bin/rm -rf -- "$source_dir"
}

create_styled_dmg() {
    local rw_dmg="$WORK_DIR/styled-rw.dmg"
    local size_mb volume_path suffix
    size_mb="$(du -sm "$APP_DIR" | awk '{print $1 + 200}')"
    volume_path="/Volumes/$VOLUME_NAME"

    for suffix in "" " 1" " 2" " 3" " 4" " 5"; do
        if [[ -d "$volume_path$suffix" ]]; then
            hdiutil detach "$volume_path$suffix" -force >/dev/null 2>&1 || true
        fi
    done

    hdiutil create -size "${size_mb}m" -fs HFS+ -volname "$VOLUME_NAME" -ov "$rw_dmg" >/dev/null
    hdiutil attach "$rw_dmg" -noverify -nobrowse >/dev/null
    MOUNT_POINT="$volume_path"
    ditto "$APP_DIR" "$volume_path/$APP_BUNDLE_NAME"
    ln -s /Applications "$volume_path/Applications"
    mkdir -p "$volume_path/.background"
    cp "$ROOT_DIR/scripts/dmg_background.png" "$volume_path/.background/background.png"
    sync
    hdiutil detach "$volume_path" >/dev/null
    MOUNT_POINT=""

    hdiutil attach "$rw_dmg" -noverify >/dev/null
    MOUNT_POINT="$volume_path"
    sleep 2
    osascript <<APPLESCRIPT
        tell application "Finder"
            tell disk "$VOLUME_NAME"
                open
                set current view of container window to icon view
                set toolbar visible of container window to false
                set statusbar visible of container window to false
                set bounds of container window to {100, 100, 760, 580}
                delay 1
                set theViewOptions to icon view options of container window
                set arrangement of theViewOptions to not arranged
                set icon size of theViewOptions to 100
                set background picture of theViewOptions to file ".background:background.png"
                set position of item "$APP_BUNDLE_NAME" of container window to {175, 300}
                set position of item "Applications" of container window to {485, 300}
                update without registering applications
                delay 2
                close
            end tell
        end tell
APPLESCRIPT
    sync
    sleep 1
    hdiutil detach "$volume_path" >/dev/null
    MOUNT_POINT=""
    hdiutil convert "$rw_dmg" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH" >/dev/null
    /bin/rm -f -- "$rw_dmg"
}

log "Creating $DMG_STYLE DMG: $DMG_NAME"
/bin/rm -f -- "$DMG_PATH"
if [[ "$DMG_STYLE" == "styled" ]]; then
    create_styled_dmg
else
    create_plain_dmg
fi

# --- Sign and notarize the DMG ------------------------------------------------------

if [[ "$IS_DEVELOPER_ID" == "1" ]]; then
    log "Signing DMG with Developer ID"
    codesign --force --sign "$SIGNING_IDENTITY" --timestamp "$DMG_PATH"
    codesign --verify --strict "$DMG_PATH"
fi

if [[ "$NOTARIZE" == "1" ]]; then
    notary_submit "$DMG_PATH" "dmg"
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
    spctl -a -vvv -t open --context context:primary-signature "$DMG_PATH"
fi

# --- Verify the DMG contents ------------------------------------------------------------

log "Verifying DMG contents"
MOUNT_POINT="$WORK_DIR/verify-mount"
mkdir -p "$MOUNT_POINT"
hdiutil attach "$DMG_PATH" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT_POINT" >/dev/null
verify_app_bundle "$MOUNT_POINT/$APP_BUNDLE_NAME" "DMG app"
[[ -L "$MOUNT_POINT/Applications" ]] || fail "DMG is missing the /Applications symlink"
hdiutil detach "$MOUNT_POINT" >/dev/null
MOUNT_POINT=""

# --- Checksums ------------------------------------------------------------------------------

( cd "$OUTPUT_DIR" && shasum -a 256 "$DMG_NAME" > SHA256SUMS.txt )

if [[ "$NOTARIZE" == "1" ]]; then
    SIGNING_SUMMARY="Developer ID signed, notarized and stapled"
elif [[ "$IS_DEVELOPER_ID" == "1" ]]; then
    SIGNING_SUMMARY="Developer ID signed, not notarized"
elif [[ "$SIGNING_IDENTITY" == "-" ]]; then
    SIGNING_SUMMARY="ad-hoc signed, not notarized"
else
    SIGNING_SUMMARY="signed with a development identity, not notarized"
fi

log "Done"
note "DMG:      $DMG_PATH"
note "Version:  $APP_VERSION ($ARCH)"
note "Signing:  $SIGNING_SUMMARY"
note "SHA-256:  $(awk '{print $1}' "$OUTPUT_DIR/SHA256SUMS.txt")"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        print -- "dmg_path=$DMG_PATH"
        print -- "dmg_name=$DMG_NAME"
        print -- "version=$APP_VERSION"
        print -- "notarized=$NOTARIZE"
    } >> "$GITHUB_OUTPUT"
fi

print -- "$DMG_PATH"
