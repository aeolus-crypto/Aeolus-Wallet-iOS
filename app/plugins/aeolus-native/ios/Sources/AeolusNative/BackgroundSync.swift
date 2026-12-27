import Foundation
import UIKit
import BackgroundTasks
import UserNotifications
import Security

enum BgState {
    private static let d = UserDefaults.standard
    private static let kEnabled = "aeolus.bg.enabled"
    private static let kAlerts = "aeolus.bg.alerts"
    private static let kFrom = "aeolus.bg.notifyFrom"
    private static let kNode = "aeolus.bg.node"
    private static let kSeen = "aeolus.bg.seen"
    private static let kOwn = "aeolus.bg.own"
    private static let kEngine = "aeolus.bg.engineOK"
    private static let kWatch = "aeolus.bg.watchFile"

    static var enabled: Bool {
        get { d.bool(forKey: kEnabled) }
        set { d.set(newValue, forKey: kEnabled) }
    }
    static var alerts: Bool {
        get { (d.object(forKey: kAlerts) as? Bool) ?? true }
        set { d.set(newValue, forKey: kAlerts) }
    }
    static var notifyFrom: Int64 {
        get { (d.object(forKey: kFrom) as? NSNumber)?.int64Value ?? Int64.max }
        set { d.set(NSNumber(value: newValue), forKey: kFrom) }
    }
    static var node: String? {
        get { d.string(forKey: kNode) }
        set { d.set(newValue, forKey: kNode) }
    }
    static var seen: [String] {
        get { d.stringArray(forKey: kSeen) ?? [] }
        set { d.set(newValue, forKey: kSeen) }
    }
    static var own: [String] {
        get { d.stringArray(forKey: kOwn) ?? [] }
        set { d.set(newValue, forKey: kOwn) }
    }
    /// Each watch wallet has a file of its own, so a run that still uses the old one can't bring it back.
    static var watchFile: String? {
        get { d.string(forKey: kWatch) }
        set { d.set(newValue, forKey: kWatch) }
    }
    static var engineOK: String? {
        get { d.string(forKey: kEngine) }
        set { d.set(newValue, forKey: kEngine) }
    }

    static func clear() {
        for k in [kEnabled, kAlerts, kFrom, kNode, kSeen, kOwn, kWatch] { d.removeObject(forKey: k) }
    }
}

enum BgLog {
    private static let key = "aeolus.bg.log"
    private static let lock = NSLock()
    private static let max = 120

    static func add(_ message: String, dedupe: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        if dedupe, let last = lines.last, last.hasSuffix("  " + message) { return }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss"
        lines.append(f.string(from: Date()) + "  " + message)
        if lines.count > max { lines.removeFirst(lines.count - max) }
        UserDefaults.standard.set(lines, forKey: key)
    }

    static func read() -> String {
        lock.lock(); defer { lock.unlock() }
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).joined(separator: "\n")
    }

    static func clear() {
        lock.lock(); defer { lock.unlock() }
        UserDefaults.standard.removeObject(forKey: key)
    }
}

final class WatchStore {
    static let keychain = Keychain(service: "com.aeolus.wallet.watch",
                                   accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    private static let lock = NSLock()

    let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var d = base.appendingPathComponent("watch", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: d, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? d.setResourceValues(rv)
        return d
    }()

    func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// The current watch wallet, if its file is there.
    var file: URL? {
        guard let n = BgState.watchFile, FileManager.default.fileExists(atPath: url(n).path) else { return nil }
        return url(n)
    }
    var hasWallet: Bool { file != nil }

    func password(create: Bool) -> String? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        if let pw = Self.keychain.getString("watch_password"), !pw.isEmpty { return pw }
        guard create else { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let pw = Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return Self.keychain.set("watch_password", string: pw) ? pw : nil
    }

    func wipeFiles(except keep: String? = nil) {
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where keep == nil || !f.lastPathComponent.hasPrefix(keep!) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    func wipe() {
        BgState.watchFile = nil
        wipeFiles()
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.keychain.clear()
    }
}

final class SyncStopper: @unchecked Sendable {
    private let lock = NSLock()
    private var wallet: ZephyrEngine?
    private var stopped = false

    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func attach(_ w: ZephyrEngine) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if stopped { return false }
        wallet = w
        return true
    }

    func detach() { lock.lock(); wallet = nil; lock.unlock() }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        wallet?.cancel()
    }
}

// A BGTask must be completed exactly once.
final class RunOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        f()
    }
}

