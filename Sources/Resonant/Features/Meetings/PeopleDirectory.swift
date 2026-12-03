import AppKit
import Contacts
import CryptoKit
import Foundation
import Observation
import SwiftUI

struct PersonProfile: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let email: String?
    let meetingIDs: [UUID]
    let totalDurationSeconds: Double
    let lastMeetingDate: Date
    let initials: String

    var meetingCount: Int { meetingIDs.count }
}

enum PeopleDirectoryBuilder {
    struct MeetingInput: Sendable {
        let id: UUID
        let startedAt: Date
        let durationSeconds: Double
        let organizerName: String?
        let attendeeNames: [String]
        let attendeeEmails: [String]
        let isActive: Bool
    }

    static func build(
        from entries: [MeetingEntry],
        excludingEmail: String? = nil,
        excludingDisplayName: String? = nil
    ) -> [PersonProfile] {
        let inputs = entries.map { entry in
            MeetingInput(
                id: entry.id,
                startedAt: entry.startedAt,
                durationSeconds: entry.durationSeconds,
                organizerName: entry.organizerName,
                attendeeNames: entry.attendeeNames,
                attendeeEmails: entry.attendeeEmails,
                isActive: entry.activeJSONLPath != nil
            )
        }
        return build(
            from: inputs,
            excludingEmail: excludingEmail,
            excludingDisplayName: excludingDisplayName
        )
    }

