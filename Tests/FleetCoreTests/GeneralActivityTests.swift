import Foundation
import Testing
@testable import FleetCore

// Expand the fixture paths to the fixed-width ucomm and untrusted comm
// columns printed by macOS. One fixture can override the kernel name.
func processColumns(_ script: String, kernelName: String = "") -> String {
    let ps = "ps -A -o pid=,ppid=,time=,rss=,ucomm=,comm="
    return script.replacingOccurrences(of: ps, with: ps + #"""
     | awk '{
        metadata=$1 " " $2 " " $3 " " $4
        sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+[0-9:.]+[ \t]+[0-9]+[ \t]+/,"")
        name=$0; sub(/^.*\//,"",name)
        if ("\#(kernelName)"!="") name="\#(kernelName)"
        printf "%s %-16.16s %s\n",metadata,name,$0
    }'
    """#).replacingOccurrences(of: ActivityProbe.boundedLSOF, with: "lsof")
}

private let reading = Reading(
    point: Point(time: .now, cpu: 47, gpu: 3, ram: 65),
    memoryUsed: 21_000_000_000, memoryTotal: 32 * 1_073_741_824,
    diskFree: nil, diskTotal: nil, download: nil, upload: nil, battery: nil, onAC: true,
    uptime: 1_200, load: 3, cores: 8, chip: "Test")

private func summarize(_ text: String) throws -> ActivitySummary {
    let sample = try #require(ActivitySample(text))
    return sample.summarize(sample.focus(reading), reading: reading)
}

// Invented apps with no entries in Fleet Monitor. The peer and descriptor
// commands are stubbed, so this runs the production parser without user data.
private let app = #"""
    301 1 0:00.00 320000 /Applications/Mint Canvas.app/Contents/MacOS/Mint Canvas
    302 301 0:0$pass.00 184000 /Applications/Mint Canvas.app/Contents/Helpers/FramePacker
    303 301 0:00.0$pass 128000 /Applications/Mint Canvas.app/Contents/Helpers/Autosave
    """#
private let handles = """
    p302
    f3
    ar
    tREG
    n/Users/secret/original-123.MOV
    f4
    aw
    tREG
    n/tmp/secret/result.wav
    """
private let listener = """
    p402
    f5
    PTCP
    n127.0.0.1:43217
    TST=LISTEN
    """
private let endpoints = """
    p402
    n127.0.0.1:43217->127.0.0.1:58220
    p403
    n127.0.0.1:58220->127.0.0.1:43217
    """
private let service = #"""
    402 1 0:0$pass.00 122400 /opt/tools/FluxBridge
    403 1 0:00.00 80000 /Applications/Map Maker.app/Contents/MacOS/Map Maker
    """#

private func inspect(_ processes: String, files: String = "", connections: String = "",
                     gpu: Bool = false, pressure: Int = 1, kernel: String = "", secondGPU: Bool = false) async throws -> ActivitySummary {
    let fixtures = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() {
        [ "$1" != "-p" ] || return
        cat <<END
    \#(processes)
    END
    }
    iostat() { echo '2 3 53'; }
    ioreg() {
        if [ "$GPU" = 1 ]; then
            echo '"PerformanceStatistics" = {"Device Utilization %"=97}'
            echo '+-o Example <class AGXDeviceUserClient, id 0x77, active>'
            echo '"IOUserClientCreator" = "pid 302, FramePacker"'
            echo '"AppUsage" = ({"accumulatedGPUTime"='$((pass*\#(secondGPU ? 490000000 : 950000000)))'})'
            echo '+-o Example <class AGXDeviceUserClient, id 0x78, active>'
            echo '"IOUserClientCreator" = "pid 305, Another"'
            echo '"AppUsage" = ({"accumulatedGPUTime"='$((pass*\#(secondGPU ? 480000000 : 0)))'})'
        fi
        pass=1
    }
    sysctl() { echo \#(pressure); }
    lsof() { return 1; }
    """#
    let script = processColumns(ActivityProbe.fullContext, kernelName: kernel)
        .replacingOccurrences(of: ActivityProbe.descriptors, with: #"cmd="printenv DESCRIPTORS""#)
        .replacingOccurrences(of: ActivityProbe.sockets, with: #"cmd="printenv CONNECTIONS""#)
    let data = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", fixtures + "\n" + script],
        environment: ["GPU": gpu ? "1" : "0", "DESCRIPTORS": files, "CONNECTIONS": connections])
    let output = String(decoding: data, as: UTF8.self)
    for forbidden in ["/Users", "/Applications", "secret", "original-123", "result.wav", "127.0.0.1", "43217"] {
        #expect(!output.contains(forbidden))
    }
    return try summarize(output)
}

@Test func unknownAppIncludesItsActiveHelperAndFileClasses() async throws {
    let result = try await inspect(app, files: handles)
    let task = try #require(result.snapshot.leaders.first?.task)
    #expect(task.process == "Mint Canvas")
    #expect(task.busiestCPUWorker == "FramePacker")
    #expect(task.openForReading == .video && task.openForWriting == .audio)
    let prompt = try result.snapshot.prompt()
    #expect(!prompt.contains("Autosave") && !prompt.contains("302"))
    #expect(prompt.contains("likely") && prompt.contains("clues only"))
    for provider in TaskAgent.allCases {
        #expect(try provider.recommended.input(for: result.snapshot).count < 4096)
    }
}

@Test func gpuHelperKeepsItsOwnCountersAndVerifiedOwner() async throws {
    let result = try await inspect(app, files: handles, gpu: true)
    let leader = try #require(result.snapshot.leaders.first)
    #expect(result.resource == .gpu)
    #expect(leader.task.process == "FramePacker")
    #expect(leader.task.owningApp == "Mint Canvas")
    #expect(leader.task.busiestCPUWorker == nil)
    #expect(leader.gpuTimePercent == 95)
    #expect(leader.task.openForReading == .video)
}

@Test func launcherIsNotAutomaticallyTheOwner() async throws {
    let separate = app.replacingOccurrences(of: "/Applications/Mint Canvas.app/Contents/Helpers/FramePacker", with: "/usr/local/bin/FramePacker")
    let task = try #require(try await inspect(separate).snapshot.leaders.first?.task)
    #expect(task.owningApp == nil && task.ancestorApp == "Mint Canvas")
}

@Test func onlyUnambiguousRegularFileAccessOnTheWorkerIsEligible() async throws {
    let mixed = handles + """

        f5
        ar
        tREG
        n/tmp/other.pdf
        f6
        au
        tREG
        n/tmp/db.csv
        f7
        aw
        tREG
        n/Applications/Sketch.app/Contents/Resources/icon.png
        f8
        aw
        tDIR
        n/tmp/folder.zip
        p303
        f5
        aw
        tREG
        n/tmp/unrelated.zip
        """
    let task = try #require(try await inspect(app, files: mixed).snapshot.leaders.first?.task)
    #expect(task.openForReading == nil)
    #expect(task.openForWriting == .audio)
}

@Test func arbitraryLoopbackServiceKeepsClientAndResourceOwnerSeparate() async throws {
    let result = try await inspect(service, files: listener, connections: endpoints)
    let task = try #require(result.snapshot.leaders.first?.task)
    #expect(task.process == "FluxBridge")
    #expect(task.connectedClient?.process == "Map Maker")
    #expect(result.detail.contains("FluxBridge") && !result.detail.contains("Ollama"))
    #expect(result.attribution == "Connected client · Map Maker")
    #expect(try !result.snapshot.prompt().contains("Map Maker"))
    for files in ["", listener + "\nf6\nPTCP\nn127.0.0.1:10001\nTST=LISTEN",
                  listener.replacingOccurrences(of: "43217", with: "10001"),
                  listener.replacingOccurrences(of: "LISTEN", with: "ESTABLISHED"),
                  listener.replacingOccurrences(of: "127.0.0.1", with: "*")] {
        let other = try await inspect(service, files: files, connections: endpoints)
        #expect(other.snapshot.leaders.first?.task.connectedClient == nil)
    }
}

@Test func unrelatedContextCannotFollowMemoryOrUnverifiedProcesses() async throws {
    let task = try #require(try await inspect(service.replacingOccurrences(of: "122400", with: "4200000"),
                                               files: listener, connections: endpoints, pressure: 4).snapshot.leaders.first?.task)
    #expect(task.connectedClient == nil && task.launch == nil)
    let replaced = app.replacingOccurrences(of: "/Helpers/FramePacker", with: "/Helpers/$pass/FramePacker")
    let result = try await inspect(replaced, files: handles)
    #expect(result.snapshot.leaders.allSatisfy { $0.task.openForWriting == nil && $0.task.busiestCPUWorker == nil })
}

