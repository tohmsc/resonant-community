// Vendored from FluidAudio v0.14.8 (https://github.com/FluidInference/FluidAudio),
// Apache License 2.0. FluidAudio removed its experimental Qwen3-ASR backend in
// 0.15 (FluidAudio#676); Resonant keeps it here so Qwen3 stays available.
// See Sources/Resonant/Models/Qwen3/README.md.

@preconcurrency import CoreML
import Foundation
import OSLog

private let logger = Logger.resonant("Qwen3AsrModels")

// MARK: - Qwen3-ASR CoreML Model Container (2-model pipeline)

/// Holds CoreML model components for the optimized 2-model Qwen3-ASR pipeline.
///
/// This uses Swift-side embedding lookup from a preloaded weight matrix,
/// eliminating the embedding CoreML model. Reduces CoreML calls from 3 to 2 per token.
///
/// Components:
/// - `audioEncoder`: mel spectrogram -> 1024-dim audio features (single window)
/// - `decoderStateful`: stateful decoder with fused lmHead (outputs logits directly)
/// - `embeddingWeights`: [151936, 1024] float16 matrix for Swift-side embedding lookup
@available(macOS 15, iOS 18, *)
struct Qwen3AsrModels: Sendable {
    let audioEncoder: MLModel
    let decoderStateful: MLModel
    let embeddingWeights: EmbeddingWeights
    let vocabulary: [Int: String]

    /// Load Qwen3-ASR models (2-model pipeline with Swift-side embedding) from a directory.
    ///
    /// Expected directory structure:
    /// ```
    /// qwen3-asr/
    ///   qwen3_asr_audio_encoder_v2.mlmodelc
    ///   qwen3_asr_decoder_stateful.mlmodelc
    ///   qwen3_asr_embeddings.bin  (float16 embedding weights)
    ///   vocab.json
    /// ```
    static func load(
        from directory: URL,
        computeUnits: MLComputeUnits = defaultComputeUnits()
    ) async throws -> Qwen3AsrModels {
        logger.info("Loading Qwen3-ASR models (2-model pipeline) from \(directory.path)")
        let start = CFAbsoluteTimeGetCurrent()

        // Load CoreML models (preserving ANE -> CPU fallback), embedding weights, and vocabulary concurrently.
        async let audioEncoderTask = loadModel(
            named: "qwen3_asr_audio_encoder_v2",
            from: directory,
            computeUnits: computeUnits
        )
        async let decoderStatefulTask = loadModel(
            named: "qwen3_asr_decoder_stateful",
            from: directory,
            computeUnits: computeUnits
        )
        async let embeddingWeightsTask = Task.detached(priority: .userInitiated) {
            try loadEmbeddingWeights(from: directory)
        }.value
        async let vocabularyTask = Task.detached(priority: .userInitiated) {
            try loadVocabulary(from: directory)
        }.value

        let audioEncoder = try await audioEncoderTask
        let decoderStateful = try await decoderStatefulTask
        let embeddingWeights = try await embeddingWeightsTask
        let vocabulary = try await vocabularyTask

        let elapsed = CFAbsoluteTimeGetCurrent() - start
        logger.info("Loaded Qwen3-ASR models (2-model) in \(String(format: "%.2f", elapsed))s")

        return Qwen3AsrModels(
            audioEncoder: audioEncoder,
            decoderStateful: decoderStateful,
            embeddingWeights: embeddingWeights,
            vocabulary: vocabulary
        )
    }

