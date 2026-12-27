import Foundation
import CZephyrWallet

enum Engine {
    static let decryption = 9, notFound = 8, storage = 10, daemon = 11
    private static let relayUncertain = 16, partiallyRelayed = 20

    /// `code` is the engine's error number; 0 = not from the engine.
    struct Failure: LocalizedError {
        let message: String
        var code = 0
        var errorDescription: String? { message }
        var uncertain: Bool { code == relayUncertain || code == partiallyRelayed }
    }

    static var version: String { String(cString: zephyr_wallet_version()) }

    static func message(_ e: Error) -> String {
        let m = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
        let t = m.isEmpty ? String(describing: type(of: e)) : m
        return t.count > 160 ? String(t.prefix(160)) + "…" : t
    }

    static func atoms(_ v: Any?) throws -> UInt64 {
        guard let s = (v as? String) ?? (v as? NSNumber)?.stringValue, let n = UInt64(s) else {
            throw Failure(message: "Unexpected amount from the wallet engine")
        }
        return n
    }

    static func validAddress(_ a: String) throws -> Bool {
        let e = try ZephyrEngine()
        defer { e.close() }
        let r = try e.object("validate_address", ["address": a])
        return (r["valid"] as? Bool ?? false) && r["nettype"] as? String == "mainnet"
    }

    /// Current ZPH price, checked by the engine against the oracle's signature.
    static func signedSpot(node: String) throws -> UInt64 {
        let e = try ZephyrEngine()
        defer { e.close() }
        let r = try e.object("tip_pricing", ["config": ["network": "mainnet", "wallet_path": "", "daemon_url": node,
                                                        "daemon_timeout_secs": 10]])
        guard r["oracle_verified"] as? Bool == true else {
            throw Failure(message: "The price is not signed by the oracle")
        }
        return try atoms(r["spot"])
    }
}

/// One wallet of the engine. Calls block and must not run on the main thread; `cancel` may come from any thread.
/// The engine keeps the wallet file up to date by itself.
final class ZephyrEngine: @unchecked Sendable {
    struct Prepared {
        let id: String
        var amount: UInt64 = 0, fee: UInt64 = 0
        var amountOut: UInt64?          // conversions only
        var count = 1
        var inputs = 0                  // coins spent; 0 = not reported
    }

    private let handle: UInt64
    private var nodeKey: String?
    private(set) var address = ""
    private(set) var restoreHeight: UInt64 = 0

    init() throws {
        handle = zephyr_wallet_new()
        if handle == 0 { throw Engine.Failure(message: "The wallet engine did not start") }
    }

    deinit { zephyr_wallet_destroy(handle) }

    // MARK: calls

    private func dispatch(_ method: String, _ params: [String: Any]) throws -> Any {
        var body = try JSONSerialization.data(withJSONObject: params)
        defer { body.resetBytes(in: 0..<body.count) }
        let name = Array(method.utf8)
        let buf = body.withUnsafeBytes { p in
            zephyr_wallet_dispatch(handle, name, name.count, p.bindMemory(to: UInt8.self).baseAddress, p.count)
        }
        defer { zephyr_wallet_buf_free(buf) }
        guard let ptr = buf.ptr,
              let o = try JSONSerialization.jsonObject(with: Data(bytesNoCopy: ptr, count: buf.len, deallocator: .none)) as? [String: Any],
              (o["schema_version"] as? NSNumber)?.intValue == 1 else {
            throw Engine.Failure(message: "Unexpected answer from the wallet engine")
        }
        if o["ok"] as? Bool == true, let r = o["result"] { return r }
        let e = o["error"] as? [String: Any]
        throw Engine.Failure(message: e?["message"] as? String ?? "Unknown wallet engine error",
                             code: (e?["code"] as? NSNumber)?.intValue ?? 0)
    }

    func object(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        guard let r = try dispatch(method, params) as? [String: Any] else {
            throw Engine.Failure(message: "Unexpected answer from the wallet engine")
        }
        return r
    }

