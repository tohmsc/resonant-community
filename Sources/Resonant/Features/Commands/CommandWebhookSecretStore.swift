import Foundation

/// Write-only Keychain storage for per-destination Command Mode webhook secrets
/// and custom credential headers. Secrets are never stored in `UserDefaults` or
/// returned over the WebUI bridge.
enum CommandWebhookSecretStore {
    static func keychainKey(for id: String) -> String {
        "commandWebhookSecret_\(id)"
    }

    static func headersKeychainKey(for id: String) -> String {
        "commandWebhookHeaders_\(id)"
    }

    @discardableResult
    static func save(secret: String, for id: String) -> Bool {
        guard CommandWebhookDestination.isValidID(id) else { return false }
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delete(for: id)
        }
        return KeychainHelper.save(key: keychainKey(for: id), value: trimmed)
    }

    static func read(for id: String) -> String? {
        guard CommandWebhookDestination.isValidID(id) else { return nil }
        guard let raw = KeychainHelper.read(key: keychainKey(for: id)) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    static func delete(for id: String) -> Bool {
        guard CommandWebhookDestination.isValidID(id) else { return false }
        return KeychainHelper.delete(key: keychainKey(for: id))
    }

    static func hasSecret(for id: String) -> Bool {
        read(for: id) != nil
    }

    static func maskedHint(for id: String) -> String? {
        guard let secret = read(for: id) else { return nil }
        return AIEngineResolver.maskAPIKey(secret)
    }

    @discardableResult
    static func saveExtraHeaders(_ headers: [String: String], for id: String) -> Bool {
        guard CommandWebhookDestination.isValidID(id) else { return false }
        if headers.isEmpty {
            return deleteExtraHeaders(for: id)
        }
        guard let data = try? JSONEncoder().encode(headers),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return KeychainHelper.save(key: headersKeychainKey(for: id), value: json)
    }

    static func readExtraHeaders(for id: String) -> [String: String] {
        guard CommandWebhookDestination.isValidID(id) else { return [:] }
        guard let raw = KeychainHelper.read(key: headersKeychainKey(for: id)),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    @discardableResult
    static func deleteExtraHeaders(for id: String) -> Bool {
        guard CommandWebhookDestination.isValidID(id) else { return false }
        return KeychainHelper.delete(key: headersKeychainKey(for: id))
    }
}