    static func build(
        from meetings: [MeetingInput],
        excludingEmail: String? = nil,
        excludingDisplayName: String? = nil
    ) -> [PersonProfile] {
        let excludedEmail = normalizedEmail(excludingEmail)
        let excludedName = normalizedText(excludingDisplayName)?.lowercased()

        struct MutablePerson {
            var id: String
            var displayName: String
            var email: String?
            var meetingIDs: [UUID]
            var seenMeetingIDs: Set<UUID>
            var totalDurationSeconds: Double
            var lastMeetingDate: Date
        }

        var peopleByID: [String: MutablePerson] = [:]

        func isExcluded(name: String?, email: String?) -> Bool {
            if let excludedEmail, let email, email == excludedEmail {
                return true
            }
            if let excludedName, let name, name.lowercased() == excludedName {
                return true
            }
            return false
        }

        func record(
            key: String,
            displayName: String,
            email: String?,
            meeting: MeetingInput
        ) {
            if var existing = peopleByID[key] {
                if !existing.seenMeetingIDs.contains(meeting.id) {
                    existing.seenMeetingIDs.insert(meeting.id)
                    existing.meetingIDs.append(meeting.id)
                    existing.totalDurationSeconds += max(0, meeting.durationSeconds)
                }
                if meeting.startedAt > existing.lastMeetingDate {
                    existing.lastMeetingDate = meeting.startedAt
                }
                // Upgrade an email-derived fallback name to a real human display name when seen.
                if existing.displayName.contains("@") || existing.displayName == Self.fallbackDisplayName(fromEmail: existing.email ?? ""),
                   !displayName.contains("@"),
                   displayName.caseInsensitiveCompare(existing.displayName) != .orderedSame {
                    existing.displayName = displayName
                }
                if existing.email == nil, let email {
                    existing.email = email
                }
                peopleByID[key] = existing
            } else {
                peopleByID[key] = MutablePerson(
                    id: key,
                    displayName: displayName,
                    email: email,
                    meetingIDs: [meeting.id],
                    seenMeetingIDs: [meeting.id],
                    totalDurationSeconds: max(0, meeting.durationSeconds),
                    lastMeetingDate: meeting.startedAt
                )
            }
        }

        var pendingNameOnlyRecords: [(name: String, meeting: MeetingInput)] = []

        // Pass 1: Collect all email-backed identities across every meeting first
        // (including email-only organizers/attendees) so meeting ordering never
        // splits a person's history across separate name-only and email profiles.
        for meeting in meetings where !meeting.isActive {
            var emailSet = Set(meeting.attendeeEmails.compactMap(normalizedEmail))
            var rawNames: [String] = []
            if let organizer = normalizedText(meeting.organizerName) {
                rawNames.append(organizer)
            }
            for name in meeting.attendeeNames {
                if let clean = normalizedText(name) {
                    rawNames.append(clean)
                }
            }

            // Include emails that appear only in organizerName or attendeeNames.
            for raw in rawNames where raw.contains("@") {
                if let email = normalizedEmail(raw) {
                    emailSet.insert(email)
                }
            }

            let meetingEmails = Array(emailSet).sorted()
            var matchedNameByEmail: [String: String] = [:]

            for raw in rawNames {
                if raw.contains("@"), let email = normalizedEmail(raw) {
                    if !isExcluded(name: nil, email: email) {
                        matchedNameByEmail[email] = matchedNameByEmail[email] ?? Self.fallbackDisplayName(fromEmail: email)
                    }
                } else {
                    if let matchedEmail = Self.bestMatchingEmail(forName: raw, among: meetingEmails) {
                        matchedNameByEmail[matchedEmail] = raw
                    } else if !isExcluded(name: raw, email: nil) {
                        pendingNameOnlyRecords.append((name: raw, meeting: meeting))
                    }
                }
            }

            for email in meetingEmails {
                let candidateName = matchedNameByEmail[email] ?? Self.fallbackDisplayName(fromEmail: email)
                guard !isExcluded(name: candidateName, email: email) else { continue }
                record(
                    key: email,
                    displayName: candidateName,
                    email: email,
                    meeting: meeting
                )
            }
        }

        // Pass 2: Merge name-only records into an email-backed profile when the
        // normalized display name unambiguously maps to a single email identity.
        for item in pendingNameOnlyRecords {
            let lowerName = item.name.lowercased()
            let matchingEmailProfiles = peopleByID.values.filter {
                $0.email != nil && $0.displayName.lowercased() == lowerName
            }
            if matchingEmailProfiles.count == 1, let match = matchingEmailProfiles.first {
                record(
                    key: match.id,
                    displayName: item.name,
                    email: match.email,
                    meeting: item.meeting
                )
            } else {
                record(
                    key: "name:\(lowerName)",
                    displayName: item.name,
                    email: nil,
                    meeting: item.meeting
                )
            }
        }

        return peopleByID.values
            .map { person in
                PersonProfile(
                    id: person.id,
                    displayName: person.displayName,
                    email: person.email,
                    meetingIDs: person.meetingIDs,
                    totalDurationSeconds: person.totalDurationSeconds,
                    lastMeetingDate: person.lastMeetingDate,
                    initials: ProfileAvatarManager.initials(
                        displayName: person.displayName,
                        email: person.email
                    )
                )
            }
            .sorted { lhs, rhs in
                if lhs.lastMeetingDate != rhs.lastMeetingDate {
                    return lhs.lastMeetingDate > rhs.lastMeetingDate
                }
                if lhs.meetingCount != rhs.meetingCount {
                    return lhs.meetingCount > rhs.meetingCount
                }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    nonisolated static func fallbackDisplayName(fromEmail email: String) -> String {
        let local = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
        let parts = local
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
        let joined = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? email : joined
    }

    nonisolated private static func bestMatchingEmail(forName name: String, among emails: [String]) -> String? {
        let tokens = name
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 2 }
        guard !tokens.isEmpty else { return nil }

        let matches = emails.filter { email in
            let local = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
            let localTokens = local
                .lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
            if tokens.allSatisfy({ token in localTokens.contains(token) || local.contains(token) }) {
                return true
            }
            if let first = tokens.first, localTokens.first == first {
                return true
            }
            return false
        }

        // Only link when unambiguous within this meeting.
        return matches.count == 1 ? matches.first : nil
    }

    nonisolated private static func normalizedEmail(_ raw: String?) -> String? {
        guard let trimmed = normalizedText(raw)?.lowercased(),
              trimmed.contains("@"),
              !trimmed.hasPrefix("@"),
              !trimmed.hasSuffix("@") else {
            return nil
        }
        return trimmed
    }

    nonisolated private static func normalizedText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Resolves circular profile avatars for people in meetings using a layered,
/// privacy-first lookup:
///   1. User-uploaded custom photo override for that email
///   2. Local macOS Contacts photo matching the email address (when authorized)
///   3. Optional Gravatar lookup (`SHA-256(email)` with `d=404`, cached on disk)
///   4. Deterministic colored monogram fallback
@MainActor
@Observable
final class PersonAvatarManager {

    private(set) var imagesByKey: [String: NSImage] = [:]
    private(set) var contactsAuthorizationStatus: CNAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    var uploadError: String?

    private let storageDirectory: URL
    private let fileManager: FileManager
    private let gravatarFetcher: @Sendable (URL) async throws -> Data?
    private var contactsImageDataByEmail: [String: Data] = [:]
    private var hasLoadedContactsIndex = false
    private var contactsLoadTask: Task<Void, Never>?
    private var inFlightGravatarKeys: Set<String> = []
    private var missedGravatarTimestamps: [String: Date] = [:]
    private var gravatarMissPersistTask: Task<Void, Never>?
    private nonisolated static let gravatarMissTTL: TimeInterval = 7 * 24 * 60 * 60

    init(
        storageDirectory: URL? = nil,
        fileManager: FileManager = .default,
        gravatarFetcher: (@Sendable (URL) async throws -> Data?)? = nil
    ) {
        self.fileManager = fileManager
        self.storageDirectory = storageDirectory
            ?? AppSupportPaths.resonantRoot(fileManager: fileManager)
                .appendingPathComponent("people-avatars", isDirectory: true)
        self.gravatarFetcher = gravatarFetcher ?? { url in
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 10
            )
            request.setValue("image/*", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 { return nil }
            guard (200...299).contains(http.statusCode),
                  data.count <= ProfileAvatarManager.maxRemoteDownloadBytes else {
                return nil
            }
            return data
        }
        self.missedGravatarTimestamps = Self.loadMissedGravatarTimestamps(
            from: self.storageDirectory.appendingPathComponent("gravatar-misses.json", isDirectory: false)
        )
    }

    func image(for email: String?) -> NSImage? {
        guard let normalized = Self.normalizedEmail(email) else { return nil }
        let key = Self.sanitizedEmailKey(for: normalized)
        return imagesByKey[key]
    }

    func hasCustomPhoto(for email: String?) -> Bool {
        guard let normalized = Self.normalizedEmail(email) else { return false }
        return fileManager.fileExists(atPath: customPhotoURL(forKey: Self.sanitizedEmailKey(for: normalized)).path)
    }

    func prefetch(emails: [String], allowGravatar: Bool) {
        contactsAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        let normalizedEmails = Array(Set(emails.compactMap(Self.normalizedEmail)))
        guard !normalizedEmails.isEmpty else { return }

        if contactsAuthorizationStatus == .authorized, !hasLoadedContactsIndex, contactsLoadTask == nil {
            contactsLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await Task.detached(priority: .utility) {
                    Self.loadContactsPhotoIndex()
                }.value
                self.contactsImageDataByEmail = loaded
                self.hasLoadedContactsIndex = true
                self.contactsLoadTask = nil
                self.resolveEmails(normalizedEmails, allowGravatar: allowGravatar)
            }
            // Still resolve custom/cached photos immediately while Contacts loads.
        }

        resolveEmails(normalizedEmails, allowGravatar: allowGravatar)
    }

    @discardableResult
    func requestContactsAccessAndReload(emails: [String], allowGravatar: Bool) async -> Bool {
        let store = CNContactStore()
        let currentStatus = CNContactStore.authorizationStatus(for: .contacts)
        if currentStatus == .notDetermined {
            _ = try? await store.requestAccess(for: .contacts)
        }
        let updatedStatus = CNContactStore.authorizationStatus(for: .contacts)
        contactsAuthorizationStatus = updatedStatus
        guard updatedStatus == .authorized else { return false }

        hasLoadedContactsIndex = false
        contactsLoadTask?.cancel()
        contactsLoadTask = nil
        let loaded = await Task.detached(priority: .utility) {
            Self.loadContactsPhotoIndex()
        }.value
        contactsImageDataByEmail = loaded
        hasLoadedContactsIndex = true
        resolveEmails(Array(Set(emails.compactMap(Self.normalizedEmail))), allowGravatar: allowGravatar)
        return true
    }

    @discardableResult
    func uploadCustomPhoto(from fileURL: URL, for email: String) -> Bool {
        uploadError = nil
        guard let normalized = Self.normalizedEmail(email) else {
            uploadError = "A valid email address is required to save a custom contact photo."
            return false
        }

        do {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
            if let fileSize = values?.fileSize, fileSize > ProfileAvatarManager.maxUploadBytes {
                throw ProfileAvatarManager.AvatarUploadError.fileTooLarge(maxBytes: ProfileAvatarManager.maxUploadBytes)
            }

            let rawData: Data
            do {
                rawData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            } catch {
                throw ProfileAvatarManager.AvatarUploadError.unreadableImage
            }

            let normalizedData = try ProfileAvatarManager.normalizeImageData(
                rawData,
                targetPixelSize: ProfileAvatarManager.recommendedPixelSize,
                minimumPixelSize: ProfileAvatarManager.minimumUploadPixelSize,
                maxBytes: ProfileAvatarManager.maxUploadBytes
            )

            try fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let key = Self.sanitizedEmailKey(for: normalized)
            try normalizedData.write(to: customPhotoURL(forKey: key), options: .atomic)

            guard let image = NSImage(data: normalizedData) else {
                throw ProfileAvatarManager.AvatarUploadError.encodingFailed
            }
            imagesByKey[key] = image
            return true
        } catch {
            uploadError = error.localizedDescription
            return false
        }
    }

    func removeCustomPhoto(for email: String, allowGravatar: Bool) {
        uploadError = nil
        guard let normalized = Self.normalizedEmail(email) else { return }
        let key = Self.sanitizedEmailKey(for: normalized)
        let url = customPhotoURL(forKey: key)
        if fileManager.fileExists(atPath: url.path) {
            try? fileManager.removeItem(at: url)
        }
        imagesByKey.removeValue(forKey: key)
        missedGravatarTimestamps.removeValue(forKey: key)
        persistMissedGravatarTimestamps()
        resolveEmails([normalized], allowGravatar: allowGravatar)
    }

    // MARK: - Pure Helpers

    nonisolated static func normalizedEmail(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty,
              trimmed.contains("@"),
              !trimmed.hasPrefix("@"),
              !trimmed.hasSuffix("@") else {
            return nil
        }
        return trimmed
    }

    nonisolated static func sanitizedEmailKey(for email: String) -> String {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func gravatarURL(for email: String, pixelSize: Int = 128) -> URL? {
        guard let normalized = normalizedEmail(email) else { return nil }
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return URL(string: "https://www.gravatar.com/avatar/\(hex)?s=\(pixelSize)&d=404")
    }

    nonisolated static func avatarTint(for seed: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.22, green: 0.52, blue: 0.93),
            Color(red: 0.27, green: 0.67, blue: 0.44),
            Color(red: 0.89, green: 0.59, blue: 0.16),
            Color(red: 0.74, green: 0.28, blue: 0.24),
            Color(red: 0.49, green: 0.36, blue: 0.85),
            Color(red: 0.13, green: 0.62, blue: 0.68),
        ]
        let hash = seed.lowercased().utf8.reduce(UInt64(5381)) { (($0 &<< 5) &+ $0) &+ UInt64($1) }
        return palette[Int(hash % UInt64(palette.count))]
    }

