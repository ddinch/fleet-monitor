import Foundation
import SQLite3
import Testing
@testable import FleetCore

private let roster = #"""
{
    "BackendState":"Running", "MagicDNSSuffix":"example.ts.net",
    "Self":{"ID":"A","HostName":"Studio","DNSName":"studio.example.ts.net.","OS":"macOS","Online":true},
    "Peer":{
        "abc":{"ID":"B","HostName":"My Mac","DNSName":"mini.example.ts.net.","OS":"macOS","Online":true,
               "TailscaleIPs":["100.123.4.5"]},
        "xyz":{"ID":"C","HostName":"localhost","DNSName":"iphone.example.ts.net.","OS":"iOS","Online":false,
               "LastSeen":"2026-12-09T20:35:37.17Z","TailscaleIPs":["100.64.1.1"]},
        "one":{"ID":"D","HostName":"funnel-ingress-node","OS":"","Online":true,"Tags":["tag:ingress"]},
        "two":{"ID":"E","HostName":"Server","OS":"linux","Online":true,"TailscaleIPs":["fd7a:115c:a1e0::f8"]},
        "three":{"ID":"F","HostName":"Laptop","OS":"macOS","Online":false,"TailscaleIPs":["100.64.0.1"]},
        "four":{"ID":"G","HostName":"Phone","OS":"iOS","Online":true,"TailscaleIPs":["100.64.2.2"]}
    }
}
"""#

private func devices(_ json: String = roster) throws -> [Device] {
    try #require(JSONDecoder().decode(Tailnet.self, from: Data(json.utf8)).devices)
}

@Test func discoveryDistinguishesPresenceAndSampling() throws {
    let all = try devices()
    #expect(all.count == 6)
    #expect(all.first?.local == true)
    #expect(all.filter(\.canSample).map(\.name) == ["Studio", "My Mac", "Server"])
    let phone = try #require(all.first { $0.name == "iphone" })
    #expect(phone.lastSeen != nil)
    for machine in all where !machine.canSample {
        #expect(Sampler.command(for: machine) == nil)
    }
    let paused = try JSONDecoder().decode(Tailnet.self, from: Data(#"{"BackendState":"Stopped"}"#.utf8))
    #expect(paused.devices == nil)
}

@Test func discoveryForcesCLIModeWithoutChangingTerminalSettings() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let cli = directory.appending(path: "tailscale")
    let script = """
    #!/bin/sh
    [ "$TAILSCALE_BE_CLI" = 1 ] && [ "$*" = 'status --json' ] || exit 1
    # The macOS shell can set its own TERM. Check only the exported value.
    [ "$(/usr/bin/printenv TERM || echo missing)" = "$EXPECTED_TERM" ] || exit 2
    /bin/cat <<'JSON'
    \(roster)
    JSON
    """
    try Data(script.utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    for term in [nil, "", "xterm-256color"] {
        var environment = ["EXPECTED_TERM": term ?? "missing"]
        environment["TERM"] = term
        if term != nil { environment["TAILSCALE_BE_CLI"] = "0" }
        let result = try await Discovery.devices(executable: cli.path, environment: environment)
        #expect(result.contains { !$0.local && $0.canSample })
    }
}

@Test func missingPlatformMetadataDoesNotHideTheFleet() throws {
    let json = roster.replacingOccurrences(of: #""HostName":"Server","OS":"linux","#, with: "")
    let all = try devices(json)
    let unknown = try #require(all.first { $0.id == "peer-E" })
    #expect(unknown.online && unknown.platform == .other)
    #expect(Sampler.command(for: unknown) == nil)
    #expect(all.filter(\.canSample).count == 2)
}

@Test func mixedFleetCaseVariationsAndUnsupportedDevices() throws {
    let mixed = #"""
    {
        "BackendState":"Running", "MagicDNSSuffix":"example.ts.net",
        "Self":{"ID":"A","HostName":"LocalMac","DNSName":"localmac.example.ts.net.","OS":"MACOS","Online":true},
        "Peer":{
            "p1":{"ID":"B","HostName":"MacLower","DNSName":"maclower.example.ts.net.","OS":"darwin","Online":true,"TailscaleIPs":["100.64.0.10"]},
            "p2":{"ID":"C","HostName":"LinuxUpper","DNSName":"linuxupper.example.ts.net.","OS":"Linux","Online":true,"TailscaleIPs":["100.64.0.11"]},
            "p3":{"ID":"D","HostName":"WinBox","DNSName":"winbox.example.ts.net.","OS":"Windows","Online":true,"TailscaleIPs":["100.64.0.12"]},
            "p4":{"ID":"E","HostName":"WinOffline","DNSName":"winoff.example.ts.net.","OS":"windows","Online":false,"LastSeen":"2026-12-09T20:35:37Z","TailscaleIPs":["100.64.0.13"]},
            "p5":{"ID":"F","HostName":"Pixel","DNSName":"pixel.example.ts.net.","OS":"Android","Online":true,"TailscaleIPs":["100.64.0.14"]},
            "p6":{"ID":"G","HostName":"Tablet","DNSName":"tablet.example.ts.net.","OS":"ios","Online":true,"TailscaleIPs":["100.64.0.15"]},
            "p7":{"ID":"H","HostName":"Router","DNSName":"router.example.ts.net.","OS":"freebsd","Online":true,"TailscaleIPs":["100.64.0.16"]},
            "p8":{"ID":"I","HostName":"NoAddr","OS":"linux","Online":true}
        }
    }
    """#
    let all = try devices(mixed)
    let byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })

    #expect(byName["LocalMac"]?.platform == .macOS)
    #expect(byName["MacLower"]?.platform == .macOS && byName["MacLower"]?.canSample == true)
    #expect(byName["LinuxUpper"]?.platform == .linux && byName["LinuxUpper"]?.canSample == true)
    #expect(byName["WinBox"]?.platform == .windows && byName["WinBox"]?.canSample == true)
    #expect(byName["WinOffline"]?.platform == .windows && byName["WinOffline"]?.supportsMetrics == true)
    #expect(byName["WinOffline"]?.canSample == false)
    #expect(byName["Pixel"]?.platform == .android && byName["Pixel"]?.supportsMetrics == false && byName["Pixel"]?.canSample == false)
    #expect(byName["Tablet"]?.platform == .ios && byName["Tablet"]?.supportsMetrics == false && byName["Tablet"]?.canSample == false)
    #expect(byName["Router"]?.platform == .other && byName["Router"]?.supportsMetrics == false && byName["Router"]?.canSample == false)
    #expect(byName["NoAddr"]?.canSample == false)

    for unsupported in ["WinOffline", "Pixel", "Tablet", "Router", "NoAddr"] {
        let dev = try #require(byName[unsupported])
        #expect(Sampler.command(for: dev) == nil)
    }

    let win = try #require(byName["WinBox"])
    let winCmd = try #require(Sampler.command(for: win))
    #expect(winCmd.path == "/usr/bin/ssh")
    #expect(winCmd.arguments.contains("-T"))
    #expect(winCmd.arguments.contains("-oBatchMode=yes"))
    #expect(winCmd.arguments.contains("-oStrictHostKeyChecking=yes"))
    #expect(winCmd.arguments.contains("-oUpdateHostKeys=no"))
    #expect(winCmd.arguments.contains("-oForwardAgent=no"))
    #expect(winCmd.arguments.contains("-oClearAllForwardings=yes"))
    #expect(winCmd.arguments.contains("-oHostName=100.64.0.12"))
    #expect(winCmd.arguments.contains("-oHostKeyAlias=winbox.example.ts.net"))
    #expect(winCmd.arguments.last == "powershell.exe -NoProfile -NonInteractive -Command -")
    let joinedArgs = winCmd.arguments.joined(separator: " ")
    #expect(!joinedArgs.localizedCaseInsensitiveContains("bypass"))
    #expect(!joinedArgs.localizedCaseInsensitiveContains("encodedcommand"))
    let script = String(decoding: try #require(winCmd.stdin), as: UTF8.self)
    #expect(script.contains("Win32_PerfRawData_PerfOS_Processor"))
    #expect(script.contains("InvariantCulture"))
    #expect(!script.localizedCaseInsensitiveContains("ExecutionPolicy"))
}

@Test func sshUsesVerifiedNamesAndTailnetAddressesOnly() throws {
    let device = try #require(try devices().first { $0.name == "My Mac" })
    let command = try #require(Sampler.command(for: device))
    #expect(command.path == "/usr/bin/ssh")
    #expect(command.arguments.contains("-oStrictHostKeyChecking=yes"))
    #expect(command.arguments.contains("-oBatchMode=yes"))
    #expect(command.arguments.contains("-oHostName=100.123.4.5"))
    #expect(command.arguments.contains("-oHostKeyAlias=mini.example.ts.net"))
    let untrusted = roster.replacingOccurrences(of: "mini.example.ts.net.", with: "-example.invalid.")
    let peer = try #require(try devices(untrusted).first { $0.name == "My Mac" })
    #expect(peer.dns == nil)
    #expect(Sampler.command(for: peer)?.arguments.contains("100.123.4.5") == true)
    for address in ["127.0.0.1", "100.63.255.255", "100.128.0.0", "100.64.0.1 arg", "fd7a:115c:a1e0:zz::5"] {
        let json = roster.replacingOccurrences(of: "100.123.4.5", with: address)
        let peer = try #require(try devices(json).first { $0.name == "My Mac" })
        #expect(!peer.canSample)
    }
}

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let frame = "FM1 12 70 2048 8192 1048576 2048576 1250 2000 80 1 1200 0.7 8 Apple M4 Pro"

@Test func decoderUsesElapsedTimeAndPreservesUnknowns() throws {
    var decoder = StreamDecoder()
    #expect(decoder.decode("NET 250 500", at: start) == nil)
    let first = decoder.decode(frame, at: start.addingTimeInterval(5))
    let r = try #require(first)
    #expect(r.point.ram == 25 && r.point.cpu == 12 && r.point.gpu == 70)
    #expect(r.point.busiest == .gpu)
    #expect(r.chip == "Apple M4 Pro" && r.battery == 80 && r.onAC && r.load == 0.7)
    #expect(r.download == 200 && r.upload == 300)
    let missing = "FM1 5 - 100 200 - - 20 20 - - 1800 2.4 4 Unknown"
    let second = decoder.decode(missing, at: start.addingTimeInterval(10))
    let reset = try #require(second)
    #expect(reset.point.gpu == nil && reset.battery == nil && reset.diskFree == nil)
    #expect(reset.download == nil && reset.upload == nil)
    let third = decoder.decode(frame, at: start.addingTimeInterval(40))
    let stale = try #require(third)
    #expect(stale.download == nil && stale.upload == nil)
}

@Test func decoderHandlesWindowsCRLFAndOptionalLoad() throws {
    var decoder = StreamDecoder()
    #expect(decoder.decode("NET 1000 2000\r", at: start) == nil)
    let winLine = "FM1 23.5 - 4096 16384 50000 100000 2000 4500 - 1 7200 - 16 AMD Ryzen 9 7950X\r"
    let decoded = decoder.decode(winLine, at: start.addingTimeInterval(5))
    let r = try #require(decoded)
    #expect(r.point.cpu == 23.5)
    #expect(r.point.gpu == nil)
    #expect(r.point.ram == 25)
    #expect(r.load == nil)
    #expect(r.cores == 16)
    #expect(r.chip == "AMD Ryzen 9 7950X")
    #expect(r.download == 200 && r.upload == 500)
}

@Test func rejectsIncompleteAndImpossibleReadings() {
    var decoder = StreamDecoder()
    for line in ["", "FM1 12", "SSH message", "NET 80 90", frame.replacingOccurrences(of: " 12 ", with: " nan "),
                 frame.replacingOccurrences(of: "8192", with: "0"), frame.replacingOccurrences(of: " 12 ", with: " 112 "),
                 frame.replacingOccurrences(of: " 0.7 ", with: " -1 "), frame.replacingOccurrences(of: " 0.7 ", with: " nan ")] {
        #expect(decoder.decode(line, at: start) == nil)
    }
}

@Test func chartKeepsSpikesAndDoesNotBridgeMissingSamples() {
    let points = (0...99).map { i in
        Point(time: start.addingTimeInterval(Double(i)*5), cpu: i == 54 ? 99 : 1, gpu: i == 40 ? nil : 3, ram: 10)
    } + [Point(time: start.addingTimeInterval(700), cpu: 20, gpu: 60, ram: 30)]
    let slice = Trend.window(points, since: start.addingTimeInterval(50))
    #expect(slice.count == 91)
    let end = start.addingTimeInterval(710)
    let cpu = Trend.lines(slice, metric: .cpu, start: start, end: end, width: 5)
    #expect(cpu.count == 2)
    #expect(cpu.first?.count ?? 100 < 20)
    #expect(cpu.first?.contains { $0.value == 99 } == true)
    #expect(cpu.last?.count == 1)
    #expect(Trend.lines(slice, metric: .gpu, start: start, end: end, width: 5).count == 3)
    #expect(Trend.window(points, since: end).isEmpty)
}

@Test func chartPreservesBothHighAndLowSpikesInChronologicalOrder() {
    // 6 samples inside a single pixel column: entry 50, valley 2, peak 98, exit 45.
    let samples = [50.0, 48.0, 2.0, 98.0, 46.0, 45.0].enumerated().map { idx, val in
        Point(time: start.addingTimeInterval(Double(idx) * 5), cpu: val, gpu: 100 - val, ram: 50)
    }
    let end = start.addingTimeInterval(100)
    let cpuLines = Trend.lines(samples[...], metric: .cpu, start: start, end: end, width: 1)
    #expect(cpuLines.count == 1)
    #expect(cpuLines[0].map(\.value) == [50, 2, 98, 45])

    let gpuLines = Trend.lines(samples[...], metric: .gpu, start: start, end: end, width: 1)
    #expect(gpuLines.count == 1)
    #expect(gpuLines[0].map(\.value) == [50, 98, 2, 55])
}

@Test func pointBufferHandlesRingWrapTrimPrependAndQueries() throws {
    var buffer = PointBuffer(maxCapacity: 8)
    for i in 0..<12 {
        buffer.append(Point(time: start.addingTimeInterval(Double(i) * 5), cpu: Double(i), gpu: nil, ram: 20))
    }
    #expect(buffer.count == 8)
    #expect(buffer.first?.cpu == 4)
    #expect(buffer.last?.cpu == 11)

    // Out-of-order / duplicate timestamp replaces tail cleanly.
    buffer.append(Point(time: start.addingTimeInterval(11 * 5), cpu: 99, gpu: 50, ram: 25))
    #expect(buffer.count == 8)
    #expect(buffer.last?.cpu == 99)

    // O(1) trim advances head without shifting backing array.
    let dropped = buffer.trim(before: start.addingTimeInterval(7 * 5))
    #expect(dropped == 3)
    #expect(buffer.count == 5)
    #expect(buffer.first?.cpu == 7)

    // Prepend historical points strictly older than current first.
    let historical = [
        Point(time: start.addingTimeInterval(5 * 5), cpu: 5, gpu: nil, ram: 10),
        Point(time: start.addingTimeInterval(6 * 5), cpu: 6, gpu: nil, ram: 10),
        Point(time: start.addingTimeInterval(7 * 5), cpu: 70, gpu: nil, ram: 10), // ignored duplicate
    ]
    buffer.prepend(historical)
    #expect(buffer.count == 7)
    #expect(buffer.first?.cpu == 5)
    #expect(buffer[2].cpu == 7)

    // Nearest query and Trend.lines work directly on PointBuffer slices.
    let near = try #require(buffer.nearest(to: start.addingTimeInterval(8 * 5 + 1), within: 7.5))
    #expect(near.cpu == 8)
    let lines = Trend.lines(buffer.window(since: start), metric: .cpu,
                            start: start, end: start.addingTimeInterval(12 * 5), width: 100)
    #expect(lines.count == 1)
    #expect(lines[0].last?.value == 99)
}

@Test func historySurvivesRestartAndExpiresByDevice() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "history.sqlite")
    let early = Point(time: start, cpu: 90, gpu: 88, ram: 60)
    let latest = Point(time: start.addingTimeInterval(123), cpu: 80, gpu: nil, ram: 61)
    do {
        let h = try History(url: url)
        try await h.append(early, for: "A")
        try await h.append(early, for: "B")
        try await h.append(latest, for: "B")
        try await h.append(latest, for: "B")
        #expect(try await h.load("B", now: latest.time) == [early, latest])
        #expect(try await h.load("A", now: latest.time) == [early])
    }
    let reopened = try History(url: url)
    let nextDay = start.addingTimeInterval(Trend.retention + 1)
    #expect(try await reopened.load("A", now: nextDay).isEmpty)
    #expect(try await reopened.load("B", now: nextDay) == [latest])
}

@Test func historyBatchesWritesMigratesLegacyIndexAndRecoversFromTransientLock() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "history.sqlite")

    // Seed a legacy database with the old secondary `expiry` index and an existing row.
    do {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let legacySQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE history (
            device TEXT NOT NULL, time REAL NOT NULL, cpu REAL, gpu REAL, ram REAL,
            PRIMARY KEY(device, time)
        ) WITHOUT ROWID;
        CREATE INDEX expiry ON history(time);
        INSERT INTO history VALUES ('legacy', \(start.timeIntervalSince1970), 42, 17, 55);
        """
        #expect(sqlite3_exec(db, legacySQL, nil, nil, nil) == SQLITE_OK)
    }

    let history = try History(url: url, flushInterval: 60, maxPending: 128)
    let legacyLoaded = try await history.load("legacy", now: start.addingTimeInterval(10))
    #expect(legacyLoaded == [Point(time: start, cpu: 42, gpu: 17, ram: 55)])

    // Verify the legacy secondary index was dropped to eliminate write amplification.
    do {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master WHERE type='index' AND name='expiry'", -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(stmt, 0) == 0)
    }

    // Appends buffer in memory rather than writing a transaction per sample.
    let p1 = Point(time: start.addingTimeInterval(5), cpu: 10, gpu: 20, ram: 30)
    let p2 = Point(time: start.addingTimeInterval(10), cpu: 15, gpu: 25, ram: 35)
    try await history.append(p1, for: "dev1")
    try await history.append(p2, for: "dev2")
    #expect(history.pendingCount == 2)

    // Simulate a transient SQLITE_BUSY lock from another connection and verify zero data loss.
    var blocker: OpaquePointer?
    #expect(sqlite3_open(url.path, &blocker) == SQLITE_OK)
    #expect(sqlite3_exec(blocker, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)

    do {
        try await history.flush(now: start.addingTimeInterval(15))
        Issue.record("Expected flush to fail while database is exclusively locked")
    } catch {
        // Expected transient failure; pending entries must be preserved intact.
        #expect(history.pendingCount == 2)
    }

    #expect(sqlite3_exec(blocker, "COMMIT", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(blocker)

    // Retry flush after lock release: all buffered points persist cleanly.
    try await history.flush(now: start.addingTimeInterval(15))
    #expect(history.pendingCount == 0)
    #expect(try await history.load("dev1", now: start.addingTimeInterval(20)) == [p1])
    #expect(try await history.load("dev2", now: start.addingTimeInterval(20)) == [p2])

    // Cross-device expiry deletes expired rows for all devices, including offline/inactive ones.
    let nextDay = start.addingTimeInterval(Trend.retention + 100)
    try await history.flush(now: nextDay)
    #expect(try await history.load("legacy", now: nextDay).isEmpty)
    #expect(try await history.load("dev1", now: nextDay).isEmpty)
    #expect(try await history.load("dev2", now: nextDay).isEmpty)
}