    func list(_ method: String, _ params: [String: Any] = [:]) throws -> [[String: Any]] {
        guard let r = try dispatch(method, params) as? [[String: Any]] else {
            throw Engine.Failure(message: "Unexpected answer from the wallet engine")
        }
        return r
    }

    private static func text(_ o: [String: Any], _ key: String) throws -> String {
        guard let s = o[key] as? String else { throw Engine.Failure(message: "Unexpected answer from the wallet engine") }
        return s
    }

    func cancel() { zephyr_wallet_cancel(handle) }

    func close() {
        cancel()
        _ = try? object("close")
        zephyr_wallet_destroy(handle)
    }

    // MARK: open

    private static func config(_ file: URL) -> [String: Any] { ["network": "mainnet", "wallet_path": file.path] }

    private func opened(_ r: [String: Any]) throws {
        address = try Self.text(r, "primary_address")
        restoreHeight = (r["restore_height"] as? NSNumber)?.uint64Value ?? 0
    }

    func open(_ file: URL, password: String) throws {
        try opened(object("open", ["config": Self.config(file), "password": password]))
    }

    /// Returns the new seed phrase.
    func create(_ file: URL, password: String) throws -> String {
        let r = try object("create", ["config": Self.config(file), "password": password, "restore_height": 0])
        try opened(r)
        return try Self.text(r, "mnemonic")
    }

    func restore(_ file: URL, password: String, mnemonic: String, from height: UInt64) throws {
        try opened(object("restore", ["config": Self.config(file), "password": password, "mnemonic": mnemonic,
                                      "restore_height": height]))
    }

    func createViewOnly(_ file: URL, password: String, address: String, viewKey: String, from height: UInt64) throws {
        try opened(object("create_view_only", ["config": Self.config(file), "password": password, "address": address,
                                               "view_secret": viewKey, "restore_height": height]))
    }

    func viewKey() throws -> String { try Self.text(object("export_keys"), "private_view_key") }
    func mnemonic() throws -> String { try Self.text(object("export_seed"), "mnemonic") }

    // MARK: node

    func setNode(_ url: String, socks: String?) throws {
        let key = url + "|" + (socks ?? "")
        if key == nodeKey { return }
        _ = try object("set_daemon", ["daemon_url": url, "socks_proxy": socks.map { $0 as Any } ?? NSNull()])
        nodeKey = key
    }

    /// Drops the kept-alive connection and sets how long one request may take. Prepared sends are kept.
    func reconnect(_ url: String, socks: String?, timeout: Int) throws {
        _ = try object("set_daemon", ["daemon_url": url, "socks_proxy": socks.map { $0 as Any } ?? NSNull(), "daemon_timeout_secs": timeout])
    }

    func sync(maxBlocks: Int) throws -> [String: Any] { try object("sync", ["max_blocks": maxBlocks]) }
    func rescan(from height: UInt64) throws -> [String: Any] { try object("rescan", ["height": height]) }

    // MARK: addresses

    func ensureSubaddresses(_ count: Int) throws {
        var have = try list("list_subaddresses", ["major": 0]).count
        while have < count { _ = try createSubaddress(""); have += 1 }
    }

    func createSubaddress(_ label: String) throws -> [String: Any] {
        try object("create_subaddress", ["major": 0, "label": label])
    }

    // MARK: sending. Nothing leaves the phone before relay().

    private func prepared(_ method: String, _ params: [String: Any], _ account: Int, _ subaddresses: [Int],
                          check: (inout Prepared, [String: Any]) throws -> Void) throws -> Prepared {
        var p = params
        p["account"] = account
        if !subaddresses.isEmpty { p["subaddresses"] = subaddresses }
        let r = try object(method, p)
        var out = Prepared(id: try Self.text(r, "prepared_id"))
        do {
            guard let s = r["summary"] as? [String: Any] else {
                throw Engine.Failure(message: "Unexpected answer from the wallet engine")
            }
            try check(&out, s)
            if out.amount == 0 { throw Engine.Failure(message: "Nothing to send") }
        } catch {
            discard(out.id)
            throw error
        }
        return out
    }

