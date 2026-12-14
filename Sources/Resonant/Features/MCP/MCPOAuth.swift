import CryptoKit
import Foundation
import Security
import os

struct MCPOAuthClientRecord: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let tokenHash: String
    let createdAt: String
    var lastUsedAt: String?
}

struct MCPOAuthClientPublic: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let createdAt: String
    let lastUsedAt: String?

    init(from record: MCPOAuthClientRecord) {
        self.id = record.id
        self.name = record.name
        self.createdAt = record.createdAt
        self.lastUsedAt = record.lastUsedAt
    }
}

struct MCPAuthVerifyResult: Equatable, Sendable {
    let authorized: Bool
    let clientUpdated: Bool
}

enum MCPOAuthAuthorizeResponse: Equatable, Sendable {
    case html(status: Int, html: String)
    case redirect(location: String)
    case badRequest(status: Int, error: String)
}

struct MCPOAuthTokenResponse: Equatable, Sendable {
    let status: Int
    let body: Data
    let clientCreated: Bool
}

enum RemoteMCPCloudflareSecretStore {
    static let keychainKey = "remoteMcpCloudflareToken"

    @discardableResult
    static func save(token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delete()
        }
        return KeychainHelper.save(key: keychainKey, value: trimmed)
    }

    static func read() -> String? {
        guard let raw = KeychainHelper.read(key: keychainKey) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    static func delete() -> Bool {
        KeychainHelper.delete(key: keychainKey)
    }

    static func hasToken() -> Bool {
        read() != nil
    }
}

final class MCPOAuthStore: Sendable {
    private struct FileState: Codable, Sendable {
        var bearerToken: String
        var signingSecret: String
        var oauthClients: [MCPOAuthClientRecord]
    }

    private struct StatelessClientPayload: Codable, Sendable {
        let v: Int
        let n: String
        let r: [String]
        let iat: Int64
    }

    private struct SignedAuthorizePayload: Codable, Sendable {
        let cid: String
        let name: String
        let ru: String
        let st: String?
        let cc: String
        let iat: Int64
    }

    private struct PendingAuthCode: Sendable {
        let clientID: String
        let clientName: String
        let redirectURI: String
        let codeChallenge: String
        let expiresAt: Date
    }

    private struct RegisterRequestBody: Decodable {
        let clientName: String?
        let redirectUris: [String]?

        enum CodingKeys: String, CodingKey {
            case clientName = "client_name"
            case redirectUris = "redirect_uris"
        }
    }

    private struct RegisterResponseBody: Encodable {
        let clientId: String
        let clientName: String
        let redirectUris: [String]
        let grantTypes: [String]
        let responseTypes: [String]
        let tokenEndpointAuthMethod: String
        let scope: String

        enum CodingKeys: String, CodingKey {
            case clientId = "client_id"
            case clientName = "client_name"
            case redirectUris = "redirect_uris"
            case grantTypes = "grant_types"
            case responseTypes = "response_types"
            case tokenEndpointAuthMethod = "token_endpoint_auth_method"
            case scope
        }
    }

