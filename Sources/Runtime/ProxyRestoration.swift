import Foundation

enum ProxyRestoration {
    static let protocols = ["HTTP", "HTTPS", "SOCKS"]
    static func managed(_ original: [String: Any]) -> [String] {
        let enabled = protocols.filter { original[$0 + "Enable"] as? Int == 1 }
        return enabled.isEmpty ? ["HTTP", "HTTPS"] : enabled
    }
    static func applied(original: [String: Any], port: Int) -> [String: Any] {
        var result = original
        for prefix in managed(original) {
            result[prefix + "Enable"] = 1
            result[prefix + "Proxy"] = "127.0.0.1"
            result[prefix + "Port"] = port
        }
        // PAC / discovery are rejected before taking the lease. Never write them.
        return result
    }
    static func ownsEndpoint(_ current: [String: Any], _ prefix: String, _ port: Int) -> Bool {
        current[prefix + "Port"] as? Int == port && current[prefix + "Proxy"] as? String == "127.0.0.1"
    }
    static func intact(current: [String: Any], original: [String: Any], port: Int) -> Bool {
        let owned = managed(original)
        return current["ProxyAutoConfigEnable"] as? Int != 1 && current["ProxyAutoDiscoveryEnable"] as? Int != 1 &&
            protocols.allSatisfy { prefix in
                let enabled = current[prefix + "Enable"] as? Int == 1
                return owned.contains(prefix) ? enabled && ownsEndpoint(current, prefix, port) : !enabled
            }
    }
    static func restored(current: [String: Any], original: [String: Any], port: Int) -> [String: Any]? {
        var result = current, changed = false
        for prefix in managed(original) where ownsEndpoint(current, prefix, port) {
            // A later explicit disable belongs to the user, even if the host and port remain.
            if current[prefix + "Enable"] as? Int == 1 { result[prefix + "Enable"] = original[prefix + "Enable"] }
            for key in [prefix + "Proxy", prefix + "Port"] { result[key] = original[key] }
            changed = true
        }
        return changed ? result : nil
    }
}
