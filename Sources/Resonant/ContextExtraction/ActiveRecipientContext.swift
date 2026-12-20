import CoreGraphics
import Foundation

/// A high-confidence person shown as the active target of the focused
/// conversation composer. The first name is structured metadata rather than a
/// general bias term so it can only participate in the guarded greeting repair.
struct ActiveRecipientContext: Codable, Sendable, Hashable {
    let fullName: String
    let firstName: String
    let confidence: Double
}

enum ActiveRecipientEvidenceKind: String, Sendable {
    case heading
    case link
    case titledElement
    case staticText
    case button

    var isPrimaryHeaderEvidence: Bool {
        switch self {
        case .heading, .link, .titledElement:
            true
        case .staticText, .button:
            false
        }
    }
}

struct ActiveRecipientEvidence: Sendable, Equatable {
    let text: String
    let kind: ActiveRecipientEvidenceKind
    let frame: CGRect
}

struct ActiveRecipientEvidenceBatch: Sendable, Equatable {
    let evidence: [ActiveRecipientEvidence]
    let descendantPrimaryKind: ActiveRecipientEvidenceKind?
}

/// Converts an AX element's labeled attributes into evidence without losing
/// provenance. Descriptions/help can mention a person but are never themselves
/// proof that the element is the active header.
enum ActiveRecipientEvidenceFactory {
    static func make(
        role: String,
        title: String?,
        value: String?,
        description: String?,
        help: String?,
        frame: CGRect,
        inheritedPrimaryKind: ActiveRecipientEvidenceKind?
    ) -> ActiveRecipientEvidenceBatch {
        let ownPrimaryKind: ActiveRecipientEvidenceKind? = switch role {
        case "AXHeading": .heading
        case "AXLink": .link
        default: nil
        }
        let directKind: ActiveRecipientEvidenceKind? = if let ownPrimaryKind {
            ownPrimaryKind
        } else if role == "AXButton" {
            .button
        } else if role == "AXStaticText" {
            inheritedPrimaryKind ?? .staticText
        } else if let inheritedPrimaryKind {
            inheritedPrimaryKind
        } else if title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            .titledElement
        } else {
            nil
        }

        var evidence: [ActiveRecipientEvidence] = []
        var seen = Set<String>()
        func append(_ rawText: String?, kind: ActiveRecipientEvidenceKind?) {
            guard let kind, let rawText else { return }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...160).contains(text.count) else { return }
            let key = "\(kind.rawValue):\(text)"
            guard seen.insert(key).inserted else { return }
            evidence.append(ActiveRecipientEvidence(text: text, kind: kind, frame: frame))
        }

        append(title, kind: directKind)
        if ownPrimaryKind != nil
            || inheritedPrimaryKind != nil
            || role == "AXStaticText"
            || role == "AXButton" {
            append(value, kind: directKind)
        }
        append(description, kind: .staticText)
        append(help, kind: .staticText)

        let descendantPrimaryKind: ActiveRecipientEvidenceKind?
        if let ownPrimaryKind {
            descendantPrimaryKind = ownPrimaryKind
        } else if role == "AXButton" {
            descendantPrimaryKind = nil
        } else {
            descendantPrimaryKind = inheritedPrimaryKind
        }
        return ActiveRecipientEvidenceBatch(
            evidence: evidence,
            descendantPrimaryKind: descendantPrimaryKind
        )
    }
}

enum ActiveRecipientResolutionMode: Sendable, Equatable {
    case browserSocial
    case conversationPane
    case emailComposer
}

