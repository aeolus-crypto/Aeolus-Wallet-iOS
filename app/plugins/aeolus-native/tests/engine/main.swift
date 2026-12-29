import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok   " : "FAIL ") + what)
    if !ok { failures += 1 }
}
func code(_ f: () throws -> Void) -> Int {
    do { try f(); return 0 } catch { return (error as? Engine.Failure)?.code ?? -1 }
}

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let a = dir.appendingPathComponent("a.zph"), b = dir.appendingPathComponent("b.zph"), v = dir.appendingPathComponent("v.zph")
let tip = "ZEPHYR3E2UhHa4tqXWs3DBHpRbQBDrX8p4eK6F3R4iozWH4zBJeG2LicLtejgizbMW3tMvemM3X6iFTnsE61mSFrFnttJDVM5uR5D"

check(Engine.version == "0.9.5", "engine version \(Engine.version)")
check(try Engine.validAddress(tip), "a real address is valid")
check(try !Engine.validAddress(String(tip.dropLast()) + "E"), "a changed address is not")

let w = try ZephyrEngine()
var t = Date()
let seed = try w.create(a, password: "one")
print("     create took \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
let address = w.address, view = try w.viewKey()
check(seed.split(separator: " ").count == 25, "25 seed words")
check(try w.mnemonic() == seed, "seed export")
check(view.count == 64, "view key")
let bal = try w.balances()
check((bal["total"] as? [String: Any])?["ZPH"] as? String == "0", "balances")
check(try w.history().isEmpty, "empty history")
check(try w.coins().isEmpty, "coin list")
check(code { try w.freeze(String(repeating: "0", count: 64), false) } != 0, "an unknown coin can't be thawed")
try w.ensureSubaddresses(3)
let sub = try w.createSubaddress("shop")
check((sub["minor"] as? NSNumber)?.intValue == 3 && (sub["address"] as? String)?.hasPrefix("ZEPHs") == true, "subaddress 3")
check(code { _ = try w.prepareSweep(asset: "ZPH", to: address, account: 0, subaddresses: []) } != 0, "nothing to combine is refused")
check(code { _ = try w.relay("nope") } != 0, "relay of an unknown send is refused")
check(code { let x = try ZephyrEngine(); defer { x.close() }; try x.open(a, password: "one") } == Engine.storage, "an open wallet is locked")
w.close()
check(code { let x = try ZephyrEngine(); defer { x.close() }; try x.open(a, password: "two") } == Engine.decryption, "wrong password")
check(code { let x = try ZephyrEngine(); defer { x.close() }; try x.open(b, password: "one") } == Engine.notFound, "missing file")

let r = try ZephyrEngine()
t = Date()
try r.open(a, password: "one")
print("     open took \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
check(r.address == address, "reopened")
r.close()
let s = try ZephyrEngine()
try s.restore(b, password: "x", mnemonic: seed, from: 650_000)
check(s.address == address && s.restoreHeight == 650_000, "restored from the seed")
s.close()

func record(_ kind: String, height: Any = 900_000, fee: String = "0", conversion: Any = NSNull()) -> [String: Any] {
    ZephyrEngine.record(["kind": kind, "txid": "ab", "asset": "ZSD", "amount": "5", "height": height, "fee": fee,
                         "timestamp": 1, "confirmations": 12, "conversion": conversion, "recipients": [Any](), "locked": false])
}
check(record("incoming")["out"] == nil && record("mined")["out"] == nil, "incoming record")
check(record("outgoing", fee: "1")["out"] != nil, "outgoing record")
let c = record("conversion", height: NSNull(), fee: "1", conversion: ["to_asset": "ZPH", "amount_out": "80"])
check(((c["in"] as? [[String: Any]])?.first?["asset"] as? String) == "ZPH" && c["inPool"] as? Bool == true, "pending swap record")
check(record("failed", fee: "1")["failed"] as? Bool == true, "failed record")

final class FakeCoins: JoinEngine {
    var list: [(k: String, a: UInt64, spent: Bool, frozen: Bool)] = []
    var picked: [String: [Int]] = [:], n = 0, failThaw = false, tooBig = 145
    var takes = Int.max, freezes = 0, reserved: [String: [Int]] = [:]
    func coins() throws -> [[String: Any]] {
        list.map { ["key_image": $0.k, "amount": String($0.a), "asset_type": "ZPH", "spent": $0.spent, "unlocked": true,
                    "frozen": $0.frozen, "subaddr_index": ["major": 0, "minor": 0]] }
    }
    func freeze(_ k: String, _ on: Bool) throws {
        if failThaw && !on { throw Engine.Failure(message: "locked", code: Engine.storage) }
        freezes += 1
        for i in list.indices where list[i].k == k { list[i].frozen = on }
    }
    func prepareJoin(asset: String, amount: UInt64?) throws -> ZephyrEngine.Prepared {
        let free = list.indices.filter { !list[$0].spent && !list[$0].frozen }.sorted { list[$0].a > list[$1].a }
        var use: [Int] = [], sum: UInt64 = 0
        if let amount {
            if let one = free.last(where: { list[$0].a > amount }) { use = [one] }
            else { for i in free { if sum > amount { break }; use.append(i); sum += list[i].a } }
        } else { use = free }
        if use.count >= tooBig { throw Engine.Failure(message: "transaction would be too big", code: 12) }
        n += 1
        picked["p\(n)"] = use
        return ZephyrEngine.Prepared(id: "p\(n)", amount: 1, fee: UInt64(use.count) * 13_800_000, count: 1, inputs: use.count)
    }
    func discard(_ id: String) { picked[id] = nil }
    func relay(_ id: String) throws -> [String] {
        let use = picked[id]!
        for i in use { list[i].spent = true }
        if use.count <= takes { return [id] }
        let hash = String(repeating: "a", count: 60) + String(1000 + n)
        reserved[hash] = use
        throw Engine.Failure(message: "Broadcast status uncertain: the relay of \(hash) is uncertain (Sanity check failed)", code: 16)
    }
    func abandon(_ txid: String) throws {
        if failThaw { throw Engine.Failure(message: "locked", code: Engine.storage) }
        guard let use = reserved.removeValue(forKey: txid) else { throw Engine.Failure(message: "unknown transaction", code: 8) }
        for i in use { list[i].spent = false }
    }
}
let prefs = UserDefaults(suiteName: "combine-test-\(UUID().uuidString)")!
func fakeWallet(_ small: Int) -> FakeCoins {
    let f = FakeCoins()
    for i in 0..<small { f.list.append((k: "s\(i)", a: 120_000_000_000 + UInt64(i * 7919 % 100) * 1_000_000_000, spent: false, frozen: false)) }
    return f
}
let josef = fakeWallet(5000)
for (i, a) in [500, 183, 14, 14, 3].enumerated() { josef.list.append((k: "b\(i)", a: UInt64(a) * 1_000_000_000_000, spent: false, frozen: false)) }
let run = CoinCombiner(engine: josef, asset: "ZPH", prefs: prefs)
var most = 0
while try run.next() { most = max(most, run.current!.inputs); run.relayed(try josef.relay(run.current!.id)); _ = run.leftMs() }
print("     \(run.coins) coins, estimated \(run.batches) batches, used \(run.sent), up to \(most) coins each")
check(run.coins == 5002 && run.joined == 5002 && run.sent == run.batches && most <= 121, "5,000 small coins combined in batches")
let left: [UInt64] = [500_000_000_000_000, 183_000_000_000_000, 14_000_000_000_000]
check(josef.list.filter { !$0.spent }.map { $0.a } == left && josef.list.allSatisfy { !$0.frozen },
      "the three biggest coins untouched and free")
check(josef.freezes == 6 * run.sent, "only three coins held back per batch")
check(run.parts.values.reduce(0, +) == run.joined && run.leftMs() == 0, "every batch counted, no time left")
let start = fakeWallet(1000), sc = CoinCombiner(engine: start, asset: "ZPH", prefs: prefs)
check(try sc.countSmall() == 1000, "small coins counted")
check(try sc.next() && sc.current!.inputs == 20 && sc.batches == 10, "a quick first batch of 20")
let silent = String(repeating: "b", count: 64)
sc.unanswered("Broadcast status uncertain: the relay of \(silent) is uncertain (timeout)")
check(sc.unsure == 1 && sc.lost == 20 && sc.handled == 20 && sc.joined == 0 && sc.parts[silent] == 20 && sc.current == nil, "a batch without an answer is counted apart")
_ = try sc.next()
sc.relayed(try start.relay(sc.current!.id))
check(sc.unsureInARow == 0 && sc.sent == 1 && sc.joined > 0, "and the run goes on")
check(!prefs.bool(forKey: "aeolus.combine.frozen"), "no leftover flag")
let few = CoinCombiner(engine: fakeWallet(30), asset: "ZPH", prefs: prefs)
check(try few.next() && few.batches == 1 && few.current!.inputs == 30, "few coins go in one transaction")
let one = CoinCombiner(engine: fakeWallet(1), asset: "ZPH", prefs: prefs)
check(try !one.next(), "a single coin is left alone")
let tight = fakeWallet(400)
tight.tooBig = 70
let half = CoinCombiner(engine: tight, asset: "ZPH", prefs: prefs)
_ = try half.next()
half.relayed(try tight.relay(half.current!.id))
check(try half.next() && half.current!.inputs < 70, "smaller batches when a transaction would be too big")
let cut = fakeWallet(300)
cut.list.append((k: "big", a: 500_000_000_000_000, spent: false, frozen: false))
cut.failThaw = true
_ = try CoinCombiner(engine: cut, asset: "ZPH", prefs: prefs).next()
check(cut.list.last!.frozen && prefs.bool(forKey: "aeolus.combine.frozen"), "a freeze that could not be undone is remembered")
cut.failThaw = false
try CoinCombiner.thawLeftovers(cut, prefs: prefs)
check(!cut.list.last!.frozen && !prefs.bool(forKey: "aeolus.combine.frozen"), "and undone later")

func play(_ f: FakeCoins) throws -> (run: CoinCombiner, sizes: [Int], tooFew: Bool) {
    let c = CoinCombiner(engine: f, asset: "ZPH", prefs: prefs)
    var sizes: [Int] = []
    while try c.next() {
        let p = c.current!
        do {
            c.relayed(try f.relay(p.id))
            sizes.append(p.inputs)
        } catch let e as Engine.Failure {
            do { if try !c.refused(e.message) { throw e } }
            catch is CoinCombiner.TooFew { return (c, sizes, true) }
        }
    }
    return (c, sizes, false)
}
func uneven(_ takes: Int) -> FakeCoins {
    let f = FakeCoins()
    f.takes = takes
    for (i, a) in [7198, 6307, 1000, 208, 20, 9.6, 3.1, 3.2, 1.5, 1].enumerated() {
        f.list.append((k: "u\(i)", a: UInt64((a * 10).rounded()) * 100_000_000_000, spent: false, frozen: false))
    }
    return f
}
for (takes, want, tries) in [(5, [5, 5], 1), (2, [2, 2, 2, 2, 2], 2)] {
    let f = uneven(takes), x = try play(f)
    check(!x.tooFew && x.sizes == want && x.run.refusals.count == tries && x.run.joined == want.reduce(0, +) && x.run.batches == x.run.sent,
          "node takes \(takes) coins: batches \(x.sizes), \(x.run.refusals.count) refused")
    check(f.reserved.isEmpty && f.list.filter { !$0.spent }.count == 10 - x.run.joined, "no coin left reserved")
}
let never = uneven(0), nx = try play(never)
check(nx.tooFew && nx.sizes.isEmpty && nx.run.refusals.count == 5 && nx.run.current == nil, "node takes none: stops after three tries with two coins")
check(never.reserved.isEmpty && never.list.allSatisfy { !$0.spent }, "and every coin is free again")
let many = fakeWallet(300)
many.takes = 60
let mx = try play(many)
check(!mx.tooFew && mx.run.joined == 300 && mx.sizes.allSatisfy { $0 <= 60 } && mx.run.refusals.count == 1 && many.reserved.isEmpty,
      "300 coins, node takes 60: batches \(mx.sizes)")
let held = uneven(5), hc = CoinCombiner(engine: held, asset: "ZPH", prefs: prefs)
_ = try hc.next()
check(try !hc.refused("Broadcast status uncertain: timeout") && hc.current != nil, "another uncertain relay is not a refusal")
var refusal = ""
do { _ = try held.relay(hc.current!.id) } catch let e as Engine.Failure { refusal = e.message }
held.failThaw = true
check(code { _ = try hc.refused(refusal) } == Engine.storage && hc.current != nil && hc.refusals.isEmpty, "coins that can't be freed while the phone is locked")
held.failThaw = false
check(try hc.refused(refusal) && held.reserved.isEmpty && hc.refusals.count == 1, "are freed later")
func relayed(_ m: String, _ code: Int) -> Engine.Failure { ZephyrEngine.relayFailure(Engine.Failure(message: m, code: code)) }
check(relayed("transaction ab was relayed, but recording that failed: disk", Engine.storage).uncertain, "sent but not saved is uncertain")
check(relayed("Unexpected answer from the wallet engine", 0).uncertain, "an unreadable relay answer is uncertain")
check(relayed("timeout", 16).message == "Broadcast status uncertain: timeout", "uncertain relays say so")
check(!relayed("the daemon rejected it", 13).uncertain, "a refused relay is a plain failure")

let node = "https://node.lateo.dev:443"
do {
    print("node spot price: \(try Engine.signedSpot(node: node)) (oracle signature checked)")
    let p = try ZephyrEngine()
    defer { p.close() }
    try p.createViewOnly(v, password: "x", address: tip, viewKey: view, from: 1)
    print("FAIL a view key that does not belong to the address was accepted")
    failures += 1
} catch let e as Engine.Failure where e.code == Engine.daemon {
    print("SKIP node not reachable: \(e.message)")
} catch { print("ok   foreign view key refused: \(Engine.message(error))") }
do {
    let p = try ZephyrEngine()
    defer { p.close() }
    let from = UInt64(ProcessInfo.processInfo.environment["SYNC_FROM"] ?? "") ?? 936_000
    try p.createViewOnly(v, password: "x", address: address, viewKey: view, from: from)
    try p.setNode(node, socks: nil)
    t = Date()
    var n: Int64 = 0
    while Date().timeIntervalSince(t) < 60 {
        let x = try p.sync(maxBlocks: 999)
        n += (x["blocks_scanned"] as? NSNumber)?.int64Value ?? 0
        print("     synced \(x["synced_height"] ?? "?") of \(x["daemon_height"] ?? "?")")
        if x["done"] as? Bool == true { break }
    }
    let secs = Date().timeIntervalSince(t)
    print("live view-only sync: \(n) blocks in \(String(format: "%.1f", secs)) s")
    print("reserve info: \(try p.reserveInfo())")
} catch { print("SKIP live sync: \(Engine.message(error))") }

print(failures == 0 ? "ENGINE TEST PASSED" : "ENGINE TEST FAILED (\(failures))")
exit(failures == 0 ? 0 : 1)
