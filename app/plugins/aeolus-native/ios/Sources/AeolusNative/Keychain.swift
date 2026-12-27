import Foundation
import Security

struct Keychain {
    let service: String
    var accessible: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

    func get(_ account: String) -> Data? { try? read(account) }

    /// nil = there is no such item. Throws when it can't be read, e.g. while the phone is locked.
    func read(_ account: String) throws -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { return nil }
        guard st == errSecSuccess, let d = out as? Data else { throw Engine.Failure(message: "keychain read failed") }
        return d
    }

    func getString(_ account: String) -> String? {
        get(account).map { String(decoding: $0, as: UTF8.self) }
    }

    @discardableResult
    func set(_ account: String, _ data: Data) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible
        ]
        var st = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if st == errSecItemNotFound {
            var add = base
            attrs.forEach { add[$0.key] = $0.value }
            st = SecItemAdd(add as CFDictionary, nil)
        }
        return st == errSecSuccess
    }

    @discardableResult
    func set(_ account: String, string: String) -> Bool { set(account, Data(string.utf8)) }

    @discardableResult
    func remove(_ account: String) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let st = SecItemDelete(q as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }

    @discardableResult
    func clear() -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        let st = SecItemDelete(q as CFDictionary)
        return st == errSecSuccess || st == errSecItemNotFound
    }
}
