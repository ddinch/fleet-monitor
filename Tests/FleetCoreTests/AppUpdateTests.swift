import CryptoKit
import Darwin
import Foundation
import Testing
@testable import FleetCore

private let sampleDigest = String(repeating: "a", count: 64)

private func release(
    _ version: String,
    build: Int? = 4,
    os: String = "26.0",
    url: String = AppUpdate.installer.absoluteString,
    notarized: Bool = true,
    bytes: Int64? = 5_176_332,
    sha256: String? = sampleDigest,
    architectures: [String]? = ["arm64", "x86_64"]
) throws -> Data {
    var fields: [String: Any] = ["version": version, "minimumOS": os, "url": url, "notarized": notarized]
    fields["buildNumber"] = build
    fields["bytes"] = bytes
    fields["sha256"] = sha256
    fields["architectures"] = architectures
    return try JSONSerialization.data(withJSONObject: ["name": "Fleet Monitor", "download": fields])
}

private func evaluate(_ data: Data, installed: String = "1.1.1", build: Int = 4,
                      architecture: String = "arm64") throws -> AppUpdate {
    try AppUpdate.evaluate(
        data,
        version: installed,
        build: build,
        os: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0),
        architecture: architecture
    )
}

@Test func releaseOrderingPreventsDowngradesAndRecognizesRebuilds() throws {
    #expect(try evaluate(release("1.1.1")) == .current)
    #expect(try evaluate(release("1.1", build: nil)) == .current)
    #expect(try evaluate(release("1.1.0"), installed: "1.1") == .current)
    #expect(try evaluate(release("1.0", build: 99)) == .current)

    if case .available(let update) = try evaluate(release("1.1.1"), installed: "1.1") {
        #expect(update.version == "1.1.1")
        #expect(update.buildNumber == 4)
        #expect(update.displayVersion == "1.1.1")
        #expect(!update.isRebuild)
        #expect(update.bytes == 5_176_332)
        #expect(update.sha256 == sampleDigest)
    } else {
        Issue.record("Expected 1.1.1 to be available for 1.1")
    }

    if case .available(let update) = try evaluate(release("1.10"), installed: "1.9.9") {
        #expect(update.displayVersion == "1.10")
    } else {
        Issue.record("Expected 1.10 to follow 1.9.9")
    }

    if case .available(let rebuild) = try evaluate(release("1.1.1", build: 5)) {
        #expect(rebuild.isRebuild)
        #expect(rebuild.buildNumber == 5)
        #expect(rebuild.displayVersion == "1.1.1 (build 5)")
    } else {
        Issue.record("Expected rebuild 5 to be available for build 4")
    }
}

@Test func incompatibleUpdateRequiresNewerMacOS() throws {
    #expect(try evaluate(release("1.2", os: "26.1.1")) == .requiresMacOS("26.1.1"))
    if case .available(let update) = try evaluate(release("1.2", os: "26.1")) {
        #expect(update.version == "1.2")
    } else {
        Issue.record("Expected 1.2 to be compatible with macOS 26.1")
    }
}

@Test func invalidUpdateNeverClaimsSuccessOrOffersAnUntrustedDownload() throws {
    let cases: [Data] = [
        Data("{}".utf8),
        Data("<html>error</html>".utf8),
        try release("1.2-beta"),
        try release("1..3"),
        try release("1.0.0.1"),
        try release("1.2", build: 0),
        try release("2.0", url: "https://example.org/Fleet-Monitor.dmg"),
        try release("1.2", notarized: false),
        try release("2.0", os: "26.x"),
        try release("1.2", bytes: nil),
        try release("1.2", bytes: 0),
        try release("1.2", bytes: AppUpdate.maxInstallerBytes + 1),
        try release("1.2", sha256: nil),
        try release("1.2", sha256: "not-a-sha256"),
        try release("1.2", sha256: String(repeating: "g", count: 64)),
        try release("1.2", architectures: ["x86_64"]),
    ]
    for data in cases {
        #expect(throws: (any Error).self) { try evaluate(data, architecture: "arm64") }
    }
}

