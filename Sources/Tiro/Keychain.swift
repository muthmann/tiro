import Foundation
import Security

/// API-Keys im Schlüsselbund (generisches Passwort, ein Eintrag pro Anbieter).
///
/// Dienst: die Bundle-ID der App (`dev.uthmann.tiro`); die nackte Debug-Binary (ohne Bundle)
/// nutzt „Tiro-dev“ und kommt so nicht an die Einträge der installierten App.
/// `TIRO_KEYCHAIN_SERVICE` überschreibt den Dienst (Tests).
enum Keychain {
    static var service: String {
        if let s = ProcessInfo.processInfo.environment["TIRO_KEYCHAIN_SERVICE"], !s.isEmpty { return s }
        return Bundle.main.bundleIdentifier ?? "Tiro-dev"
    }

    private static func query(_ account: String, service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// Gespeicherter Wert, nil = kein Eintrag (oder nicht lesbar).
    static func read(_ account: String, service: String = Keychain.service) -> String? {
        var q = query(account, service: service)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                Log.warning(.app, "Schlüsselbund: \(account) nicht lesbar (OSStatus \(status))")
            }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Speichert `value`; leer = Eintrag löschen. true = erfolgreich.
    @discardableResult
    static func write(_ value: String, account: String, service: String = Keychain.service) -> Bool {
        guard !value.isEmpty else { return delete(account, service: service) }
        let data = Data(value.utf8)
        let q = query(account, service: service)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "Tiro – \(account)"
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(add as CFDictionary, nil)
        }
        if status != errSecSuccess {
            Log.error(.app, "Schlüsselbund: \(account) nicht speicherbar (OSStatus \(status))")
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func delete(_ account: String, service: String = Keychain.service) -> Bool {
        let status = SecItemDelete(query(account, service: service) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
