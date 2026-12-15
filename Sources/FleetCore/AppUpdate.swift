import Foundation

/// Release check against the same public metadata that accompanies Fleet Monitor's DMG.
/// Checks run only when requested by the user and never follow cross-host redirects.
public enum AppUpdate: Equatable, Sendable {
    public struct Release: Equatable, Sendable {
        public let version: String
        public let buildNumber: Int
        public let minimumOS: String
        public let url: URL
        public let bytes: Int64
        public let sha256: String
        public let isRebuild: Bool

        public init(version: String, buildNumber: Int, minimumOS: String,
                    url: URL, bytes: Int64, sha256: String, isRebuild: Bool) {
            self.version = version
            self.buildNumber = buildNumber
            self.minimumOS = minimumOS
            self.url = url
            self.bytes = bytes
            self.sha256 = sha256
            self.isRebuild = isRebuild
        }

        public var displayVersion: String {
            isRebuild ? "\(version) (build \(buildNumber))" : version
        }

        public var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
    }

    case current
    case available(Release)
    case requiresMacOS(String)

    public static let installer = URL(string: "https://fleetmonitor.io/downloads/Fleet-Monitor.dmg")!
    public static let manifest = URL(string: "https://fleetmonitor.io/app.json")!
    public static let maxInstallerBytes: Int64 = 64 * 1024 * 1024
    static let completedUpdateKey = "completedAppUpdate"
    private static let sizeLimit = 64 * 1024

    private struct Manifest: Decodable {
        let name: String
        let download: Download

        struct Download: Decodable {
            let url: String
            let version: String
            let buildNumber: Int?
            let minimumOS: String
            let notarized: Bool
            let bytes: Int64?
            let sha256: String?
            let architectures: [String]?
        }
    }

    static var currentArchitecture: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    public static func check(version: String, build: Int) async throws -> Self {
        try await check(version: version, build: build, manifestURL: manifest, expectedInstaller: installer)
    }

    static func check(version: String, build: Int, manifestURL: URL, expectedInstaller: URL) async throws -> Self {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: manifestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == manifestURL, http.mimeType == "application/json",
              http.expectedContentLength <= sizeLimit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < sizeLimit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try evaluate(data, version: version, build: build,
                            os: ProcessInfo.processInfo.operatingSystemVersion,
                            expectedInstaller: expectedInstaller)
    }

    static func evaluate(_ data: Data, version: String, build: Int, os: OperatingSystemVersion,
                         expectedInstaller: URL = installer,
                         architecture: String = currentArchitecture) throws -> Self {
        let info = try JSONDecoder().decode(Manifest.self, from: data)
        let update = info.download
        guard info.name == "Fleet Monitor",
              update.url == expectedInstaller.absoluteString,
              update.notarized,
              build > 0,
              let latestBuild = update.buildNumber.map({ $0 }) ?? Optional(1),
              latestBuild > 0,
              let bytes = update.bytes, (1...maxInstallerBytes).contains(bytes),
              let rawDigest = update.sha256,
              rawDigest.wholeMatch(of: /[0-9a-fA-F]{64}/) != nil
        else { throw URLError(.badServerResponse) }

        if let architectures = update.architectures, !architectures.contains(architecture) {
            throw URLError(.badServerResponse)
        }

        let installed = try components(version)
        let latest = try components(update.version)
        let minimum = try components(update.minimumOS)
        let rebuild = installed == latest && (update.buildNumber ?? 0) > build
        guard installed.lexicographicallyPrecedes(latest) || rebuild else { return .current }
        if [os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(minimum) {
            return .requiresMacOS(update.minimumOS)
        }
        let release = Release(
            version: update.version,
            buildNumber: latestBuild,
            minimumOS: update.minimumOS,
            url: expectedInstaller,
            bytes: bytes,
            sha256: rawDigest.lowercased(),
            isRebuild: rebuild
        )
        return .available(release)
    }

    public static func recordCompletedUpdate(version: String, build: Int, defaults: UserDefaults = .standard) {
        defaults.set("\(version)|\(build)", forKey: completedUpdateKey)
        defaults.synchronize()
    }

    public static func consumeCompletedUpdate(currentVersion: String, currentBuild: Int?,
                                              defaults: UserDefaults = .standard) -> Bool {
        guard let marker = defaults.string(forKey: completedUpdateKey) else { return false }
        defaults.removeObject(forKey: completedUpdateKey)
        guard let currentBuild else { return false }
        return marker == "\(currentVersion)|\(currentBuild)"
    }

    static func isNewer(version candidateVersion: String, build candidateBuild: Int,
                        than installedVersion: String, build installedBuild: Int) throws -> Bool {
        guard candidateBuild > 0, installedBuild > 0 else { return false }
        let installed = try components(installedVersion)
        let candidate = try components(candidateVersion)
        if installed.lexicographicallyPrecedes(candidate) { return true }
        return installed == candidate && candidateBuild > installedBuild
    }

    static func isCompatible(minimumOS: String, with os: OperatingSystemVersion) throws -> Bool {
        let minimum = try components(minimumOS)
        return ![os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(minimum)
    }

    /// Compare numeric components so 1.10 follows 1.9, and 1.1 equals 1.1.0.
    static func components(_ value: String) throws -> [Int] {
        guard value.wholeMatch(of: /[0-9]{1,9}(\.[0-9]{1,9}){0,2}/) != nil else {
            throw URLError(.cannotParseResponse)
        }
        let parts = value.split(separator: ".").compactMap { Int($0) }
        return parts + Array(repeating: 0, count: 3 - parts.count)
    }
}

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
