import Foundation
import SwiftData

/// Persists a meeting's live/post-meeting notes as the user types: debounced,
/// with writes serialized so they can't reorder. Owns its own task lifecycle —
/// `stop(for:)` cancels the pending write and detaches the notepad callback, so
/// a torn-down meeting can't keep a snapshot (and `self`) alive.
@MainActor
final class MeetingNoteAutosaver {
    private let dataStore: DataStore
    private let debounceDuration: Duration
    private var autosaveTask: Task<Void, Never>?
    private var writeTask: Task<Void, Never>?

    init(dataStore: DataStore, debounceDuration: Duration = .milliseconds(750)) {
        self.dataStore = dataStore
        self.debounceDuration = debounceDuration
    }

    /// Starts autosaving `notepad`'s edits to the meeting identified by `sessionID`.
    func configure(
        sessionID: UUID,
        notepad: MeetingNotepad,
        expectedActiveJSONLPath: String? = nil,
        canPersist: (@Sendable () -> Bool)? = nil,
        serializeMutation: (@Sendable (UUID, @escaping @Sendable () async -> Void) async -> Void)? = nil,
        onNotesChanged: (@MainActor (_ snapshot: MeetingNotepad.Snapshot, _ liveNotesChanged: Bool, _ postMeetingNotesChanged: Bool) -> Void)? = nil
    ) {
        stop(for: notepad)
        var lastLiveNotes = notepad.liveNotes
        var lastPostMeetingNotes = notepad.postMeetingNotes
        notepad.onChange = { [weak self] snapshot in
            let liveChanged = snapshot.liveNotes != lastLiveNotes
            let postChanged = snapshot.postMeetingNotes != lastPostMeetingNotes
            lastLiveNotes = snapshot.liveNotes
            lastPostMeetingNotes = snapshot.postMeetingNotes
            onNotesChanged?(snapshot, liveChanged, postChanged)
            self?.schedule(
                sessionID: sessionID,
                snapshot: snapshot,
                expectedActiveJSONLPath: expectedActiveJSONLPath,
                canPersist: canPersist,
                serializeMutation: serializeMutation
            )
        }
    }

    /// Cancels any pending autosave and detaches the notepad callback.
    func stop(for notepad: MeetingNotepad) {
        autosaveTask?.cancel()
        autosaveTask = nil
        writeTask?.cancel()
        writeTask = nil
        notepad.onChange = nil
    }

    /// Workspace deletion needs evidence that no admitted note write can land
    /// after the database transaction. Cancel both layers and join them before
    /// returning.
    func stopAndWait(for notepad: MeetingNotepad) async {
        let pendingAutosave = autosaveTask
        let pendingWrite = writeTask
        pendingAutosave?.cancel()
        pendingWrite?.cancel()
        autosaveTask = nil
        writeTask = nil
        notepad.onChange = nil
        await pendingAutosave?.value
        await pendingWrite?.value
    }

    func flushForTesting() async {
        await autosaveTask?.value
        await writeTask?.value
    }

    /// Synchronous variant for shutdown — uses the main context so the write
    /// lands before `applicationWillTerminate` returns and the process exits.
    func persistSync(
        sessionID: UUID,
        snapshot: MeetingNotepad.Snapshot,
        expectedActiveJSONLPath: String? = nil,
        canPersist: (@Sendable () -> Bool)? = nil
    ) {
        if let canPersist, !canPersist() { return }
        guard let context = dataStore.context else { return }

        let normalizedUserNotes = Self.normalizedNoteString(snapshot.liveNotes)
        let normalizedPostMeetingNotes = Self.normalizedNoteString(snapshot.postMeetingNotes)

        var descriptor = FetchDescriptor<MeetingEntry>(
            predicate: #Predicate { $0.id == sessionID }
        )
        descriptor.fetchLimit = 1
        guard let entry = try? context.fetch(descriptor).first else { return }
        if let canPersist, !canPersist() { return }
        guard entry.syncDeletedAt == nil else { return }
        if let expectedActiveJSONLPath, entry.activeJSONLPath != expectedActiveJSONLPath {
            return
        }
        if entry.userNotes != normalizedUserNotes {
            entry.userNotes = normalizedUserNotes
        }
        if entry.postMeetingNotes != normalizedPostMeetingNotes {
            entry.postMeetingNotes = normalizedPostMeetingNotes
        }
        if entry.bookmarks != snapshot.bookmarks {
            entry.bookmarks = snapshot.bookmarks
        }
        dataStore.saveChanges()
    }

    private func schedule(
        sessionID: UUID,
        snapshot: MeetingNotepad.Snapshot,
        expectedActiveJSONLPath: String?,
        canPersist: (@Sendable () -> Bool)?,
        serializeMutation: (@Sendable (UUID, @escaping @Sendable () async -> Void) async -> Void)?
    ) {
        let debounceDuration = self.debounceDuration
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: debounceDuration)
            guard !Task.isCancelled, let self else { return }
            if let canPersist, !canPersist() { return }

            let previousWriteTask = self.writeTask
            let writeTask = Task { [weak self] in
                await previousWriteTask?.value
                guard !Task.isCancelled, let self else { return }
                await self.persist(
                    sessionID: sessionID,
                    snapshot: snapshot,
                    expectedActiveJSONLPath: expectedActiveJSONLPath,
                    canPersist: canPersist,
                    serializeMutation: serializeMutation
                )
            }

            self.writeTask = writeTask
            await writeTask.value
        }
    }

    private func persist(
        sessionID: UUID,
        snapshot: MeetingNotepad.Snapshot,
        expectedActiveJSONLPath: String? = nil,
        canPersist: (@Sendable () -> Bool)? = nil,
        serializeMutation: (@Sendable (UUID, @escaping @Sendable () async -> Void) async -> Void)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        if let canPersist, !canPersist() { return }
        let normalizedUserNotes = Self.normalizedNoteString(snapshot.liveNotes)
        let normalizedPostMeetingNotes = Self.normalizedNoteString(snapshot.postMeetingNotes)
        let dataStore = self.dataStore

        let writeOperation: @Sendable () async -> Void = {
            guard !Task.isCancelled else { return }
            if let canPersist, !canPersist() { return }
            _ = await dataStore.performBackgroundWrite { context in
                if let canPersist, !canPersist() { return }
                var descriptor = FetchDescriptor<MeetingEntry>(
                    predicate: #Predicate { $0.id == sessionID }
                )
                descriptor.fetchLimit = 1
                guard let entry = try? context.fetch(descriptor).first else { return }
                guard entry.syncDeletedAt == nil else { return }
                if let expectedActiveJSONLPath, entry.activeJSONLPath != expectedActiveJSONLPath {
                    return
                }
                if entry.userNotes != normalizedUserNotes {
                    entry.userNotes = normalizedUserNotes
                }
                if entry.postMeetingNotes != normalizedPostMeetingNotes {
                    entry.postMeetingNotes = normalizedPostMeetingNotes
                }
                if entry.bookmarks != snapshot.bookmarks {
                    entry.bookmarks = snapshot.bookmarks
                }
            }
        }

        if let serializeMutation {
            await serializeMutation(sessionID, writeOperation)
        } else {
            await writeOperation()
        }
    }

    private static func normalizedNoteString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