@Test func completedUpdateMarkerIsOneShotAndVersionChecked() throws {
    let suite = "FleetUpdateMarker-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    #expect(!AppUpdate.consumeCompletedUpdate(currentVersion: "1.2", currentBuild: 8, defaults: defaults))
    AppUpdate.recordCompletedUpdate(version: "1.2", build: 8, defaults: defaults)
    #expect(AppUpdate.consumeCompletedUpdate(currentVersion: "1.2", currentBuild: 8, defaults: defaults))
    #expect(!AppUpdate.consumeCompletedUpdate(currentVersion: "1.2", currentBuild: 8, defaults: defaults))

    AppUpdate.recordCompletedUpdate(version: "1.2", build: 8, defaults: defaults)
    #expect(!AppUpdate.consumeCompletedUpdate(currentVersion: "1.1.1", currentBuild: 4, defaults: defaults))
    #expect(!AppUpdate.consumeCompletedUpdate(currentVersion: "1.2", currentBuild: 8, defaults: defaults))
}

@Test func installEligibilityChecksBundlePathSymlinksAndPermissions() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "FleetEligibility-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "Locked").path)
        try? FileManager.default.removeItem(at: root)
    }

    if case .ineligible = AppUpdateInstaller.eligibility(for: root.appending(path: "FleetMonitor")) {
        // Expected for non-.app binary
    } else {
        Issue.record("Expected non-.app bundle to be ineligible")
    }

    let translocated = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/1234/d/Fleet Monitor.app")
    if case .ineligible(let reason) = AppUpdateInstaller.eligibility(for: translocated) {
        #expect(reason.contains("Applications"))
    } else {
        Issue.record("Expected translocated app to be ineligible")
    }

    let app = root.appending(path: "Fleet Monitor.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    #expect(AppUpdateInstaller.eligibility(for: app) == .eligible)

    let link = root.appending(path: "Linked.app")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
    if case .ineligible = AppUpdateInstaller.eligibility(for: link) {
        // Expected for symlinked bundle
    } else {
        Issue.record("Expected symlinked app to be ineligible")
    }

    let locked = root.appending(path: "Locked")
    let lockedApp = locked.appending(path: "Fleet Monitor.app")
    try FileManager.default.createDirectory(at: lockedApp, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
    if case .ineligible = AppUpdateInstaller.eligibility(for: lockedApp) {
        // Expected for read-only parent folder
    } else {
        Issue.record("Expected app in read-only parent to be ineligible")
    }
}

// MARK: - Local Loopback HTTP Test Server & Fixture Builders

private final class LoopbackHTTPServer: @unchecked Sendable {
    struct Response: Sendable {
        let status: String
        let headers: [(String, String)]
        let body: Data
    }

    private let fd: Int32
    let port: UInt16
    private let handler: @Sendable (String) -> Response
    private let queue = DispatchQueue(label: "FleetTests.LoopbackHTTP")
    private var stopped = false

    init(handler: @escaping @Sendable (String) -> Response) throws {
        self.handler = handler
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(sock, 8) == 0 else {
            Darwin.close(sock)
            throw POSIXError(.EIO)
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sock, $0, &len)
            }
        }
        self.fd = sock
        self.port = UInt16(bigEndian: actual.sin_port)

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func url(path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func stop() {
        stopped = true
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    deinit {
        if !stopped { stop() }
    }

    private func acceptLoop() {
        while !stopped {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(fd, $0, &clientLen)
                }
            }
            guard client >= 0 else { break }
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.read(client, &buf, buf.count)
            let requestLine = n > 0 ? String(decoding: buf[..<n], as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? "" : ""
            let parts = requestLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let response = handler(path)

            var headerText = "HTTP/1.1 \(response.status)\r\nConnection: close\r\n"
            for (k, v) in response.headers {
                headerText += "\(k): \(v)\r\n"
            }
            headerText += "\r\n"
            var payload = Data(headerText.utf8)
            payload.append(response.body)

            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < payload.count {
                    let written = Darwin.write(client, base.advanced(by: offset), payload.count - offset)
                    if written <= 0 { break }
                    offset += written
                }
            }
            Darwin.close(client)
        }
    }
}

private func buildSignedTestApp(
    at appURL: URL,
    bundleID: String = "io.github.ddinch.fleetmonitor",
    version: String,
    build: Int,
    minimumOS: String = "26.0",
    sign: Bool = true
) throws {
    let contents = appURL.appending(path: "Contents")
    let macos = contents.appending(path: "MacOS")
    try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)

    let plist: [String: Any] = [
        "CFBundleIdentifier": bundleID,
        "CFBundleName": "Fleet Monitor",
        "CFBundleExecutable": "FleetMonitor",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": String(build),
        "LSMinimumSystemVersion": minimumOS,
    ]
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: contents.appending(path: "Info.plist"))

    // Copy a tiny signed native system Mach-O binary (/usr/bin/true) so Bundle.executableArchitectures
    // and Security.framework code-signing checks exercise a genuine native executable.
    let execURL = macos.appending(path: "FleetMonitor")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: execURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

    if sign {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["--force", "--sign", "-", appURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
    }
}

