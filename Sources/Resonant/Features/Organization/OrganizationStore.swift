import Foundation

enum JSONStoreLoadResult<Value> {
    case loaded(Value)
    case missing
    case failed(Error)
}

enum JSONStoreIO {
    static func isNoSuchFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError { return true }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(POSIXErrorCode.ENOENT.rawValue) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNoSuchFileError(underlying)
        }
        return false
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> JSONStoreLoadResult<T> {
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try JSONDecoder().decode(T.self, from: data))
        } catch {
            if isNoSuchFileError(error) {
                return .missing
            }
            return .failed(error)
        }
    }
}

/// Persistent store for cross-domain person-to-company links, domain aliases,
/// self-identity emails, hidden entities, filing rules, and dismissed prompts.
@MainActor
final class OrganizationStore {

    struct CompanyRecord: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var name: String
        var domains: [String]
        var members: [String]
        var excluded: [String]
        var hidden: Bool
        var explicit: Bool = false

        private enum CodingKeys: String, CodingKey {
            case id, name, domains, members, excluded, hidden, explicit
        }

        init(
            id: String,
            name: String,
            domains: [String],
            members: [String],
            excluded: [String],
            hidden: Bool,
            explicit: Bool = false
        ) {
            self.id = id
            self.name = name
            self.domains = domains
            self.members = members
            self.excluded = excluded
            self.hidden = hidden
            self.explicit = explicit
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            domains = try container.decode([String].self, forKey: .domains)
            members = try container.decode([String].self, forKey: .members)
            excluded = try container.decode([String].self, forKey: .excluded)
            hidden = try container.decode(Bool.self, forKey: .hidden)
            let decodedExplicit = try container.decodeIfPresent(Bool.self, forKey: .explicit)
            explicit = decodedExplicit ?? (!members.isEmpty || domains.count > 1 || (!domains.isEmpty && excluded.isEmpty && !hidden))
        }
    }

    struct FilingRule: Codable, Equatable, Sendable, Identifiable {
        enum Kind: String, Codable, Sendable {
            case company
            case person
            case series
            case titleContains
        }

        let id: String
        var folderId: String
        var kind: Kind
        var value: String
    }

    struct ResolvedCompany: Equatable, Sendable {
        let id: String
        let name: String
        let primaryDomain: String
        let domains: [String]
        let viaLink: Bool
    }

    struct DomainRemovalResult: Equatable, Sendable {
        let previousCompanyID: String
        let companyID: String
        let removedDomain: String
    }

    struct State: Codable, Equatable, Sendable {
        var companies: [CompanyRecord] = []
        var rules: [FilingRule] = []
        var selfEmails: [String] = []
        var notSelfEmails: [String] = []
        var hiddenPeople: [String] = []
        var dismissedFilingSuggestions: [String] = []
        var dismissedRuleOffers: [String] = []
        var dismissedPersonLinks: [String] = []
        var filedByRuleMeetings: [String: String] = [:]
        var hasMigratedBuiltInFolders: Bool = false
    }

    static let shared: OrganizationStore = {
        let store = OrganizationStore(
            fileURL: AppSupportPaths.resonantRoot().appendingPathComponent("organization.json")
        )
        store.onChange = { NotificationCenter.default.post(name: .organizationChanged, object: nil) }
        return store
    }()

    private(set) var state: State
    private(set) var companyGraphRevision: Int = 0
    private let fileURL: URL?
    private var loadFailed = false
    var onChange: (() -> Void)?

    /// `fileURL == nil` keeps state strictly in memory (tests).
    init(fileURL: URL?, onChange: (() -> Void)? = nil) {
        self.fileURL = fileURL
        self.onChange = onChange
        if let fileURL {
            switch JSONStoreIO.read(State.self, from: fileURL) {
            case .loaded(let decoded):
                state = decoded
                loadFailed = false
            case .missing:
                state = State()
                loadFailed = false
            case .failed(let error):
                NSLog("Resonant: could not read organization state: \(error.localizedDescription)")
                state = State()
                loadFailed = true
            }
        } else {
            state = State()
            loadFailed = false
        }
    }

    /// Re-reads the store if the initial load failed, failing closed rather
    /// than overwriting an unreadable/corrupt file with defaults.
    func reloadIfLoadFailed() throws {
        try ensureLoadedForWrite()
    }

    private func ensureLoadedForWrite() throws {
        guard loadFailed, let fileURL else { return }
        switch JSONStoreIO.read(State.self, from: fileURL) {
        case .loaded(let decoded):
            state = decoded
            loadFailed = false
            companyGraphRevision += 1
        case .missing:
            state = State()
            loadFailed = false
            companyGraphRevision += 1
        case .failed(let error):
            NSLog("Resonant: refusing to overwrite unreadable organization state: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    // MARK: - Domain / Identity Resolution

    nonisolated static func implicitCompanyID(forDomain domain: String) -> String {
        "co_dom_\(domain.lowercased())"
    }

    nonisolated static func normalizeDomain(_ raw: String) -> String? {
        var d = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let schemeRange = d.range(of: "://") {
            d = String(d[schemeRange.upperBound...])
        }
        if let slash = d.firstIndex(of: "/") {
            d = String(d[..<slash])
        }
        if let colon = d.firstIndex(of: ":") {
            d = String(d[..<colon])
        }
        if d.hasPrefix("@") { d.removeFirst() }
        guard !d.contains("@"), !d.contains(".."), !d.hasPrefix("."), !d.hasSuffix("."), d.count >= 3 else {
            return nil
        }
        if d.hasPrefix("www."), d.dropFirst(4).contains(".") {
            d = String(d.dropFirst(4))
        }
        let labels = d.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  let first = label.first, let last = label.last,
                  first.isASCII && (first.isLetter || first.isNumber),
                  last.isASCII && (last.isLetter || last.isNumber) else {
                return nil
            }
            for ch in label {
                guard ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") else { return nil }
            }
        }
        return d
    }

    nonisolated static func isGenericDomain(_ domain: String) -> Bool {
        let d = domain.lowercased()
        return OrganizationSuggester.personalDomains.contains(d)
            || d.hasSuffix("calendar.google.com")
            || d.hasPrefix("yahoo.")
            || d.hasPrefix("hotmail.")
            || d.hasPrefix("outlook.")
    }

    nonisolated static func normalizeEmail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let e = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return e.contains("@") ? e : nil
    }

    /// Combines account `userEmail`, calendar-detected self emails, and explicit
    /// user overrides (`selfEmails` / `notSelfEmails`).
    func effectiveSelfEmails(userEmail: String?, detectedEmails: Set<String> = []) -> Set<String> {
        let excluded = Set(state.notSelfEmails.map { $0.lowercased() })
        var out: Set<String> = []
        if let primary = Self.normalizeEmail(userEmail), !excluded.contains(primary) {
            out.insert(primary)
        }
        for raw in detectedEmails {
            if let email = Self.normalizeEmail(raw), !excluded.contains(email) {
                out.insert(email)
            }
        }
        for raw in state.selfEmails {
            if let email = Self.normalizeEmail(raw), !excluded.contains(email) {
                out.insert(email)
            }
        }
        return out
    }

    /// Own/internal domains derived from verified self emails plus the majority
    /// meeting heuristic (only heuristic domains can be reclaimed by an explicit company).
    func effectiveOwnDomains(selfEmails: Set<String>, meetings: [[MeetingPerson]]) -> Set<String> {
        var heuristicOwn = OrganizationSuggester.ownDomains(userEmail: nil, meetings: meetings)
        let explicitlyOwnedByVisibleCompany = Set(
            state.companies.filter { !$0.hidden }.flatMap(\.domains).map { $0.lowercased() }
        )
        heuristicOwn.subtract(explicitlyOwnedByVisibleCompany)
        for email in selfEmails {
            if let domain = MeetingPerson(name: nil, email: email).domain?.lowercased(), !Self.isGenericDomain(domain) {
                heuristicOwn.insert(domain)
            }
        }
        return heuristicOwn
    }

    func excludedEmails() -> Set<String> {
        Set(state.companies.flatMap(\.excluded).map { $0.lowercased() })
    }

    func isSelf(_ person: MeetingPerson, selfEmails: Set<String>) -> Bool {
        guard let email = Self.normalizeEmail(person.email) else { return false }
        return selfEmails.contains(email)
    }

    func isHiddenPerson(key: String) -> Bool {
        state.hiddenPeople.contains(key.lowercased())
    }

    /// Precedence: explicit member link > domain alias match > implicit non-generic non-own domain > nil.
    func company(
        for person: MeetingPerson,
        selfEmails: Set<String>,
        ownDomains: Set<String>
    ) -> ResolvedCompany? {
        let email = Self.normalizeEmail(person.email)
        if let email, selfEmails.contains(email) {
            return nil
        }

        let emailDomain = person.domain?.lowercased()

        // 1. Explicit member link wins over everything else.
        if let email, let record = state.companies.first(where: { $0.members.contains(email) }) {
            guard !record.hidden else { return nil }
            let primary = record.domains.first ?? ""
            let viaLink = emailDomain.map { !record.domains.contains($0) } ?? true
            return ResolvedCompany(
                id: record.id,
                name: record.name,
                primaryDomain: primary,
                domains: record.domains,
                viaLink: viaLink
            )
        }

        // 2. Stored company domain alias match.
        if let domain = emailDomain,
           let record = state.companies.first(where: { $0.domains.contains(domain) }) {
            if let email, record.excluded.contains(email) {
                return nil
            }
            guard !record.hidden else { return nil }
            let primary = record.domains.first ?? domain
            return ResolvedCompany(
                id: record.id,
                name: record.name,
                primaryDomain: primary,
                domains: record.domains,
                viaLink: false
            )
        }

        // 3. Implicit raw company domain.
        guard let domain = emailDomain,
              !Self.isGenericDomain(domain),
              !ownDomains.contains(domain)
        else { return nil }

        return ResolvedCompany(
            id: Self.implicitCompanyID(forDomain: domain),
            name: OrganizationSuggester.companyName(forDomain: domain),
            primaryDomain: domain,
            domains: [domain],
            viaLink: false
        )
    }

    func companyRecord(forIDOrDomain idOrDomain: String) -> CompanyRecord? {
        Self.companyRecord(in: state, forIDOrDomain: idOrDomain)
    }

    private static func extractedDomain(fromKey key: String) -> String? {
        if key.hasPrefix("co_dom_") {
            let bare = String(key.dropFirst("co_dom_".count))
            return bare.isEmpty ? nil : bare
        }
        if key.contains("."), !key.hasPrefix("co_") {
            return key
        }
        return nil
    }

    private static func companyRecord(in state: State, forIDOrDomain idOrDomain: String) -> CompanyRecord? {
        let key = idOrDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        if let exact = state.companies.first(where: { $0.id.lowercased() == key }) {
            return exact
        }
        if let directDomain = state.companies.first(where: { $0.domains.contains(key) }) {
            return directDomain
        }
        if let extracted = extractedDomain(fromKey: key) {
            return state.companies.first(where: { !$0.hidden && $0.domains.contains(extracted) })
                ?? state.companies.first(where: { $0.domains.contains(extracted) })
        }
        return nil
    }

    // MARK: - Mutations

    @discardableResult
    private static func ensureCompanyRecord(in state: inout State, idOrDomain: String, name: String? = nil) -> CompanyRecord? {
        let key = idOrDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        if let existing = Self.companyRecord(in: state, forIDOrDomain: key) {
            return existing
        }
        let domain = Self.extractedDomain(fromKey: key)
        let id = domain.map(Self.implicitCompanyID(forDomain:)) ?? "co_\(UUID().uuidString.lowercased())"
        let resolvedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (resolvedName?.isEmpty == false ? resolvedName! : nil)
            ?? domain.map(OrganizationSuggester.companyName(forDomain:))
            ?? "Company"
        let record = CompanyRecord(
            id: id,
            name: finalName,
            domains: domain.map { [$0] } ?? [],
            members: [],
            excluded: [],
            hidden: false
        )
        state.companies.append(record)
        return record
    }

    @discardableResult
    private static func applyPersonCompany(
        in state: inout State,
        email: String,
        companyId: String?,
        companyName: String? = nil
    ) -> String? {
        let rawDomain = MeetingPerson(name: nil, email: email).domain?.lowercased()

        // Remove from all current explicit memberships first.
        for idx in state.companies.indices {
            state.companies[idx].members.removeAll { $0 == email }
        }

        if let companyId, !companyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let ensured = Self.ensureCompanyRecord(in: &state, idOrDomain: companyId, name: companyName),
                  let idx = state.companies.firstIndex(where: { $0.id == ensured.id }) else {
                return nil
            }
            state.companies[idx].excluded.removeAll { $0 == email }
            state.companies[idx].hidden = false
            state.companies[idx].explicit = true
            if !state.companies[idx].domains.contains(where: { $0 == rawDomain }) {
                if !state.companies[idx].members.contains(email) {
                    state.companies[idx].members.append(email)
                }
            }
            return state.companies[idx].id
        } else if let rawDomain, !Self.isGenericDomain(rawDomain) {
            // Setting "No Company" on a corporate-domain person excludes them from their domain company.
            let target = Self.companyRecord(in: state, forIDOrDomain: rawDomain)
                ?? Self.ensureCompanyRecord(in: &state, idOrDomain: rawDomain)
            if let target, let idx = state.companies.firstIndex(where: { $0.id == target.id }) {
                if !state.companies[idx].excluded.contains(email) {
                    state.companies[idx].excluded.append(email)
                }
            }
        }
        return nil
    }

    struct CompanyLinkUndo: Codable, Equatable, Sendable {
        var targetCompanyId: String? = nil
        var addedDomain: String? = nil
        var previousDomainOwnerId: String? = nil
        var previousDomainOwnerIndex: Int? = nil
        var carriedExcludedEmails: [String]? = nil
        var email: String? = nil
        var previousExplicitCompanyId: String? = nil
        var wasExcluded: Bool = false
        var createdTargetCompany: Bool = false
        var previousTargetHidden: Bool? = nil
        var previousTargetExplicit: Bool? = nil
        var expectedCompanyId: String? = nil
        var expectsUnlinked: Bool = false
        var expectedRevision: Int? = nil

        private enum CodingKeys: String, CodingKey {
            case targetCompanyId
            case addedDomain
            case previousDomainOwnerId
            case previousDomainOwnerIndex
            case carriedExcludedEmails
            case email
            case previousExplicitCompanyId
            case wasExcluded
            case createdTargetCompany
            case previousTargetHidden
            case previousTargetExplicit
            case expectedCompanyId
            case expectsUnlinked
            case expectedRevision
        }

        init(
            targetCompanyId: String? = nil,
            addedDomain: String? = nil,
            previousDomainOwnerId: String? = nil,
            previousDomainOwnerIndex: Int? = nil,
            carriedExcludedEmails: [String]? = nil,
            email: String? = nil,
            previousExplicitCompanyId: String? = nil,
            wasExcluded: Bool = false,
            createdTargetCompany: Bool = false,
            previousTargetHidden: Bool? = nil,
            previousTargetExplicit: Bool? = nil,
            expectedCompanyId: String? = nil,
            expectsUnlinked: Bool = false,
            expectedRevision: Int? = nil
        ) {
            self.targetCompanyId = targetCompanyId
            self.addedDomain = addedDomain
            self.previousDomainOwnerId = previousDomainOwnerId
            self.previousDomainOwnerIndex = previousDomainOwnerIndex
            self.carriedExcludedEmails = carriedExcludedEmails
            self.email = email
            self.previousExplicitCompanyId = previousExplicitCompanyId
            self.wasExcluded = wasExcluded
            self.createdTargetCompany = createdTargetCompany
            self.previousTargetHidden = previousTargetHidden
            self.previousTargetExplicit = previousTargetExplicit
            self.expectedCompanyId = expectedCompanyId
            self.expectsUnlinked = expectsUnlinked
            self.expectedRevision = expectedRevision
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            targetCompanyId = try container.decodeIfPresent(String.self, forKey: .targetCompanyId)
            addedDomain = try container.decodeIfPresent(String.self, forKey: .addedDomain)
            previousDomainOwnerId = try container.decodeIfPresent(String.self, forKey: .previousDomainOwnerId)
            previousDomainOwnerIndex = try container.decodeIfPresent(Int.self, forKey: .previousDomainOwnerIndex)
            carriedExcludedEmails = try container.decodeIfPresent([String].self, forKey: .carriedExcludedEmails)
            email = try container.decodeIfPresent(String.self, forKey: .email)
            previousExplicitCompanyId = try container.decodeIfPresent(String.self, forKey: .previousExplicitCompanyId)
            wasExcluded = try container.decodeIfPresent(Bool.self, forKey: .wasExcluded) ?? false
            createdTargetCompany = try container.decodeIfPresent(Bool.self, forKey: .createdTargetCompany) ?? false
            previousTargetHidden = try container.decodeIfPresent(Bool.self, forKey: .previousTargetHidden)
            previousTargetExplicit = try container.decodeIfPresent(Bool.self, forKey: .previousTargetExplicit)
            expectedCompanyId = try container.decodeIfPresent(String.self, forKey: .expectedCompanyId)
            expectsUnlinked = try container.decodeIfPresent(Bool.self, forKey: .expectsUnlinked) ?? false
            expectedRevision = try container.decodeIfPresent(Int.self, forKey: .expectedRevision)
        }
    }

    struct UndoCompanyLinkResult: Equatable, Sendable {
        let changed: Bool
        let removal: DomainRemovalResult?
    }

    struct PersonLinkMutationResult: Equatable, Sendable {
        let companyID: String?
        let changed: Bool
        let undo: CompanyLinkUndo?
    }

    struct DomainLinkMutationResult: Equatable, Sendable {
        let changed: Bool
        let undo: CompanyLinkUndo?
    }

    struct MovedMeetingUndo: Codable, Equatable, Sendable {
        var meetingId: String
        var previousFolderId: String? = nil
        var previousFiledReason: String? = nil
        var wasHandled: Bool = false

        private enum CodingKeys: String, CodingKey {
            case meetingId, previousFolderId, previousFiledReason, wasHandled
        }

        init(
            meetingId: String,
            previousFolderId: String? = nil,
            previousFiledReason: String? = nil,
            wasHandled: Bool = false
        ) {
            self.meetingId = meetingId
            self.previousFolderId = previousFolderId
            self.previousFiledReason = previousFiledReason
            self.wasHandled = wasHandled
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            meetingId = try container.decode(String.self, forKey: .meetingId)
            previousFolderId = try container.decodeIfPresent(String.self, forKey: .previousFolderId)
            previousFiledReason = try container.decodeIfPresent(String.self, forKey: .previousFiledReason)
            wasHandled = try container.decodeIfPresent(Bool.self, forKey: .wasHandled) ?? false
        }
    }

    struct PreviousRuleSnapshot: Codable, Equatable, Sendable {
        let index: Int
        let rule: FilingRule
    }

    struct EntityRuleUndo: Codable, Equatable, Sendable {
        var kind: FilingRule.Kind
        var value: String
        var previousFolderId: String? = nil
        var targetFolderId: String? = nil
        var movedMeetings: [MovedMeetingUndo] = []
        var skippedHandledIds: [String] = []
        var previousRules: [PreviousRuleSnapshot] = []
        var expectedRevision: Int? = nil

        private enum CodingKeys: String, CodingKey {
            case kind, value, previousFolderId, targetFolderId, movedMeetings, skippedHandledIds, previousRules, expectedRevision
        }

        init(
            kind: FilingRule.Kind,
            value: String,
            previousFolderId: String? = nil,
            targetFolderId: String? = nil,
            movedMeetings: [MovedMeetingUndo] = [],
            skippedHandledIds: [String] = [],
            previousRules: [PreviousRuleSnapshot] = [],
            expectedRevision: Int? = nil
        ) {
            self.kind = kind
            self.value = value
            self.previousFolderId = previousFolderId
            self.targetFolderId = targetFolderId
            self.movedMeetings = movedMeetings
            self.skippedHandledIds = skippedHandledIds
            self.previousRules = previousRules
            self.expectedRevision = expectedRevision
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = try container.decode(FilingRule.Kind.self, forKey: .kind)
            value = try container.decode(String.self, forKey: .value)
            previousFolderId = try container.decodeIfPresent(String.self, forKey: .previousFolderId)
            targetFolderId = try container.decodeIfPresent(String.self, forKey: .targetFolderId)
            movedMeetings = try container.decodeIfPresent([MovedMeetingUndo].self, forKey: .movedMeetings) ?? []
            skippedHandledIds = try container.decodeIfPresent([String].self, forKey: .skippedHandledIds) ?? []
            previousRules = try container.decodeIfPresent([PreviousRuleSnapshot].self, forKey: .previousRules) ?? []
            expectedRevision = try container.decodeIfPresent(Int.self, forKey: .expectedRevision)
        }
    }

    struct EntityRuleMutationResult: Equatable, Sendable {
        let changed: Bool
        let previousFolderId: String?
        var previousRules: [PreviousRuleSnapshot] = []
    }

    private static func isActiveDomainOwner(_ record: CompanyRecord, for domain: String, in state: State) -> Bool {
        guard !record.hidden, record.domains.contains(domain) else { return false }
        if record.explicit || !record.members.isEmpty || record.domains.count > 1 {
            return true
        }
        return state.rules.contains { $0.kind == .company && $0.value.caseInsensitiveCompare(record.id) == .orderedSame }
    }

    private static func resolvePersonState(
        in state: State,
        forEmail email: String
    ) -> (
        rawDomain: String?,
        priorExplicitOwner: CompanyRecord?,
        priorDomainOwner: CompanyRecord?,
        wasExcluded: Bool,
        effectivePriorCompanyID: String?
    ) {
        let rawDomain = MeetingPerson(name: nil, email: email).domain?.lowercased()
        let priorExplicitOwner = state.companies.first(where: { $0.members.contains(email) })
        let priorDomainOwner = rawDomain.flatMap { dom in
            state.companies.first(where: { $0.domains.contains(dom) })
        }
        let wasExcluded = priorDomainOwner?.excluded.contains(email) == true
        let effectivePriorCompanyID: String?
        if let exp = priorExplicitOwner {
            effectivePriorCompanyID = exp.hidden ? nil : exp.id
        } else if wasExcluded {
            effectivePriorCompanyID = nil
        } else if let dom = priorDomainOwner {
            effectivePriorCompanyID = dom.hidden ? nil : dom.id
        } else if let rawDomain, !Self.isGenericDomain(rawDomain) {
            effectivePriorCompanyID = Self.implicitCompanyID(forDomain: rawDomain)
        } else {
            effectivePriorCompanyID = nil
        }
        return (rawDomain, priorExplicitOwner, priorDomainOwner, wasExcluded, effectivePriorCompanyID)
    }

    @discardableResult
    func setPersonCompany(email rawEmail: String, companyId: String?, companyName: String? = nil) throws -> String? {
        try setPersonCompanyWithUndoInfo(email: rawEmail, companyId: companyId, companyName: companyName).companyID
    }

    @discardableResult
    func setPersonCompanyWithUndoInfo(
        email rawEmail: String,
        companyId: String?,
        companyName: String? = nil
    ) throws -> PersonLinkMutationResult {
        guard let email = Self.normalizeEmail(rawEmail) else {
            return PersonLinkMutationResult(companyID: nil, changed: false, undo: nil)
        }
        try ensureLoadedForWrite()
        let before = state
        let resolved = Self.resolvePersonState(in: before, forEmail: email)
        let trimmedCid = companyId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = (trimmedCid?.isEmpty == false) ? trimmedCid! : nil

        let existingTarget = targetKey.flatMap { Self.companyRecord(in: before, forIDOrDomain: $0) }
        if let targetKey {
            if let existingTarget {
                if existingTarget.id.lowercased() == resolved.effectivePriorCompanyID?.lowercased(),
                   !existingTarget.hidden,
                   !resolved.wasExcluded,
                   resolved.priorExplicitOwner == nil || resolved.priorExplicitOwner?.id == existingTarget.id {
                    return PersonLinkMutationResult(companyID: existingTarget.id, changed: false, undo: nil)
                }
            } else {
                let implicitTargetID = Self.extractedDomain(fromKey: targetKey.lowercased())
                    .map(Self.implicitCompanyID(forDomain:))
                if let implicitTargetID,
                   implicitTargetID.lowercased() == resolved.effectivePriorCompanyID?.lowercased(),
                   resolved.priorExplicitOwner == nil,
                   !resolved.wasExcluded {
                    return PersonLinkMutationResult(companyID: implicitTargetID, changed: false, undo: nil)
                }
            }
        } else if resolved.priorExplicitOwner == nil {
            if resolved.rawDomain == nil || Self.isGenericDomain(resolved.rawDomain!) || resolved.wasExcluded {
                return PersonLinkMutationResult(companyID: nil, changed: false, undo: nil)
            }
        }

        var next = before
        let assignedID = Self.applyPersonCompany(in: &next, email: email, companyId: targetKey, companyName: companyName)
        try commit(next)

        let undoTargetID: String?
        let createdTargetCompany: Bool
        let previousTargetHidden: Bool?
        let previousTargetExplicit: Bool?
        if let assignedID {
            undoTargetID = assignedID
            createdTargetCompany = (existingTarget == nil)
            previousTargetHidden = existingTarget?.hidden
            previousTargetExplicit = existingTarget?.explicit
        } else if let rawDomain = resolved.rawDomain, !Self.isGenericDomain(rawDomain) {
            let domTarget = Self.companyRecord(in: next, forIDOrDomain: rawDomain)
            undoTargetID = domTarget?.id
            createdTargetCompany = (resolved.priorDomainOwner == nil && domTarget != nil)
            previousTargetHidden = resolved.priorDomainOwner?.hidden
            previousTargetExplicit = resolved.priorDomainOwner?.explicit
        } else {
            undoTargetID = nil
            createdTargetCompany = false
            previousTargetHidden = nil
            previousTargetExplicit = nil
        }

        let undo = CompanyLinkUndo(
            targetCompanyId: undoTargetID,
            email: email,
            previousExplicitCompanyId: resolved.priorExplicitOwner?.id,
            wasExcluded: resolved.wasExcluded,
            createdTargetCompany: createdTargetCompany,
            previousTargetHidden: previousTargetHidden,
            previousTargetExplicit: previousTargetExplicit,
            expectedCompanyId: assignedID,
            expectsUnlinked: assignedID == nil,
            expectedRevision: companyGraphRevision
        )
        return PersonLinkMutationResult(companyID: assignedID, changed: true, undo: undo)
    }

    enum DomainAddError: LocalizedError, Equatable {
        case invalidDomain
        case genericDomain
        case ownedByOtherCompany(companyId: String, companyName: String)
        case unknownCompany

        var errorDescription: String? {
            switch self {
            case .invalidDomain: "Enter a domain like lasttool.com."
            case .genericDomain: "Personal email domains can’t be added as a company domain."
            case .ownedByOtherCompany(_, let name): "Already belongs to \(name). Merge companies instead."
            case .unknownCompany: "Company not found."
            }
        }
    }

    func addCompanyDomain(companyId: String, rawDomain: String, email rawEmail: String? = nil) throws {
        _ = try addCompanyDomainWithUndoInfo(companyId: companyId, rawDomain: rawDomain, email: rawEmail)
    }

    @discardableResult
    func addCompanyDomainWithUndoInfo(
        companyId: String,
        rawDomain: String,
        email rawEmail: String? = nil
    ) throws -> DomainLinkMutationResult {
        guard let domain = Self.normalizeDomain(rawDomain) else {
            throw DomainAddError.invalidDomain
        }
        guard !Self.isGenericDomain(domain) else {
            throw DomainAddError.genericDomain
        }
        try ensureLoadedForWrite()
        let before = state
        let companyKey = companyId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !companyKey.isEmpty else {
            throw DomainAddError.unknownCompany
        }

        let existingTarget = Self.companyRecord(in: before, forIDOrDomain: companyId)
        let extractedTargetDomain = Self.extractedDomain(fromKey: companyKey)
        let tentativeTargetID = existingTarget?.id ?? extractedTargetDomain.map(Self.implicitCompanyID(forDomain:))

        if let owner = before.companies.first(where: {
            $0.id.lowercased() != tentativeTargetID?.lowercased() && Self.isActiveDomainOwner($0, for: domain, in: before)
        }) {
            throw DomainAddError.ownedByOtherCompany(companyId: owner.id, companyName: owner.name)
        }

        let targetAlreadyOwnedDomain = existingTarget?.domains.contains(domain) ?? (extractedTargetDomain == domain)
        let domainAdded = !targetAlreadyOwnedDomain
        let normalizedEmail = rawEmail.flatMap(Self.normalizeEmail)
        let emailDomain = normalizedEmail.flatMap { MeetingPerson(name: nil, email: $0).domain?.lowercased() }
        let resolvedPerson = normalizedEmail.map { Self.resolvePersonState(in: before, forEmail: $0) }
        let targetWasHidden = existingTarget?.hidden == true
        let personNeedsChange: Bool = {
            guard normalizedEmail != nil, let resolvedPerson else { return false }
            let targetIDMatches = tentativeTargetID?.lowercased() == resolvedPerson.effectivePriorCompanyID?.lowercased()
            let explicitOwnerDiffers = resolvedPerson.priorExplicitOwner != nil
                && resolvedPerson.priorExplicitOwner?.id.lowercased() != tentativeTargetID?.lowercased()
            return !targetIDMatches || resolvedPerson.wasExcluded || explicitOwnerDiffers
        }()

        if !domainAdded && !targetWasHidden && !personNeedsChange {
            return DomainLinkMutationResult(changed: false, undo: nil)
        }

        var next = before
        guard let target = Self.ensureCompanyRecord(in: &next, idOrDomain: companyId),
              let targetIndex = next.companies.firstIndex(where: { $0.id == target.id }) else {
            throw DomainAddError.unknownCompany
        }

        var previousDomainOwnerID: String?
        var previousDomainOwnerIndex: Int?
        var carriedExclusions: [String] = []
        if domainAdded {
            if let priorOwner = before.companies.first(where: { $0.id != target.id && $0.domains.contains(domain) }) {
                previousDomainOwnerID = priorOwner.id
                previousDomainOwnerIndex = priorOwner.domains.firstIndex(of: domain)
            }
            // Strip domain from any hidden or exclusion-only record and preserve any other excluded addresses.
            for idx in next.companies.indices where next.companies[idx].id != target.id {
                guard next.companies[idx].domains.contains(domain) else { continue }
                next.companies[idx].domains.removeAll { $0 == domain }
                if !next.companies[idx].hidden {
                    for excluded in next.companies[idx].excluded where excluded != normalizedEmail {
                        if !next.companies[targetIndex].excluded.contains(excluded) && !carriedExclusions.contains(excluded) {
                            carriedExclusions.append(excluded)
                        }
                    }
                }
            }
            next.companies[targetIndex].excluded.append(contentsOf: carriedExclusions)
            if !next.companies[targetIndex].domains.contains(domain) {
                next.companies[targetIndex].domains.append(domain)
            }
        }

        next.companies[targetIndex].hidden = false
        next.companies[targetIndex].explicit = true
        if let email = normalizedEmail {
            for idx in next.companies.indices {
                next.companies[idx].members.removeAll { $0 == email }
            }
            next.companies[targetIndex].excluded.removeAll { $0 == email }
            if !next.companies[targetIndex].domains.contains(where: { $0 == emailDomain }) {
                if !next.companies[targetIndex].members.contains(email) {
                    next.companies[targetIndex].members.append(email)
                }
            }
        }
        try commit(next)

        let movedOrChangedPerson = personNeedsChange || (
            domainAdded
                && emailDomain == domain
                && resolvedPerson?.priorExplicitOwner?.id.lowercased() == target.id.lowercased()
        )
        let undo = CompanyLinkUndo(
            targetCompanyId: target.id,
            addedDomain: domainAdded ? domain : nil,
            previousDomainOwnerId: domainAdded ? previousDomainOwnerID : nil,
            previousDomainOwnerIndex: domainAdded ? previousDomainOwnerIndex : nil,
            carriedExcludedEmails: carriedExclusions.isEmpty ? nil : carriedExclusions,
            email: movedOrChangedPerson ? normalizedEmail : nil,
            previousExplicitCompanyId: movedOrChangedPerson ? resolvedPerson?.priorExplicitOwner?.id : nil,
            wasExcluded: movedOrChangedPerson ? (resolvedPerson?.wasExcluded ?? false) : false,
            createdTargetCompany: existingTarget == nil,
            previousTargetHidden: existingTarget?.hidden,
            previousTargetExplicit: existingTarget?.explicit,
            expectedCompanyId: movedOrChangedPerson ? target.id : nil,
            expectsUnlinked: false,
            expectedRevision: companyGraphRevision
        )
        return DomainLinkMutationResult(changed: true, undo: undo)
    }

    private static func removeDomainFromCompanyRecord(
        in state: inout State,
        at idx: Int,
        domain: String
    ) -> DomainRemovalResult? {
        let oldID = state.companies[idx].id
        // Keep at least the primary domain on domain-keyed companies when nothing else remains
        // unless removing leaves explicit members (or on custom companies created without domains).
        if state.companies[idx].domains.count <= 1
            && state.companies[idx].members.isEmpty
            && oldID.lowercased().hasPrefix("co_dom_") {
            return nil
        }
        state.companies[idx].domains.removeAll { $0 == domain }
        state.companies[idx].explicit = true
        if oldID.caseInsensitiveCompare(Self.implicitCompanyID(forDomain: domain)) == .orderedSame {
            let preferredID = state.companies[idx].domains.first.map(Self.implicitCompanyID(forDomain:))
                ?? "co_\(UUID().uuidString.lowercased())"
            let newID = state.companies.contains(where: { $0.id != oldID && $0.id.caseInsensitiveCompare(preferredID) == .orderedSame })
                ? "co_\(UUID().uuidString.lowercased())"
                : preferredID
            if newID != oldID {
                state.companies[idx].id = newID
                Self.migrateCompanyReferences(in: &state, fromID: oldID, toID: newID)
            }
        }
        return DomainRemovalResult(previousCompanyID: oldID, companyID: state.companies[idx].id, removedDomain: domain)
    }

    @discardableResult
    func removeCompanyDomain(companyId: String, domain rawDomain: String, notify: Bool = true) throws -> DomainRemovalResult? {
        try ensureLoadedForWrite()
        let companyKey = companyId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let domain = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var next = state
        guard let target = Self.companyRecord(in: next, forIDOrDomain: companyKey),
              let idx = next.companies.firstIndex(where: { $0.id == target.id }) else {
            return nil
        }
        let oldID = next.companies[idx].id
        guard let removal = Self.removeDomainFromCompanyRecord(in: &next, at: idx, domain: domain) else {
            return DomainRemovalResult(previousCompanyID: oldID, companyID: oldID, removedDomain: domain)
        }
        try commit(next, notify: notify)
        return removal
    }

    /// Reverses the exact membership, exclusion, domain ownership, and visibility changes made by a forward link,
    /// rejecting stale payloads when the resulting domain or person assignment was superseded by later actions.
    @discardableResult
    func undoCompanyLink(_ undo: CompanyLinkUndo, notify: Bool = true) throws -> UndoCompanyLinkResult {
        try ensureLoadedForWrite()

        // Reject obsolete undo payloads whenever any later company/rule change superseded the state.
        guard let expectedRevision = undo.expectedRevision,
              expectedRevision == companyGraphRevision else {
            return UndoCompanyLinkResult(changed: false, removal: nil)
        }

        // Validate preconditions against current state before mutating anything.
        if let rawDomain = undo.addedDomain {
            guard let addedDomain = Self.normalizeDomain(rawDomain),
                  let rawTarget = undo.targetCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTarget.isEmpty,
                  let targetIdx = state.companies.firstIndex(where: { $0.id.lowercased() == rawTarget.lowercased() })
                      ?? Self.companyRecord(in: state, forIDOrDomain: rawTarget).flatMap({ rec in
                          state.companies.firstIndex(where: { $0.id == rec.id })
                      }) else {
                return UndoCompanyLinkResult(changed: false, removal: nil)
            }
            let targetRec = state.companies[targetIdx]
            let canRemoveDomain = targetRec.domains.contains(addedDomain) && !(
                targetRec.domains.count <= 1
                    && targetRec.members.isEmpty
                    && targetRec.id.lowercased().hasPrefix("co_dom_")
            )
            guard canRemoveDomain else {
                return UndoCompanyLinkResult(changed: false, removal: nil)
            }
        }

        if undo.email != nil {
            guard let email = Self.normalizeEmail(undo.email) else {
                return UndoCompanyLinkResult(changed: false, removal: nil)
            }
            let current = Self.resolvePersonState(in: state, forEmail: email)
            if let expectedID = undo.expectedCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines), !expectedID.isEmpty {
                guard current.effectivePriorCompanyID?.lowercased() == expectedID.lowercased() else {
                    return UndoCompanyLinkResult(changed: false, removal: nil)
                }
            } else if undo.expectsUnlinked {
                guard current.priorExplicitOwner == nil && current.effectivePriorCompanyID == nil else {
                    return UndoCompanyLinkResult(changed: false, removal: nil)
                }
                if let rawDomain = current.rawDomain, !Self.isGenericDomain(rawDomain) {
                    guard current.wasExcluded else {
                        return UndoCompanyLinkResult(changed: false, removal: nil)
                    }
                }
            } else if let rawTarget = undo.targetCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty {
                guard current.effectivePriorCompanyID?.lowercased() == rawTarget.lowercased() else {
                    return UndoCompanyLinkResult(changed: false, removal: nil)
                }
            }
        } else if undo.addedDomain == nil && undo.previousTargetHidden == true {
            guard let rawTarget = undo.targetCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTarget.isEmpty,
                  let targetRec = state.companies.first(where: { $0.id.lowercased() == rawTarget.lowercased() }),
                  !targetRec.hidden else {
                return UndoCompanyLinkResult(changed: false, removal: nil)
            }
        }

        var next = state
        var removalResult: DomainRemovalResult?
        var migratedTargetID: String?

        // 1. Reverse domain addition only if this forward operation actually added the domain.
        if let rawDomain = undo.addedDomain,
           let addedDomain = Self.normalizeDomain(rawDomain),
           let rawTarget = undo.targetCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTarget.isEmpty,
           let targetIdx = next.companies.firstIndex(where: { $0.id.lowercased() == rawTarget.lowercased() })
               ?? Self.companyRecord(in: next, forIDOrDomain: rawTarget).flatMap({ rec in
                   next.companies.firstIndex(where: { $0.id == rec.id })
               }),
           let removed = Self.removeDomainFromCompanyRecord(in: &next, at: targetIdx, domain: addedDomain) {
            if let carried = undo.carriedExcludedEmails, !carried.isEmpty {
                let carriedSet = Set(carried.compactMap(Self.normalizeEmail))
                next.companies[targetIdx].excluded.removeAll { carriedSet.contains($0.lowercased()) }
            }
            migratedTargetID = removed.companyID
            removalResult = removed

            if let ownerKey = undo.previousDomainOwnerId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ownerKey.isEmpty,
               let ownerIdx = next.companies.firstIndex(where: { $0.id.lowercased() == ownerKey.lowercased() }),
               ownerIdx != targetIdx,
               !next.companies.contains(where: { $0.id != next.companies[ownerIdx].id && Self.isActiveDomainOwner($0, for: addedDomain, in: next) }) {
                if !next.companies[ownerIdx].domains.contains(addedDomain) {
                    if let priorIndex = undo.previousDomainOwnerIndex {
                        let clamped = min(max(0, priorIndex), next.companies[ownerIdx].domains.count)
                        next.companies[ownerIdx].domains.insert(addedDomain, at: clamped)
                    } else {
                        next.companies[ownerIdx].domains.append(addedDomain)
                    }
                }
            }
        }

        // 2. Reverse person explicit membership and domain exclusions without mutating prior owner visibility.
        if let email = Self.normalizeEmail(undo.email) {
            let emailDomain = MeetingPerson(name: nil, email: email).domain?.lowercased()
            for idx in next.companies.indices {
                next.companies[idx].members.removeAll { $0 == email }
            }
            if let prevKey = undo.previousExplicitCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prevKey.isEmpty,
               let prevRec = Self.companyRecord(in: next, forIDOrDomain: prevKey),
               let prevIdx = next.companies.firstIndex(where: { $0.id == prevRec.id }) {
                next.companies[prevIdx].excluded.removeAll { $0 == email }
                if !next.companies[prevIdx].members.contains(email) {
                    next.companies[prevIdx].members.append(email)
                }
            }
            if undo.wasExcluded {
                if let emailDomain, !Self.isGenericDomain(emailDomain),
                   let domRec = Self.companyRecord(in: next, forIDOrDomain: emailDomain)
                       ?? Self.ensureCompanyRecord(in: &next, idOrDomain: emailDomain),
                   let domIdx = next.companies.firstIndex(where: { $0.id == domRec.id }) {
                    if !next.companies[domIdx].excluded.contains(email) {
                        next.companies[domIdx].excluded.append(email)
                    }
                }
            } else {
                if let emailDomain, !Self.isGenericDomain(emailDomain) {
                    for idx in next.companies.indices where next.companies[idx].domains.contains(emailDomain) {
                        next.companies[idx].excluded.removeAll { $0 == email }
                    }
                }
            }
        }

        // 3. Reverse newly-created target records or explicit/hidden metadata flags.
        if let targetKey = (migratedTargetID ?? undo.targetCompanyId)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !targetKey.isEmpty,
           let targetIdx = next.companies.firstIndex(where: { $0.id.lowercased() == targetKey.lowercased() }) {
            let rec = next.companies[targetIdx]
            let hasRules = next.rules.contains {
                $0.kind == .company && $0.value.caseInsensitiveCompare(rec.id) == .orderedSame
            }
            if undo.createdTargetCompany {
                if rec.members.isEmpty && rec.excluded.isEmpty && !rec.hidden && rec.domains.count <= 1 && !hasRules {
                    next.companies.remove(at: targetIdx)
                }
            } else {
                if undo.previousTargetExplicit == false && rec.members.isEmpty && rec.domains.count <= 1 && !hasRules {
                    next.companies[targetIdx].explicit = false
                }
                if undo.previousTargetHidden == true {
                    next.companies[targetIdx].hidden = true
                }
            }
        }

        guard next != state else {
            return UndoCompanyLinkResult(changed: false, removal: nil)
        }
        try commit(next, notify: notify)
        return UndoCompanyLinkResult(changed: true, removal: removalResult)
    }

    @discardableResult
    func mergeCompanies(fromId: String, intoId: String, notify: Bool = true) throws -> [String] {
        try ensureLoadedForWrite()
        let fromKey = fromId.trimmingCharacters(in: .whitespacesAndNewlines)
        let intoKey = intoId.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = state
        guard fromKey != intoKey,
              let into = Self.ensureCompanyRecord(in: &next, idOrDomain: intoKey),
              let from = Self.ensureCompanyRecord(in: &next, idOrDomain: fromKey),
              from.id != into.id,
              let intoIdx = next.companies.firstIndex(where: { $0.id == into.id }),
              let fromIdx = next.companies.firstIndex(where: { $0.id == from.id })
        else { return [] }

        let intoIDLower = into.id.lowercased()
        let intoExistingDomains = Set(next.companies[intoIdx].domains.map { $0.lowercased() })
        let source = next.companies[fromIdx]
        var consumedKeys: [String] = [source.id]
        let fromKeyLower = fromKey.lowercased()
        if !fromKey.isEmpty && fromKeyLower != intoIDLower && !intoExistingDomains.contains(fromKeyLower) {
            if fromKeyLower.hasPrefix("co_dom_") {
                let bare = String(fromKeyLower.dropFirst("co_dom_".count))
                if !bare.isEmpty && !intoExistingDomains.contains(bare) && bare != intoIDLower {
                    consumedKeys.append(fromKey)
                    consumedKeys.append(bare)
                }
            } else {
                consumedKeys.append(fromKey)
            }
        }
        for d in source.domains where !d.isEmpty {
            let dl = d.lowercased()
            if !intoExistingDomains.contains(dl) && dl != intoIDLower && "co_dom_\(dl)" != intoIDLower {
                consumedKeys.append(d)
                consumedKeys.append("co_dom_\(d)")
            }
            if !next.companies[intoIdx].domains.contains(d) {
                next.companies[intoIdx].domains.append(d)
            }
        }
        for m in source.members where !next.companies[intoIdx].members.contains(m) {
            next.companies[intoIdx].members.append(m)
            next.companies[intoIdx].excluded.removeAll { $0 == m }
        }
        for e in source.excluded where !next.companies[intoIdx].members.contains(e) && !next.companies[intoIdx].excluded.contains(e) {
            next.companies[intoIdx].excluded.append(e)
        }
        next.companies[intoIdx].hidden = false
        next.companies[intoIdx].explicit = true
        next.companies.remove(at: fromIdx)

        Self.migrateCompanyReferences(in: &next, fromID: source.id, toID: into.id)
        try commit(next, notify: notify)
        return consumedKeys
    }

    private static func migrateCompanyReferences(in state: inout State, fromID: String, toID: String) {
        var targetHasRule = state.rules.contains {
            $0.kind == .company && $0.value.caseInsensitiveCompare(toID) == .orderedSame
        }
        var updatedRules: [FilingRule] = []
        for var rule in state.rules {
            if rule.kind == .company && rule.value.caseInsensitiveCompare(fromID) == .orderedSame {
                if targetHasRule { continue }
                rule.value = toID
                targetHasRule = true
            }
            updatedRules.append(rule)
        }
        state.rules = updatedRules

        if state.dismissedRuleOffers.contains(fromID) {
            state.dismissedRuleOffers.removeAll { $0 == fromID }
            if !state.dismissedRuleOffers.contains(toID) {
                state.dismissedRuleOffers.append(toID)
            }
        }

        let oldPrefix = "\(fromID.lowercased())|"
        let newPrefix = "\(toID.lowercased())|"
        var migratedLinks: [String] = []
        for entry in state.dismissedPersonLinks {
            let rewritten = entry.hasPrefix(oldPrefix) ? newPrefix + entry.dropFirst(oldPrefix.count) : entry
            if !migratedLinks.contains(rewritten) {
                migratedLinks.append(rewritten)
            }
        }
        state.dismissedPersonLinks = migratedLinks
    }

    func setSelf(email rawEmail: String, isSelf: Bool) throws {
        guard let email = Self.normalizeEmail(rawEmail) else { return }
        try ensureLoadedForWrite()
        var next = state
        if isSelf {
            next.notSelfEmails.removeAll { $0 == email }
            if !next.selfEmails.contains(email) {
                next.selfEmails.append(email)
            }
        } else {
            next.selfEmails.removeAll { $0 == email }
            if !next.notSelfEmails.contains(email) {
                next.notSelfEmails.append(email)
            }
        }
        try commit(next)
    }

    func replaceSelfEmails(_ rawEmails: [String], userEmail: String?, detectedEmails: Set<String>) throws {
        try ensureLoadedForWrite()
        let desired = Set(rawEmails.compactMap(Self.normalizeEmail))
        // Preserve existing explicit exclusions alongside any currently auto-detected ones.
        var auto = detectedEmails
        if let primary = Self.normalizeEmail(userEmail) { auto.insert(primary) }
        var next = state
        next.notSelfEmails = Set(next.notSelfEmails).union(auto).subtracting(desired).sorted()
        next.selfEmails = desired.sorted()
        try commit(next)
    }

    func setCompanyHidden(idOrDomain: String, hidden: Bool) throws {
        try ensureLoadedForWrite()
        var next = state
        guard let record = Self.ensureCompanyRecord(in: &next, idOrDomain: idOrDomain),
              let idx = next.companies.firstIndex(where: { $0.id == record.id }) else { return }
        next.companies[idx].hidden = hidden
        if !hidden {
            next.companies[idx].explicit = true
        }
        try commit(next)
    }

    func setPersonHidden(key: String, hidden: Bool) throws {
        let norm = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { return }
        try ensureLoadedForWrite()
        var next = state
        if hidden {
            if !next.hiddenPeople.contains(norm) {
                next.hiddenPeople.append(norm)
            }
        } else {
            next.hiddenPeople.removeAll { $0 == norm }
        }
        try commit(next)
    }

    // MARK: - Filing Rules & Dismissals

    @discardableResult
    func addRule(folderId: String, kind: FilingRule.Kind, value: String) throws -> FilingRule? {
        let trimmedFolder = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFolder.isEmpty, !trimmedValue.isEmpty else { return nil }
        try ensureLoadedForWrite()
        let normalizedValue = kind == .titleContains ? trimmedValue : trimmedValue.lowercased()
        var next = state

        // If the rule targets a company domain, implicit company, or custom company, keep identity unified.
        if let existingIdx = next.rules.firstIndex(where: {
            Self.entityRuleMatches($0, kind: kind, normalizedValue: normalizedValue, in: next)
        }) {
            next.rules[existingIdx].folderId = trimmedFolder
            next.rules[existingIdx].value = normalizedValue
            let updated = next.rules[existingIdx]
            try commit(next)
            return updated
        }

        let rule = FilingRule(
            id: "rule_\(UUID().uuidString.lowercased())",
            folderId: trimmedFolder,
            kind: kind,
            value: normalizedValue
        )
        next.rules.append(rule)
        try commit(next)
        return rule
    }

    func removeRule(id: String) throws {
        try ensureLoadedForWrite()
        var next = state
        let before = next.rules.count
        next.rules.removeAll { $0.id == id }
        guard next.rules.count != before else { return }
        try commit(next)
    }

    func removeRules(forFolderId folderId: String, clearingAutoFiledMeetings meetingIDs: [String] = [], notify: Bool = true) throws {
        try ensureLoadedForWrite()
        var next = state
        next.rules.removeAll { $0.folderId == folderId }
        for mid in meetingIDs {
            next.filedByRuleMeetings.removeValue(forKey: mid)
        }
        try commit(next, notify: notify)
    }

    private static func companyRuleKeys(in state: State, rawValue: String) -> Set<String> {
        let lower = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return [] }
        var keys: Set<String> = [lower]
        if let dom = extractedDomain(fromKey: lower) {
            keys.insert(dom)
            keys.insert(implicitCompanyID(forDomain: dom).lowercased())
        }
        if let record = companyRecord(in: state, forIDOrDomain: lower) {
            keys.insert(record.id.lowercased())
            for domain in record.domains where !domain.isEmpty {
                let dl = domain.lowercased()
                keys.insert(dl)
                keys.insert(implicitCompanyID(forDomain: dl).lowercased())
            }
        }
        return keys
    }

    private static func entityRuleMatches(
        _ rule: FilingRule,
        kind: FilingRule.Kind,
        normalizedValue norm: String,
        in state: State
    ) -> Bool {
        guard rule.kind == kind else { return false }
        if rule.value.caseInsensitiveCompare(norm) == .orderedSame {
            return true
        }
        guard kind == .company else { return false }
        return !companyRuleKeys(in: state, rawValue: rule.value)
            .isDisjoint(with: companyRuleKeys(in: state, rawValue: norm))
    }

    private static func applyEntityRule(
        in state: inout State,
        kind: FilingRule.Kind,
        normalizedValue norm: String,
        folderId: String?
    ) {
        let trimmedFolder = folderId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetFolder = (trimmedFolder?.isEmpty == false) ? trimmedFolder! : nil
        let matchingIndices = state.rules.indices.filter {
            entityRuleMatches(state.rules[$0], kind: kind, normalizedValue: norm, in: state)
        }
        if let targetFolder {
            if let firstIdx = matchingIndices.first {
                if matchingIndices.count == 1
                    && state.rules[firstIdx].folderId == targetFolder
                    && state.rules[firstIdx].value == norm {
                    return
                }
                state.rules[firstIdx].folderId = targetFolder
                state.rules[firstIdx].value = norm
                for duplicateIdx in matchingIndices.dropFirst().reversed() {
                    state.rules.remove(at: duplicateIdx)
                }
            } else {
                state.rules.append(FilingRule(
                    id: "rule_\(UUID().uuidString.lowercased())",
                    folderId: targetFolder,
                    kind: kind,
                    value: norm
                ))
            }
        } else {
            guard !matchingIndices.isEmpty else { return }
            for idx in matchingIndices.reversed() {
                state.rules.remove(at: idx)
            }
        }
    }

    /// Sets or clears the single "Always File Into" rule for a company or person.
    func setEntityRule(kind: FilingRule.Kind, value: String, folderId: String?) throws {
        _ = try commitEntityRuleChange(kind: kind, value: value, folderId: folderId)
    }

    func currentEntityRuleFolderID(
        kind: FilingRule.Kind,
        value: String,
        liveFolderIDs: Set<String>? = nil
    ) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let norm = kind == .titleContains ? trimmed : trimmed.lowercased()
        let matches = state.rules.filter {
            Self.entityRuleMatches($0, kind: kind, normalizedValue: norm, in: state)
        }
        if let liveFolderIDs,
           let liveMatch = matches.first(where: { liveFolderIDs.contains($0.folderId) }) {
            return liveMatch.folderId
        }
        return matches.first?.folderId
    }

    @discardableResult
    func commitEntityRuleChange(
        kind: FilingRule.Kind,
        value: String,
        folderId: String?,
        autoFiledMeetingIDs: [String] = [],
        liveFolderIDs: Set<String>? = nil,
        notify: Bool = true
    ) throws -> EntityRuleMutationResult {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = kind == .titleContains ? trimmed : trimmed.lowercased()
        guard !norm.isEmpty else {
            return EntityRuleMutationResult(changed: false, previousFolderId: nil)
        }
        try ensureLoadedForWrite()
        let matchingSnapshots = state.rules.enumerated().compactMap { idx, rule -> PreviousRuleSnapshot? in
            Self.entityRuleMatches(rule, kind: kind, normalizedValue: norm, in: state)
                ? PreviousRuleSnapshot(index: idx, rule: rule)
                : nil
        }
        let previousFolderId: String?
        if let liveFolderIDs,
           let liveMatch = matchingSnapshots.first(where: { liveFolderIDs.contains($0.rule.folderId) }) {
            previousFolderId = liveMatch.rule.folderId
        } else {
            previousFolderId = matchingSnapshots.first?.rule.folderId
        }
        var next = state
        Self.applyEntityRule(in: &next, kind: kind, normalizedValue: norm, folderId: folderId)
        for rawID in autoFiledMeetingIDs {
            let mid = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty else { continue }
            next.filedByRuleMeetings[mid] = "rule"
        }
        guard next != state else {
            return EntityRuleMutationResult(changed: false, previousFolderId: previousFolderId, previousRules: matchingSnapshots)
        }
        try commit(next, notify: notify, bumpRevision: !autoFiledMeetingIDs.isEmpty)
        return EntityRuleMutationResult(changed: true, previousFolderId: previousFolderId, previousRules: matchingSnapshots)
    }

    @discardableResult
    func restoreEntityRuleUndo(
        _ undo: EntityRuleUndo,
        revertedMeetings: [MovedMeetingUndo],
        liveFolderIDs: Set<String>,
        hasLedgerReverts: Bool = false,
        notify: Bool = true
    ) throws -> Bool {
        try ensureLoadedForWrite()
        guard let expectedRevision = undo.expectedRevision,
              expectedRevision == companyGraphRevision else {
            return false
        }
        let trimmed = undo.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = undo.kind == .titleContains ? trimmed : trimmed.lowercased()
        guard !norm.isEmpty else { return false }
        let currentFolderID = currentEntityRuleFolderID(kind: undo.kind, value: norm, liveFolderIDs: liveFolderIDs)
        guard currentFolderID == undo.targetFolderId else {
            return false
        }
        var next = state
        let matchingIndices = next.rules.indices.filter {
            Self.entityRuleMatches(next.rules[$0], kind: undo.kind, normalizedValue: norm, in: next)
        }
        for idx in matchingIndices.reversed() {
            next.rules.remove(at: idx)
        }
        if !undo.previousRules.isEmpty {
            let liveSnapshots = undo.previousRules
                .filter { liveFolderIDs.contains($0.rule.folderId) }
                .sorted { $0.index < $1.index }
            for snap in liveSnapshots {
                if !next.rules.contains(where: { $0.id == snap.rule.id }) {
                    let pos = min(max(0, snap.index), next.rules.count)
                    next.rules.insert(snap.rule, at: pos)
                }
            }
        } else if let prevFolderID = undo.previousFolderId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prevFolderID.isEmpty,
                  liveFolderIDs.contains(prevFolderID) {
            Self.applyEntityRule(in: &next, kind: undo.kind, normalizedValue: norm, folderId: prevFolderID)
        }
        for moved in revertedMeetings {
            if let prevReason = moved.previousFiledReason {
                next.filedByRuleMeetings[moved.meetingId] = prevReason
            } else {
                next.filedByRuleMeetings.removeValue(forKey: moved.meetingId)
            }
        }
        if next == state {
            guard hasLedgerReverts else { return false }
            companyGraphRevision += 1
            return true
        }
        try commit(next, notify: notify, bumpRevision: true)
        return true
    }

    func dismissFilingSuggestion(meetingId: String) throws {
        let norm = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty else { return }
        try ensureLoadedForWrite()
        guard !state.dismissedFilingSuggestions.contains(norm) else { return }
        var next = state
        next.dismissedFilingSuggestions.append(norm)
        try commit(next)
    }

    func dismissRuleOffer(companyId: String) throws {
        let norm = companyId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty else { return }
        try ensureLoadedForWrite()
        guard !state.dismissedRuleOffers.contains(norm) else { return }
        var next = state
        next.dismissedRuleOffers.append(norm)
        try commit(next)
    }

    func dismissPersonLink(companyId: String, email: String) throws {
        guard let normEmail = Self.normalizeEmail(email) else { return }
        try ensureLoadedForWrite()
        let key = "\(companyId.lowercased())|\(normEmail)"
        guard !state.dismissedPersonLinks.contains(key) else { return }
        var next = state
        next.dismissedPersonLinks.append(key)
        try commit(next)
    }

    func isPersonLinkDismissed(companyId: String, email: String) -> Bool {
        guard let normEmail = Self.normalizeEmail(email) else { return false }
        return state.dismissedPersonLinks.contains("\(companyId.lowercased())|\(normEmail)")
    }

    func recordAutoFiled(_ entries: [(itemID: String, reason: String)]) {
        try? recordAutoFiledOrThrow(entries)
    }

    /// Persists auto-file reasons for a batch of meetings before committing folder assignments.
    func recordAutoFiledOrThrow(_ entries: [(itemID: String, reason: String)]) throws {
        guard !entries.isEmpty else { return }
        try ensureLoadedForWrite()
        var next = state
        for (id, reason) in entries {
            if next.filedByRuleMeetings[id] != reason {
                next.filedByRuleMeetings[id] = reason
            }
        }
        try commit(next, notify: false)
    }

    func clearAutoFiled(meetingId: String) {
        try? clearAutoFiledOrThrow(meetingId: meetingId)
    }

    func clearAutoFiledOrThrow(meetingId: String) throws {
        try ensureLoadedForWrite()
        guard state.filedByRuleMeetings[meetingId] != nil else { return }
        var next = state
        next.filedByRuleMeetings.removeValue(forKey: meetingId)
        try commit(next, notify: false)
    }

    func restoreState(_ previous: State, revision previousRevision: Int? = nil) throws {
        if previous != state {
            try persist(previous)
            state = previous
            if let previousRevision {
                companyGraphRevision = previousRevision
            } else {
                companyGraphRevision += 1
            }
        } else if let previousRevision {
            companyGraphRevision = previousRevision
        }
    }

    /// Atomically applies all organization-store side effects of filing a meeting
    /// from the post-meeting companion: clears any prior auto-file reason,
    /// optionally dismisses the filing suggestion, and optionally sets a company rule.
    func recordManualFiling(
        meetingId: String,
        dismissSuggestion: Bool,
        ruleCompanyId: String?,
        ruleFolderId: String?,
        notify: Bool = false
    ) throws {
        try ensureLoadedForWrite()
        var next = state
        next.filedByRuleMeetings.removeValue(forKey: meetingId)
        if dismissSuggestion {
            let normMeeting = meetingId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normMeeting.isEmpty, !next.dismissedFilingSuggestions.contains(normMeeting) {
                next.dismissedFilingSuggestions.append(normMeeting)
            }
        }
        if let rawCompany = ruleCompanyId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawCompany.isEmpty,
           let rawFolder = ruleFolderId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawFolder.isEmpty {
            Self.applyEntityRule(in: &next, kind: .company, normalizedValue: rawCompany, folderId: rawFolder)
        }
        try commit(next, notify: notify)
    }

    func markMigratedBuiltInFolders() {
        try? markMigratedBuiltInFoldersOrThrow()
    }

    func markMigratedBuiltInFoldersOrThrow() throws {
        try ensureLoadedForWrite()
        guard !state.hasMigratedBuiltInFolders else { return }
        var next = state
        next.hasMigratedBuiltInFolders = true
        try commit(next, notify: false)
    }

    private func persist(_ candidate: State) throws {
        guard let fileURL else { return }
        guard !loadFailed else { throw OrganizationError.saveFailed }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(candidate).write(to: fileURL, options: [.atomic])
        } catch {
            NSLog("Resonant: could not save organization state: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    private func commit(_ candidate: State, notify: Bool = true, bumpRevision: Bool = false) throws {
        guard candidate != state else { return }
        let companyGraphChanged = bumpRevision || candidate.companies != state.companies || candidate.rules != state.rules
        try persist(candidate)
        state = candidate
        if companyGraphChanged {
            companyGraphRevision += 1
        }
        if notify { onChange?() }
    }
}
