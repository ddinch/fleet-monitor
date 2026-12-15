import CryptoKit
import Foundation
import Security

/// Downloads, verifies, atomically replaces, and relaunches Fleet Monitor in place
/// using only system frameworks and signed/notarized disk images.
public enum AppUpdateInstaller {
    public enum Eligibility: Equatable, Sendable {
        case eligible
        case ineligible(String)
    }

    public enum Stage: Equatable, Sendable {
        case downloading(received: Int64, total: Int64)
        case verifying
        case installing
    }

    public enum Failure: Error, Equatable, Sendable {
        case ineligible(String)
        case downloadFailed
        case verificationFailed(String)
        case installFailed(String)

        public var message: String {
            switch self {
            case .ineligible(let reason): reason
            case .downloadFailed: "Couldn’t download the update. Check your connection and try again."
            case .verificationFailed(let detail): detail
            case .installFailed(let detail): detail
            }
        }
    }

    struct Policy: Sendable {
        let bundleIdentifier: String
        let executableName: String
        let appBundleName: String
        let teamIdentifier: String?
        let codeRequirement: String?
        let requireHardenedRuntime: Bool
        let assessDiskImageNotarization: Bool

        static let production = Policy(
            bundleIdentifier: "io.github.ddinch.fleetmonitor",
            executableName: "FleetMonitor",
            appBundleName: "Fleet Monitor.app",
            teamIdentifier: "EAR68LZM3V",
            codeRequirement: #"identifier "io.github.ddinch.fleetmonitor" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = EAR68LZM3V"#,
            requireHardenedRuntime: true,
            assessDiskImageNotarization: true
        )
    }

