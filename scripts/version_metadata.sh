#!/bin/zsh

resonant_read_plist_value() {
    local plist_path="$1"
    local key="$2"
    /usr/libexec/PlistBuddy -c "Print :$key" "$plist_path"
}

resonant_upsert_plist_value() {
    local plist_path="$1"
    local key="$2"
    local type="$3"
    local value="$4"

    /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist_path" >/dev/null 2>&1 || \
        /usr/libexec/PlistBuddy -c "Add :$key $type $value" "$plist_path" >/dev/null
}

resonant_effective_app_version() {
    local info_plist_path="$1"
    local version="${RESONANT_APP_VERSION:-}"

    if [[ -z "$version" ]]; then
        version="$(resonant_read_plist_value "$info_plist_path" CFBundleShortVersionString)"
    fi

    if [[ -z "$version" ]]; then
        echo "Error: CFBundleShortVersionString is empty" >&2
        return 1
    fi

    print -r -- "$version"
}

resonant_generated_release_build_number() {
    date -u +"%Y%m%d%H%M%S"
}

resonant_effective_build_number() {
    local info_plist_path="$1"
    local release_build="${2:-${RESONANT_RELEASE_BUILD:-0}}"
    local build_number="${RESONANT_BUILD_NUMBER:-}"

    if [[ -z "$build_number" ]]; then
        build_number="$(resonant_read_plist_value "$info_plist_path" CFBundleVersion)"
    fi

    if [[ "$release_build" == "1" && ( -z "$build_number" || "$build_number" == "1" ) ]]; then
        build_number="$(resonant_generated_release_build_number)"
    fi

    if [[ -z "$build_number" ]]; then
        echo "Error: CFBundleVersion is empty" >&2
        return 1
    fi

    if [[ ! "$build_number" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
        echo "Error: CFBundleVersion must be numeric (received '$build_number')" >&2
        return 1
    fi

    print -r -- "$build_number"
}

resonant_effective_update_check_interval() {
    local interval="${RESONANT_UPDATE_CHECK_INTERVAL:-14400}"

    if [[ ! "$interval" =~ ^[0-9]+$ || "$interval" -le 0 ]]; then
        echo "Error: RESONANT_UPDATE_CHECK_INTERVAL must be a positive integer in seconds" >&2
        return 1
    fi

    print -r -- "$interval"
}

resonant_effective_automatic_downloads() {
    local raw_value="${RESONANT_AUTOMATICALLY_DOWNLOAD_UPDATES:-true}"
    local normalized="${(L)raw_value}"

    case "$normalized" in
        1|true|yes)
            print -r -- "true"
            ;;
        0|false|no|"")
            print -r -- "false"
            ;;
        *)
            echo "Error: RESONANT_AUTOMATICALLY_DOWNLOAD_UPDATES must be true/false" >&2
            return 1
            ;;
    esac
}

resonant_effective_bundle_identifier() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local bundle_identifier="${RESONANT_BUNDLE_IDENTIFIER:-}"

    if [[ -z "$bundle_identifier" ]]; then
        if [[ "$release_build" == "1" ]]; then
            bundle_identifier="com.resonance.resonant"
        else
            bundle_identifier="com.resonance.resonant.dev"
        fi
    fi

    if [[ ! "$bundle_identifier" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$ ]]; then
        echo "Error: RESONANT_BUNDLE_IDENTIFIER is not a valid bundle identifier ('$bundle_identifier')" >&2
        return 1
    fi

    print -r -- "$bundle_identifier"
}

resonant_effective_callback_scheme() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local callback_scheme="${RESONANT_CALLBACK_SCHEME:-}"

    if [[ -z "$callback_scheme" ]]; then
        if [[ "$release_build" == "1" ]]; then
            callback_scheme="resonantmac"
        else
            callback_scheme="resonantmac-dev"
        fi
    fi

    if [[ ! "$callback_scheme" =~ ^[A-Za-z][A-Za-z0-9+.-]*$ ]]; then
        echo "Error: RESONANT_CALLBACK_SCHEME is not a valid URL scheme ('$callback_scheme')" >&2
        return 1
    fi

    print -r -- "$callback_scheme"
}

resonant_effective_legacy_callback_scheme() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"

    if [[ "$release_build" == "1" ]]; then
        print -r -- "resonant"
    else
        print -r -- "resonant-dev"
    fi
}