@Test func shellSamplersHaveValidPosixSyntaxAndMacSamplerRuns() throws {
    for script in [Sampler.mac, Sampler.linux] {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/bin/sh")
        check.arguments = ["-n", "-c", script]
        try check.run()
        check.waitUntilExit()
        #expect(check.terminationStatus == 0)
    }
    // Ensure Linux script avoids non-POSIX awk `nextfile` (mawk compatibility) and throttles df.
    #expect(!Sampler.linux.contains("nextfile"))
    #expect(Sampler.linux.contains("count % 6"))
}

@Test func macSamplerEmitsOneDecodableInterval() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    let script = Sampler.mac.replacingOccurrences(of: "iostat -C -n 0 -w \(Sampler.interval)",
                                                  with: "iostat -C -n 0 -w 1 -c 2")
    #expect(script != Sampler.mac)
    guard script != Sampler.mac else { return }
    process.arguments = ["-c", script]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    var decoder = StreamDecoder()
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    let readings = lines.enumerated().compactMap { index, line in
        decoder.decode(String(line), at: start.addingTimeInterval(Double(index)))
    }
    #expect(readings.count == 1)
    let reading = try #require(readings.first)
    #expect(reading.memoryTotal > 0 && reading.memoryUsed > 0 && reading.cores > 0)
    #expect(reading.point.cpu >= 0 && reading.point.cpu <= 100)
}