    public static func eligibility(for bundleURL: URL = Bundle.main.bundleURL) -> Eligibility {
        guard bundleURL.pathExtension == "app" else {
            return .ineligible("Automatic updates are available from the installed Fleet Monitor app.")
        }
        let path = bundleURL.path
        if path.contains("/AppTranslocation/") {
            return .ineligible("Move Fleet Monitor to Applications to update automatically.")
        }
        if let values = try? bundleURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .volumeIsReadOnlyKey]) {
            if values.isSymbolicLink == true || values.isDirectory != true {
                return .ineligible("This copy of Fleet Monitor can’t be replaced automatically.")
            }
            if values.volumeIsReadOnly == true {
                return .ineligible("Move Fleet Monitor out of the disk image into Applications to update automatically.")
            }
        }
        let parent = bundleURL.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: path) else {
            return .ineligible("Your account doesn’t have permission to replace Fleet Monitor here. Download the disk image to update manually.")
        }
        return .eligible
    }

    /// Full interactive update flow: download -> SHA-256 -> notarization -> mount -> extract ->
    /// code signature & version checks -> flush/pause -> atomic swap -> detached relaunch -> terminate.
    public static func install(
        _ release: AppUpdate.Release,
        installedVersion: String,
        installedBuild: Int,
        targetBundleURL: URL = Bundle.main.bundleURL,
        onStage: @escaping @Sendable (Stage) -> Void,
        beforeReplace: @escaping @Sendable () async -> Void,
        relaunchAndTerminate: @escaping @Sendable (URL) async throws -> Void
    ) async throws {
        try await install(
            release,
            installedVersion: installedVersion,
            installedBuild: installedBuild,
            targetBundleURL: targetBundleURL,
            policy: .production,
            osVersion: ProcessInfo.processInfo.operatingSystemVersion,
            defaults: .standard,
            onStage: onStage,
            beforeReplace: beforeReplace,
            relaunchAndTerminate: relaunchAndTerminate
        )
    }

    static func install(
        _ release: AppUpdate.Release,
        installedVersion: String,
        installedBuild: Int,
        targetBundleURL: URL,
        policy: Policy,
        osVersion: OperatingSystemVersion,
        defaults: UserDefaults,
        onStage: @escaping @Sendable (Stage) -> Void,
        beforeReplace: @escaping @Sendable () async -> Void,
        relaunchAndTerminate: @escaping @Sendable (URL) async throws -> Void
    ) async throws {
        if case .ineligible(let reason) = eligibility(for: targetBundleURL) {
            throw Failure.ineligible(reason)
        }
        guard (try? AppUpdate.isNewer(version: release.version, build: release.buildNumber,
                                      than: installedVersion, build: installedBuild)) == true else {
            throw Failure.verificationFailed("This release isn’t newer than the installed copy.")
        }
        guard (try? AppUpdate.isCompatible(minimumOS: release.minimumOS, with: osVersion)) == true else {
            throw Failure.verificationFailed("This release requires macOS \(release.minimumOS) or later.")
        }

        let workspace: URL
        do {
            workspace = try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: targetBundleURL,
                create: true
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspace.path)
        } catch {
            throw Failure.installFailed("Couldn’t prepare a temporary folder for the update.")
        }
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dmgURL = workspace.appending(path: "Fleet-Monitor.dmg")
        let mountPoint = workspace.appending(path: "Mount", directoryHint: .isDirectory)
        let stagedAppURL = workspace.appending(path: policy.appBundleName, directoryHint: .isDirectory)

        // 1. Download with exact byte bound and streaming SHA-256 verification.
        onStage(.downloading(received: 0, total: release.bytes))
        try await downloadVerified(from: release.url, to: dmgURL,
                                   expectedBytes: release.bytes, expectedSHA256: release.sha256) { received in
            onStage(.downloading(received: received, total: release.bytes))
        }
        try Task.checkCancellation()

        // 2. Verify DMG notarization (if required), mount read-only, and extract the .app bundle.
        onStage(.verifying)
        if policy.assessDiskImageNotarization {
            try await assessDiskImage(at: dmgURL)
        }
        try Task.checkCancellation()
        try await extractApp(from: dmgURL, mountPoint: mountPoint, appName: policy.appBundleName, to: stagedAppURL)
        try Task.checkCancellation()

        // 3. Cryptographically verify the staged .app bundle and its Info.plist metadata.
        try verifyStagedApp(at: stagedAppURL, release: release,
                            installedVersion: installedVersion, installedBuild: installedBuild,
                            policy: policy, osVersion: osVersion)
        try Task.checkCancellation()

        // 4. Flush history, close SSH connections, and atomically replace the bundle on disk.
        onStage(.installing)
        await beforeReplace()

        guard case .eligible = eligibility(for: targetBundleURL) else {
            throw Failure.installFailed("Fleet Monitor is no longer writable at its current location.")
        }
        do {
            _ = try FileManager.default.replaceItemAt(
                targetBundleURL,
                withItemAt: stagedAppURL,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
        } catch {
            throw Failure.installFailed("Couldn’t replace Fleet Monitor. Close other copies and try again, or download the disk image manually.")
        }

        // Remove the downloaded DMG and staging folder before exiting.
        try? FileManager.default.removeItem(at: workspace)
        AppUpdate.recordCompletedUpdate(version: release.version, build: release.buildNumber, defaults: defaults)

        try await relaunchAndTerminate(targetBundleURL)
    }

    /// Spawns a detached helper that waits for this process PID to exit (respecting
    /// `LSMultipleInstancesProhibited`) and then opens the updated app via LaunchServices.
    public static func spawnRelauncher(for appURL: URL, waitingFor pid: pid_t = ProcessInfo.processInfo.processIdentifier) throws {
        let script = #"""
        trap "" HUP
        pid="$1"
        app="$2"
        i=0
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 200 ]; do
            sleep 0.05
            i=$((i + 1))
        done
        sleep 0.15
        exec /usr/bin/open "$app"
        """#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "fleet-relaunch", String(pid), appURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    // MARK: - Download & SHA-256

    static func downloadVerified(
        from url: URL,
        to destination: URL,
        expectedBytes: Int64,
        expectedSHA256: String,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]),
              let handle = FileHandle(forWritingAtPath: destination.path) else {
            throw Failure.installFailed("Couldn’t create the temporary download file.")
        }

        final class DownloadBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private let expectedURL: URL
            private let expectedBytes: Int64
            private let expectedSHA256: String
            private let handle: FileHandle
            private let onProgress: @Sendable (Int64) -> Void
            private var hasher = SHA256()
            private var received: Int64 = 0
            private var lastReportedBytes: Int64 = 0
            private var lastReportTime = ContinuousClock.now
            private var failure: Error?
            private var continuation: CheckedContinuation<Void, Error>?
            private var task: URLSessionDataTask?
            private var finished = false
            private var cancelled = false

            init(expectedURL: URL, expectedBytes: Int64, expectedSHA256: String,
                 handle: FileHandle, onProgress: @escaping @Sendable (Int64) -> Void) {
                self.expectedURL = expectedURL
                self.expectedBytes = expectedBytes
                self.expectedSHA256 = expectedSHA256
                self.handle = handle
                self.onProgress = onProgress
            }

            func start(task: URLSessionDataTask, continuation: CheckedContinuation<Void, Error>) {
                lock.lock()
                self.task = task
                self.continuation = continuation
                let alreadyCancelled = cancelled
                lock.unlock()
                if alreadyCancelled {
                    task.cancel()
                    finish(throwing: CancellationError())
                } else {
                    task.resume()
                }
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let currentTask = task
                lock.unlock()
                currentTask?.cancel()
                finish(throwing: CancellationError())
            }

            private func fail(_ error: Error, task: URLSessionTask) {
                lock.lock()
                if failure == nil { failure = error }
                lock.unlock()
                task.cancel()
            }

            private func finish(throwing error: Error?) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let cont = continuation
                continuation = nil
                task = nil
                try? handle.close()
                lock.unlock()

                if let error {
                    cont?.resume(throwing: error)
                } else {
                    cont?.resume()
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask,
                            willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest,
                            completionHandler: @escaping (URLRequest?) -> Void) {
                completionHandler(nil)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                            didReceive response: URLResponse,
                            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url == expectedURL else {
                    fail(Failure.downloadFailed, task: dataTask)
                    completionHandler(.cancel)
                    return
                }
                if http.expectedContentLength > 0, http.expectedContentLength != expectedBytes {
                    fail(Failure.verificationFailed("The download size didn’t match the release metadata."), task: dataTask)
                    completionHandler(.cancel)
                    return
                }
                completionHandler(.allow)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                guard !data.isEmpty else { return }
                let nextCount = received + Int64(data.count)
                if nextCount > expectedBytes {
                    fail(Failure.verificationFailed("The downloaded file was larger than expected."), task: dataTask)
                    return
                }
                lock.lock()
                let active = !finished && !cancelled
                var writeFailed = false
                if active {
                    do {
                        try handle.write(contentsOf: data)
                    } catch {
                        writeFailed = true
                    }
                }
                lock.unlock()
                guard active else { return }
                if writeFailed {
                    fail(Failure.installFailed("Couldn’t write the downloaded update to disk."), task: dataTask)
                    return
                }
                hasher.update(data: data)
                received = nextCount
                let now = ContinuousClock.now
                if received == expectedBytes || received - lastReportedBytes >= 65_536 || now - lastReportTime >= .milliseconds(100) {
                    lastReportedBytes = received
                    lastReportTime = now
                    onProgress(received)
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                lock.lock()
                let recordedFailure = failure
                let wasCancelled = cancelled
                lock.unlock()

                if wasCancelled {
                    finish(throwing: CancellationError())
                    return
                }
                if let recordedFailure {
                    finish(throwing: recordedFailure)
                    return
                }
                if error != nil {
                    finish(throwing: Failure.downloadFailed)
                    return
                }
                guard received == expectedBytes else {
                    finish(throwing: Failure.verificationFailed("The downloaded update was incomplete."))
                    return
                }
                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard digest == expectedSHA256 else {
                    finish(throwing: Failure.verificationFailed("The downloaded installer didn’t match the expected checksum."))
                    return
                }
                onProgress(received)
                finish(throwing: nil)
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 180

        let queue = OperationQueue()
        queue.name = "FleetMonitor.UpdateDownload"
        queue.maxConcurrentOperationCount = 1

        let bridge = DownloadBridge(
            expectedURL: url,
            expectedBytes: expectedBytes,
            expectedSHA256: expectedSHA256,
            handle: handle,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: bridge, delegateQueue: queue)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/x-apple-diskimage, application/octet-stream", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                bridge.start(task: task, continuation: continuation)
            }
        } onCancel: {
            bridge.cancel()
        }
    }

    // MARK: - DMG Verification, Mounting, and Extraction

    static func assessDiskImage(at dmgURL: URL) async throws {
        do {
            _ = try await Discovery.runCommand(
                path: "/usr/sbin/spctl",
                arguments: ["--assess", "--type", "open", "--context", "context:primary-signature", dmgURL.path],
                timeout: 15,
                maxBytes: 16_384
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.verificationFailed("macOS Gatekeeper couldn’t verify the disk image’s notarization.")
        }
    }

    static func extractApp(from dmgURL: URL, mountPoint: URL, appName: String, to stagedAppURL: URL) async throws {
        let attachData: Data
        do {
            attachData = try await Discovery.runCommand(
                path: "/usr/sbin/diskutil",
                arguments: [
                    "image", "attach",
                    "--readOnly", "--nobrowse",
                    "--mountOptions", "noowners,nosuid,nodev",
                    "--mountPoint", mountPoint.path,
                    dmgURL.path
                ],
                timeout: 30,
                maxBytes: 65_536
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.verificationFailed("Couldn’t open the downloaded disk image.")
        }

        let attachOutput = String(decoding: attachData, as: UTF8.self)
        let deviceNode = attachOutput
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let first = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.map(String.init)
                return first?.hasPrefix("/dev/") == true ? first : nil
            }
            .first

        func detach() async {
            let target = mountPoint.path
            // Detach in an uncancelled task so user cancellation never leaves a mounted DMG behind.
            await Task.detached(priority: .utility) {
                if (try? await Discovery.runCommand(path: "/usr/sbin/diskutil", arguments: ["eject", target],
                                                    timeout: 15, maxBytes: 16_384)) != nil {
                    return
                }
                if let deviceNode {
                    _ = try? await Discovery.runCommand(path: "/usr/sbin/diskutil", arguments: ["eject", "force", deviceNode],
                                                        timeout: 15, maxBytes: 16_384)
                }
            }.value
        }

        do {
            let sourceApp = mountPoint.appending(path: appName, directoryHint: .isDirectory)
            let values = try sourceApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw Failure.verificationFailed("The disk image didn’t contain a valid Fleet Monitor app.")
            }
            _ = try await Discovery.runCommand(
                path: "/usr/bin/ditto",
                arguments: [sourceApp.path, stagedAppURL.path],
                timeout: 30,
                maxBytes: 16_384
            )
            await detach()
        } catch let failure as Failure {
            await detach()
            throw failure
        } catch is CancellationError {
            await detach()
            throw CancellationError()
        } catch {
            await detach()
            throw Failure.installFailed("Couldn’t copy Fleet Monitor from the disk image.")
        }
    }

    // MARK: - Staged App Bundle & Signature Verification

    static func verifyStagedApp(
        at appURL: URL,
        release: AppUpdate.Release,
        installedVersion: String,
        installedBuild: Int,
        policy: Policy = .production,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) throws {
        // 1. Validate Info.plist directly from disk (avoiding Foundation's Bundle cache).
        let plistURL = appURL.appending(path: "Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        else {
            throw Failure.verificationFailed("The update is missing a readable Info.plist.")
        }

        guard let bundleID = plist["CFBundleIdentifier"] as? String, bundleID == policy.bundleIdentifier,
              let executable = plist["CFBundleExecutable"] as? String, executable == policy.executableName,
              let version = plist["CFBundleShortVersionString"] as? String, version == release.version,
              let buildText = plist["CFBundleVersion"] as? String, let build = Int(buildText),
              build == release.buildNumber
        else {
            throw Failure.verificationFailed("The downloaded app didn’t match the expected version or identity.")
        }

        guard (try? AppUpdate.isNewer(version: version, build: build,
                                      than: installedVersion, build: installedBuild)) == true else {
            throw Failure.verificationFailed("The downloaded app isn’t newer than this version.")
        }

        if let minimumOS = plist["LSMinimumSystemVersion"] as? String,
           (try? AppUpdate.isCompatible(minimumOS: minimumOS, with: osVersion)) != true {
            throw Failure.verificationFailed("The downloaded app requires macOS \(minimumOS) or later.")
        }

        // 2. Verify the executable is a real regular file supporting the current Mac architecture.
        let executableURL = appURL.appending(path: "Contents/MacOS/\(executable)")
        let execValues = try? executableURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey])
        guard execValues?.isRegularFile == true, execValues?.isSymbolicLink != true, execValues?.isExecutable == true else {
            throw Failure.verificationFailed("The downloaded app executable is missing or invalid.")
        }

        let currentArchCode: Int = {
            #if arch(arm64)
            NSBundleExecutableArchitectureARM64
            #elseif arch(x86_64)
            NSBundleExecutableArchitectureX86_64
            #else
            0
            #endif
        }()
        if currentArchCode != 0,
           let archs = Bundle(url: appURL)?.executableArchitectures?.map(\.intValue),
           !archs.contains(currentArchCode) {
            throw Failure.verificationFailed("The downloaded app doesn’t support this Mac’s architecture.")
        }

        // 3. Cryptographically verify the bundle's code signature via Security.framework.
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            throw Failure.verificationFailed("Couldn’t read the update’s code signature.")
        }

        var requirement: SecRequirement?
        if let requirementString = policy.codeRequirement {
            guard SecRequirementCreateWithString(requirementString as CFString, [], &requirement) == errSecSuccess else {
                throw Failure.verificationFailed("Couldn’t prepare the code signature check.")
            }
        }

        let checkFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidityWithErrors(code, checkFlags, requirement, nil) == errSecSuccess else {
            throw Failure.verificationFailed("The update’s code signature couldn’t be verified.")
        }

        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            throw Failure.verificationFailed("Couldn’t inspect the update’s signing identity.")
        }

        guard let signedID = info[kSecCodeInfoIdentifier as String] as? String,
              signedID == policy.bundleIdentifier else {
            throw Failure.verificationFailed("The update’s signing identifier didn’t match Fleet Monitor.")
        }

        if let expectedTeam = policy.teamIdentifier {
            guard let team = info[kSecCodeInfoTeamIdentifier as String] as? String, team == expectedTeam else {
                throw Failure.verificationFailed("The update wasn’t signed by the expected Developer ID.")
            }
        }

        if policy.requireHardenedRuntime {
            let flags = info[kSecCodeInfoFlags as String] as? UInt32 ?? 0
            guard (flags & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
                throw Failure.verificationFailed("The update doesn’t enable Hardened Runtime.")
            }
        }
    }
}
