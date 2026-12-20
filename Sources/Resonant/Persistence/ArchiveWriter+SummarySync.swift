import Foundation

extension ArchiveWriter {
    /// Synchronizes the markdown archive's `## Summary` section with the resolved SwiftData summary:
    /// rewrites when non-empty, removes if clearing a previously stored summary, or skips otherwise.
    @discardableResult
    func syncMeetingSummary(
        markdownPath: String,
        effectiveSummary: String?,
        hadPreviousSummary: Bool,
        shouldProceed: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        if let summary = MeetingSummaryGist.cleanedNonEmpty(effectiveSummary) {
            return await rewriteMeetingSummary(
                markdownPath: markdownPath,
                newSummary: summary,
                shouldProceed: shouldProceed
            )
        }
        if hadPreviousSummary {
            return await removeMeetingSummary(
                markdownPath: markdownPath,
                shouldProceed: shouldProceed
            )
        }
        return true
    }

    /// Synchronizes the markdown archive's `## Summary` section only when `effectiveSummary != previousSummary`.
    @discardableResult
    func syncMeetingSummaryIfChanged(
        markdownPath: String,
        effectiveSummary: String?,
        previousSummary: String?,
        shouldProceed: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        guard effectiveSummary != previousSummary else { return true }
        return await syncMeetingSummary(
            markdownPath: markdownPath,
            effectiveSummary: effectiveSummary,
            hadPreviousSummary: MeetingSummaryGist.hasText(previousSummary),
            shouldProceed: shouldProceed
        )
    }
}
