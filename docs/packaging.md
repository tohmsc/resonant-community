# Packaging & Downstream Builds

This guide covers building production-mode packages, signed release DMGs, CI
release workflows, and optional package-time configuration for forks and
downstream distributors. For ordinary local development, see the
[README](../README.md#build-and-run).

## Local production-mode Community package

To exercise the production-mode Community package without a private signing
identity or telemetry account:

```sh
RESONANT_DISTRIBUTION=community \
RESONANT_RELEASE_BUILD=1 \
RESONANT_CODESIGN_IDENTITY=- \
scripts/package_app.sh release
```

That artifact is suitable for local verification, not broad distribution:
public downloads should be signed with your own Developer ID and notarized by
your Apple developer account.

The first model download is a separate network operation. The app should show
the selected model and approximate size before downloading it. See
[models.md](models.md) for sources, sizes, and licensing notices before
redistributing or bundling model guidance.

## Release packages (for forks and contributors)

`scripts/package_community_release.sh` builds a distributable
`Resonant-Community-<version>-arm64.dmg` and a matching `SHA256SUMS.txt`. It
has no built-in Apple IDs, team IDs, or service URLs, and it scrubs remote
service configuration unless `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1` is set.

```sh
scripts/package_community_release.sh --plain-dmg --output-dir release
```

- Signing uses `RESONANT_CODESIGN_IDENTITY`, else the first
  `Developer ID Application:` identity in your keychain, else ad-hoc signing.
  An ad-hoc DMG is for local testing only: it is not notarized, and Gatekeeper
  blocks it on other Macs.
- With a Developer ID identity and notarization credentials
  (`APPLE_API_KEY` + `APPLE_API_KEY_ID` + `APPLE_API_ISSUER`, or `APPLE_ID` +
  `APPLE_APP_SPECIFIC_PASSWORD` + `APPLE_TEAM_ID`), the script notarizes and
  staples both the app and the DMG. `--skip-notarize` signs without notarizing.
- `--styled-dmg` adds the Finder background and icon layout; it needs a
  logged-in desktop session. `--plain-dmg` is the default in CI.
- `scripts/package_community_release.sh` unconditionally enforces
  `SUEnableAutomaticChecks=false` and `SUAutomaticallyUpdate=false`. When
  `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1` is set, passing both
  `RESONANT_SPARKLE_FEED_URL` and `RESONANT_SPARKLE_PUBLIC_ED_KEY` enables
  automatic checks in `scripts/version_metadata.sh` and causes the hygiene check
  to fail (without `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1`, the release
  script scrubs those variables before packaging). Distributors enabling Sparkle
  updates must use a downstream `scripts/package_app.sh` workflow with their own
  distribution rather than `scripts/package_community_release.sh`.

[`.github/workflows/community-release.yml`](../.github/workflows/community-release.yml)
runs on `v*` tags and by hand. It builds the macOS DMG and the Windows zip,
creates the GitHub Release if it does not exist, uploads only assets the release
does not have yet (unless you run it with **overwrite**), and regenerates
`SHA256SUMS.txt`. It works in a fork with no secrets and then produces an
ad-hoc signed DMG. To ship a notarized DMG from CI, add the
`APPLE_DEVELOPER_ID_CERT_P12` (base64) and `APPLE_DEVELOPER_ID_CERT_PASSWORD`
secrets and one set of notarization secrets listed in the workflow file.

## Package-time configuration

No operational keys or service endpoints belong in source control. The package
scripts read optional values from the environment:

- Explicit Community builds (`RESONANT_DISTRIBUTION=community` or
  `scripts/package_community_release.sh`) do **not** source `.env.local`, even
  when `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG=1` is set. Export variables in
  your shell or CI environment instead.
- Running bare `scripts/package_app.sh` without `RESONANT_DISTRIBUTION=community`
  sources the ignored `.env.local` file when present and skips the explicit
  Community remote-config scrub.

| Variable | Purpose | Unset behavior |
|---|---|---|
| `RESONANT_DISTRIBUTION` | Select `community` or a downstream `official` flavor | `community` |
| `RESONANT_APP_ENV` | Select development or production defaults for that flavor | Development for debug, production for release |
| `RESONANT_CONVEX_CLOUD_URL` | Compatible hosted processing API | Hosted features unavailable |
| `RESONANT_AUTH_BASE_URL` | Compatible authentication service | Sign-in unavailable |
| `RESONANT_POSTHOG_API_KEY` | Distributor-owned PostHog project | Analytics client does not start |
| `RESONANT_SENTRY_DSN` | Distributor-owned Sentry project | Crash reporting does not start |
| `RESONANT_SPARKLE_FEED_URL` | Distributor-owned Sparkle appcast | Update checks remain disabled |
| `RESONANT_SPARKLE_PUBLIC_ED_KEY` | Public key for that appcast | Update checks remain disabled |
| `RESONANT_BUNDLE_IDENTIFIER` | Bundle identity for a downstream build | Community development identity |
| `RESONANT_CALLBACK_SCHEME` | URL callback scheme for that identity | Community development scheme |
| `RESONANT_ALLOW_COMMUNITY_REMOTE_CONFIG` | Deliberately allow a downstream Community package to embed exported remote-service configuration (Sparkle auto-checks still fail `package_community_release.sh`) | Remote configuration is scrubbed |

## Hosted services and downstream responsibility

Some source modules support optional hosted Resonant services, including
account sign-in, cloud enrichment, email delivery, and public sharing. Those
hosted server deployments are not included in this repository. An unconfigured
Community build has no hosted-service endpoint and does not expose hosted
account features, while BYOK, local AI servers, and local subscription CLIs
work standalone.

A distributor can connect a compatible service at package time, but then
becomes responsible for that service, its privacy policy, security, user
consent, and operating costs.

- Hosted service configuration must be supplied as a coherent set; do not point
  a fork at somebody else's production service.
- A distributable release also needs its own bundle identifier, Developer ID
  signing identity, notarization, Sparkle keypair/feed if updates are enabled
  (via a downstream `scripts/package_app.sh` workflow, not
  `scripts/package_community_release.sh`), and privacy disclosures.
- **Storage and MCP are not isolated by bundle ID alone:** changing
  `RESONANT_BUNDLE_IDENTIFIER` separates the macOS `UserDefaults` preferences
  suite, **not** the data directory, API/OAuth directory, or MCP client
  registration key. On macOS, `AppSupportPaths`
  (`~/Library/Application Support/Resonant Community`), `MCPOAuthStore`
  (`~/.resonant-community`), and `MCPManager` (server key `"resonant"`) are
  shared across debug, release, and un-namespaced Community forks because they
  branch only on distribution. A fork that changes only its bundle identifier
  will still open the original Community workspace (and clearing that workspace
  can delete the original installation's data). Forks intended to coexist with
  Resonant Community must separately namespace their storage directory,
  API/OAuth directory, and MCP server key in code.

## Security notes

The app is not sandboxed and disables library validation because it uses global
event taps, Accessibility APIs, and system-audio capture. That makes dependency,
update, and signing hygiene especially important. Review
[SECURITY.md](../SECURITY.md) and [privacy-and-data.md](privacy-and-data.md)
before shipping a downstream build.