    private static func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw Engine.Failure(message: message) }
    }

    func prepareTransfer(asset: String, to recipients: [(address: String, amount: UInt64)], account: Int,
                         subaddresses: [Int]) throws -> Prepared {
        let list = recipients.map { ["address": $0.address, "amount": String($0.amount)] }
        return try prepared("prepare_transfer", ["asset": asset, "recipients": list], account, subaddresses) { p, s in
            try Self.require(s["asset"] as? String == asset, "Built transaction uses a different asset")
            guard let built = s["recipients"] as? [[String: Any]], built.count == recipients.count else {
                throw Engine.Failure(message: "Built transaction pays other recipients")
            }
            for (b, want) in zip(built, recipients) {
                try Self.require(b["address"] as? String == want.address, "Built transaction pays a different address")
                try Self.require(try Engine.atoms(b["amount"]) == want.amount, "Built transaction pays a different amount")
                let (sum, over) = p.amount.addingReportingOverflow(want.amount)
                try Self.require(!over, "Bad amount")
                p.amount = sum
            }
            p.fee = try Engine.atoms(s["fee"])
            p.inputs = (s["inputs"] as? NSNumber)?.intValue ?? 0
        }
    }

    func prepareSweep(asset: String, to address: String, account: Int, subaddresses: [Int]) throws -> Prepared {
        try prepared("prepare_sweep_all", ["asset": asset, "address": address], account, subaddresses) { p, s in
            try Self.require(s["asset"] as? String == asset, "Built transaction uses a different asset")
            guard let txs = s["transactions"] as? [[String: Any]], !txs.isEmpty else {
                throw Engine.Failure(message: "The wallet built no transaction")
            }
            for t in txs {
                guard let to = t["recipients"] as? [[String: Any]] else {
                    throw Engine.Failure(message: "Unexpected answer from the wallet engine")
                }
                for r in to { try Self.require(r["address"] as? String == address, "Built transaction pays a different address") }
            }
            p.amount = try Engine.atoms(s["amount"])
            p.fee = try Engine.atoms(s["fee"])
            p.count = txs.count
            p.inputs = (s["inputs"] as? NSNumber)?.intValue ?? 0
        }
    }

    func prepareConvert(from: String, to: String, amount: UInt64, destination: String, account: Int,
                        subaddresses: [Int]) throws -> Prepared {
        var params: [String: Any] = ["from_asset": from, "to_asset": to, "amount": String(amount)]
        if destination != address { params["destination"] = destination }
        return try prepared("prepare_convert", params, account, subaddresses) { p, s in
            try Self.require(s["from_asset"] as? String == from && s["to_asset"] as? String == to,
                             "Built conversion uses different assets")
            p.amount = try Engine.atoms(s["amount_in"])
            try Self.require(p.amount == amount, "Built conversion spends a different amount")
            if let d = s["destination"] as? String, !d.isEmpty {
                try Self.require(d == destination, "Built conversion pays a different address")
            }
            p.amountOut = try Engine.atoms(s["amount_out"])
            p.fee = try Engine.atoms(s["tx_fee"])
        }
    }

    /// Every coin the wallet received, spent ones included.
    func coins() throws -> [[String: Any]] {
        guard let t = try object("incoming_transfers")["transfers"] as? [[String: Any]] else {
            throw Engine.Failure(message: "Unexpected answer from the wallet engine")
        }
        return t
    }

    /// A frozen coin is not spent and not counted in the balances. Saved in the wallet file.
    func freeze(_ keyImage: String, _ on: Bool) throws { _ = try object(on ? "freeze" : "thaw", ["key_image": keyImage]) }

    /// Frees the coins of a sent transaction that the node did not take.
    func abandon(_ txid: String) throws { _ = try object("abandon_pending_transfer", ["txid": txid]) }

    /// Sends coins back to this wallet's own address: `amount`, or everything unlocked when nil.
    func prepareJoin(asset: String, amount: UInt64?) throws -> Prepared {
        guard let amount else { return try prepareSweep(asset: asset, to: address, account: 0, subaddresses: []) }
        return try prepareTransfer(asset: asset, to: [(address: address, amount: amount)], account: 0, subaddresses: [])
    }

    func discard(_ id: String) { _ = try? object("discard_prepared", ["prepared_id": id]) }

    func relay(_ id: String) throws -> [String] {
        do {
            guard let h = try object("relay_prepared", ["prepared_id": id])["tx_hashes"] as? [String] else {
                throw Engine.Failure(message: "Broadcast status uncertain: unexpected answer from the wallet engine", code: 16)
            }
            return h
        } catch let e as Engine.Failure { throw Self.relayFailure(e) }
    }

    /// Also uncertain: sent but not saved (the phone was locked meanwhile), and an answer that makes no sense.
    static func relayFailure(_ e: Engine.Failure) -> Engine.Failure {
        guard e.uncertain || e.code == 0 || e.message.contains("was relayed") else { return e }
        return Engine.Failure(message: e.message.hasPrefix("Broadcast status uncertain") ? e.message
                              : "Broadcast status uncertain: " + e.message, code: e.uncertain ? e.code : 16)
    }

    // MARK: records

    /// The engine's history in the shape the page and PaymentFilter use.
    func history() throws -> [[String: Any]] {
        try list("history").map(Self.record)
    }

    static func record(_ h: [String: Any]) -> [String: Any] {
        let kind = h["kind"] as? String ?? "", failed = kind == "failed"
        let mined = h["height"] is NSNumber
        let fee = h["fee"] as? String ?? "0"
        let conversion = h["conversion"] as? [String: Any]
        let outgoing: Bool
        switch kind {
        case "outgoing", "conversion": outgoing = true
        case "incoming": outgoing = false
        default: outgoing = conversion != nil || !((h["recipients"] as? [Any]) ?? []).isEmpty || fee != "0"
        }
        let leg: [String: Any] = ["asset": h["asset"] ?? "", "amount": h["amount"] ?? "0"]
        let conf = (h["confirmations"] as? NSNumber)?.int64Value ?? 0
        var r: [String: Any] = ["hash": h["txid"] ?? "", "height": h["height"] ?? NSNull(), "fee": fee,
                                "timestamp": h["timestamp"] ?? 0, "confirmations": conf,
                                "confirmed": mined && !failed, "inPool": !mined && !failed, "failed": failed,
                                "locked": h["locked"] ?? (conf < 10)]
        if r["timestamp"] is NSNull { r["timestamp"] = 0 }
        if outgoing {
            r["out"] = leg
            r["in"] = conversion.map { [["asset": $0["to_asset"] ?? "", "amount": $0["amount_out"] ?? "0"]] } ?? []
        } else {
            r["in"] = [leg]
        }
        return r
    }

    func balances() throws -> [String: Any] {
        let b = try object("balances")
        var total: [String: Any] = [:], unlocked: [String: Any] = [:]
        for a in ["ZPH", "ZSD", "ZRS", "ZYS"] {
            guard let x = b[a] as? [String: Any] else { throw Engine.Failure(message: "Unexpected answer from the wallet engine") }
            total[a] = x["total"]
            unlocked[a] = x["unlocked"]
        }
        return ["total": total, "unlocked": unlocked]
    }

    func reserveInfo() throws -> [String: Any] {
        let r = try object("reserve_info")
        func s(_ k: String, _ d: String) -> String { (r[k] as? String) ?? (r[k] as? NSNumber)?.stringValue ?? d }
        return ["reserveRatio": s("reserve_ratio", ""), "reserveRatioMa": s("reserve_ratio_ma", ""),
                "numStables": s("num_stables", "0"), "numReserves": s("num_reserves", "0"),
                "hfVersion": (r["hf_version"] as? NSNumber)?.intValue ?? 0]
    }
}
