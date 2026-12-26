import Foundation

// Keep in sync with BUILTIN_NODES in index.html.
enum NodeAllowlist {
    static let hosts: Set<String> = [
        "node.lateo.dev", "remote-node.zephyrprotocol.com", "nodes.hashvault.pro",
        "aeolusapp73rry66dbykwbigrkxtreexlqckguc3n5ityz2znnrrlqyd.onion",
        "rpczephyrj4jgtume264l4r5unjgwwoa3oev73vcmy5rczkniqrn7gad.onion"
    ]

    @discardableResult
    static func check(_ url: String) throws -> URL {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              u.user == nil, u.password == nil,
              let host = u.host?.lowercased() else {
            throw Engine.Failure(message: "bad url")
        }
        guard hosts.contains(host) else { throw Engine.Failure(message: "node not allowed: \(host)") }
        if TorService.isOnion(host) && scheme != "http" { throw Engine.Failure(message: "bad url") }
        return u
    }

    static func dial(_ url: String) throws -> URL {
        let u = try check(url)
        guard TorService.isOnion(u.host) else { return u }
        let base = try OnionForwarder.localBase(host: u.host ?? "", port: u.port ?? 80)
        var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        c?.scheme = "http"
        c?.host = base.host
        c?.port = base.port
        guard let out = c?.url else { throw Engine.Failure(message: "bad url") }
        return out
    }
}

// Never follow a redirect: it could leave the allowlist.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    static let shared = NoRedirects()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum EngineTLS {
    static func configure() {
        if getenv("SSL_CERT_FILE") == nil, let pem = Bundle.module.path(forResource: "cacert", ofType: "pem") {
            setenv("SSL_CERT_FILE", pem, 1)
        }
    }
}