@Test func nativeLocalSamplerProducesRealMetricsWithoutSubprocesses() async throws {
    let sampler = try #require(LocalSampler())
    let t0 = Date.now
    sampler.prime(at: t0)
    try await Task.sleep(for: .milliseconds(1050))
    let reading = try #require(sampler.sample(at: .now))

    #expect(reading.point.cpu >= 0 && reading.point.cpu <= 100)
    if let gpu = reading.point.gpu {
        #expect(gpu >= 0 && gpu <= 100)
    }
    #expect(reading.memoryTotal > 0)
    #expect(reading.memoryUsed > 0 && reading.memoryUsed <= reading.memoryTotal)
    #expect(reading.cores > 0)
    #expect(!reading.chip.isEmpty)
    #expect(reading.uptime > 0)
    #expect(reading.load != nil)
    #expect((reading.diskTotal ?? 0) > 0)
    #expect((reading.diskFree ?? -1) >= 0)
    if let down = reading.download { #expect(down >= 0) }
    if let up = reading.upload { #expect(up >= 0) }

    // Verify native AsyncStream emits and cancels cleanly.
    let stream = try #require(LocalSampler.stream(interval: 0.25, tolerance: .milliseconds(50)))
    var received = 0
    for await event in stream {
        if case .sample(let sample) = event {
            #expect(sample.memoryTotal > 0)
            received += 1
            break
        }
    }
    #expect(received == 1)
}

@Test func monitoringHandlesStdinBoundedBufferAndCancellation() async throws {
    // 1. Stdin piped to process + CRLF decoding.
    let echoCmd = Sampler.Command(
        path: "/bin/cat",
        arguments: [],
        stdin: Data("NET 100 200\r\n\(frame)\r\n".utf8)
    )
    var samples = [Reading]()
    for await event in try Monitoring.processStream(for: echoCmd, defaultProblem: "stopped") {
        if case .sample(let r) = event { samples.append(r) }
    }
    #expect(samples.count == 1)
    #expect(samples[0].chip == "Apple M4 Pro")

    // 2. Bounded buffer terminates runaway output cleanly.
    let floodCmd = Sampler.Command(
        path: "/bin/sh",
        arguments: ["-c", "head -c 4096 /dev/zero | tr '\\0' 'x'"]
    )
    var stoppedMessage: String?
    for await event in try Monitoring.processStream(for: floodCmd, defaultProblem: "stopped", maxBufferBytes: 1024) {
        if case .stopped(let msg) = event { stoppedMessage = msg }
    }
    #expect(stoppedMessage == "Sampler output limit exceeded")

    // 3. Cancellation terminates long-running process promptly.
    let sleepCmd = Sampler.Command(path: "/bin/sleep", arguments: ["30"])
    let stream = try Monitoring.processStream(for: sleepCmd, defaultProblem: "stopped")
    let reader = Task {
        for await _ in stream {}
    }
    try await Task.sleep(for: .milliseconds(100))
    reader.cancel()
    await reader.value
}

@Test func discoveryCommandSupportsTimeoutAndCancellation() async throws {
    // Fast completion succeeds and cancels deadline cleanly.
    let fast = try await Discovery.runCommand(path: "/bin/echo", arguments: ["ok"], timeout: 5)
    #expect(String(decoding: fast, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "ok")

    // Hung command hits timeout and fails cleanly.
    do {
        _ = try await Discovery.runCommand(path: "/bin/sleep", arguments: ["10"], timeout: 0.25)
        Issue.record("Expected timeout failure")
    } catch let problem as Discovery.Problem {
        #expect(problem == .failed)
    }

    // Cancelling the Swift task cancels the subprocess promptly.
    let task = Task {
        try await Discovery.runCommand(path: "/bin/sleep", arguments: ["10"], timeout: 5)
    }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Expected cancellation")
    } catch is CancellationError {
        // Expected
    }
}

@Test(.timeLimit(.minutes(1))) func cancellationBeforeDiscoveryLaunchDoesNotHang() async throws {
    let result = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await Discovery.runCommand(path: "/bin/echo", arguments: ["cancelled"])
    }
    await #expect(throws: CancellationError.self) { try await result.value }
}

