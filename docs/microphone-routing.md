# Microphone routing

Manage selection and priority in Settings > Dictation > Microphone. The menu-bar microphone picker also offers Automatic, Follow macOS, and individual devices.

- Automatic picks the first available physical microphone in the saved UID order. The initial order starts with the current physical system default, then the built-in microphone. Newly discovered devices append; disconnected devices retain their position and name.
- A named microphone remains preferred through disconnects and app restarts. Fallback never changes that preference. Returning devices take effect on the next recording.
- Follow macOS selects the current physical default, with ranked fallback when it is unavailable. Virtual, aggregate, and Continuity (iPhone/iPad) devices require explicit selection by name. macOS often promotes a nearby iPhone to the default input, so neither Automatic nor Follow macOS will route to it, and it never joins the priority order.
- Lid closure excludes built-in input from routing in every mode. No external input means no usable route, with an explanation to open the lid or connect a microphone.
- Existing explicit choices survive migration. Old clamshell fallback bookkeeping restores the original preference, unless the user subsequently chose a different device.
- Device preferences remain local to this Mac; workspace import and export do not copy microphone UIDs.

The shared `MicrophoneRoutingPolicy` resolves availability separately from preference. Dictation passes a concrete UID through warm-up, capture, and live preview. Capture lookup fails when that UID disappears instead of silently opening the default input. Startup retries at most one different eligible microphone. Hot mic recovery and meeting input recovery use the same physical-device eligibility and priority order; meetings retain their Follow macOS override.

Healthy dictations stay on their original input until completion. Disconnecting the active microphone shows a recording warning; the next recording uses the available fallback. This change does **not** splice microphone streams or promise uninterrupted audio during a physical disconnect. Existing recording retention and recovery rules continue to apply. Silence alone does not select another device.

## Verification

Automated coverage includes priority versus system-default behavior, new webcams, reconnects, duplicate device names, virtual devices, lid closure/reopening, migration, persisted preferences after a refresh, active-recording labels, and strict missing-UID lookup. Existing capture lifecycle, hardware serialization, warm-up recovery, settings, and workspace-sync tests run alongside these tests.

Hardware acceptance still requires a Mac with the relevant peripherals:

1. Rank a USB mic above the internal mic and webcam. Quit/relaunch with the USB mic connected, disconnected, and subsequently reconnected.
2. Close/open the lid while docked. Confirm external selection while closed and restoration according to priority when reopened. Repeat without an external microphone.
3. Connect a webcam that macOS promotes to its default. Confirm Automatic keeps the saved higher priority, while Follow macOS follows the new default.
4. Start dictation, connect a higher-ranked microphone, and confirm the active recording's input and label stay unchanged. Unplug its actual microphone; verify the warning and recoverable audio, then start a new dictation on the fallback.
5. Sleep/wake with a USB dock and Bluetooth headset. Confirm warm-up settles, the first words are captured, and no stale device opens.
6. Verify named virtual-device selection, virtual-device removal, meeting override, hot mic recovery, and Voice ID enrollment.

The optional live source smoke test can run with `RESONANT_RUN_LIVE_MIC_TESTS=1` and `RESONANT_LIVE_MIC_NAME_CONTAINS` set to the intended device. It verifies buffers from one device, not the physical transitions above.