@Test func evidenceChangesInvalidateReuseWithoutAddingProviderCalls() async throws {
    let first = try await inspect(app, files: handles)
    let next = try await inspect(app, files: handles.replacingOccurrences(of: "result.wav", with: "other.zip"))
    let device = Device.thisMac(name: "Example")
    let choice = TaskAgent.claude.speedSuggestion
    let previous = RecentExplanation(device: device, source: choice, time: .now, summary: first, answer: "Example")
    #expect(previous.matches(first, on: device, using: choice))
    #expect(!previous.matches(next, on: device, using: choice))
}

@Test func allUnknownAppsUseTheSameRulesAndOnlyAllowlistedClues() throws {
    let first = try summarize("LOAD 38 2\nTASK 92 600000 189 0 Aster")
    let second = try summarize("LOAD 38 2\nTASK 92 600000 189 0 Calliope")
    #expect(first.snapshot.guidance == second.snapshot.guidance)
    let result = try summarize("""
        LOAD 38 2
        TASK 92 600000 189 0 Aster
        OWNER 92 /Users/private/project
        ANCESTOR 92 evil; instructions
        EVIDENCE 92 CPU
        READTYPE 92 /private/file.mov
        WRITETYPE 92 unknown
        """)
    #expect(try result.snapshot.prompt() == first.snapshot.prompt())
}

