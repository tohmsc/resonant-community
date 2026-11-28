import AppKit
import XCTest
@testable import Resonant

/// Re-splitting runs the decoder emitted without word boundaries: in the
/// dictation's language, with the user's terms, without shredding a genuine
/// word or name, and guided by sub-word timings when they exist.
final class CollapsedRunRepairTests: XCTestCase {

    private static let incidentRun = "Lookatposthoganderrorsandeverythingtoseewherewecanmakeefficienciesandcleanupandallthat"

    private func dictionaryAvailable(_ prefix: String) -> Bool {
        NSSpellChecker.shared.availableLanguages.contains { $0.hasPrefix(prefix) }
    }

    func testIncidentRunSplitsBackIntoItsWordsWithKnownTerm() {
        XCTAssertEqual(
            CollapsedRunRepair.repair(Self.incidentRun + "..", language: "en", knownTerms: ["posthog"]),
            "Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that.."
        )
    }

    func testIncidentRunSplitsWithTheTermWithoutALanguage() {
        XCTAssertEqual(
            CollapsedRunRepair.repair(Self.incidentRun, language: nil, knownTerms: ["posthog"]),
            "Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that"
        )
    }

    func testIncidentRunWithoutTheTermStaysWhole() {
        // "post hog" would need "hog", a three-letter word only the spell
        // checker vouches for. Leaving the run whole is the safe failure:
        // the lint and the longest-token telemetry still report it.
        for language in ["en", nil] as [String?] {
            XCTAssertEqual(CollapsedRunRepair.repair(Self.incidentRun, language: language), Self.incidentRun)
        }
    }

    func testGermanAndSpanishFusedSentencesSplit() throws {
        try XCTSkipUnless(dictionaryAvailable("de") && dictionaryAvailable("es"), "de or es dictionary absent")
        XCTAssertEqual(
            CollapsedRunRepair.repair("Ichwilldasmorgenmitdemteambesprechenundallesaufschreiben", language: "de"),
            "Ich will das morgen mit dem team besprechen und alles aufschreiben"
        )
        XCTAssertEqual(
            CollapsedRunRepair.repair("Quieroquehablemosmañanaconelequipoparaverlostiempos", language: "es"),
            "Quiero que hablemos mañana con el equipo para ver los tiempos"
        )
    }

    func testOtherLatinScriptLanguagesSplit() throws {
        let cases: [(String, String, String)] = [
            ("fr", "Jevoudraisparlerdetoutcelademainavecvous", "Je voudrais parler de tout cela demain avec vous"),
            ("it", "Vorreicheneparlassimodomaniconlasquadra", "Vorrei che ne parlassimo domani con la squadra"),
            ("nl", "Ikwildatwemorgenmethetteampraten", "Ik wil dat we morgen met het team praten"),
            ("pt", "Euqueroquefalemoscomaequipeamanhã", "Eu quero que falemos com a equipe amanhã"),
        ]
        for (language, run, expected) in cases {
            guard dictionaryAvailable(language) else { continue }
            XCTAssertEqual(CollapsedRunRepair.repair(run, language: language), expected, language)
        }
    }

    // MARK: - One language per split

    func testFusedEnglishSplitsWithAndWithoutALanguage() {
        for language in ["en", nil] as [String?] {
            XCTAssertEqual(
                CollapsedRunRepair.repair("Pleasefixtheseissuesnow", language: language),
                "Please fix these issues now"
            )
            XCTAssertEqual(
                CollapsedRunRepair.repair("It needsatitlecalleddistribute. software.", language: language),
                "It needs a title called distribute. software."
            )
        }
    }

    func testEnglishSplitTakesNoGermanWords() {
        // "design er" mixed an English word with the German pronoun "er".
        XCTAssertEqual(CollapsedRunRepair.repair("asaprodesigner"), "as a pro designer")
        XCTAssertEqual(CollapsedRunRepair.repair("asaprodesigner", userLanguages: ["en", "de"]), "as a pro designer")
    }

