import Foundation

/// A manual check of the same release metadata that accompanies the public DMG.
/// The app only offers a link to a fixed address. It never executes downloaded code.
public enum AppUpdate: Equatable, Sendable {
    case current
    case available(String)
    case requiresMacOS(String)

    public static let installer = URL(string: "https://fleetmonitor.io/downloads/Fleet-Monitor.dmg")!
    private static let manifest = URL(string: "https://fleetmonitor.io/app.json")!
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
        }
    }

    public static func check(version: String, build: Int) async throws -> Self {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: manifest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == manifest, http.mimeType == "application/json",
              http.expectedContentLength <= sizeLimit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < sizeLimit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try evaluate(data, version: version, build: build, os: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func evaluate(_ data: Data, version: String, build: Int, os: OperatingSystemVersion) throws -> Self {
        let info = try JSONDecoder().decode(Manifest.self, from: data)
        let update = info.download
        guard info.name == "Fleet Monitor", update.url == installer.absoluteString, update.notarized,
              build > 0, (update.buildNumber ?? 1) > 0 else { throw URLError(.badServerResponse) }

        let installed = try components(version)
        let latest = try components(update.version)
        let minimum = try components(update.minimumOS)
        let rebuild = installed == latest && (update.buildNumber ?? 0) > build
        guard installed.lexicographicallyPrecedes(latest) || rebuild else { return .current }
        if [os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(minimum) {
            return .requiresMacOS(update.minimumOS)
        }
        if rebuild, let number = update.buildNumber { return .available("\(update.version) (build \(number))") }
        return .available(update.version)
    }

    /// Compare numeric components so 1.10 follows 1.9, and 1.1 equals 1.1.0.
    private static func components(_ value: String) throws -> [Int] {
        guard value.wholeMatch(of: /[0-9]{1,9}(\.[0-9]{1,9}){0,2}/) != nil else {
            throw URLError(.cannotParseResponse)
        }
        let parts = value.split(separator: ".").compactMap { Int($0) }
        return parts + Array(repeating: 0, count: 3 - parts.count)
    }
}
