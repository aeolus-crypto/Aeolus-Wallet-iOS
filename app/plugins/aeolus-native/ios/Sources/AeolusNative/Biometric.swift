import Foundation
import LocalAuthentication
import Security

enum Biometric {
    private static let tag = Data("com.aeolus.wallet.biometric".utf8)
    private static let flags = Keychain(service: "com.aeolus.wallet.biometric")

    static var available: Bool {
        var e: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e)
    }

    static var enabled: Bool { flags.getString("enabled") == "1" }

    static func setEnabled(_ on: Bool) {
        if on {
            deleteKey()
            _ = try? createKey()
            flags.set("enabled", string: "1")
        } else {
            deleteKey()
            flags.set("enabled", string: "0")
        }
    }

    static func reset() {
        deleteKey()
        flags.clear()
    }

    private static func createKey() throws -> SecKey {
        var err: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                           [.privateKeyUsage, .biometryCurrentSet], &err) else {
            throw err!.takeRetainedValue() as Error
        }
        var attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
                kSecAttrAccessControl as String: access
            ] as [String: Any]
        ]
        #if !targetEnvironment(simulator)
        attrs[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
        #endif
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &err) else {
            throw err!.takeRetainedValue() as Error
        }
        return key
    }

    private static func deleteKey() {
        let q: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag]
        SecItemDelete(q as CFDictionary)
    }

    enum Outcome { case ok, failed, cancelled, invalidated }

    static var name: String? {
        let c = LAContext()
        var e: NSError?
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e)
        switch c.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return nil
        }
    }

    /// "Use PIN" or Cancel was tapped, as opposed to a face or finger that did not match.
    private static func usePin(_ e: CFError?) -> Bool {
        guard let e else { return false }
        let n = e as Error as NSError
        switch n.domain {
        case LAError.errorDomain: return n.code == LAError.Code.userCancel.rawValue || n.code == LAError.Code.userFallback.rawValue
        case NSOSStatusErrorDomain: return n.code == Int(errSecUserCanceled)
        default: return false
        }
    }

    static func prompt(reason: String = "Unlock Aeolus", _ done: @escaping (Outcome) -> Void) {
        let finish: (Outcome) -> Void = { o in DispatchQueue.main.async { done(o) } }
        guard enabled, available else { finish(.failed); return }
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "Use PIN"
        ctx.localizedCancelTitle = "Use PIN"
        DispatchQueue.global(qos: .userInitiated).async {
            let q: [String: Any] = [
                kSecClass as String: kSecClassKey,
                kSecAttrApplicationTag as String: tag,
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecReturnRef as String: true,
                kSecUseAuthenticationContext as String: ctx,
                kSecUseOperationPrompt as String: reason
            ]
            var ref: CFTypeRef?
            let st = SecItemCopyMatching(q as CFDictionary, &ref)
            if st == errSecItemNotFound {
                flags.set("enabled", string: "0")
                finish(.invalidated)
                return
            }
            if st == errSecUserCanceled { finish(.cancelled); return }
            guard st == errSecSuccess, let r = ref, CFGetTypeID(r) == SecKeyGetTypeID() else { finish(.failed); return }
            let key = r as! SecKey
            var challenge = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, challenge.count, &challenge)
            let msg = Data(challenge) as CFData
            var err: Unmanaged<CFError>?
            // This call shows the Face ID prompt.
            guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, msg, &err) else {
                finish(usePin(err?.takeRetainedValue()) ? .cancelled : .failed)
                return
            }
            guard let pub = SecKeyCopyPublicKey(key),
                  SecKeyVerifySignature(pub, .ecdsaSignatureMessageX962SHA256, msg, sig, &err) else {
                finish(.failed)
                return
            }
            finish(.ok)
        }
    }
}
