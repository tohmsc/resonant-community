import XCTest
@testable import Resonant

final class TopicsTemplateTests: XCTestCase {
    func testTopicsIsTheDefaultAndLetsTheModelNameHeadings() {
        let topics = MeetingTemplate.builtInTemplates[0]
        XCTAssertEqual(topics.id, MeetingTemplate.topicsTemplateID)
        XCTAssertTrue(topics.usesTopicHeadings)
        XCTAssertTrue(topics.promptHeadingRule.contains("named after the topic"))
        XCTAssertTrue(topics.promptHeadingRule.contains("\"Next Steps\""), "ends with the fixed Next Steps heading")
        XCTAssertFalse(topics.promptHeadingRule.contains("Output ONLY"))

        let general = MeetingTemplate.builtInTemplates.first { $0.id == "default" }!
        XCTAssertFalse(general.usesTopicHeadings)
        XCTAssertTrue(general.promptHeadingRule.contains("Output ONLY the listed template section headings"))
    }

    func testOfflineSynthesisStillRendersForTopics() {
        let notes = LocalMeetingNoteSynthesizer.synthesize(.init(
            title: "Pricing",
            humanNotes: "send the deck to Sara by Friday",
            transcriptLines: [
                MeetingTranscriptLine(speakerLabel: "Ana", text: "We agreed the price is 40 dollars per seat for the pilot.", offsetSeconds: 10),
                MeetingTranscriptLine(speakerLabel: "You", text: "I will send the deck to Sara by Friday.", offsetSeconds: 70),
            ],
            template: MeetingTemplate.builtInTemplates[0]
        ))
        XCTAssertTrue(notes.markdown.contains("## Next Steps"), notes.markdown)
    }
}