private func buildTestDMG(containing appURL: URL, output dmgURL: URL) throws -> (bytes: Int64, sha256: String) {
    let stage = dmgURL.deletingLastPathComponent().appending(path: "dmg-src-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: stage) }
    try FileManager.default.copyItem(at: appURL, to: stage.appending(path: appURL.lastPathComponent))

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    proc.arguments = ["create", "-volname", "Fleet Monitor", "-srcfolder", stage.path, "-ov", "-format", "UDZO", dmgURL.path]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)

    let data = try Data(contentsOf: dmgURL)
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return (Int64(data.count), digest)
}

@Test func endToEndUpdateDownloadsVerifiesReplacesAndRecordsCompletion() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "FleetUpdateE2E-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let installedApp = root.appending(path: "Fleet Monitor.app")
    try buildSignedTestApp(at: installedApp, version: "1.1.1", build: 4)

    let candidateApp = root.appending(path: "Candidate/Fleet Monitor.app")
    try buildSignedTestApp(at: candidateApp, version: "1.2", build: 8)

    let dmgURL = root.appending(path: "Fleet-Monitor.dmg")
    let (dmgBytes, dmgSHA) = try buildTestDMG(containing: candidateApp, output: dmgURL)
    let dmgData = try Data(contentsOf: dmgURL)

    let serverRef = try LoopbackHTTPServer { path in
        if path == "/Fleet-Monitor.dmg" {
            return .init(
                status: "200 OK",
                headers: [
                    ("Content-Type", "application/x-apple-diskimage"),
                    ("Content-Length", "\(dmgData.count)"),
                ],
                body: dmgData
            )
        }
        return .init(status: "404 Not Found", headers: [("Content-Length", "0")], body: Data())
    }
    defer { serverRef.stop() }

    let dmgDownloadURL = serverRef.url(path: "/Fleet-Monitor.dmg")
    let manifestData = try release("1.2", build: 8, os: "26.0", url: dmgDownloadURL.absoluteString,
                                   notarized: true, bytes: dmgBytes, sha256: dmgSHA)

    let manifestServer = try LoopbackHTTPServer { path in
        if path == "/app.json" {
            return .init(
                status: "200 OK",
                headers: [
                    ("Content-Type", "application/json"),
                    ("Content-Length", "\(manifestData.count)"),
                ],
                body: manifestData
            )
        }
        return .init(status: "404 Not Found", headers: [("Content-Length", "0")], body: Data())
    }
    defer { manifestServer.stop() }

    let checked = try await AppUpdate.check(
        version: "1.1.1",
        build: 4,
        manifestURL: manifestServer.url(path: "/app.json"),
        expectedInstaller: dmgDownloadURL
    )
    guard case .available(let update) = checked else {
        Issue.record("Expected update 1.2 to be available")
        return
    }

    let testPolicy = AppUpdateInstaller.Policy(
        bundleIdentifier: "io.github.ddinch.fleetmonitor",
        executableName: "FleetMonitor",
        appBundleName: "Fleet Monitor.app",
        teamIdentifier: nil,
        codeRequirement: nil,
        requireHardenedRuntime: false,
        assessDiskImageNotarization: false
    )

    let suite = "FleetUpdateE2E-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _stages = [AppUpdateInstaller.Stage]()
        private var _pausedBeforeReplace = false
        private var _relaunchedURL: URL?

        func addStage(_ stage: AppUpdateInstaller.Stage) { lock.withLock { _stages.append(stage) } }
        func markPaused() { lock.withLock { _pausedBeforeReplace = true } }
        func markRelaunched(_ url: URL) { lock.withLock { _relaunchedURL = url } }

        var stages: [AppUpdateInstaller.Stage] { lock.withLock { _stages } }
        var pausedBeforeReplace: Bool { lock.withLock { _pausedBeforeReplace } }
        var relaunchedURL: URL? { lock.withLock { _relaunchedURL } }
    }
    let recorder = Recorder()

    try await AppUpdateInstaller.install(
        update,
        installedVersion: "1.1.1",
        installedBuild: 4,
        targetBundleURL: installedApp,
        policy: testPolicy,
        osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0),
        defaults: defaults,
        onStage: { stage in
            recorder.addStage(stage)
        },
        beforeReplace: {
            recorder.markPaused()
        },
        relaunchAndTerminate: { url in
            recorder.markRelaunched(url)
        }
    )

    #expect(recorder.pausedBeforeReplace)
    #expect(recorder.relaunchedURL == installedApp)
    #expect(recorder.stages.contains(.verifying))
    #expect(recorder.stages.contains(.installing))
    #expect(recorder.stages.contains(.downloading(received: dmgBytes, total: dmgBytes)))
    #expect(AppUpdate.consumeCompletedUpdate(currentVersion: "1.2", currentBuild: 8, defaults: defaults))

    let replacedPlistData = try Data(contentsOf: installedApp.appending(path: "Contents/Info.plist"))
    let replacedPlist = try #require(PropertyListSerialization.propertyList(from: replacedPlistData, format: nil) as? [String: Any])
    #expect(replacedPlist["CFBundleShortVersionString"] as? String == "1.2")
    #expect(replacedPlist["CFBundleVersion"] as? String == "8")
}