/// Cheap gates that run before any focused-ancestor traversal.
enum ActiveRecipientEligibility {
    private static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox",
    ]
    private static let emailComposerRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXWebArea", "AXGroup",
    ]

    static func resolutionMode(for hot: ContextExtractor.HotContext) -> ActiveRecipientResolutionMode? {
        guard let fingerprint = hot.targetFingerprint,
              fingerprint.isSensitiveInput != true,
              let role = fingerprint.role else {
            return nil
        }

        let surface = SurfaceClassifier.classify(hot: hot)
        if surface.kind == .email, [.compose, .reply].contains(surface.fieldKind) {
            if BrowserCatalog.isBrowser(hot.bundleId),
               SurfaceClassifier.hostName(from: hot.browserURL) == nil {
                return nil
            }
            return emailComposerRoles.contains(role) ? .emailComposer : nil
        }

        guard textInputRoles.contains(role) else {
            return nil
        }

        if BrowserCatalog.isBrowser(hot.bundleId) {
            guard SurfaceClassifier.hostName(from: hot.browserURL) != nil,
                  [.chat, .social].contains(surface.kind),
                  [.compose, .reply, .comment].contains(surface.fieldKind) else {
                return nil
            }
            return surface.kind == .social ? .browserSocial : .conversationPane
        }

        guard surface.kind == .chat,
              [.compose, .reply].contains(surface.fieldKind) else {
            return nil
        }
        return .conversationPane
    }

    static func allows(hot: ContextExtractor.HotContext) -> Bool {
        resolutionMode(for: hot) != nil
    }

    /// Accessibility labels are the second gate. LinkedIn classifies every
    /// focused field on `/feed/` as social/comment, so the focused element must
    /// positively look like a conversation composer and must not look like the
    /// global search box, a post comment, or a profile form. Native chat/email
    /// composers (e.g. Mac Catalyst WhatsApp or Messages) often expose only
    /// generic AXTextArea/AXTextField roles without English placeholder text,
    /// so `.conversationPane` accepts them unless they carry a search/form label.
    static func focusedElementLooksLikeConversationComposer(
        attributes: [String]
    ) -> Bool {
        focusedElementLooksLikeConversationComposer(
            attributes: attributes,
            mode: .browserSocial
        )
    }

    static func focusedElementLooksLikeConversationComposer(
        attributes: [String],
        mode: ActiveRecipientResolutionMode
    ) -> Bool {
        let normalized = attributes
            .joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .replacingOccurrences(
                of: #"[^a-z0-9]+"#,
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !normalized.isEmpty,
           rejectedComposerPhrases.contains(where: { containsPhrase($0, in: normalized) }) {
            return false
        }

        switch mode {
        case .browserSocial:
            guard !normalized.isEmpty else { return false }
            return acceptedComposerPhrases.contains(where: { containsPhrase($0, in: normalized) })
        case .conversationPane:
            return true
        case .emailComposer:
            for rawAttribute in attributes {
                let item = rawAttribute
                    .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .lowercased()
                    .replacingOccurrences(
                        of: #"[^a-z0-9]+"#,
                        with: " ",
                        options: .regularExpression
                    )
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !item.isEmpty, !item.hasPrefix("ax") else { continue }
                if emailHeaderExactLabels.contains(item)
                    || rejectedEmailHeaderPhrases.contains(where: { containsPhrase($0, in: item) }) {
                    return false
                }
            }
            return true
        }
    }

    private static func containsPhrase(_ phrase: String, in value: String) -> Bool {
        (" " + value + " ").contains(" " + phrase + " ")
    }

    private static let acceptedComposerPhrases = [
        "message", "write a message", "send a message", "message body",
        "compose", "compose message", "reply message", "email body",
        "mail body", "chat message", "type a message", "nachricht",
        "nachricht schreiben", "ecrire un message", "escribir un mensaje",
        "imessage", "text message", "whatsapp",
    ]

    private static let emailHeaderExactLabels: Set<String> = [
        "to", "from", "cc", "bcc", "subject", "an", "von", "betreff",
    ]

    private static let rejectedEmailHeaderPhrases = [
        "subject", "add a subject", "recipients", "to field", "cc", "bcc",
    ]

    private static let rejectedComposerPhrases = [
        "axsearchfield", "search", "search messages", "search chats",
        "search or start new chat", "global search", "suchen", "rechercher", "buscar",
        "query", "filter",
        "comment", "add a comment", "write a comment", "reply to comment",
        "create a post", "post an update", "share a post", "post your reply",
        "write a reply", "reply to post", "reply to this post",
        "first name", "last name", "email address", "phone number",
        "username", "password",
    ]
}

/// Pure role/geometry resolver. AX collection is intentionally separate so the
/// ambiguous cases are deterministic and unit-testable.
enum ActiveRecipientResolver {
    private static let minimumScopeWidth: CGFloat = 220
    private static let minimumScopeHeight: CGFloat = 180
    private static let headerBandFraction: CGFloat = 0.32
    private static let nativeTopHeaderFraction: CGFloat = 0.20
    private static let maxNativeHeaderHeight: CGFloat = 64