private final class FailCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class StatusBox: @unchecked Sendable {
    var value: UNAuthorizationStatus = .notDetermined
}

private final class HeightBox: @unchecked Sendable {
    var value: UInt64?
}

public enum AeolusBackground {
    static let refreshID = "com.aeolus.wallet.refresh"
    static let processingID = "com.aeolus.wallet.processing"
    static let refreshBudget: TimeInterval = 20
    static let processingBudget: TimeInterval = 150
    static let defaultNode = "https://node.lateo.dev:443"

    struct Source {
        let address: String
        let viewKey: String
    }

    private static let gate = NSLock()
    private static var epoch = 0
    private static var running = false

    private static var engineVersion: String { Engine.version }

    private static func currentEpoch() -> Int { gate.lock(); defer { gate.unlock() }; return epoch }
    private static func bump() { gate.lock(); epoch += 1; gate.unlock() }

    @discardableResult
    private static func ifCurrent(_ e: Int, _ body: () -> Void) -> Bool {
        gate.lock(); defer { gate.unlock() }
        guard epoch == e else { return false }
        body()
        return true
    }

    public static func register() {
        EngineTLS.configure()
        let s = BGTaskScheduler.shared
        _ = s.register(forTaskWithIdentifier: refreshID, using: nil) { task in
            handle(task, budget: refreshBudget)
        }
        _ = s.register(forTaskWithIdentifier: processingID, using: nil) { task in
            handle(task, budget: processingBudget)
        }
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            scheduleIfEnabled()
            if KeepAlive.shared.hold || (BgState.enabled && BgState.alerts) { KeepAlive.shared.start() }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            KeepAlive.shared.stop()
        }
    }

    /// After a combine: with Background Sync off, nothing else needs the app awake.
    static func releaseKeepAlive() {
        if !(BgState.enabled && BgState.alerts) { KeepAlive.shared.stop() }
    }

    static func keepAliveRun(budget: TimeInterval) {
        guard BgState.enabled, BgState.alerts else {
            if KeepAlive.shared.hold { return }
            KeepAlive.shared.stop(reason: "Background Sync off · stopped running in the background")
            return
        }
        let stopper = SyncStopper()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + budget) { stopper.stop() }
        DispatchQueue.global(qos: .utility).async { _ = syncOnce(stopper: stopper, quiet: true) }
    }

    static func scheduleIfEnabled() {
        let s = BGTaskScheduler.shared
        guard BgState.enabled, BgState.alerts else {
            s.cancel(taskRequestWithIdentifier: refreshID)
            s.cancel(taskRequestWithIdentifier: processingID)
            return
        }
        s.getPendingTaskRequests { pending in
            guard BgState.enabled, BgState.alerts else { return }
            let have = Set(pending.map { $0.identifier })
            var asked: [String] = [], failed: [String] = []
            if !have.contains(refreshID) {
                let r = BGAppRefreshTaskRequest(identifier: refreshID)
                r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
                do { try s.submit(r); asked.append("refresh after 15 min") }
                catch { failed.append("refresh: \(error.localizedDescription)") }
            }
            if !have.contains(processingID) {
                let p = BGProcessingTaskRequest(identifier: processingID)
                p.requiresNetworkConnectivity = true
                p.requiresExternalPower = false
                p.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
                do { try s.submit(p); asked.append("processing after 1 h") }
                catch { failed.append("processing: \(error.localizedDescription)") }
            }
            if !failed.isEmpty {
                BgLog.add("iOS refused the wake-up request · " + failed.joined(separator: " · "), dedupe: true)
            } else if !asked.isEmpty {
                BgLog.add("wake-ups requested from iOS (" + asked.joined(separator: ", ") + ")", dedupe: true)
            } else {
                BgLog.add("wake-ups already pending with iOS", dedupe: true)
            }
        }
    }

    static func stateLine(refresh: UIBackgroundRefreshStatus, notifications: UNAuthorizationStatus,
                          lowPower: Bool) -> String {
        let from = BgState.notifyFrom == Int64.max ? "not pinned yet" : String(BgState.notifyFrom)
        let r: String
        switch refresh {
        case .available: r = "on"
        case .denied: r = "OFF"
        case .restricted: r = "restricted"
        @unknown default: r = "?"
        }
        let n: String
        switch notifications {
        case .authorized: n = "allowed"
        case .denied: n = "DENIED"
        case .notDetermined: n = "not asked"
        case .provisional: n = "provisional"
        case .ephemeral: n = "ephemeral"
        @unknown default: n = "?"
        }
        return "Background Sync=\(BgState.enabled ? "on" : "off") alerts=\(BgState.alerts ? "on" : "off")"
            + " watchWallet=\(WatchStore().hasWallet ? "yes" : "no") alertsFromBlock=\(from)"
            + " seen=\(BgState.seen.count) ownSends=\(BgState.own.count)"
            + " backgroundAppRefresh=\(r) notifications=\(n) lowPowerMode=\(lowPower ? "ON" : "off")"
            + " engineSelfTest=\(BgState.engineOK == engineVersion ? "passed" : "not yet")"
            + " runningMinimized=\(KeepAlive.shared.isRunning ? "yes" : "no")"
    }

    private static func cancelTasks() {
        let s = BGTaskScheduler.shared
        s.cancel(taskRequestWithIdentifier: refreshID)
        s.cancel(taskRequestWithIdentifier: processingID)
    }

    static func markEngineVerified() { BgState.engineOK = engineVersion }

    static func rememberNode(_ url: String) { if !url.isEmpty { BgState.node = url } }

    static func start(fromNow: Bool, source: Source?, refresh: UIBackgroundRefreshStatus) throws -> [String: Any] {
        if fromNow {
            guard let src = source else { throw Engine.Failure(message: "Open your wallet first") }
            guard refresh == .available else {
                BgLog.add("switching ON refused: Background App Refresh is off or Low Power Mode is on")
                throw Engine.Failure(message: "Turn on Background App Refresh for Aeolus (Settings → General → Background App Refresh) and turn off Low Power Mode, then try again")
            }
            do {
                try createWatchWallet(source: src)
            } catch {
                BgLog.add("switching ON failed: \(Engine.message(error))")
                throw error
            }
            BgState.enabled = true
            BgLog.add("Background Sync switched ON · alerts from block \(BgState.notifyFrom)")
            if BgState.alerts { requestNotificationPermission() }
        } else if BgState.enabled, let src = source, !WatchStore().hasWallet {
            rebuildWatchWallet(src, why: "missing at unlock")
        }
        scheduleIfEnabled()
        return ["ok": true, "active": BgState.enabled && BgState.alerts]
    }

    static func setAlerts(_ on: Bool, source: Source?) {
        let was = BgState.alerts
        BgState.alerts = on
        if on != was { BgLog.add("Payment Alerts switched \(on ? "ON" : "OFF")") }
        if on && !was && BgState.enabled {
            if let src = source { rebuildWatchWallet(src, why: "alerts back on") } else { BgState.notifyFrom = Int64.max }
            requestNotificationPermission()
        }
        scheduleIfEnabled()
    }

    static func walletOpened(_ source: Source) {
        guard BgState.enabled, !WatchStore().hasWallet else { return }
        rebuildWatchWallet(source, why: "missing when the wallet opened")
    }

    private static func rebuildWatchWallet(_ source: Source, why: String) {
        do {
            try createWatchWallet(source: source)
            BgLog.add("watch wallet rebuilt (\(why)) · alerts from block \(BgState.notifyFrom)")
        } catch {
            BgLog.add("watch wallet rebuild failed (\(why)): \(Engine.message(error))")
        }
    }

    /// Own sends since the app started, so that one still unconfirmed when Background Sync is switched on is not
    /// taken for a payment: the watch wallet only sees its change arrive. Wallet queue only.
    private static var sessionOwn: [String] = []

    static func recordOwn(_ hashes: [String]) {
        sessionOwn = PaymentFilter.rememberOwn(hashes, in: sessionOwn)
        guard BgState.enabled, !hashes.isEmpty else { return }
        BgState.own = PaymentFilter.rememberOwn(hashes, in: BgState.own)
    }

    static func stop() {
        if BgState.enabled { BgLog.add("Background Sync switched OFF · watch wallet deleted") }
        KeepAlive.shared.stop()
        bump()
        BgState.enabled = false
        cancelTasks()
        WatchStore().wipe()
        BgState.seen = []
        BgState.own = []
    }

    /// After a rescan that rebuilds the wallet: the watch wallet is made again when the wallet opens.
    static func resume(alerts: Bool) {
        BgState.alerts = alerts
        BgState.enabled = true
        scheduleIfEnabled()
        BgLog.add("wallet is being rebuilt · Background Sync stays on")
    }

    static func wipeAll() {
        stop()
        BgState.clear()
        BgLog.clear()
    }

    static func createWatchWallet(source: Source) throws {
        let node = BgState.node ?? defaultNode
        guard let tip = nodeHeight(node), tip > 0 else {
            throw Engine.Failure(message: "Could not reach the node. Try again in a moment.")
        }
        let store = WatchStore()
        guard let pw = store.password(create: true) else {
            throw Engine.Failure(message: "Could not create the background key")
        }
        let name = "watch-\(UUID().uuidString).zph"
        let w = try ZephyrEngine()
        do {
            try w.createViewOnly(store.url(name), password: pw, address: source.address, viewKey: source.viewKey, from: tip)
            w.close()
        } catch {
            w.close()
            WalletStore.delete(store.url(name))
            throw error
        }
        bump()
        BgState.watchFile = name
        store.wipeFiles(except: name)
        BgState.notifyFrom = Int64(clamping: tip)
        BgState.seen = []
        BgState.own = PaymentFilter.rememberOwn(sessionOwn, in: BgState.own)
    }

    static func requestNotificationPermission() {
        let c = UNUserNotificationCenter.current()
        c.getNotificationSettings { s in
            if s.authorizationStatus == .notDetermined {
                c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
    }

    private static func notify(count: Int, ids: [String]) {
        let center = UNUserNotificationCenter.current()
        let group = DispatchGroup()
        let failures = FailCount()
        func post(_ id: String, _ body: String) {
            let c = UNMutableNotificationContent()
            c.title = "Aeolus"
            c.body = body
            c.sound = .default
            c.threadIdentifier = "aeolus.payments"
            c.interruptionLevel = .active
            group.enter()
            center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { err in
                if err != nil { failures.bump() }
                group.leave()
            }
        }
        if count <= 3 {
            for h in ids { post("aeolus.pay." + String(h.prefix(16)), "Payment received") }
        } else {
            post("aeolus.pay.batch." + String(Int(Date().timeIntervalSince1970)), "\(count) payments received")
        }
        _ = group.wait(timeout: .now() + 5)
        let sem = DispatchSemaphore(value: 0)
        let status = StatusBox()
        center.getNotificationSettings { st in status.value = st.authorizationStatus; sem.signal() }
        _ = sem.wait(timeout: .now() + 2)
        if failures.value > 0 {
            BgLog.add("payment notification FAILED (\(failures.value) of \(count))")
        } else if status.value == .denied {
            BgLog.add("payment found but notifications are turned off for Aeolus in iOS Settings")
        } else {
            BgLog.add("payment notification posted (\(count))")
        }
    }

    private static func handle(_ task: BGTask, budget: TimeInterval) {
        BgLog.add("background run (\(task is BGProcessingTask ? "processing" : "refresh")) started by iOS")
        scheduleIfEnabled()
        let stopper = SyncStopper()
        let once = RunOnce()
        task.expirationHandler = {
            BgLog.add("iOS ended the run early (time limit)")
            stopper.stop()
            once.run { task.setTaskCompleted(success: false) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + budget) { stopper.stop() }
        DispatchQueue.global(qos: .utility).async {
            let ok = syncOnce(stopper: stopper)
            once.run { task.setTaskCompleted(success: ok) }
        }
    }

    private static var lastQuietLog = Date.distantPast

    private static func syncOnce(stopper: SyncStopper, quiet: Bool = false) -> Bool {
        gate.lock()
        if running { gate.unlock(); return true }
        running = true
        let e = epoch
        gate.unlock()
        defer { gate.lock(); running = false; gate.unlock() }

        guard BgState.enabled, BgState.alerts else {
            BgLog.add("run skipped: Background Sync or alerts off", dedupe: quiet)
            return true
        }
        guard BgState.engineOK == engineVersion else {
            BgLog.add("run skipped: open the app once (self-test for this build not passed yet)", dedupe: quiet)
            return true
        }
        let store = WatchStore()
        guard let file = store.file else {
            BgLog.add("run skipped: no watch wallet (rebuilt when you next open the wallet)", dedupe: quiet)
            return true
        }
        guard let pw = store.password(create: false) else {
            BgLog.add("run skipped: phone not unlocked since restart (watch key locked)", dedupe: quiet)
            return true
        }

        let h: ZephyrEngine
        do {
            h = try ZephyrEngine()
            do { try h.open(file, password: pw) } catch { h.close(); throw error }
        } catch {
            let code = (error as? Engine.Failure)?.code
            guard code == Engine.decryption || code == Engine.notFound else {
                BgLog.add("watch wallet could not be opened (\(Engine.message(error))) · trying again next time", dedupe: quiet)
                return false
            }
            BgLog.add("watch wallet could not be opened (\(Engine.message(error))) · removed, rebuilt at next unlock")
            ifCurrent(e) { BgState.watchFile = nil; store.wipeFiles() }
            return false
        }
        defer {
            stopper.detach()
            h.close()
            if BgState.watchFile != file.lastPathComponent { WalletStore.delete(file) }   // replaced or wiped meanwhile
        }
        guard stopper.attach(h) else { return true }

        let node = BgState.node ?? defaultNode
        let host = URL(string: node)?.host ?? "?"
        func height() -> NSNumber? { (try? h.object("status"))?["synced_height"] as? NSNumber }
        let before = height()
        var daemonHeight: Int64?
        var syncNote = "not started (time limit)"
        var syncFailed = false
        if !stopper.isStopped {
            do {
                try NodeAllowlist.check(node)
                try h.setNode(node, socks: try TorService.proxy(for: node) { stopper.isStopped })
                var blocks: Int64 = 0
                while true {
                    let r = try h.sync(maxBlocks: 999)
                    let n = (r["blocks_scanned"] as? NSNumber)?.int64Value ?? 0
                    blocks += n
                    if let d = (r["daemon_height"] as? NSNumber)?.int64Value, d > 0 { daemonHeight = d }
                    if n == 0 || (r["done"] as? Bool) == true || (r["cancelled"] as? Bool) == true || stopper.isStopped { break }
                }
                syncNote = "\(blocks) new blocks"
            } catch {
                syncNote = stopper.isStopped ? "stopped at the time limit" : "sync failed: \(Engine.message(error))"
                syncFailed = !stopper.isStopped
            }
        }
        let after = height()
        if let d = daemonHeight, BgState.notifyFrom == Int64.max { BgState.notifyFrom = d }

        var fresh: [String] = []
        var txCount = -1
        let combining = KeepAlive.shared.hold
        if var txs = try? h.history() {
            txCount = txs.count
            // A batch being sent right now is not in the own list yet and would look like a payment.
            if combining { txs.removeAll { ($0["inPool"] as? Bool) == true } }
            fresh = PaymentFilter.newPayments(txs: txs, seen: BgState.seen, own: Set(BgState.own),
                                              notifyFrom: BgState.notifyFrom)
        }
        func n(_ x: NSNumber?) -> String { x.map { String($0.int64Value) } ?? "?" }
        var logIt = !quiet || !fresh.isEmpty || syncFailed
        if quiet && !logIt {
            gate.lock()
            if Date().timeIntervalSince(lastQuietLog) > 30 * 60 { lastQuietLog = Date(); logIt = true }
            gate.unlock()
        }
        if logIt { BgLog.add((quiet ? "check" : "run") + ": node \(host) · \(syncNote) · watch block \(n(before)) → \(n(after))"
                  + " of \(daemonHeight.map(String.init) ?? "?") · watch txs \(txCount < 0 ? "?" : String(txCount))"
                  + " · new payments \(fresh.count)") }

        if !fresh.isEmpty {
            var announce = false
            ifCurrent(e) {
                if BgState.alerts {
                    BgState.seen = PaymentFilter.remember(fresh, in: BgState.seen)
                    announce = true
                }
            }
            if announce {
                notify(count: fresh.count, ids: fresh)
            } else {
                BgLog.add("\(fresh.count) payment(s) not announced: switched off during the run")
            }
        }
        return daemonHeight != nil
    }

    static func nodeHeight(_ node: String) -> UInt64? {
        guard let base = try? NodeAllowlist.dial(node) else { return nil }
        let onion = TorService.isOnion(URL(string: node)?.host)
        var req = URLRequest(url: base.appendingPathComponent("json_rpc"), timeoutInterval: onion ? 40 : 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":"0","method":"get_block_count"}"#.utf8)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        let session = URLSession(configuration: cfg, delegate: NoRedirects.shared, delegateQueue: nil)
        let box = HeightBox()
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { data, _, _ in
            if let data,
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let r = o["result"] as? [String: Any],
               let n = r["count"] as? NSNumber {
                box.value = n.uint64Value
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + (onion ? 45 : 10))
        session.invalidateAndCancel()
        return box.value
    }
}