resonant_set_url_schemes() {
    local plist_path="$1"
    local bundle_identifier="$2"
    local primary_scheme="$3"
    local secondary_scheme="$4"

    /usr/libexec/PlistBuddy -c "Delete :CFBundleURLTypes" "$plist_path" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" "$plist_path" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0 dict" "$plist_path" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLName string $bundle_identifier" "$plist_path" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" "$plist_path" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string $primary_scheme" "$plist_path" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:1 string $secondary_scheme" "$plist_path" >/dev/null
}

resonant_effective_app_environment() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local raw_value="${RESONANT_APP_ENV:-}"
    local normalized

    if [[ -z "$raw_value" ]]; then
        if [[ "$release_build" == "1" ]]; then
            print -r -- "production"
        else
            print -r -- "development"
        fi
        return 0
    fi

    normalized="${(L)raw_value}"
    case "$normalized" in
        dev|development)
            print -r -- "development"
            ;;
        prod|production)
            print -r -- "production"
            ;;
        *)
            echo "Error: RESONANT_APP_ENV must be development or production" >&2
            return 1
            ;;
    esac
}

resonant_default_convex_cloud_url() {
    local environment="$1"

    case "$environment" in
        development)
            print -r -- "https://localhost.invalid"
            ;;
        production)
            print -r -- "https://localhost.invalid"
            ;;
        *)
            echo "Error: unknown app environment '$environment'" >&2
            return 1
            ;;
    esac
}

resonant_default_auth_base_url() {
    local environment="$1"

    case "$environment" in
        development)
            print -r -- "http://localhost:3000"
            ;;
        production)
            print -r -- "https://www.onresonant.com"
            ;;
        *)
            echo "Error: unknown app environment '$environment'" >&2
            return 1
            ;;
    esac
}

resonant_effective_convex_cloud_url() {
    local environment="$1"
    local override="${RESONANT_CONVEX_CLOUD_URL:-}"

    if [[ -n "$override" ]]; then
        print -r -- "$override"
        return 0
    fi

    resonant_default_convex_cloud_url "$environment"
}

resonant_effective_auth_base_url() {
    local environment="$1"
    local override="${RESONANT_AUTH_BASE_URL:-}"

    if [[ -n "$override" ]]; then
        print -r -- "$override"
        return 0
    fi

    resonant_default_auth_base_url "$environment"
}

resonant_effective_sentry_dsn() {
    local dsn="${RESONANT_SENTRY_DSN:-${SENTRY_DSN:-}}"
    print -r -- "$dsn"
}

resonant_effective_sentry_project() {
    local project="${RESONANT_SENTRY_PROJECT:-${SENTRY_PROJECT:-}}"
    print -r -- "$project"
}

resonant_should_require_sentry_dsn() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local raw_value="${RESONANT_REQUIRE_SENTRY_DSN:-}"
    local normalized

    if [[ -z "$raw_value" ]]; then
        if [[ "$release_build" == "1" ]]; then
            print -r -- "true"
        else
            print -r -- "false"
        fi
        return 0
    fi

    normalized="${(L)raw_value}"
    case "$normalized" in
        1|true|yes)
            print -r -- "true"
            ;;
        0|false|no)
            print -r -- "false"
            ;;
        *)
            echo "Error: RESONANT_REQUIRE_SENTRY_DSN must be true/false" >&2
            return 1
            ;;
    esac
}

resonant_validate_sentry_runtime_config() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local require_sentry_dsn sentry_dsn

    require_sentry_dsn="$(resonant_should_require_sentry_dsn "$release_build")"
    sentry_dsn="$(resonant_effective_sentry_dsn)"

    if [[ "$require_sentry_dsn" == "true" && -z "$sentry_dsn" ]]; then
        echo "Error: set RESONANT_SENTRY_DSN or SENTRY_DSN so the packaged app sends runtime events to the intended Sentry project." >&2
        return 1
    fi
}

resonant_effective_posthog_api_key() {
    local api_key="${RESONANT_POSTHOG_API_KEY:-${POSTHOG_API_KEY:-}}"
    print -r -- "$api_key"
}

resonant_effective_posthog_host() {
    local host="${RESONANT_POSTHOG_HOST:-${POSTHOG_HOST:-}}"
    print -r -- "$host"
}

