import Foundation
import Observation

/// Defines the output structure for post-meeting AI note enhancement.
struct MeetingTemplate: Identifiable, Codable, Sendable, Equatable {
    enum SectionKind: String, Codable, Sendable, CaseIterable {
        case overview
        case keyPoints
        case decisions
        case actionItems
        case blockers
        case questions
        case custom
        /// Not a fixed heading: one "## <topic>" per thing discussed, named
        /// after the topic. Offline, it renders as a single key-points section.
        case topics
    }

    struct SectionSpec: Identifiable, Codable, Sendable, Equatable {
        let id: String
        var title: String
        var guidance: String
        var kind: SectionKind

        init(
            id: String = UUID().uuidString.lowercased(),
            title: String,
            guidance: String,
            kind: SectionKind = .custom
        ) {
            self.id = id
            self.title = title
            self.guidance = guidance
            self.kind = kind
        }
    }

    let id: String
    var name: String
    var summary: String
    var iconName: String
    var isBuiltIn: Bool
    var autoMatchKeywords: [String]
    var sections: [SectionSpec]

    /// The headings and the heading rule for an AI prompt. Templates with a
    /// `.topics` section let the model name headings after what was discussed.
    var promptSectionList: String {
        sections.map { "- \($0.title): \($0.guidance)" }.joined(separator: "\n")
    }

    var usesTopicHeadings: Bool { sections.contains { $0.kind == .topics } }

    var promptHeadingRule: String {
        if usesTopicHeadings {
            let fixed = sections.filter { $0.kind != .topics }.map { "\"\($0.title)\"" }.joined(separator: ", ")
            return "- Start with one '## ' heading per main topic discussed (usually 3 to 6), each named after the topic itself, never generic (\"Discussion\", \"Overview\"). Under each, write bullets that open with a **bold lead-in**, with nested bullets for detail. Then end with these headings exactly: \(fixed). Do not repeat an action item outside its action-items section."
        }
        return "- Output ONLY the listed template section headings; do not invent extra sections (such as \"Additional Notes\") or repeat an action item outside its action-items section."
    }

    /// The default: Granola-style notes, named by topic, ending in next steps.
    /// Learned from how people actually read their Granola summaries: topic
    /// headings (not fixed sections), bold-led nested bullets, and "Next steps"
    /// as the one heading every note shares.
    static let topicsTemplateID = "topics"

