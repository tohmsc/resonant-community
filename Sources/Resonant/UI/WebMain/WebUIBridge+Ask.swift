import Foundation
import SwiftData

/// Live & post-meeting Ask for the meeting detail page, meeting panel, and companion.
/// Always builds grounded timestamp citations on-device via `LocalMeetingQAEngine`,
/// then upgrades answers with Apple Intelligence, Local AI, BYOK, or opt-in
/// Subscription CLI when configured.
extension WebUIBridge {

    struct AskRecipe: Encodable, Equatable {
        let id: String
        let title: String
        var prompt: String? = nil
        var isBuiltIn: Bool? = nil
    }

    struct AskCitation: Encodable, Equatable {
        let seconds: Double
        let speaker: String
        let excerpt: String
    }

    struct AskAnswer: Encodable, Equatable {
        let question: String
        let answer: String
        let citations: [AskCitation]
        var engine: String? = nil
    }

    /// The quick asks shown as one-tap prompts, in #129's order.
    static let askRecipes: [MeetingAskRecipe] = [.whatDidIMiss, .summarizeKeyDecisions, .extractActionItems, .objectionsAndRisks]

    static func answer(question: String, recipeID: String?, context: LocalMeetingQAEngine.Context) -> AskAnswer {
        let recipe = recipeID.flatMap(MeetingAskRecipe.init(rawValue:))
        let result = LocalMeetingQAEngine.answer(question: recipe?.prompt ?? question, recipe: recipe, context: context)
        return AskAnswer(
            question: recipe?.title ?? question,
            answer: result.answer,
            citations: result.citations.map { AskCitation(seconds: $0.timestampSeconds, speaker: $0.speakerLabel, excerpt: $0.excerpt) },
            engine: "On-device"
        )
    }

    private struct AskParams: Decodable {
        var question: String?
        var recipe: String?
        var meetingId: String?
    }

    private struct SavedMeetingAskRow: Sendable {
        let title: String
        let startedAt: Date
        let durationSeconds: TimeInterval
        let attendees: [String]
        let humanNotes: String
        let enhancedNotes: String?
        let bookmarks: [MeetingBookmark]
        let screenScenes: [MeetingScreenScene]
        let markdownPath: String?
        let refinedTranscriptPath: String?
        let isActive: Bool
    }

