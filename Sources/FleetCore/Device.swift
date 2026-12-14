import Foundation

public struct Device: Identifiable, Equatable, Sendable {
    public static let localID = "local"
    public let id: String
    public let name: String
    public let os: String
    public let address: String?
    public let dns: String?
    public let online: Bool
    public let lastSeen: Date?

    public var local: Bool { id == Self.localID }
    public var supportsMetrics: Bool { local || os == "macOS" || os == "linux" }
    public var canSample: Bool { local || (online && supportsMetrics && address != nil) }

    public static func thisMac(name: String = Host.current().localizedName ?? "This Mac") -> Device {
        Device(id: localID, name: name, os: "macOS", address: nil, dns: nil, online: true, lastSeen: nil)
    }
}

public struct Tailnet: Decodable, Sendable {
    private struct Node: Decodable, Sendable {
        var ID: String
        var HostName: String
        var DNSName: String?
        var OS: String
        var TailscaleIPs: [String]?
        var Online: Bool
        var LastSeen: String?
        var Tags: [String]?

        func device(local: Bool, suffix: String?) -> Device? {
            // Tailscale adds virtual Funnel ingress nodes to the peer map.
            if HostName == "funnel-ingress-node", OS.isEmpty, Tags?.contains("tag:ingress") == true {
                return nil
            }
            let domain = DNSName?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
            let label = String(domain.prefix { $0 != "." })
            let safeName = !label.isEmpty && label.utf8.count <= 63 &&
                label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 } &&
                !label.hasPrefix("-") && !label.hasSuffix("-")
            let dns = safeName && suffix.map({ domain == "\(label).\($0.lowercased())" }) == true &&
                domain.hasSuffix(".ts.net") && domain.utf8.allSatisfy {
                    (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46
                } ? domain : nil
            let address = TailscaleIPs?.first(where: Self.isTailnetAddress)
            let name = HostName.isEmpty || HostName == "localhost" ? (label.isEmpty ? OS : label) : HostName
            let date = LastSeen.flatMap { value -> Date? in
                guard !value.hasPrefix("0001") else { return nil }
                return try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)
            }
            return Device(id: local ? Device.localID : "peer-\(ID)", name: name, os: OS,
                          address: address, dns: dns, online: local || Online, lastSeen: date)
        }

        private static func isTailnetAddress(_ ip: String) -> Bool {
            var v4 = in_addr()
            if inet_pton(AF_INET, ip, &v4) == 1 {
                return UInt32(bigEndian: v4.s_addr) >> 22 == 0x191  // 100.64.0.0/10
            }
            var v6 = in6_addr()
            return ip.lowercased().hasPrefix("fd7a:115c:a1e0:") && inet_pton(AF_INET6, ip, &v6) == 1
        }
    }

    private let BackendState: String
    private let current: Node?
    private let Peer: [String: Node]?
    private let MagicDNSSuffix: String?
    private enum CodingKeys: String, CodingKey {
        case BackendState, current = "Self", Peer, MagicDNSSuffix
    }

    public var devices: [Device]? {
        guard BackendState == "Running", let me = current?.device(local: true, suffix: MagicDNSSuffix) else {
            return nil
        }
        let others = (Peer ?? [:]).values.compactMap { $0.device(local: false, suffix: MagicDNSSuffix) }
        return [me] + others.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
