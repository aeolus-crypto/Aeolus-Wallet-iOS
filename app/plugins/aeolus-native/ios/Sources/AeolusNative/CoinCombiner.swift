import Foundation

protocol JoinEngine: AnyObject {
    func coins() throws -> [[String: Any]]
    func freeze(_ keyImage: String, _ on: Bool) throws
    func abandon(_ txid: String) throws
    func prepareJoin(asset: String, amount: UInt64?) throws -> ZephyrEngine.Prepared
    func discard(_ id: String)
}

extension ZephyrEngine: JoinEngine {}

final class CoinCombiner {
    struct TooFew: LocalizedError {
        let asset: String
        var errorDescription: String? {
            "Too few \(asset) coins on the network to mix yours with right now. Your coins are safe, try again later"
        }
    }

    private static let maxCoins = 144, batch = 120
    private static let frozenKey = "aeolus.combine.frozen"

    let engine: JoinEngine
    let asset: String
    let id = String(UInt64(Date().timeIntervalSince1970 * 1000), radix: 16)
    private let prefs: UserDefaults
    private var size = CoinCombiner.batch, lastTries = 3
    private var resized = false
    private var limit: UInt64?
    private var feePerCoin: UInt64?, firstFee: UInt64 = 0

    private(set) var current: ZephyrEngine.Prepared?
    private(set) var coins = 0, batches = 0
    private(set) var sent = 0, joined = 0
    private(set) var fees: UInt64 = 0
    private(set) var hashes: [String] = [], refusals: [String] = []
    var refusal: String?
    var failures = 0
    var failingSince = Date.distantPast
    var running = false

    init(engine: JoinEngine, asset: String, prefs: UserDefaults = .standard) {
        self.engine = engine
        self.asset = asset
        self.prefs = prefs
    }

    @discardableResult
    func next() throws -> Bool {
        while true {
            do { return try build() }
            catch let e as Engine.Failure where size > 12 && e.message.contains("too big") { size /= 2 }
        }
    }

    private func build() throws -> Bool {
        current = nil
        let all = try engine.coins().filter(usable)
        if coins == 0 { limit = try Self.limit(for: all) }
        var small: [UInt64] = [], big: [String] = []
        for c in all {
            let a = try Engine.atoms(c["amount"])
            if let limit, a >= limit {
                guard let k = c["key_image"] as? String else { throw Engine.Failure(message: "Unexpected answer from the wallet engine") }
                big.append(k)
            } else { small.append(a) }
        }
        if small.count < (sent == 0 || size < Self.batch ? 2 : 10) { return false }
        small.sort()
        if coins == 0 {
            coins = small.count
            batches = coins <= Self.maxCoins ? 1 : (coins + size - 1) / size
        }
        if resized { batches = sent + (small.count + size - 1) / size }
        resized = false
        var amount: UInt64?
        if small.count > (size == Self.batch ? Self.maxCoins : size) {
            let s = small.suffix(size).reduce(0, +)
            let rest = s - small[small.count - 1]
            amount = s - min(s / 100, rest / 2)
        }
        let p = try withFrozen(big) { try engine.prepareJoin(asset: asset, amount: amount) }
        let each = p.fee / UInt64(max(1, p.inputs))
        if feePerCoin == nil { feePerCoin = each; firstFee = p.fee }
        if each > (feePerCoin ?? each) * 3 && p.fee > firstFee {
            engine.discard(p.id)
            throw Engine.Failure(message: "The network fee went up a lot, so combining stopped")
        }
        if p.inputs < 2 {
            engine.discard(p.id)
            return false
        }
        current = p
        return true
    }

    private func withFrozen<T>(_ keys: [String], _ work: () throws -> T) throws -> T {
        if keys.isEmpty { return try work() }
        prefs.set(true, forKey: Self.frozenKey)
        defer {
            var left = false
            for k in keys { do { try engine.freeze(k, false) } catch { left = true } }
            if !left { prefs.set(false, forKey: Self.frozenKey) }
        }
        for k in keys { try engine.freeze(k, true) }
        return try work()
    }

    func relayed(_ txs: [String]) {
        guard let p = current else { return }
        hashes += txs
        joined += p.inputs
        fees += p.fee
        sent += 1
        failures = 0
        current = nil
    }

    func refused(_ why: String) throws -> Bool {
        guard let p = current, p.count == 1, why.contains("anity check failed"),
              let id = why.range(of: "\\b[0-9a-f]{64}\\b", options: .regularExpression) else { return false }
        let txid = String(why[id])
        try engine.abandon(txid)
        refusals.append(txid)
        refusal = nil
        let used = min(size, p.inputs)
        current = nil
        if used <= 2 {
            lastTries -= 1
            if lastTries == 0 { throw TooFew(asset: asset) }
        }
        size = max(2, used / 2)
        resized = true
        return true
    }

    func drop() {
        if let p = current { engine.discard(p.id) }
        current = nil
    }

    func forget() { current = nil }

    private func usable(_ c: [String: Any]) -> Bool {
        c["asset_type"] as? String == asset && c["spent"] as? Bool == false && c["unlocked"] as? Bool == true
            && ((c["subaddr_index"] as? [String: Any])?["major"] as? NSNumber)?.intValue == 0
    }

    private static func limit(for all: [[String: Any]]) throws -> UInt64? {
        if all.count <= maxCoins { return nil }
        let a = try all.map { try Engine.atoms($0["amount"]) }.sorted()
        return max(a.prefix(batch).reduce(0, +) / 20, a[batch - 1] + 1)
    }

    static func thawLeftovers(_ engine: JoinEngine, prefs: UserDefaults = .standard) throws {
        guard prefs.bool(forKey: frozenKey) else { return }
        for c in try engine.coins() where c["frozen"] as? Bool == true {
            if let k = c["key_image"] as? String { try engine.freeze(k, false) }
        }
        prefs.set(false, forKey: frozenKey)
    }
}