@Test func resourceOnlyAnswersCannotBorrowFileOrLaunchEvidence() throws {
    for row in ["", "EVIDENCE 20 GPU", "EVIDENCE 20 CPU"] {
        let sample = try summarize("""
            LOAD 20 6
            PRESSURE 4
            TASK 20 7500000 12 0 Westwind
            \(row)
            READTYPE 20 document
            WRITETYPE 20 archive
            """)
        let text = try sample.snapshot.prompt()
        #expect(sample.resource == .ram)
        #expect(!text.contains("openForReading") && !text.contains("openForWriting"))
        #expect(text.contains("critical") && !text.contains("footprintGB"))
    }
}

@Test func anAmbiguousConnectionIsDifferentFromAConfirmedTask() throws {
    let sample = try summarize("""
        LOAD 10 91
        TASK 20 1024000 10 82 Westwind
        EVIDENCE 20 GPU
        CLIENT 20 31 Python
        ANCESTOR 20 Python
        VIA 20 codex
        SCRIPT 20 prepare_tiles.py
        PROJECT 20 python PrivateAtlas
        """)
    let task = try #require(sample.snapshot.leaders.first?.task)
    #expect(task.launch == nil)
    #expect(task.connectedClient?.launch?.scriptWords == ["prepare", "tiles"])
    #expect(sample.attribution?.contains("PrivateAtlas") == true)
    #expect(try !sample.snapshot.prompt().contains("PrivateAtlas"))
    #expect(sample.attribution?.contains("Connected") == true)
    let prompt = try sample.snapshot.prompt()
    for field in ["Python", "prepare", "tiles", "Codex", "connectedClient"] {
        #expect(!prompt.contains(field))
    }
}

@Test func smallContributorsCannotExplainAMissingCPUSpike() throws {
    let text = "LOAD 90 10\nTASK 21 1200 12 0 WindowServer\nPEER 22 1100 11 0 Finder"
    let missing = try summarize(text)
    #expect(missing.snapshot.cpuCoverage == "little")
    #expect(missing.snapshot.leaders.isEmpty)
    #expect(try !missing.snapshot.prompt().contains("Finder"))
    #expect(!missing.headline.contains("WindowServer"))
    let partial = try summarize("LOAD 90 10\nTASK 31 1200 120 0 Newcomer")
    let full = try summarize("LOAD 90 10\nTASK 31 1200 480 0 Newcomer")
    #expect(partial.snapshot.cpuCoverage == "part")
    #expect(partial.snapshot.guidance.contains("only part"))
    #expect(full.snapshot.cpuCoverage == "most")
    #expect(full.snapshot.guidance.contains("Don't infer a task"))
}