    static func resolve(
        scopeFrame: CGRect,
        composerFrame: CGRect,
        evidence: [ActiveRecipientEvidence],
        mode: ActiveRecipientResolutionMode = .browserSocial,
        knownFirstNames: Set<String> = []
    ) -> ActiveRecipientContext? {
        guard scopeFrame.width >= minimumScopeWidth,
              scopeFrame.height >= minimumScopeHeight,
              scopeFrame.contains(CGPoint(x: composerFrame.midX, y: composerFrame.midY))
        else {
            return nil
        }

        let distanceToMinY = abs(composerFrame.midY - scopeFrame.minY)
        let distanceToMaxY = abs(scopeFrame.maxY - composerFrame.midY)
        let composerIsNearMinY = distanceToMinY <= distanceToMaxY
        let nearestEdgeDistance = min(distanceToMinY, distanceToMaxY)
        let maxEdgeFraction: CGFloat = mode == .emailComposer ? 0.55 : 0.42
        guard nearestEdgeDistance <= scopeFrame.height * maxEdgeFraction else { return nil }

        if mode == .emailComposer {
            switch resolveEmailToRecipient(
                scopeFrame: scopeFrame,
                composerFrame: composerFrame,
                evidence: evidence,
                composerIsNearMinY: composerIsNearMinY
            ) {
            case .resolved(let recipient):
                return recipient
            case .ambiguous, .notFound:
                return nil
            }
        }

        let allowSingleWord = mode == .conversationPane
        let rawPrimaryNames = evidence
            .filter { item in
                let clippedFrame = item.frame.intersection(scopeFrame)
                return item.kind.isPrimaryHeaderEvidence
                    && !clippedFrame.isNull
                    && !clippedFrame.isEmpty
                    && isInComposerColumn(clippedFrame, composerFrame: composerFrame)
                    && isInHeaderBand(
                        clippedFrame,
                        scopeFrame: scopeFrame,
                        composerIsNearMinY: composerIsNearMinY,
                        fraction: headerBandFraction
                    )
            }
            .flatMap { personNameCandidates(from: $0.text, allowSingleWord: allowSingleWord) }

        var canonicalToDisplay: [String: String] = [:]
        var usedTopStripFallback = false
        let multiPrimaryNames = rawPrimaryNames.filter { $0.contains(where: \.isWhitespace) }
        let singlePrimaryNames = rawPrimaryNames.filter {
            !$0.contains(where: \.isWhitespace)
                && (knownFirstNames.contains(canonicalName($0))
                    || ContextEntityExtractor.isFramedPersonalName($0))
        }
        for name in (multiPrimaryNames.isEmpty ? singlePrimaryNames : multiPrimaryNames) {
            canonicalToDisplay[canonicalName(name)] = name
        }

        if canonicalToDisplay.isEmpty, mode == .conversationPane {
            let rawStripNames = evidence
                .filter { item in
                    guard item.kind == .button || item.kind == .staticText else { return false }
                    let clippedFrame = item.frame.intersection(scopeFrame)
                    return !clippedFrame.isNull
                        && !clippedFrame.isEmpty
                        && clippedFrame.height <= maxNativeHeaderHeight
                        && isInComposerColumn(clippedFrame, composerFrame: composerFrame)
                        && isInHeaderBand(
                            clippedFrame,
                            scopeFrame: scopeFrame,
                            composerIsNearMinY: composerIsNearMinY,
                            fraction: nativeTopHeaderFraction
                        )
                }
                .flatMap { personNameCandidates(from: $0.text, allowSingleWord: true) }

            let multiStripNames = rawStripNames.filter { $0.contains(where: \.isWhitespace) }
            let singleStripNames = rawStripNames.filter {
                !$0.contains(where: \.isWhitespace)
                    && (knownFirstNames.contains(canonicalName($0))
                        || ContextEntityExtractor.isFramedPersonalName($0))
            }
            for name in (multiStripNames.isEmpty ? singleStripNames : multiStripNames) {
                canonicalToDisplay[canonicalName(name)] = name
            }
            usedTopStripFallback = !canonicalToDisplay.isEmpty
        }

        guard canonicalToDisplay.count == 1,
              let fullName = canonicalToDisplay.values.first else {
            return nil
        }

        let parts = fullName.split(whereSeparator: \.isWhitespace)
        let minParts = allowSingleWord ? 1 : 2
        guard (minParts...4).contains(parts.count), let first = parts.first else { return nil }
        let firstName = String(first)
        guard firstName.count >= 2 else { return nil }

        let corroborated = knownFirstNames.contains(canonicalName(firstName))
            || evidence.contains { item in
                guard !item.kind.isPrimaryHeaderEvidence else { return false }
                let normalized = canonicalName(item.text)
                if normalized == canonicalName(fullName) {
                    return false
                }
                return normalized.contains(canonicalName(fullName))
                    || containsWholeWord(canonicalName(firstName), in: normalized)
            }

        let confidence: Double
        if corroborated {
            confidence = 0.96
        } else if parts.count == 1 {
            confidence = 0.85
        } else {
            confidence = usedTopStripFallback ? 0.91 : 0.92
        }

        return ActiveRecipientContext(
            fullName: fullName,
            firstName: firstName,
            confidence: confidence
        )
    }

