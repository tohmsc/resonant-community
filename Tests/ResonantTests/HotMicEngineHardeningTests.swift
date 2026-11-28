import AVFoundation
import XCTest
@testable import Resonant

final class HotMicEngineHardeningTests: XCTestCase {

    // MARK: - Tap format (APPLE-IOS-ER)

    func testTapFormatKeepsTheNodeFormatWhenItMatchesTheHardwareRate() throws {
        let hardware = try standardFormat(sampleRate: 48_000, channels: 1)
        let current = try standardFormat(sampleRate: 48_000, channels: 2)

        let tap = try HotMicManager.tapFormat(hardware: hardware, current: current)

        XCTAssertTrue(tap === current)
    }

    func testTapFormatFollowsTheHardwareRateWhenTheNodeFormatIsStale() throws {
        // AirPods moving to their call profile: the hardware already runs at
        // 24 kHz while the node still describes the 48 kHz route.
        let hardware = try standardFormat(sampleRate: 24_000, channels: 1)
        let stale = try standardFormat(sampleRate: 48_000, channels: 2)

        let tap = try HotMicManager.tapFormat(hardware: hardware, current: stale)

        XCTAssertEqual(tap.sampleRate, 24_000)
        XCTAssertEqual(tap.channelCount, 1)
        XCTAssertEqual(tap.commonFormat, .pcmFormatFloat32)
        XCTAssertFalse(tap.isInterleaved)
    }

    func testTapFormatReplacesAnUnusableNodeFormat() throws {
        let hardware = try standardFormat(sampleRate: 16_000, channels: 1)
        let unusable = try format(sampleRate: 0, channels: 1)

        let tap = try HotMicManager.tapFormat(hardware: hardware, current: unusable)

        XCTAssertEqual(tap.sampleRate, 16_000)
        XCTAssertEqual(tap.channelCount, 1)
    }

    func testTapFormatRejectsHardwareWithoutASampleRateOrChannels() throws {
        let current = try standardFormat(sampleRate: 48_000, channels: 1)

        for hardware in [try format(sampleRate: 0, channels: 1), try format(sampleRate: 48_000, channels: 0)] {
            XCTAssertThrowsError(try HotMicManager.tapFormat(hardware: hardware, current: current)) { error in
                XCTAssertEqual(
                    error as? HotMicAudioEngineError,
                    .invalidInputFormat(sampleRate: hardware.sampleRate, channelCount: hardware.channelCount)
                )
            }
        }
    }

    func testUnusableFormatErrorDescribesNonFiniteRatesWithoutTrapping() {
        for rate in [Double.nan, .infinity, 0] {
            let description = HotMicAudioEngineError
                .invalidInputFormat(sampleRate: rate, channelCount: 0)
                .errorDescription
            XCTAssertNotNil(description)
        }
    }

    // MARK: - Engine retirement (APPLE-IOS-WA)

    @MainActor
    func testRetiredEngineOutlivesItsStopUntilTheReleaseDelay() {
        let reference = WeakEngine()
        autoreleasepool {
            let engine = AVAudioEngine()
            reference.engine = engine
            HotMicManager.retireEngine(engine, removingTap: false, releaseAfter: 0.2)
        }
        XCTAssertNotNil(reference.engine, "a stopped engine must stay alive past the stop")

        let nextTurn = expectation(description: "still alive on the next main-queue turn")
        DispatchQueue.main.async {
            XCTAssertNotNil(reference.engine)
            nextTurn.fulfill()
        }
        wait(for: [nextTurn], timeout: 1)

        let released = expectation(description: "released after the delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            XCTAssertNil(reference.engine)
            released.fulfill()
        }
        wait(for: [released], timeout: 3)
    }

    // MARK: - Helpers

    private func standardFormat(sampleRate: Double, channels: AVAudioChannelCount) throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
    }

    /// Built from a stream description so 0 Hz and 0 channels are representable,
    /// as an input node reports them when no input device is available.
    private func format(sampleRate: Double, channels: UInt32) throws -> AVAudioFormat {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        return try XCTUnwrap(AVAudioFormat(streamDescription: &description))
    }
}

private final class WeakEngine: @unchecked Sendable {
    weak var engine: AVAudioEngine?
}
