import Foundation
import Security

final class WalletStore {
    static let keychain = Keychain(service: "com.aeolus.wallet.vault")
    private let lock = NSLock()

    let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var d = base.appendingPathComponent("zephyr", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? d.setResourceValues(rv)
        return d
    }()

    var file: URL { dir.appendingPathComponent("wallet.zph") }
    var hasWallet: Bool { FileManager.default.fileExists(atPath: file.path) }

    static func delete(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: file.path + ".lock"))
    }

    func vaultPassword() throws -> String {
        lock.lock(); defer { lock.unlock() }
        // Unreadable is not the same as missing: a new password would make the wallet file useless.
        if let d = try Self.keychain.read("wallet_password"), !d.isEmpty { return String(decoding: d, as: UTF8.self) }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw Engine.Failure(message: "no randomness")
        }
        let pw = Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "")
        guard Self.keychain.set("wallet_password", string: pw) else { throw Engine.Failure(message: "keychain write failed") }
        return pw
    }

    /// keys.bin and cache.bin are the 1.x wallet. This engine can't read them; they stay until the wallet is deleted.
    func wipeFiles() {
        Self.delete(file)
        for n in ["keys.bin", "cache.bin"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(n)) }
    }
}