@Test func reconnectBackoffAndDiscoveryRetentionPolicy() {
    var backoff = ReconnectBackoff()
    #expect(backoff.canAttempt(at: start))

    backoff.recordFailure(at: start, kind: .transient)
    #expect(backoff.failures == 1)
    #expect(!backoff.canAttempt(at: start.addingTimeInterval(14)))
    #expect(backoff.canAttempt(at: start.addingTimeInterval(15)))

    backoff.recordFailure(at: start.addingTimeInterval(15), kind: .transient)
    #expect(backoff.failures == 2)
    #expect(!backoff.canAttempt(at: start.addingTimeInterval(44)))
    #expect(backoff.canAttempt(at: start.addingTimeInterval(45)))

    // Manual recovery resets backoff immediately.
    backoff.reset()
    #expect(backoff.failures == 0)
    #expect(backoff.canAttempt(at: start))

    // Configuration errors classify separately and back off more conservatively.
    #expect(ReconnectBackoff.classify(errorMessage: "SSH access denied") == .configuration)
    #expect(ReconnectBackoff.classify(errorMessage: "Verify SSH host key") == .configuration)
    #expect(ReconnectBackoff.classify(errorMessage: "SSH unavailable") == .transient)

    backoff.recordFailure(at: start, kind: .configuration)
    #expect(!backoff.canAttempt(at: start.addingTimeInterval(59)))
    #expect(backoff.canAttempt(at: start.addingTimeInterval(60)))

    // Transient discovery failure retains healthy fleet; explicit offline/missing tears down remote peers.
    #expect(Discovery.Problem.failed.retainsExistingFleet == true)
    #expect(Discovery.Problem.offline.retainsExistingFleet == false)
    #expect(Discovery.Problem.missing.retainsExistingFleet == false)
}
