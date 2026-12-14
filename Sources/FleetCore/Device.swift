import Foundation

public struct Device: Identifiable, Equatable, Sendable {
    public enum Platform: String, Equatable, Sendable {
        case macOS
        case linux
        case windows
        case ios
        case android
        case other
    }

    public static let localID = "local"
    public let id: String
    public let name: String
    public let os: String
    public let address: String?
    public let dns: String?
    public let online: Bool
    public let lastSeen: Date?

    public init(id: String, name: String, os: String, address: String?,
                dns: String?, online: Bool, lastSeen: Date?) {
        self.id = id
        self.name = name
        self.os = os
        self.address = address
        self.dns = dns
        self.online = online
        self.lastSeen = lastSeen
    }

    public var local: Bool { id == Self.localID }

    public var platform: Platform {
        if local { return .macOS }
        switch os.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "macos", "darwin", "osx", "os x":
            return .macOS
        case "linux":
            return .linux
        case "windows", "win32", "windows_nt":
            return .windows
        case "ios", "ipados", "tvos", "watchos":
            return .ios
        case "android":
            return .android
        default:
            return .other
        }
    }

    public var supportsMetrics: Bool {
        switch platform {
        case .macOS, .linux, .windows: true
        case .ios, .android, .other: false
        }
    }

    public var canSample: Bool { local || (online && supportsMetrics && address != nil) }

    public static func thisMac(name: String = Host.current().localizedName ?? "This Mac") -> Device {
        Device(id: localID, name: name, os: "macOS", address: nil, dns: nil, online: true, lastSeen: nil)
    }
}

/// Exponential backoff policy for failed remote SSH sampling attempts.
public struct ReconnectBackoff: Equatable, Sendable {
    public enum FailureKind: Equatable, Sendable {
        case transient
        case configuration
    }

    public private(set) var failures: Int = 0
    public private(set) var nextAttempt: Date?

    public static let transientSchedule: [TimeInterval] = [15, 30, 60, 120, 300, 600]
    public static let configurationSchedule: [TimeInterval] = [60, 120, 300, 600, 900]

    public init() {}

    public func canAttempt(at now: Date) -> Bool {
        guard let nextAttempt else { return true }
        return now >= nextAttempt
    }

    public mutating func recordFailure(at now: Date, kind: FailureKind = .transient) {
        failures += 1
        let schedule = kind == .configuration ? Self.configurationSchedule : Self.transientSchedule
        let index = min(failures - 1, schedule.count - 1)
        nextAttempt = now.addingTimeInterval(schedule[index])
    }

    public mutating func reset() {
        failures = 0
        nextAttempt = nil
    }

    public static func classify(errorMessage: String) -> FailureKind {
        if errorMessage == "SSH access denied" || errorMessage == "Verify SSH host key" {
            return .configuration
        }
        return .transient
    }
}

public struct Tailnet: Decodable, Sendable {
    private struct Node: Decodable, Sendable {
        var ID: String
        var HostName: String?
        var DNSName: String?
        var OS: String?
        var TailscaleIPs: [String]?
        var Online: Bool
        var LastSeen: String?
        var Tags: [String]?

        func device(local: Bool, suffix: String?) -> Device? {
            let hostName = HostName ?? ""
            let os = OS ?? ""
            // Tailscale adds virtual Funnel ingress nodes to the peer map.
            if hostName.lowercased() == "funnel-ingress-node", os.isEmpty,
               Tags?.contains(where: { $0.lowercased() == "tag:ingress" }) == true {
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
            let name = hostName.isEmpty || hostName.lowercased() == "localhost"
                ? (label.isEmpty ? (os.isEmpty ? ID : os) : label)
                : hostName
            let date = LastSeen.flatMap { value -> Date? in
                guard !value.hasPrefix("0001") else { return nil }
                return try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)
            }
            return Device(id: local ? Device.localID : "peer-\(ID)", name: name, os: os,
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
