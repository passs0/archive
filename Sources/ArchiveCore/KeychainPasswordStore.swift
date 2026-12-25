import Foundation
import Security

public struct SavedArchivePassword: Identifiable, Sendable, Hashable {
    public var id: String { account }
    public let account: String
    public let archiveName: String
    public let modificationDate: Date?

    public init(account: String, archiveName: String, modificationDate: Date?) {
        self.account = account
        self.archiveName = archiveName
        self.modificationDate = modificationDate
    }
}

/// Native macOS Keychain store for encrypted archive passwords.
public enum KeychainPasswordStore {
    public static let defaultService = "com.archive.macos.passwords"

    @discardableResult
    public static func savePassword(
        _ password: String,
        for archiveURL: URL,
        service: String = defaultService
    ) -> Bool {
        guard !password.isEmpty, let passwordData = password.data(using: .utf8) else {
            return false
        }

        let account = archiveURL.standardizedFileURL.path
        let label = archiveURL.lastPathComponent

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: passwordData,
            kSecAttrLabel as String: label
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = passwordData
            addQuery[kSecAttrLabel as String] = label
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }

        return false
    }

    /// Looks up a saved password by exact path first, then falls back to matching archive filename.
    public static func password(
        for archiveURL: URL,
        service: String = defaultService
    ) -> String? {
        let exactAccount = archiveURL.standardizedFileURL.path
        if let exact = fetchPassword(account: exactAccount, service: service) {
            return exact
        }

        let label = archiveURL.lastPathComponent
        let labelQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrLabel as String: label,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        if SecItemCopyMatching(labelQuery as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let decoded = String(data: data, encoding: .utf8),
           !decoded.isEmpty {
            return decoded
        }

        return nil
    }

    private static func fetchPassword(account: String, service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let decoded = String(data: data, encoding: .utf8),
              !decoded.isEmpty else {
            return nil
        }
        return decoded
    }

    public static func listSavedEntries(service: String = defaultService) -> [SavedArchivePassword] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            return []
        }

        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String else { return nil }
            let label = (item[kSecAttrLabel as String] as? String)
                ?? URL(fileURLWithPath: account).lastPathComponent
            let modDate = item[kSecAttrModificationDate as String] as? Date
            return SavedArchivePassword(account: account, archiveName: label, modificationDate: modDate)
        }
        .sorted { ($0.modificationDate ?? .distantPast) > ($1.modificationDate ?? .distantPast) }
    }

    @discardableResult
    public static func deletePassword(
        forAccount account: String,
        service: String = defaultService
    ) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    @discardableResult
    public static func clearAll(service: String = defaultService) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
