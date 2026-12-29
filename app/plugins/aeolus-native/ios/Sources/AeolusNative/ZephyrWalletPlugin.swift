import Foundation
import Security
import UIKit
import UserNotifications
import Capacitor

@objc(ZephyrWalletPlugin)
public class ZephyrWalletPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "ZephyrWalletPlugin"
    public let jsName = "ZephyrWallet"
    public let pluginMethods: [CAPPluginMethod] = [
        "warmUp", "open", "setDaemon", "setListener", "sync", "stopSyncing", "createKeys", "restoreKeys",
        "createSubaddress", "getPrices", "getTxHistory", "getBalances", "validateAddress", "getReserveInfo",
        "enrollSendPin", "authorizeSend", "prepareTxs", "relayPrepared", "discardPrepared", "rescanWallet",
        "countSmallCoins", "keepScreenOn", "prepareCombine", "startCombine", "stopCombine", "closeWallet", "wipe", "httpPost", "torStart", "torStatus",
        "startBackgroundSync", "stopBackgroundSync", "setPaymentAlerts", "getBgLog"
    ].map { CAPPluginMethod(name: $0, returnType: CAPPluginReturnPromise) }

    static weak var shared: ZephyrWalletPlugin?

    private static let v2: Set<String> = ["ZPH", "ZSD", "ZRS", "ZYS"]

    private let walletQ = DispatchQueue(label: "zw-wallet", qos: .userInitiated)
    private let controlQ = DispatchQueue(label: "zw-control")
    private let keysQ = DispatchQueue(label: "zw-keys", qos: .userInitiated)
    private let eventQ = DispatchQueue(label: "zw-events")
    private let store = WalletStore()

    private var wallet: ZephyrEngine?
    private var nodeUrl = ""
    private var nodeUsedAt = Date.distantPast
    private var lastBalances: NSDictionary?
    private var prepared: ZephyrEngine.Prepared?
    private var preparedAt = Date.distantPast
    private static let preparedTTL: TimeInterval = 180
    private static let combineOffline: TimeInterval = 3600, combineTTL: TimeInterval = 1800
    private let liveLock = NSLock()
    private var live: ZephyrEngine?
    private let flags = NSLock()
    private var _stopRequested = false, _wiped = false, _sealed = false, _combineStop = false
    private var stopRequested: Bool {
        get { flags.lock(); defer { flags.unlock() }; return _stopRequested }
        set { flags.lock(); _stopRequested = newValue; flags.unlock() }
    }
    private var wiped: Bool {
        get { flags.lock(); defer { flags.unlock() }; return _wiped }
        set { flags.lock(); _wiped = newValue; flags.unlock() }
    }
    private var sealed: Bool {
        get { flags.lock(); defer { flags.unlock() }; return _sealed }
        set { flags.lock(); _sealed = newValue; flags.unlock() }
    }
    private var combineStop: Bool {
        get { flags.lock(); defer { flags.unlock() }; return _combineStop }
        set { flags.lock(); _combineStop = newValue; flags.unlock() }
    }
    private var combine: CoinCombiner?
    private var combineAt = Date.distantPast
    private var combineWaiting: CoinCombiner?
    private var prepareWaiting: (() -> Void)?
    private let busyQ = DispatchQueue(label: "zw-busy")

    private static let syncStepBlocks = 999
    private static let nodeIdle: TimeInterval = 20

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c, delegate: NoRedirects.shared, delegateQueue: nil)
    }()

    override public func load() {
        InstallGuard.run()
        EngineTLS.configure()
        Self.shared = self
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(willTerminate), name: UIApplication.willTerminateNotification, object: nil)
        nc.addObserver(self, selector: #selector(phoneLocked), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        nc.addObserver(self, selector: #selector(phoneUnlocked), name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        nc.addObserver(self, selector: #selector(phoneUnlocked), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func willTerminate() {
        stopRequested = true
        stopLive()
        let done = DispatchSemaphore(value: 0)
        walletQ.async { [self] in closeNow(); done.signal() }
        _ = done.wait(timeout: .now() + 3)
    }

    @objc func httpPost(_ call: CAPPluginCall) {
        let url = call.getString("url") ?? "", body = call.getString("body") ?? ""
        let timeout = Double(max(1000, min(call.getInt("timeoutMs") ?? 12000, 60000))) / 1000
        Task {
            do {
                var req = URLRequest(url: try NodeAllowlist.dial(url), timeoutInterval: timeout)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data(body.utf8)
                let (data, resp) = try await session.data(for: req)
                if data.count > 8 * 1024 * 1024 { throw Engine.Failure(message: "response too large") }
                call.resolve(["status": (resp as? HTTPURLResponse)?.statusCode ?? 0,
                              "body": String(decoding: data, as: UTF8.self)])
            } catch let e as URLError where e.code == .timedOut {
                call.reject("timeout")
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    @objc func torStart(_ call: CAPPluginCall) {
        DispatchQueue.global(qos: .userInitiated).async {
            let s = TorService.start()
            call.resolve(["status": s, "progress": TorService.progress])
        }
    }

    @objc func torStatus(_ call: CAPPluginCall) {
        DispatchQueue.global(qos: .userInitiated).async {
            call.resolve(["status": TorService.status, "progress": TorService.progress])
        }
    }

    @objc func warmUp(_ call: CAPPluginCall) {
        walletQ.async { [self] in
            do {
                try selfTest()
                call.resolve(["ready": true])
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    private static let knownAddress =
        "ZEPHYR3E2UhHa4tqXWs3DBHpRbQBDrX8p4eK6F3R4iozWH4zBJeG2LicLtejgizbMW3tMvemM3X6iFTnsE61mSFrFnttJDVM5uR5D"
    private var selfTestPassed = false

    private func selfTest() throws {
        if selfTestPassed { return }
        guard (try? Engine.validAddress(Self.knownAddress)) == true,
              (try? Engine.validAddress(String(Self.knownAddress.dropLast()) + "E")) == false else {
            throw Engine.Failure(message: "Wallet engine self-test failed on this device")
        }
        selfTestPassed = true
        AeolusBackground.markEngineVerified()
    }

    @objc func open(_ call: CAPPluginCall) {
        let cfg = call.getObject("config")
        let expect = call.getString("expectAddress") ?? ""
        walletQ.async { [self] in
            do {
                try selfTest()
                try openNow(cfg, expectAddress: expect)
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                call.resolve(["address": w.address, "viewKey": try w.viewKey(), "restoreHeight": w.restoreHeight])
                if let src = watchSource() { AeolusBackground.walletOpened(src) }
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    @objc func setDaemon(_ call: CAPPluginCall) {
        let url = call.getString("url") ?? ""
        walletQ.async { [self] in
            do {
                try setNodeUrl(url)
                call.resolve(["ok": true])
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    @objc func setListener(_ call: CAPPluginCall) { call.resolve(["ok": true]) }

    @objc func sync(_ call: CAPPluginCall) {
        walletQ.async { [self] in
            stopRequested = false
            do {
                let r = try syncWallet()
                call.resolve(["ok": true, "height": Self.num(r["synced_height"]), "daemonHeight": Self.num(r["daemon_height"])])
            } catch {
                if stopRequested || wiped { call.resolve(["ok": true]) } else { call.reject(Self.msg(error)) }
            }
        }
    }

    private func syncWallet() throws -> [String: Any] {
        guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
        try useNode(w, forSync: true)
        while true {
            let r = try syncStep(w)
            let height = Self.num(r["synced_height"])
            if height == 0 { return r }
            emit(["type": "progress", "height": height, "endHeight": Self.num(r["daemon_height"])])
            try emitBalances(w)
            let moved = Self.num(r["blocks_scanned"]) > 0 || Self.num(r["blocks_rolled_back"]) > 0
            if Self.flag(r["done"]) || Self.flag(r["cancelled"]) || stopRequested || !moved { return r }
        }
    }

    private func syncStep(_ w: ZephyrEngine) throws -> [String: Any] {
        var tries = 0
        while true {
            do {
                let r = try busy { try w.sync(maxBlocks: Self.syncStepBlocks) }
                nodeUsedAt = Date()
                return r
            } catch let e as Engine.Failure where e.code == Engine.daemon && !stopRequested && tries < 3 {
                BgLog.add("node problem, trying again: \(Engine.message(e))")
                try freshConnection(w, timeout: tries == 0 ? 90 : 180, forSync: true)
                tries += 1
                Thread.sleep(forTimeInterval: Double(tries))
                if stopRequested { throw e }
            }
        }
    }

    private func busy<T>(_ work: () throws -> T) rethrows -> T {
        let until = Date().addingTimeInterval(600)
        let t = DispatchSource.makeTimerSource(queue: busyQ)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in if Date() < until { self?.emit(["type": "busy"]) } }
        t.resume()
        defer { t.cancel() }
        return try work()
    }

    private func emitBalances(_ w: ZephyrEngine) throws {
        var b = try w.balances()
        let now = b as NSDictionary
        if lastBalances == now { return }
        lastBalances = now
        b["type"] = "balancesChanged"
        emit(b)
    }

    private static func num(_ v: Any?) -> UInt64 { (v as? NSNumber)?.uint64Value ?? 0 }
    private static func flag(_ v: Any?) -> Bool { (v as? NSNumber)?.boolValue ?? false }

    @objc func createKeys(_ call: CAPPluginCall) {
        keysQ.async { Self.keys(call, phrase: nil) }
    }

    @objc func restoreKeys(_ call: CAPPluginCall) {
        let phrase = call.getString("phrase") ?? ""
        keysQ.async { Self.keys(call, phrase: phrase) }
    }

    private static func keys(_ call: CAPPluginCall, phrase: String?) {
        let file = WalletStore().dir.appendingPathComponent("keys-\(UUID().uuidString).tmp")
        defer { WalletStore.delete(file) }
        do {
            let p = phrase?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let p, p.isEmpty { throw Engine.Failure(message: "Enter your seed phrase") }
            let w = try ZephyrEngine()
            defer { w.close() }
            let password = randomHex(32)
            if let p { try w.restore(file, password: password, mnemonic: p, from: 0) }
            else { _ = try w.create(file, password: password) }
            call.resolve(["ok": true, "address": w.address, "mnemonic": try w.mnemonic(), "viewKey": try w.viewKey()])
        } catch {
            call.reject(msg(error))
        }
    }

    @objc func createSubaddress(_ call: CAPPluginCall) {
        let label = call.getString("label") ?? "", minCount = call.getInt("minCount") ?? 0
        walletQuery(call) { w in
            guard (0...5000).contains(minCount) else { throw Engine.Failure(message: "Bad subaddress count") }
            try w.ensureSubaddresses(minCount)
            let r = try w.createSubaddress(label)
            return ["ok": true, "index": r["minor"] ?? 0, "address": r["address"] ?? ""]
        }
    }

    @objc func getPrices(_ call: CAPPluginCall) {
        let node = call.getString("nodeUrl") ?? ""
        Task {
            do {
                if node.isEmpty { throw Engine.Failure(message: "No node") }
                var r: [String: Any] = try await SpotValue.prices(node: node, session: session)
                r["ok"] = true
                call.resolve(r)
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    @objc func getTxHistory(_ call: CAPPluginCall) {
        walletQuery(call) { w in ["txs": try w.history()] }
    }

    @objc func getBalances(_ call: CAPPluginCall) {
        walletQuery(call) { w in try w.balances() }
    }

    @objc func getReserveInfo(_ call: CAPPluginCall) {
        walletQuery(call) { [self] w in try useNode(w); return try w.reserveInfo() }
    }

    @objc func validateAddress(_ call: CAPPluginCall) {
        let a = call.getString("address") ?? ""
        keysQ.async {
            do {
                let ok = try Engine.validAddress(a)
                call.resolve(ok ? ["valid": true] : ["valid": false, "reason": "invalid address"])
            } catch {
                call.resolve(["valid": false, "reason": Self.msg(error)])
            }
        }
    }

    @objc func stopSyncing(_ call: CAPPluginCall) {
        stopRequested = true
        controlQ.async { [self] in
            stopLive()
            call.resolve(["ok": true])
        }
    }

    @objc func enrollSendPin(_ call: CAPPluginCall) {
        let pin = call.getString("pin") ?? "", old = call.getString("oldPin") ?? ""
        keysQ.async { call.resolve(Self.authResult(NativeAuth.enroll(pin: pin, oldPin: old))) }
    }

    @objc func authorizeSend(_ call: CAPPluginCall) {
        let pin = call.getString("pin") ?? "", bio = call.getBool("bio") ?? false
        keysQ.async {
            call.resolve(Self.authResult(bio ? NativeAuth.authorizeBio() : NativeAuth.authorize(pin: pin)))
        }
    }

    private static func authResult(_ r: NativeAuth.Result) -> [String: Any] {
        switch r {
        case .ok: return ["ok": true]
        case let .fail(reason, retryMs):
            var o: [String: Any] = ["ok": false, "reason": reason]
            if let retryMs { o["retryMs"] = retryMs }
            return o
        }
    }

    @objc func prepareTxs(_ call: CAPPluginCall) {
        let json = call.getString("txConfigJson") ?? "{}", node = call.getString("nodeUrl") ?? ""
        let sweep = call.getBool("sweep") ?? false
        NativeAuth.disarm()
        walletQ.async { [self] in
            clearPrepared()
            do {
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                try setNodeUrl(node)
                try useNode(w)
                let p = try Self.prepare(w, json, sweep: sweep)
                prepared = p
                preparedAt = Date()
                nodeUsedAt = Date()
                var r: [String: Any] = ["token": p.id, "fee": String(p.fee), "amount": String(p.amount), "count": p.count,
                                        "inputs": p.inputs, "ttlMs": Int(Self.preparedTTL * 1000)]
                if let m = p.amountOut { r["minted"] = String(m) }
                call.resolve(r)
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    private static func prepare(_ w: ZephyrEngine, _ json: String, sweep: Bool) throws -> ZephyrEngine.Prepared {
        guard let c = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let to = c["destinations"] as? [[String: Any]], !to.isEmpty else {
            throw Engine.Failure(message: "No destination")
        }
        guard let src = c["sourceCurrency"] as? String, let dst = c["destinationCurrency"] as? String,
              v2.contains(src), v2.contains(dst) else { throw Engine.Failure(message: "Bad asset") }
        let account = (c["accountIndex"] as? NSNumber)?.intValue ?? 0
        let subs = try ((c["subaddressIndices"] as? [Any]) ?? []).map { v -> Int in
            guard let n = (v as? NSNumber)?.intValue, n >= 0 else { throw Engine.Failure(message: "Bad subaddress index") }
            return n
        }
        guard account >= 0 else { throw Engine.Failure(message: "Bad account index") }
        func address(_ d: [String: Any]) throws -> String {
            guard let a = d["address"] as? String, !a.isEmpty else { throw Engine.Failure(message: "Bad address") }
            return a
        }
        if sweep {
            if src != dst { throw Engine.Failure(message: "MAX sweep is for sends only") }
            if to.count != 1 { throw Engine.Failure(message: "MAX sends to one address") }
            return try w.prepareSweep(asset: src, to: address(to[0]), account: account, subaddresses: subs)
        }
        let list = try to.map { d -> (address: String, amount: UInt64) in
            guard let n = try? Engine.atoms(d["amount"]), n > 0 else { throw Engine.Failure(message: "Bad amount") }
            return (try address(d), n)
        }
        if src == dst { return try w.prepareTransfer(asset: src, to: list, account: account, subaddresses: subs) }
        if list.count != 1 { throw Engine.Failure(message: "A conversion has one recipient") }
        return try w.prepareConvert(from: src, to: dst, amount: list[0].amount, destination: list[0].address,
                                    account: account, subaddresses: subs)
    }

    @objc func relayPrepared(_ call: CAPPluginCall) {
        let token = call.getString("token") ?? "", node = call.getString("nodeUrl") ?? ""
        guard NativeAuth.consume() else {
            call.reject("Send not authorized — enter your PIN again")
            return
        }
        walletQ.async { [self] in
            do {
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                guard let t = prepared, !token.isEmpty, Self.constantTimeEquals(t.id, token) else {
                    throw Engine.Failure(message: "This send is no longer ready — review it again")
                }
                if Date().timeIntervalSince(preparedAt) > Self.preparedTTL {
                    clearPrepared()
                    throw Engine.Failure(message: "This send expired — review it again")
                }
                try setNodeUrl(node)
                try useNode(w)
                prepared = nil
                do {
                    let hashes = try w.relay(t.id)
                    nodeUsedAt = Date()
                    AeolusBackground.recordOwn(hashes)
                    call.resolve(["txs": hashes.map { ["hash": $0] }])
                } catch {
                    if (error as? Engine.Failure)?.uncertain != true { w.discard(t.id) } else { recordUncertain(Self.msg(error)) }
                    throw error
                }
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    private func recordUncertain(_ why: String) {
        let parts = why.components(separatedBy: CharacterSet(charactersIn: "0123456789abcdefABCDEF").inverted)
        AeolusBackground.recordOwn(parts.filter { $0.count == 64 })
    }

    @objc func countSmallCoins(_ call: CAPPluginCall) {
        walletQ.async { [self] in
            do {
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                var most = (asset: "ZPH", count: 0)
                if combine?.running != true {
                    for asset in Self.v2 {
                        let n = try CoinCombiner(engine: w, asset: asset).countSmall()
                        if n > most.count { most = (asset, n) }
                    }
                }
                call.resolve(["asset": most.asset, "count": most.count])
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    @objc func keepScreenOn(_ call: CAPPluginCall) {
        let on = call.getBool("on") ?? false
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = on
            call.resolve(["ok": true])
        }
    }

    @objc func prepareCombine(_ call: CAPPluginCall) {
        let asset = call.getString("asset") ?? "", node = call.getString("nodeUrl") ?? ""
        NativeAuth.disarm()
        walletQ.async { [self] in
            do {
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                guard Self.v2.contains(asset) else { throw Engine.Failure(message: "Bad asset") }
                if combine?.running == true { throw Engine.Failure(message: "Your coins are already being combined") }
                clearPrepared()
                try setNodeUrl(node)
                let c = CoinCombiner(engine: w, asset: asset)
                combine = c
                KeepAlive.shared.hold = true
                prepareFirst(c, call)
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    private func prepareFirst(_ c: CoinCombiner, _ call: CAPPluginCall, tries: Int = 0) {
        if sealed && !wiped { return prepareWait(c, call) }
        do {
            guard let w = wallet, combine === c, c.engine === w, !wiped else {
                throw Engine.Failure(message: "This is no longer ready — tap Combine Coins again")
            }
            try useNode(w)
            if tries > 0 { try freshConnection(w, timeout: 180) }
            _ = try busy { try c.next() }
            nodeUsedAt = Date()
            let p = c.current
            combineAt = Date()
            if p == nil { combine = nil }
            releaseHold()
            call.resolve(["token": p?.id ?? "none", "fee": String(p?.fee ?? 0), "amount": String(p?.amount ?? 0),
                          "count": p?.count ?? 0, "inputs": p?.inputs ?? 0, "coins": c.coins, "batches": c.batches,
                          "ttlMs": Int(Self.combineTTL * 1000)])
        } catch {
            if sealed && !wiped { return prepareWait(c, call) }
            if (error as? Engine.Failure)?.code == Engine.daemon, tries < 3, !wiped {
                BgLog.add("combine: first batch, trying again: \(Engine.message(error))")
                walletQ.asyncAfter(deadline: .now() + Double(2 * (tries + 1))) { [self] in prepareFirst(c, call, tries: tries + 1) }
                return
            }
            if combine === c { combine = nil }
            if combine == nil { releaseHold() }
            call.reject(Self.msg(error))
        }
    }

    private func prepareWait(_ c: CoinCombiner, _ call: CAPPluginCall) {
        BgLog.add("phone locked · combine gets ready after unlocking", dedupe: true)
        prepareWaiting = { [weak self] in self?.prepareFirst(c, call) }
        if !sealed { phoneUnlocked() }
    }

    private func releaseHold() {
        KeepAlive.shared.hold = false
        AeolusBackground.releaseKeepAlive()
    }

    @objc func startCombine(_ call: CAPPluginCall) {
        let token = call.getString("token") ?? ""
        guard NativeAuth.consume() else {
            call.reject("Send not authorized — enter your PIN again")
            return
        }
        walletQ.async { [self] in
            guard let c = combine, !c.running, let p = c.current, c.engine === wallet, Self.constantTimeEquals(p.id, token) else {
                call.reject("This is no longer ready — tap Combine Coins again")
                return
            }
            guard Date().timeIntervalSince(combineAt) <= Self.combineTTL else {
                clearPrepared()
                call.reject("This review expired — tap Combine Coins again")
                return
            }
            c.running = true
            combineStop = false
            KeepAlive.shared.hold = true
            DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
            BgLog.add("combine started: \(c.coins) coins, about \(c.batches) batches")
            call.resolve(["ok": true, "id": c.id])
            combineStep(c)
        }
    }

    @objc func stopCombine(_ call: CAPPluginCall) {
        combineStop = true
        walletQ.async { [self] in if let c = combineWaiting { combineWaiting = nil; combineStep(c) } }
        call.resolve(["ok": true])
    }

    @objc private func phoneLocked() { sealed = true }

    @objc private func phoneUnlocked() {
        sealed = false
        walletQ.async { [self] in
            if let go = prepareWaiting {
                prepareWaiting = nil
                go()
            }
            guard let c = combineWaiting else { return }
            combineWaiting = nil
            BgLog.add("phone unlocked · combine goes on")
            combineStep(c)
        }
    }

    private func combineStep(_ c: CoinCombiner) {
        guard c.running else { return }
        guard let w = wallet, c.engine === w, !wiped else { return combineEnd(c, "stopped") }
        if let why = c.refusal, combineStop || !sealed { return combineUncertain(c, why) }
        if combineStop { c.drop(); return combineEnd(c, "stopped") }
        if sealed { return combineWait(c) }
        do {
            try useNode(w)
            if c.failures > 0 { try freshConnection(w, timeout: 180) }
            if c.current == nil { _ = try busy { try c.next() } }
            guard let p = c.current else { return combineEnd(c, "done") }
            if wiped { c.drop(); return combineEnd(c, "stopped") }
            if sealed { return combineWait(c) }
            let hashes = try w.relay(p.id)
            nodeUsedAt = Date()
            AeolusBackground.recordOwn(hashes)
            c.relayed(hashes)
            lastBalances = nil
            combineEvent(c, "batch")
        } catch {
            let e = error as? Engine.Failure
            if e?.uncertain == true { return combineUncertain(c, Self.msg(error)) }
            c.drop()
            if sealed { return combineWait(c) }
            if combineStop { return combineEnd(c, "stopped") }
            c.failures += 1
            if c.failures == 1 { c.failingSince = Date() }
            let offline = e?.code == Engine.daemon
            let giveUp = offline ? Date().timeIntervalSince(c.failingSince) > Self.combineOffline : c.failures > 3
            if e == nil || e?.code == 0 || giveUp { return combineEnd(c, "error", Self.msg(error)) }
            BgLog.add("combine problem, trying again: \(Engine.message(error))", dedupe: offline)
            if offline { combineEvent(c, "waiting") }
            return combineLater(c, at: Date().addingTimeInterval(min(30, Double(3 * c.failures))))
        }
        walletQ.async { [self] in combineStep(c) }
    }

    private func combineUncertain(_ c: CoinCombiner, _ why: String) {
        do {
            if try c.refused(why) {
                BgLog.add("combine: node refused the batch, making smaller ones")
                walletQ.async { [self] in combineStep(c) }
                return
            }
        } catch let e as CoinCombiner.TooFew {
            return combineEnd(c, "error", Self.msg(e))
        } catch {
            if sealed && !combineStop { c.refusal = why; return combineWait(c) }
            BgLog.add("combine: could not free the refused coins: \(Engine.message(error))")
        }
        c.unanswered(why)
        recordUncertain(why)
        if c.unsureInARow == 3 { return combineEnd(c, "unsure", why) }
        BgLog.add("combine: no clear answer for a batch, leaving its coins alone: \(why)")
        combineEvent(c, "batch")
        walletQ.async { [self] in combineStep(c) }
    }

    private func combineLater(_ c: CoinCombiner, at: Date) {
        walletQ.asyncAfter(deadline: .now() + 1) { [self] in
            guard c.running else { return }
            if combineStop || wiped || Date() >= at { combineStep(c) } else { combineLater(c, at: at) }
        }
    }

    private func combining(_ address: String) -> Bool {
        guard let c = combine, let w = wallet, !wiped, c.engine === w else { return false }
        return address.isEmpty || address == w.address
    }

    private func combineWait(_ c: CoinCombiner) {
        combineWaiting = c
        BgLog.add("phone locked · combine waits", dedupe: true)
        if !sealed { combineWaiting = nil; walletQ.async { [self] in combineStep(c) } }
    }

    private func endCombine() {
        combineWaiting = nil
        if let c = combine, c.running {
            if let why = c.refusal { _ = try? c.refused(why) }
            c.drop()
            combineEnd(c, "stopped")
        }
    }

    private func combineEnd(_ c: CoinCombiner, _ state: String, _ why: String = "") {
        c.running = false
        if combine === c { combine = nil }
        releaseHold()
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
        BgLog.add("combine \(state): \(c.joined) coins in \(c.sent) batches" + (why.isEmpty ? "" : " · " + why))
        combineEvent(c, state, why)
    }

    private func combineEvent(_ c: CoinCombiner, _ state: String, _ why: String = "") {
        if wiped { return }
        func json(_ v: Any) -> String {
            (try? JSONSerialization.data(withJSONObject: v)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        }
        emit(["type": "combine", "state": state, "id": c.id, "asset": c.asset, "sent": c.sent, "batches": max(c.batches, c.sent),
              "joined": c.joined, "coins": c.coins, "fees": String(c.fees), "hashes": json(c.hashes),
              "parts": json(c.parts), "unsure": c.unsure, "handled": c.handled, "leftMs": c.leftMs(),
              "refused": json(c.refusals), "message": why])
    }

    @objc func discardPrepared(_ call: CAPPluginCall) {
        NativeAuth.disarm()
        walletQ.async { [self] in
            clearPrepared()
            call.resolve(["ok": true])
        }
    }

    @objc func rescanWallet(_ call: CAPPluginCall) {
        let height = Self.blockArg(call, "height")
        stopRequested = true
        stopLive()
        walletQ.async { [self] in
            do {
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                clearPrepared()
                NativeAuth.disarm()
                endCombine()
                stopRequested = false
                try useNode(w, forSync: true)
                BgLog.add("rescan requested from block \(height) (wallet start was \(w.restoreHeight))")
                let at = try resetTo(height, w)
                lastBalances = nil
                BgLog.add("rescan ready · wallet block \(at)")
                call.resolve(["ok": true, "height": at])
            } catch {
                BgLog.add("rescan stopped: \(Engine.message(error))")
                call.reject(Self.msg(error))
            }
        }
    }

    private func resetTo(_ height: UInt64, _ w: ZephyrEngine) throws -> UInt64 {
        var wait: TimeInterval = 3
        while true {
            let stop = DispatchWorkItem { w.cancel() }
            busyQ.asyncAfter(deadline: .now() + wait, execute: stop)
            defer { stop.cancel() }
            let r = try busy { try w.rescan(from: height) }
            let at = Self.num(r["synced_height"])
            if !Self.flag(r["cancelled"]) || (at >= height && at <= height + Self.num(r["blocks_scanned"]) + 1) { return at }
            if stopRequested || wait > 60 { throw Engine.Failure(message: "Rescan was interrupted — try again") }
            wait *= 2
        }
    }

    private static func blockArg(_ call: CAPPluginCall, _ key: String) -> UInt64 {
        let v = call.options[key]
        var d: Double = 0
        if let n = v as? NSNumber { d = n.doubleValue }
        else if let s = v as? String, let x = Double(s.trimmingCharacters(in: .whitespaces)) { d = x }
        return d.isFinite && d > 0 ? UInt64(min(d, 1e15)) : 0
    }

    private func clearPrepared() {
        if let p = prepared { wallet?.discard(p.id) }
        if let c = combine, !c.running { c.drop(); combine = nil }
        prepared = nil
        preparedAt = .distantPast
    }

    private static func randomHex(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        if SecRandomCopyBytes(kSecRandomDefault, n, &b) != errSecSuccess {
            for i in 0..<n { b[i] = UInt8.random(in: 0...255) }
        }
        return b.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var d: UInt8 = 0
        for i in 0..<x.count { d |= x[i] ^ y[i] }
        return d == 0
    }

    @objc func closeWallet(_ call: CAPPluginCall) {
        stopRequested = true
        controlQ.async { [self] in stopLive() }
        walletQ.async { [self] in
            closeNow()
            call.resolve(["ok": true])
        }
    }

    @objc func wipe(_ call: CAPPluginCall) {
        Self.wipeFromNative()
        call.resolve(["ok": true])
    }

    static func wipeFromNative() {
        NativeAuth.clear()
        AeolusBackground.wipeAll()
        WalletStore().wipeFiles()
        guard let p = shared else { return }
        p.stopRequested = true
        p.wiped = true
        p.controlQ.async { p.stopLive() }
        p.walletQ.async {
            p.wiped = true
            p.closeNow()
            p.store.wipeFiles()
            p.tellPageStored(false)
        }
    }

    @objc func startBackgroundSync(_ call: CAPPluginCall) {
        let fromNow = call.getBool("fromNow") ?? false
        DispatchQueue.main.async { [self] in
            let refresh = UIApplication.shared.backgroundRefreshStatus
            walletQ.async { [self] in
                do {
                    call.resolve(try AeolusBackground.start(fromNow: fromNow, source: watchSource(), refresh: refresh))
                } catch {
                    call.reject(Self.msg(error))
                }
            }
        }
    }

    @objc func stopBackgroundSync(_ call: CAPPluginCall) {
        AeolusBackground.stop()
        call.resolve(["ok": true])
    }

    @objc func setPaymentAlerts(_ call: CAPPluginCall) {
        let on = call.getBool("enabled") ?? true
        walletQ.async { [self] in
            AeolusBackground.setAlerts(on, source: watchSource())
            call.resolve(["ok": true])
        }
    }

    @objc func getBgLog(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let app = UIApplication.shared
            let refresh = app.backgroundRefreshStatus
            let inBackground = app.applicationState == .background
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            UNUserNotificationCenter.current().getNotificationSettings { s in
                let state = AeolusBackground.stateLine(refresh: refresh, notifications: s.authorizationStatus,
                                                       lowPower: lowPower)
                    + " appInBackground=\(inBackground) engine=\(Engine.version)"
                call.resolve(["state": state, "log": BgLog.read() + "\n\n=== Tor ===\n" + TorService.diagnostics])
            }
        }
    }

    private func watchSource() -> AeolusBackground.Source? {
        guard let w = wallet, !w.address.isEmpty, let v = try? w.viewKey(), v.count == 64 else { return nil }
        return AeolusBackground.Source(address: w.address, viewKey: v)
    }

    private func walletQuery(_ call: CAPPluginCall, _ f: @escaping (ZephyrEngine) throws -> [String: Any]) {
        walletQ.async { [self] in
            do {
                guard let w = wallet else { throw Engine.Failure(message: "No wallet") }
                call.resolve(try f(w))
            } catch {
                call.reject(Self.msg(error))
            }
        }
    }

    private func setNodeUrl(_ url: String) throws {
        if url.isEmpty { return }
        try NodeAllowlist.check(url)
        nodeUrl = url
        AeolusBackground.rememberNode(url)
    }

    private func useNode(_ w: ZephyrEngine, forSync: Bool = false) throws {
        if nodeUrl.isEmpty { throw Engine.Failure(message: "No node configured") }
        do { try CoinCombiner.thawLeftovers(w) }
        catch { BgLog.add("combine: could not free the big coins yet: \(Engine.message(error))", dedupe: true) }
        try w.setNode(nodeUrl, socks: try socksProxy(forSync))
        if Date().timeIntervalSince(nodeUsedAt) > Self.nodeIdle {
            try freshConnection(w, timeout: TorService.isOnion(URL(string: nodeUrl)?.host) ? 180 : 60, forSync: forSync)
        }
        nodeUsedAt = Date()
    }

    private func freshConnection(_ w: ZephyrEngine, timeout: Int, forSync: Bool = false) throws {
        try w.reconnect(nodeUrl, socks: try socksProxy(forSync), timeout: timeout)
        nodeUsedAt = Date()
    }

    private func socksProxy(_ forSync: Bool) throws -> String? {
        try TorService.proxy(for: nodeUrl) { self.wiped || (forSync && self.stopRequested) }
    }

    private func stopLive() {
        liveLock.lock(); defer { liveLock.unlock() }
        live?.cancel()
    }

    private func openNow(_ cfg: JSObject?, expectAddress: String) throws {
        if combining(expectAddress) { return }
        closeNow()
        wiped = false
        guard let cfg else { throw Engine.Failure(message: "No wallet config") }
        let password = try store.vaultPassword()
        let mnemonic = ((cfg["mnemonic"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let restoreHeight = (cfg["restoreHeight"] as? NSNumber)?.uint64Value ?? UInt64(max(0, (cfg["restoreHeight"] as? Int) ?? 0))
        let subaddresses = (cfg["subaddresses"] as? NSNumber)?.intValue ?? (cfg["subaddresses"] as? Int) ?? 0

        var w = try openStored(password)
        if let h = w, !expectAddress.isEmpty, expectAddress != h.address {
            h.close()
            w = nil
        }
        if w == nil {
            if mnemonic.isEmpty {
                throw Engine.Failure(message: "Unlock with your PIN once (not \(Biometric.name ?? "fingerprint")) to set up the wallet on this version")
            }
            WalletStore.delete(store.file)
            let h = try ZephyrEngine()
            do {
                try h.restore(store.file, password: password, mnemonic: mnemonic, from: restoreHeight)
                if !expectAddress.isEmpty && expectAddress != h.address {
                    throw Engine.Failure(message: "The seed phrase gives a different address than this wallet's")
                }
            } catch {
                h.close()
                WalletStore.delete(store.file)
                throw error
            }
            w = h
        }
        guard let h = w else { throw Engine.Failure(message: "No wallet") }
        do {
            try h.ensureSubaddresses(min(5001, max(0, subaddresses) + 1))
            try setNodeUrl(((cfg["server"] as? JSObject)?["uri"] as? String) ?? "")
        } catch {
            h.close()
            throw error
        }
        wallet = h
        lastBalances = nil
        nodeUsedAt = .distantPast
        liveLock.lock(); live = h; liveLock.unlock()
        tellPageStored(true)
    }

    private func openStored(_ password: String) throws -> ZephyrEngine? {
        guard store.hasWallet else { return nil }
        var tries = 0
        while true {
            let h = try ZephyrEngine()
            do {
                try h.open(store.file, password: password)
                return h
            } catch let e as Engine.Failure {
                h.close()
                if e.code == Engine.decryption || e.code == Engine.notFound {
                    BgLog.add("stored wallet unusable: \(Engine.message(e))")
                    return nil
                }
                if e.code != Engine.storage || tries >= 4 { throw e }
                tries += 1
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    private func tellPageStored(_ stored: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.bridge?.webView?.evaluateJavaScript("try{window.__aeolusSetStored(\(stored))}catch(e){}", completionHandler: nil)
        }
    }

    private func closeNow() {
        endCombine()
        clearPrepared()
        let w = wallet
        wallet = nil
        liveLock.lock(); live = nil; liveLock.unlock()
        w?.close()
    }

    private func emit(_ e: [String: Any]) {
        eventQ.async { [weak self] in self?.notifyListeners("wallet", data: e) }
    }

    private static func msg(_ e: Error) -> String {
        let m = (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
        return m.isEmpty ? String(describing: type(of: e)) : m
    }
}
