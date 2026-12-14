import Foundation

/// Inspects the recent tail of live utterances for reciprocal human farewells
/// vs. technical-drop / reconnect cues. Never terminates a meeting alone; feeds
/// `MeetingAutoStopEvaluator` to accelerate clean exits and hold accidents.
enum MeetingTranscriptClosureDetector {

    struct Assessment: Equatable, Sendable {
        let hasMutualFarewell: Bool
        let hasSingleFarewell: Bool
        let hasGlitchVeto: Bool
        let secondsSinceFarewell: TimeInterval?

        static let empty = Assessment(
            hasMutualFarewell: false,
            hasSingleFarewell: false,
            hasGlitchVeto: false,
            secondsSinceFarewell: nil
        )
    }

    private static let maxFarewellWordCount = 14

    private static let glitchVetoPhrases: [String] = [
        "can you hear me",
        "you froze",
        "youre frozen",
        "you are frozen",
        "breaking up",
        "cutting out",
        "let me rejoin",
        "ill rejoin",
        "i will rejoin",
        "rejoining",
        "my audio died",
        "lost audio",
        "switching headphones",
        "airpods died",
        "hold on one sec",
        "one second",
        "be right back",
        "brb",
        "connection dropped",
    ]

    private static let antiFarewellGuardPhrases: [String] = [
        "before we say bye",
        "dont say bye",
        "do not say bye",
        "not goodbye",
        "almost forgot",
    ]

    private static let farewellPhrases: [String] = [
        "good bye",
        "bye bye",
        "see you",
        "see ya",
        "talk soon",
        "talk to you",
        "take care",
        "have a good one",
        "have a good day",
        "have a great day",
        "have a good weekend",
        "have a nice day",
        "good night",
        "thanks everyone",
        "thank you everyone",
        "gotta run",
        "catch you later",
        "speak soon",
        "talk later",
    ]

    private static let farewellWordSet: Set<String> = [
        "bye",
        "goodbye",
        "ciao",
        "cheers",
        "goodnight",
    ]

    static func assess(
        utterances: [MeetingUtterance],
        now: Date = Date(),
        windowSeconds: TimeInterval = 25,
        mutualTurnGapSeconds: TimeInterval = 12
    ) -> Assessment {
        var youFarewellDates: [Date] = []
        var remoteFarewellDates: [Date] = []
        var latestFarewellDate: Date?
        var hasGlitchVeto = false

        for utterance in utterances {
            let age = now.timeIntervalSince(utterance.timestamp)
            guard age >= -2, age <= windowSeconds else {
                continue
            }

            let normalized = normalize(utterance.text)
            guard !normalized.isEmpty else {
                continue
            }

            if containsPhrase(normalized, phrases: glitchVetoPhrases) {
                hasGlitchVeto = true
            }

            guard isFarewellText(normalized) else {
                continue
            }

            if utterance.speaker == .you {
                youFarewellDates.append(utterance.timestamp)
            } else {
                remoteFarewellDates.append(utterance.timestamp)
            }
            if let existing = latestFarewellDate {
                if utterance.timestamp > existing {
                    latestFarewellDate = utterance.timestamp
                }
            } else {
                latestFarewellDate = utterance.timestamp
            }
        }

        let hasAnyFarewell = !youFarewellDates.isEmpty || !remoteFarewellDates.isEmpty
        var hasReciprocalTurn = false
        if !hasGlitchVeto && !youFarewellDates.isEmpty && !remoteFarewellDates.isEmpty {
            for youDate in youFarewellDates {
                if remoteFarewellDates.contains(where: { abs(youDate.timeIntervalSince($0)) <= mutualTurnGapSeconds }) {
                    hasReciprocalTurn = true
                    break
                }
            }
        }

        let secondsSinceFarewell = latestFarewellDate.map { max(0, now.timeIntervalSince($0)) }
        return Assessment(
            hasMutualFarewell: hasReciprocalTurn,
            hasSingleFarewell: hasAnyFarewell && !hasReciprocalTurn,
            hasGlitchVeto: hasGlitchVeto,
            secondsSinceFarewell: secondsSinceFarewell
        )
    }

    private static func isFarewellText(_ normalized: String) -> Bool {
        let words = normalized.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= maxFarewellWordCount else {
            return false
        }
        if containsPhrase(normalized, phrases: antiFarewellGuardPhrases) {
            return false
        }
        if containsPhrase(normalized, phrases: farewellPhrases) {
            return true
        }
        return words.contains { farewellWordSet.contains($0) }
    }

    private static func containsPhrase(_ normalized: String, phrases: [String]) -> Bool {
        let padded = " \(normalized) "
        return phrases.contains { padded.contains(" \($0) ") }
    }

    private static func normalize(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpace = false

        for scalar in text.lowercased().unicodeScalars {
            if scalar == "'" || scalar == "\u{2019}" {
                continue
            }
            if CharacterSet.alphanumerics.contains(scalar) {
                if pendingSpace && !result.isEmpty {
                    result.append(" ")
                }
                pendingSpace = false
                result.unicodeScalars.append(scalar)
            } else {
                pendingSpace = true
            }
        }
        return result
    }
}
