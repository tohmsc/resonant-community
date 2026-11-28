# KeyboardShortcuts Vendor Notes

Vendored from [sindresorhus/KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) at tag `3.1.0` (commit `772133d9dbe800fdac0473226822994c5c162c58`). MIT license, in `KeyboardShortcuts/license`.

## Why it is vendored

Upstream loads its localized strings through SwiftPM's `Bundle.module`. In a `swift build` product, that accessor only checks `Resonant.app/KeyboardShortcuts_KeyboardShortcuts.bundle` (the app root, not `Contents/Resources`) and an absolute build-machine path. If neither exists, it calls `fatalError`. Every `KeyboardShortcuts.Recorder` reads a localized placeholder in `init`, so 0.1.96 crashed on any Mac other than the build machine when Settings → Dictation opened.

## Local changes

- `Sources/KeyboardShortcuts/Utilities.swift`: `String.localized` uses `Bundle.keyboardShortcutsResources`. This resolves the bundle from `Contents/Resources`, from next to the executable, or from the app root, and falls back to the main bundle instead of trapping.
- `Package.swift`: removed the test target. The tests were not copied.

`scripts/package_app.sh` fails a release build if the executable still has a build-machine path to a SwiftPM resource bundle. This catches a missed `.module` call after an update.

## Updating

Copy `Package.swift` and `Sources/` from the new upstream tag. Re-apply the changes above, and check that `grep -rn "\.module" Vendor/KeyboardShortcuts/Sources` returns nothing.