    static func buildAskPrompt(
        question: String,
        context: LocalMeetingQAEngine.Context,
        citationsText: String
    ) -> String {
        var promptParts: [String] = [
            "Meeting: \(context.title)",
            "Question: \(question)",
        ]
        if !context.humanNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            promptParts.append("Human notes:\n\(context.humanNotes)")
        }
        if let enhanced = context.enhancedNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !enhanced.isEmpty {
            promptParts.append("Enhanced notes:\n\(String(enhanced.prefix(4_000)))")
        }
        if !citationsText.isEmpty {
            promptParts.append("Top grounded excerpts:\n\(citationsText)")
        }
        if !context.screenScenes.isEmpty {
            let interleaved = MeetingScreenContextAnalyzer.formatInterleavedContext(
                lines: context.transcriptLines,
                scenes: context.screenScenes,
                maxChars: 14_000
            )
            if !interleaved.isEmpty {
                promptParts.append("Transcript and shared screens:\n\(interleaved)")
            }
        } else {
            let transcriptExcerpt = context.transcriptLines
                .map { "[\($0.formattedTimestamp)] \($0.speakerLabel): \($0.text)" }
                .joined(separator: "\n")
            if !transcriptExcerpt.isEmpty {
                promptParts.append("Transcript:\n\(String(transcriptExcerpt.prefix(14_000)))")
            }
        }
        return promptParts.joined(separator: "\n\n")
    }

    func handleAsk(params: [String: Any]) async throws -> AskAnswer {
        let appState = try requireAppState()
        let p = try BridgeParams.decode(AskParams.self, from: params)
        let rawQuestion = (p.question ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let recipeID = p.recipe?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        guard !rawQuestion.isEmpty || recipeID != nil else {
            throw BridgeError(errorDescription: "Type a question.")
        }

        let context: LocalMeetingQAEngine.Context
        if let meetingIDRaw = p.meetingId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !meetingIDRaw.isEmpty {
            guard let uuid = UUID(uuidString: meetingIDRaw) else {
                throw BridgeError(errorDescription: "Unknown meeting id.")
            }
            context = try await savedMeetingContext(id: uuid, appState: appState)
        } else {
            guard let manager = appState.meetingRecorderManager, manager.isRecording else {
                throw BridgeError(errorDescription: "Ask works while a meeting is recording.")
            }
            let startedAt = appState.meetingCompanionState.startedAt ?? Date()
            context = LocalMeetingQAEngine.Context(
                title: appState.meetingCompanionState.title ?? "Meeting",
                startedAt: startedAt,
                durationSeconds: Date().timeIntervalSince(startedAt),
                attendees: manager.activeSession?.captureContext?.attendeeNames ?? [],
                humanNotes: manager.notepad.liveNotes,
                enhancedNotes: nil,
                transcriptLines: MeetingTranscriptLine.parseLines(from: manager.liveUtterances, startedAt: startedAt),
                bookmarks: manager.notepad.bookmarks,
                screenScenes: manager.liveScreenScenes
            )
        }

        let customTemplate = recipeID.flatMap { appState.meetingAskTemplateStore.template(for: $0) }
        let builtInRecipe = recipeID.flatMap(MeetingAskRecipe.init(rawValue:))
        let resolvedQuestion = customTemplate?.prompt ?? builtInRecipe?.prompt ?? rawQuestion
        let displayTitle = !rawQuestion.isEmpty ? rawQuestion : (customTemplate?.title ?? builtInRecipe?.title ?? rawQuestion)
        let localEngineResult = LocalMeetingQAEngine.answer(
            question: resolvedQuestion,
            recipe: builtInRecipe,
            context: context
        )
        let localAnswer = AskAnswer(
            question: displayTitle,
            answer: localEngineResult.answer,
            citations: localEngineResult.citations.map {
                AskCitation(seconds: $0.timestampSeconds, speaker: $0.speakerLabel, excerpt: $0.excerpt)
            },
            engine: "On-device"
        )

        guard appState.settingsManager.aiProcessingModeEnum != .offline else {
            return localAnswer
        }

        let citationsText = localAnswer.citations
            .map { "[\(Self.stamp($0.seconds))] \($0.speaker): \($0.excerpt)" }
            .joined(separator: "\n")

        let system = """
        You answer questions accurately and concisely about a meeting transcript.
        Use ONLY facts present in the transcript, shared screens, notes, and cited excerpts.
        Cite speakers and [m:ss] timestamps when relevant. If something was not discussed, state that plainly.
        """
        let prompt = Self.buildAskPrompt(
            question: resolvedQuestion,
            context: context,
            citationsText: citationsText
        )

        if let aiReply = await AIEngineService.complete(
            system: system,
            user: prompt,
            task: .transcriptAsk,
            settings: appState.settingsManager,
            maxTokens: 900
        ) {
            return AskAnswer(
                question: localAnswer.question,
                answer: aiReply.text,
                citations: localAnswer.citations,
                engine: aiReply.engineLabel
            )
        }

        return localAnswer
    }

    private func savedMeetingContext(id: UUID, appState: AppState) async throws -> LocalMeetingQAEngine.Context {
        let descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == id })
        let rows = await appState.dataStore.fetchMappedInBackground(descriptor) { entry in
            let humanNotes = [entry.userNotes, entry.postMeetingNotes]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return SavedMeetingAskRow(
                title: entry.displayTitle,
                startedAt: entry.startedAt,
                durationSeconds: entry.durationSeconds,
                attendees: entry.attendeeNames,
                humanNotes: humanNotes,
                enhancedNotes: entry.enhancedNotes,
                bookmarks: entry.bookmarks,
                screenScenes: entry.screenScenes,
                markdownPath: entry.markdownPath,
                refinedTranscriptPath: entry.refinedTranscriptPath,
                isActive: entry.activeJSONLPath != nil
            )
        }
        guard let row = rows.first(where: { !$0.isActive }) ?? rows.first else {
            throw BridgeError(errorDescription: "This meeting isn't in your library anymore.")
        }
        let path = row.refinedTranscriptPath ?? row.markdownPath
        let transcript = await Task.detached(priority: .userInitiated) {
            WorkspaceQueryEngine.loadMeetingTranscript(markdownPath: path)
        }.value ?? ""
        let lines = MeetingTranscriptLine.parseLines(fromMarkdownTranscript: transcript)
        let resolvedScenes = Self.resolvedDetailScreenScenes(
            rowID: id,
            rowScenes: row.screenScenes,
            activeSessionID: appState.meetingRecorderManager?.activeSession?.id,
            liveScenes: appState.meetingRecorderManager?.liveScreenScenes ?? []
        )
        return LocalMeetingQAEngine.Context(
            title: row.title,
            startedAt: row.startedAt,
            durationSeconds: row.durationSeconds,
            attendees: row.attendees,
            humanNotes: row.humanNotes,
            enhancedNotes: row.enhancedNotes,
            transcriptLines: lines,
            bookmarks: row.bookmarks,
            screenScenes: resolvedScenes
        )
    }

    private static func stamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