resonant_should_require_posthog_api_key() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local raw_value="${RESONANT_REQUIRE_POSTHOG_API_KEY:-}"
    local normalized

    if [[ -z "$raw_value" ]]; then
        if [[ "$release_build" == "1" ]]; then
            print -r -- "true"
        else
            print -r -- "false"
        fi
        return 0
    fi

    normalized="${(L)raw_value}"
    case "$normalized" in
        1|true|yes)
            print -r -- "true"
            ;;
        0|false|no|"")
            print -r -- "false"
            ;;
        *)
            echo "Error: RESONANT_REQUIRE_POSTHOG_API_KEY must be true/false" >&2
            return 1
            ;;
    esac
}

resonant_validate_posthog_runtime_config() {
    local release_build="${1:-${RESONANT_RELEASE_BUILD:-0}}"
    local require_posthog_api_key posthog_api_key

    require_posthog_api_key="$(resonant_should_require_posthog_api_key "$release_build")"
    posthog_api_key="$(resonant_effective_posthog_api_key)"

    if [[ "$require_posthog_api_key" == "true" && -z "$posthog_api_key" ]]; then
        echo "Error: set RESONANT_POSTHOG_API_KEY or POSTHOG_API_KEY so the packaged app sends runtime events to PostHog." >&2
        return 1
    fi
}

resonant_materialize_info_plist() {
    local source_plist_path="$1"
    local destination_plist_path="$2"
    local release_build="${3:-${RESONANT_RELEASE_BUILD:-0}}"
    local version build_number update_check_interval automatically_downloads sentry_dsn sentry_project posthog_api_key posthog_host app_environment convex_cloud_url auth_base_url bundle_identifier callback_scheme legacy_callback_scheme

    version="$(resonant_effective_app_version "$source_plist_path")"
    build_number="$(resonant_effective_build_number "$source_plist_path" "$release_build")"
    update_check_interval="$(resonant_effective_update_check_interval)"
    automatically_downloads="$(resonant_effective_automatic_downloads)"
    bundle_identifier="$(resonant_effective_bundle_identifier "$release_build")"
    callback_scheme="$(resonant_effective_callback_scheme "$release_build")"
    legacy_callback_scheme="$(resonant_effective_legacy_callback_scheme "$release_build")"
    app_environment="$(resonant_effective_app_environment "$release_build")"
    convex_cloud_url="$(resonant_effective_convex_cloud_url "$app_environment")"
    auth_base_url="$(resonant_effective_auth_base_url "$app_environment")"
    resonant_validate_sentry_runtime_config "$release_build"
    sentry_dsn="$(resonant_effective_sentry_dsn)"
    sentry_project="$(resonant_effective_sentry_project)"
    resonant_validate_posthog_runtime_config "$release_build"
    posthog_api_key="$(resonant_effective_posthog_api_key)"
    posthog_host="$(resonant_effective_posthog_host)"

    cp "$source_plist_path" "$destination_plist_path"
    resonant_upsert_plist_value "$destination_plist_path" CFBundleIdentifier string "$bundle_identifier"
    resonant_upsert_plist_value "$destination_plist_path" CFBundleShortVersionString string "$version"
    resonant_upsert_plist_value "$destination_plist_path" CFBundleVersion string "$build_number"
    if [[ "$release_build" != "1" ]]; then
        resonant_upsert_plist_value "$destination_plist_path" CFBundleName string "Resonant Dev"
        resonant_upsert_plist_value "$destination_plist_path" CFBundleDisplayName string "Resonant Dev"
    else
        resonant_upsert_plist_value "$destination_plist_path" CFBundleName string "Resonant"
        resonant_upsert_plist_value "$destination_plist_path" CFBundleDisplayName string "Resonant"
    fi
    resonant_set_url_schemes "$destination_plist_path" "$bundle_identifier" "$callback_scheme" "$legacy_callback_scheme"
    resonant_upsert_plist_value "$destination_plist_path" SUEnableAutomaticChecks bool true
    resonant_upsert_plist_value "$destination_plist_path" SUScheduledCheckInterval integer "$update_check_interval"
    resonant_upsert_plist_value "$destination_plist_path" SUAutomaticallyUpdate bool "$automatically_downloads"
    resonant_upsert_plist_value "$destination_plist_path" ResonantAppEnvironment string "$app_environment"
    resonant_upsert_plist_value "$destination_plist_path" ResonantConvexCloudURL string "$convex_cloud_url"
    resonant_upsert_plist_value "$destination_plist_path" ResonantAuthBaseURL string "$auth_base_url"
    if [[ -n "$sentry_dsn" ]]; then
        resonant_upsert_plist_value "$destination_plist_path" ResonantSentryDSN string "$sentry_dsn"
    fi
    if [[ -n "$sentry_project" ]]; then
        resonant_upsert_plist_value "$destination_plist_path" ResonantSentryProject string "$sentry_project"
    fi
    if [[ -n "$posthog_api_key" ]]; then
        resonant_upsert_plist_value "$destination_plist_path" ResonantPostHogAPIKey string "$posthog_api_key"
    fi
    if [[ -n "$posthog_host" ]]; then
        resonant_upsert_plist_value "$destination_plist_path" ResonantPostHogHost string "$posthog_host"
    fi
}

