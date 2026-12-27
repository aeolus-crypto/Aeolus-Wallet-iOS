import Foundation
import Capacitor

@objc(SecureStoragePlugin)
public class SecureStoragePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "SecureStoragePlugin"
    public let jsName = "SecureStorage"
    public let pluginMethods: [CAPPluginMethod] = ["getItem", "setItem", "removeItem", "clear"]
        .map { CAPPluginMethod(name: $0, returnType: CAPPluginReturnPromise) }

    static let keychain = Keychain(service: "com.aeolus.wallet.web")
    private static let maxValueLen = 64 * 1024
    private static let wrapped: Set<String> = ["zw_kdf_pepper"]

    override public func load() { InstallGuard.run() }

    private func key(_ call: CAPPluginCall) -> String? {
        guard let k = call.getString("key"), (1...64).contains(k.count),
              k.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else {
            call.reject("Invalid key")
            return nil
        }
        return k
    }

    @objc func getItem(_ call: CAPPluginCall) {
        guard let k = key(call) else { return }
        let data: Data?
        do { data = try Self.keychain.read(k) } catch { call.reject("Secure storage read failed"); return }
        guard let stored = data.map({ String(decoding: $0, as: UTF8.self) }) else { call.resolve(); return }
        guard Self.wrapped.contains(k) else { call.resolve(["value": stored]); return }
        guard let v = PepperWrap.unwrap(stored, .web) else {
            call.reject("Secure storage read failed")
            return
        }
        if !PepperWrap.isWrapped(stored), let w = PepperWrap.wrap(v, .web) {
            Self.keychain.set(k, string: w)
        }
        call.resolve(["value": v])
    }

    @objc func setItem(_ call: CAPPluginCall) {
        guard let k = key(call) else { return }
        guard let v = call.getString("value"), v.count <= Self.maxValueLen else {
            call.reject("Invalid value")
            return
        }
        let stored = Self.wrapped.contains(k) ? (PepperWrap.wrap(v, .web) ?? v) : v
        Self.keychain.set(k, string: stored) ? call.resolve() : call.reject("Secure storage write failed")
    }

    @objc func removeItem(_ call: CAPPluginCall) {
        guard let k = key(call) else { return }
        Self.keychain.remove(k) ? call.resolve() : call.reject("Secure storage remove failed")
    }

    @objc func clear(_ call: CAPPluginCall) {
        let ok = Self.keychain.clear()
        PepperWrap.reset(.web)
        ok ? call.resolve() : call.reject("Secure storage clear failed")
    }
}
