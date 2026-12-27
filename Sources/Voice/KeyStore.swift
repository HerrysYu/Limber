import Foundation
import LocalAuthentication
import Security

protocol KeychainAccess: Sendable {
    func contains() throws -> Bool
    func read() throws -> String
    func save(_ key: String) throws
}

public enum KeyStore {
    private static let adapter = KeyStoreAdapter(storage: SystemKeychainAccess())

    public static var hasKey: Bool {
        adapter.hasKey
    }

    public static func read() throws -> String {
        try adapter.read()
    }

    public static func save(_ key: String) throws {
        try adapter.save(key)
    }

    public static func check(_ key: String) async -> String? {
        await OpenAIService().check(key)
    }
}

struct KeyStoreAdapter: Sendable {
    private let storage: any KeychainAccess

    init(storage: any KeychainAccess) {
        self.storage = storage
    }

    var hasKey: Bool { (try? storage.contains()) ?? false }
    func read() throws -> String { try storage.read() }
    func save(_ key: String) throws { try storage.save(key) }
}

private struct SystemKeychainAccess: KeychainAccess {
    private let service = "limber.openai"
    private let account = "openai"

    func contains() throws -> Bool {
        var query = baseQuery
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = false
        query[kSecReturnAttributes as String] = false
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound { return false }
        throw LineError.key
    }

    func read() throws -> String {
        var query = baseQuery
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else {
            throw LineError.key
        }
        return key
    }

    func save(_ key: String) throws {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw LineError.key }
        let data = Data(clean.utf8)
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw LineError.key }
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw LineError.key }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
