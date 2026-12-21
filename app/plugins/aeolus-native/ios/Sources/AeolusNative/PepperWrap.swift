import Foundation
import Security

// Stored as "sew1:" + base64(ECIES ciphertext). A wrapped value that cannot be opened is an error, never "absent".
enum PepperWrap {
    static let prefix = "sew1:"
    private static let alg = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM
    private static let lock = NSLock()

    enum Scope: String {
        case web = "com.aeolus.wallet.pepperwrap.web"
        case native = "com.aeolus.wallet.pepperwrap.native"
        var tag: Data { Data(rawValue.utf8) }
    }

    static func wrap(_ plain: String, _ scope: Scope) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let key = privateKey(scope, create: true), let pub = SecKeyCopyPublicKey(key),
              SecKeyIsAlgorithmSupported(pub, .encrypt, alg) else { return nil }
        var err: Unmanaged<CFError>?
        guard let ct = SecKeyCreateEncryptedData(pub, alg, Data(plain.utf8) as CFData, &err) as Data? else { return nil }
        return prefix + ct.base64EncodedString()
    }

    static func unwrap(_ stored: String, _ scope: Scope) -> String? {
        guard stored.hasPrefix(prefix) else { return stored }
        lock.lock(); defer { lock.unlock() }
        guard let ct = Data(base64Encoded: String(stored.dropFirst(prefix.count))),
              let key = privateKey(scope, create: false) else { return nil }
        var err: Unmanaged<CFError>?
        guard let pt = SecKeyCreateDecryptedData(key, alg, ct as CFData, &err) as Data? else { return nil }
        return String(data: pt, encoding: .utf8)
    }

    static func isWrapped(_ stored: String) -> Bool { stored.hasPrefix(prefix) }

    static func reset(_ scope: Scope) {
        lock.lock(); defer { lock.unlock() }
        let q: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: scope.tag]
        SecItemDelete(q as CFDictionary)
    }

    private static func privateKey(_ scope: Scope, create: Bool) -> SecKey? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: scope.tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true
        ]
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let o = out {
            return (o as! SecKey)
        }
        guard create else { return nil }
        #if targetEnvironment(simulator)
        return nil
        #else
        var err: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           [.privateKeyUsage], &err) else { return nil }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: scope.tag,
                kSecAttrAccessControl as String: access
            ] as [String: Any]
        ]
        return SecKeyCreateRandomKey(attrs as CFDictionary, &err)
        #endif
    }
}
