import AppKit
import XCTest
@testable import Resonant

final class SpellCheckSerializationTests: XCTestCase {
    override func setUp() {
        super.setUp()
        SpellCheckSerialization.resetRememberedAnswers()
    }

    func testRememberedAnswersMatchTheSpellChecker() {
        let words = ["transcription", "trans", "cription", "the", "gotoforatest", "Ar", "ar"]
        for language in [nil, "en"] as [String?] {
            for word in words {
                let direct = Self.directAnswer(word, language: language)
                // Asked twice: the first answer comes from the spell server,
                // the second from memory.
                XCTAssertEqual(SpellCheckSerialization.isSpelledCorrectly(word, language: language), direct)
                XCTAssertEqual(SpellCheckSerialization.isSpelledCorrectly(word, language: language), direct)
            }
        }
    }

    func testDominantLanguageIsStableAcrossReuse() {
        let english = "please send the report to the whole team before lunch tomorrow"
        let german = "bitte schicke den Bericht vor dem Mittagessen an das ganze Team"
        let first = SpellCheckSerialization.dominantLanguage(of: english)
        _ = SpellCheckSerialization.dominantLanguage(of: german)
        let again = SpellCheckSerialization.dominantLanguage(of: english)
        XCTAssertEqual(first?.language, .english)
        XCTAssertEqual(again?.language, first?.language)
        XCTAssertEqual(again?.confidence, first?.confidence)
        XCTAssertEqual(SpellCheckSerialization.dominantLanguage(of: german)?.language, .german)
    }

    /// Post-processing runs off the main actor, so several pipelines can ask
    /// at once while answers are being forgotten underneath them.
    func testConcurrentPipelinesAgreeWithSerialRuns() async {
        let transcripts = [
            "so i was thinking we could trans cription the every thing meeting notes",
            "send it to s Sarah at mail@example. com before the dead line tomorrow",
            "Iwanttousemyemail for the newsletter and thenwecantalk about pricing",
            "bitte schicke den Bericht vor dem Mittagessen an das ganze Team",
            "the diarization model needs reprompting after t rans format i on",
        ]
        let configuration = DictationReplayHarness.defaultConfiguration
        let expected = transcripts.map {
            PostProcessingPipeline.run($0, configuration: configuration, corrections: []).text
        }

        await withTaskGroup(of: Bool.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var allMatch = true
                    for round in 0..<40 {
                        if (worker + round) % 7 == 0 { SpellCheckSerialization.resetRememberedAnswers() }
                        let index = (worker + round) % transcripts.count
                        let output = PostProcessingPipeline.run(
                            transcripts[index], configuration: configuration, corrections: []
                        ).text
                        if output != expected[index] { allMatch = false }
                    }
                    return allMatch
                }
            }
            for await matched in group { XCTAssertTrue(matched) }
        }
    }

    private static func directAnswer(_ word: String, language: String?) -> Bool {
        SpellCheckSerialization.lock.withLock {
            let range: NSRange
            if let language {
                range = NSSpellChecker.shared.checkSpelling(
                    of: word, startingAt: 0, language: language, wrap: false,
                    inSpellDocumentWithTag: 0, wordCount: nil
                )
            } else {
                range = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0)
            }
            return range.location == NSNotFound
        }
    }
}