    /// macOS 27 aborts inside Metal's scaled-dot-product-attention kernel when
    /// the stateful decoder runs on the GPU (APPLE-IOS-J6: every event is on
    /// 27.0.x, from M1 Pro to the newest Macs). The CPU and Neural Engine don't
    /// use that kernel, so keep Qwen3 off the GPU there.
    static func defaultComputeUnits(
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> MLComputeUnits {
        operatingSystemVersion.majorVersion >= 27 ? .cpuAndNeuralEngine : .all
    }

    /// Ordered compute-unit attempts for loading a Qwen3 CoreML component.
    ///
    /// On macOS 27+, GPU compute units are stripped at the loading boundary so
    /// no caller can reintroduce the Metal SDPA abort (`APPLE-IOS-J6`). On
    /// macOS 27.0.1 (Build 26A434), CoreML/Espresso can reject the stateful
    /// decoder's ANE execution plan under `.cpuAndNeuralEngine` with error code
    /// `-14`, so we fall back to `.cpuOnly`.
    static func computeUnitsFallbackChain(
        startingWith primary: MLComputeUnits,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> [MLComputeUnits] {
        let safePrimary: MLComputeUnits
        if operatingSystemVersion.majorVersion >= 27, primary == .all || primary == .cpuAndGPU {
            safePrimary = .cpuAndNeuralEngine
        } else {
            safePrimary = primary
        }
        return safePrimary == .cpuOnly ? [.cpuOnly] : [safePrimary, .cpuOnly]
    }

    static func loadWithComputeUnitsFallback<Model>(
        named name: String,
        primaryComputeUnits: MLComputeUnits,
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        loader: (MLModelConfiguration) async throws -> Model
    ) async throws -> Model {
        let attempts = computeUnitsFallbackChain(
            startingWith: primaryComputeUnits,
            operatingSystemVersion: operatingSystemVersion
        )
        var lastError: Error?

        for (index, units) in attempts.enumerated() {
            try Task.checkCancellation()
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            let start = CFAbsoluteTimeGetCurrent()
            do {
                let model = try await loader(configuration)
                try Task.checkCancellation()
                let elapsed = CFAbsoluteTimeGetCurrent() - start
                if index > 0 {
                    logger.notice(
                        "  \(name, privacy: .public): loaded on CPU-only fallback (computeUnits=\(units.rawValue)) in \(String(format: "%.2f", elapsed))s"
                    )
                } else {
                    logger.debug("  \(name, privacy: .public): loaded in \(String(format: "%.2f", elapsed))s")
                }
                return model
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                lastError = error
                if index + 1 < attempts.count {
                    let nextUnits = attempts[index + 1]
                    logger.warning(
                        "  \(name, privacy: .public): CoreML load failed with computeUnits=\(units.rawValue) (\(error.localizedDescription, privacy: .public)); retrying with computeUnits=\(nextUnits.rawValue)"
                    )
                }
            }
        }

        throw lastError ?? Qwen3AsrError.modelNotFound(name)
    }

    /// File names inside the model directory.
    enum Files {
        static let audioEncoderFile = "qwen3_asr_audio_encoder_v2.mlmodelc"
        static let decoderStatefulFile = "qwen3_asr_decoder_stateful.mlmodelc"
        static let embeddingsFile = "qwen3_asr_embeddings.bin"
        static let vocabularyFile = "vocab.json"
    }

    /// Root of the HuggingFace repo mirror. `ModelFileManifest.qwen3AsrF32`
    /// paths are relative to this (`f32/...`).
    static func repoCacheDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models/qwen3-asr-0.6b-coreml", isDirectory: true)
    }

    /// Directory holding the f32 model bundles. Same location FluidAudio 0.14
    /// downloaded to, so existing installs keep working without a re-download.
    static func defaultCacheDirectory() -> URL {
        repoCacheDirectory().appendingPathComponent("f32", isDirectory: true)
    }

    // MARK: Private

    private static func loadModel(
        named name: String,
        from directory: URL,
        computeUnits: MLComputeUnits
    ) async throws -> MLModel {
        // Try .mlmodelc first (pre-compiled), then compile .mlpackage on the fly
        let compiledPath = directory.appendingPathComponent("\(name).mlmodelc")
        let packagePath = directory.appendingPathComponent("\(name).mlpackage")

        let modelURL: URL
        if FileManager.default.fileExists(atPath: compiledPath.path) {
            modelURL = compiledPath
        } else if FileManager.default.fileExists(atPath: packagePath.path) {
            // .mlpackage must be compiled to .mlmodelc before loading
            logger.info("Compiling \(name).mlpackage -> .mlmodelc ...")
            let compileStart = CFAbsoluteTimeGetCurrent()
            let compiledURL = try await MLModel.compileModel(at: packagePath)
            let compileElapsed = CFAbsoluteTimeGetCurrent() - compileStart
            logger.info("  \(name): compiled in \(String(format: "%.2f", compileElapsed))s")

            // Move compiled model next to the package for caching
            try? FileManager.default.removeItem(at: compiledPath)
            try FileManager.default.copyItem(at: compiledURL, to: compiledPath)
            // Clean up the temp compiled model
            try? FileManager.default.removeItem(at: compiledURL)

            modelURL = compiledPath
        } else {
            throw Qwen3AsrError.modelNotFound(name)
        }

        return try await loadWithComputeUnitsFallback(
            named: name,
            primaryComputeUnits: computeUnits
        ) { configuration in
            try await MLModel.load(contentsOf: modelURL, configuration: configuration)
        }
    }

    private static func loadEmbeddingWeights(from directory: URL) throws -> EmbeddingWeights {
        let path = directory.appendingPathComponent(Qwen3AsrModels.Files.embeddingsFile)
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw Qwen3AsrError.modelNotFound("qwen3_asr_embeddings.bin")
        }

        let start = CFAbsoluteTimeGetCurrent()
        let weights = try EmbeddingWeights(contentsOf: path)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        logger.info(
            "Loaded embedding weights in \(String(format: "%.2f", elapsed))s (\(weights.vocabSize) x \(weights.hiddenSize))"
        )
        return weights
    }

    private static func loadVocabulary(from directory: URL) throws -> [Int: String] {
        let vocabPath = directory.appendingPathComponent("vocab.json")
        guard FileManager.default.fileExists(atPath: vocabPath.path) else {
            throw Qwen3AsrError.modelNotFound("vocab.json")
        }

        let data = try Data(contentsOf: vocabPath)
        let idToString = try Qwen3AsrPromptBuilder.parseVocabulary(from: data)
        logger.info("Loaded vocabulary: \(idToString.count) tokens")
        return idToString
    }
}

// MARK: - Embedding Weights

