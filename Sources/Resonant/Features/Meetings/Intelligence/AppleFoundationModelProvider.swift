import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional macOS 26+ on-device Apple Intelligence refinement layer.
/// Gracefully returns `nil` on earlier macOS versions or when Apple Intelligence is unavailable.
enum AppleFoundationModelProvider {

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

    static func cleanupDictation(
        transcript: String,
        contextHint: String?,
        dictionaryTerms: [String]
    ) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            var parts: [String] = []
            if let contextHint, !contextHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("Context: \(contextHint)")
            }
            if !dictionaryTerms.isEmpty {
                parts.append("Preferred terms/spellings: \(dictionaryTerms.prefix(40).joined(separator: ", "))")
            }
            parts.append("Raw dictation:\n\(transcript)")
            return await generateText(
                instructions: "Clean up dictated speech punctuation, capitalization, paragraphing, and obvious speech-to-text typos. Keep the exact meaning, tone, facts, numbers, and names intact. Output ONLY the cleaned dictation text with no quotes, markdown wrapper, or preamble.",
                prompt: parts.joined(separator: "\n\n")
            )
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
            - Keep existing [MM:SS] timestamp citations accurate and preserve action item checkboxes (- [ ]).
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
