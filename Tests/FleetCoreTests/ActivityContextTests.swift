import Foundation
import Testing
@testable import FleetCore

private let meters = Reading(
    point: Point(time: .now, cpu: 28, gpu: 96, ram: 89),
    memoryUsed: 56 * 1_073_741_824, memoryTotal: 64 * 1_073_741_824,
    diskFree: nil, diskTotal: nil, download: nil, upload: nil, battery: 80, onAC: true,
    uptime: 120, load: nil, cores: 10, chip: "Test")

private let pair = """
p15317
n127.0.0.1:11434->127.0.0.1:54349
p7498
n127.0.0.1:54349->127.0.0.1:11434
"""

// Run the production shell and awk on recorded shapes of macOS counters.
// No real server, project or agent credentials are required.
private func probe(_ connections: String, gpu: Int = 96, extraProject: Bool = false) async throws -> ActivitySummary {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let dir = root.appending(path: "private-session/job")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in extraProject ? ["ExampleLab", "Unrelated"] : ["ExampleLab"] {
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent().appending(path: name + ".xcodeproj"),
                                                withIntermediateDirectories: false)
    }
    let fixtures = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() {
        if [ "$1" = "-p" ]; then
            [ "$2" = 7498 ] && echo 'python /private/path/test_geometry.py --secret 2026'
            return
        fi
        echo '15317 1 0:06.12 3000 ollama'
        echo "4704 15317 0:02.0$pass 2900000 ollama"
        echo '7498 84574 0:01.00 12000 Python'
        echo '84574 1 0:01.00 44000 codex'
        echo "500 1 0:0$pass.00 200000 mediaanalysisd"
    }
    iostat() { echo '8 20 72'; }
    ioreg() {
        echo '"PerformanceStatistics" = {"Device Utilization %"='\#(gpu)'}'
        echo '+-o Example <class AGXDeviceUserClient, id 0xaa, active>'
        echo '"IOUserClientCreator" = "pid 4704, ollama"'
        echo '"AppUsage" = ({"accumulatedGPUTime"='$((pass*\#(gpu)*10000000))'})'
        pass=1
    }
    sysctl() { echo 1; }
    lsof() {
        if [ "$4" = 7498 ]; then printf 'fcwd\nn%s/private-session/job\n' "$HOME"; fi
    }
    """#
    let listener = connections.contains("[::1]") ? "[::1]" : "127.0.0.1"
    let descriptors = "p15317\nf3\nPTCP\nn\(listener):11434\nTST=LISTEN"
    let script = processColumns(ActivityProbe.fullContext)
        .replacingOccurrences(of: ActivityProbe.descriptors, with: #"cmd="printenv DESCRIPTORS""#)
        .replacingOccurrences(of: ActivityProbe.sockets, with: #"cmd="printenv CONNECTIONS""#)
    let data = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", fixtures + "\n" + script],
                                              environment: ["HOME": root.path, "CONNECTIONS": connections, "DESCRIPTORS": descriptors])
    let output = String(decoding: data, as: UTF8.self)
    #expect(!output.contains(root.path) && !output.contains("secret") && !output.contains("127.0.0.1"))
    let sample = try #require(ActivitySample(output))
    return sample.summarize(sample.focus(meters), reading: meters)
}

@Test func tracesTheClientOfTheRunnerAndKeepsItsProjectLocal() async throws {
    let report = try await probe(pair)
    #expect(report.process == "ollama · PID 4704")
    #expect(report.attribution == "Connected client · Python · ExampleLab · Codex")
    #expect(report.leaderPIDs.contains(7498))
    let work = try #require(report.snapshot.leaders.first)
    #expect(work.task.process == "ollama")
    #expect(work.task.launch == nil)
    let client = try #require(work.task.connectedClient)
    #expect(client.process == "Python")
    #expect(client.launch?.projectType == "xcode")
    #expect(client.launch?.launcher == "Codex")
    #expect(client.launch?.scriptWords == ["test", "geometry"])
    let prompt = try report.snapshot.prompt()
    for secret in ["Python", "Codex", "geometry", "private-session", "ExampleLab", "secret", "7498", "mediaanalysisd", "/private/"] {
        #expect(!prompt.contains(secret))
    }
    #expect(try await probe(pair, extraProject: true).attribution == "Connected client · Python · Codex")
    let ipv6 = try await probe(pair.replacingOccurrences(of: "127.0.0.1", with: "[::1]"))
    #expect(ipv6.attribution == report.attribution)
}

@Test func missingAmbiguousAndInactiveServiceConnectionsDoNotIdentifyCallers() async throws {
    let two = pair + "\np15317\nn127.0.0.1:11434->127.0.0.1:40000\np8001\nn127.0.0.1:40000->127.0.0.1:11434"
    for lines in ["", two, pair.replacingOccurrences(of: "p15317", with: "p300"),
                  pair.replacingOccurrences(of: "p7498", with: "p1234"),
                  pair.replacingOccurrences(of: "127.0.0.1", with: "100.64.0.42"),
                  pair.replacingOccurrences(of: "54349->", with: "54348->")] {
        let report = try await probe(lines)
        #expect(report.attribution == nil)
        #expect(report.snapshot.leaders.first?.task.connectedClient == nil)
    }
    #expect(try await probe(pair, gpu: 0).attribution == nil)
}

@Test func onlyEvidenceForTheBusyResourceGoesToTheAgent() throws {
    let sample = try #require(ActivitySample("LOAD 28 96\nTASK 9 24000000 130 1 ollama"))
    let report = sample.summarize(sample.focus(meters), reading: meters)
    #expect(report.resource == .gpu)
    #expect(report.snapshot.leaders.isEmpty)
    #expect(try !report.snapshot.prompt().contains("ollama"))
    let slice = try #require(ActivitySample("LOAD 92 0\nTASK 17 112000 799 0 BambuStudio\nSLICE 17\nVIA 17 codex\nPROJECT 17 xcode ExampleLab"))
    let label = try #require(TaskLabel(agent: .codex, title: "Checking the toy bridge"))
    let job = slice.summarize(slice.focus(meters), reading: meters, origin: .init(tool: "Codex", folder: nil, label: label))
    #expect(job.attribution == "ExampleLab · Codex · Checking the toy bridge")
    let text = try job.snapshot.prompt()
    #expect(text.contains("slicing a 3D model"))
    #expect(!text.contains("ExampleLab") && !text.contains(label.title))
}

@Test func currentReadingReuseRequiresExactSampleAndPrivacyContext() async throws {
    let report = try await probe(pair)
    let now = Date.now
    let device = Device.thisMac(name: "Test")
    let source = TaskAgent.claude.speedSuggestion
    let point = Point(time: now, cpu: 28, gpu: 96, ram: 89)
    let last = RecentExplanation(device: device, source: source, time: now,
                                 summary: report, answer: "Testing.", point: point)
    #expect(last.isSameReading(point, on: device, using: source, now: now.addingTimeInterval(1)))
    #expect(!last.isSameReading(point, on: device, using: source, now: now.addingTimeInterval(5)))
    #expect(!last.isSameReading(point, on: device, using: source, now: now.addingTimeInterval(-1)))
    #expect(!last.isSameReading(point, on: device, using: TaskAgent.codex.recommended))
    let switched = Device(id: "peer", name: "Second Mac", os: "macOS", address: "100.64.0.2",
                          dns: nil, online: true, lastSeen: nil)
    #expect(!last.isSameReading(point, on: switched, using: source))
    let next = Point(time: now.addingTimeInterval(0.1), cpu: 28, gpu: 96, ram: 89)
    #expect(!last.isSameReading(next, on: device, using: source))
    let changed = try await probe(pair, extraProject: true)
    #expect(!last.matches(changed, on: device, using: source))
    #expect(last.matches(report, on: device, using: source))
}

@Test func switchingClientsOnTheSameServerInvalidatesTheAnswer() throws {
    func sample(_ pid: Int, other: Int = 55) throws -> ActivitySummary {
        let parsed = try #require(ActivitySample("""
            LOAD 28 96
            PRESSURE 1
            TASK 17 1200000 12 94 ollama
            EVIDENCE 17 GPU
            CLIENT 17 \(pid) Python
            VIA 17 codex
            PROJECT 17 xcode ExampleLab
            SCRIPT 17 test_geometry.py
            TASK \(other) 1024 59 0 mediaanalysisd
            """))
        return parsed.summarize(parsed.focus(meters), reading: meters)
    }
    let mac = Device.thisMac(name: "Test")
    let source = TaskAgent.claude.speedSuggestion
    let last = RecentExplanation(device: mac, source: source, time: .now, summary: try sample(18), answer: "A test")
    #expect(try !last.matches(sample(19), on: mac, using: source))
    #expect(try last.matches(sample(18, other: 56), on: mac, using: source))
}

private func report(_ rows: String) throws -> ActivitySummary {
    let sample = try #require(ActivitySample(rows))
    return sample.summarize(sample.focus(meters), reading: meters)
}

@Test func sharedLoadKeepsNamedEvidenceWithoutBlamingAnUnrelatedApp() throws {
    let summary = try report("""
        LOAD 44 11
        TASK 1 14000 39 0 WindowServer
        PEER 2 20000 37 0 Activity Monitor
        PEER 3 11000 12 0 OtherWorker
        TASK 4 11000000 0 1 Unrelated
        PRESSURE 1
        """)
    #expect(summary.process == nil && summary.resource == .cpu)
    #expect(summary.snapshot.leaders.map(\.task.process) == ["WindowServer", "Activity Monitor"])
    let prompt = try summary.snapshot.prompt()
    #expect(prompt.contains("WindowServer") && prompt.contains("Activity Monitor"))
    #expect(prompt.localizedCaseInsensitiveContains("both contributors"))
    #expect(summary.snapshot.cpuCoverage == "part")
    #expect(!prompt.contains("Unrelated") && !prompt.contains("OtherWorker"))
    #expect(summary.headline.contains("WindowServer"))
}

@Test func memoryPressureWithoutOneLargeProcessKeepsEvidence() throws {
    let summary = try report("""
        LOAD 18 4
        TASK 5 1000000 0 0 Browser
        PEER 6 900000 1 0 Editor
        TASK 7 32000 110 0 Compiler
        PRESSURE 2
        """)
    #expect(summary.resource == .ram && summary.process == nil)
    #expect(summary.snapshot.leaders.map(\.task.process) == ["Browser", "Editor"])
    #expect(summary.snapshot.pressure == "elevated")
}

// Exercise the same process path reduction and interval math as a real device.
private func reduced(_ processes: String, memory: String = "", pressure: Int = 1) async throws -> ActivitySummary {
    let fixtures = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() {
        [ "$1" != "-p" ] || return
        cat <<END
    \#(processes)
    END
    }
    iostat() { echo '42 2 56'; }
    ioreg() { echo '"PerformanceStatistics" = {"Device Utilization %"=11}'; pass=1; }
    sysctl() { echo \#(pressure); }
    lsof() { return 1; }
    """#
    let data = try await Discovery.runCommand(path: "/bin/sh",
        arguments: ["-c", fixtures + "\n" + processColumns(ActivityProbe.mac), "test", "footprints"], input: Data(memory.utf8))
    let rows = String(decoding: data, as: UTF8.self)
    #expect(!rows.contains("/private/") && !rows.contains("/Users/") && !rows.contains("ProbeWorker"))
    return try report(rows)
}

private let simulatorProcesses = #"""
    100 1 0:00.00 10500 /private/tool/launchd_sim
    102 100 0:00.$((pass*33)) 80000 /private/services/backboardd
    103 100 0:00.$((pass*20)) 90000 /private/services/other
    104 100 0:00.0$pass 120000 /Users/private/Library/Developer/CoreSimulator/Devices/abc/data/Containers/Bundle/Application/def/Sketch.app/Sketch
    105 1 0:00.$((pass*24)) 80000 /private/tool/SimMetalHost
    106 1 0:00.$((pass*25)) 100000 /private/WindowServer
    107 $$ 0:0$pass.00 1000000 /private/ProbeWorker
    $$ 1 0:00.00 1 /bin/sh
    """#

@Test func simulatorGroupsDisplayAndServicesWithoutSendingTheAppTitle() async throws {
    let summary = try await reduced(simulatorProcesses)
    #expect(summary.resource == .cpu)
    #expect(summary.attribution == "Sketch · Simulator")
    let work = try #require(summary.snapshot.leaders.first)
    #expect(work.cpuCores == 0.78)
    #expect(work.task.activity?.contains("drawing the display") == true)
    let prompt = try summary.snapshot.prompt()
    #expect(!prompt.contains("Sketch") && !prompt.contains("Devices") && !prompt.contains("ProbeWorker"))
}

@Test func multipleSimulatorsRequireOneUnambiguousAppAcrossAllDevices() async throws {
    let idlePeer = try await reduced(simulatorProcesses + "\n200 1 0:00.00 10500 /private/tool/launchd_sim")
    #expect(idlePeer.attribution == "Sketch · Simulator")
    let more = simulatorProcesses + "\n" + #"""
        200 1 0:00.00 10500 /private/tool/launchd_sim
        201 200 0:00.$((pass*41)) 170000 /Users/private/Library/Developer/CoreSimulator/Devices/xyz/data/Containers/Bundle/Application/def/Sketch.app/Sketch
        """#
    let same = try await reduced(more)
    #expect(same.attribution == "Sketch · 2 simulators")
    #expect(same.snapshot.leaders.first?.cpuCores == 1.19)
    let different = try await reduced(more.replacingOccurrences(of: "xyz/data/Containers/Bundle/Application/def/Sketch.app/Sketch",
                                                                with: "xyz/data/Containers/Bundle/Application/def/Mail.app/Mail"))
    #expect(different.attribution == nil)
    #expect(try !different.snapshot.prompt().contains("Sketch"))
}

@Test func appHelpersUseVerifiedFootprintsWithoutAddingSharedRSS() async throws {
    let rows = #"""
        320 1 0:00.00 90000 /private/Example Editor.app/Contents/MacOS/Example Editor
        321 320 0:00.$((pass*35)) 92000 /private/Example Editor.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper
        322 320 0:00.$((pass*30)) 93000 /private/Example Editor.app/Contents/MacOS/Example Editor
        323 320 0:00.00 1450000 /private/Other.app/Contents/MacOS/Other
        324 1 0:00.00 1900000 /private/Third.app/Contents/MacOS/Third
        """#
    let local = try await reduced(rows, memory: "MEM 320 2097152\nMEM 321 2097152\nMEM 322 1048576\nMEM 323 2000000\n", pressure: 2)
    #expect(local.resource == .ram)
    #expect(local.snapshot.leaders.first?.memoryGB == 5)
    #expect(local.snapshot.leaders.first?.footprintProcessCount == 3)
    #expect(local.snapshot.leaders.first?.cpuCores == 0.65)
    #expect(local.headline.contains("Example Editor"))
    let remote = try await reduced(rows, pressure: 2)
    #expect(remote.snapshot.leaders.first?.task.process == "Third")
    #expect(remote.snapshot.leaders.first?.footprintProcessCount == nil)
}

@Test func uiTestsRequireTheMatchingAppOnTheSameSimulator() async throws {
    let runner = #"""
        145 100 0:00.$((pass*15)) 130000 /Users/private/Library/Developer/CoreSimulator/Devices/abc/data/Containers/Bundle/Application/ghi/SketchUITests-Runner.app/SketchUITests-Runner
        """#
    let same = try await reduced(simulatorProcesses + "\n" + runner)
    #expect(same.attribution == "Sketch · UI tests in Simulator")
    // Verify long UITests-Runner names retain their measured CPU time across both passes (0.78 + 0.15 = 0.93).
    #expect(same.snapshot.leaders.first?.cpuCores == 0.93)
    let prompt = try same.snapshot.prompt()
    #expect(prompt.contains("UI test runner") && !prompt.contains("Sketch"))
    let other = try await reduced(simulatorProcesses + "\n" + runner.replacingOccurrences(of: "Sketch", with: "Other"))
    #expect(other.attribution == nil)
    let separate = try await reduced(simulatorProcesses + "\n200 1 0:00.00 8000 /private/launchd_sim\n" +
                                     runner.replacingOccurrences(of: "145 100", with: "145 200"))
    #expect(separate.attribution == nil)
    let source = TaskAgent.claude.speedSuggestion
    let mac = Device.thisMac(name: "Testing")
    let recent = RecentExplanation(device: mac, source: source, time: .now, summary: same, answer: "UI tests")
    let ended = try await reduced(simulatorProcesses)
    #expect(!recent.matches(ended, on: mac, using: source))
}

@Test func invalidGroupDataAndUnrelatedAppTitlesAreIgnored() throws {
    let summary = try report("""
        LOAD 44 4
        TASK 8 640000 120 0 Editor
        GROUP 8 nan
        GROUP 8 100
        FOOTPRINT 8 inf 1
        FOOTPRINT 8 2000000 121
        SIMAPP 8 1 PrivateApp
        """)
    #expect(summary.attribution == nil)
    #expect(summary.snapshot.leaders.first?.cpuCores == 1.2)
    #expect(summary.snapshot.leaders.first?.footprintProcessCount == nil)
}

@Test func localFootprintInputIsNumericBoundedAndNeverSentOverSSH() throws {
    let local = try #require(ActivityProbe.command(for: .thisMac()))
    let input = try #require(local.stdin)
    #expect(input.count <= 4096)
    let rows = String(decoding: input, as: UTF8.self).split(separator: "\n")
    #expect(rows.count <= 120)
    #expect(rows.allSatisfy { $0.wholeMatch(of: /MEM [0-9]+ [0-9]+/) != nil })
    let device = Device(id: "mac", name: "Mac", os: "macOS", address: "100.64.0.1", dns: nil, online: true, lastSeen: nil)
    let remote = try #require(ActivityProbe.command(for: device, quick: true))
    #expect(remote.stdin == nil)
}

@Test func onlyActiveCPUWorkExtendsTheQuickSamplingInterval() throws {
    let peer = Device(id: "test", name: "Test", os: "macOS", address: "100.64.0.1", dns: nil, online: true, lastSeen: nil)
    func command(cpu: Double, gpu: Double?, quick: Bool = true) throws -> String {
        let point = Point(time: .now, cpu: cpu, gpu: gpu, ram: 50)
        return try #require(ActivityProbe.command(for: peer, quick: quick, point: point)?.arguments.last)
    }
    #expect(try command(cpu: 44, gpu: 11).contains("sleep 0.18"))
    #expect(try command(cpu: 18, gpu: nil).contains("sleep 0.18"))
    #expect(try command(cpu: 28, gpu: 96).contains("sleep 0.08"))
    #expect(try command(cpu: 3, gpu: 0).contains("sleep 0.08"))
    #expect(try command(cpu: 44, gpu: 11, quick: false).contains("full:"))
}

@Test func highRAMWithLightCPUFocusesOnGroupedMemoryLeadersIncludingWebKit() async throws {
    let rows = #"""
        446 1 0:00.$((pass*45)) 200000 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
        822 1 0:00.00 220000 /Applications/Ardia.app/Contents/MacOS/Ardia
        823 822 0:00.00 180000 /Applications/Ardia.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper
        35985 1 0:00.00 680000 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent
        82732 1 0:00.00 320000 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU
        73009 1 0:00.00 250000 /Applications/BambuStudio.app/Contents/MacOS/BambuStudio
        """#
    let memory = """
        MEM 35985 6291456
        MEM 82732 5242880
        MEM 73009 7340032
        MEM 822 3145728
        MEM 823 3145728
        """ + "\n"
    let fixtures = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() {
        [ "$1" != "-p" ] || return
        cat <<END
    \#(rows)
    END
    }
    iostat() { echo '10 12 78'; }
    ioreg() { echo '"PerformanceStatistics" = {"Device Utilization %"=8}'; pass=1; }
    sysctl() { echo 1; }
    lsof() { return 1; }
    """#
    let data = try await Discovery.runCommand(
        path: "/bin/sh",
        arguments: ["-c", fixtures + "\n" + processColumns(ActivityProbe.mac), "test", "footprints"],
        input: Data(memory.utf8)
    )
    let studioReading = Reading(
        point: Point(time: .now, cpu: 22, gpu: 8, ram: 84),
        memoryUsed: 30.2 * 1_073_741_824, memoryTotal: 36 * 1_073_741_824,
        diskFree: nil, diskTotal: nil, download: nil, upload: nil, battery: nil, onAC: true,
        uptime: 1_000, load: 2, cores: 14, chip: "Apple M4 Max"
    )
    let sample = try #require(ActivitySample(String(decoding: data, as: UTF8.self)))
    let summary = sample.summarize(sample.focus(studioReading), reading: studioReading)
    #expect(summary.resource == .ram)
    #expect(summary.headline.contains("84%"))
    #expect(summary.headline.contains("WebKit"))
    #expect(summary.headline.contains("Bambu Studio"))
    #expect(summary.headline.contains("Ardia"))
    #expect(summary.memoryHolders.map(\.name) == ["WebKit", "Bambu Studio", "Ardia"])
    #expect(summary.memoryHolders.first?.gigabytes == 11.0)
    #expect(summary.memoryHolders.first?.processCount == 2)
    let prompt = try summary.snapshot.prompt()
    #expect(prompt.contains("WebKit") && prompt.contains("BambuStudio") && prompt.contains("Ardia"))
    #expect(prompt.contains("84"))
    #expect(!prompt.contains("WindowServer"))
}

