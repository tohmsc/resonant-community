import Accelerate
import Foundation
import os

/// Text-based echo suppression for meeting transcription.
///
/// When system audio (remote participants) leaks through speakers into the mic,
/// both channels transcribe the same speech. This suppressor detects and removes
/// mic utterances that are echoes of system audio by comparing word-set similarity
/// within a time window.
///
/// Ported from OpenOats AcousticEchoFilter — adapted for Resonant.
/// OpenOats explicitly avoids hardware AEC (VoiceProcessingIO) because it conflicts
/// with SystemAudioCapture's CoreAudio aggregate device, causing mic stream stalls.
enum MeetingEchoSuppressor {

    /// Remove mic utterances that are echoes of system audio.
    ///
    /// - Parameters:
    ///   - micUtterances: Mic-channel ("You") utterances — modified in place.
    ///   - systemUtterances: System-channel ("Them") utterances to compare against.
    ///   - window: Maximum time offset (seconds) between matching utterances.
    ///   - similarityThreshold: Jaccard similarity threshold for echo detection (0–1).
    ///   - minimumWordCount: Skip utterances shorter than this to avoid false positives.
    static func suppress(
        micUtterances: inout [MeetingUtterance],
        systemUtterances: [MeetingUtterance],
        window: TimeInterval = 1.75,
        similarityThreshold: Double = 0.78,
        minimumWordCount: Int = 4
    ) {
        guard !systemUtterances.isEmpty else { return }

        micUtterances.removeAll { mic in
            isEchoOfAnySystemUtterance(
                mic: mic,
                systemUtterances: systemUtterances,
                window: window,
                similarityThreshold: similarityThreshold,
                minimumWordCount: minimumWordCount
            )
        }
    }

    static func isEchoOfAnySystemUtterance(
        mic: MeetingUtterance,
        systemUtterances: [MeetingUtterance],
        window: TimeInterval = 1.75,
        similarityThreshold: Double = 0.78,
        minimumWordCount: Int = 4
    ) -> Bool {
        let micTokens = normalizedTokens(mic.text)
        guard micTokens.count >= minimumWordCount else { return false }
        let micWords = Set(micTokens)

        // Search system utterances in reverse (most recent first) for efficiency
        for sys in systemUtterances.reversed() {
            let timeDelta = abs(mic.timestamp.timeIntervalSince(sys.timestamp))
            guard timeDelta <= window else {
                // If we've gone past the window going backwards, stop early
                if sys.timestamp < mic.timestamp.addingTimeInterval(-window) {
                    break
                }
                continue
            }

            let sysTokens = normalizedTokens(sys.text)
            // Enforce minimum word evidence on both sides before similarity
            // or subset checks so 1-word system utterances (e.g. "no") never
            // erase repeated mic phrases like "no no no no".
            guard sysTokens.count >= minimumWordCount else { continue }
            let sysWords = Set(sysTokens)

            if matchesEchoWords(
                micWords: micWords,
                sysWords: sysWords,
                similarityThreshold: similarityThreshold
            ) {
                return true
            }
        }

        return false
    }

    static func matchesEchoWords(
        micWords: Set<String>,
        sysWords: Set<String>,
        similarityThreshold: Double
    ) -> Bool {
        if jaccard(micWords, sysWords) >= similarityThreshold {
            return true
        }
        let smaller = min(micWords.count, sysWords.count)
        let larger = max(micWords.count, sysWords.count)
        return smaller * 2 >= larger
            && (micWords.isSubset(of: sysWords) || sysWords.isSubset(of: micWords))
    }

    static func normalizedTokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: .alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty || !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        return Double(intersection) / Double(union)
    }
}

/// Thread-safe rolling echo filter applied during live online calls so remote
/// speaker bleed into the microphone does not flood the live transcript feed.
final class MeetingLiveEchoFilter: @unchecked Sendable {

    private struct CachedSystemUtterance: Sendable {
        let timestamp: Date
        let tokenCount: Int
        let words: Set<String>
    }

    private let recentSystemUtterances = OSAllocatedUnfairLock(initialState: [CachedSystemUtterance]())
    private let retentionSeconds: TimeInterval

    init(retentionSeconds: TimeInterval = 15) {
        self.retentionSeconds = retentionSeconds
    }

    func recordSystemUtterance(_ utterance: MeetingUtterance) {
        let tokens = MeetingEchoSuppressor.normalizedTokens(utterance.text)
        let entry = CachedSystemUtterance(
            timestamp: utterance.timestamp,
            tokenCount: tokens.count,
            words: Set(tokens)
        )
        recentSystemUtterances.withLock { buffer in
            buffer.append(entry)
            let cutoff = utterance.timestamp.addingTimeInterval(-retentionSeconds)
            if let firstValidIndex = buffer.firstIndex(where: { $0.timestamp >= cutoff }),
               firstValidIndex > 0 {
                buffer.removeFirst(firstValidIndex)
            }
        }
    }