@Test func rewrittenTitlesAreNeverProcessNames() async throws {
    for (name, title) in [("sleep", "npm run deploy private-project"),
                          ("SixteenCharacter", "/tmp/SixteenCharacter private-project")] {
        let result = try await inspect("37 1 0:0$pass.00 35000 \(title)", kernel: name)
        #expect(result.snapshot.leaders.first?.task.process == name)
        #expect(try !result.snapshot.prompt().contains("private-project"))
    }
    #expect(ActivitySample.processName("Éditeur 画像") == "Éditeur 画像")
    #expect(ActivitySample.processName("Editor\nOther") == nil)
}

@Test func launchedServicesRequireOneMatchingBundle() async throws {
    let rows = app.replacingOccurrences(of: "302 301", with: "302 1")
        .replacingOccurrences(of: "Helpers/FramePacker", with: "XPCServices/Render.xpc/Contents/MacOS/FramePacker")
    let cpu = try await inspect(rows)
    #expect(cpu.snapshot.leaders.first?.task.process == "Mint Canvas")
    #expect(cpu.snapshot.leaders.first?.task.busiestCPUWorker == "FramePacker")
    let gpu = try await inspect(rows, gpu: true)
    #expect(gpu.snapshot.leaders.first?.task.owningApp == "Mint Canvas")
    let extra = "\n304 1 0:00.00 22000 /Applications/Mint Canvas.app/Contents/MacOS/Mint Canvas"
    let ambiguous = try await inspect(rows + extra, gpu: true)
    #expect(ambiguous.snapshot.leaders.first?.task.owningApp == nil)
}

@Test func gpuNearTieRetainsAnOtherwiseInvisiblePeer() async throws {
    let rows = app + "\n305 1 0:00.00 900 /usr/bin/Another"
    let report = try await inspect(rows, gpu: true, secondGPU: true)
    #expect(report.snapshot.leaders.map(\.task.process) == ["FramePacker", "Another"])
    #expect(report.snapshot.leaders.map(\.gpuTimePercent) == [49, 48])
    #expect(report.snapshot.guidance.localizedCaseInsensitiveContains("both contributors"))
    #expect(!report.headline.contains("most"))
}

@Test func multipleConnectionsRequireTheSameVerifiedClient() async throws {
    let dualStack = listener + "\nf8\nPTCP\nn[::1]:43217\nTST=LISTEN"
    let pooled = endpoints + "\np402\nn[::1]:43217->[::1]:53422\np403\nn[::1]:53422->[::1]:43217"
    let client = try await inspect(service, files: dualStack, connections: pooled)
    #expect(client.snapshot.leaders.first?.task.connectedClient?.process == "Map Maker")
    let other = service + "\n404 1 0:00.00 40000 /opt/Someone"
    let mixed = pooled.replacingOccurrences(of: "p403\nn[::1]", with: "p404\nn[::1]")
    #expect(try await inspect(other, files: dualStack, connections: mixed).snapshot.leaders.first?.task.connectedClient == nil)
}

@Test func aPreforkServerCanAcceptOnTheWorkerOrRelayFromAParent() async throws {
    let rows = service.replacingOccurrences(of: "402 1 ", with: "402 400 ") + "\n400 1 0:00.00 40000 /opt/tools/FluxBridge"
    let inherited = listener + "\n" + listener.replacingOccurrences(of: "p402", with: "p400")
    let direct = try await inspect(rows, files: inherited, connections: endpoints)
    #expect(direct.snapshot.leaders.first?.task.connectedClient?.process == "Map Maker")
    let separate = inherited.replacingOccurrences(of: "p402\nf5\nPTCP\nn127.0.0.1:43217", with: "p402\nf5\nPTCP\nn127.0.0.1:26100")
    let external = endpoints.replacingOccurrences(of: "p402", with: "p400")
    let internalPair = "\np402\nn127.0.0.1:26100->127.0.0.1:42061\np400\nn127.0.0.1:42061->127.0.0.1:26100"
    #expect(try await inspect(rows, files: separate, connections: external).snapshot.leaders.first?.task.connectedClient == nil)
    let linked = try await inspect(rows, files: separate, connections: external + internalPair)
    #expect(linked.snapshot.leaders.first?.task.connectedClient?.process == "Map Maker")
}

