import Foundation
import Network
import ZephyrIOS

enum TorService {
    private static let lock = NSLock()
    private static var started = false
    private static var lastError: String?

    private static var dataDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("tor", isDirectory: true)
    }

    @discardableResult
    static func start() -> String {
        lock.lock()
        if !started {
            let dir = dataDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            var u = dir
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? u.setResourceValues(rv)
            var err: UnsafeMutablePointer<CChar>?
            if zios_tor_start(dir.path, &err) == 0 {
                started = true
                lastError = nil
                BgLog.add("tor started")
            } else {
                lastError = err.map { String(cString: $0) } ?? "tor did not start"
                zios_free(err)
                BgLog.add("tor start failed: \(lastError ?? "")")
            }
        }
        lock.unlock()
        return status
    }

    static var status: String {
        lock.lock(); let s = started; lock.unlock()
        guard s else { return "OFF" }
        let p = zios_tor_bootstrap()
        if p < 0 { return "OFF" }
        return p >= 100 && socksPort != nil ? "ON" : "STARTING"
    }

    static var progress: Int { max(0, Int(zios_tor_bootstrap())) }

    static var socksPort: UInt16? {
        let p = zios_tor_socks_port()
        return p > 0 && p < 65536 ? UInt16(p) : nil
    }

    static var diagnostics: String {
        var code: Int32 = 0
        let st = zios_tor_state(&code)
        let state = st == 0 ? "never started" : st == 1 ? "running" : "exited (code \(code))"
        var out = "Tor: \(state) · status=\(status) progress=\(progress)% socks=\(socksPort.map { String($0) } ?? "none")"
        if let d = try? String(contentsOf: dataDir.appendingPathComponent("tor.log"), encoding: .utf8) {
            let lines = d.split(separator: "\n").suffix(40)
            out += "\n" + lines.joined(separator: "\n")
        } else {
            out += "\n(no tor.log)"
        }
        return out
    }

    /// The engine's SOCKS proxy for an onion node, waiting up to 90 s for Tor; nil for any other node.
    static func proxy(for url: String, stop: () -> Bool = { false }) throws -> String? {
        guard isOnion(URL(string: url)?.host) else { return nil }
        start()
        let until = Date().addingTimeInterval(90)
        while status != "ON" {
            if stop() || Date() > until { throw Engine.Failure(message: "Tor is not connected yet — try again in a moment") }
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard let p = socksPort else { throw Engine.Failure(message: "Tor is not connected yet — try again in a moment") }
        return "127.0.0.1:\(p)"
    }

    static func isOnion(_ host: String?) -> Bool { host?.lowercased().hasSuffix(".onion") ?? false }
}

final class OnionForwarder {
    private static let lock = NSLock()
    private static var all: [String: OnionForwarder] = [:]

    static func localBase(host: String, port: Int) throws -> URL {
        TorService.start()
        let key = "\(host.lowercased()):\(port)"
        lock.lock()
        let f: OnionForwarder
        if let x = all[key] { f = x } else { f = OnionForwarder(host: host.lowercased(), port: UInt16(port)); all[key] = f }
        lock.unlock()
        guard let p = f.waitReady() else { throw Engine.Failure(message: "Could not open the local Tor port") }
        guard let u = URL(string: "http://127.0.0.1:\(p)") else { throw Engine.Failure(message: "bad url") }
        return u
    }

    private let host: String
    private let port: UInt16
    private let queue: DispatchQueue
    private var listener: NWListener?
    private let ready = DispatchSemaphore(value: 0)
    private var localPort: UInt16?
    private var failed = false

    private init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        queue = DispatchQueue(label: "onion-fwd-\(host.prefix(8))")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params)
            listener = l
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in
                guard let self else { return }
                switch st {
                case .ready:
                    self.localPort = l.port?.rawValue
                    self.ready.signal()
                case .failed:
                    self.failed = true
                    self.ready.signal()
                default: break
                }
            }
            l.start(queue: queue)
        } catch {
            failed = true
            ready.signal()
        }
    }

    private func waitReady() -> UInt16? {
        if ready.wait(timeout: .now() + 3) == .success { ready.signal() }
        return queue.sync { failed ? nil : localPort }
    }

    private func accept(_ client: NWConnection) {
        guard let socks = TorService.socksPort, let sp = NWEndpoint.Port(rawValue: socks) else {
            client.cancel(); return
        }
        let up = NWConnection(host: "127.0.0.1", port: sp, using: .tcp)
        client.start(queue: queue)
        up.start(queue: queue)
        let done: () -> Void = { client.cancel(); up.cancel() }
        socksHandshake(up) { [weak self] ok in
            guard let self, ok else { done(); return }
            self.pipe(from: client, to: up, done)
            self.pipe(from: up, to: client, done)
        }
    }

    private func socksHandshake(_ c: NWConnection, _ cb: @escaping (Bool) -> Void) {
        let name = Array(host.utf8)
        guard name.count < 256 else { cb(false); return }
        c.send(content: Data([5, 1, 0]), completion: .contentProcessed { e in if e != nil { cb(false) } })
        c.receive(minimumIncompleteLength: 2, maximumLength: 2) { d, _, _, e in
            guard e == nil, let d, d.count == 2, d[d.startIndex] == 5, d[d.startIndex + 1] == 0 else { cb(false); return }
            var req: [UInt8] = [5, 1, 0, 3, UInt8(name.count)] + name
            req += [UInt8(self.port >> 8), UInt8(self.port & 0xff)]
            c.send(content: Data(req), completion: .contentProcessed { e in if e != nil { cb(false) } })
            c.receive(minimumIncompleteLength: 4, maximumLength: 4) { h, _, _, e in
                guard e == nil, let h, h.count == 4, h[h.startIndex] == 5, h[h.startIndex + 1] == 0 else { cb(false); return }
                let atyp = h[h.startIndex + 3]
                let rest: Int
                switch atyp {
                case 1: rest = 4 + 2
                case 4: rest = 16 + 2
                case 3:
                    c.receive(minimumIncompleteLength: 1, maximumLength: 1) { l, _, _, e in
                        guard e == nil, let l, l.count == 1 else { cb(false); return }
                        let n = Int(l[l.startIndex]) + 2
                        c.receive(minimumIncompleteLength: n, maximumLength: n) { _, _, _, e in cb(e == nil) }
                    }
                    return
                default: cb(false); return
                }
                c.receive(minimumIncompleteLength: rest, maximumLength: rest) { _, _, _, e in cb(e == nil) }
            }
        }
    }

    private func pipe(from a: NWConnection, to b: NWConnection, _ done: @escaping () -> Void) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] d, _, complete, e in
            if let d, !d.isEmpty {
                b.send(content: d, completion: .contentProcessed { e2 in
                    if e2 != nil { done(); return }
                    if complete || e != nil { done() } else { self?.pipe(from: a, to: b, done) }
                })
            } else if complete || e != nil {
                done()
            } else {
                self?.pipe(from: a, to: b, done)
            }
        }
    }
}