@Test func detectsGenericCodingAgentsHarnessesProjectsAndRemoteSSHJobsWithoutNoise() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "FleetAgents-\(UUID().uuidString)")
    let repo = root.appending(path: "projects/my-service")
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    try Data().write(to: repo.appending(path: "Package.swift"))
    defer { try? FileManager.default.removeItem(at: root) }

    let rows = #"""
        446 1 0:00.0$pass 100000 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
        10482 1 0:00.00 180000 /Applications/T3 Code.app/Contents/MacOS/T3 Code
        64759 10482 0:00.00 220000 /opt/homebrew/bin/antigravity
        50144 10482 0:00.00 190000 /opt/homebrew/bin/codex
        50200 50144 0:00.00 4000 /usr/bin/ssh
        50201 50144 0:00.00 4000 /usr/bin/ssh
        85581 1 0:00.00 120000 /Applications/ChatGPT.app/Contents/MacOS/ChatGPT
        85682 85581 0:00.00 50000 /Applications/ChatGPT.app/Contents/Resources/codex
        90001 1 0:00.00 2000 /usr/libexec/sshd-session
        90002 90001 0:00.00 1500 /bin/sh
        90003 90002 0:00.00 2000 /usr/sbin/iostat
        91001 1 0:00.00 2000 /usr/libexec/sshd-session
        91002 91001 0:00.00 45000 /usr/bin/swift-build
        """#
    let fixtures = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() {
        [ "$1" != "-p" ] || return
        cat <<END
    \#(rows)
    END
    }
    iostat() { echo '2 2 96'; }
    ioreg() { echo '"PerformanceStatistics" = {"Device Utilization %"=0}'; pass=1; }
    sysctl() { echo 1; }
    lsof() {
        case "$*" in
            *"-d cwd -Fpn"*) printf 'p64759\nn%s/projects/my-service\np85682\nn%s\np91002\nn%s/projects/my-service\n' "$HOME" "$HOME" "$HOME" ;;
            *-iTCP*) printf 'n100.64.0.2:22->100.64.0.1:51234\n' ;;
        esac
    }
    """#
    let data = try await Discovery.runCommand(
        path: "/bin/sh",
        arguments: ["-c", fixtures + "\n" + processColumns(ActivityProbe.mac)],
        environment: ["HOME": root.path]
    )
    let output = String(decoding: data, as: UTF8.self)
    #expect(!output.contains(root.path))
    #expect(!output.contains("iostat"))

    let quietReading = Reading(
        point: Point(time: .now, cpu: 4, gpu: 0, ram: 42),
        memoryUsed: 15 * 1_073_741_824, memoryTotal: 36 * 1_073_741_824,
        diskFree: nil, diskTotal: nil, download: nil, upload: nil, battery: nil, onAC: true,
        uptime: 1_000, load: 1, cores: 14, chip: "Apple M4 Max"
    )
    let sample = try #require(ActivitySample(output))
    let remoteOrigins: [Int32: ActivityProbe.Origin] = [91002: .init(tool: "Claude Code", folder: nil)]
    let summary = sample.summarize(sample.focus(quietReading), reading: quietReading, agentOrigins: remoteOrigins)

    // Dormant ChatGPT codex helper (0 CPU, no project, no children) is filtered out;
    // Fleet Monitor's own iostat SSH sampler (90003) is ignored.
    #expect(summary.agents.count == 3)
    let antigravity = try #require(summary.agents.first { $0.name == "Antigravity" })
    #expect(antigravity.project == "my-service")
    #expect(antigravity.host == "T3 Code")
    let codex = try #require(summary.agents.first { $0.name == "Codex" })
    #expect(codex.activity == "2 SSH sessions")
    #expect(codex.host == "T3 Code")
    #expect(codex.isBusy)
    let remoteClaude = try #require(summary.agents.first { $0.name == "Claude Code" && $0.viaSSH })
    #expect(remoteClaude.activity == "building Swift")
    #expect(remoteClaude.project == "my-service")
    #expect(remoteClaude.host == "SSH from this Mac")

    // Project title stays local and never enters the model prompt.
    let prompt = try summary.snapshot.prompt()
    #expect(prompt.contains("Antigravity") && prompt.contains("Codex") && prompt.contains("Claude Code"))
    #expect(prompt.contains("swift"))
    #expect(!prompt.contains("my-service") && !prompt.contains("ChatGPT") && !prompt.contains("iostat"))
}
