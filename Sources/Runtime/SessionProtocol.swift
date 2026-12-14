import Foundation
import SystemConfiguration
import Darwin

// Both processes use the same clock. Sleep and wall clock corrections do not age a lease.
enum AwakeClock {
    static var now: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
}

struct Heartbeat: Codable {
    let time: TimeInterval
    let awake: Bool
    func valid(at now: TimeInterval, parentAlive: Bool) -> Bool {
        parentAlive && time <= now && (!awake || now - time < 12)
    }
}

struct NetworkSnapshot: Equatable {
    let service: String
    let fingerprint: String
    let dns: String?
    let interface: String
    var wifiLink: String? = nil

    static func current() -> Self? {
        guard let store = SCDynamicStoreCreate(nil, "Underpass" as CFString, nil, nil) else { return nil }
        func read(_ path: String) -> [String: Any] {
            SCDynamicStoreCopyValue(store, path as CFString) as? [String: Any] ?? [:]
        }
        let global = read("State:/Network/Global/IPv4")
        guard let id = global["PrimaryService"] as? String else { return nil }
        let ipv4 = read("State:/Network/Service/\(id)/IPv4")
        guard let interface = ipv4["InterfaceName"] as? String ?? global["PrimaryInterface"] as? String,
              let addresses = ipv4["Addresses"] as? [String], !addresses.isEmpty else { return nil }
        let automaticDNS = read("State:/Network/Service/\(id)/DNS")["ServerAddresses"] as? [String] ?? []
        let configuredDNS = read("Setup:/Network/Service/\(id)/DNS")["ServerAddresses"] as? [String] ?? []
        let dns = configuredDNS.isEmpty ? automaticDNS : configuredDNS
        let airport = read("State:/Network/Interface/\(interface)/AirPort")
        let parts = [id, interface, addresses.joined(separator: ","), ipv4["Router"] as? String ?? "",
                     dns.joined(separator: ",")]
        // Wi-Fi identifiers may be redacted differently for UI and helper. Compare
        // them only within one process, never as part of the shared handshake.
        let link = airport["BSSID"].map { RuntimeIO.hash(Data(String(describing: $0).utf8)) }
        let resolver = dns.first { address in
            var ip = in_addr()
            return inet_pton(AF_INET, address, &ip) == 1 && !address.hasPrefix("127.")
        }
        return Self(service: id, fingerprint: RuntimeIO.hash(Data(parts.joined(separator: "|").utf8)),
                    dns: resolver, interface: interface, wifiLink: link)
    }

    // A route lookup reads the kernel routing table without sending traffic.
    func checkTunnel(allowing own: String? = nil) throws {
        var conflict = interface.hasPrefix("utun") || interface.hasPrefix("ppp")
        for address in ["1.1.1.1", "129.1.1.1"] {
            let result = try RuntimeIO.run(URL(fileURLWithPath: "/sbin/route"), ["-n", "get", "-inet", address])
            guard result.0 == 0 else { throw UnderpassError.message("无法确认当前默认路由，请检查网络后重试。") }
            guard let line = result.1.split(separator: "\n").first(where: { $0.contains("interface:") }),
                  let device = line.split(separator: " ").last.map(String.init) else {
                throw UnderpassError.message("无法确认当前路由接口，请检查网络。")
            }
            if device != own && (device.hasPrefix("utun") || device.hasPrefix("ppp")) { conflict = true }
        }
        if conflict { throw UnderpassError.message("另一个 TUN 或 VPN 正在接管路由，请关闭后重试。") }
    }
}

struct NodeSnapshot: Equatable {
    let hash: String
    let port: Int
    let name: String
}

struct RecoveryTarget: Equatable {
    let network: NetworkSnapshot
    let node: NodeSnapshot
}

// A resume can only refresh this session. Paths, executables, parent, listening
// ports and credentials are fixed before the first command is processed.
struct HelperCommand: Codable {
    let generation: UUID
    let network: String?
    let sourceHash: String?
    let nodePort: Int?
    let fallback: String?
    let dns: String?
    init(target: RecoveryTarget? = nil, fallback: String? = nil, dns: String? = nil) {
        generation = UUID()
        network = target?.network.fingerprint
        sourceHash = target?.node.hash
        nodePort = target?.node.port
        self.fallback = fallback
        self.dns = dns
    }
    var park: Bool { network == nil }
}

struct HelperStatus: Decodable {
    let sessionID: UUID
    let generation: UUID?
    let state: String
    let message: String
    let clean: Bool
    var interface: String? = nil
    func confirms(_ command: HelperCommand, session: UUID) -> Bool {
        sessionID == session && generation == command.generation &&
            (command.park ? state == "parked" && clean : state == "ready")
    }
}

extension RuntimeIO {
    static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    static func write<T: Encodable>(_ message: T, to url: URL) throws {
        try secureWrite(JSONEncoder().encode(message), to: url)
    }
}
