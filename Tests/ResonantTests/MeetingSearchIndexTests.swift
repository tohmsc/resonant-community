import Foundation
import XCTest
@testable import Resonant

final class MeetingSearchIndexTests: XCTestCase {

    func testSearchRanksTitleAboveBodyAppliesFiltersAndLoadsTranscriptLazily() {
        let titleHitID = UUID()
        let transcriptHitID = UUID()
        let otherFolderID = UUID()

        let docs = [
            MeetingSearchIndex.Document(
                id: transcriptHitID,
                title: "Weekly Operations",
                startedAt: Date(timeIntervalSince1970: 2_000),
                durationSeconds: 300,
                folderID: "engineering",
                templateID: "weekly_team_sync",
                isPinned: false,
                humanNotes: "Discussed latency targets"
            ),
            MeetingSearchIndex.Document(
                id: titleHitID,
                title: "Parakeet Migration Roadmap",
                startedAt: Date(timeIntervalSince1970: 1_000),
                durationSeconds: 420,
                folderID: "engineering",
                templateID: "default",
                isPinned: true,
                enhancedNotes: "Reduce cold start memory across channels."
            ),
            MeetingSearchIndex.Document(
                id: otherFolderID,
                title: "Parakeet Customer Feedback",
                startedAt: Date(timeIntervalSince1970: 3_000),
                durationSeconds: 200,
                folderID: "customers",
                templateID: "customer_discovery",
                isPinned: true
            ),
        ]

        var loadedIDs: [UUID] = []
        let matches = MeetingSearchIndex.search(
            documents: docs,
            filter: MeetingSearchIndex.Filter(
                query: "parakeet memory",
                folderID: "engineering",
                templateID: nil,
                pinnedOnly: false
            ),
            transcriptLoader: { id in
                loadedIDs.append(id)
                if id == transcriptHitID {
                    return "We tuned Parakeet memory buffers and latency metrics."
                }
                return nil
            }
        )

        XCTAssertEqual(matches.map(\.id), [titleHitID, transcriptHitID])
        XCTAssertEqual(matches.first?.id, titleHitID)
        XCTAssertNotNil(matches.first?.snippet)
        // Filtered-out folder ("customers") should not trigger transcript load
        XCTAssertFalse(loadedIDs.contains(otherFolderID))

        let pinnedMatches = MeetingSearchIndex.search(
            documents: docs,
            filter: MeetingSearchIndex.Filter(query: "", folderID: nil, templateID: nil, pinnedOnly: true)
        )
        XCTAssertEqual(Set(pinnedMatches.map(\.id)), Set([titleHitID, otherFolderID]))
    }
}
