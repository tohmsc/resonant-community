import XCTest
@testable import Resonant

/// French sets `? ! : ;` off with a space; other languages close it up.
final class TextFormatterPunctuationSpacingTests: XCTestCase {

    func testFrenchKeepsTheSpaceBeforeTwoPartMarks() {
        XCTAssertEqual(
            TextFormatter.finalize("Pourquoi ? Parce que  : voilà ! On y va ; d'accord , merci .", language: "fr"),
            "Pourquoi ? Parce que : voilà ! On y va ; d'accord, merci."
        )
        // A mark the model wrote without a space stays that way.
        XCTAssertEqual(TextFormatter.finalize("Pourquoi? Voilà!", language: "fr"), "Pourquoi? Voilà!")
        XCTAssertEqual(TextFormatter.finalize("Pourquoi ?", language: "fr-FR"), "Pourquoi ?")
    }

    func testOtherLanguagesCloseUpBeforePunctuation() {
        for language in ["en", "de", "es", nil] as [String?] {
            XCTAssertEqual(TextFormatter.finalize("Why ? Because : that !", language: language), "Why? Because: that!")
        }
    }

    func testPipelinePassesTheDictationLanguage() {
        let configuration = PostProcessingConfiguration(
            removeFillersEnabled: false,
            removeFalseStartsEnabled: false,
            itnEnabled: false,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: false
        )
        let french = PostProcessingPipeline.run(
            "pourquoi ? parce que c'est important : voilà !",
            configuration: configuration,
            corrections: [],
            language: "fr"
        )
        XCTAssertEqual(french.text, "Pourquoi ? parce que c'est important : voilà !")
        let english = PostProcessingPipeline.run(
            "why ? because it matters : that !",
            configuration: configuration,
            corrections: [],
            language: "en"
        )
        XCTAssertEqual(english.text, "Why? because it matters: that!")
    }
}
