#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
EXPLICIT_RESONANT_RELEASE_BUILD="${RESONANT_RELEASE_BUILD+x}"
EXPLICIT_RESONANT_BUNDLE_IDENTIFIER="${RESONANT_BUNDLE_IDENTIFIER+x}"
EXPLICIT_RESONANT_APP_ENV="${RESONANT_APP_ENV+x}"
EXPLICIT_RESONANT_CALLBACK_SCHEME="${RESONANT_CALLBACK_SCHEME+x}"
EXPLICIT_RESONANT_DISTRIBUTION="${RESONANT_DISTRIBUTION+x}"
PRESERVED_RESONANT_RELEASE_BUILD="${RESONANT_RELEASE_BUILD:-}"
PRESERVED_RESONANT_BUNDLE_IDENTIFIER="${RESONANT_BUNDLE_IDENTIFIER:-}"
PRESERVED_RESONANT_APP_ENV="${RESONANT_APP_ENV:-}"
PRESERVED_RESONANT_CALLBACK_SCHEME="${RESONANT_CALLBACK_SCHEME:-}"
PRESERVED_RESONANT_DISTRIBUTION="${RESONANT_DISTRIBUTION:-}"

# Source operator configuration for official builds. An explicit Community
# build is a clean-room request and must not inherit hosted endpoints or
# telemetry keys from a maintainer's ignored release environment.
SOURCE_LOCAL_ENV=1
if [[ -n "$EXPLICIT_RESONANT_DISTRIBUTION" && "${(L)PRESERVED_RESONANT_DISTRIBUTION}" == "community" ]]; then
    SOURCE_LOCAL_ENV=0
fi
if [[ "$SOURCE_LOCAL_ENV" == "1" && -f "$ROOT_DIR/.env.local" ]]; then
    set -a
    source "$ROOT_DIR/.env.local"
    set +a
fi
if [[ -n "$EXPLICIT_RESONANT_RELEASE_BUILD" ]]; then
    export RESONANT_RELEASE_BUILD="$PRESERVED_RESONANT_RELEASE_BUILD"
fi
if [[ -n "$EXPLICIT_RESONANT_BUNDLE_IDENTIFIER" ]]; then
    export RESONANT_BUNDLE_IDENTIFIER="$PRESERVED_RESONANT_BUNDLE_IDENTIFIER"
fi
if [[ -n "$EXPLICIT_RESONANT_APP_ENV" ]]; then
    export RESONANT_APP_ENV="$PRESERVED_RESONANT_APP_ENV"
fi
if [[ -n "$EXPLICIT_RESONANT_CALLBACK_SCHEME" ]]; then
    export RESONANT_CALLBACK_SCHEME="$PRESERVED_RESONANT_CALLBACK_SCHEME"
fi
if [[ -n "$EXPLICIT_RESONANT_DISTRIBUTION" ]]; then
    export RESONANT_DISTRIBUTION="$PRESERVED_RESONANT_DISTRIBUTION"
fi

source "$ROOT_DIR/scripts/version_metadata.sh"

# A clean Community build must not inherit production operator configuration
# from the calling shell. Downstream operators may opt in deliberately and
# provide their own complete configuration.
if [[ -n "$EXPLICIT_RESONANT_DISTRIBUTION" && "${(L)PRESERVED_RESONANT_DISTRIBUTION}" == "community" \
      && "${RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG:-0}" != "1" ]]; then
    unset RESONANT_CONVEX_CLOUD_URL RESONANT_DEV_CONVEX_CLOUD_URL RESONANT_AUTH_BASE_URL
    unset RESONANT_SENTRY_DSN SENTRY_DSN RESONANT_SENTRY_PROJECT SENTRY_PROJECT
    unset RESONANT_POSTHOG_API_KEY POSTHOG_API_KEY RESONANT_POSTHOG_HOST POSTHOG_HOST
    unset RESONANT_SPARKLE_FEED_URL RESONANT_SPARKLE_PUBLIC_ED_KEY
fi
CONFIGURATION_INPUT="${1:-${CONFIGURATION:-debug}}"
CONFIGURATION="${(L)CONFIGURATION_INPUT}"

if [[ "${CONFIGURATION_INPUT}" == "Debug" || "${CONFIGURATION_INPUT}" == "Release" ]]; then
    CONFIGURATION_DIR="$CONFIGURATION_INPUT"
else
    case "$CONFIGURATION" in
        debug) CONFIGURATION_DIR="Debug" ;;
        release) CONFIGURATION_DIR="Release" ;;
    esac
fi

