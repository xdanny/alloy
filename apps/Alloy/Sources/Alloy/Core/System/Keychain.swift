import Foundation
import Security

/// oMLX API key storage in the login Keychain (generic password). Never written to UserDefaults.
nonisolated enum Keychain {
    static let service = "day.quotie.Alloy"
    private static let legacyService = "day.quotie.CodexMLXStudio"
    static let account = "omlx-api-key"

    static func read() -> String? {
        for svc in [service, legacyService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data {
                let s = String(decoding: data, as: UTF8.self)
                if !s.isEmpty { return s }
            }
        }
        return nil
    }

    @discardableResult
    static func write(_ value: String?) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = "Alloy · oMLX API key"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
