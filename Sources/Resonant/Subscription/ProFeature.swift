import Foundation

enum ProFeature: CaseIterable, Identifiable {
    case cloudCleanup, selectionTransform, journalSummaries, memoDistillation, cloudSync, meetingSummaries, cohereModel, meetingWebhook

    var id: String {
        switch self {
        case .cloudCleanup:       "cloud"
        case .selectionTransform: "transform"
        case .journalSummaries:   "journal"
        case .memoDistillation:   "distill"
        case .cloudSync:          "cloud_sync"
        case .meetingSummaries:   "meeting_summary"
        case .cohereModel:        "cohere_model"
        case .meetingWebhook:     "meeting_webhook"
        }
    }

    var icon: String {
        switch self {
        case .cloudCleanup:       "wand.and.rays"
        case .selectionTransform: "arrow.triangle.2.circlepath"
        case .journalSummaries:   "book.closed.fill"
        case .memoDistillation:   "text.redaction"
        case .cloudSync:          "icloud.and.arrow.up.fill"
        case .meetingSummaries:   "person.2.wave.2.fill"
        case .cohereModel:        "waveform"
        case .meetingWebhook:     "arrow.up.forward.app.fill"
        }
    }

    var title: String {
        switch self {
        case .cloudCleanup:       "Cloud cleanup"
        case .selectionTransform: "Selection transform"
        case .journalSummaries:   "Journal summaries"
        case .memoDistillation:   "Memo distillation"
        case .cloudSync:          "CloudSync"
        case .meetingSummaries:   "Meeting summaries"
        case .cohereModel:        "Best transcription models"
        case .meetingWebhook:     "Meeting webhooks"
        }
    }

    var shortTitle: String {
        switch self {
        case .cloudCleanup:       "Cleanup"
        case .selectionTransform: "Transform"
        case .journalSummaries:   "Journal"
        case .memoDistillation:   "Distill"
        case .cloudSync:          "Sync"
        case .meetingSummaries:   "Meeting"
        case .cohereModel:        "Models"
        case .meetingWebhook:     "Webhook"
        }
    }

    var subtitle: String {
        switch self {
        case .cloudCleanup:       "Fix punctuation, casing, and STT errors automatically"
        case .selectionTransform: "Rewrite highlighted text with spoken commands"
        case .journalSummaries:   "AI-generated daily summaries from your dictations"
        case .memoDistillation:   "Summarize and distill memos with custom prompts"
        case .cloudSync:          "Sync your workspace text to your account"
        case .meetingSummaries:   "Decisions and action items after every meeting"
        case .cohereModel:        "Higher-accuracy local and cloud transcription"
        case .meetingWebhook:     "Pipe meeting events into your tools and automations"
        }
    }

    var walkthroughDescription: String {
        switch self {
        case .cloudCleanup:
            "Fixes punctuation, casing, and speech-to-text errors automatically after each dictation."
        case .selectionTransform:
            "Highlight text anywhere, speak a rewrite instruction, and the selection updates in place."
        case .journalSummaries:
            "Dictations roll up into a daily view with AI summaries and topic labels."
        case .memoDistillation:
            "Pulls action items, recaps, and key points from long voice notes."
        case .cloudSync:
            "Uploads your dictations, memos, and meetings so your account can search your voice workspace across devices."
        case .meetingSummaries:
            "Every recorded meeting gets a TL;DR, decisions list, and action items as soon as the call ends."
        case .cohereModel:
            "Use Resonant's Pro transcription backends: Cohere for local meeting transcription, or Deepgram Nova-3 when you want cloud transcription."
        case .meetingWebhook:
            "Fires HMAC-signed events to your endpoint when a meeting starts, completes, and gets summarized — wire it into Slack, Notion, Linear, or your own tooling."
        }
    }

    var hasToggle: Bool {
        switch self {
        case .cloudCleanup, .selectionTransform, .journalSummaries, .meetingSummaries, .meetingWebhook: true
        case .memoDistillation, .cloudSync, .cohereModel: false
        }
    }

    static var all: [ProFeature] {
        var features: [ProFeature] = [
            .cloudCleanup,
            .selectionTransform,
            .journalSummaries,
            .memoDistillation,
            .meetingSummaries,
            .cohereModel,
            .meetingWebhook,
        ]
        if AppFeatureVisibility.cloudSync {
            features.insert(.cloudSync, at: 4)
        }
        return features
    }
}

/// Decides which transcription assets sit behind the Pro paywall.
/// All local on-device models (including Cohere Transcribe, Qwen3-ASR,
/// Parakeet Ultra, and Nemotron) are free and available offline.
enum ProGating {
    static let cohereDictationModelID = "cohere-transcribe-q8"

    static func isProOnlyModel(id: String) -> Bool {
        false
    }

    static func isProOnlyMeetingBackend(_ kind: MeetingBackendKind) -> Bool {
        switch kind {
        case .deepgram:
            true
        case .parakeet, .parakeetUltra, .nemotron35Lite, .qwen3, .cohere:
            false
        }
    }
}
