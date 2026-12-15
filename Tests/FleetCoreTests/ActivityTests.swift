import Foundation
import Testing
@testable import FleetCore

private let reading = Reading(
    point: Point(time: .now, cpu: 7, gpu: 98, ram: 50),
    memoryUsed: 32 * 1_073_741_824, memoryTotal: 64 * 1_073_741_824,
    diskFree: nil, diskTotal: nil, download: nil, upload: nil, battery: nil, onAC: true,
    uptime: 500, load: 2, cores: 10, chip: "Apple Silicon")

private func explain(_ text: String, origin: ActivityProbe.Origin? = nil) throws -> ActivitySummary {
    let sample = try #require(ActivitySample(text))
    return sample.summarize(sample.focus(reading), reading: reading, origin: origin)
}

@Test func audioJobIsIdentifiedFromIntervalAndLauncherEvidence() async throws {
    // Two GPU queues on the same client, properties in different orders, and
    // another client's larger lifetime counter with no work in this interval.
    let tools = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() {
        if [ "$1" = "-p" ]; then
            echo 'python -u /private/tmp/project/render.py --key private-argument'
            return
        fi
        echo '  8 1 0:01.05 100 sshd-session: user'
        echo '  9 8 0:01.00 200 sh'
        echo " 10 9 0:10.0$pass 14155776 python"
        echo " 11 1 1:0$pass.00 2000 Other App"
        echo ' 12 1 0:02.00 5000 Background'
    }
    iostat() { echo '3 4 93'; }
    ioreg() {
        echo '"PerformanceStatistics" = {"Device Utilization %"=99}'
        echo '+-o Example <class AGXDeviceUserClient, id 0xaa, active>'
        echo '"IOUserClientCreator" = "pid 10, python"'
        echo '"AppUsage" = ({"accumulatedGPUTime"='$((300000000+pass*500000000))'},{"accumulatedGPUTime"='$((400000000+pass*490000000))'})'
        echo '+-o Example <class AGXDeviceUserClient, id 0xbb, active>'
        echo '"AppUsage" = ({"accumulatedGPUTime"=9999999999999})'
        echo '"IOUserClientCreator" = "pid 12, Background"'
        pass=1
    }
    sysctl() { echo 1; }
    lsof() {
        case "$*" in
            *-iTCP*) printf 'n127.0.0.1:80->127.0.0.1:9090\nn100.64.0.1:9000->100.64.0.2:8080\nn100.64.0.1:22->100.64.0.2:5000\n';;
            *" -d cwd,txt "*) printf 'fcwd\nn/private/tmp/project\nftxt\nn/venv/site-packages/mlx/core.so\nn/venv/site-packages/_soundfile_data/libsndfile.dylib\n';;
        esac
    }
    """#
    let bytes = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", tools + "\n" + processColumns(ActivityProbe.mac)])
    let output = String(decoding: bytes, as: UTF8.self)
    #expect(!output.contains("private-argument"))
    #expect(!output.contains("/private/"))
    #expect(!output.contains("Background"))
    #expect(output.contains("LINK 10 100.64.0.1:22->100.64.0.2:5000"))
    #expect(!output.contains("127.0.0.1"))
    let links = try #require(ActivitySample(output)?.jobs.first { $0.pid == 10 }?.links)
    #expect(links.count == 2)
    #expect(ActivityProbe.clientPID(links: links, address: "100.64.0.1",
                                    connections: "p321\ncssh\nn100.64.0.2:5000->100.64.0.1:22") == 321)
    let report = try explain(output, origin: .init(tool: "Codex", folder: "my-game"))
    #expect(report.resource == .gpu)
    #expect(report.cpu == 7 && report.gpu == 99)
    #expect(report.headline == "An AI audio job is using most of the GPU.")
    #expect(report.detail.contains("Codex launched render.py from this Mac’s my-game folder."))
    #expect(report.detail.contains("13.5 GB"))
    #expect(report.detail.contains("Memory pressure is normal."))
    #expect(report.process == "python · PID 10")
    let task = try #require(TaskLabel(agent: .codex, title: "Generating a game soundtrack"))
    let labeled = try explain(output, origin: .init(tool: "Codex", folder: nil, label: task))
    #expect(labeled.headline == task.title)
    #expect(labeled.detail.contains("Codex started this task over SSH from this Mac."))
    #expect(labeled.detail.contains("most of the GPU"))
    #expect(labeled.detail.contains("13.5 GB"))
    let remote = try explain(output)
    #expect(remote.detail.contains("over SSH"))
    #expect(!remote.detail.contains("Codex"))
}

@Test func matchingOriginRequiresBothEndpointsAndAnSSHClient() {
    let connections = """
    p123
    cssh
    n100.64.0.2:8888->100.64.0.1:22
    p345
    csshd
    n100.64.0.2:5000->100.64.0.1:22
    p567
    cssh
    n100.64.0.2:5000->100.64.0.1:22
    """
    func pid(_ link: String) -> Int32? {
        ActivityProbe.clientPID(links: [link], address: "100.64.0.1", connections: connections)
    }
    #expect(pid("100.64.0.1:22->100.64.0.2:5000") == 567)
    #expect(pid("100.64.0.1:22->100.64.0.2:5001") == nil)
    #expect(pid("100.64.0.10:22->100.64.0.2:5000") == nil)
    #expect(pid("100.64.0.1:23->100.64.0.2:5000") == nil)
    #expect(pid("100.64.0.1:22->100.64.0.3:5000") == nil)
    #expect(ActivityProbe.clientPID(links: ["100.64.0.1:22->100.64.0.2:8888","100.64.0.1:22->100.64.0.2:5000"],
                                    address: "100.64.0.1", connections: connections) == nil)
}

@Test func quickSamplingUsesLiveCPUAndFractionalProcessTime() async throws {
    let tools = #"""
    pass=0
    date() { echo "12.$pass"; }
    ps() { echo "  12 1 0:00.$pass 1024 WindowServer"; }
    sleep() { [ "$1" = 0.08 ] && pass=08; }
    iostat() { echo '0 0 80'; }
    ioreg() { echo '"PerformanceStatistics" = {"Device Utilization %"=25}'; }
    sysctl() { echo 1; }
    """#
    let bytes = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", tools + "\n" + processColumns(ActivityProbe.quickMac)])
    let output = String(decoding: bytes, as: UTF8.self)
    #expect(ActivitySample(output) == nil)
    #expect(ActivitySample(output, liveCPU: .infinity) == nil)
    let sample = try #require(ActivitySample(output, liveCPU: 18.5))
    #expect(sample.cpu == 18.5 && sample.gpu == 25)
    #expect(sample.jobs.first?.cpu == 100)
}

@Test(arguments: [ActivityProbe.mac, ActivityProbe.quickMac])
func compilerProbeSkipsArgumentsAndOpenFilesOnOlderMacs(_ script: String) async throws {
    let tools = #"""
    pass=0
    date() { echo "12.N"; }
    ps() {
        if [ "$1" = "-p" ]; then echo 'clang private.py'; return; fi
        echo '  7 1 0:01.00 10 Antigravity'
        echo "  8 7 0:0$pass.00 400 clang"
    }
    iostat() { echo '0 0 30'; }
    ioreg() { pass=1; }
    sysctl() { echo 1; }
    lsof() {
        case "$*" in
            *" -d cwd "*) echo 'n/Users/test/game';;
            *) echo 'n/Users/test/private';;
        esac
    }
    """#
    let data = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", tools + "\n" + processColumns(script)])
    let output = String(decoding: data, as: UTF8.self)
    #expect(output.contains("LOAD 70 -"))
    #expect(output.contains("TASK 8 400 100 0 clang"))
    #expect(output.contains("VIA 8 Antigravity"))
    #expect(output.contains("DIR 8 game"))
    #expect(!output.contains("private"))
}

@Test func launcherMatchesOnlyWholeExecutableNames() async throws {
    let tools = #"""
    ps() { printf '  40 1 %s\n  41 40 %s\n' "$agent" "$client"; }
    lsof() { :; }
    """#
    func launcher(_ tool: String, _ client: String = "ssh") async throws -> String {
        let data = try await Discovery.runCommand(path: "/bin/sh", arguments: [
            "-c", "agent=$2; client=$3\n" + tools + "\n" + ActivityProbe.launcher, "sh", "41", tool, client
        ])
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
    for tool in ["codex", "claude", "agy", "antigravity", "Antigravity", "antigravity-cli"] {
        let result = try await launcher(tool)
        #expect(result == tool)
        #expect(TaskAgent.allCases.contains { $0.matches(result) })
    }
    #expect(try await launcher("Antigravity Helper") == "ssh")
    await #expect(throws: (any Error).self) { try await launcher("codex", "ssh helper") }
}

@Test func unmeasuredGPUWorkIsNotBlamedOnTheCPUOrRAMLeader() throws {
    let report = try explain("LOAD 13 97\nTASK 5 22000000 90 0.1 Some App")
    #expect(report.resource == .gpu)
    #expect(report.process == nil)
    #expect(report.snapshot.leaders.first?.task.launch?.scriptWords == nil)
    #expect(!report.detail.contains("Some App"))
    #expect(!report.detail.contains("normal"))
}

@Test func aGenericAudioJobDoesNotInviteASpecificGuess() throws {
    let report = try explain("""
        LOAD 4 99
        TASK 14 14155776 3 99 python
        MLX 14
        AUDIO 14
        SCRIPT 14 perform.py
        PRESSURE 1
        """)
    #expect(report.snapshot.leaders.first?.task.launch?.scriptWords == nil)
    #expect(report.headline == "An AI audio job is using most of the GPU.")
    #expect(report.detail.contains("perform.py"))
    #expect(report.detail.contains("13.5 GB"))
}

@Test func scriptDescriptionsCannotReplaceMeasuredFacts() throws {
    let report = try explain("""
        LOAD 7 99
        TASK 14 14155776 3 99 python
        SCRIPT 14 transcribe_podcast.py
        """)
    #expect(report.snapshot.leaders.first?.task.launch?.scriptWords == ["transcribe", "podcast"])
    #expect(report.headline == "A Python job is using most of the GPU.")
    #expect(report.detail.contains("13.5 GB"))
}

@Test func onlyDescriptiveScriptNamesBecomeAgentClues() throws {
    let input = "LOAD 78 -\nTASK 2 114500 632 0 node\nSCRIPT 2 "
    for name in ["main.js", "run.js", "--key", "task.123.js", "a/b.js", "main.js --token=hidden",
                 "merge_acme_private.js", "clientAccount.js"] {
        let report = try explain(input + name)
        #expect(report.snapshot.leaders.first?.task.launch?.scriptWords == nil)
    }
    let report = try explain(input + "generateThumbnails.js")
    #expect(report.snapshot.leaders.first?.task.launch?.scriptWords == ["generate", "thumbnails"])
}

@Test func identifiesBusyBuildAndKeepsIdleSamplesQuiet() throws {
    let build = try explain("LOAD 78 -\nTASK 2 114500 632 0 swift-frontend\nDIR 2 game")
    #expect(build.gpu == nil && build.resource == .cpu)
    #expect(build.headline.contains("build") && build.headline.contains("6.3 CPU cores"))
    #expect(build.detail.contains("game"))
    let spotlight = try explain("LOAD 25 0\nTASK 19 42000 72 0 spotlightknowled\nPRESSURE 1")
    #expect(spotlight.resource == .cpu)
    #expect(spotlight.headline.contains("Spotlight indexing"))
    #expect(spotlight.snapshot.leaders.first?.task.process == "spotlightknowled")
    let localAI = try explain("LOAD 10 95\nTASK 23 1400000 5 92 ollama_llama_ser\nPRESSURE 1")
    #expect(localAI.resource == .gpu)
    #expect(localAI.headline.contains("A local AI model"))
    #expect(localAI.snapshot.leaders.first?.task.process == "ollama_llama_ser")
    let idle = try explain("LOAD 4 0\nTASK 17 420000 15 0 Other App\nPRESSURE 1")
    #expect(idle.gpu == 0 && idle.resource == nil && idle.process == nil)
    #expect(!idle.headline.contains("Other App"))
    let shared = try explain("LOAD 80 12\nTASK 17 420000 22 1 Some Helper")
    #expect(shared.resource == .cpu && shared.process == nil)
}

@Test func pressureAndResidentMemoryAreDistinct() throws {
    let sample = "TASK 17 15728640 0 0 Video Editor\nTASK 18 2048 300 99 Renderer"
    let critical = try explain("LOAD 72 98\nPRESSURE 4\n" + sample)
    #expect(critical.headline.contains("Video Editor") && critical.headline.contains("15.0 GB"))
    #expect(critical.detail.contains("critical"))
    let normal = try explain("LOAD 5 1\nPRESSURE 1\n" + sample.replacingOccurrences(of: "300 99", with: "3 0"))
    #expect(normal.resource == .ram)
    #expect(normal.detail.contains("normal"))
}

@Test func malformedActivityCannotBecomeAConfidentExplanation() throws {
    #expect(ActivitySample("LOAD nan -\nTASK 1 512 0 0 app") == nil)
    #expect(ActivitySample("LOAD 50 40\nTASK -8 512 0 0 app") == nil)
    #expect(ActivitySample("LOAD 30 50\nTASK 1 1024 -1 inf app") == nil)
    #expect(ActivitySample("LOAD 20 20\nTASK 7 512 0 0 /path/to/app") == nil)
    let safe = try explain("LOAD 60 nan\nTASK 42 8192 500 0 python\nSCRIPT 42 /path/hidden.py")
    #expect(safe.gpu == nil && !safe.detail.contains("hidden"))
}

@Test func activityIsOnDemandAndUsesTheSameVerifiedSSHOptions() throws {
    func peer(_ os: String, online: Bool = true) -> Device {
        Device(id: "remote", name: "Test", os: os, address: "100.64.0.10", dns: "test.example.ts.net",
               online: online, lastSeen: nil)
    }
    for device in [peer("macOS", online: false), peer("iOS"), peer("linux"), peer("windows")] {
        #expect(ActivityProbe.command(for: device) == nil)
    }
    let device = peer("macOS")
    let inspection = try #require(ActivityProbe.command(for: device))
    let stream = try #require(Sampler.command(for: device))
    #expect(inspection.path == stream.path)
    #expect(inspection.arguments.dropLast() == stream.arguments.dropLast())
    #expect(!Sampler.mac.contains("lsof"))
    #expect(inspection.stdin == nil)
}

@Test func activityInspectsThisMacAndCancelsPromptly() async throws {
    let summary = try await ActivitySummary.inspect(.thisMac(), reading: reading)
    #expect((0...100).contains(summary.cpu))
    #expect(!summary.headline.isEmpty)
    let task = Task { try await ActivitySummary.inspect(.thisMac(), reading: reading) }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}
