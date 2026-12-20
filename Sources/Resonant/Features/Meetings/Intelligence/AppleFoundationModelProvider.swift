import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional macOS 26+ on-device Apple Intelligence refinement layer.
/// Gracefully returns `nil` on earlier macOS versions or when Apple Intelligence is unavailable.
enum AppleFoundationModelProvider {

    static let dictationCleanupInstructions = CloudProcessingSupport.directAICleanupInstruction

    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    static var unavailableReason: String? {
        if isAvailable { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return "Enable Apple Intelligence in System Settings › Apple Intelligence & Siri."
        }
        #endif
        return "Requires macOS 26 with Apple Intelligence."
    }

    /// Prewarms a single standby dictation-cleanup session so the first
    /// dictation after launch does not pay FoundationModels cold initialization.
    static func prewarmDictationCleanup() async {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            await DictationSessionStore.shared.prewarmIfNeeded()
        }
        #endif
    }

    static func cleanupDictation(
        transcript: String,
        contextHint: String?,
        dictionaryTerms: [String],
        styleInstruction: String? = nil,
        polishLevel: DictationPolishLevel = .clean,
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile = .default,
        shouldReplenish: (@Sendable () async -> Bool)? = nil
    ) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            let prompt = AIEngineService.directCleanupUserPrompt(
                transcript: transcript,
                contextHint: contextHint,
                dictionaryTerms: dictionaryTerms,
                styleInstruction: styleInstruction
            )
            if polishLevel == .polished || cleanupProfile == .emailFull {
                return await generateText(
                    instructions: CloudProcessingSupport.directAICleanupPrompt(
                        for: polishLevel,
                        profile: cleanupProfile
                    ),
                    prompt: prompt
                )
            }
            return await generateDictationCleanup(
                prompt: prompt,
                shouldReplenish: shouldReplenish
            )
        }
        #endif
        return nil
    }

    static func generateDictationCleanup(
        prompt: String,
        shouldReplenish: (@Sendable () async -> Bool)? = nil
    ) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard !Task.isCancelled, SystemLanguageModel.default.availability == .available else { return nil }
            let box = await DictationSessionStore.shared.takeOrCreate()
            defer {
                Task.detached(priority: .utility) {
                    if let shouldReplenish {
                        let shouldContinue = await shouldReplenish()
                        guard shouldContinue else { return }
                    }
                    await DictationSessionStore.shared.prewarmIfNeeded()
                }
            }
            guard !Task.isCancelled else { return nil }
            do {
                let response = try await box.session.respond(to: prompt)
                let cleaned = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    static func generateText(instructions: String, prompt: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            do {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt)
                let cleaned = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    static func enhanceNotes(
        title: String,
        humanNotes: String,
        localDraft: String,
        template: MeetingTemplate,
        transcriptExcerpt: String
    ) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            let sectionsList = template.promptSectionList
            let prompt = """
            Refine the following meeting notes into crisp, clear markdown following the template sections below.
            Rules:
            - Output ONLY raw Markdown starting immediately with the first '##' heading; never add conversational preambles (such as "Sure, here are...") or closing follow-up questions.
            - Treat the human-written jottings as primary bold anchors; never contradict them.
            - Include every decision, update, blocker, question, and action item from Human notes directly inside the matching template section; never omit them.
            \(template.promptHeadingRule)
            - Never write dangling cross-references to omitted or unrendered sections (such as "covered above" or "anchored notes above"). Every section must be self-contained.
            - Keep existing [MM:SS] timestamp citations accurate.
            - For action items: extract ONLY genuine future commitments or tasks (skip small talk, hypotheticals, and completed past updates), start each task with an imperative verb, keep it self-contained, deduplicate across notes and transcript, and format as `- [ ] Owner — Task (due timing) [MM:SS]` (omitting `Owner — ` if unknown and `(due ...)` if unstated; never add a bold topic lead-in). Do not copy non-commitment bullets or checkboxes from the draft; if none exist, write `*No action items.*`.
            - Do not invent facts absent from the notes or transcript excerpt.

            Meeting title: \(title)
            Template: \(template.name)
            Sections:
            \(sectionsList)

            Human notes:
            \(humanNotes.isEmpty ? "(None written)" : humanNotes)

            On-device baseline draft:
            \(localDraft)

            Transcript context excerpt:
            \(String(transcriptExcerpt.prefix(6_000)))
            """
            do {
                let session = LanguageModelSession(
                    instructions: "You write concise, accurate, Granola-style structured meeting notes. Output ONLY the raw Markdown document starting directly with the first '##' section heading. Never add conversational introductions, explanations, or closing follow-up questions."
                )
                let response = try await session.respond(to: prompt)
                let cleaned = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    static func answerQuestion(
        question: String,
        title: String,
        humanNotes: String,
        relevantExcerpt: String
    ) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            let prompt = """
            Answer the user's question about the meeting "\(title)" using ONLY the notes and transcript excerpts below.
            Cite speakers and [MM:SS] timestamps when available. If not mentioned, say so plainly.

            Question: \(question)

            Human notes:
            \(humanNotes.isEmpty ? "(None)" : humanNotes)

            Relevant transcript excerpts:
            \(String(relevantExcerpt.prefix(6_000)))
            """
            do {
                let session = LanguageModelSession(
                    instructions: "You answer meeting questions accurately and concisely using only grounded evidence."
                )
                let response = try await session.respond(to: prompt)
                let cleaned = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
private final class UncheckedSessionBox: @unchecked Sendable {
    let session: LanguageModelSession

    init(_ session: LanguageModelSession) {
        self.session = session
    }
}

@available(macOS 26.0, *)
private actor DictationSessionStore {
    static let shared = DictationSessionStore()
    private var standby: UncheckedSessionBox?

    func prewarmIfNeeded() {
        guard standby == nil, SystemLanguageModel.default.availability == .available else { return }
        let session = LanguageModelSession(
            instructions: AppleFoundationModelProvider.dictationCleanupInstructions
        )
        session.prewarm()
        standby = UncheckedSessionBox(session)
    }

    func takeOrCreate() -> UncheckedSessionBox {
        if let existing = standby {
            standby = nil
            return existing
        }
        return UncheckedSessionBox(
            LanguageModelSession(
                instructions: AppleFoundationModelProvider.dictationCleanupInstructions
            )
        )
    }
}
#endif
