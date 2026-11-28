import AVFoundation
import XCTest
@testable import Resonant

/// Drives the real `AudioRecorder` against a real microphone, press after
/// press, and checks that every press starts and that the recording holds the
/// audio from the press to the stop. No unit test can cover `AVCaptureSession`,
/// so this is the regression loop for start reliability.
///
///     RESONANT_LIVE_MIC_TEST=1 swift test --filter LiveMicrophoneCaptureTests
///
/// Optional: `RESONANT_LIVE_MIC_NAME_CONTAINS` (default: the system default
/// microphone), `RESONANT_LIVE_MIC_PRESSES` (default 12).
@MainActor
final class LiveMicrophoneCaptureTests: XCTestCase {
    private struct Press {
        let idleSeconds: Double
        let firstAudioMilliseconds: Double?
        let wallSeconds: Double
        let recordedSeconds: Double
        let usedWarmSession: Bool
        let restarts: Int

        var missingSeconds: Double { wallSeconds - recordedSeconds }
    }

    func testInstantOnPressesKeepAudioFromThePress() async throws {
        let presses = try await runPresses(instantOn: true)
        for (index, press) in presses.enumerated() {
            XCTAssertEqual(press.restarts, 0, "press \(index + 1) rebuilt its capture session")
            XCTAssertTrue(press.usedWarmSession, "press \(index + 1) did not use the warm session")
            XCTAssertLessThan(
                press.missingSeconds, 0.15,
                "press \(index + 1) lost \(Int(press.missingSeconds * 1000)) ms of the capture"
            )
        }
    }

    func testColdPressesStartEveryTime() async throws {
        let presses = try await runPresses(instantOn: false)
        for (index, press) in presses.enumerated() {
            XCTAssertEqual(press.restarts, 0, "press \(index + 1) rebuilt its capture session")
            // A closed device cannot deliver before it has opened.
            XCTAssertLessThan(
                press.missingSeconds, 1.5,
                "press \(index + 1) lost \(Int(press.missingSeconds * 1000)) ms of the capture"
            )
        }
    }

    private func runPresses(instantOn: Bool) async throws -> [Press] {
        let environment = ProcessInfo.processInfo.environment
        guard environment["RESONANT_LIVE_MIC_TEST"] == "1" else {
            throw XCTSkip("Set RESONANT_LIVE_MIC_TEST=1 to record from a real microphone")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw XCTSkip("Microphone access is not granted to the test runner")
        }
        let device = try XCTUnwrap(Self.device(nameContains: environment["RESONANT_LIVE_MIC_NAME_CONTAINS"]))
        let pressCount = environment["RESONANT_LIVE_MIC_PRESSES"].flatMap(Int.init) ?? 12
        // Short and long idles: a warm session must be as live after ten
        // seconds as after half a second.
        let idles: [Double] = [0.4, 1.5, 3.0, 6.0, 0.05, 10.0, 2.0, 0.8, 4.5, 0.0, 7.0, 0.3]

        let recorder = AudioRecorder(isLowLatencyModeEnabled: { instantOn })
        defer { recorder.teardownWarmSession() }
        var presses: [Press] = []

        for index in 0..<pressCount {
            let idle = idles[index % idles.count]
            if instantOn {
                recorder.warmUp(selectedInputDeviceUID: device.uniqueID, intent: .persistent)
            }
            try await Task.sleep(for: .seconds(idle))

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("live-mic-\(UUID().uuidString).caf")
            defer { try? FileManager.default.removeItem(at: url) }

            // Key-down, then the key-up that starts a toggle-mode dictation.
            let pressUptime = ProcessInfo.processInfo.systemUptime
            recorder.warmUp(selectedInputDeviceUID: device.uniqueID, intent: .imminentCapture)
            recorder.armPreRoll()
            try await Task.sleep(for: .milliseconds(120))
            _ = try await recorder.start(selectedInputDeviceUID: device.uniqueID, outputURL: url)
            let firstAudio = recorder.firstRetainedAudioUptime
            let usedWarm = recorder.didUseWarmSession

            try await Task.sleep(for: .seconds(Double.random(in: 1.2...2.5)))
            let stopUptime = ProcessInfo.processInfo.systemUptime
            let stoppedURL = try await recorder.stop()
            XCTAssertEqual(stoppedURL, url)

            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
            let press = Press(
                idleSeconds: idle,
                firstAudioMilliseconds: firstAudio.map { ($0 - pressUptime) * 1000 },
                wallSeconds: stopUptime - pressUptime,
                recordedSeconds: Double(file.length) / file.fileFormat.sampleRate,
                usedWarmSession: usedWarm,
                restarts: recorder.lastCaptureRestartCount
            )
            presses.append(press)
            print(String(
                format: "[live-mic] %@ press %02d idle=%.1fs warm=%@ firstAudio=%@ wall=%.2fs recorded=%.2fs missing=%.0fms preRoll=%dms restarts=%d",
                instantOn ? "instant-on" : "cold",
                index + 1, idle, usedWarm ? "yes" : "no",
                press.firstAudioMilliseconds.map { String(format: "%.0fms", $0) } ?? "none",
                press.wallSeconds, press.recordedSeconds, press.missingSeconds * 1000,
                recorder.lastPreRollRecoveredMilliseconds, press.restarts
            ))
        }

        let missing = presses.map(\.missingSeconds).sorted()
        print(String(
            format: "[live-mic] %@ summary device=%@ presses=%d missing p50=%.0fms max=%.0fms restarts=%d",
            instantOn ? "instant-on" : "cold", device.localizedName, presses.count,
            missing[missing.count / 2] * 1000, (missing.last ?? 0) * 1000,
            presses.reduce(0) { $0 + $1.restarts }
        ))
        return presses
    }

    private static func device(nameContains: String?) -> AVCaptureDevice? {
        guard let nameContains, !nameContains.isEmpty else {
            return AVCaptureDevice.default(for: .audio)
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices.first { $0.localizedName.localizedCaseInsensitiveContains(nameContains) }
    }
}