# ─── Code-signing health checks ────────────────────────────────────────────────
# A Developer ID signature must carry TeamIdentifier and an Apple-anchored
# designated requirement. Without them, macOS App Management cannot apply the
# same-team exemption and Sparkle updates prompt users to approve the updater
# on every release (see release 0.1.82).

resonant_expected_team_id() {
    print -r -- "${RESONANT_EXPECTED_TEAM_ID:-T5FSXFJZ5B}"
}

# Custom keychain trust overrides on Apple CA certificates break codesign's
# Apple-anchored chain evaluation: it silently emits TeamIdentifier=not set
# and a weak "certificate leaf = H..." designated requirement.
resonant_assert_clean_apple_trust_settings() {
    local overrides
    overrides="$(security dump-trust-settings 2>/dev/null \
        | grep -E 'Developer ID Certification Authority|Apple Root CA|Apple Worldwide Developer Relations' || true)"
    if [[ -n "$overrides" ]]; then
        echo "Error: custom keychain trust settings exist on Apple CA certificates:" >&2
        print -r -- "$overrides" >&2
        echo "These make codesign emit signatures with TeamIdentifier=not set, which breaks" >&2
        echo "silent Sparkle self-updates (users get App Management prompts every release)." >&2
        echo "Fix: Keychain Access -> select the certificate -> Trust -> 'Use System Defaults'," >&2
        echo "or export the cert and run: security remove-trusted-cert <cert.pem>" >&2
        return 1
    fi
}

resonant_assert_team_signature() {
    local target_path="$1"
    local label="${2:-$target_path}"
    local expected_team team_line requirement
    expected_team="$(resonant_expected_team_id)"

    team_line="$(codesign -dv "$target_path" 2>&1 | grep '^TeamIdentifier=' || true)"
    if [[ "$team_line" != "TeamIdentifier=$expected_team" ]]; then
        echo "Error: $label has '${team_line:-no TeamIdentifier}', expected TeamIdentifier=$expected_team." >&2
        echo "Run 'security dump-trust-settings' — Apple CA trust overrides are the usual cause." >&2
        return 1
    fi

    requirement="$(codesign -d -r- "$target_path" 2>&1 | sed -n 's/^designated => //p')"
    if [[ "$requirement" != *"anchor apple generic"* ]] || {
        [[ "$requirement" != *"subject.OU] = $expected_team"* ]] &&
        [[ "$requirement" != *"subject.OU] = \"$expected_team\""* ]]
    }; then
        echo "Error: $label designated requirement is not Apple-anchored to team $expected_team:" >&2
        echo "    ${requirement:-<none>}" >&2
        return 1
    fi
}

# Catches broken signing in seconds, before a multi-minute build + notarize:
# sign a scratch binary with the release identity and validate the result.
resonant_assert_signing_identity_healthy() {
    local identity="$1"
    local scratch
    scratch="$(mktemp "${TMPDIR:-/tmp}/resonant-sign-probe.XXXXXX")"
    {
        cp /bin/ls "$scratch"
        codesign --force --sign "$identity" --timestamp=none "$scratch" >/dev/null 2>&1 || {
            echo "Error: test codesign with identity '$identity' failed" >&2
            return 1
        }
        resonant_assert_team_signature "$scratch" "signing probe for '$identity'"
    } always {
        rm -f "$scratch"
    }
}

resonant_find_webui_index_in_bundle() {
    local bundle_dir="$1"
    local candidate

    for candidate in \
        "$bundle_dir/WebUIBundle/index.html" \
        "$bundle_dir/Contents/Resources/WebUIBundle/index.html"; do
        if [[ -s "$candidate" ]]; then
            print -r -- "$candidate"
            return 0
        fi
    done

    return 1
}
