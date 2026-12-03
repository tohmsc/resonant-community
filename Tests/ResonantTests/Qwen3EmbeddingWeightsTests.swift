import Foundation
import XCTest
@testable import Resonant

final class Qwen3EmbeddingWeightsTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen3-embed-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    #if arch(arm64)
    private func writeEmbeddingFixture(
        vocabSize: UInt32,
        hiddenSize: UInt32,
        rows: [[Float16]],
        extraTrailingBytes: Int = 0
    ) throws -> URL {
        var bytes = Data()
        var vocabLE = vocabSize.littleEndian
        var hiddenLE = hiddenSize.littleEndian
        withUnsafeBytes(of: &vocabLE) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &hiddenLE) { bytes.append(contentsOf: $0) }
        for row in rows {
            for value in row {
                var bitsLE = value.bitPattern.littleEndian
                withUnsafeBytes(of: &bitsLE) { bytes.append(contentsOf: $0) }
            }
        }
        if extraTrailingBytes > 0 {
            bytes.append(Data(repeating: 0xAA, count: extraTrailingBytes))
        }
        let url = tempDirectory.appendingPathComponent("\(UUID().uuidString).bin")
        try bytes.write(to: url)
        return url
    }

    func testMappedEmbeddingWeightsDecodeFloat16RowsAndBatchLookup() throws {
        let subnormal = Float16(bitPattern: 0x0001)
        let rows: [[Float16]] = [
            [0.0, 1.5, -2.25, subnormal],
            [3.25, -0.5, 42.0, 0.125],
            [-10.0, 7.5, -0.0, 100.0],
        ]
        let url = try writeEmbeddingFixture(vocabSize: 3, hiddenSize: 4, rows: rows)

        let weights = try EmbeddingWeights(
            contentsOf: url,
            expectedVocabSize: 3,
            expectedHiddenSize: 4
        )
        XCTAssertEqual(weights.vocabSize, 3)
        XCTAssertEqual(weights.hiddenSize, 4)

        for (index, row) in rows.enumerated() {
            let expected = row.map { Float($0) }
            XCTAssertEqual(weights.embedding(for: index), expected, "row \(index)")
        }

        let batch = weights.embeddings(for: [2, 0, -1, 1, 99])
        XCTAssertEqual(batch.count, 5)
        XCTAssertEqual(batch[0], rows[2].map { Float($0) })
        XCTAssertEqual(batch[1], rows[0].map { Float($0) })
        XCTAssertEqual(batch[2], [0, 0, 0, 0])
        XCTAssertEqual(batch[3], rows[1].map { Float($0) })
        XCTAssertEqual(batch[4], [0, 0, 0, 0])
    }

    func testOutOfBoundsTokenIDsReturnZeroVectors() throws {
        let rows: [[Float16]] = [
            [1.0, 2.0, 3.0],
            [4.0, 5.0, 6.0],
        ]
        let url = try writeEmbeddingFixture(vocabSize: 2, hiddenSize: 3, rows: rows)
        let weights = try EmbeddingWeights(
            contentsOf: url,
            expectedVocabSize: 2,
            expectedHiddenSize: 3
        )

        XCTAssertEqual(weights.embedding(for: -1), [0, 0, 0])
        XCTAssertEqual(weights.embedding(for: 2), [0, 0, 0])
        XCTAssertEqual(weights.embedding(for: Int.max), [0, 0, 0])
    }

    func testUnlinkingBackingFilePreservesMappedWeightsLifetime() throws {
        let rows: [[Float16]] = [
            [1.25, -3.5, 8.0, 0.5],
            [-6.0, 2.5, -1.0, 16.0],
        ]
        let url = try writeEmbeddingFixture(vocabSize: 2, hiddenSize: 4, rows: rows)
        let weights = try EmbeddingWeights(
            contentsOf: url,
            expectedVocabSize: 2,
            expectedHiddenSize: 4
        )

        try FileManager.default.removeItem(at: url)

        XCTAssertEqual(weights.embedding(for: 0), rows[0].map { Float($0) })
        XCTAssertEqual(weights.embedding(for: 1), rows[1].map { Float($0) })
    }

    func testZeroHiddenSizeReturnsEmptyVector() throws {
        let url = try writeEmbeddingFixture(vocabSize: 2, hiddenSize: 0, rows: [[], []])
        let weights = try EmbeddingWeights(
            contentsOf: url,
            expectedVocabSize: 2,
            expectedHiddenSize: 0
        )

        XCTAssertEqual(weights.embedding(for: 0), [])
        XCTAssertEqual(weights.embedding(for: -1), [])
    }

    func testMalformedFilesThrowExpectedErrors() throws {
        let shortURL = tempDirectory.appendingPathComponent("short.bin")
        try Data([1, 2, 3, 4]).write(to: shortURL)
        XCTAssertThrowsError(try EmbeddingWeights(contentsOf: shortURL)) { error in
            guard case Qwen3AsrError.invalidVocabulary = error else {
                return XCTFail("Expected invalidVocabulary, got \(error)")
            }
        }

        let wrongVocabURL = try writeEmbeddingFixture(
            vocabSize: 1,
            hiddenSize: 2,
            rows: [[1.0, 2.0]]
        )
        XCTAssertThrowsError(try EmbeddingWeights(
            contentsOf: wrongVocabURL,
            expectedVocabSize: 2,
            expectedHiddenSize: 2
        )) { error in
            guard case Qwen3AsrError.generationFailed = error else {
                return XCTFail("Expected generationFailed, got \(error)")
            }
        }

        let wrongHiddenURL = try writeEmbeddingFixture(
            vocabSize: 1,
            hiddenSize: 2,
            rows: [[1.0, 2.0]]
        )
        XCTAssertThrowsError(try EmbeddingWeights(
            contentsOf: wrongHiddenURL,
            expectedVocabSize: 1,
            expectedHiddenSize: 3
        )) { error in
            guard case Qwen3AsrError.generationFailed = error else {
                return XCTFail("Expected generationFailed, got \(error)")
            }
        }

        let truncatedURL = try writeEmbeddingFixture(
            vocabSize: 2,
            hiddenSize: 2,
            rows: [[1.0, 2.0]]
        )
        XCTAssertThrowsError(try EmbeddingWeights(
            contentsOf: truncatedURL,
            expectedVocabSize: 2,
            expectedHiddenSize: 2
        )) { error in
            guard case Qwen3AsrError.generationFailed = error else {
                return XCTFail("Expected generationFailed, got \(error)")
            }
        }

        let oversizedURL = try writeEmbeddingFixture(
            vocabSize: 1,
            hiddenSize: 2,
            rows: [[1.0, 2.0]],
            extraTrailingBytes: 2
        )
        XCTAssertThrowsError(try EmbeddingWeights(
            contentsOf: oversizedURL,
            expectedVocabSize: 1,
            expectedHiddenSize: 2
        )) { error in
            guard case Qwen3AsrError.generationFailed = error else {
                return XCTFail("Expected generationFailed, got \(error)")
            }
        }
    }
    #endif
}