    static let builtInTemplates: [MeetingTemplate] = [
        MeetingTemplate(
            id: topicsTemplateID,
            name: "Topics",
            summary: "A heading for each topic discussed, bold-led bullets, then next steps.",
            iconName: "list.bullet.indent",
            isBuiltIn: true,
            autoMatchKeywords: [],
            sections: [
                SectionSpec(id: "topics", title: "Discussion", guidance: "One heading per topic, named after the topic. Bullets open with a bold lead-in; nest the detail; cite [MM:SS].", kind: .topics),
                SectionSpec(id: "next_steps", title: "Next Steps", guidance: "Action items as - [ ] with owner and timing.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "default",
            name: "General Summary",
            summary: "Balanced summary merging your notes with key takeaways, decisions, and next steps.",
            iconName: "doc.text.fill",
            isBuiltIn: true,
            autoMatchKeywords: [],
            sections: [
                SectionSpec(id: "overview", title: "Overview", guidance: "Concise high-level summary of why this meeting happened and the core outcome.", kind: .overview),
                SectionSpec(id: "key_points", title: "Key Discussion Points", guidance: "Main topics, trade-offs, metrics, and context discussed.", kind: .keyPoints),
                SectionSpec(id: "decisions", title: "Decisions", guidance: "Agreements, approvals, and final choices made.", kind: .decisions),
                SectionSpec(id: "next_steps", title: "Next Steps", guidance: "Concrete action items with owners and timing.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "one_on_one",
            name: "1:1 Check-In",
            summary: "People-focused notes highlighting progress, blockers, feedback, and follow-ups.",
            iconName: "person.2.fill",
            isBuiltIn: true,
            autoMatchKeywords: ["1:1", "1-1", "one on one", "check-in", "checkin", "catch up"],
            sections: [
                SectionSpec(id: "top_of_mind", title: "Top of Mind", guidance: "What felt most urgent or important to either person.", kind: .overview),
                SectionSpec(id: "progress", title: "Progress & Wins", guidance: "Projects moving forward and recent accomplishments.", kind: .keyPoints),
                SectionSpec(id: "blockers", title: "Blockers & Support Needed", guidance: "Obstacles, bandwidth concerns, or help requested.", kind: .blockers),
                SectionSpec(id: "next_steps", title: "Follow-Ups", guidance: "Commitments and next check-in topics.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "standup",
            name: "Daily Standup",
            summary: "Fast tactical snapshot covering updates, blockers, and immediate handoffs.",
            iconName: "bolt.fill",
            isBuiltIn: true,
            autoMatchKeywords: ["standup", "stand-up", "daily", "scrum"],
            sections: [
                SectionSpec(id: "updates", title: "Status & Updates", guidance: "Work completed and current focus across participants.", kind: .keyPoints),
                SectionSpec(id: "blockers", title: "Blockers & Risks", guidance: "Dependencies, delays, or failing checks needing attention.", kind: .blockers),
                SectionSpec(id: "next_steps", title: "Immediate Actions", guidance: "Unblocking tasks and owners for today.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "customer_discovery",
            name: "Customer Discovery",
            summary: "Captures customer pain points, quotes, feature requests, and deal next steps.",
            iconName: "bubble.left.and.text.bubble.right.fill",
            isBuiltIn: true,
            autoMatchKeywords: ["discovery", "customer", "sales", "demo", "user interview", "prospect"],
            sections: [
                SectionSpec(id: "context", title: "Customer Context & Goals", guidance: "Workflow, stack, team size, and business objectives.", kind: .overview),
                SectionSpec(id: "pain_points", title: "Pain Points & Requests", guidance: "Friction, feature gaps, pricing reactions, and verbatim quotes.", kind: .keyPoints),
                SectionSpec(id: "questions", title: "Open Questions & Objections", guidance: "Procurement, security, or technical blockers raised.", kind: .questions),
                SectionSpec(id: "next_steps", title: "Deal Next Steps", guidance: "Follow-up materials, trials, or next call commitments.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "interview",
            name: "Candidate Interview",
            summary: "Structured debrief capturing signal, strengths, open questions, and next steps.",
            iconName: "person.badge.shield.checkmark.fill",
            isBuiltIn: true,
            autoMatchKeywords: ["interview", "candidate", "debrief", "hiring", "screen"],
            sections: [
                SectionSpec(id: "signal", title: "Overall Signal", guidance: "Core role alignment and overall impression.", kind: .overview),
                SectionSpec(id: "strengths", title: "Experience & Deep-Dive Highlights", guidance: "Concrete projects, technical depth, and problem-solving evidence.", kind: .keyPoints),
                SectionSpec(id: "concerns", title: "Areas to Probe / Questions", guidance: "Gaps or follow-ups for subsequent interview rounds.", kind: .questions),
                SectionSpec(id: "next_steps", title: "Hiring Next Steps", guidance: "Recommended stage or debrief actions.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "weekly_team_sync",
            name: "Team Sync",
            summary: "Cross-functional status alignment, decisions reached, and assigned action owners.",
            iconName: "rectangle.3.group.fill",
            isBuiltIn: true,
            autoMatchKeywords: ["weekly", "team sync", "all hands", "staff meeting", "sync"],
            sections: [
                SectionSpec(id: "highlights", title: "Metrics & Highlights", guidance: "Progress across streams, launches, and numbers shared.", kind: .keyPoints),
                SectionSpec(id: "decisions", title: "Decisions Made", guidance: "Prioritization calls, scope changes, and trade-offs resolved.", kind: .decisions),
                SectionSpec(id: "questions", title: "Open Questions", guidance: "Items needing async input or follow-up.", kind: .questions),
                SectionSpec(id: "next_steps", title: "Action Items", guidance: "Assigned follow-ups with owners.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "design_review",
            name: "Product & Design Review",
            summary: "Captures critique, user-experience trade-offs, and agreed UI/spec revisions.",
            iconName: "paintbrush.pointed.fill",
            isBuiltIn: true,
            autoMatchKeywords: ["design", "critique", "ux", "product review", "architecture"],
            sections: [
                SectionSpec(id: "scope", title: "Problem & Scope", guidance: "What flow or proposal is being reviewed and why.", kind: .overview),
                SectionSpec(id: "feedback", title: "Critique & Feedback", guidance: "Edge cases, UX friction, and engineering constraints discussed.", kind: .keyPoints),
                SectionSpec(id: "decisions", title: "Agreed Changes", guidance: "Final design or technical directions chosen.", kind: .decisions),
                SectionSpec(id: "next_steps", title: "Follow-Ups", guidance: "Prototypes, tickets, or reviews to complete next.", kind: .actionItems),
            ]
        ),
        MeetingTemplate(
            id: "retrospective",
            name: "Retrospective",
            summary: "Separates wins, friction points, and concrete process experiments.",
            iconName: "arrow.triangle.2.circlepath",
            isBuiltIn: true,
            autoMatchKeywords: ["retro", "retrospective", "postmortem", "post-mortem"],
            sections: [
                SectionSpec(id: "went_well", title: "What Went Well", guidance: "Practices, collaboration wins, and launches to repeat.", kind: .keyPoints),
                SectionSpec(id: "slowed_down", title: "What Slowed Us Down", guidance: "Bottlenecks, surprises, and recurring friction.", kind: .blockers),
                SectionSpec(id: "decisions", title: "Root Causes & Agreements", guidance: "Shared conclusions about what needs to change.", kind: .decisions),
                SectionSpec(id: "experiments", title: "Experiments & Owners", guidance: "Actionable changes for next sprint.", kind: .actionItems),
            ]
        ),
    ]
}

@MainActor
@Observable
final class MeetingTemplateStore {
    static let shared = MeetingTemplateStore()

    private(set) var customTemplates: [MeetingTemplate] = []
    @ObservationIgnored private let storageURL: URL

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? AppSupportPaths.resonantRoot()
            .appendingPathComponent("meeting-templates.json")
        load()
    }

    var allTemplates: [MeetingTemplate] {
        MeetingTemplate.builtInTemplates + customTemplates
    }

    func template(for id: String?) -> MeetingTemplate {
        if let id, !id.isEmpty,
           let match = allTemplates.first(where: { $0.id == id }) {
            return match
        }
        return MeetingTemplate.builtInTemplates[0]
    }

    func suggestedTemplate(
        forTitle title: String?,
        attendeeCount: Int,
        defaultTemplateID: String?
    ) -> MeetingTemplate {
        if let normalizedTitle = title?.lowercased(), !normalizedTitle.isEmpty {
            for template in allTemplates where !template.autoMatchKeywords.isEmpty {
                if template.autoMatchKeywords.contains(where: { normalizedTitle.contains($0.lowercased()) }) {
                    return template
                }
            }
        }
        if attendeeCount == 2,
           let defaultID = defaultTemplateID,
           defaultID == "default" || defaultID.isEmpty,
           let oneOnOne = allTemplates.first(where: { $0.id == "one_on_one" }) {
            return oneOnOne
        }
        return template(for: defaultTemplateID)
    }

    @discardableResult
    func addTemplate(
        name: String,
        summary: String,
        iconName: String = "doc.text",
        sections: [MeetingTemplate.SectionSpec]
    ) -> MeetingTemplate {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? "Custom Template" : trimmedName
        let validSections = sections.filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let resolvedSections = validSections.isEmpty ? MeetingTemplate.builtInTemplates[0].sections : validSections
        let template = MeetingTemplate(
            id: "custom_\(UUID().uuidString.lowercased())",
            name: resolvedName,
            summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
            iconName: iconName,
            isBuiltIn: false,
            autoMatchKeywords: [],
            sections: resolvedSections
        )
        customTemplates.append(template)
        persist()
        return template
    }

    func updateCustomTemplate(_ template: MeetingTemplate) {
        guard !template.isBuiltIn,
              let index = customTemplates.firstIndex(where: { $0.id == template.id }) else { return }
        customTemplates[index] = template
        persist()
    }

    func deleteCustomTemplate(id: String) {
        customTemplates.removeAll { $0.id == id && !$0.isBuiltIn }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([MeetingTemplate].self, from: data) else {
            customTemplates = []
            return
        }
        customTemplates = decoded.filter { !$0.isBuiltIn }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(customTemplates)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            // Keep UI responsive even if disk write fails transiently.
        }
    }
}

/// Customizable quick-question ("Ask") prompt templates for meetings.
struct MeetingAskTemplate: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var prompt: String
    let isBuiltIn: Bool

    static let builtInTemplates: [MeetingAskTemplate] = [
        MeetingAskRecipe.whatDidIMiss,
        .summarizeKeyDecisions,
        .extractActionItems,
        .objectionsAndRisks,
    ].map { recipe in
        MeetingAskTemplate(
            id: recipe.rawValue,
            title: recipe.title,
            prompt: recipe.prompt,
            isBuiltIn: true
        )
    }
}

@MainActor
@Observable
final class MeetingAskTemplateStore {
    static let shared = MeetingAskTemplateStore()

    private(set) var customTemplates: [MeetingAskTemplate] = []
    private let storageURL: URL

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
            ?? AppSupportPaths.resonantRoot().appendingPathComponent("ask-templates.json")
        load()
    }

    var allTemplates: [MeetingAskTemplate] {
        MeetingAskTemplate.builtInTemplates + customTemplates
    }

    func template(for id: String?) -> MeetingAskTemplate? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        return allTemplates.first(where: { $0.id == id })
    }

    @discardableResult
    func addTemplate(title: String, prompt: String) -> MeetingAskTemplate {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let template = MeetingAskTemplate(
            id: "ask_\(UUID().uuidString.lowercased())",
            title: trimmedTitle.isEmpty ? "Custom Ask" : trimmedTitle,
            prompt: trimmedPrompt.isEmpty ? (trimmedTitle.isEmpty ? "Summarize this meeting." : trimmedTitle) : trimmedPrompt,
            isBuiltIn: false
        )
        customTemplates.append(template)
        persist()
        return template
    }

    func updateCustomTemplate(_ template: MeetingAskTemplate) {
        guard !template.isBuiltIn,
              let index = customTemplates.firstIndex(where: { $0.id == template.id }) else { return }
        customTemplates[index] = template
        persist()
    }

    func deleteCustomTemplate(id: String) {
        customTemplates.removeAll { $0.id == id && !$0.isBuiltIn }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([MeetingAskTemplate].self, from: data) else {
            customTemplates = []
            return
        }
        customTemplates = decoded.filter { !$0.isBuiltIn }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(customTemplates)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            // Keep UI responsive even if disk write fails transiently.
        }
    }
}