    func testGermanFusedSentenceStillNeedsItsFunctionWords() throws {
        try XCTSkipUnless(dictionaryAvailable("de"), "de dictionary absent")
        // Without a language the run is tried in each of the user's
        // languages; German judges it by its own, strict rule.
        let run = "Ichwilldasmorgenmitdemteambesprechenundallesaufschreiben"
        let sentence = "Ich will das morgen mit dem team besprechen und alles aufschreiben"
        XCTAssertEqual(CollapsedRunRepair.repair(run, language: "de"), sentence)
        XCTAssertEqual(CollapsedRunRepair.repair(run, userLanguages: ["de"]), sentence)
        XCTAssertEqual(CollapsedRunRepair.repair(run, userLanguages: ["en", "de"]), sentence)
        // Four German words, one function word: a compound, left whole.
        XCTAssertEqual(
            CollapsedRunRepair.repair("Kundenzufriedenheitsumfrage", language: "de"),
            "Kundenzufriedenheitsumfrage"
        )
    }

    func testNameOfThreeContentWordsStaysWhole() {
        let text = "I met the founder of Redbarnstudios yesterday."
        for language in ["en", nil] as [String?] {
            XCTAssertEqual(CollapsedRunRepair.repair(text, language: language), text)
        }
    }

    func testLanguagesThatSplitDifferentlyLeaveTheTokenWhole() throws {
        try XCTSkipUnless(dictionaryAvailable("es"), "es dictionary absent")
        // Each language alone splits the run, but not the same way: which
        // one it was spoken in is a guess, so it stays whole.
        let run = "nomelateno"
        XCTAssertEqual(CollapsedRunRepair.repair(run, userLanguages: ["en"]), "no me late no")
        XCTAssertEqual(CollapsedRunRepair.repair(run, userLanguages: ["es"]), "no me la te no")
        XCTAssertEqual(CollapsedRunRepair.repair(run, userLanguages: ["en", "es"]), run)
        XCTAssertEqual(CollapsedRunRepair.repair(run, userLanguages: ["es", "en"]), run)
    }

    func testWordsAndNamesAreNeverShredded() throws {
        // Each of these once came back in three or more pieces.
        let text = "on the Wednesday, so inaccurate? for Oldendorf, Schlossmacher, Enthropic, heartbeating, independent, installments."
        for language in ["en", nil] as [String?] {
            XCTAssertEqual(CollapsedRunRepair.repair(text, language: language), text)
        }
        try XCTSkipUnless(dictionaryAvailable("de"), "de dictionary absent")
        let german = "ich mache Entwicklung, einen Fragebogen, Strafverfahren und Mittelstand."
        XCTAssertEqual(CollapsedRunRepair.repair(german, language: "de"), german)
    }

    // MARK: - Long words are never split

