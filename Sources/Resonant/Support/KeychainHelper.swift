import Foundation
import os
import Security

struct KeychainAuthSession: Codable, Equatable {
    var authToken: String?
    var cloudAuthToken: String?
    var refreshToken: String?

    var isEmpty: Bool {
        authToken == nil && cloudAuthToken == nil && refreshToken == nil
    }
}

enum KeychainHelper {

    enum ReadResult: Equatable, Sendable {
        case found(String)
        case notFound
        case error(OSStatus)
    }

    private enum DataReadResult {
        case found(Data)
        case notFound
        case error(OSStatus)
    }

    private static let authSessionKey = "authSession"
    private static let readCache = OSAllocatedUnfairLock<[String: Data?]>(initialState: [:])

    private static var service: String {
        AppRuntime.keychainServiceName
    }

    private static var isRunningUnderTests: Bool {
        let info = ProcessInfo.processInfo
        return info.environment["XCTestConfigurationFilePath"] != nil
            || info.environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
            || info.processName == "swiftpm-testing-helper"
    }

    private static func cacheKey(for key: String) -> String {
        "\(service)|\(key)"
    }

    @discardableResult
    static func save(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return save(key: key, data: data)
    }

    @discardableResult
    static func saveAuthSession(_ session: KeychainAuthSession?) -> Bool {
        guard let session else {
            return delete(key: authSessionKey)
        }

        guard !session.isEmpty,
              let data = try? JSONEncoder().encode(session) else {
            return false
        }

        return save(key: authSessionKey, data: data)
    }

    private static func save(key: String, data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]

        let cacheEntryKey = cacheKey(for: key)
        if isRunningUnderTests {
            readCache.withLock { $0[cacheEntryKey] = data }
            return true
        }
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            readCache.withLock { $0[cacheEntryKey] = data }
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }

        var add = query
        add[kSecValueData as String] = data
        let added = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        if added {
            readCache.withLock { $0[cacheEntryKey] = data }
        }
        return added
    }

    static func read(key: String) -> String? {
        guard case .found(let value) = readResult(key: key) else { return nil }
        return value
    }

    static func readResult(key: String) -> ReadResult {
        switch readDataResult(key: key) {
        case .found(let data):
            guard let value = String(data: data, encoding: .utf8) else {
                return .error(errSecDecode)
            }
            return .found(value)
        case .notFound:
            return .notFound
        case .error(let status):
            return .error(status)
        }
    }

    static func readAuthSession() -> KeychainAuthSession? {
        guard case .found(let data) = readDataResult(key: authSessionKey) else { return nil }
        return try? JSONDecoder().decode(KeychainAuthSession.self, from: data)
    }

    private static func readDataResult(key: String) -> DataReadResult {
        let cacheEntryKey = cacheKey(for: key)
        if let cached = readCache.withLock({ $0[cacheEntryKey] }) {
            return cached.map(DataReadResult.found) ?? .notFound
        }
        if isRunningUnderTests {
            return .notFound
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            readCache.withLock { $0[cacheEntryKey] = data }
            return .found(data)
        }
        if status == errSecItemNotFound {
            // Only cache confirmed absence; transient failures (e.g. locked Keychain) must retry.
            readCache.withLock { $0[cacheEntryKey] = .some(nil) }
            return .notFound
        }
        return .error(status == errSecSuccess ? errSecDecode : status)
    }

    @discardableResult
    static func delete(key: String) -> Bool {
        let cacheEntryKey = cacheKey(for: key)
        if isRunningUnderTests {
            readCache.withLock { $0[cacheEntryKey] = .some(nil) }
            return true
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]

        let status = SecItemDelete(query as CFDictionary)
        let succeeded = status == errSecSuccess || status == errSecItemNotFound
        readCache.withLock {
            if succeeded {
                $0[cacheEntryKey] = .some(nil)
            } else {
                $0.removeValue(forKey: cacheEntryKey)
            }
        }
        return succeeded
    }
}
