// KeychainVault.swift — Secure macOS Login Keychain storage (Security.framework, zero plaintext on disk).
import Foundation
import Security
import AppKit

enum KeychainVault {
    static let service = "com.yogafp.vault"
    static let unlockAccount = "MacLoginUnlock"

    static func hasUnlockSecret() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: unlockAccount,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }

    static func saveUnlockSecret(_ secret: String) -> Bool {
        save(label: unlockAccount, secret: secret)
    }

    static func loadUnlockSecret() -> String? {
        load(label: unlockAccount)
    }

    static func deleteUnlockSecret() -> Bool {
        delete(label: unlockAccount)
    }

    static func listLabels() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { return [] }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    static func save(label: String, secret: String) -> Bool {
        guard !label.isEmpty, let data = secret.data(using: .utf8) else { return false }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: label
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecAttrLabel as String] = "YogaFP: \(label)"
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func load(label: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: label,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(label: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: label
        ]
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }

    /// Copies a secret using concealed/transient pasteboard markers and wipes it after clearAfterSeconds.
    static func copyConcealed(_ secret: String, clearAfterSeconds: TimeInterval = 10) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.writeObjects([item])
        let expectedChange = pb.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + clearAfterSeconds) {
            if pb.changeCount == expectedChange {
                pb.clearContents()
            }
        }
    }
}