    /// Long legitimate single words, per language: compounds, long
    /// derivations and product-style names. Each must come through a
    /// sentence unchanged, with its language set and with none.
    static let longWords: [String: [String]] = [
        "de": [
            "Arbeitsunfähigkeitsbescheinigung", "Geschwindigkeitsbegrenzung", "Rechtsschutzversicherung",
            "Krankenversicherungskarte", "Datenschutzgrundverordnung", "Bundesverfassungsgericht",
            "Lebensmitteleinzelhandel", "Wahrscheinlichkeitsrechnung", "Sehenswürdigkeiten",
            "Verantwortungsbewusstsein", "Unabhängigkeitserklärung", "Aufenthaltsgenehmigung",
            "Steuererklärung", "Mitarbeitergespräch", "Kundenzufriedenheit", "Projektmanagement",
            "Softwareentwicklung", "Benutzeroberfläche", "Zusammenarbeit", "Haftpflichtversicherung",
            "Krankenversicherung", "Lebensversicherung", "Kündigungsfrist", "Arbeitsvertrag",
            "Betriebskostenabrechnung", "Nebenkostenabrechnung", "Vorstellungsgespräch",
            "Bewerbungsunterlagen", "Gehaltsabrechnung", "Personalabteilung", "Geschäftsführer",
            "Geschäftsführung", "Unternehmensberatung", "Wirtschaftsprüfer", "Steuerberater",
            "Umsatzsteuer", "Mehrwertsteuer", "Einkommensteuer", "Rentenversicherung",
            "Arbeitslosengeld", "Krankenschwester", "Hausarztpraxis", "Notaufnahme", "Rettungswagen",
            "Feuerwehrmann", "Polizeibeamter", "Staatsanwaltschaft", "Bundesregierung", "Bundeskanzler",
            "Landtagswahl", "Bürgermeister", "Stadtverwaltung", "Straßenbahnhaltestelle", "Hauptbahnhof",
            "Fahrkartenautomat", "Autobahnauffahrt", "Verkehrsunfall", "Führerscheinprüfung",
            "Parkplatzsuche", "Weihnachtsfeier", "Geburtstagsfeier", "Urlaubsantrag", "Sommerferien",
            "Wochenendausflug", "Kindergarten", "Grundschule", "Hausaufgaben", "Klassenarbeit",
            "Abiturprüfung", "Studienplatz", "Universitätsbibliothek", "Forschungsprojekt",
            "Doktorarbeit", "Abschlussarbeit", "Bachelorarbeit", "Masterstudium", "Lehrveranstaltung",
            "Vorlesungsverzeichnis", "Telefonnummer", "Internetverbindung", "Passwortänderung",
            "Benutzerkonto", "Datenbankabfrage", "Programmiersprache", "Entwicklungsumgebung",
            "Fehlermeldung", "Sicherheitslücke", "Betriebssystem", "Arbeitsspeicher", "Bildschirmauflösung",
            "Tastenkombination", "Kundenservice", "Kundenbetreuung", "Kundenzufriedenheitsumfrage",
            "Marktforschung", "Werbekampagne", "Öffentlichkeitsarbeit", "Pressemitteilung",
            "Jahresabschluss", "Quartalszahlen", "Geschäftsbericht", "Aufsichtsrat", "Hauptversammlung",
            "Aktiengesellschaft", "Handelsregister", "Insolvenzverfahren", "Strafverfahren",
            "Rechtsanwaltskanzlei", "Gerichtsverhandlung", "Schadensersatz", "Versicherungsnehmer",
            "Wohnungsbesichtigung", "Eigentumswohnung", "Einfamilienhaus", "Badezimmer", "Schlafzimmer",
            "Kühlschrank", "Waschmaschine", "Geschirrspüler", "Staubsauger", "Lebensmittel",
            "Einkaufszentrum", "Frühstücksbuffet", "Mittagspause", "Kaffeemaschine", "Schokoladenkuchen",
            "Gemüsesuppe", "Sonnenuntergang", "Wettervorhersage", "Regenschirm", "Klimawandel",
            "Umweltschutz", "Energiewende", "Windkraftanlage", "Nachhaltigkeit", "Gesundheitswesen",
            "Pflegeversicherung", "Fußballmannschaft", "Weltmeisterschaft", "Fitnessstudio",
            "Möglichkeiten", "Verantwortung", "Zusammenhang", "Unterstützung", "Rückmeldung",
            "Besprechungsraum", "Terminvereinbarung", "Arbeitszeiterfassung", "Überstunden",
            "Teambesprechung", "Projektleiter", "Abteilungsleiter", "Vertriebsmitarbeiter",
            "Ansprechpartner", "Mitarbeiterbefragung", "Produktentwicklungsabteilung",
            "Softwareentwicklungsteam", "Datenschutzerklärung", "Überweisungsauftrag",
            "Kreditkartenabrechnung", "Donaudampfschifffahrtsgesellschaft", "Schwarzwaldklinik",
            "Steuerberaterkanzlei", "Rindfleischetikettierungsüberwachungsaufgabenübertragungsgesetz",
        ],
        "nl": [
            "vergaderingsverslag", "arbeidsongeschiktheidsverzekering", "verantwoordelijkheid",
            "ziektekostenverzekering", "zorgverzekeraar", "ziekenhuisopname", "gemeenteraadsverkiezingen",
            "klanttevredenheidsonderzoek", "belastingaangifte", "woningbouwvereniging",
            "ontwikkelingssamenwerking", "werkgeversverklaring", "sollicitatiegesprek", "kinderopvangtoeslag",
        ],
        "sv": [
            "arbetsförmedlingen", "sjukförsäkring", "försäkringskassan", "arbetsmiljöverket",
            "utvecklingsavdelningen", "kundtjänstmedarbetare", "hållbarhetsrapport", "järnvägsstation",
            "förskolelärare", "ansvarsfördelning",
        ],
        "fi": [
            "työttömyyskorvaushakemus", "sairaanhoitajaopiskelija", "asiakastyytyväisyyskysely",
            "lentokonesuihkuturbiinimoottoriapumekaanikko", "kansallisteatteri",
            "terveydenhuoltojärjestelmä", "ammattikorkeakoulu",
        ],
        "en": [
            "internationalization", "counterintuitive", "responsibilities", "misunderstanding",
            "telecommunications", "characteristically", "incomprehensibility", "uncharacteristically",
            "disproportionately", "interdisciplinary", "establishmentarianism", "electroencephalography",
            "overwhelmingly", "notwithstanding", "nevertheless", "straightforward", "troubleshooting",
            "underestimated", "entrepreneurship", "accountability", "cybersecurity", "infrastructure",
            "implementation", "documentation", "configuration", "authentication", "transcriptions",
            "heartbeating", "installments", "Schlossmacher",
            // Product-style names.
            "Brightlinesolutions", "Greenvalleyfarms", "Supercenter", "Mailchimp", "Typefully",
            "Cloudflare", "Salesforce", "Squarespace", "Bestcoffeeshop", "Northwindtraders",
            "Bluehorizonconsulting", "Sunsetboulevardrealty",
        ],
        "fr": [
            "anticonstitutionnellement", "développement", "renseignements", "gouvernementales",
            "internationalisation", "responsabilités", "particulièrement", "malheureusement",
        ],
        "es": [
            "electroencefalografista", "responsabilidades", "desafortunadamente", "internacionalización",
            "aproximadamente", "establecimientos", "independientemente",
        ],
        "it": [
            "precipitevolissimevolmente", "sfortunatamente", "internazionalizzazione", "particolarmente",
            "organizzazione", "responsabilità",
        ],
        "pt": [
            "responsabilidades", "desenvolvimento", "inconstitucionalissimamente", "aproximadamente",
            "funcionalidades", "infelizmente",
        ],
    ]