case "$CONFIGURATION" in
    debug|release) ;;
    *)
        echo "Usage: $0 [debug|release]" >&2
        exit 1
        ;;
esac

RELEASE_BUILD="${RESONANT_RELEASE_BUILD:-0}"
INFO_PLIST_PATH="$ROOT_DIR/Sources/Resonant/Info.plist"
DISTRIBUTION="$(resonant_effective_distribution "$INFO_PLIST_PATH")"
MAIN_BUNDLE_IDENTIFIER="$(resonant_effective_bundle_identifier "$RELEASE_BUILD" "$DISTRIBUTION")"

upload_sentry_dsyms() {
    [[ "$RELEASE_BUILD" == "1" ]] || return 0
    [[ "${RESONANT_SKIP_SENTRY_UPLOAD:-0}" == "1" ]] && return 0

    local require_upload="${RESONANT_REQUIRE_SENTRY_UPLOAD:-}"
    if [[ -z "$require_upload" ]]; then
        if [[ "${DISTRIBUTION:-community}" == "official" ]]; then
            require_upload=1
        else
            require_upload=0
        fi
    fi
    local sentry_cli="${SENTRY_CLI_PATH:-$(command -v sentry-cli 2>/dev/null || true)}"
    local -a required_vars=(SENTRY_AUTH_TOKEN SENTRY_ORG SENTRY_PROJECT)
    local -a missing=()

    for var_name in "${required_vars[@]}"; do
        if [[ -z "${(P)var_name:-}" ]]; then
            missing+=("$var_name")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        if [[ "$require_upload" == "1" ]]; then
            echo "Error: missing Sentry upload configuration: ${missing[*]}" >&2
            echo "Set the missing variables or export RESONANT_SKIP_SENTRY_UPLOAD=1 to bypass." >&2
            return 1
        fi
        echo "Warning: skipping Sentry dSYM upload; missing ${missing[*]}." >&2
        return 0
    fi

    if [[ -z "$sentry_cli" || ! -x "$sentry_cli" ]]; then
        if [[ "$require_upload" == "1" ]]; then
            echo "Error: sentry-cli is required for release symbol upload." >&2
            echo "Install sentry-cli or set SENTRY_CLI_PATH to its absolute path." >&2
            return 1
        fi
        echo "Warning: skipping Sentry dSYM upload; sentry-cli is unavailable." >&2
        return 0
    fi

    local -a dsym_paths=()
    while IFS= read -r -d '' path; do
        dsym_paths+=("$path")
    done < <(find "$SOURCE_PRODUCTS_DIR" -maxdepth 4 -name '*.dSYM' -print0)

    if [[ ${#dsym_paths[@]} -eq 0 ]]; then
        if [[ "$require_upload" == "1" ]]; then
            echo "Error: no dSYM bundles found under $SOURCE_PRODUCTS_DIR for Sentry upload." >&2
            return 1
        fi
        echo "Warning: no dSYM bundles found for Sentry upload." >&2
        return 0
    fi

    "$sentry_cli" debug-files upload \
        --org "$SENTRY_ORG" \
        --project "$SENTRY_PROJECT" \
        --include-sources \
        "${dsym_paths[@]}"
}

resonant_executable_rpaths() {
    local executable_path="$1"

    otool -l "$executable_path" | awk '
        /cmd LC_RPATH/ { in_rpath = 1; next }
        in_rpath && /^[[:space:]]*path / {
            sub(/^[[:space:]]*path /, "")
            sub(/[[:space:]]+\(offset [0-9]+\)$/, "")
            print
            in_rpath = 0
        }
    '
}

resonant_is_non_distributable_rpath() {
    local rpath="$1"

    case "$rpath" in
        /Applications/Xcode.app/*|*/XcodeDefault.xctoolchain/*|*/Toolchains/*/usr/lib/swift-*)
            return 0
            ;;
    esac

    return 1
}

resonant_strip_non_distributable_rpaths() {
    local executable_path="$1"
    local rpath

    while IFS= read -r rpath; do
        [[ -n "$rpath" ]] || continue
        if resonant_is_non_distributable_rpath "$rpath"; then
            echo "Removing non-distributable rpath from Resonant executable: $rpath" >&2
            install_name_tool -delete_rpath "$rpath" "$executable_path"
        fi
    done < <(resonant_executable_rpaths "$executable_path")
}

resonant_assert_no_non_distributable_rpaths() {
    local executable_path="$1"
    local rpath
    local -a bad_rpaths=()

    while IFS= read -r rpath; do
        [[ -n "$rpath" ]] || continue
        if resonant_is_non_distributable_rpath "$rpath"; then
            bad_rpaths+=("$rpath")
        fi
    done < <(resonant_executable_rpaths "$executable_path")

    if (( ${#bad_rpaths[@]} > 0 )); then
        echo "Error: Resonant executable still contains non-distributable rpaths:" >&2
        printf '  %s\n' "${bad_rpaths[@]}" >&2
        return 1
    fi
}

# SwiftPM's generated `Bundle.module` only looks next to the .app root and at an
# absolute build-machine path, then calls fatalError. A build path in the binary
# means some module can still reach that accessor, which crashes on every Mac
# except the one that built it. 0.1.79 (onboarding) and 0.1.96 (shortcut
# recorder) both shipped this way.
# FluidAudio's accessor is only reached from LuxTts G2p; Resonant uses Kokoro.
RESONANT_ALLOWED_BUILD_PATH_BUNDLES=("FluidAudio_LuxTtsG2pResources.bundle")

resonant_assert_no_build_path_resource_bundles() {
    local executable_path="$1"
    local bundle_path
    local allowed
    local -a bad_bundles=()

    while IFS= read -r bundle_path; do
        [[ -n "$bundle_path" ]] || continue
        for allowed in "${RESONANT_ALLOWED_BUILD_PATH_BUNDLES[@]}"; do
            [[ "$(basename "$bundle_path")" == "$allowed" ]] && continue 2
        done
        bad_bundles+=("$bundle_path")
    done < <(strings -a "$executable_path" | grep -E '^/.*/[^/]+_[^/]+\.bundle$' | sort -u)

    if (( ${#bad_bundles[@]} > 0 )); then
        echo "Error: Resonant executable can still reach SwiftPM's Bundle.module for:" >&2
        printf '  %s\n' "${bad_bundles[@]}" >&2
        echo "Load these through Contents/Resources instead (see AppResources and scripts/check_repo_invariants.py)." >&2
        return 1
    fi
}

resonant_assert_source_webui_bundle() {
    local source_index="$ROOT_DIR/Sources/Resonant/WebUIBundle/index.html"
    if [[ ! -s "$source_index" ]]; then
        echo "Error: missing or empty WebUI bundle at $source_index. Run 'npm run build' in WebUI/." >&2
        return 1
    fi
}

resonant_assert_source_audio_cues() {
    local sounds_dir="$ROOT_DIR/Sources/Resonant/Sounds"
    local cue_name
    for cue_name in "${RESONANT_CURATED_AUDIO_CUES[@]}"; do
        if [[ ! -s "$sounds_dir/${cue_name}.wav" ]]; then
            echo "Error: missing or empty curated audio cue at $sounds_dir/${cue_name}.wav" >&2
            return 1
        fi
    done
}

STAGE_DIR=""
BACKUP_DIR=""
PACKAGED_INFO_PLIST=""
APP_DIR=""
APP_BUNDLE_NAME="Resonant.app"
if [[ "$DISTRIBUTION" == "community" ]]; then
    APP_BUNDLE_NAME="Resonant Community.app"
fi

cleanup_package_artifacts() {
    if [[ -n "${PACKAGED_INFO_PLIST:-}" ]]; then
        /bin/rm -f "$PACKAGED_INFO_PLIST"
    fi
    if [[ -n "${BACKUP_DIR:-}" && -d "${BACKUP_DIR}/${APP_BUNDLE_NAME}" && -n "${APP_DIR:-}" && ! -e "$APP_DIR" ]]; then
        /bin/mv "${BACKUP_DIR}/${APP_BUNDLE_NAME}" "$APP_DIR" >/dev/null 2>&1 || true
    fi
    if [[ -n "${BACKUP_DIR:-}" && -d "$BACKUP_DIR" ]]; then
        /bin/rm -rf "$BACKUP_DIR"
    fi
    if [[ -n "${STAGE_DIR:-}" && -d "$STAGE_DIR" ]]; then
        /bin/rm -rf "$STAGE_DIR"
    fi
}

handle_package_signal() {
    local sig="$1"
    cleanup_package_artifacts
    trap - EXIT INT TERM HUP
    kill -s "$sig" "$$"
}

trap cleanup_package_artifacts EXIT
trap 'handle_package_signal INT' INT
trap 'handle_package_signal TERM' TERM
trap 'handle_package_signal HUP' HUP

cd "$ROOT_DIR"
resonant_assert_source_webui_bundle
resonant_assert_source_audio_cues

SOURCE_WEBUI_INDEX="$ROOT_DIR/Sources/Resonant/WebUIBundle/index.html"
SOURCE_SOUNDS_DIR="$ROOT_DIR/Sources/Resonant/Sounds"
SOURCE_PRODUCTS_DIR=""
APP_PARENT_DIR="${RESONANT_APP_OUTPUT_DIR:-}"
BUILT_WEBUI_INDEX=""

if [[ -n "${BUILT_PRODUCTS_DIR:-}" && -e "${BUILT_PRODUCTS_DIR}/Resonant" ]]; then
    if BUILT_WEBUI_INDEX="$(resonant_find_webui_index_in_bundle "${BUILT_PRODUCTS_DIR}/Resonant_Resonant.bundle")" && \
       [[ ! "$SOURCE_WEBUI_INDEX" -nt "$BUILT_WEBUI_INDEX" ]] && \
       resonant_bundle_has_fresh_audio_cues "${BUILT_PRODUCTS_DIR}/Resonant_Resonant.bundle" "$SOURCE_SOUNDS_DIR"; then
        SOURCE_PRODUCTS_DIR="$BUILT_PRODUCTS_DIR"
    else
        echo "Ignoring BUILT_PRODUCTS_DIR ($BUILT_PRODUCTS_DIR) because Resonant_Resonant.bundle WebUIBundle/index.html or Sounds cues are missing or stale; running swift build." >&2
    fi
fi

if [[ -z "$SOURCE_PRODUCTS_DIR" ]]; then
    swift build --configuration "$CONFIGURATION" >&2

    SOURCE_PRODUCTS_DIR="$(swift build --configuration "$CONFIGURATION" --show-bin-path)"
    if ! BUILT_WEBUI_INDEX="$(resonant_find_webui_index_in_bundle "$SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle")" || \
       [[ "$SOURCE_WEBUI_INDEX" -nt "$BUILT_WEBUI_INDEX" ]] || \
       ! resonant_bundle_has_fresh_audio_cues "$SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle" "$SOURCE_SOUNDS_DIR"; then
        echo "Refreshing stale SwiftPM resource bundle at $SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle..." >&2
        /bin/rm -rf "$SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle"
        swift build --configuration "$CONFIGURATION" >&2
    fi

    if ! BUILT_WEBUI_INDEX="$(resonant_find_webui_index_in_bundle "$SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle")"; then
        echo "Error: swift build succeeded without a non-empty WebUIBundle/index.html in $SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle" >&2
        exit 1
    fi
    if ! resonant_bundle_has_fresh_audio_cues "$SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle" "$SOURCE_SOUNDS_DIR"; then
        echo "Error: swift build succeeded without all curated Sounds/*.wav cues in $SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle" >&2
        exit 1
    fi
fi

if [[ -z "$APP_PARENT_DIR" ]]; then
    APP_PARENT_DIR="$SOURCE_PRODUCTS_DIR"
fi

mkdir -p "$APP_PARENT_DIR"
typeset -a stale_package_dirs=(
    "$APP_PARENT_DIR"/.Resonant.app.staging.*(N)
    "$APP_PARENT_DIR"/.Resonant.app.previous.*(N)
)
if (( ${#stale_package_dirs[@]} > 0 )); then
    /bin/rm -rf "${stale_package_dirs[@]}"
fi

APP_DIR="$APP_PARENT_DIR/$APP_BUNDLE_NAME"
STAGE_DIR="$(mktemp -d "$APP_PARENT_DIR/.Resonant.app.staging.XXXXXX")"
STAGED_APP_DIR="$STAGE_DIR/$APP_BUNDLE_NAME"
CONTENTS_DIR="$STAGED_APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
EXECUTABLE_PATH="$SOURCE_PRODUCTS_DIR/Resonant"
PACKAGED_INFO_PLIST="$(mktemp "${TMPDIR:-/tmp}/resonant-info.XXXXXX")"

APP_VERSION="$(resonant_effective_app_version "$INFO_PLIST_PATH")"
BUILD_NUMBER="$(resonant_effective_build_number "$INFO_PLIST_PATH" "$RELEASE_BUILD")"
resonant_materialize_info_plist "$INFO_PLIST_PATH" "$PACKAGED_INFO_PLIST" "$RELEASE_BUILD"

if [[ "$RELEASE_BUILD" == "1" ]]; then
    ENTITLEMENTS_PATH="$ROOT_DIR/Sources/Resonant/Resources/Resonant.entitlements"
else
    ENTITLEMENTS_PATH="${CODE_SIGN_ENTITLEMENTS:-${SOURCE_PRODUCTS_DIR}/Resonant-entitlement.plist}"
    if [[ ! -f "$ENTITLEMENTS_PATH" ]]; then
        ENTITLEMENTS_PATH="$ROOT_DIR/Sources/Resonant/Resources/Resonant.entitlements"
    fi
fi

SIGNING_IDENTITY="${RESONANT_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGNING_IDENTITY" && -n "${EXPANDED_CODE_SIGN_IDENTITY_NAME:-}" ]]; then
    SIGNING_IDENTITY="$EXPANDED_CODE_SIGN_IDENTITY_NAME"
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
    if [[ "$RELEASE_BUILD" == "1" && "$DISTRIBUTION" == "official" ]]; then
        # Release builds require Developer ID for notarization
        SIGNING_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
    else
        SIGNING_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}')"
        if [[ -z "$SIGNING_IDENTITY" ]]; then
            SIGNING_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/{print $2; exit}')"
        fi
    fi
fi
if [[ -z "$SIGNING_IDENTITY" ]]; then
    if [[ "$RELEASE_BUILD" == "1" && "$DISTRIBUTION" == "official" ]]; then
        echo "Error: Developer ID Application certificate not found (required for release builds)" >&2
        exit 1
    fi
    SIGNING_IDENTITY="-"
fi

if [[ "$RELEASE_BUILD" == "1" && "$DISTRIBUTION" == "official" ]]; then
    # Fail fast (seconds, not after a full build) if this machine would emit
    # signatures without a team identifier.
    resonant_assert_clean_apple_trust_settings
    resonant_assert_signing_identity_healthy "$SIGNING_IDENTITY"
fi

REAL_RELEASE_SIGNATURE=0
if [[ "$RELEASE_BUILD" == "1" && "$SIGNING_IDENTITY" != "-" ]]; then
    REAL_RELEASE_SIGNATURE=1
fi

mkdir -p "$MACOS_DIR" "$FRAMEWORKS_DIR" "$RESOURCES_DIR"

cp "$PACKAGED_INFO_PLIST" "$CONTENTS_DIR/Info.plist"
# Ship an observation-only rollout; the existing cloud-example consent still
# gates every request. Development bundles stay off unless explicitly selected.
JEV_MODE="${RESONANT_JEV_EXEMPLAR_MODE:-off}"
if [[ "$RELEASE_BUILD" == "1" ]]; then
    JEV_MODE="${RESONANT_JEV_EXEMPLAR_MODE:-shadow}"
fi
case "$JEV_MODE" in
    off|shadow|filter) ;;
    *) echo "Error: invalid RESONANT_JEV_EXEMPLAR_MODE" >&2; exit 1 ;;
esac
resonant_upsert_plist_value "$CONTENTS_DIR/Info.plist" ResonantJevExemplarMode string "$JEV_MODE"
if [[ "$RELEASE_BUILD" != "1" && -f "$ROOT_DIR/harness/server.py" ]]; then
    resonant_upsert_plist_value "$CONTENTS_DIR/Info.plist" ResonantHarnessDirectory string "$ROOT_DIR/harness"
fi

cp "$EXECUTABLE_PATH" "$MACOS_DIR/Resonant"

# SwiftPM emits an ad-hoc signature on the built executable. Remove it before
# mutating load commands so Xcode does not surface install_name_tool as an error.
codesign --remove-signature "$MACOS_DIR/Resonant" 2>/dev/null || true

resonant_strip_non_distributable_rpaths "$MACOS_DIR/Resonant"

# The symbol table is over half the executable. Release crash reports are
# symbolicated from the dSYM, so only strip when one exists to upload.
if [[ "$CONFIGURATION" == "release" && "${RESONANT_SKIP_STRIP:-0}" != "1" ]]; then
    if [[ -n "$(find "$SOURCE_PRODUCTS_DIR" -maxdepth 4 -name 'Resonant.dSYM' -print -quit)" ]]; then
        strip -rSTx "$MACOS_DIR/Resonant"
    else
        echo "Warning: no Resonant.dSYM found; leaving executable unstripped." >&2
    fi
fi

if ! otool -l "$MACOS_DIR/Resonant" | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/Resonant"
fi

resonant_assert_no_non_distributable_rpaths "$MACOS_DIR/Resonant"

if [[ "$CONFIGURATION" == "release" ]]; then
    resonant_assert_no_build_path_resource_bundles "$MACOS_DIR/Resonant"
fi

if [[ -d "$SOURCE_PRODUCTS_DIR/Sparkle.framework" ]]; then
    ditto "$SOURCE_PRODUCTS_DIR/Sparkle.framework" "$FRAMEWORKS_DIR/Sparkle.framework"

    SPARKLE_UPDATER_PLIST="$FRAMEWORKS_DIR/Sparkle.framework/Versions/B/Updater.app/Contents/Info.plist"
    if [[ -f "$SPARKLE_UPDATER_PLIST" ]]; then
        # Sparkle's progress helper is named "Updater" by default, which is what
        # macOS shows in App Management. Brand it as Resonant before signing.
        SPARKLE_UPDATER_RESOURCES_DIR="$(dirname "$SPARKLE_UPDATER_PLIST")/Resources"
        mkdir -p "$SPARKLE_UPDATER_RESOURCES_DIR"
        if [[ -f "$ROOT_DIR/Sources/Resonant/Resources/AppIcon.icns" ]]; then
            cp "$ROOT_DIR/Sources/Resonant/Resources/AppIcon.icns" "$SPARKLE_UPDATER_RESOURCES_DIR/AppIcon.icns"
            resonant_upsert_plist_value "$SPARKLE_UPDATER_PLIST" CFBundleIconFile string "AppIcon"
        fi
        resonant_upsert_plist_value "$SPARKLE_UPDATER_PLIST" CFBundleName string "Resonant"
        resonant_upsert_plist_value "$SPARKLE_UPDATER_PLIST" CFBundleDisplayName string "Resonant"
    fi
fi

CTRANSCRIBE_XCFW="$(find "$ROOT_DIR/.build/artifacts" -maxdepth 4 -type d -name 'TranscribeCpp.xcframework' -print -quit 2>/dev/null || true)"
CTRANSCRIBE_SRC=""
if [[ -d "$SOURCE_PRODUCTS_DIR/CTranscribe.framework" ]]; then
    CTRANSCRIBE_SRC="$SOURCE_PRODUCTS_DIR/CTranscribe.framework"
elif [[ -n "$CTRANSCRIBE_XCFW" && -d "$CTRANSCRIBE_XCFW/macos-arm64_x86_64/CTranscribe.framework" ]]; then
    CTRANSCRIBE_SRC="$CTRANSCRIBE_XCFW/macos-arm64_x86_64/CTranscribe.framework"
fi
if [[ -n "$CTRANSCRIBE_SRC" ]]; then
    if [[ ! -f "$CTRANSCRIBE_XCFW/LICENSE" ]]; then
        if [[ -f "$CTRANSCRIBE_SRC/../../LICENSE" ]]; then
            CTRANSCRIBE_XCFW="$(cd "$CTRANSCRIBE_SRC/../.." && pwd)"
        elif [[ -n "$(find "$(dirname "$(dirname "$SOURCE_PRODUCTS_DIR")")" -maxdepth 5 -type d -name 'TranscribeCpp.xcframework' -print -quit 2>/dev/null || true)" ]]; then
            CTRANSCRIBE_XCFW="$(find "$(dirname "$(dirname "$SOURCE_PRODUCTS_DIR")")" -maxdepth 5 -type d -name 'TranscribeCpp.xcframework' -print -quit)"
        fi
    fi

    ditto "$CTRANSCRIBE_SRC" "$FRAMEWORKS_DIR/CTranscribe.framework"
    # Strip development headers & Clang module maps from the runtime framework bundle.
    /bin/rm -rf \
        "$FRAMEWORKS_DIR/CTranscribe.framework/Headers" \
        "$FRAMEWORKS_DIR/CTranscribe.framework/Modules" \
        "$FRAMEWORKS_DIR/CTranscribe.framework/Versions/A/Headers" \
        "$FRAMEWORKS_DIR/CTranscribe.framework/Versions/A/Modules"

    mkdir -p "$RESOURCES_DIR/ThirdPartyLicenses/transcribe.cpp"
    if [[ -n "$CTRANSCRIBE_XCFW" ]]; then
        for license_file in "$CTRANSCRIBE_XCFW"/LICENSE*(N); do
            cp "$license_file" "$RESOURCES_DIR/ThirdPartyLicenses/transcribe.cpp/"
        done
    fi
    if [[ ! -f "$RESOURCES_DIR/ThirdPartyLicenses/transcribe.cpp/LICENSE" ]]; then
        echo "Error: missing CTranscribe MIT LICENSE files (searched $CTRANSCRIBE_SRC and artifacts)." >&2
        exit 1
    fi
elif otool -L "$MACOS_DIR/Resonant" | grep -q 'CTranscribe.framework'; then
    echo "Error: built executable references CTranscribe.framework but framework bundle was not found." >&2
    exit 1
fi

ICON_SRC="$ROOT_DIR/Sources/Resonant/Resources/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$RESOURCES_DIR/AppIcon.icns"
fi

for public_document in LICENSE NOTICE; do
    if [[ -f "$ROOT_DIR/$public_document" ]]; then
        cp "$ROOT_DIR/$public_document" "$RESOURCES_DIR/$public_document"
    fi
done
if [[ -f "$ROOT_DIR/docs/models.md" ]]; then
    cp "$ROOT_DIR/docs/models.md" "$RESOURCES_DIR/MODEL-LICENSES.md"
fi

THIRD_PARTY_LICENSES_DIR="$RESOURCES_DIR/ThirdPartyLicenses"
mkdir -p "$THIRD_PARTY_LICENSES_DIR"
license_specs=(
    "$ROOT_DIR/.build/checkouts/Defaults/license|Defaults-MIT.txt"
    "$ROOT_DIR/.build/checkouts/FluidAudio/LICENSE|FluidAudio-Apache-2.0.txt"
    "$ROOT_DIR/Vendor/KeyboardShortcuts/license|KeyboardShortcuts-MIT.txt"
    "$ROOT_DIR/.build/checkouts/LaunchAtLogin/license|LaunchAtLogin-MIT.txt"
    "$ROOT_DIR/.build/checkouts/swift-syntax/LICENSE.txt|swift-syntax-Apache-2.0.txt"
    "$ROOT_DIR/.build/checkouts/posthog-ios/LICENSE|PostHog-MIT.txt"
    "$ROOT_DIR/.build/checkouts/sentry-cocoa/LICENSE.md|Sentry-MIT.txt"
    "$ROOT_DIR/.build/checkouts/Sparkle/LICENSE|Sparkle.txt"
    "$ROOT_DIR/Vendor/LICENSE-text-processing-rs|text-processing-rs-Apache-2.0.txt"
    "$ROOT_DIR/Vendor/LICENSE-lazy_static-MIT|lazy_static-MIT.txt"
)
for license_spec in "${license_specs[@]}"; do
    license_source="${license_spec%%|*}"
    license_name="${license_spec##*|}"
    if [[ ! -f "$license_source" ]]; then
        echo "Error: required third-party license is missing: $license_source" >&2
        exit 1
    fi
    cp "$license_source" "$THIRD_PARTY_LICENSES_DIR/$license_name"
done

for bundle_path in "$SOURCE_PRODUCTS_DIR"/*.bundle(N); do
    ditto "$bundle_path" "$RESOURCES_DIR/$(basename "$bundle_path")"
done

if ! resonant_find_webui_index_in_bundle "$RESOURCES_DIR/Resonant_Resonant.bundle" >/dev/null; then
    echo "Error: packaged app is missing Resonant_Resonant.bundle WebUIBundle/index.html" >&2
    exit 1
fi
if ! resonant_bundle_has_fresh_audio_cues "$RESOURCES_DIR/Resonant_Resonant.bundle" ""; then
    echo "Error: packaged app is missing curated Sounds/*.wav cues in Resonant_Resonant.bundle" >&2
    exit 1
fi

if [[ -d "$RESOURCES_DIR/LaunchAtLogin_LaunchAtLogin.bundle" ]]; then
    LAUNCH_AT_LOGIN_BUNDLE="$RESOURCES_DIR/LaunchAtLogin_LaunchAtLogin.bundle"
    LAUNCH_AT_LOGIN_HELPER_ZIP="$LAUNCH_AT_LOGIN_BUNDLE/LaunchAtLoginHelper-with-runtime.zip"
    if [[ ! -f "$LAUNCH_AT_LOGIN_HELPER_ZIP" ]]; then
        LAUNCH_AT_LOGIN_HELPER_ZIP="$LAUNCH_AT_LOGIN_BUNDLE/LaunchAtLoginHelper.zip"
    fi

    LAUNCH_AT_LOGIN_HELPER_APP="$CONTENTS_DIR/Library/LoginItems/LaunchAtLoginHelper.app"
    /bin/rm -rf "$LAUNCH_AT_LOGIN_HELPER_APP"
    mkdir -p "$CONTENTS_DIR/Library/LoginItems"
    ditto -x -k "$LAUNCH_AT_LOGIN_HELPER_ZIP" "$CONTENTS_DIR/Library/LoginItems"

    /usr/libexec/PlistBuddy \
        -c "Set :CFBundleIdentifier ${MAIN_BUNDLE_IDENTIFIER}-LaunchAtLoginHelper" \
        "$LAUNCH_AT_LOGIN_HELPER_APP/Contents/Info.plist" >/dev/null

    LAUNCH_AT_LOGIN_ENTITLEMENTS="$LAUNCH_AT_LOGIN_BUNDLE/LaunchAtLogin.entitlements"
    if [[ "$REAL_RELEASE_SIGNATURE" == "1" ]]; then
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp --deep --options runtime \
            --entitlements "$LAUNCH_AT_LOGIN_ENTITLEMENTS" \
            "$LAUNCH_AT_LOGIN_HELPER_APP"
    else
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none --deep \
            --options runtime \
            --entitlements "$LAUNCH_AT_LOGIN_ENTITLEMENTS" \
            "$LAUNCH_AT_LOGIN_HELPER_APP"
    fi

    /bin/rm -rf "$LAUNCH_AT_LOGIN_BUNDLE"
fi

if [[ -d "$FRAMEWORKS_DIR/Sparkle.framework" ]]; then
    if [[ "$REAL_RELEASE_SIGNATURE" == "1" ]]; then
        # Sign Sparkle inside-out (required for notarization — --deep is unreliable)
        SPARKLE_FW="$FRAMEWORKS_DIR/Sparkle.framework"
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
            "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc"
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
            "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc"
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
            "$SPARKLE_FW/Versions/B/Updater.app"
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
            "$SPARKLE_FW/Versions/B/Autoupdate"
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp \
            "$SPARKLE_FW"
    else
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none --deep "$FRAMEWORKS_DIR/Sparkle.framework"
    fi
fi

if [[ -d "$FRAMEWORKS_DIR/CTranscribe.framework" ]]; then
    if [[ "$REAL_RELEASE_SIGNATURE" == "1" ]]; then
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
            "$FRAMEWORKS_DIR/CTranscribe.framework"
    else
        codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none --deep "$FRAMEWORKS_DIR/CTranscribe.framework"
    fi
fi

if [[ "$REAL_RELEASE_SIGNATURE" == "1" ]]; then
    codesign_args=(
        --force
        --sign "$SIGNING_IDENTITY"
        --timestamp
        --options runtime
        --identifier "$MAIN_BUNDLE_IDENTIFIER"
        --entitlements "$ENTITLEMENTS_PATH"
    )
else
    codesign_args=(
        --force
        --sign "$SIGNING_IDENTITY"
        --timestamp=none
        --deep
        --identifier "$MAIN_BUNDLE_IDENTIFIER"
    )
    if [[ -f "$ENTITLEMENTS_PATH" ]]; then
        codesign_args+=(--entitlements "$ENTITLEMENTS_PATH")
    fi
fi

codesign "${codesign_args[@]}" "$STAGED_APP_DIR"

if [[ "$RELEASE_BUILD" == "1" && "$DISTRIBUTION" == "official" ]]; then
    resonant_assert_team_signature "$STAGED_APP_DIR" "packaged app"
    if [[ -d "$FRAMEWORKS_DIR/Sparkle.framework" ]]; then
        resonant_assert_team_signature \
            "$FRAMEWORKS_DIR/Sparkle.framework/Versions/B/Updater.app" "Sparkle Updater.app"
        resonant_assert_team_signature \
            "$FRAMEWORKS_DIR/Sparkle.framework/Versions/B/Autoupdate" "Sparkle Autoupdate"
    fi
    if [[ -d "$FRAMEWORKS_DIR/CTranscribe.framework" ]]; then
        resonant_assert_team_signature \
            "$FRAMEWORKS_DIR/CTranscribe.framework" "CTranscribe.framework"
    fi
fi

upload_sentry_dsyms

if [[ -e "$APP_DIR" ]]; then
    BACKUP_DIR="$(mktemp -d "$APP_PARENT_DIR/.Resonant.app.previous.XXXXXX")"
    /bin/mv "$APP_DIR" "$BACKUP_DIR/$APP_BUNDLE_NAME"
fi
/bin/mv "$STAGED_APP_DIR" "$APP_DIR"
if [[ -n "$BACKUP_DIR" ]]; then
    /bin/rm -rf "$BACKUP_DIR"
    BACKUP_DIR=""
fi

if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    echo "Packaged with ad-hoc signing; Accessibility trust may reset after rebuilds." >&2
else
    echo "Packaged with signing identity: $SIGNING_IDENTITY" >&2
fi
echo "Packaged environment: $(/usr/libexec/PlistBuddy -c 'Print :ResonantAppEnvironment' "$APP_DIR/Contents/Info.plist" 2>/dev/null || echo "unknown")" >&2
echo "Packaged bundle id: $MAIN_BUNDLE_IDENTIFIER" >&2
echo "Packaged version: $APP_VERSION (build $BUILD_NUMBER)" >&2

echo "$APP_DIR"
