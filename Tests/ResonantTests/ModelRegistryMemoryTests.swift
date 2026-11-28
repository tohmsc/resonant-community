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