    /// A sentence around the word, in its language.
    static func sentence(around word: String, language: String) -> String {
        switch language {
        case "de": return "Das ist die \(word) von heute"
        case "nl": return "Dit is de \(word) van vandaag"
        case "sv": return "Det här är \(word) för i dag"
        case "fi": return "Tämä on \(word) tänään"
        case "fr": return "C'est le \(word) du jour"
        case "es": return "Esto es la \(word) de hoy"
        case "it": return "Questa è la \(word) di oggi"
        case "pt": return "Esta é a \(word) de hoje"
        default: return "This is the \(word) for today"
        }
    }

    func testCorpusHoldsOverOneHundredFiftyLongWords() {
        XCTAssertGreaterThanOrEqual(Self.longWords.values.map(\.count).reduce(0, +), 150)
        XCTAssertGreaterThanOrEqual(Self.longWords["de"]?.count ?? 0, 100)
    }

    func testLongWordsAreNeverSplit() {
        var split: [String] = []
        for (language, words) in Self.longWords {
            for word in words {
                let text = Self.sentence(around: word, language: language)
                for candidate in [language, nil] as [String?] {
                    let repaired = CollapsedRunRepair.repair(text, language: candidate, knownTerms: [])
                    if repaired != text { split.append("[\(candidate ?? "nil")] \(repaired)") }
                }
            }
        }
        XCTAssertEqual(split, [])
    }

    func testLongWordsSurviveThePipeline() {
        let configuration = PostProcessingConfiguration(
            removeFillersEnabled: true, removeFalseStartsEnabled: true, itnEnabled: true,
            autoPunctuationEnabled: true, bulletPointsEnabled: true
        )
        var lost: [String] = []
        for (language, words) in Self.longWords {
            for word in words {
                let text = Self.sentence(around: word, language: language)
                for candidate in [language, nil] as [String?] {
                    let result = PostProcessingPipeline.run(
                        text, configuration: configuration, corrections: [], language: candidate
                    )
                    if !result.text.contains(word) { lost.append("[\(candidate ?? "nil")] \(result.text)") }
                }
            }
        }
        XCTAssertEqual(lost, [])
    }

    func testTimingsDecideWhereWordsEnd() {
        // Both splits are real words; the decoder's pieces say which it was.
        XCTAssertEqual(CollapsedRunRepair.repair("thisisnowhere", language: "en"), "this is no where")
        let pieces = [
            TranscriptTokenTiming(token: "\u{2581}this", startTime: 0, endTime: 0.2),
            TranscriptTokenTiming(token: "is", startTime: 0.2, endTime: 0.3),
            TranscriptTokenTiming(token: "nowhere", startTime: 0.3, endTime: 0.6),
        ]
        XCTAssertEqual(CollapsedRunRepair.repair("thisisnowhere", language: "en", timings: pieces), "this is nowhere")
    }