    // MARK: - Private Resolution

    private func resolveEmails(_ emails: [String], allowGravatar: Bool) {
        for email in emails {
            let key = Self.sanitizedEmailKey(for: email)

            // 1. Custom override always wins.
            if let custom = loadDiskImage(at: customPhotoURL(forKey: key)) {
                imagesByKey[key] = custom
                continue
            }

            // 2. Local macOS Contacts match.
            if let contactData = contactsImageDataByEmail[email],
               let contactImage = NSImage(data: contactData) {
                imagesByKey[key] = contactImage
                continue
            }

            // 3. Cached Gravatar on disk.
            if allowGravatar, let cached = loadDiskImage(at: gravatarCacheURL(forKey: key)) {
                imagesByKey[key] = cached
                continue
            }

            // 4. Async Gravatar fetch (when enabled and not recently missed).
            guard allowGravatar,
                  imagesByKey[key] == nil,
                  !inFlightGravatarKeys.contains(key),
                  !isGravatarRecentlyMissed(forKey: key),
                  let url = Self.gravatarURL(for: email) else {
                continue
            }

            inFlightGravatarKeys.insert(key)
            let fetcher = gravatarFetcher
            let cacheURL = gravatarCacheURL(forKey: key)
            let directory = storageDirectory

            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.inFlightGravatarKeys.remove(key) }

                do {
                    guard let rawData = try await fetcher(url) else {
                        self.recordGravatarMiss(forKey: key)
                        return
                    }
                    let normalizedData = try await Task.detached(priority: .utility) {
                        try ProfileAvatarManager.normalizeImageData(
                            rawData,
                            targetPixelSize: ProfileAvatarManager.recommendedPixelSize,
                            minimumPixelSize: ProfileAvatarManager.minimumRemotePixelSize,
                            maxBytes: ProfileAvatarManager.maxRemoteDownloadBytes
                        )
                    }.value

                    await Task.detached(priority: .utility) {
                        let fm = FileManager.default
                        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
                        try? normalizedData.write(to: cacheURL, options: .atomic)
                    }.value

                    guard !self.hasCustomPhoto(for: email),
                          let image = NSImage(data: normalizedData) else {
                        return
                    }
                    self.imagesByKey[key] = image
                } catch {
                    self.recordGravatarMiss(forKey: key)
                }
            }
        }
    }

    private func isGravatarRecentlyMissed(forKey key: String, now: Date = Date()) -> Bool {
        guard let missedAt = missedGravatarTimestamps[key] else { return false }
        return now.timeIntervalSince(missedAt) < Self.gravatarMissTTL
    }

    private func recordGravatarMiss(forKey key: String) {
        missedGravatarTimestamps[key] = Date()
        persistMissedGravatarTimestamps()
    }

    private var gravatarMissesFileURL: URL {
        storageDirectory.appendingPathComponent("gravatar-misses.json", isDirectory: false)
    }

    private func persistMissedGravatarTimestamps() {
        let now = Date()
        let active = missedGravatarTimestamps.filter { now.timeIntervalSince($0.value) < Self.gravatarMissTTL }
        missedGravatarTimestamps = active
        let targetURL = gravatarMissesFileURL
        let directory = storageDirectory
        gravatarMissPersistTask?.cancel()
        gravatarMissPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            let snapshot = self.missedGravatarTimestamps
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                if let data = try? encoder.encode(snapshot) {
                    try? data.write(to: targetURL, options: .atomic)
                }
            }.value
        }
    }

    private nonisolated static func loadMissedGravatarTimestamps(from url: URL) -> [String: Date] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([String: Date].self, from: data) else { return [:] }
        let now = Date()
        return decoded.filter { now.timeIntervalSince($0.value) < gravatarMissTTL }
    }

    private func customPhotoURL(forKey key: String) -> URL {
        storageDirectory.appendingPathComponent("custom-\(key).png", isDirectory: false)
    }

    private func gravatarCacheURL(forKey key: String) -> URL {
        storageDirectory.appendingPathComponent("gravatar-\(key).png", isDirectory: false)
    }

    private func loadDiskImage(at url: URL) -> NSImage? {
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return NSImage(data: data)
    }

    nonisolated private static func loadContactsPhotoIndex() -> [String: Data] {
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            return [:]
        }
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactImageDataAvailableKey as CNKeyDescriptor,
            CNContactThumbnailImageDataKey as CNKeyDescriptor,
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.unifyResults = true

        var index: [String: Data] = [:]
        try? store.enumerateContacts(with: request) { contact, _ in
            guard contact.imageDataAvailable,
                  let imageData = contact.thumbnailImageData,
                  !imageData.isEmpty else {
                return
            }
            for emailValue in contact.emailAddresses {
                let raw = String(emailValue.value)
                if let normalized = normalizedEmail(raw), index[normalized] == nil {
                    index[normalized] = imageData
                }
            }
        }
        return index
    }
}