@Test func tamperedChecksumRedirectOversizeAndUntrustedSignatureAreRejectedWithoutTouchingApp() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "FleetUpdateReject-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let installedApp = root.appending(path: "Fleet Monitor.app")
    try buildSignedTestApp(at: installedApp, version: "1.1.1", build: 4)

    let candidateApp = root.appending(path: "Candidate/Fleet Monitor.app")
    try buildSignedTestApp(at: candidateApp, version: "1.2", build: 8)
    let dmgURL = root.appending(path: "Fleet-Monitor.dmg")
    let (dmgBytes, dmgSHA) = try buildTestDMG(containing: candidateApp, output: dmgURL)
    let dmgData = try Data(contentsOf: dmgURL)

    let server = try LoopbackHTTPServer { path in
        switch path {
        case "/Fleet-Monitor.dmg":
            return .init(status: "200 OK", headers: [("Content-Length", "\(dmgData.count)")], body: dmgData)
        case "/redirect.dmg":
            return .init(status: "302 Found", headers: [("Location", "/Fleet-Monitor.dmg"), ("Content-Length", "0")], body: Data())
        case "/oversize.dmg":
            let extra = dmgData + Data(repeating: 0x42, count: 1024)
            return .init(status: "200 OK", headers: [], body: extra)
        default:
            return .init(status: "404 Not Found", headers: [("Content-Length", "0")], body: Data())
        }
    }
    defer { server.stop() }

    let relaxedPolicy = AppUpdateInstaller.Policy(
        bundleIdentifier: "io.github.ddinch.fleetmonitor",
        executableName: "FleetMonitor",
        appBundleName: "Fleet Monitor.app",
        teamIdentifier: nil,
        codeRequirement: nil,
        requireHardenedRuntime: false,
        assessDiskImageNotarization: false
    )

    let suite = "FleetUpdateReject-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    func runInstall(_ rel: AppUpdate.Release, policy: AppUpdateInstaller.Policy = relaxedPolicy) async throws {
        try await AppUpdateInstaller.install(
            rel,
            installedVersion: "1.1.1",
            installedBuild: 4,
            targetBundleURL: installedApp,
            policy: policy,
            osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0),
            defaults: defaults,
            onStage: { _ in },
            beforeReplace: { Issue.record("beforeReplace must never run for a rejected update") },
            relaunchAndTerminate: { _ in Issue.record("relaunchAndTerminate must never run for a rejected update") }
        )
    }

    // 1. Checksum mismatch
    let badHash = AppUpdate.Release(version: "1.2", buildNumber: 8, minimumOS: "26.0",
                                    url: server.url(path: "/Fleet-Monitor.dmg"),
                                    bytes: dmgBytes, sha256: String(repeating: "0", count: 64), isRebuild: false)
    await #expect(throws: AppUpdateInstaller.Failure.self) { try await runInstall(badHash) }

    // 2. HTTP redirect refused
    let redirect = AppUpdate.Release(version: "1.2", buildNumber: 8, minimumOS: "26.0",
                                     url: server.url(path: "/redirect.dmg"),
                                     bytes: dmgBytes, sha256: dmgSHA, isRebuild: false)
    await #expect(throws: AppUpdateInstaller.Failure.downloadFailed) { try await runInstall(redirect) }

    // 3. Oversized body aborted mid-stream
    let oversize = AppUpdate.Release(version: "1.2", buildNumber: 8, minimumOS: "26.0",
                                     url: server.url(path: "/oversize.dmg"),
                                     bytes: dmgBytes, sha256: dmgSHA, isRebuild: false)
    await #expect(throws: AppUpdateInstaller.Failure.self) { try await runInstall(oversize) }

    // 4. Production policy rejects ad-hoc signed app (requires Developer ID team EAR68LZM3V & Hardened Runtime)
    let adHoc = AppUpdate.Release(version: "1.2", buildNumber: 8, minimumOS: "26.0",
                                  url: server.url(path: "/Fleet-Monitor.dmg"),
                                  bytes: dmgBytes, sha256: dmgSHA, isRebuild: false)
    let prodCodeOnly = AppUpdateInstaller.Policy(
        bundleIdentifier: AppUpdateInstaller.Policy.production.bundleIdentifier,
        executableName: AppUpdateInstaller.Policy.production.executableName,
        appBundleName: AppUpdateInstaller.Policy.production.appBundleName,
        teamIdentifier: AppUpdateInstaller.Policy.production.teamIdentifier,
        codeRequirement: AppUpdateInstaller.Policy.production.codeRequirement,
        requireHardenedRuntime: true,
        assessDiskImageNotarization: false
    )
    await #expect(throws: AppUpdateInstaller.Failure.self) { try await runInstall(adHoc, policy: prodCodeOnly) }

    // 5. Wrong bundle version inside DMG rejected
    let wrongVersion = AppUpdate.Release(version: "1.3", buildNumber: 9, minimumOS: "26.0",
                                         url: server.url(path: "/Fleet-Monitor.dmg"),
                                         bytes: dmgBytes, sha256: dmgSHA, isRebuild: false)
    await #expect(throws: AppUpdateInstaller.Failure.self) { try await runInstall(wrongVersion) }

    // Original installed app must remain untouched at 1.1.1 build 4.
    let plistData = try Data(contentsOf: installedApp.appending(path: "Contents/Info.plist"))
    let plist = try #require(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
    #expect(plist["CFBundleShortVersionString"] as? String == "1.1.1")
    #expect(plist["CFBundleVersion"] as? String == "4")
}

