import Foundation

typealias MeetingSpeakerAliasMap = [String: String]

enum MeetingSpeakerAliasResolver {

    static func normalized(_ aliases: MeetingSpeakerAliasMap) -> MeetingSpeakerAliasMap {
        aliases.reduce(into: [:]) { result, entry in
            let storageKey = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let alias = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !storageKey.isEmpty, !alias.isEmpty else { return }
            result[storageKey] = alias
        }
    }

    static func mergedAliases(
        existing: MeetingSpeakerAliasMap,
        speakers: [MeetingSpeaker],
        captureContext: MeetingCaptureContext?,
        userDisplayName: String?,
        userEmail: String?
    ) -> MeetingSpeakerAliasMap {
        var merged = normalized(existing)
        let inferred = inferredAliases(
            speakers: speakers,
            captureContext: captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail
        )
        for (storageKey, alias) in inferred where merged[storageKey] == nil {
            merged[storageKey] = alias
        }
        return merged
    }

    static func inferredAliases(
        speakers: [MeetingSpeaker],
        captureContext: MeetingCaptureContext?,
        userDisplayName: String?,
        userEmail: String?
    ) -> MeetingSpeakerAliasMap {
        let uniqueSpeakers = Array(Set(speakers)).sorted(by: speakerSort)
        guard !uniqueSpeakers.isEmpty else { return [:] }

        var aliases: MeetingSpeakerAliasMap = [:]

        if uniqueSpeakers.contains(.you),
           let localName = normalizedName(userDisplayName) {
            aliases[MeetingSpeaker.you.storageKey] = localName
        }

        let remoteSpeakers = uniqueSpeakers.filter { $0 != .you }
        let inferredRemoteNames = inferredRemoteNames(
            from: captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail
        )

        // Acoustic diarization slots (Speaker 1, Speaker 2, …) do not carry
        // identity in a multi-person call. Only auto-assign when there is an
        // unambiguous 1:1 mapping (one remote speaker, one remote attendee);
        // otherwise keep neutral labels so we never attribute speech to the
        // wrong person or email.
        if remoteSpeakers.count == 1,
           inferredRemoteNames.count == 1,
           let onlyRemoteSpeaker = remoteSpeakers.first,
           let onlyRemoteName = inferredRemoteNames.first {
            aliases[onlyRemoteSpeaker.storageKey] = onlyRemoteName
        }

        return aliases
    }

    /// Deduplicated non-local attendee labels (names or emails) from the
    /// calendar invite, offered as quick-assign options in the speaker editor.
    static func candidateAttendeeLabels(
        from captureContext: MeetingCaptureContext?,
        userDisplayName: String?,
        userEmail: String?
    ) -> [String] {
        inferredRemoteNames(
            from: captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail
        )
    }

    static func storageKey(forTranscriptLabel label: String, aliases: MeetingSpeakerAliasMap) -> String? {
        let reverseLookup = reverseLookupTable(from: aliases)
        let normalizedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let storageKey = reverseLookup[normalizedLabel] {
            return storageKey
        }
        return MeetingSpeaker.legacySpeaker(forTranscriptLabel: label)?.storageKey
    }

    static func reverseLookupTable(from aliases: MeetingSpeakerAliasMap) -> [String: String] {
        let normalizedAliases = normalized(aliases)
        var reverse: [String: String] = [:]
        var duplicates = Set<String>()

        for (storageKey, alias) in normalizedAliases {
            let normalizedAlias = alias.lowercased()
            if reverse[normalizedAlias] != nil {
                duplicates.insert(normalizedAlias)
            } else {
                reverse[normalizedAlias] = storageKey
            }
        }

        for duplicate in duplicates {
            reverse.removeValue(forKey: duplicate)
        }

        return reverse
    }

    private static func inferredRemoteNames(
        from captureContext: MeetingCaptureContext?,
        userDisplayName: String?,
        userEmail: String?
    ) -> [String] {
        guard let captureContext else { return [] }

        let localName = normalizedName(userDisplayName)
        let localEmail = normalizedEmail(userEmail)

        var orderedPeople: [String] = []
        func appendPerson(_ candidate: String?) {
            guard let candidate = normalizedName(candidate),
                  !orderedPeople.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame })
            else {
                return
            }
            orderedPeople.append(candidate)
        }

        appendPerson(captureContext.organizerName)
        captureContext.attendeeNames.forEach(appendPerson)

        let filtered = orderedPeople.filter { person in
            !isLocalUser(person, localName: localName, localEmail: localEmail)
        }
        if !filtered.isEmpty {
            return filtered
        }

        // Fall back to non-local attendee emails if attendeeNames only had the local user.
        let remoteEmails = captureContext.attendeeEmails
            .compactMap(normalizedName)
            .filter { !isLocalUser($0, localName: localName, localEmail: localEmail) }
        if !remoteEmails.isEmpty {
            return remoteEmails
        }

        return []
    }

    private static func isLocalUser(
        _ candidate: String,
        localName: String?,
        localEmail: String?
    ) -> Bool {
        if let localName, candidate.caseInsensitiveCompare(localName) == .orderedSame {
            return true
        }
        if let localEmail, normalizedEmail(candidate) == localEmail {
            return true
        }
        return false
    }

    private static func speakerSort(_ lhs: MeetingSpeaker, _ rhs: MeetingSpeaker) -> Bool {
        speakerSortRank(lhs) < speakerSortRank(rhs)
    }

    private static func speakerSortRank(_ speaker: MeetingSpeaker) -> Int {
        switch speaker {
        case .you:
            return 0
        case .them:
            return 1
        case .participant(let id):
            if let index = MeetingSpeaker.participantIndex(for: id) {
                return 100 + index
            }
            return 999
        }
    }

    private static func normalizedName(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private static func normalizedEmail(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
