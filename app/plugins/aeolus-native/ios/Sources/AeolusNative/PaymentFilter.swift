import Foundation

enum PaymentFilter {
    static let seenLimit = 300
    static let ownLimit = 500

    static func newPayments(txs: [[String: Any]], seen: [String], own: Set<String>, notifyFrom: Int64) -> [String] {
        let seenSet = Set(seen.map { $0.lowercased() })
        let ownSet = Set(own.map { $0.lowercased() })
        var out: [String] = []
        var done = Set<String>()
        for t in txs {
            guard let raw = t["hash"] as? String, !raw.isEmpty else { continue }
            let hash = raw.lowercased()
            if done.contains(hash) || seenSet.contains(hash) || ownSet.contains(hash) { continue }
            if let failed = t["failed"] as? Bool, failed { continue }
            if let o = t["out"], !(o is NSNull) { continue }
            guard let ins = t["in"] as? [Any], !ins.isEmpty else { continue }
            let inPool = (t["inPool"] as? Bool) ?? false
            let height = heightOf(t["height"])
            let confirmed = height != nil && !inPool
            if confirmed, let h = height, h < notifyFrom { continue }
            done.insert(hash)
            out.append(raw)
        }
        return out
    }

    static func remember(_ hashes: [String], in seen: [String]) -> [String] {
        var all = seen
        let have = Set(seen.map { $0.lowercased() })
        for h in hashes where !have.contains(h.lowercased()) { all.append(h) }
        return all.count > seenLimit ? Array(all.suffix(seenLimit)) : all
    }

    static func rememberOwn(_ hashes: [String], in own: [String]) -> [String] {
        var all = own
        let have = Set(own.map { $0.lowercased() })
        for h in hashes where !h.isEmpty && !have.contains(h.lowercased()) { all.append(h) }
        return all.count > ownLimit ? Array(all.suffix(ownLimit)) : all
    }

    private static func heightOf(_ v: Any?) -> Int64? {
        guard let v, !(v is NSNull) else { return nil }
        if let n = v as? NSNumber { let h = n.int64Value; return h >= 0 ? h : nil }
        return nil
    }
}
