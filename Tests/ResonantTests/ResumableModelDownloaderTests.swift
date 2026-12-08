import CryptoKit
import XCTest
@testable import Resonant

final class ResumableModelDownloaderTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("resumable-\(UUID().uuidString)")
        StubHost.reset()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeDownloader(
        _ payload: Data,
        hosts: [String] = ["https://stub.invalid"],
        paths: [String] = ["weights/weight.bin"],
        maxStalledAttempts: Int = 3
    ) -> ResumableModelDownloader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubHost.self]
        var downloader = ResumableModelDownloader(manifest: ModelFileManifest(
            repo: "org/model",
            revision: "abc",
            files: paths.map { .init(path: $0, size: Int64(payload.count), sha256: Self.hex(payload)) }
        ))
        downloader.baseURLs = hosts.map { URL(string: $0)! }
        downloader.session = URLSession(configuration: configuration)
        downloader.maxStalledAttempts = maxStalledAttempts
        downloader.sleep = { _ in }
        return downloader
    }

    private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private var destination: URL { directory.appendingPathComponent("weights/weight.bin") }

    func testDownloadsVerifiesAndMovesIntoPlace() async throws {
        let payload = Data((0..<5000).map { UInt8($0 % 251) })
        StubHost.payload = payload
        try await makeDownloader(payload).download(to: directory) { _, _ in }
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path + ".partial"))
        XCTAssertEqual(StubHost.requestedURLs.first?.path, "/org/model/resolve/abc/weights/weight.bin")
    }

    func testResumesFromPartialWithRangeRequest() async throws {
        let payload = Data((0..<9000).map { UInt8($0 % 249) })
        StubHost.payload = payload
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try payload.prefix(4000).write(to: URL(fileURLWithPath: destination.path + ".partial"))

        try await makeDownloader(payload).download(to: directory) { _, _ in }

        XCTAssertEqual(StubHost.rangeHeaders, ["bytes=4000-"])
        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    func testDroppedConnectionResumesInsteadOfRestarting() async throws {
        let payload = Data((0..<20_000).map { UInt8($0 % 247) })
        StubHost.payload = payload
        StubHost.dropFirstResponseAfter = 7000

        try await makeDownloader(payload).download(to: directory) { _, _ in }

        // URLSession may drop bytes it had buffered when the stub fails the
        // load, so the retry resumes from whatever actually reached disk.
        XCTAssertEqual(StubHost.rangeHeaders.count, 2)
        XCTAssertTrue([nil, "bytes=7000-"].contains(StubHost.rangeHeaders[1]))
        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    func testRestartsWhenHostIgnoresRange() async throws {
        let payload = Data((0..<6000).map { UInt8($0 % 241) })
        StubHost.payload = payload
        StubHost.honorsRange = false
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try payload.prefix(1000).write(to: URL(fileURLWithPath: destination.path + ".partial"))

        try await makeDownloader(payload).download(to: directory) { _, _ in }

        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    func testCorruptContentIsRejectedAndNeverInstalled() async {
        let payload = Data(repeating: 7, count: 3000)
        StubHost.payload = Data(repeating: 9, count: 3000)
        do {
            try await makeDownloader(payload).download(to: directory) { _, _ in }
            XCTFail("Expected an integrity failure")
        } catch ModelDownloadError.integrity {
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRateLimitSurfacesAfterBudgetWithLongBackoff() async {
        let payload = Data(repeating: 1, count: 100)
        StubHost.payload = payload
        StubHost.forcedStatus = 429
        do {
            try await makeDownloader(payload).download(to: directory) { _, _ in }
            XCTFail("Expected a rate-limit failure")
        } catch ModelDownloadError.http(let status, _) {
            XCTAssertEqual(status, 429)
            XCTAssertEqual(StubHost.requestedURLs.count, 3)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(
            ResumableModelDownloader.backoff(
                after: ModelDownloadError.http(status: 429, path: ""), stalledAttempts: 1
            ),
            .seconds(60)
        )
    }

    func testAsksTheMirrorBeforeHuggingFace() {
        XCTAssertEqual(
            ResumableModelDownloader(manifest: .parakeetV3).baseURLs.map(\.absoluteString),
            ["https://downloads.onresonant.com/models", "https://huggingface.co"]
        )
    }

    func testKeepsTheBaseURLsOwnPath() async throws {
        let payload = Data((0..<3000).map { UInt8($0 % 233) })
        StubHost.payload = payload

        try await makeDownloader(payload, hosts: ["https://stub.invalid/models"]).download(to: directory) { _, _ in }

        XCTAssertEqual(StubHost.requestedURLs.first?.path, "/models/org/model/resolve/abc/weights/weight.bin")
    }

    func testHostWithoutTheFileHandsOverAtOnce() async throws {
        let payload = Data((0..<3000).map { UInt8($0 % 229) })
        StubHost.payload = payload
        StubHost.missingHosts = ["mirror.invalid"]
        let sleeps = Recorder<Duration>()
        var downloader = makeDownloader(payload, hosts: ["https://mirror.invalid", "https://hub.invalid"])
        downloader.sleep = { sleeps.record($0) }

        try await downloader.download(to: directory) { _, _ in }

        XCTAssertEqual(StubHost.requestedHosts, ["mirror.invalid", "hub.invalid"])
        XCTAssertTrue(sleeps.values.isEmpty, "a 404 is an answer, not a stall")
        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    func testMissingMirrorLeavesTheNextHostItsWholeRetryBudget() async {
        let payload = Data(repeating: 3, count: 100)
        StubHost.payload = payload
        StubHost.missingHosts = ["mirror.invalid"]
        StubHost.unreachableHosts = ["hub.invalid"]
        do {
            try await makeDownloader(payload, hosts: ["https://mirror.invalid", "https://hub.invalid"])
                .download(to: directory) { _, _ in }
            XCTFail("Expected the download to give up")
        } catch ModelDownloadError.exhausted(_, let underlying) {
            // The user sees why HuggingFace failed, not the mirror's 404.
            XCTAssertEqual((underlying as? URLError)?.code, .cannotConnectToHost)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(StubHost.requestedHosts, ["mirror.invalid", "hub.invalid", "hub.invalid", "hub.invalid"])
    }

    func testHostThatWasDeliveringKeepsTheFile() async throws {
        let payload = Data((0..<20_000).map { UInt8($0 % 227) })
        StubHost.payload = payload
        StubHost.dropOnceOnDisk = (bytes: 7000, partial: URL(fileURLWithPath: destination.path + ".partial"))

        try await makeDownloader(payload, hosts: ["https://mirror.invalid", "https://hub.invalid"])
            .download(to: directory) { _, _ in }

        XCTAssertEqual(StubHost.requestedHosts, ["mirror.invalid", "mirror.invalid"])
        XCTAssertEqual(StubHost.rangeHeaders, [nil, "bytes=7000-"])
        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    func testNextFileStartsWithTheHostThatDeliveredTheLastOne() async throws {
        let payload = Data((0..<3000).map { UInt8($0 % 223) })
        StubHost.payload = payload
        StubHost.unreachableHosts = ["mirror.invalid"]

        try await makeDownloader(
            payload,
            hosts: ["https://mirror.invalid", "https://hub.invalid"],
            paths: ["weights/weight.bin", "weights/other.bin"]
        ).download(to: directory) { _, _ in }

        XCTAssertEqual(StubHost.requestedHosts, ["mirror.invalid", "hub.invalid", "hub.invalid"])
    }

    func testSkipsFilesAlreadyInPlace() async throws {
        let payload = Data((0..<2000).map { UInt8($0 % 239) })
        StubHost.payload = payload
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try payload.write(to: destination)

        try await makeDownloader(payload).download(to: directory) { _, _ in }

        XCTAssertTrue(StubHost.requestedURLs.isEmpty)
    }

    func testShippedManifestCoversFluidAudiosRequiredModels() {
        let manifest = ModelFileManifest.parakeetV3
        for bundle in ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc"] {
            for leaf in ["coremldata.bin", "model.mil", "weights/weight.bin"] {
                XCTAssertTrue(manifest.files.contains { $0.path == "\(bundle)/\(leaf)" }, "\(bundle)/\(leaf)")
            }
        }
        XCTAssertTrue(manifest.files.contains { $0.path == "parakeet_vocab.json" })
        XCTAssertEqual(manifest.revision.count, 40)
    }

    @available(macOS 15, *)
    func testQwen3ManifestCoversVendoredRequiredFiles() {
        let manifest = ModelFileManifest.qwen3AsrF32
        for bundle in [Qwen3AsrModels.Files.audioEncoderFile, Qwen3AsrModels.Files.decoderStatefulFile] {
            for leaf in ["coremldata.bin", "model.mil", "weights/weight.bin"] {
                XCTAssertTrue(manifest.files.contains { $0.path == "f32/\(bundle)/\(leaf)" }, "\(bundle)/\(leaf)")
            }
        }
        for file in [Qwen3AsrModels.Files.embeddingsFile, Qwen3AsrModels.Files.vocabularyFile] {
            XCTAssertTrue(manifest.files.contains { $0.path == "f32/\(file)" }, file)
        }
        // The manifest mirrors the repo root; the model loads from its f32/ child.
        XCTAssertEqual(
            Qwen3AsrModels.defaultCacheDirectory(),
            Qwen3AsrModels.repoCacheDirectory().appendingPathComponent("f32", isDirectory: true)
        )
        XCTAssertEqual(manifest.revision.count, 40)
    }

    func testSlowSmallChunksEmitHeartbeatProgressUpdates() async throws {
        let payload = Data((0..<4_096).map { UInt8($0 % 251) })
        StubHost.payload = payload
        StubHost.slowTrickleChunkSize = 1_024
        StubHost.slowTrickleInterval = 0.08

        var downloader = makeDownloader(payload)
        downloader.progressHeartbeatInterval = 0.03

        let ticks = Recorder<Int64>()
        try await downloader.download(to: directory) { completed, _ in
            ticks.record(completed)
        }

        XCTAssertEqual(try Data(contentsOf: destination), payload)
        let intermediate = ticks.values.filter { $0 > 0 && $0 < Int64(payload.count) }
        XCTAssertFalse(intermediate.isEmpty, "Expected periodic heartbeat ticks for sub-1 MiB chunks, got \(ticks.values)")
    }

    /// Opt-in: hits HuggingFace, interrupts the real 445 MB transfer, and
    /// proves the second pass resumes and produces a cache FluidAudio accepts.
    func testLiveInterruptedDownloadResumes() async throws {
        guard ProcessInfo.processInfo.environment["RESONANT_LIVE_DOWNLOAD_TEST"] == "1" else {
            throw XCTSkip("Set RESONANT_LIVE_DOWNLOAD_TEST=1 to run against HuggingFace")
        }
        let downloader = ResumableModelDownloader(manifest: .parakeetV3)
        let target = directory!
        let interrupted = Task {
            try await downloader.download(to: target) { _, _ in }
        }
        let encoderPartial = target.appendingPathComponent("Encoder.mlmodelc/weights/weight.bin.partial")
        while ResumableModelDownloader.fileSize(encoderPartial) < 40_000_000 {
            try await Task.sleep(for: .milliseconds(100))
        }
        interrupted.cancel()
        _ = await interrupted.result
        let resumedFrom = ResumableModelDownloader.fileSize(encoderPartial)
        XCTAssertGreaterThanOrEqual(resumedFrom, 40_000_000)

        // A restart from byte zero would report progress inside the span the
        // partial already covers.
        let files = ModelFileManifest.parakeetV3.files
        let encoderIndex = files.firstIndex { $0.path == "Encoder.mlmodelc/weights/weight.bin" }!
        let encoderBase = files[..<encoderIndex].reduce(Int64(0)) { $0 + $1.size }
        let ticks = Recorder<Int64>()
        try await downloader.download(to: target) { completed, _ in ticks.record(completed) }

        let restarted = ticks.values.contains { $0 > encoderBase && $0 < encoderBase + resumedFrom }
        XCTAssertFalse(restarted, "download restarted instead of resuming")
        XCTAssertEqual(ticks.values.max(), ModelFileManifest.parakeetV3.totalBytes)
        for file in ModelFileManifest.parakeetV3.files {
            let url = target.appendingPathComponent(file.path)
            XCTAssertEqual(try ResumableModelDownloader.sha256(of: url), file.sha256, file.path)
        }
    }
}

private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    var values: [Value] { lock.withLock { storage } }
    func record(_ value: Value) { lock.withLock { storage.append(value) } }
}

/// Serves `payload`, honoring `Range`, with injectable faults.
private final class StubHost: URLProtocol {
    nonisolated(unsafe) static var payload = Data()
    nonisolated(unsafe) static var honorsRange = true
    nonisolated(unsafe) static var forcedStatus: Int?
    nonisolated(unsafe) static var dropFirstResponseAfter: Int?
    /// Drops the first response once this many bytes are in the partial file.
    nonisolated(unsafe) static var dropOnceOnDisk: (bytes: Int, partial: URL)?
    nonisolated(unsafe) static var slowTrickleChunkSize: Int?
    nonisolated(unsafe) static var slowTrickleInterval: TimeInterval = 0.05
    /// Hosts that answer 404 to everything.
    nonisolated(unsafe) static var missingHosts: Set<String> = []
    /// Hosts whose connections fail before any response.
    nonisolated(unsafe) static var unreachableHosts: Set<String> = []
    nonisolated(unsafe) static var requestedURLs: [URL] = []
    nonisolated(unsafe) static var rangeHeaders: [String?] = []

    static var requestedHosts: [String] { requestedURLs.compactMap { $0.host() } }

    static func reset() {
        payload = Data()
        honorsRange = true
        forcedStatus = nil
        dropFirstResponseAfter = nil
        dropOnceOnDisk = nil
        slowTrickleChunkSize = nil
        slowTrickleInterval = 0.05
        missingHosts = []
        unreachableHosts = []
        requestedURLs = []
        rangeHeaders = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.requestedURLs.append(url)
        let range = request.value(forHTTPHeaderField: "Range")
        Self.rangeHeaders.append(range)

        let host = url.host() ?? ""
        if Self.unreachableHosts.contains(host) {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if Self.missingHosts.contains(host) {
            respond(status: 404, body: Data())
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if let status = Self.forcedStatus {
            respond(status: status, body: Data())
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var offset = 0
        if Self.honorsRange, let range, let start = Int(range.dropFirst("bytes=".count).dropLast()) {
            offset = start
        }
        let body = Self.payload.suffix(from: Self.payload.startIndex + offset)
        if let dropAfter = Self.dropFirstResponseAfter {
            Self.dropFirstResponseAfter = nil
            respond(status: 200, body: Data(body.prefix(dropAfter)))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if let drop = Self.dropOnceOnDisk {
            Self.dropOnceOnDisk = nil
            respond(status: 200, body: Data(body.prefix(drop.bytes)))
            failOnceOnDisk(drop)
            return
        }
        if let chunkSize = Self.slowTrickleChunkSize {
            let interval = Self.slowTrickleInterval
            let fullBody = Data(body)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: offset > 0 ? 206 : 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let runLoop = CFRunLoopGetCurrent()
            DispatchQueue.global().async {
                var cursor = 0
                while cursor < fullBody.count {
                    let end = min(cursor + chunkSize, fullBody.count)
                    let slice = fullBody.subdata(in: cursor..<end)
                    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                        self.client?.urlProtocol(self, didLoad: slice)
                    }
                    CFRunLoopWakeUp(runLoop)
                    cursor = end
                    if cursor < fullBody.count {
                        Thread.sleep(forTimeInterval: interval)
                    }
                }
                CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                    self.client?.urlProtocolDidFinishLoading(self)
                }
                CFRunLoopWakeUp(runLoop)
            }
            return
        }
        respond(status: offset > 0 ? 206 : 200, body: Data(body))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLSession may discard bytes it still buffers when a load fails at
    /// once. Waiting until they reach disk makes the attempt count as progress.
    private func failOnceOnDisk(_ drop: (bytes: Int, partial: URL)) {
        let runLoop = CFRunLoopGetCurrent()
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(5)
            while ResumableModelDownloader.fileSize(drop.partial) < drop.bytes, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            // Client callbacks belong on the thread that started the load.
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    private func respond(status: Int, body: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
    }
}