    func shouldSuppressMicUtterance(
        _ utterance: MeetingUtterance,
        window: TimeInterval = 2.0,
        similarityThreshold: Double = 0.78,
        minimumWordCount: Int = 4
    ) -> Bool {
        let snapshot = recentSystemUtterances.withLock { $0 }
        guard !snapshot.isEmpty else { return false }
        let micTokens = MeetingEchoSuppressor.normalizedTokens(utterance.text)
        guard micTokens.count >= minimumWordCount else { return false }
        let micWords = Set(micTokens)

        for sys in snapshot.reversed() {
            let timeDelta = abs(utterance.timestamp.timeIntervalSince(sys.timestamp))
            guard timeDelta <= window else {
                if sys.timestamp < utterance.timestamp.addingTimeInterval(-window) {
                    break
                }
                continue
            }
            guard sys.tokenCount >= minimumWordCount else { continue }
            if MeetingEchoSuppressor.matchesEchoWords(
                micWords: micWords,
                sysWords: sys.words,
                similarityThreshold: similarityThreshold
            ) {
                return true
            }
        }
        return false
    }

    func reset() {
        recentSystemUtterances.withLock { $0.removeAll(keepingCapacity: false) }
    }
}

/// Acoustic cross-energy echo gate for short mic utterances (< 4 words) during
/// live online calls.
///
/// The text-only `MeetingEchoSuppressor` deliberately skips short phrases like
/// "yeah", "okay", or "right" to avoid deleting real backchannels. This gate
/// suppresses a 1-3 word mic utterance ONLY when BOTH:
/// 1. Its normalized words are a lexical subset of a recent system utterance, AND
/// 2. Acoustic energy shows loud system playback accompanied by low mic/system
///    energy ratio (speaker-to-mic bleed rather than direct user speech).
final class MeetingAcousticEchoGate: @unchecked Sendable {

    private struct EnergyBucket: Sendable {
        let bucketIndex: Int64
        let peakRMS: Float
    }

    private struct CachedSystemWords: Sendable {
        let words: Set<String>
        let timestamp: Date
    }

    private struct State: Sendable {
        var systemBuckets: [EnergyBucket] = []
        var micBuckets: [EnergyBucket] = []
        var recentSystemUtterances: [CachedSystemWords] = []
    }

    private static let bucketSeconds: TimeInterval = 0.05 // 50 ms
    private static let historySeconds: TimeInterval = 12.0
    private static let minimumSystemBleedRMS: Float = 0.025
    private static let minimumMicActivityRMS: Float = 0.005
    private static let maximumMicToSystemRatio: Float = 0.45
    private static let minimumEnvelopeCosine: Float = 0.70
    private static let maxLagBuckets: Int64 = 2 // 0...100 ms acoustic propagation delay

    private let state = OSAllocatedUnfairLock(initialState: State())

    func recordSystemEnergy(samples: [Float], uptime: TimeInterval) {
        recordEnergy(samples: samples, uptime: uptime, isSystem: true)
    }

    func recordMicEnergy(samples: [Float], uptime: TimeInterval) {
        recordEnergy(samples: samples, uptime: uptime, isSystem: false)
    }

    func recordSystemUtterance(_ utterance: MeetingUtterance) {
        let wordSet = Set(MeetingEchoSuppressor.normalizedTokens(utterance.text))
        state.withLock { s in
            s.recentSystemUtterances.append(CachedSystemWords(words: wordSet, timestamp: utterance.timestamp))
            let cutoff = utterance.timestamp.addingTimeInterval(-Self.historySeconds)
            if let firstValid = s.recentSystemUtterances.firstIndex(where: { $0.timestamp >= cutoff }),
               firstValid > 0 {
                s.recentSystemUtterances.removeFirst(firstValid)
            }
        }
    }