    private static func isInComposerColumn(
        _ frame: CGRect,
        composerFrame: CGRect
    ) -> Bool {
        let padding = max(48, composerFrame.width * 0.25)
        return frame.midX >= composerFrame.minX - padding
            && frame.midX <= composerFrame.maxX + padding
    }

    private static func isInHeaderBand(
        _ frame: CGRect,
        scopeFrame: CGRect,
        composerIsNearMinY: Bool,
        fraction: CGFloat
    ) -> Bool {
        if composerIsNearMinY {
            return frame.midY >= scopeFrame.maxY - (scopeFrame.height * fraction)
        }
        return frame.midY <= scopeFrame.minY + (scopeFrame.height * fraction)
    }

    private enum EmailToLookup {
        case notFound
        case ambiguous
        case resolved(ActiveRecipientContext)
    }

    private static let emailToLabels: Set<String> = ["to", "an", "à"]
    private static let emailBoundaryRowLabels: Set<String> = [
        "cc", "bcc", "kopie", "blindkopie",
    ]
    private static let emailNextRowBoundaryLabels: Set<String> = [
        "cc", "bcc", "subject", "from", "reply-to", "reply to",
        "kopie", "blindkopie", "betreff", "von", "objet", "de", "asunto",
    ]
    private static let emailIgnoredRowLabels: Set<String> = [
        "to", "an", "à", "cc", "bcc", "kopie", "blindkopie",
        "add", "add recipients", "recipients", "remove", "delete", "clear", "edit", "×", "x",
    ]
    private static let emailControlButtonLabels: Set<String> = emailIgnoredRowLabels.union([
        "add contact", "add contacts", "insert contact", "contacts", "address book",
        "expand", "collapse", "more", "options", "choose", "select", "show", "hide",
        "close", "cancel", "send", "attach", "cc/bcc", "cc & bcc", "add cc", "add bcc",
        "show cc", "show bcc", "kontakte", "adressbuch", "kontakte hinzufügen",
        "empfänger", "empfänger hinzufügen",
    ])
    private static let emailInlineSuffixPattern =
        #"\s*[<(\[]\s*[^\s@<>()\[\]]+@[^\s@<>()\[\]]+\s*[>)\]]\s*$"#
    private static let rawEmailAddressPattern =
        #"[^\s@<>()\[\],;]+@[^\s@<>()\[\],;]+"#
    private static let collapsedRecipientIndicatorPattern =
        #"(?:^|[\s,;])\+\d+(?:$|[\s,;])|(?i)\b\d+\s+(?:more|others?)\b"#

