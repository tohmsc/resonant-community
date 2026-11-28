import XCTest
@testable import Resonant

final class QuestionInferencePerformanceTests: XCTestCase {
    /// A long multi-paragraph dictation, the way smart spacing sees the
    /// previous delivery (APPLE-IOS-YZ). Ordinary periods must not make the
    /// classification quadratic in the text length.
    private func longDictation(sentences: Int) -> String {
        let base = [
            "We shipped the new onboarding flow to everyone this morning.",
            "Dr. Patel asked whether the U.S. numbers include the trial accounts.",
            "Can you send me the updated deck before the call?",
            "The metrics look good, e.g. activation is up and churn is flat.",
            "I think we should keep the old pricing for now.",
        ]
        return (0..<sentences).map { base[$0 % base.count] }.joined(separator: " ")
    }

    func testTrailingPeriodStateOfLongDictationIsFast() {
        // Debug build on an M-series Mac: 600 sentences took 36 s before the
        // fix and 1.3 s after. 300 sentences took about 9 s before, so this
        // bound catches the quadratic path with room for slower CI machines.
        let text = longDictation(sentences: 300)
        let start = Date()
        let state = TextFormatter.ordinaryTrailingPeriodState(in: text)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(state, .present)
        XCTAssertLessThan(elapsed, 3.0, "took \(elapsed) s")
    }

    func testFinalSentenceOfLongTextMatchesShortText() {
        let tail = "Dr. Patel asked whether the U.S. numbers include the trial accounts."
        let long = longDictation(sentences: 200) + " " + tail
        XCTAssertEqual(QuestionInference.finalSemanticSentence(in: long), tail)
        XCTAssertEqual(QuestionInference.semanticSentences(in: longDictation(sentences: 5)).count, 5)
    }
}