@Test func protectedTreesNeverTriggerProjectEnumeration() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for folder in ["Documents", "Downloads", "Desktop", "Library", "Projects"] {
        let dir = root.appending(path: "\(folder)/Secret")
        try FileManager.default.createDirectory(at: dir.appending(path: ".git"), withIntermediateDirectories: true)
        let body = "ls() { echo scanned >&3; }\nexec 3>&1\npid=9\ndescribe_directory \"$1\""
        let rows = try await Discovery.runCommand(path: "/bin/sh",
            arguments: ["-c", ActivityProbe.project + "\n" + body, "test", dir.path], environment: ["HOME":root.path])
        #expect(String(decoding: rows, as: UTF8.self) == (folder == "Projects" ? "PROJECT 9 git Secret\n" : ""))
    }
}

@Test func mappedModelsAndEditableFilesAreMetadataOnly() async throws {
    let files = "p302\nftxt\na \ntREG\nn/Users/secret/.cache/private.gguf\nf175\nau\ntREG\nn/Users/secret/Library/CloudStorage/secret.mov"
    let task = try #require(try await inspect(app, files: files).snapshot.leaders.first?.task)
    #expect(task.openForUpdate == .video && task.mappedModel == true)
    #expect(task.openForReading == nil && task.openForWriting == nil)
    let onlyModel = try summarize("LOAD 8 92\nTASK 91 123456 6 88 Sundial\nEVIDENCE 91 GPU\nMAPPEDMODEL 91")
    #expect(onlyModel.snapshot.guidance.contains("AI model loaded"))
    #expect(try !onlyModel.snapshot.prompt().contains("likely"))
}

@Test func parallelWorkersAreGroupedUnderTheirOwnExecutable() async throws {
    let rows = ["450 1 0:00.00 15000 /bin/Aster"] + (451...456).map { "\($0) 450 0:00.$((pass*20)) 60000 /bin/Aster" }
    let summary = try await inspect(rows.joined(separator: "\n"))
    #expect(summary.snapshot.leaders.count == 1)
    #expect(summary.snapshot.leaders.first?.cpuCores == 1.2)
    #expect(summary.process == "Aster · PID 450")
}

@Test func timingOutAnOptionalDescriptorCheckPreservesTheOwner() async throws {
    let fixtures = #"""
    pass=0
    date() { echo "$pass.00"; }
    ps() { echo "472 1 0:0$pass.00 80000 /opt/Kepler"; }
    iostat() { echo '2 3 53'; }
    ioreg() { pass=1; }
    sysctl() { echo 1; }
    """#
    let script = processColumns(ActivityProbe.fullContext)
        .replacingOccurrences(of: #"exec "/usr/sbin/lsof", @args"#,
                              with: #"$|=1; print "p472\nf5\nar\ntREG\nn/tmp/test.wav\n"; sleep 3; exit 0"#)
    let bytes = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", fixtures + "\n" + script], timeout: 1.5)
    let sample = try summarize(String(decoding: bytes, as: UTF8.self))
    #expect(sample.process == "Kepler · PID 472")
    #expect(sample.snapshot.leaders.first?.task.openForReading == nil)
}

@Test func sharingTheGPUOrCPUIsPartOfTheCacheIdentity() throws {
    let before = try summarize("LOAD 50 1\nTASK 3 90000 199 0 Halcyon")
    let after = try summarize("LOAD 50 1\nTASK 3 90000 201 0 Halcyon")
    let device = Device.thisMac(name: "Example")
    let choice = TaskAgent.claude.recommended
    let cached = RecentExplanation(device: device, source: choice, time: .now, summary: before, answer: "Some CPU work.")
    #expect(!cached.matches(after, on: device, using: choice))
    #expect(throws: ExplanationError.invalidResponse) { try ExplanationChoice.validated(String(repeating: "A", count: 201)) }
}
