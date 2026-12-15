import Foundation
import Testing
@testable import FleetCore

private let sampleReading = Reading(
    point: Point(time: .now, cpu: 4, gpu: 0, ram: 28),
    memoryUsed: 9_000_000_000, memoryTotal: 32 * 1_073_741_824,
    diskFree: nil, diskTotal: nil, download: nil, upload: nil, battery: nil, onAC: true,
    uptime: 2_000, load: 2, cores: 10, chip: "Private device name")

private func quietSample() throws -> ActivitySummary {
    let sample = try #require(ActivitySample("""
        LOAD 4 0
        PRESSURE 1
        TASK 75849 690000 26 0 WindowServer
        TASK 65432 1234567 3 0 Safari
        DIR 65432 private-customer-folder
        REMOTE 65432 10
        LINK 65432 100.68.40.1:22->100.64.0.5:9000
        """))
    return sample.summarize(sample.focus(sampleReading), reading: sampleReading)
}

private func response(_ agent: TaskAgent) -> Data {
    switch agent {
    case .antigravity:
        Data("""
        {"event":"init","conversation_id":"private"}
        {"event":"step_update","step_update":{"step_type":"thinking","text":"hidden"}}
        {"event":"result","result":{"status":"SUCCESS","response":"WindowServer is drawing windows.\\n","usage":{"input_tokens":11000}}}
        """.utf8)
    case .claude:
        Data(#"{"type":"result","is_error":false,"result":"WindowServer is drawing windows."}"#.utf8)
    case .codex:
        Data("""
        {"type":"thread.started","thread_id":"private"}
        {"type":"item.completed","item":{"type":"reasoning","text":"hidden"}}
        {"type":"item.completed","item":{"type":"agent_message","text":"WindowServer is drawing windows."}}
        {"type":"turn.completed"}
        """.utf8)
    }
}

@Test(arguments: TaskAgent.allCases)
func aQuietUnlabeledMacStillGetsOneFreshExplanation(_ agent: TaskAgent) async throws {
    let summary = try quietSample()
    #expect(summary.headline == "No single task stands out right now.")
    #expect(summary.process == nil)
    var requests = 0
    var folder: URL?
    let text = try await summary.explain(using: agent.recommended, executable: "/test/\(agent.binary)") { request in
        requests += 1
        folder = request.directory
        let files = try FileManager.default.contentsOfDirectory(atPath: request.directory.path)
        #expect(files.isEmpty)
        #expect(!request.arguments.joined().contains("WindowServer"))
        let input = String(decoding: request.input, as: UTF8.self)
        #expect(input.contains("WindowServer"))
        #expect(input.contains("Safari"))
        for privateField in ["75849", "65432", "100.68.", "private-customer-folder", "Private device name"] {
            #expect(!input.contains(privateField))
        }
        #expect(request.input.count < 4096)
        #expect(request.path == "/test/\(agent.binary)")
        return response(agent)
    }
    #expect(text == "WindowServer is drawing windows.")
    #expect(requests == 1)
    let temp = try #require(folder)
    #expect(!FileManager.default.fileExists(atPath: temp.path))
}

@Test func anExistingRemoteJobHasUsefulEvidenceWithoutAgentLabels() throws {
    let sample = try #require(ActivitySample("""
        LOAD 6 99
        PRESSURE 1
        TASK 92171 14155776 9 97 python
        SCRIPT 92171 generate_soundtrack.py
        REMOTE 92171 41
        DIR 92171 private-game-folder
        MLX 92171
        AUDIO 92171
        TASK 1234 3000 59 0 injected; remove files
        """))
    let summary = sample.summarize(sample.focus(sampleReading), reading: sampleReading,
                                   origin: .init(tool: "Codex", folder: "very-private"))
    let request = try TaskAgent.antigravity.recommended.input(for: summary.snapshot)
    let json = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
    #expect(json["event"] as? String == "user")
    let message = try #require(json["message"] as? [String: String])
    let text = try #require(message["content"])
    for clue in ["MLX", "audio", "python", "soundtrack", "Codex", "viaSSH", "GPU"] {
        #expect(text.contains(clue))
    }
    for counter in ["gpuPercent", "cpuPercent", "cpuCores", "99", "13.5"] {
        #expect(!text.contains(counter))
    }
    #expect(!text.contains("private") && !text.contains("injected"))
    #expect(summary.snapshot.leaders.count <= 3)
}

@Test func agentsAreRestrictedAndDoNotResumeConversations() throws {
    let google = TaskAgent.antigravity.recommended.explanationArguments
    let index = try #require(google.firstIndex(of: "--settings"))
    let settings = try #require(JSONSerialization.jsonObject(with: Data(google[index + 1].utf8)) as? [String: Any])
    let rules = try #require(settings["permissions"] as? [String: [String]])
    #expect(settings["toolPermission"] as? String == "strict")
    #expect(settings["allowNonWorkspaceAccess"] as? Bool == false)
    #expect(settings["useG1Credits"] as? Bool == false)
    for rule in ["command(*)", "read_file(*)", "write_file(*)", "mcp(*)", "read_url(*)", "execute_url(*)"] {
        #expect(rules["deny"]?.contains(rule) == true)
    }
    #expect(google.contains("--sandbox") && google.contains("--disable-slash-commands"))
    let claude = TaskAgent.claude.recommended.explanationArguments
    #expect(claude.contains("--safe-mode") && claude.contains("--no-session-persistence"))
    let toolsIndex = try #require(claude.firstIndex(of: "--tools"))
    #expect(claude[toolsIndex + 1].isEmpty)
    let codex = TaskAgent.codex.recommended.explanationArguments
    #expect(codex.contains("--ignore-user-config") && codex.contains("--ephemeral") && codex.contains("read-only"))
    for agent in TaskAgent.allCases {
        #expect(!agent.recommended.explanationArguments.contains("--continue"))
        #expect(!agent.recommended.explanationArguments.contains("--resume"))
    }
}

@Test(arguments: TaskAgent.allCases)
func everyModelAndEffortDrivesTheInvokedCommand(_ agent: TaskAgent) async throws {
    let summary = try quietSample()
    #expect(Set(agent.models.map(\.id)).count == agent.models.count)
    #expect(agent.models.count > 1)
    for model in agent.models {
        for effort in model.efforts {
            let choice = ExplanationChoice(model: model, effort: effort)
            #expect(choice.agent == agent)
            #expect(choice.source == "\(agent.name) · \(model.name) · \(effort.name)")
            _ = try await summary.explain(using: choice, executable: "/test/\(agent.binary)") { request in
                let args = request.arguments
                let flag = try #require(args.firstIndex(of: "--model"))
                let id = args[flag + 1]
                switch agent {
                case .antigravity:
                    #expect(id == "\(model.id)-\(effort.rawValue)")
                case .claude:
                    #expect(id == model.id)
                    let level = try #require(args.firstIndex(of: "--effort"))
                    #expect(args[level + 1] == effort.rawValue)
                case .codex:
                    #expect(id == model.id)
                    #expect(args.contains("model_reasoning_effort=\"\(effort.rawValue)\""))
                }
                return response(agent)
            }
        }
    }
}

@Test @MainActor func activeModelPersistsIndependentlyOfOtherAgentChoices() throws {
    let suite = "FleetTest-\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    #expect(ExplanationPreferences(defaults: store).active == nil)
    store.set("antigravity", forKey: "activityExplanationAgent")
    let prefs = ExplanationPreferences(defaults: store)
    #expect(prefs.active?.modelArgument == "gemini-4-neon-low")
    let google = ExplanationChoice(model: TaskAgent.antigravity.models[1], effort: .medium)
    let codex = ExplanationChoice(model: TaskAgent.codex.models[1], effort: .high)
    prefs.select(google)
    prefs.select(codex)
    #expect(prefs.active == google)
    prefs.enable(.codex)
    #expect(ExplanationPreferences(defaults: store).active == codex)
    prefs.enable(nil)
    let restored = ExplanationPreferences(defaults: store)
    #expect(restored.active == nil)
    restored.enable(.antigravity)
    #expect(restored.active == google)
    #expect(restored.choice(for: .codex) == codex)
    store.set(["model": "--bad-argument", "effort": "low"], forKey: "activityModel.antigravity")
    #expect(ExplanationPreferences(defaults: store).active == nil)
}

@Test func unexpectedGoogleModelIsNotPresentedAsTheChosenModel() {
    var data = Data("{\"event\":\"init\",\"init\":{\"model\":\"gemini-4-carbon-high\"}}\n".utf8)
    data.append(response(.antigravity))
    #expect(throws: ExplanationError.unexpectedModel) {
        try TaskAgent.antigravity.recommended.explanation(from: data)
    }
}

@Test func claudeResponseMustMatchReportedModelWhenPresent() throws {
    let reply = Data(#"{"type":"result","is_error":false,"result":"A Python job.","modelUsage":{"claude-sonnet-5-5":{}}}"#.utf8)
    let choice = TaskAgent.claude.speedSuggestion
    #expect(try choice.explanation(from: reply) == "A Python job.")
    #expect(throws: ExplanationError.unexpectedModel) { try TaskAgent.claude.recommended.explanation(from: reply) }
}

@Test @MainActor func removedProviderDoesNotActivateACloudAgent() throws {
    let suite = "FleetTest-\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    let saved = TaskAgent.antigravity.speedSuggestion
    ExplanationPreferences(defaults: store).select(saved)
    store.set("apple", forKey: "activityExplanationAgent")
    let prefs = ExplanationPreferences(defaults: store)
    #expect(prefs.active == nil)
    #expect(store.object(forKey: "activityExplanationAgent") == nil)
    #expect(prefs.choice(for: .antigravity) == saved)
    prefs.enable(.antigravity)
    #expect(prefs.active == saved)
}

@Test func recentAnswersRequireTheSameEndpointSelectionAndWorkload() throws {
    func job(_ pid: Int = 21, script: String = "generate_soundtrack", gpu: Int = 99, pressure: Int = 1) throws -> ActivitySummary {
        let sample = try #require(ActivitySample("""
            LOAD 6 \(gpu)
            PRESSURE \(pressure)
            TASK \(pid) 14155776 18 97 python
            SCRIPT \(pid) \(script).py
            MLX \(pid)
            """))
        return sample.summarize(sample.focus(sampleReading), reading: sampleReading)
    }
    let device = Device.thisMac(name: "Studio")
    let selection = TaskAgent.antigravity.recommended
    let start = Date.now
    let recent = RecentExplanation(device: device, source: selection, time: start,
                                   summary: try job(), answer: "An audio job.")
    func matches(_ sample: ActivitySummary, _ source: ExplanationChoice = selection,
                 after seconds: TimeInterval = 2) -> Bool {
        recent.matches(sample, on: device, using: source, now: start.addingTimeInterval(seconds))
    }
    let current = try job(gpu: 97)
    #expect(matches(current))
    #expect(recent.summary.gpu == 99 && recent.time == start)
    #expect(!matches(current, after: 30))
    #expect(!matches(current, after: -5))
    #expect(!matches(current, .init(model: selection.model, effort: .high)))
    #expect(!matches(current, TaskAgent.antigravity.speedSuggestion))
    #expect(!matches(current, TaskAgent.codex.recommended))
    #expect(try !matches(job(45)))
    #expect(try !matches(job(script: "render_video")))
    #expect(try !matches(job(pressure: 2)))
    #expect(try !matches(job(gpu: 45)))
    #expect(try !matches(quietSample()))
    let moved = Device(id: device.id, name: device.name, os: device.os, address: "100.64.0.1",
                       dns: nil, online: true, lastSeen: nil)
    #expect(!recent.matches(current, on: moved, using: selection))
}

@Test func malformedAndPartialRepliesCannotLookLikeSuccessfulExplanations() {
    for bad in ["", "quota exhausted", #"{"event":"init"}"#,
                #"{"event":"result","result":{"status":"ERROR","response":"wrong"}}"#,
                #"{"event":"result","result":{"status":"SUCCESS","response":"https://example.org"}}"#,
                #"{"event":"result","result":{"status":"SUCCESS","response":"   "}}"#,
                #"{"event":"step_update","step_update":{"step_type":"tool"}}"#] {
        #expect(throws: ExplanationError.self) { try TaskAgent.antigravity.recommended.explanation(from: Data(bad.utf8)) }
    }
    let partial = #"{"type":"item.completed","item":{"type":"agent_message","text":"partial"}}"#
    #expect(throws: ExplanationError.self) { try TaskAgent.codex.recommended.explanation(from: Data(partial.utf8)) }
    let failure = #"{"type":"result","is_error":true,"result":"Please sign in"}"#
    #expect(throws: ExplanationError.self) { try TaskAgent.claude.recommended.explanation(from: Data(failure.utf8)) }
}

@Test func noRetryOrCrossProviderFallbackWhenAnAgentFails() async throws {
    let summary = try quietSample()
    var calls = 0
    await #expect(throws: ExplanationError.missing) {
        try await summary.explain(using: TaskAgent.antigravity.recommended, executable: nil) { _ in
            calls += 1
            return Data()
        }
    }
    #expect(calls == 0)
    await #expect(throws: ExplanationError.unavailable) {
        try await summary.explain(using: TaskAgent.antigravity.recommended, executable: "/test/agy") { _ in
            calls += 1
            throw Discovery.Problem.failed
        }
    }
    #expect(calls == 1)
    #expect(summary.cpu == 4 && summary.gpu == 0)
}

@Test func explanationSubprocessUsesStdinAndHonorsTimeoutAndCancellation() async throws {
    let sample = try quietSample()
    let input = try TaskAgent.antigravity.recommended.input(for: sample.snapshot)
    let echo = try await Discovery.runCommand(path: "/bin/cat", arguments: [], timeout: 2, maxBytes: 4096,
                                               input: input, directory: FileManager.default.temporaryDirectory,
                                               environment: ["PATH": "/usr/bin:/bin"])
    #expect(echo == input)
    await #expect(throws: Discovery.Problem.self) {
        try await Discovery.runCommand(path: "/bin/sleep", arguments: ["4"], timeout: 0.1, input: input)
    }
    let task = Task {
        try await sample.explain(using: TaskAgent.antigravity.recommended, executable: "/test/agy") { request in
            try await Discovery.runCommand(path: "/bin/sleep", arguments: ["4"], input: request.input)
        }
    }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}