    private struct TokenResponseBody: Encodable {
        let accessToken: String
        let tokenType: String
        let scope: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case scope
        }
    }

    private struct OAuthErrorPayload: Encodable {
        let error: String
        let errorDescription: String

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
        }
    }

    private struct LockedPersisted: Sendable {
        var fileState: FileState
    }

    private struct LockedEphemeral: Sendable {
        var pairingCode: String
        var pendingCodes: [String: PendingAuthCode]
        var failedPairingAttempts: [Date]
    }

    private static let crockfordAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let authCodeTTL: TimeInterval = 5 * 60
    private static let authFormTTLSeconds: Int64 = 10 * 60
    private static let pairingRateWindow: TimeInterval = 60
    private static let pairingMaxFailures = 5
    private static let maxPendingCodes = 64
    private static let maxRedirectURIs = 10

    private let fileURL: URL
    private let persisted: OSAllocatedUnfairLock<LockedPersisted>
    private let ephemeral: OSAllocatedUnfairLock<LockedEphemeral>

    static func defaultDirectoryURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        let dirName = AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary)
            ? ".resonant-community"
            : ".resonant"
        return homeDirectory.appendingPathComponent(dirName)
    }

    static var defaultDirectoryURL: URL {
        defaultDirectoryURL()
    }

    init(directoryURL: URL = MCPOAuthStore.defaultDirectoryURL) {
        let url = directoryURL.appendingPathComponent("mcp-auth.json")
        self.fileURL = url
        let loaded = Self.loadOrCreateFileState(at: url)
        self.persisted = OSAllocatedUnfairLock(initialState: LockedPersisted(fileState: loaded))
        self.ephemeral = OSAllocatedUnfairLock(
            initialState: LockedEphemeral(
                pairingCode: Self.generatePairingCode(),
                pendingCodes: [:],
                failedPairingAttempts: []
            )
        )
    }

    var bearerToken: String {
        persisted.withLock { $0.fileState.bearerToken }
    }

    var pairingCode: String {
        ephemeral.withLock { $0.pairingCode }
    }

    func oauthClientsPublic() -> [MCPOAuthClientPublic] {
        persisted.withLock { state in
            state.fileState.oauthClients.map { MCPOAuthClientPublic(from: $0) }
        }
    }

    @discardableResult
    func rotateBearerToken() -> String {
        let url = fileURL
        return persisted.withLock { state in
            let next = Self.generateBearerToken()
            state.fileState.bearerToken = next
            Self.saveFileState(state.fileState, to: url)
            return next
        }
    }

    @discardableResult
    func rotatePairingCode() -> String {
        ephemeral.withLock { state in
            let next = Self.generatePairingCode()
            state.pairingCode = next
            state.failedPairingAttempts.removeAll()
            return next
        }
    }

    @discardableResult
    func revokeClient(id: String?, all: Bool) -> Bool {
        let url = fileURL
        return persisted.withLock { state in
            let before = state.fileState.oauthClients.count
            if all {
                state.fileState.oauthClients.removeAll()
            } else if let rawID = id?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
                state.fileState.oauthClients.removeAll { $0.id == rawID }
            }
            let changed = state.fileState.oauthClients.count != before
            if changed {
                Self.saveFileState(state.fileState, to: url)
            }
            return changed
        }
    }

    func verifySecretPathToken(_ presented: String) -> Bool {
        let trimmed = presented.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expected = persisted.withLock { $0.fileState.bearerToken }
        return Self.constantTimeEquals(Data(trimmed.utf8), Data(expected.utf8))
    }

    func verifyBearerOrOAuthToken(_ presented: String) -> MCPAuthVerifyResult {
        let trimmed = presented.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return MCPAuthVerifyResult(authorized: false, clientUpdated: false)
        }
        let url = fileURL
        return persisted.withLock { state in
            if Self.constantTimeEquals(Data(trimmed.utf8), Data(state.fileState.bearerToken.utf8)) {
                return MCPAuthVerifyResult(authorized: true, clientUpdated: false)
            }
            let presentedHash = Self.sha256Hex(Data(trimmed.utf8))
            var matchedIndex: Int?
            for index in state.fileState.oauthClients.indices {
                let candidateHash = state.fileState.oauthClients[index].tokenHash
                if Self.constantTimeEquals(Data(presentedHash.utf8), Data(candidateHash.utf8)) {
                    matchedIndex = index
                }
            }
            guard let matchedIndex else {
                return MCPAuthVerifyResult(authorized: false, clientUpdated: false)
            }
            let shouldPersist = state.fileState.oauthClients[matchedIndex].lastUsedAt == nil
            state.fileState.oauthClients[matchedIndex].lastUsedAt = Self.isoTimestamp()
            if shouldPersist {
                Self.saveFileState(state.fileState, to: url)
            }
            return MCPAuthVerifyResult(authorized: true, clientUpdated: shouldPersist)
        }
    }

    func handleRegister(body: Data) -> (status: Int, body: Data) {
        let parsed: RegisterRequestBody
        do {
            parsed = try JSONDecoder().decode(RegisterRequestBody.self, from: body)
        } catch {
            return Self.oauthError(
                status: 400,
                error: "invalid_client_metadata",
                description: "Invalid JSON body."
            )
        }
        guard let rawURIs = parsed.redirectUris, !rawURIs.isEmpty, rawURIs.count <= Self.maxRedirectURIs else {
            return Self.oauthError(
                status: 400,
                error: "invalid_redirect_uri",
                description: "redirect_uris must contain between 1 and 10 URIs."
            )
        }
        for uri in rawURIs where !Self.isValidRedirectURI(uri) {
            return Self.oauthError(
                status: 400,
                error: "invalid_redirect_uri",
                description: "redirect_uris must use https:// or loopback http:// without credentials or fragments."
            )
        }
        let clientName = Self.sanitizeClientName(parsed.clientName ?? "MCP Client")
        let payload = StatelessClientPayload(
            v: 1,
            n: clientName,
            r: rawURIs,
            iat: Int64(Date().timeIntervalSince1970)
        )
        let secret = persisted.withLock { $0.fileState.signingSecret }
        guard let signed = Self.signJSONToken(payload, secret: secret) else {
            return Self.oauthError(status: 500, error: "server_error", description: "Failed to sign client_id.")
        }
        let clientID = "rc_\(signed)"
        let responseBody = RegisterResponseBody(
            clientId: clientID,
            clientName: clientName,
            redirectUris: rawURIs,
            grantTypes: ["authorization_code"],
            responseTypes: ["code"],
            tokenEndpointAuthMethod: "none",
            scope: "mcp"
        )
        return Self.encodeJSONResponse(status: 201, value: responseBody)
    }

    func handleAuthorizeGet(query: [String: String]) -> MCPOAuthAuthorizeResponse {
        let clientID = query["client_id"] ?? ""
        let redirectURI = query["redirect_uri"] ?? ""
        let responseType = query["response_type"] ?? ""
        let codeChallenge = query["code_challenge"] ?? ""
        let codeChallengeMethod = query["code_challenge_method"] ?? ""
        let rawState = query["state"] ?? ""
        let state = rawState.isEmpty ? nil : rawState

        guard let client = verifyStatelessClientID(clientID) else {
            return .badRequest(status: 400, error: "Invalid or unknown client_id.")
        }
        guard client.r.contains(redirectURI), Self.isValidRedirectURI(redirectURI) else {
            return .badRequest(status: 400, error: "redirect_uri does not match registered client redirect_uris.")
        }
        guard responseType == "code" else {
            return Self.redirectWithError(
                redirectURI: redirectURI,
                error: "unsupported_response_type",
                description: "Only response_type=code is supported.",
                state: state
            )
        }
        guard !codeChallenge.isEmpty, codeChallengeMethod == "S256" else {
            return Self.redirectWithError(
                redirectURI: redirectURI,
                error: "invalid_request",
                description: "PKCE S256 code_challenge is required.",
                state: state
            )
        }

        let authPayload = SignedAuthorizePayload(
            cid: clientID,
            name: client.n,
            ru: redirectURI,
            st: state,
            cc: codeChallenge,
            iat: Int64(Date().timeIntervalSince1970)
        )
        let secret = persisted.withLock { $0.fileState.signingSecret }
        guard let signedReq = Self.signJSONToken(authPayload, secret: secret) else {
            return .badRequest(status: 500, error: "Failed to prepare authorization request.")
        }

        return .html(
            status: 200,
            html: Self.renderConsentHTML(
                clientName: client.n,
                redirectURI: redirectURI,
                signedReq: signedReq,
                errorMessage: nil
            )
        )
    }

    func handleAuthorizePost(body: Data) -> MCPOAuthAuthorizeResponse {
        let form = Self.parseFormURLEncoded(body)
        let signedReq = form["auth_req"] ?? ""
        let decision = form["decision"] ?? "approve"
        let submittedCode = form["pairing_code"] ?? ""

        let signingSecret = persisted.withLock { $0.fileState.signingSecret }
        guard let authPayload = Self.verifyJSONToken(
            signedReq,
            as: SignedAuthorizePayload.self,
            secret: signingSecret
        ) else {
            return .badRequest(status: 400, error: "Invalid authorization request signature.")
        }

        let nowSecs = Int64(Date().timeIntervalSince1970)
        let age = nowSecs - authPayload.iat
        if age < -60 || age > Self.authFormTTLSeconds {
            return .badRequest(status: 400, error: "Authorization request expired. Please start sign-in again.")
        }

        guard verifyStatelessClientID(authPayload.cid) != nil,
              Self.isValidRedirectURI(authPayload.ru) else {
            return .badRequest(status: 400, error: "Invalid client or redirect_uri.")
        }

        if decision == "deny" {
            return Self.redirectWithError(
                redirectURI: authPayload.ru,
                error: "access_denied",
                description: "Authorization was denied by the user.",
                state: authPayload.st
            )
        }

        enum PairingOutcome {
            case rateLimited
            case mismatch
            case approved(rawCode: String)
        }

        let outcome: PairingOutcome = ephemeral.withLock { eph in
            let now = Date()
            eph.failedPairingAttempts.removeAll { now.timeIntervalSince($0) >= Self.pairingRateWindow }
            if eph.failedPairingAttempts.count >= Self.pairingMaxFailures {
                return .rateLimited
            }

            let expectedNorm = Self.normalizePairingCode(eph.pairingCode)
            let submittedNorm = Self.normalizePairingCode(submittedCode)
            if submittedNorm.isEmpty
                || !Self.constantTimeEquals(Data(submittedNorm.utf8), Data(expectedNorm.utf8)) {
                eph.failedPairingAttempts.append(now)
                return .mismatch
            }

            eph.failedPairingAttempts.removeAll()
            eph.pendingCodes = eph.pendingCodes.filter { $0.value.expiresAt > now }
            if eph.pendingCodes.count >= Self.maxPendingCodes {
                if let oldest = eph.pendingCodes.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
                    eph.pendingCodes.removeValue(forKey: oldest.key)
                }
            }

            let rawCode = Self.generateRandomHex256()
            let codeHash = Self.sha256Hex(Data(rawCode.utf8))
            eph.pendingCodes[codeHash] = PendingAuthCode(
                clientID: authPayload.cid,
                clientName: authPayload.name,
                redirectURI: authPayload.ru,
                codeChallenge: authPayload.cc,
                expiresAt: now.addingTimeInterval(Self.authCodeTTL)
            )
            return .approved(rawCode: rawCode)
        }

        switch outcome {
        case .rateLimited:
            return .html(
                status: 429,
                html: Self.renderConsentHTML(
                    clientName: authPayload.name,
                    redirectURI: authPayload.ru,
                    signedReq: signedReq,
                    errorMessage: "Too many incorrect pairing attempts. Wait a minute or rotate the pairing code in Resonant."
                )
            )
        case .mismatch:
            return .html(
                status: 403,
                html: Self.renderConsentHTML(
                    clientName: authPayload.name,
                    redirectURI: authPayload.ru,
                    signedReq: signedReq,
                    errorMessage: "Incorrect pairing code. Copy the current code from Resonant → Settings → Connect AI apps."
                )
            )
        case .approved(let rawCode):
            return Self.redirectWithCode(
                redirectURI: authPayload.ru,
                code: rawCode,
                state: authPayload.st
            )
        }
    }

    func handleToken(contentType: String?, body: Data) -> MCPOAuthTokenResponse {
        let params: [String: String]
        switch Self.parseTokenParams(contentType: contentType, body: body) {
        case .success(let decoded):
            params = decoded
        case .failure(.invalidJSON(let msg)):
            let err = Self.oauthError(status: 400, error: "invalid_request", description: msg)
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        let grantType = params["grant_type"] ?? ""
        guard grantType == "authorization_code" else {
            let err = Self.oauthError(
                status: 400,
                error: "unsupported_grant_type",
                description: "Only authorization_code grant_type is supported."
            )
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        let code = params["code"] ?? ""
        let clientID = params["client_id"] ?? ""
        let redirectURI = params["redirect_uri"] ?? ""
        let codeVerifier = params["code_verifier"] ?? ""

        if code.isEmpty || clientID.isEmpty || redirectURI.isEmpty || codeVerifier.isEmpty {
            let err = Self.oauthError(
                status: 400,
                error: "invalid_request",
                description: "code, client_id, redirect_uri, and code_verifier are required."
            )
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        guard Self.isValidPKCEVerifier(codeVerifier) else {
            let err = Self.oauthError(
                status: 400,
                error: "invalid_grant",
                description: "Invalid PKCE code_verifier format."
            )
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        guard verifyStatelessClientID(clientID) != nil else {
            let err = Self.oauthError(status: 401, error: "invalid_client", description: "Invalid client_id.")
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        let codeHash = Self.sha256Hex(Data(code.utf8))
        let pending: PendingAuthCode? = ephemeral.withLock { eph in
            let now = Date()
            eph.pendingCodes = eph.pendingCodes.filter { $0.value.expiresAt > now }
            return eph.pendingCodes.removeValue(forKey: codeHash)
        }

        guard let entry = pending else {
            let err = Self.oauthError(
                status: 400,
                error: "invalid_grant",
                description: "Authorization code is invalid or expired."
            )
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        guard entry.clientID == clientID && entry.redirectURI == redirectURI else {
            let err = Self.oauthError(
                status: 400,
                error: "invalid_grant",
                description: "client_id or redirect_uri mismatch."
            )
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        let computedChallenge = Self.base64URLEncode(Data(SHA256.hash(data: Data(codeVerifier.utf8))))
        guard Self.constantTimeEquals(Data(computedChallenge.utf8), Data(entry.codeChallenge.utf8)) else {
            let err = Self.oauthError(
                status: 400,
                error: "invalid_grant",
                description: "PKCE code_verifier verification failed."
            )
            return MCPOAuthTokenResponse(status: err.status, body: err.body, clientCreated: false)
        }

        let accessToken = "rmcp_oauth_\(Self.generateRandomHex256())"
        let tokenHash = Self.sha256Hex(Data(accessToken.utf8))
        let record = MCPOAuthClientRecord(
            id: "cli_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())",
            name: entry.clientName,
            tokenHash: tokenHash,
            createdAt: Self.isoTimestamp(),
            lastUsedAt: nil
        )
        let url = fileURL
        persisted.withLock { state in
            state.fileState.oauthClients.append(record)
            Self.saveFileState(state.fileState, to: url)
        }

        let encoded = Self.encodeJSONResponse(
            status: 200,
            value: TokenResponseBody(accessToken: accessToken, tokenType: "Bearer", scope: "mcp")
        )
        return MCPOAuthTokenResponse(status: encoded.status, body: encoded.body, clientCreated: true)
    }

    private func verifyStatelessClientID(_ clientID: String) -> StatelessClientPayload? {
        guard clientID.hasPrefix("rc_") else { return nil }
        let rest = String(clientID.dropFirst(3))
        let secret = persisted.withLock { $0.fileState.signingSecret }
        guard let payload = Self.verifyJSONToken(rest, as: StatelessClientPayload.self, secret: secret),
              payload.v == 1,
              !payload.r.isEmpty else {
            return nil
        }
        return payload
    }

    // MARK: - Persistence & Crypto Helpers

    private static func loadOrCreateFileState(at url: URL) -> FileState {
        do {
            let data = try Data(contentsOf: url)
            var decoded = try JSONDecoder().decode(FileState.self, from: data)
            var dirty = false
            if decoded.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                decoded.bearerToken = generateBearerToken()
                dirty = true
            }
            if decoded.signingSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                decoded.signingSecret = generateRandomHex256()
                dirty = true
            }
            if dirty {
                saveFileState(decoded, to: url)
            } else {
                enforceFilePermissions(at: url)
            }
            return decoded
        } catch {
            let created = FileState(
                bearerToken: generateBearerToken(),
                signingSecret: generateRandomHex256(),
                oauthClients: []
            )
            saveFileState(created, to: url)
            return created
        }
    }

    private static func saveFileState(_ state: FileState, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(state)
            let fm = FileManager.default
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: url.path) {
                try data.write(to: url, options: .atomic)
            } else {
                fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
            }
            enforceFilePermissions(at: url)
        } catch {
            print("[MCPOAuthStore] Failed to persist mcp-auth.json: \(error)")
        }
    }

    private static func enforceFilePermissions(at url: URL) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            print("[MCPOAuthStore] Failed to set 0600 permissions on \(url.path): \(error)")
        }
    }

    private static func generateRandomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        var fallback = Data()
        while fallback.count < count {
            var uuid = UUID().uuid
            withUnsafeBytes(of: &uuid) { fallback.append(contentsOf: $0) }
        }
        return Data(fallback.prefix(count))
    }

    private static func generateRandomHex256() -> String {
        generateRandomBytes(32).map { String(format: "%02x", $0) }.joined()
    }

    private static func generateBearerToken() -> String {
        "rmcp_\(generateRandomHex256())"
    }

    private static func generatePairingCode() -> String {
        let bytes = Array(generateRandomBytes(8))
        var chars: [Character] = []
        chars.reserveCapacity(9)
        for index in 0..<8 {
            if index == 4 {
                chars.append("-")
            }
            let byteVal = index < bytes.count ? Int(bytes[index]) : 0
            chars.append(crockfordAlphabet[byteVal % 32])
        }
        return String(chars)
    }

    private static func normalizePairingCode(_ raw: String) -> String {
        let filtered = raw.uppercased().filter { ch in
            ch != "-" && ch != " " && ch != "\t" && ch != "\r" && ch != "\n"
        }
        return String(filtered)
    }

    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (lhs, rhs) in zip(a, b) {
            diff |= lhs ^ rhs
        }
        return diff == 0
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ raw: String) -> Data? {
        var padded = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = padded.count % 4
        if remainder == 2 {
            padded.append("==")
        } else if remainder == 3 {
            padded.append("=")
        } else if remainder == 1 {
            return nil
        }
        return Data(base64Encoded: padded)
    }

    private static func hmacSign(data: Data, secret: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: key)
        return base64URLEncode(Data(mac))
    }

    private static func signJSONToken<T: Encodable>(_ value: T, secret: String) -> String? {
        do {
            let encoded = try JSONEncoder().encode(value)
            let payloadB64 = base64URLEncode(encoded)
            let sigB64 = hmacSign(data: Data(payloadB64.utf8), secret: secret)
            return "\(payloadB64).\(sigB64)"
        } catch {
            return nil
        }
    }

    private static func verifyJSONToken<T: Decodable>(_ token: String, as type: T.Type, secret: String) -> T? {
        let parts = token.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let payloadB64 = String(parts[0])
        let sigB64 = String(parts[1])
        let expectedSig = hmacSign(data: Data(payloadB64.utf8), secret: secret)
        guard constantTimeEquals(Data(sigB64.utf8), Data(expectedSig.utf8)),
              let payloadData = base64URLDecode(payloadB64) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(T.self, from: payloadData)
        } catch {
            return nil
        }
    }

    static func isValidRedirectURI(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw,
              let components = URLComponents(string: trimmed),
              components.fragment == nil,
              components.user == nil,
              components.password == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        if scheme == "http" {
            return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
        }
        return false
    }

    private static func sanitizeClientName(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "MCP Client"
        }
        return String(trimmed.prefix(120))
    }

    private static func isValidPKCEVerifier(_ verifier: String) -> Bool {
        let count = verifier.count
        guard count >= 43, count <= 128 else { return false }
        for scalar in verifier.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 65 && v <= 90
            let isLower = v >= 97 && v <= 122
            let isDigit = v >= 48 && v <= 57
            let isUnreserved = v == 45 || v == 46 || v == 95 || v == 126
            if !(isUpper || isLower || isDigit || isUnreserved) {
                return false
            }
        }
        return true
    }

    static func parseFormURLEncoded(_ body: Data) -> [String: String] {
        guard let raw = String(data: body, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for pair in raw.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(parts[0]).replacingOccurrences(of: "+", with: " ")
            let rawValue = parts.count > 1 ? String(parts[1]).replacingOccurrences(of: "+", with: " ") : ""
            let key = rawKey.removingPercentEncoding ?? rawKey
            let value = rawValue.removingPercentEncoding ?? rawValue
            out[key] = value
        }
        return out
    }

    private enum TokenParseError: Error {
        case invalidJSON(String)
    }

    private static func parseTokenParams(contentType: String?, body: Data) -> Result<[String: String], TokenParseError> {
        let trimmedCT = (contentType ?? "").lowercased()
        let firstNonSpace = body.first { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 }
        let isJSON = trimmedCT.contains("application/json") || firstNonSpace == UInt8(ascii: "{")
        if isJSON {
            do {
                let decoded = try JSONDecoder().decode([String: JSONValue].self, from: body)
                var out: [String: String] = [:]
                for (key, value) in decoded {
                    if let s = value.stringValue {
                        out[key] = s
                    }
                }
                return .success(out)
            } catch {
                return .failure(.invalidJSON("Invalid JSON token request body."))
            }
        }
        return .success(parseFormURLEncoded(body))
    }

    private static func redirectWithCode(redirectURI: String, code: String, state: String?) -> MCPOAuthAuthorizeResponse {
        guard var components = URLComponents(string: redirectURI) else {
            return .badRequest(status: 400, error: "Invalid redirect_uri.")
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "code", value: code))
        if let state, !state.isEmpty {
            items.append(URLQueryItem(name: "state", value: state))
        }
        components.queryItems = items
        guard let location = components.url?.absoluteString else {
            return .badRequest(status: 400, error: "Invalid redirect_uri.")
        }
        return .redirect(location: location)
    }

    private static func redirectWithError(
        redirectURI: String,
        error: String,
        description: String,
        state: String?
    ) -> MCPOAuthAuthorizeResponse {
        guard var components = URLComponents(string: redirectURI) else {
            return .badRequest(status: 400, error: description)
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "error", value: error))
        items.append(URLQueryItem(name: "error_description", value: description))
        if let state, !state.isEmpty {
            items.append(URLQueryItem(name: "state", value: state))
        }
        components.queryItems = items
        guard let location = components.url?.absoluteString else {
            return .badRequest(status: 400, error: description)
        }
        return .redirect(location: location)
    }

    private static func oauthError(status: Int, error: String, description: String) -> (status: Int, body: Data) {
        encodeJSONResponse(status: status, value: OAuthErrorPayload(error: error, errorDescription: description))
    }

    private static func encodeJSONResponse<T: Encodable>(status: Int, value: T) -> (status: Int, body: Data) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(value)
            return (status, data)
        } catch {
            return (500, Data("{\"error\":\"server_error\"}".utf8))
        }
    }

    private static func isoTimestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }

    private static func escapeHTML(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func renderConsentHTML(
        clientName: String,
        redirectURI: String,
        signedReq: String,
        errorMessage: String?
    ) -> String {
        let escapedName = escapeHTML(clientName)
        let hostText = URLComponents(string: redirectURI)?.host ?? redirectURI
        let escapedHost = escapeHTML(hostText)
        let escapedReq = escapeHTML(signedReq)
        let errorBlock: String
        if let errorMessage {
            errorBlock = "<div class=\"err\" role=\"alert\">\(escapeHTML(errorMessage))</div>"
        } else {
            errorBlock = ""
        }
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Authorize Resonant MCP</title>
        <style>
          :root { color-scheme: light dark; --bg:#fafafa; --card:#fff; --ink:#111; --muted:#666; --line:#e5e5e5; --btn:#111; --btn-ink:#fff; --err:#b91c1c; --err-bg:#fef2f2; }
          @media (prefers-color-scheme: dark) {
            :root { --bg:#0a0a0a; --card:#141414; --ink:#f5f5f5; --muted:#a1a1a1; --line:#262626; --btn:#f5f5f5; --btn-ink:#0a0a0a; --err:#f87171; --err-bg:#2a1215; }
          }
          * { box-sizing: border-box; }
          body { margin:0; min-height:100vh; display:grid; place-items:center; padding:20px; background:var(--bg); color:var(--ink); font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Inter,sans-serif; }
          .card { width:100%; max-width:410px; background:var(--card); border:1px solid var(--line); border-radius:14px; padding:24px; }
          h1 { margin:0 0 8px; font-size:18px; font-weight:600; letter-spacing:-0.01em; }
          p { margin:0 0 16px; color:var(--muted); font-size:13.5px; }
          strong { color:var(--ink); font-weight:600; }
          .err { margin:0 0 14px; padding:10px 12px; border-radius:8px; border:1px solid var(--err); background:var(--err-bg); color:var(--err); font-size:13px; }
          label { display:block; margin-bottom:6px; font-size:12.5px; font-weight:500; color:var(--ink); }
          input[type=text] { width:100%; padding:10px 12px; border-radius:9px; border:1px solid var(--line); background:var(--bg); color:var(--ink); font:15px/1.4 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace; letter-spacing:0.08em; text-transform:uppercase; }
          input[type=text]:focus { outline:2px solid var(--ink); outline-offset:1px; }
          .row { display:flex; gap:10px; margin-top:16px; }
          button { flex:1; padding:10px 14px; border-radius:9px; border:1px solid var(--line); font:500 13.5px/1.2 inherit; cursor:pointer; }
          button.primary { background:var(--btn); color:var(--btn-ink); border-color:var(--btn); }
          button.ghost { background:transparent; color:var(--ink); }
          .meta { margin-top:14px; font-size:12px; color:var(--muted); }
        </style>
        </head>
        <body>
          <main class="card">
            <h1>Connect to Resonant</h1>
            <p><strong>\(escapedName)</strong> wants read &amp; search access to your Resonant workspace over MCP (callback: <code>\(escapedHost)</code>).</p>
            \(errorBlock)
            <form method="post" action="/oauth/mcp/authorize">
              <input type="hidden" name="auth_req" value="\(escapedReq)" />
              <label for="pairing_code">Pairing code (from Resonant desktop)</label>
              <input id="pairing_code" name="pairing_code" type="text" placeholder="XXXX-XXXX" autocomplete="one-time-code" required autofocus />
              <div class="row">
                <button class="ghost" type="submit" name="decision" value="deny" formnovalidate>Deny</button>
                <button class="primary" type="submit" name="decision" value="approve">Authorize</button>
              </div>
            </form>
            <p class="meta">Scope: workspace search &amp; tools only. Revoke anytime in Resonant.</p>
          </main>
        </body>
        </html>
        """
    }
}