    func testTimingsThatCannotSplitFallBackToTheLexicon() {
        // Pieces that do not end where words end do not block the split.
        let pieces = [
            TranscriptTokenTiming(token: "\u{2581}I", startTime: 0, endTime: 0.1),
            TranscriptTokenTiming(token: "propo", startTime: 0.1, endTime: 0.3),
            TranscriptTokenTiming(token: "sedit", startTime: 0.3, endTime: 0.5),
            TranscriptTokenTiming(token: "to", startTime: 0.5, endTime: 0.6),
        ]
        XCTAssertEqual(CollapsedRunRepair.repair("Iproposeditto", language: "en", timings: pieces), "I proposed it to")
    }

    // MARK: - Addresses

    static let addresses = [
        "johnsmithdesign@gmail.com", "greenvalleyfarms.com", "www.greenvalleyfarms.com",
        "jonathanalexandersmithson@example.co.uk", "https://notion.so/teamroadmapplanning",
        "github.com/anthropics/claudecode", "#throwbackthursday", "@johnsmithdesign",
        "~/Documents/quarterlyreportfinal.pdf", "quarterlyreportfinal.pdf", "is_user_loggedin",
        "sendthesameemailtoasa@growthfarm.com",
    ]

    /// `token` with its first run of six or more letters cut in three by
    /// spaces, as a stage that shredded it would leave it.
    static func shred(_ token: String) -> String {
        let characters = Array(token)
        var start = 0
        while start < characters.count {
            guard characters[start].isLetter else { start += 1; continue }
            var end = start
            while end < characters.count, characters[end].isLetter { end += 1 }
            if end - start >= 6 {
                let third = (end - start) / 3
                var result = characters
                result.insert(" ", at: start + 2 * third)
                result.insert(" ", at: start + third)
                return String(result)
            }
            start = end
        }
        return token
    }

    func testAddressesAreNeverSegmented() {
        for address in Self.addresses {
            let text = "Please use \(address) for this."
            for language in ["en", "de", nil] as [String?] {
                XCTAssertEqual(CollapsedRunRepair.repair(text, language: language), text, address)
            }
        }
    }

    func testProseFusedInFrontOfAnEmailIsSplitOffTheAddress() {
        XCTAssertEqual(
            CollapsedRunRepair.repair("Iwanttousemyemail@example.com", language: "en"),
            "I want to use my email@example.com"
        )
        // A name in front of the "@" is not prose: no function words.
        XCTAssertEqual(
            CollapsedRunRepair.repair("johnsmithdesign@gmail.com", language: "en"),
            "johnsmithdesign@gmail.com"
        )
    }

    func testTermIsNeverSplitInAnySentence() {
        let text = "I work at Greenvalleyfarms and Brightlinesolutions."
        let terms = ["Greenvalleyfarms", "Brightlinesolutions"]
        for language in ["en", nil] as [String?] {
            XCTAssertEqual(CollapsedRunRepair.repair(text, language: language, knownTerms: terms), text)
            XCTAssertEqual(CollapsedRunRepair.repair(text, language: language), text)
        }
    }

    func testLanguageWithoutADictionaryIsLeftAlone() {
        // Croatian has no macOS spell dictionary; English must not judge it.
        let fused = "Ovojenajboljerješenjezanaštim"
        XCTAssertEqual(CollapsedRunRepair.repair(fused, language: "hr"), fused)
    }

    func testScriptsWithoutSpacesAreLeftAlone() {
        let japanese = "今日はとても良い天気なので公園に散歩に行きましょう"
        XCTAssertEqual(CollapsedRunRepair.repair(japanese), japanese)
    }

    func testUnsplittableLongRunIsCountedNotInvented() {
        // No split covers every letter: the token stays, and the lint and
        // the longest-token telemetry report it.
        let run = "Schaudirqwxposthogzzundfehlerqqundallesvwanderegenau"
        XCTAssertEqual(CollapsedRunRepair.repair(run, language: "en"), run)
        XCTAssertGreaterThan(
            WordBoundaryGuard.longestSpacedScriptLetterToken(in: run),
            SpellCheckSerialization.maximumCheckableWordLength
        )
        let lint = DictationQualityLint.evaluate(
            originalTranscript: run,
            candidateText: run,
            profile: .default,
            appKey: nil,
            surfaceKind: nil
        )
        XCTAssertTrue(lint.issues.contains(.collapsedWordRun))
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(run.count), "40-59")
    }
}