    private static func resolveEmailToRecipient(
        scopeFrame: CGRect,
        composerFrame: CGRect,
        evidence: [ActiveRecipientEvidence],
        composerIsNearMinY: Bool
    ) -> EmailToLookup {
        let headerEvidence = evidence.compactMap { item -> (item: ActiveRecipientEvidence, frame: CGRect)? in
            let clipped = item.frame.intersection(scopeFrame)
            guard !clipped.isNull,
                  !clipped.isEmpty,
                  isInComposerColumn(clipped, composerFrame: composerFrame),
                  isInHeaderBand(
                      clipped,
                      scopeFrame: scopeFrame,
                      composerIsNearMinY: composerIsNearMinY,
                      fraction: 0.55
                  ) else {
                return nil
            }
            return (item, clipped)
        }

        var names: [String: String] = [:]
        var namedFrames: [CGRect] = []
        var rawEmailFrames: [CGRect] = []
        var emailAddresses: Set<String> = []
        var addressChips: [(address: String, frame: CGRect)] = []
        var unresolvedChipFrames: [CGRect] = []
        var foundAnyToSignal = false
        var isAmbiguous = false

        func recordRecipientText(
            _ text: String,
            kind: ActiveRecipientEvidenceKind,
            frame: CGRect
        ) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalizedControl = trimmed
                .trimmingCharacters(in: CharacterSet(charactersIn: ":.…"))
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .lowercased()
            if !trimmed.contains("@") && emailControlButtonLabels.contains(normalizedControl) {
                return
            }
            if containsCollapsedRecipientIndicator(in: trimmed) {
                isAmbiguous = true
                return
            }
            let addresses = extractEmailAddresses(in: trimmed)
            if Set(addresses).count > 1 {
                isAmbiguous = true
                return
            }
            for address in addresses {
                emailAddresses.insert(address)
                addressChips.append((address: address, frame: frame))
            }
            let rawParts = trimmed
                .components(separatedBy: CharacterSet(charactersIn: ",;"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if rawParts.count > 1 {
                isAmbiguous = true
                return
            }
            guard let rawSingle = rawParts.first else {
                if trimmed.contains("@") || !addresses.isEmpty {
                    rawEmailFrames.append(frame)
                }
                return
            }
            let single = strippingInlineEmailSuffixes(from: rawSingle)
            if containsCollapsedRecipientIndicator(in: single) {
                isAmbiguous = true
                return
            }
            guard !single.isEmpty else {
                if trimmed.contains("@") || !addresses.isEmpty {
                    rawEmailFrames.append(frame)
                }
                return
            }
            if single.contains("@") {
                rawEmailFrames.append(frame)
                return
            }
            let candidates = personNameCandidates(from: single, allowSingleWord: true)
            if candidates.isEmpty {
                if !addresses.isEmpty {
                    rawEmailFrames.append(frame)
                } else if kind != .heading,
                          looksLikeUnresolvedRecipientText(single) {
                    unresolvedChipFrames.append(frame)
                }
                return
            }
            for candidate in candidates {
                names[canonicalName(candidate)] = candidate
                namedFrames.append(frame)
            }
        }

        func offsetTowardComposer(_ y: CGFloat, from baseY: CGFloat) -> CGFloat {
            composerIsNearMinY ? (baseY - y) : (y - baseY)
        }

        func scanRowSiblings(anchorIndex: Int, anchorFrame: CGRect, isInlineAnchor: Bool) {
            let rowTolerance = max(20, anchorFrame.height * 0.75)
            let sameRowSiblings = headerEvidence.enumerated()
                .filter { index, entry in
                    guard index != anchorIndex else { return false }
                    let frame = entry.frame
                    let tolerance = max(20, max(anchorFrame.height, frame.height) * 0.75)
                    return abs(frame.midY - anchorFrame.midY) <= tolerance
                        && frame.minX >= anchorFrame.maxX - 8
                }
                .sorted { lhs, rhs in
                    if lhs.element.frame.minX == rhs.element.frame.minX {
                        return lhs.element.frame.midY < rhs.element.frame.midY
                    }
                    return lhs.element.frame.minX < rhs.element.frame.minX
                }

            for (_, entry) in sameRowSiblings {
                let rawText = entry.item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let lowered = rawText.trimmingCharacters(in: CharacterSet(charactersIn: ":")).lowercased()
                if emailBoundaryRowLabels.contains(lowered)
                    || rawText.range(
                        of: #"^(?:cc|bcc|kopie|blindkopie)\s*:"#,
                        options: [.regularExpression, .caseInsensitive]
                    ) != nil {
                    break
                }
                guard !rawText.isEmpty, !emailIgnoredRowLabels.contains(lowered) else {
                    continue
                }
                recordRecipientText(rawText, kind: entry.item.kind, frame: entry.frame)
                if isAmbiguous {
                    return
                }
            }

            let maxDistanceToComposer = composerIsNearMinY
                ? max(0, anchorFrame.midY - composerFrame.maxY)
                : max(0, composerFrame.minY - anchorFrame.midY)
            guard maxDistanceToComposer > rowTolerance else { return }

            var nextBoundaryDelta = maxDistanceToComposer
            for (index, entry) in headerEvidence.enumerated() where index != anchorIndex {
                let delta = offsetTowardComposer(entry.frame.midY, from: anchorFrame.midY)
                guard delta > rowTolerance, delta < nextBoundaryDelta else { continue }
                let isUnlabelledFullWidthRow = entry.frame.minX <= anchorFrame.minX + 12
                    && entry.frame.width >= composerFrame.width * 0.75
                if isNextHeaderRowBoundary(entry) || isUnlabelledFullWidthRow {
                    nextBoundaryDelta = delta
                }
            }

            let wrappedCutoff = nextBoundaryDelta - 10
            let wrappedCandidates = headerEvidence.enumerated()
                .compactMap { index, entry -> (delta: CGFloat, entry: (item: ActiveRecipientEvidence, frame: CGRect))? in
                    guard index != anchorIndex else { return nil }
                    let delta = offsetTowardComposer(entry.frame.midY, from: anchorFrame.midY)
                    guard delta > rowTolerance,
                          delta < wrappedCutoff,
                          delta < maxDistanceToComposer else {
                        return nil
                    }
                    let frame = entry.frame
                    let horizontallyAligned: Bool
                    if isInlineAnchor {
                        let isNarrowOrSignal = frame.width < composerFrame.width * 0.75
                            || entry.item.text.contains("@")
                            || containsCollapsedRecipientIndicator(in: entry.item.text)
                        horizontallyAligned = frame.minX >= anchorFrame.minX - 8
                            && entry.item.kind != .heading
                            && isNarrowOrSignal
                    } else {
                        horizontallyAligned = frame.minX >= anchorFrame.maxX - 8
                            || (entry.item.kind == .button
                                && frame.minX >= anchorFrame.minX - 8
                                && frame.width < composerFrame.width * 0.75)
                    }
                    guard horizontallyAligned else { return nil }
                    return (delta, entry)
                }
                .sorted { lhs, rhs in
                    if lhs.delta == rhs.delta {
                        return lhs.entry.frame.minX < rhs.entry.frame.minX
                    }
                    return lhs.delta < rhs.delta
                }

            var lastRowDelta: CGFloat = 0
            var lastRowHeight = anchorFrame.height
            var brokenRowDelta: CGFloat?
            for candidate in wrappedCandidates {
                let entry = candidate.entry
                let rowGapLimit = max(44, max(lastRowHeight, entry.frame.height) * 1.8)
                if candidate.delta - lastRowDelta > rowGapLimit {
                    break
                }
                if let brokenRowDelta, abs(candidate.delta - brokenRowDelta) <= rowTolerance {
                    continue
                }
                if candidate.delta - lastRowDelta > rowTolerance {
                    lastRowDelta = candidate.delta
                    lastRowHeight = entry.frame.height
                }
                let rawText = entry.item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let lowered = rawText.trimmingCharacters(in: CharacterSet(charactersIn: ":")).lowercased()
                if emailBoundaryRowLabels.contains(lowered)
                    || rawText.range(
                        of: #"^(?:cc|bcc|kopie|blindkopie)\s*:"#,
                        options: [.regularExpression, .caseInsensitive]
                    ) != nil {
                    brokenRowDelta = lastRowDelta
                    continue
                }
                guard !rawText.isEmpty, !emailIgnoredRowLabels.contains(lowered) else {
                    continue
                }
                recordRecipientText(rawText, kind: entry.item.kind, frame: entry.frame)
                if isAmbiguous {
                    return
                }
            }
        }

        for (index, entry) in headerEvidence.enumerated() {
            let trimmed = entry.item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let colonRange = trimmed.range(
                of: #"^(?:to|an|à)\s*:\s*"#,
                options: [.regularExpression, .caseInsensitive]
            ) {
                foundAnyToSignal = true
                let payload = String(trimmed[colonRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !payload.isEmpty {
                    recordRecipientText(payload, kind: entry.item.kind, frame: entry.frame)
                }
                if !isAmbiguous {
                    scanRowSiblings(anchorIndex: index, anchorFrame: entry.frame, isInlineAnchor: true)
                }
                continue
            }

            let normalizedLabel = trimmed
                .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
                .lowercased()
            if emailToLabels.contains(normalizedLabel) {
                foundAnyToSignal = true
                scanRowSiblings(anchorIndex: index, anchorFrame: entry.frame, isInlineAnchor: false)
            }
        }

        guard foundAnyToSignal else { return .notFound }
        if isAmbiguous || names.count > 1 || emailAddresses.count > 1 {
            return .ambiguous
        }
        let hasUnmatchedRawEmail = rawEmailFrames.contains { emailFrame in
            !namedFrames.contains { $0.intersects(emailFrame) }
        }
        let hasUnmatchedAddressChip = addressChips.contains { chip in
            !namedFrames.contains { $0.intersects(chip.frame) }
        }
        let hasUnmatchedUnresolvedChip = unresolvedChipFrames.contains { chipFrame in
            !namedFrames.contains { $0.intersects(chipFrame) }
        }
        if hasUnmatchedRawEmail || hasUnmatchedAddressChip || hasUnmatchedUnresolvedChip {
            return .ambiguous
        }
        guard let fullName = names.values.first,
              let context = emailRecipientContext(from: fullName) else {
            return .notFound
        }
        return .resolved(context)
    }

    private static func isNextHeaderRowBoundary(
        _ entry: (item: ActiveRecipientEvidence, frame: CGRect)
    ) -> Bool {
        if entry.item.kind == .heading {
            return true
        }
        let rawText = entry.item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = rawText.trimmingCharacters(in: CharacterSet(charactersIn: ":")).lowercased()
        if emailNextRowBoundaryLabels.contains(lowered) {
            return true
        }
        return rawText.range(
            of: #"^(?:cc|bcc|subject|from|reply[- ]?to|kopie|blindkopie|betreff|von|objet|asunto|re|fwd?|aw|wg)\s*:"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func extractEmailAddresses(in text: String) -> [String] {
        do {
            let regex = try NSRegularExpression(pattern: rawEmailAddressPattern)
            let range = NSRange(text.startIndex..., in: text)
            let nsText = text as NSString
            return regex.matches(in: text, range: range).map {
                nsText.substring(with: $0.range).lowercased()
            }
        } catch {
            return []
        }
    }

    private static func looksLikeUnresolvedRecipientText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 48,
              trimmed.contains(where: \.isLetter) else {
            return false
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard (1...4).contains(words.count) else { return false }
        let lowered = trimmed.lowercased()
        if ["optional", "required", "recipient", "recipients"].contains(lowered) {
            return false
        }
        for prefix in ["add ", "enter ", "type ", "search ", "select ", "choose ", "click ", "press "]
        where lowered.hasPrefix(prefix) {
            return false
        }
        return true
    }

    private static func containsCollapsedRecipientIndicator(in text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.range(
            of: collapsedRecipientIndicatorPattern,
            options: .regularExpression
        ) != nil
    }

    private static func strippingInlineEmailSuffixes(from text: String) -> String {
        text.replacingOccurrences(
            of: emailInlineSuffixPattern,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func emailRecipientContext(from fullName: String) -> ActiveRecipientContext? {
        let parts = fullName.split(whereSeparator: \.isWhitespace)
        guard (1...4).contains(parts.count), let first = parts.first else { return nil }
        let firstName = String(first)
        guard firstName.count >= 2 else { return nil }
        return ActiveRecipientContext(
            fullName: fullName,
            firstName: firstName,
            confidence: 0.96
        )
    }

    private static func personNameCandidates(
        from text: String,
        allowSingleWord: Bool
    ) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("@"),
              trimmed.first != "+",
              trimmed.range(of: #"^(?:re|fwd?|aw|wg)\s*:"#, options: [.regularExpression, .caseInsensitive]) == nil,
              trimmed.range(of: #"^\d{1,2}:\d{2}"#, options: .regularExpression) == nil else {
            return []
        }

        let multiPattern = #"\p{Lu}[\p{L}\p{M}'’\-]{1,39}(?:\s+(?:\p{Lu}[\p{L}\p{M}'’\-]{1,39}|del|den|der|van|von|de|da|la|le)){1,3}(?![\p{L}\p{M}'’\-])"#
        var results: [String] = []
        if let regex = try? NSRegularExpression(pattern: multiPattern) {
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            results = regex.matches(in: trimmed, range: range).compactMap { match in
                guard let matchRange = Range(match.range, in: trimmed) else { return nil }
                return normalizedCandidate(String(trimmed[matchRange]), allowSingleWord: false)
            }
        }
        if !results.isEmpty || !allowSingleWord {
            return results
        }

        // Only treat a header element as a single-word person name when the
        // entire segment (outside simple badges/possessives) is that single name,
        // so status sentences like "Last seen today" never leak "Last".
        let wholeWords = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()[]\"“”'‘’"))
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard wholeWords.count == 1,
              let single = normalizedCandidate(wholeWords[0], allowSingleWord: true) else {
            return []
        }
        return [single]
    }

    private static func normalizedCandidate(
        _ candidate: String,
        allowSingleWord: Bool
    ) -> String? {
        var parts = candidate
            .split(whereSeparator: \.isWhitespace)
            .map { part in
                String(part)
                    .replacingOccurrences(
                        of: #"(?:'s|’s)$"#,
                        with: "",
                        options: [.regularExpression, .caseInsensitive]
                    )
            }
        while let first = parts.first,
              ignoredEdgeWords.contains(canonicalName(first)) {
            parts.removeFirst()
        }
        while let last = parts.last,
              ignoredEdgeWords.contains(canonicalName(last)) {
            parts.removeLast()
        }
        let minParts = allowSingleWord ? 1 : 2
        guard (minParts...4).contains(parts.count) else { return nil }
        let result = parts.joined(separator: " ")
        let canonical = canonicalName(result)
        guard !rejectedNames.contains(canonical) else { return nil }
        guard parts.allSatisfy(isNamePart) else { return nil }
        if parts.count == 1 {
            let token = parts[0]
            guard token.count >= 2,
                  !nameParticles.contains(canonical),
                  !singleWordHeaderStopWords.contains(canonical),
                  token.contains(where: \.isLowercase) else {
                return nil
            }
        }
        return result
    }

    private static func isNamePart(_ part: String) -> Bool {
        let canonical = canonicalName(part)
        if nameParticles.contains(canonical) { return true }
        return part.first?.isUppercase == true
            && part.unicodeScalars.allSatisfy {
                CharacterSet.letters.contains($0)
                    || CharacterSet.nonBaseCharacters.contains($0)
                    || $0 == "'" || $0 == "’" || $0 == "-"
            }
    }

    private static func containsWholeWord(_ word: String, in value: String) -> Bool {
        value
            .split(whereSeparator: { !$0.isLetter })
            .contains { String($0) == word }
    }

    private static func canonicalName(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let nameParticles: Set<String> = [
        "da", "de", "del", "den", "der", "la", "le", "van", "von",
    ]

    private static let ignoredEdgeWords: Set<String> = [
        "active", "available", "away", "linkedin", "message", "messaging",
        "new", "online", "open", "profile", "reply", "send", "view",
    ]

    private static let rejectedNames: Set<String> = [
        "new message", "send message", "reply message", "search messages",
        "linkedin messaging", "show more", "view profile", "active now",
        "contact info", "last seen", "typing message", "apple messages",
    ]

    static let singleWordHeaderStopWords: Set<String> = [
        "active", "all", "april", "archive", "archived", "attachments", "audio",
        "august", "available", "away", "back", "bcc", "block", "broadcast", "busy",
        "calendar", "call", "calls", "cancel", "cc", "channel", "chat", "chats",
        "close", "compose", "contacts", "copy", "december", "delete", "details",
        "discord", "dms", "done", "draft", "drafts", "edit", "email", "encrypt",
        "encrypted", "facetime", "favorites", "february", "file", "files", "filter",
        "finder", "forums", "forward", "friday", "from", "general", "gmail", "group",
        "groups", "help", "hide", "home", "imessage", "inbox", "info", "january",
        "july", "june", "junk", "last", "linkedin", "links", "mail", "march", "may",
        "media", "members", "menu", "message", "messages", "messaging", "monday",
        "more", "mute", "muted", "new", "next", "none", "notes", "notifications",
        "november", "october", "offline", "online", "open", "options", "outlook",
        "people", "phone", "photos", "pin", "pinned", "primary", "profile",
        "promotions", "read", "recording", "reminders", "reply", "report",
        "saturday", "search", "seen", "send", "sent", "september", "settings",
        "share", "show", "signal", "slack", "social", "spam", "starred", "start",
        "status", "subject", "sunday", "support", "teams", "telegram", "thread",
        "threads", "thursday", "to", "today", "trash", "tuesday", "typing",
        "unread", "unreads", "updates", "video", "view", "voice", "wednesday",
        "whatsapp", "yesterday",
    ]
}
