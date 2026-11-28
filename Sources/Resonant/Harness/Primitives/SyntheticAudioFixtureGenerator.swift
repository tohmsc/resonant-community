@preconcurrency import AVFoundation
import Foundation

/// Deterministic acoustic fixture generator + signal metrics + WER/CER scorer.
/// Synthesizes 16 kHz mono PCM WAVs via macOS `say` + `afconvert` (cached per phrase)
/// and pure DSP fixtures directly in Swift for acoustic edge/negative gates.
enum SyntheticAudioFixtureGenerator {
    static let sampleRate = 16_000

    static func defaultCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-harness-audio-cache", isDirectory: true)
    }

    static func resolvePreferredVoice() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "?"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let lines = output.components(separatedBy: .newlines)
        // Prefer clean US English neural/compact voices available on macOS.
        for preferred in ["Samantha", "Daniel", "Alex", "Fred"] {
            if lines.contains(where: { $0.hasPrefix(preferred + " ") && $0.contains("en_") }) {
                return preferred
            }
        }
        return nil
    }

    /// Synthesizes a 16 kHz mono 16-bit PCM WAV file for the given phrase.
    static func synthesizeSpeechWAV(
        phrase: String,
        slug: String,
        cacheDirectory: URL = defaultCacheDirectory(),
        voice: String? = resolvePreferredVoice()
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let hash = stableHash(phrase + "|" + (voice ?? "default"))
        let wavURL = cacheDirectory.appendingPathComponent("\(slug)-\(hash).wav")
        if fm.fileExists(atPath: wavURL.path),
           let attrs = try? fm.attributesOfItem(atPath: wavURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue > 1_024
        {
            return wavURL
        }

        let aiffURL = cacheDirectory.appendingPathComponent("\(slug)-\(hash).aiff")
        defer { try? fm.removeItem(at: aiffURL) }

        let sayProcess = Process()
        sayProcess.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        var sayArgs: [String] = []
        if let voice {
            sayArgs += ["-v", voice]
        }
        sayArgs += ["-r", "175", "-o", aiffURL.path, phrase]
        sayProcess.arguments = sayArgs
        sayProcess.standardOutput = FileHandle.nullDevice
        let sayErr = Pipe()
        sayProcess.standardError = sayErr
        try sayProcess.run()
        sayProcess.waitUntilExit()
        guard sayProcess.terminationStatus == 0 else {
            let errText = String(data: sayErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(
                domain: "SyntheticAudioFixtureGenerator",
                code: Int(sayProcess.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "say failed: \(errText)"]
            )
        }

        let convertProcess = Process()
        convertProcess.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        convertProcess.arguments = [
            "-f", "WAVE",
            "-d", "LEI16@16000",
            "-c", "1",
            aiffURL.path,
            wavURL.path,
        ]
        convertProcess.standardOutput = FileHandle.nullDevice
        let convertErr = Pipe()
        convertProcess.standardError = convertErr
        try convertProcess.run()
        convertProcess.waitUntilExit()
        guard convertProcess.terminationStatus == 0 else {
            let errText = String(data: convertErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(
                domain: "SyntheticAudioFixtureGenerator",
                code: Int(convertProcess.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "afconvert failed: \(errText)"]
            )
        }

        return wavURL
    }

    // MARK: - Pure DSP Fixtures

    static func writeSilenceWAV(durationSeconds: Double, to url: URL) throws {
        let count = max(1, Int((durationSeconds * Double(sampleRate)).rounded()))
        try writeMono16kWAV(samples: [Float](repeating: 0, count: count), to: url)
    }

    static func writeClippedToneWAV(durationSeconds: Double = 0.8, to url: URL) throws {
        let count = max(1, Int((durationSeconds * Double(sampleRate)).rounded()))
        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            // Driven past full scale and hard-clipped so clipRatio > 0.1 and truePeak >= 0.99
            let raw = Float(sin(2.0 * .pi * 220.0 * t) * 2.4)
            samples[i] = max(-1.0, min(1.0, raw))
        }
        try writeMono16kWAV(samples: samples, to: url)
    }

    static func writeNoisyFloorWAV(durationSeconds: Double = 1.0, to url: URL) throws {
        let count = max(1, Int((durationSeconds * Double(sampleRate)).rounded()))
        var samples = [Float](repeating: 0, count: count)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let unit = Float(Int64(bitPattern: state) >> 32) / Float(Int32.max)
            samples[i] = unit * 0.08 // steady broadband noise floor around -25 dBFS
        }
        try writeMono16kWAV(samples: samples, to: url)
    }

    static func writeMono16kWAV(samples: [Float], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: true
        ) else {
            throw NSError(domain: "SyntheticAudioFixtureGenerator", code: 2)
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else {
            throw NSError(domain: "SyntheticAudioFixtureGenerator", code: 3)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<samples.count {
                channel[i] = max(-1.0, min(1.0, samples[i]))
            }
        }
        try file.write(from: buffer)
    }

    // MARK: - Signal & Accuracy Telemetry

    static func waveformPeaks(samples: [Float], buckets: Int = 96) -> [Double] {
        guard !samples.isEmpty, buckets > 0 else { return [] }
        let step = max(1, samples.count / buckets)
        var peaks: [Double] = []
        peaks.reserveCapacity(buckets)
        var idx = 0
        while idx < samples.count && peaks.count < buckets {
            let end = min(samples.count, idx + step)
            var maxAbs: Float = 0
            for j in idx..<end {
                let a = abs(samples[j])
                if a.isFinite && a > maxAbs {
                    maxAbs = a
                }
            }
            peaks.append(HarnessStatsMath.round4(Double(min(1.0, maxAbs))))
            idx = end
        }
        return peaks
    }

    static func decibels(_ rms: Float) -> Double {
        let clamped = max(Double(rms), 1e-6)
        return HarnessStatsMath.round2(20.0 * log10(clamped))
    }

    static func computeWER(reference: String, hypothesis: String) -> Double {
        let refWords = normalizedWords(reference)
        let hypWords = normalizedWords(hypothesis)
        guard !refWords.isEmpty else { return hypWords.isEmpty ? 0 : 1 }
        let dist = editDistance(refWords, hypWords)
        return HarnessStatsMath.round4(Double(dist) / Double(refWords.count))
    }

    static func computeCER(reference: String, hypothesis: String) -> Double {
        let refChars = Array(normalizedText(reference))
        let hypChars = Array(normalizedText(hypothesis))
        guard !refChars.isEmpty else { return hypChars.isEmpty ? 0 : 1 }
        let dist = editDistance(refChars, hypChars)
        return HarnessStatsMath.round4(Double(dist) / Double(refChars.count))
    }

    static func bestWERAndCER(references: [String], hypothesis: String) -> (wer: Double, cer: Double)? {
        let nonEmpty = references.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let first = nonEmpty.first else { return nil }
        var bestWER = computeWER(reference: first, hypothesis: hypothesis)
        var bestCER = computeCER(reference: first, hypothesis: hypothesis)
        for ref in nonEmpty.dropFirst() {
            let w = computeWER(reference: ref, hypothesis: hypothesis)
            let c = computeCER(reference: ref, hypothesis: hypothesis)
            if w < bestWER || (w == bestWER && c < bestCER) {
                bestWER = w
                bestCER = c
            }
        }
        return (bestWER, bestCER)
    }

    static func normalizedWords(_ text: String) -> [String] {
        normalizedText(text)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    static func normalizedText(_ text: String) -> String {
        text
            .lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validateTimings(
        _ timings: [TranscriptTokenTiming],
        transcriptText: String,
        audioSeconds: Double
    ) -> (valid: Bool, aligned: Bool) {
        guard !timings.isEmpty else {
            return (valid: false, aligned: false)
        }
        var prevStart = -Double.infinity
        var prevEnd = -Double.infinity
        let tolerance = 0.25
        for timing in timings {
            guard timing.startTime.isFinite,
                  timing.endTime.isFinite,
                  timing.startTime >= -0.05,
                  timing.endTime >= timing.startTime,
                  timing.startTime <= audioSeconds + tolerance,
                  timing.endTime <= audioSeconds + tolerance,
                  timing.startTime >= prevStart,
                  timing.endTime >= prevEnd
            else {
                return (valid: false, aligned: false)
            }
            prevStart = timing.startTime
            prevEnd = timing.endTime
        }
        let joined = normalizedText(timings.map(\.token).joined())
        let expected = normalizedText(transcriptText)
        let aligned = !joined.isEmpty && joined == expected
        return (valid: true, aligned: aligned)
    }

    private static func editDistance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for (i, ca) in a.enumerated() {
            curr[0] = i + 1
            for (j, cb) in b.enumerated() {
                let cost = ca == cb ? 0 : 1
                curr[j + 1] = min(
                    curr[j] + 1,
                    prev[j + 1] + 1,
                    prev[j] + cost
                )
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    private static func stableHash(_ input: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}
