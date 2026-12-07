import Foundation

/// A formatting habit that just took effect: a casing or format preference
/// crossed the line where the formatter starts applying it, or a surface's
/// style policy picked a direction. Raised once, at that moment, so the
/// indicator can whisper it (`MemoryNote.formatHabit`).
struct FormatHabitActivation: Equatable, Sendable {
    enum StyleRule: String, CaseIterable, Sendable {
        case noTrailingPeriod
        case trailingPeriod
        case lowercaseOpening
        case sentenceCaseOpening
        case noListMarkers
        case listMarkers
    }

    enum Kind: Equatable, Sendable {
        /// A `FormatPreferenceRecord` became formatter-eligible.
        case preference(id: UUID, category: FormatCorrectionCategory, scopeKey: String, preferredValue: String)
        /// A surface's `StylePolicy` left `inherit` for a direction.
        case stylePolicy(rule: StyleRule, surfaceName: String?, styleKey: String)
    }

    let kind: Kind

    /// The rules `new` applies that `old` did not.
    static func activatedStyleRules(from old: StylePolicy, to new: StylePolicy) -> [StyleRule] {
        var rules: [StyleRule] = []
        if new.trailingPeriod != old.trailingPeriod {
            switch new.trailingPeriod {
            case .omit: rules.append(.noTrailingPeriod)
            case .require: rules.append(.trailingPeriod)
            case .inherit: break
            }
        }
        if new.openingCase != old.openingCase {
            switch new.openingCase {
            case .lowercase: rules.append(.lowercaseOpening)
            case .sentenceCase: rules.append(.sentenceCaseOpening)
            case .inherit: break
            }
        }
        if new.listMarkers != old.listMarkers {
            switch new.listMarkers {
            case .omit: rules.append(.noListMarkers)
            case .require: rules.append(.listMarkers)
            case .inherit: break
            }
        }
        return rules
    }
}

extension MemoryNote {
    /// The whisper for a formatting habit: `iphone → iPhone` where there is
    /// a before and after, otherwise one short line ("No periods in Slack").
    /// Preferences can be taken back (Undo suppresses them); a surface's
    /// style policy is the sum of several edits and cannot.
    static func formatHabit(_ activation: FormatHabitActivation) -> MemoryNote {
        switch activation.kind {
        case .preference(let id, let category, let scopeKey, let preferredValue):
            let value = preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let novelty = "\(category.rawValue):\(scopeKey.lowercased()):\(value.lowercased())"
            switch category {
            case .wordCasing, .emailCasing:
                // All lowercase already: there is no before and after to show.
                let isLowercase = value.lowercased() == value
                return .formatHabit(
                    spoken: isLowercase ? nil : value.lowercased(),
                    written: isLowercase ? "Writes \(value)" : value,
                    preferenceID: id.uuidString,
                    noveltyKey: novelty
                )
            case .urlExpansionRevert:
                let host = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasHost = !host.isEmpty && host != FormatCorrectionClassifier.globalScope
                return .formatHabit(
                    spoken: hasHost ? host : nil,
                    written: hasHost ? value : "Keeps \(value) as a word",
                    preferenceID: id.uuidString,
                    noveltyKey: novelty
                )
            case .phoneStyle:
                return .formatHabit(
                    written: "Phone numbers your way",
                    preferenceID: id.uuidString,
                    noveltyKey: novelty
                )
            case .punctuation:
                return .formatHabit(
                    written: "Punctuation your way",
                    preferenceID: id.uuidString,
                    noveltyKey: novelty
                )
            }
        case .stylePolicy(let rule, let surfaceName, let styleKey):
            let name = surfaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let place = name.isEmpty ? "" : " in \(name)"
            let text: String = switch rule {
            case .noTrailingPeriod: "No periods\(place)"
            case .trailingPeriod: "Periods kept\(place)"
            case .lowercaseOpening: "Lowercase openings\(place)"
            case .sentenceCaseOpening: "Capitalized openings\(place)"
            case .noListMarkers: "No list markers\(place)"
            case .listMarkers: "Lists kept\(place)"
            }
            return .formatHabit(
                written: text,
                preferenceID: nil,
                noveltyKey: "style:\(styleKey.lowercased()):\(rule.rawValue)"
            )
        }
    }
}