/// Preloaded embedding weights for Swift-side token embedding lookup.
/// Eliminates the need for a separate embedding CoreML model.
final class EmbeddingWeights: Sendable {
    let vocabSize: Int
    let hiddenSize: Int
    private let data: Data

    /// Load embedding weights from a binary file using read-only file mapping when safe.
    /// Format: uint32 vocabSize, uint32 hiddenSize, then float16[vocabSize * hiddenSize]
    init(
        contentsOf url: URL,
        expectedVocabSize: Int = Qwen3AsrConfig.vocabSize,
        expectedHiddenSize: Int = Qwen3AsrConfig.hiddenSize
    ) throws {
        let fileData = try Data(contentsOf: url, options: .mappedIfSafe)
        guard fileData.count >= 8 else {
            throw Qwen3AsrError.invalidVocabulary
        }

        // Read header (explicit little-endian unaligned loads)
        let vocab = fileData.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        }
        let hidden = fileData.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        }
        self.vocabSize = Int(vocab)
        self.hiddenSize = Int(hidden)

        // Validate against config
        guard vocabSize == expectedVocabSize else {
            throw Qwen3AsrError.generationFailed(
                "Embedding vocab size \(vocabSize) != config \(expectedVocabSize)"
            )
        }
        guard hiddenSize == expectedHiddenSize else {
            throw Qwen3AsrError.generationFailed(
                "Embedding hidden size \(hiddenSize) != config \(expectedHiddenSize)"
            )
        }
        guard vocabSize >= 0, hiddenSize >= 0 else {
            throw Qwen3AsrError.generationFailed("Embedding dimensions out of range")
        }

        // Verify file size using overflow-checked arithmetic
        let (elementCount, elemOverflow) = vocabSize.multipliedReportingOverflow(by: hiddenSize)
        let (payloadBytes, byteOverflow) = elementCount.multipliedReportingOverflow(by: 2)
        let (expectedSize, sizeOverflow) = payloadBytes.addingReportingOverflow(8)
        guard !elemOverflow, !byteOverflow, !sizeOverflow else {
            throw Qwen3AsrError.generationFailed("Embedding file dimensions overflow")
        }
        guard fileData.count == expectedSize else {
            throw Qwen3AsrError.generationFailed(
                "Embedding file size mismatch: expected \(expectedSize), got \(fileData.count)"
            )
        }

        self.data = fileData
    }

    /// Get embedding vector for a token ID.
    /// Returns float32 array of length hiddenSize.
    func embedding(for tokenId: Int) -> [Float] {
        guard hiddenSize > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: hiddenSize) { buffer, initializedCount in
            if let base = buffer.baseAddress {
                copyEmbedding(for: tokenId, into: base)
            }
            initializedCount = hiddenSize
        }
    }

    /// Copies the float32 embedding for `tokenId` directly into `destination` without
    /// allocating an intermediate array.
    func copyEmbedding(for tokenId: Int, into destination: UnsafeMutablePointer<Float>) {
        guard hiddenSize > 0 else { return }
        guard tokenId >= 0, tokenId < vocabSize else {
            destination.initialize(repeating: 0, count: hiddenSize)
            return
        }

        let offset = 8 + tokenId * hiddenSize * 2  // header + token offset (float16)

        #if arch(arm64)
        data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard let baseAddress = ptr.baseAddress else {
                destination.initialize(repeating: 0, count: hiddenSize)
                return
            }
            let rowPointer = baseAddress.advanced(by: offset)
            if Int(bitPattern: rowPointer).isMultiple(of: MemoryLayout<Float16>.alignment) {
                let f16Ptr = rowPointer.assumingMemoryBound(to: Float16.self)
                for i in 0..<hiddenSize {
                    destination[i] = Float(f16Ptr[i])
                }
            } else {
                for i in 0..<hiddenSize {
                    let bits = UInt16(
                        littleEndian: ptr.loadUnaligned(
                            fromByteOffset: offset + (i * 2),
                            as: UInt16.self
                        )
                    )
                    destination[i] = Float(Float16(bitPattern: bits))
                }
            }
        }
        #else
        // Float16 is only available on Apple Silicon
        fatalError("Qwen3-ASR requires Apple Silicon (arm64)")
        #endif
    }

    /// Get embeddings for multiple token IDs.
    /// Returns [seqLen][hiddenSize] array.
    func embeddings(for tokenIds: [Int32]) -> [[Float]] {
        tokenIds.map { embedding(for: Int($0)) }
    }
}

// MARK: - Errors

enum Qwen3AsrError: Error, LocalizedError {
    case modelNotFound(String)
    case invalidVocabulary
    case encoderFailed(String)
    case decoderFailed(String)
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .modelNotFound(let name):
            return "Qwen3-ASR model not found: \(name)"
        case .invalidVocabulary:
            return "Invalid vocabulary file"
        case .encoderFailed(let detail):
            return "Audio encoder failed: \(detail)"
        case .decoderFailed(let detail):
            return "Decoder failed: \(detail)"
        case .generationFailed(let detail):
            return "Generation failed: \(detail)"
        }
    }
}