@Test func cancellingDownloadMidStreamStopsPromptlyAndLeavesInstalledAppUntouched() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "FleetUpdateCancel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let installedApp = root.appending(path: "Fleet Monitor.app")
    try buildSignedTestApp(at: installedApp, version: "1.1.1", build: 4)

    // Slow loopback endpoint that sends headers and stalls so Task.cancel() hits mid-download.
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    #expect(fd >= 0)
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    #expect(bound == 0)
    #expect(Darwin.listen(fd, 4) == 0)
    var actual = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.getsockname(fd, $0, &len)
        }
    }
    let port = UInt16(bigEndian: actual.sin_port)
    let queue = DispatchQueue(label: "FleetTests.StallServer")
    queue.async {
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let client = withUnsafeMutablePointer(to: &clientAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(fd, $0, &clientLen)
            }
        }
        guard client >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 1024)
        _ = Darwin.read(client, &buf, buf.count)
        let partial = Data("HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\nhello".utf8)
        partial.withUnsafeBytes { raw in
            if let base = raw.baseAddress { _ = Darwin.write(client, base, partial.count) }
        }
        Thread.sleep(forTimeInterval: 3)
        Darwin.close(client)
    }
    defer {
        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }

    let release = AppUpdate.Release(
        version: "1.2", buildNumber: 8, minimumOS: "26.0",
        url: URL(string: "http://127.0.0.1:\(port)/Fleet-Monitor.dmg")!,
        bytes: 1_000_000, sha256: sampleDigest, isRebuild: false
    )
    let suite = "FleetUpdateCancel-\(UUID().uuidString)"
    defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

    let task = Task {
        let taskDefaults = try #require(UserDefaults(suiteName: suite))
        try await AppUpdateInstaller.install(
            release,
            installedVersion: "1.1.1",
            installedBuild: 4,
            targetBundleURL: installedApp,
            policy: .production,
            osVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 1, patchVersion: 0),
            defaults: taskDefaults,
            onStage: { _ in },
            beforeReplace: { Issue.record("beforeReplace must not run when cancelled") },
            relaunchAndTerminate: { _ in Issue.record("relaunchAndTerminate must not run when cancelled") }
        )
    }
    try await Task.sleep(for: .milliseconds(150))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}
