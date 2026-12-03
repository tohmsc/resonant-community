import Foundation
import SwiftData

/// Verifies a `MemoryCitation` tuple against current canonical source state
/// and returns `.valid(excerpt)`, `.sourceChanged`, or `.unavailable`.
struct MemoryCitationResolver: Sendable {

    typealias SnapshotLookup = @Sendable (_ sourceType: MemorySourceType, _ sourceID: String) async throws -> MemorySourceSnapshot?

    private let lookup: SnapshotLookup

    init(lookup: @escaping SnapshotLookup) {
        self.lookup = lookup
    }

    init(
        container: ModelContainer,
        appSupportRoot: URL = AppSupportPaths.resonantRoot()
    ) {
        self.lookup = { sourceType, sourceID in
            guard let uuid = UUID(uuidString: sourceID) else { return nil }
            return try await Task.detached(priority: .userInitiated) {
                let bgContext = ModelContext(container)
                bgContext.autosaveEnabled = false
                switch sourceType {
                case .meeting:
                    var descriptor = FetchDescriptor<MeetingEntry>(
                        predicate: #Predicate { $0.id == uuid }
                    )
                    descriptor.fetchLimit = 1
                    guard let entry = try bgContext.fetch(descriptor).first,
                          let snap = MemorySourceSnapshotBuilder.snapshot(
                            from: entry,
                            appSupportRoot: appSupportRoot
                          ) else {
                        return nil
                    }
                    return .meeting(snap)

                case .dictation:
                    var descriptor = FetchDescriptor<DictationEntry>(
                        predicate: #Predicate { $0.id == uuid }
                    )
                    descriptor.fetchLimit = 1
                    guard let entry = try bgContext.fetch(descriptor).first else {
                        return nil
                    }
                    return .dictation(MemorySourceSnapshotBuilder.snapshot(from: entry))

                case .memo:
                    var descriptor = FetchDescriptor<MemoEntry>(
                        predicate: #Predicate { $0.id == uuid }
                    )
                    descriptor.fetchLimit = 1
                    guard let entry = try bgContext.fetch(descriptor).first else {
                        return nil
                    }
                    return .memo(MemorySourceSnapshotBuilder.snapshot(from: entry))
                }
            }.value
        }
    }

    func verify(_ citation: MemoryCitation) async -> MemoryCitationVerificationResult {
        guard citation.byteStart >= 0, citation.byteEnd >= citation.byteStart else {
            return .sourceChanged
        }
        do {
            guard let snapshot = try await lookup(citation.sourceType, citation.sourceID) else {
                return .unavailable
            }
            return Self.verify(citation, against: snapshot)
        } catch {
            return .unavailable
        }
    }

    /// Verifies a batch of citations against live canonical snapshots, deduplicating snapshot
    /// lookups and revision-hash computation within this single call while remaining strictly
    /// live and fail-closed across calls.
    func verifyBatch(_ citations: [MemoryCitation]) async -> [MemoryCitationVerificationResult] {
        guard !citations.isEmpty else { return [] }
        var snapshotCache: [String: (snapshot: MemorySourceSnapshot, revisionHash: String)?] = [:]
        snapshotCache.reserveCapacity(min(citations.count, 32))
        var results: [MemoryCitationVerificationResult] = []
        results.reserveCapacity(citations.count)

        for citation in citations {
            guard citation.byteStart >= 0, citation.byteEnd >= citation.byteStart else {
                results.append(.sourceChanged)
                continue
            }
            let cacheKey = "\(citation.sourceType.rawValue)|\(citation.sourceID.lowercased())"
            let resolved: (snapshot: MemorySourceSnapshot, revisionHash: String)?
            if let cached = snapshotCache[cacheKey] {
                resolved = cached
            } else {
                do {
                    if let snapshot = try await lookup(citation.sourceType, citation.sourceID) {
                        resolved = (snapshot, snapshot.revisionHash())
                    } else {
                        resolved = nil
                    }
                } catch {
                    resolved = nil
                }
                snapshotCache[cacheKey] = resolved
            }
            guard let resolved else {
                results.append(.unavailable)
                continue
            }
            results.append(Self.verify(
                citation,
                against: resolved.snapshot,
                precomputedRevisionHash: resolved.revisionHash
            ))
        }
        return results
    }

    static func verify(
        _ citation: MemoryCitation,
        against snapshot: MemorySourceSnapshot,
        precomputedRevisionHash: String? = nil
    ) -> MemoryCitationVerificationResult {
        guard citation.sourceType == snapshot.sourceType,
              citation.sourceID.lowercased() == snapshot.sourceID.lowercased() else {
            return .unavailable
        }
        let actualRevisionHash = precomputedRevisionHash ?? snapshot.revisionHash()
        guard actualRevisionHash == citation.revisionHash else {
            return .sourceChanged
        }
        guard let canonicalText = snapshot.canonicalText(for: citation.fieldVariant) else {
            return .unavailable
        }
        let utf8 = Array(canonicalText.utf8)
        guard citation.byteStart >= 0,
              citation.byteEnd >= citation.byteStart,
              citation.byteEnd <= utf8.count else {
            return .sourceChanged
        }
        // Reject byte slices that start or end mid-UTF-8 scalar.
        if citation.byteStart < utf8.count && (utf8[citation.byteStart] & 0xC0) == 0x80 {
            return .sourceChanged
        }
        if citation.byteEnd < utf8.count && (utf8[citation.byteEnd] & 0xC0) == 0x80 {
            return .sourceChanged
        }
        guard let excerpt = String(bytes: utf8[citation.byteStart..<citation.byteEnd], encoding: .utf8) else {
            return .sourceChanged
        }
        return .valid(excerpt: excerpt)
    }
}