    func shouldSuppressShortMicEcho(
        micText: String,
        micTimestamp: Date,
        micStartUptime: TimeInterval,
        micEndUptime: TimeInterval
    ) -> Bool {
        let micWords = MeetingEchoSuppressor.normalizedTokens(micText)
        guard !micWords.isEmpty, micWords.count < 4 else { return false }
        let micWordSet = Set(micWords)

        let snapshot = state.withLock { $0 }

        // 1. Lexical subset match against a recent system utterance.
        let hasLexicalMatch = snapshot.recentSystemUtterances.contains { sys in
            let delta = micTimestamp.timeIntervalSince(sys.timestamp)
            guard delta >= -0.4 && delta <= 2.0 else { return false }
            return !sys.words.isEmpty && micWordSet.isSubset(of: sys.words)
        }
        guard hasLexicalMatch else { return false }

        // 2. Time-aligned acoustic bleed signature across [micStart - 0.15s, micEnd + 0.15s].
        let queryStart = min(micStartUptime, micEndUptime) - 0.15
        let queryEnd = max(micStartUptime, micEndUptime) + 0.15
        let startBucket = Int64(floor(queryStart / Self.bucketSeconds))
        let endBucket = Int64(ceil(queryEnd / Self.bucketSeconds))

        var sysMap: [Int64: Float] = [:]
        for bucket in snapshot.systemBuckets
        where bucket.bucketIndex >= (startBucket - Self.maxLagBuckets) && bucket.bucketIndex <= endBucket {
            sysMap[bucket.bucketIndex] = max(sysMap[bucket.bucketIndex] ?? 0, bucket.peakRMS)
        }

        var micMap: [Int64: Float] = [:]
        for bucket in snapshot.micBuckets
        where bucket.bucketIndex >= startBucket && bucket.bucketIndex <= endBucket {
            if bucket.peakRMS >= Self.minimumMicActivityRMS {
                micMap[bucket.bucketIndex] = max(micMap[bucket.bucketIndex] ?? 0, bucket.peakRMS)
            }
        }
        guard !micMap.isEmpty, !sysMap.isEmpty else { return false }

        // Evaluate lag 0...maxLagBuckets (mic follows system bleed by 0..100ms).
        // Every active mic bucket must match a strongly attenuated system bleed
        // frame rather than coincidental independent peaks.
        for lag in 0...Self.maxLagBuckets {
            var dot: Float = 0
            var micNormSq: Float = 0
            var sysNormSq: Float = 0
            var alignedCount = 0
            var attenuatedCount = 0
            var sysPeakMatched: Float = 0
            var micPeakMatched: Float = 0

            let allIndices = Set(micMap.keys).union(sysMap.keys.map { $0 + lag })
                .filter { $0 >= startBucket && $0 <= endBucket }
            for idx in allIndices {
                let m = micMap[idx] ?? 0
                let s = sysMap[idx - lag] ?? 0
                dot += m * s
                micNormSq += m * m
                sysNormSq += s * s
                if m >= Self.minimumMicActivityRMS {
                    if s >= Self.minimumSystemBleedRMS {
                        alignedCount += 1
                        if (m / s) < Self.maximumMicToSystemRatio {
                            attenuatedCount += 1
                        }
                        sysPeakMatched = max(sysPeakMatched, s)
                    }
                    micPeakMatched = max(micPeakMatched, m)
                }
            }

            let denom = sqrtf(micNormSq * sysNormSq)
            let cosine = (denom > 1e-9 && dot.isFinite) ? (dot / denom) : 0
            let requiredAligned = micMap.count >= 2 ? max(2, (micMap.count + 1) / 2) : 1

            if alignedCount >= requiredAligned,
               attenuatedCount == micMap.count,
               cosine >= Self.minimumEnvelopeCosine,
               sysPeakMatched >= Self.minimumSystemBleedRMS,
               micPeakMatched > 0,
               (micPeakMatched / sysPeakMatched) < Self.maximumMicToSystemRatio {
                return true
            }
        }
        return false
    }

    func reset() {
        state.withLock { s in
            s.systemBuckets.removeAll(keepingCapacity: false)
            s.micBuckets.removeAll(keepingCapacity: false)
            s.recentSystemUtterances.removeAll(keepingCapacity: false)
        }
    }

    // MARK: - Private

    private func recordEnergy(samples: [Float], uptime: TimeInterval, isSystem: Bool) {
        guard !samples.isEmpty else { return }
        var meanSquare: Float = 0
        vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(samples.count))
        let rms = meanSquare.isFinite && meanSquare > 0 ? sqrtf(meanSquare) : 0
        let bucket = Int64((uptime / Self.bucketSeconds).rounded(.down))
        let minBucket = bucket - Int64(Self.historySeconds / Self.bucketSeconds)

        state.withLock { s in
            if isSystem {
                Self.upsertBucket(&s.systemBuckets, bucket: bucket, rms: rms, minBucket: minBucket)
            } else {
                Self.upsertBucket(&s.micBuckets, bucket: bucket, rms: rms, minBucket: minBucket)
            }
        }
    }

    private static func upsertBucket(
        _ buckets: inout [EnergyBucket],
        bucket: Int64,
        rms: Float,
        minBucket: Int64
    ) {
        if let last = buckets.last, last.bucketIndex == bucket {
            if rms > last.peakRMS {
                buckets[buckets.count - 1] = EnergyBucket(bucketIndex: bucket, peakRMS: rms)
            }
        } else {
            buckets.append(EnergyBucket(bucketIndex: bucket, peakRMS: rms))
        }
        if let firstValid = buckets.firstIndex(where: { $0.bucketIndex >= minBucket }),
           firstValid > 0 {
            buckets.removeFirst(firstValid)
        }
    }
}
