import XCTest
@testable import Resonant

@MainActor
final class ModelRegistryMemoryTests: XCTestCase {
    func testSwitchReleasesUnusedWeightsButKeepsSelectedModelReady() {
        let first = MemoryTestTranscriber(id: "a")
        let second = MemoryTestTranscriber(id: "b")
        let registry = ModelRegistry(adapters: [first, second])
        registry.select(id: "b", persistSelection: false)
        XCTAssertFalse(first.isLoaded)
        XCTAssertEqual(first.unloads, 1)
        XCTAssertTrue(second.isLoaded)
        registry.select(id: "b", persistSelection: false)
        XCTAssertEqual(second.unloads, 0)
    }

    func testSwitchWaitsForAllInFlightUsesAndRechecksCurrentSelection() {
        let first = MemoryTestTranscriber(id: "a")
        let second = MemoryTestTranscriber(id: "b")
        let registry = ModelRegistry(adapters: [first, second])
        registry.retainForUse(first)
        registry.retainForUse(first)
        registry.select(id: "b", persistSelection: false)
        registry.releaseAfterUse(first)
        XCTAssertTrue(first.isLoaded)
        registry.releaseAfterUse(first)
        XCTAssertFalse(first.isLoaded)
        XCTAssertTrue(second.isLoaded)

        registry.retainForUse(second)
        registry.select(id: "a", persistSelection: false)
        registry.select(id: "b", persistSelection: false)
        registry.releaseAfterUse(second)
        XCTAssertTrue(second.isLoaded)
    }

    func testReleaseOffMainDeallocatesReferenceOffMainThread() async {
        final class DeinitTracker {
            private let onDeinit: (Bool) -> Void
            init(onDeinit: @escaping (Bool) -> Void) { self.onDeinit = onDeinit }
            deinit { onDeinit(Thread.isMainThread) }
        }

        let iterations = 2_000
        let lock = NSLock()
        var mainThreadCount = 0
        var offMainCount = 0
        let expectation = expectation(description: "Released all references off main thread")

        for _ in 0..<iterations {
            var tracker: DeinitTracker? = DeinitTracker { isMain in
                let finished = lock.withLock { () -> Bool in
                    if isMain { mainThreadCount += 1 } else { offMainCount += 1 }
                    return mainThreadCount + offMainCount == iterations
                }
                if finished {
                    expectation.fulfill()
                }
            }
            let handle = TranscriberAudioSupport.detachForOffMainRelease(&tracker)
            TranscriberAudioSupport.releaseOffMain(handle)
        }

        await fulfillment(of: [expectation], timeout: 5.0)
        let counts = lock.withLock { (mainThreadCount, offMainCount) }
        XCTAssertEqual(counts.0, 0)
        XCTAssertEqual(counts.1, iterations)
    }
}

private final class MemoryTestTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    var displayName: String { id }
    let description = "test"
    var isLoaded = true
    var unloads = 0
    let isDownloaded = true
    let requiresDownload = false
    let downloadSizeBytes: Int64 = 0
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    init(id: String) { self.id = id }
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws { isLoaded = true }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "test" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "test" }
    func unload() { unloads += 1; isLoaded = false }
    func purgeDownloadedModel() {}
}
