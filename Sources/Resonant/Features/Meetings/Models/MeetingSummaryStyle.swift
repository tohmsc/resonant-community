import Foundation

/// Preset that controls the prompt template used when summarizing meetings.
enum MeetingSummaryStyle: String, CaseIterable, Identifiable, Sendable {
    case standard
    case decisionsActions
    case detailedNotes

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard:         "Standard"
        case .decisionsActions: "Decisions & actions"
        case .detailedNotes:    "Detailed notes"
        }
    }

    var detail: String {
        switch self {
        case .standard:
            "Concise 3–5 bullet recap with the main discussion points."
        case .decisionsActions:
            "Just what was decided and who owns the follow-ups."
        case .detailedNotes:
            "Longer minutes-style notes organized by topic."
        }
    }

    var promptInstructions: String {
        switch self {
        case .standard:
            return """
            Produce a useful post-meeting artifact from this transcript.
            Use markdown sections: Summary, Topic breakdown, Decisions, Action items, Open questions.
            In Summary, write 4-7 concrete bullets covering substantive discussion, disagreements, outcomes, and follow-up context.
            In Topic breakdown, group key details by the actual topics discussed in the transcript.
            In Decisions, list what was actually decided; write "None stated" if nothing landed.
            In Action items, use "Task - Owner: name or Unassigned - Due: date or Not stated".
            Stay strictly grounded in the transcript. Never invent attendees, companies, organizations, owners, dates, or decisions. If a speaker label is generic (such as Speaker 1 or Speaker 2) or uncertain, keep that label or use Unassigned rather than guessing a name or email.
            """
        case .decisionsActions:
            return """
            Extract only decisions, action items, and unresolved questions from this transcript.
            Use markdown sections: Decisions, Action items, Open questions.
            Each decision should include an owner only when stated.
            Each action item should use "Task - Owner: name or Unassigned - Due: date or Not stated".
            Skip small talk and discussion that did not land on a decision, task, risk, or blocker.
            Stay strictly grounded in the transcript. Never invent attendees, companies, owners, dates, or decisions, and never guess who spoke behind generic labels like Speaker 1 or Speaker 2.
            """
        case .detailedNotes:
            return """
            Produce a full, structured breakdown of meeting notes strictly grounded in this transcript.
            Use markdown sections: Executive summary, Topic notes, Decisions, Action items, Open questions.
            Group Topic notes by the actual topics discussed in the meeting and capture key facts, numbers, tradeoffs, objections, and outcomes.
            Include all decisions and concrete follow-ups with owners and due dates only when explicitly stated.
            Stay strictly factual. Never invent attendees, companies, organizations, or details not clearly present in the transcript. If a speaker is labeled Speaker 1 / Speaker 2, do not guess their real name or email.
            """
        }
    }
}
