import Foundation

/// Raising `onFormatHabitActivated` at the moment a formatting habit takes
/// effect (see `FormatHabitActivation`).
extension PersonalizationMemoryStore {
    /// Reinforces the preference `signal` shows and decays what contradicts
    /// it. Returns the habit when this edit is the one that made the
    /// formatter start applying it.
    func applyFormatSignal(_ signal: FormatCorrectionSignal, scopeKey: String) -> FormatHabitActivation? {
        let key = Self.formatPreferenceKey(
            category: signal.category,
            scopeKey: scopeKey,
            preferredValue: signal.observedValue
        )
        var wasActive = false
        if let existing = formatPreferencesByKey[key] {
            wasActive = Self.isFormatPreferenceEligible(existing)
        }
        reinforceFormatPreference(signal: signal, scopeKey: scopeKey)
        decayConflictingFormatPreferences(signal: signal, scopeKey: scopeKey)
        guard !wasActive, let record = formatPreferencesByKey[key], Self.isFormatPreferenceEligible(record) else {
            return nil
        }
        return FormatHabitActivation(kind: .preference(
            id: record.id,
            category: record.category,
            scopeKey: record.scopeKey,
            preferredValue: record.preferredValue
        ))
    }

    /// Called with a style record about to replace the stored one: raises
    /// each rule this edit tipped the surface's policy into.
    func noteStylePolicyChange(to record: StyleRecord, forKey key: String, surface: SurfaceDescriptor) {
        guard let onFormatHabitActivated else { return }
        let before = stylesByKey[key] ?? Self.blankStyleRecord(key: key, surface: surface)
        let surfaceName = Self.normalizedOptional(surface.appName) ?? Self.normalizedOptional(surface.siteName)
        let rules = FormatHabitActivation.activatedStyleRules(
            from: Self.stylePolicy(from: before),
            to: Self.stylePolicy(from: record)
        )
        for rule in rules {
            onFormatHabitActivated(FormatHabitActivation(
                kind: .stylePolicy(rule: rule, surfaceName: surfaceName, styleKey: key)
            ))
        }
    }
}
