import Foundation

public struct ActivitySummary: Equatable, Sendable {
    public struct AgentSession: Equatable, Sendable {
        public let name: String
        public let host: String?
        public let activity: String?
        public let project: String?
        public let viaSSH: Bool
        public let isBusy: Bool

        public init(name: String, host: String?, activity: String?, project: String?, viaSSH: Bool, isBusy: Bool) {
            self.name = name
            self.host = host
            self.activity = activity
            self.project = project
            self.viaSSH = viaSSH
            self.isBusy = isBusy
        }
    }

    public struct MemoryHolder: Equatable, Sendable {
        public let name: String
        public let gigabytes: Double
        public let processCount: Int?
        public let isFootprint: Bool

        public init(name: String, gigabytes: Double, processCount: Int?, isFootprint: Bool) {
            self.name = name
            self.gigabytes = gigabytes
            self.processCount = processCount
            self.isFootprint = isFootprint
        }
    }

    public let headline: String
    public let detail: String
    public let cpu: Double
    public let gpu: Double?
    public let ramPercent: Int
    public let resource: Metric?
    public let process: String?
    /// Displayed locally with the answer. Never sent to the selected agent.
    public let attribution: String?
    /// Active coding agents and remote SSH work detected on the inspected Mac.
    /// Project titles stay local and never enter cloud prompts.
    public let agents: [AgentSession]
    /// Leading memory holders when RAM is high (>= 75%), under pressure, or the primary resource.
    public let memoryHolders: [MemoryHolder]
    let snapshot: AgentSnapshot
    let leaderPIDs: [Int32]

    public static func inspect(_ device: Device, reading: Reading, quick: Bool = false) async throws -> Self {
        let recent = quick && (0...6).contains(-reading.point.time.timeIntervalSinceNow)
        guard let command = ActivityProbe.command(for: device, quick: recent, point: reading.point, context: quick) else {
            throw Discovery.Problem.failed
        }
        let data = try await Discovery.runCommand(path: command.path, arguments: command.arguments,
                                                  timeout: 10, maxBytes: 16_384, input: command.stdin)
        guard let sample = ActivitySample(String(decoding: data, as: UTF8.self), liveCPU: recent ? reading.point.cpu : nil)
        else { throw Discovery.Problem.failed }
        let focus = sample.focus(reading)
        var origin: ActivityProbe.Origin?
        if device.local, let job = focus.job, let label = TaskLabels().match(localPID: job.clientPID ?? job.pid) {
            origin = ActivityProbe.Origin(tool: label.agent.name, folder: nil, label: label)
        } else if !device.local, let job = focus.job, job.remote {
            origin = try? await ActivityProbe.origin(for: job.links, device: device)
        }
        var agentOrigins = [Int32: ActivityProbe.Origin]()
        if !device.local {
            for agent in sample.agents.prefix(3) where agent.remote && !agent.links.isEmpty {
                if let resolved = try? await ActivityProbe.origin(for: agent.links, device: device) {
                    agentOrigins[agent.pid] = resolved
                }
            }
        }
        try Task.checkCancellation()
        return sample.summarize(focus, reading: reading, origin: origin, agentOrigins: agentOrigins)
    }
}

struct ActivitySample {
    enum ProjectKind: String, Sendable {
        case xcode, swift, python, node, rust, git
    }
    enum FileKind: String, Encodable, Sendable {
        case video, audio, image, archive, table, document, model
        case object = "3D"
    }

    struct DetectedAgent {
        let pid: Int32
        let process: String
        let cpu: Double
        let sshCount: Int
        let childPID: Int32?
        var host: String?
        var childName: String?
        var script: String?
        var project: String?
        var projectKind: ProjectKind?
        var remote = false
        var links = [String]()
    }

    struct Job {
        let pid: Int32
        let name: String
        let cpu: Double   // percent of one logical core
        let gpu: Double   // GPU time relative to elapsed time, not device utilization
        let bytes: Double
        var groupCPU: Double?
        var footprint: Double?
        var measuredProcesses: Int?
        var countedInGroup = false
        var simulatorApp: String?
        var simulatorCount: Int?
        var simulatorWork: String?
        var uiTestRunner = false
        var script: String?
        var directory: String?
        var clientPID: Int32?
        var client: String?
        var owner: String?
        var ancestor: String?
        var worker: String?
        var workerPID: Int32?
        var evidenceFor: Metric?
        var openForReading: FileKind?
        var openForWriting: FileKind?
        var openForUpdate: FileKind?
        var mappedModel: Bool?
        var project: String?
        var projectKind: ProjectKind?
        var slicing = false
        var via: String?
        var remote = false
        var links = [String]()
        var mlx = false
        var torch = false
        var audio = false

        var totalCPU: Double { groupCPU ?? cpu }
        var totalBytes: Double { footprint ?? bytes }
        var memory: String { String(format: "%.1f GB", totalBytes / 1_073_741_824) }

        /// Dynamic context is scoped to the sampled resource. In particular,
        /// a connected client is not evidence about retained memory.
        func scoped(to metric: Metric?) -> Self {
            guard let evidenceFor, evidenceFor != metric else { return self }
            var copy = self
            copy.openForReading = nil
            copy.openForWriting = nil
            copy.openForUpdate = nil
            copy.mappedModel = nil
            if client != nil {
                copy.client = nil
                copy.clientPID = nil
                copy.script = nil
                copy.directory = nil
                copy.project = nil
                copy.projectKind = nil
                copy.via = nil
                copy.links = []
                copy.remote = false
                copy.mlx = false
                copy.torch = false
                copy.audio = false
            }
            return copy
        }

        static func role(for name: String) -> String? {
            switch name.lowercased() {
            case "launchd_sim", "simmetalhost", "simrenderserver": return "Simulator"
            case "windowserver": return "WindowServer"
            case "bambustudio": return "Bambu Studio"
            case "mds", "mds_stores", "mdworker", "mdworker_shared", "corespotlightd", "spotlightknowled", "spotlightknowledged.updater": return "Spotlight indexing"
            case "photoanalysisd", "mediaanalysisd": return "Media analysis"
            case "backupd": return "Time Machine"
            case "swift-frontend", "swiftc", "clang", "clang++", "rustc", "xcodebuild", "swift-build": return "A software build"
            case "com.apple.webkit", "webkit": return "WebKit"
            case "com.apple.webkit.webcontent": return "A WebKit page"
            case "com.apple.webkit.gpu": return "The WebKit graphics process"
            case "ffmpeg": return "An FFmpeg media job"
            case "node": return "A Node.js job"
            case "codex": return "Codex"
            case "claude": return "Claude Code"
            case "agy", "antigravity", "antigravity-cli": return "Antigravity"
            case "opencode": return "OpenCode"
            case "ollama", "ollama_llama_ser", "ollama_llama_server", "llama-server": return "A local AI model"
            default: return nil
            }
        }

        var label: String {
            if slicing { return "A Bambu Studio slicing job" }
            if client != nil { return name }
            if audio && (mlx || torch) { return "An AI audio job" }
            if mlx { return "An MLX job" }
            if torch { return "A PyTorch job" }
            if via == "xcodebuild" || via == "swift-build" { return "A software build" }
            if name.lowercased().hasPrefix("python") { return "A Python job" }
            return Self.role(for: name) ?? name.components(separatedBy: " Helper").first ?? name
        }

        /// Concise noun label suitable for compact memory breakdowns (e.g. "Bambu Studio", "WebKit").
        var compactName: String {
            if name == "launchd_sim" { return "Simulator" }
            if let mapped = ActivitySample.agentDisplayName(for: name) { return mapped }
            switch name.lowercased() {
            case "bambustudio": return "Bambu Studio"
            case "com.apple.webkit", "com.apple.webkit.webcontent", "com.apple.webkit.gpu", "webkit": return "WebKit"
            case "ollama", "ollama_llama_ser", "ollama_llama_server", "llama-server": return "Ollama"
            default: return owner ?? name.components(separatedBy: " Helper").first ?? name
            }
        }

        func context(origin: ActivityProbe.Origin?) -> String? {
            let task = script ?? (name.lowercased().hasPrefix("python") ? "Python" : name)
            if let client {
                let tool = origin?.tool ?? ActivitySample.agentDisplayName(for: via ?? "")
                let caller = script ?? client
                if let tool { return "\(tool) launched \(caller), a local client connected to \(name)." }
                return "\(caller) has a local connection to \(name)."
            }
            if let origin {
                let source = origin.folder.map { "this Mac’s \($0) folder" } ?? "this Mac"
                if let tool = origin.tool { return "\(tool) launched \(task) from \(source)." }
                return "\(task) started over SSH from \(source)."
            }
            let launcher = via.flatMap(ActivitySample.agentDisplayName(for:))
            if remote {
                if let directory { return "\(task) is running in \(directory) over SSH." }
                return "\(task) started over SSH."
            }
            if let directory {
                let source = launcher.map { "\($0) is running" } ?? "Running"
                return "\(source) \(task) in \(directory)."
            }
            if let script { return "Running \(script)." }
            if name == "WindowServer" { return "It draws windows and manages displays." }
            return nil
        }
    }

    let cpu: Double
    let gpu: Double?
    let pressure: Int?
    let jobs: [Job]
    let agents: [DetectedAgent]

    init?(_ output: String, liveCPU: Double? = nil) {
        var cpu: Double?
        var gpu: Double?
        var pressure: Int?
        var jobs = [Int32: Job]()
        var agents = [Int32: DetectedAgent]()
        var childToAgent = [Int32: Int32]()

        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 5)
            guard fields.count >= 2 else { continue }
            if fields[0] == "LOAD", fields.count == 3 {
                let busy = fields[1] == "live" ? liveCPU : Double(fields[1])
                cpu = busy.flatMap { (0...100).contains($0) ? $0 : nil }
                gpu = Double(fields[2]).flatMap { (0...100).contains($0) ? $0 : nil }
                continue
            }
            if fields[0] == "PRESSURE" { pressure = Int(fields[1]); continue }
            guard let pid = Int32(fields[1]), pid > 0 else { continue }
            let value = fields.dropFirst(2).joined(separator: " ")
            switch fields[0] {
            case "TASK", "PEER":
                guard fields.count == 6, let kb = Double(fields[2]), (0...1e12).contains(kb),
                      let cpu = Double(fields[3]), (0...1e6).contains(cpu),
                      let gpu = Double(fields[4]), (0...1e6).contains(gpu),
                      let name = Self.clean(String(fields[5])) else { continue }
                jobs[pid] = Job(pid: pid, name: name, cpu: cpu, gpu: gpu, bytes: kb * 1024)
            case "GROUP":
                guard fields.count == 3, let job = jobs[pid],
                      let cpu = Double(fields[2]), (job.cpu...1e6).contains(cpu) else { continue }
                jobs[pid]?.groupCPU = cpu
            case "FOOTPRINT":
                guard fields.count == 4, let kb = Double(fields[2]), (1...1e12).contains(kb),
                      let count = Int(fields[3]), (1...120).contains(count) else { continue }
                jobs[pid]?.footprint = kb * 1024
                jobs[pid]?.measuredProcesses = count
            case "MEMBER": jobs[pid]?.countedInGroup = true
            case "OWNER": jobs[pid]?.owner = Self.processName(value)
            case "ANCESTOR": jobs[pid]?.ancestor = Self.processName(value)
            case "WORKER":
                guard fields.count >= 4, let id = Int32(fields[2]), id > 1, id != pid,
                      jobs[pid]?.groupCPU != nil,
                      let worker = Self.processName(fields.dropFirst(3).joined(separator: " ")) else { continue }
                jobs[pid]?.worker = worker
                jobs[pid]?.workerPID = id
            case "EVIDENCE":
                if value == "CPU" || value == "GPU" { jobs[pid]?.evidenceFor = Metric(rawValue: value) }
            case "READTYPE" where jobs[pid]?.evidenceFor != nil:
                jobs[pid]?.openForReading = FileKind(rawValue: value)
            case "WRITETYPE" where jobs[pid]?.evidenceFor != nil:
                jobs[pid]?.openForWriting = FileKind(rawValue: value)
            case "UPDATETYPE" where jobs[pid]?.evidenceFor != nil:
                jobs[pid]?.openForUpdate = FileKind(rawValue: value)
            case "MAPPEDMODEL" where jobs[pid]?.evidenceFor != nil:
                jobs[pid]?.mappedModel = true
            case "SIMAPP":
                guard fields.count >= 4, let name = jobs[pid]?.name,
                      ["launchd_sim", "SimMetalHost", "SimRenderServer", "Simulator app"].contains(name),
                      let count = Int(fields[2]), (1...100).contains(count),
                      let app = Self.clean(fields.dropFirst(3).joined(separator: " ")),
                      app.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 ._+-]{0,47}/) != nil else { continue }
                jobs[pid]?.simulatorApp = app
                jobs[pid]?.simulatorCount = count
            case "UITEST":
                if jobs[pid]?.simulatorApp != nil { jobs[pid]?.uiTestRunner = true }
            case "SIMCPU":
                guard fields.count == 4, let job = jobs[pid], job.name == "launchd_sim",
                      job.totalCPU >= 25, let app = Double(fields[2]), let display = Double(fields[3]),
                      app >= 0, display >= 0, app + display <= 100.01 else { continue }
                if app >= 65, !job.uiTestRunner {
                    jobs[pid]?.simulatorWork = "the app itself accounts for most of Simulator’s CPU time"
                } else if app <= 25, job.simulatorApp != nil {
                    jobs[pid]?.simulatorWork = display >= 15 ?
                        "most of Simulator’s CPU time goes to drawing the display and running system services, little to the app itself" :
                        "Simulator’s system services use most of its CPU time, the app itself uses little"
                } else if display >= 50 {
                    jobs[pid]?.simulatorWork = "drawing the simulated display uses most of Simulator’s CPU time"
                }
            case "REMOTE": jobs[pid]?.remote = true
            case "LINK":
                if let count = jobs[pid]?.links.count, count < 8, value.utf8.count <= 128 {
                    jobs[pid]?.links.append(value)
                }
            case "SCRIPT": jobs[pid]?.script = Self.clean(value)
            case "DIR": jobs[pid]?.directory = Self.clean(value)
            case "CLIENT":
                guard fields.count >= 4, let caller = Int32(fields[2]), caller > 1, caller != pid,
                      let job = jobs[pid], job.evidenceFor != nil, job.workerPID != caller,
                      let client = Self.processName(fields.dropFirst(3).joined(separator: " ")),
                      client != job.name else { continue }
                jobs[pid]?.clientPID = caller
                jobs[pid]?.client = client
            case "PROJECT":
                guard fields.count >= 4, let kind = ProjectKind(rawValue: String(fields[2])),
                      let title = Self.clean(fields.dropFirst(3).joined(separator: " ")),
                      title.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 ._+-]{0,47}/) != nil else { continue }
                jobs[pid]?.project = title
                jobs[pid]?.projectKind = kind
            case "SLICE":
                if jobs[pid]?.name == "BambuStudio" { jobs[pid]?.slicing = true }
            case "VIA": jobs[pid]?.via = Self.clean(value)
            case "MLX": jobs[pid]?.mlx = true
            case "TORCH": jobs[pid]?.torch = true
            case "AUDIO": jobs[pid]?.audio = true
            case "AGENT":
                guard fields.count == 6, let cpu = Double(fields[2]), (0...1e6).contains(cpu),
                      let sshCount = Int(fields[3]), (0...500).contains(sshCount),
                      let rawChild = Int32(fields[4]), rawChild >= 0,
                      let process = Self.processName(String(fields[5])) else { continue }
                let childPID = rawChild > 1 ? rawChild : nil
                agents[pid] = DetectedAgent(pid: pid, process: process, cpu: cpu, sshCount: sshCount, childPID: childPID)
                if let childPID, childPID != pid { childToAgent[childPID] = pid }
            case "AGENTHOST":
                if let host = Self.processName(value) { agents[pid]?.host = host }
            case "AGENTCHILD":
                guard fields.count >= 4, let cid = Int32(fields[2]), cid > 1,
                      let child = Self.processName(fields.dropFirst(3).joined(separator: " ")) else { continue }
                agents[pid]?.childName = child
                if cid != pid { childToAgent[cid] = pid }
            case "AGENTREMOTE":
                agents[pid]?.remote = true
            case "AGENTLINK":
                if let count = agents[pid]?.links.count, count < 4, value.utf8.count <= 128 {
                    agents[pid]?.links.append(value)
                }
            case "AGENTSCRIPT":
                agents[pid]?.script = Self.clean(value)
            case "AGENTPROJECT":
                guard fields.count >= 4, let kind = ProjectKind(rawValue: String(fields[2])),
                      let title = Self.clean(fields.dropFirst(3).joined(separator: " ")),
                      title.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 ._+-]{0,47}/) != nil else { continue }
                if let ownerPID = childToAgent[pid] {
                    // Prefer the active child's project over the agent's home-directory cwd.
                    agents[ownerPID]?.project = title
                    agents[ownerPID]?.projectKind = kind
                } else if agents[pid]?.project == nil {
                    agents[pid]?.project = title
                    agents[pid]?.projectKind = kind
                }
            default: break
            }
        }
        guard let cpu, !jobs.isEmpty else { return nil }
        self.cpu = cpu
        self.gpu = gpu
        self.pressure = pressure
        self.jobs = Array(jobs.values)
        self.agents = agents.values.sorted { lhs, rhs in
            let lActive = lhs.childName != nil || lhs.sshCount > 0 || lhs.cpu >= 2 || lhs.project != nil
            let rActive = rhs.childName != nil || rhs.sshCount > 0 || rhs.cpu >= 2 || rhs.project != nil
            if lActive != rActive { return lActive }
            if lhs.cpu != rhs.cpu { return lhs.cpu > rhs.cpu }
            return lhs.pid < rhs.pid
        }
    }

    static func clean(_ value: String) -> String? {
        guard !value.isEmpty, value != ".", value != "..", value.utf8.count <= 100, !value.contains("/"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }

    static func processName(_ value: String) -> String? {
        guard let first = value.first, first.isLetter || first.isNumber,
              value.allSatisfy({ $0.isLetter || $0.isNumber || " ._()+-".contains($0) }),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return String(value.prefix(48))
    }

    static func agentDisplayName(for process: String) -> String? {
        switch process.lowercased() {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "agy", "antigravity", "antigravity-cli": return "Antigravity"
        case "opencode": return "OpenCode"
        case "aider": return "Aider"
        case "goose": return "Goose"
        case "gemini": return "Gemini CLI"
        case "cursor-agent": return "Cursor Agent"
        case "kiro-cli": return "Kiro"
        case "cline": return "Cline"
        case "openhands": return "OpenHands"
        default: return nil
        }
    }

    static func describeTool(_ tool: String, script: String?) -> String {
        if let script { return "running \(script)" }
        switch tool.lowercased() {
        case "swift-build", "swift-frontend", "swiftc", "swift": return "building Swift"
        case "swift-test": return "running Swift tests"
        case "xcodebuild": return "running xcodebuild"
        case "cargo", "rustc": return "building Rust"
        case "clang", "clang++", "ld", "make", "cmake", "ninja", "bazel": return "compiling"
        case "pytest", "jest", "vitest", "playwright": return "running tests (\(tool))"
        case "esbuild", "vite", "webpack", "tsc", "next": return "running \(tool)"
        case "workerd", "wrangler": return "running \(tool)"
        case "ollama", "llama-server": return "running local model"
        case "ffmpeg": return "processing media"
        default:
            if tool.lowercased().hasPrefix("python") { return "running Python" }
            return "running \(tool)"
        }
    }

    typealias Focus = (metric: Metric?, job: Job?)

    // Never count a helper's CPU twice. A helper can still own GPU time
    // or be a remote machine's largest individual resident process.
    private func ranked(by key: KeyPath<Job, Double>) -> [Job] {
        jobs.filter { key != \Job.totalCPU || !$0.countedInGroup }.sorted {
            let a = $0[keyPath: key], b = $1[keyPath: key]
            return a == b ? $0.pid < $1.pid : a > b
        }
    }

    func focus(_ reading: Reading) -> Focus {
        let focus = selectResource(reading)
        return (focus.metric, focus.job?.scoped(to: focus.metric))
    }

    private func selectResource(_ reading: Reading) -> Focus {
        let graphics = ranked(by: \.gpu).first
        let processor = ranked(by: \.totalCPU).first
        let gpuLoad = gpu ?? 0
        if pressure == 4 || (pressure == 2 && max(cpu, gpuLoad) < 70) {
            let memory = ranked(by: \.totalBytes).first
            return (.ram, memory.flatMap { $0.totalBytes >= reading.memoryTotal * 0.05 ? $0 : nil })
        }
        if gpuLoad >= 40, gpuLoad >= cpu {
            // GPU time can overlap across queues. Only attribute significant measured work.
            return (.gpu, graphics.flatMap { $0.gpu >= gpuLoad * 0.25 ? $0 : nil })
        }
        if cpu >= 35 || (processor?.totalCPU ?? 0) >= 90 {
            let minimum = max(35, cpu * Double(reading.cores) * 0.15)
            return (.cpu, processor.flatMap { $0.totalCPU >= minimum ? $0 : nil })
        }
        // High RAM (>= 75%) is the standout condition when CPU and GPU aren't heavily loaded,
        // even when macOS keeps memory pressure "normal" through compression.
        if reading.point.ram >= 75 {
            let memory = ranked(by: \.totalBytes).first
            return (.ram, memory.flatMap { $0.totalBytes >= reading.memoryTotal * 0.05 ? $0 : nil })
        }
        if cpu >= 15, (processor?.totalCPU ?? 0) >= 35 {
            let minimum = max(35, cpu * Double(reading.cores) * 0.15)
            return (.cpu, processor.flatMap { $0.totalCPU >= minimum ? $0 : nil })
        }
        if let memory = ranked(by: \.totalBytes).first, memory.totalBytes >= reading.memoryTotal * 0.20 {
            return (.ram, memory)
        }
        return (nil, nil)
    }

    private func contributors(_ focus: Focus, reading: Reading) -> [Job] {
        if let job = focus.job {
            if focus.metric == .gpu, let other = ranked(by: \.gpu).dropFirst().first,
               other.gpu >= max(job.gpu * 0.65, (gpu ?? 0) * 0.25) {
                return [job, other]
            }
            if focus.metric == .cpu, let other = ranked(by: \.totalCPU).dropFirst().first,
               other.totalCPU >= job.totalCPU * 0.65 {
                return [job, other]
            }
            if focus.metric == .ram {
                let floor: Double = (pressure == 2 || pressure == 4) ? 128 * 1024 * 1024 : 512 * 1024 * 1024
                let top = Array(ranked(by: \.totalBytes).prefix(3).filter { $0.totalBytes >= floor })
                if !top.isEmpty { return top }
                return [job]
            }
            return [job]
        }
        switch focus.metric {
        case .gpu:
            return [] // CPU and memory are not evidence of GPU ownership.
        case .cpu:
            let pair = ranked(by: \.totalCPU).prefix(2).filter { $0.totalCPU >= 10 }
            // The process window can miss short-lived jobs captured by the meter.
            // A pair must clear the same coverage floor as a single leader.
            let measured = pair.reduce(0) { $0 + $1.totalCPU }
            return measured >= max(35, cpu * Double(reading.cores) * 0.15) ? pair : []
        case .ram:
            return Array(ranked(by: \.totalBytes).prefix(3).filter { $0.totalBytes >= 128 * 1024 * 1024 })
        case nil:
            let processor = ranked(by: \.totalCPU).first
            let graphics = jobs.max { $0.gpu < $1.gpu }
            let memory = ranked(by: \.totalBytes).first
            var seen = Set<Int32>()
            return [processor.flatMap { $0.totalCPU >= 10 ? $0 : nil },
                    graphics.flatMap { $0.gpu >= 5 ? $0 : nil },
                    memory.flatMap { (processor?.totalCPU ?? 0) >= 10 && $0.totalBytes >= 1_073_741_824 ? $0 : nil }]
                .compactMap { $0 }.filter { seen.insert($0.pid).inserted }
        }
    }

    private func buildAgentSessions(agentOrigins: [Int32: ActivityProbe.Origin]) -> [ActivitySummary.AgentSession] {
        var sessions = [ActivitySummary.AgentSession]()
        for item in agents {
            let remoteOrigin = agentOrigins[item.pid]
            let project = item.project ?? remoteOrigin?.folder
            let isBusy = item.childName != nil || item.sshCount > 0 || item.cpu >= 2
            // Skip dormant background daemons (e.g. bundled app helpers idling in $HOME)
            // that have no project context, no active child command, and no SSH work.
            guard isBusy || project != nil || item.remote else { continue }
            let isSSHJob = item.process == "ssh-job"
            let displayName: String
            if isSSHJob {
                displayName = remoteOrigin?.tool ?? "SSH job"
            } else {
                displayName = Self.agentDisplayName(for: item.process) ?? item.process
            }
            let host: String? = if item.remote {
                remoteOrigin != nil ? "SSH from this Mac" : "SSH"
            } else {
                item.host
            }
            var parts = [String]()
            if let child = item.childName {
                parts.append(Self.describeTool(child, script: item.script))
            }
            if item.sshCount == 1 {
                parts.append("1 SSH session")
            } else if item.sshCount > 1 {
                parts.append("\(item.sshCount) SSH sessions")
            }
            if parts.isEmpty, item.cpu >= 3 {
                parts.append("active")
            }
            let activity = parts.isEmpty ? nil : parts.joined(separator: " · ")
            let session = ActivitySummary.AgentSession(
                name: displayName,
                host: host,
                activity: activity,
                project: project,
                viaSSH: item.remote,
                isBusy: isBusy
            )
            if !sessions.contains(session) {
                sessions.append(session)
            }
        }
        return sessions
    }

    private func buildMemoryHolders(focus: Focus, reading: Reading) -> [ActivitySummary.MemoryHolder] {
        guard focus.metric == .ram || reading.point.ram >= 75 || pressure == 2 || pressure == 4 else { return [] }
        let floor: Double = (pressure == 2 || pressure == 4 || focus.job == nil) ? 128 * 1024 * 1024 : 512 * 1024 * 1024
        var seen = Set<String>()
        var holders = [ActivitySummary.MemoryHolder]()
        for job in ranked(by: \.totalBytes) where job.totalBytes >= floor {
            let name = job.compactName
            guard seen.insert(name).inserted else { continue }
            holders.append(ActivitySummary.MemoryHolder(
                name: name,
                gigabytes: (job.totalBytes / 1_073_741_824 * 10).rounded() / 10,
                processCount: job.measuredProcesses,
                isFootprint: job.footprint != nil
            ))
            if holders.count == 3 { break }
        }
        return holders
    }

    func summarize(_ focus: Focus, reading: Reading, origin: ActivityProbe.Origin? = nil,
                   agentOrigins: [Int32: ActivityProbe.Origin] = [:]) -> ActivitySummary {
        let job = focus.job
        let tracked = contributors(focus, reading: reading).map { $0.scoped(to: focus.metric) }
        let agentSessions = buildAgentSessions(agentOrigins: agentOrigins)
        let memoryHolders = buildMemoryHolders(focus: focus, reading: reading)
        let ramPct = Int(reading.point.ram.rounded())

        let headline: String
        var sentences = [String]()
        let label = job == nil ? nil : origin?.label
        if label == nil, let context = job?.context(origin: origin) { sentences.append(context) }
        switch (focus.metric, job) {
        case (.gpu, let job?):
            if tracked.count == 2 {
                let first = job.owner ?? job.label
                let second = tracked[1].owner ?? tracked[1].label
                headline = first == second ? "Two \(first) processes are using the GPU." :
                    "\(first) and \(second) are both using the GPU."
                break
            }
            let heavy = (gpu ?? 0) >= 90 && job.gpu >= 85
            headline = heavy ? "\(job.label) is using most of the GPU." : "\(job.label) is keeping the GPU busy."
        case (.gpu, nil):
            headline = "The GPU is busy."
            sentences.append("macOS didn’t identify a clear source.")
        case (.cpu, let job?):
            let cores = job.totalCPU / 100
            let amount = if cores < 0.85 {
                "\(percent(job.totalCPU)) of one CPU core"
            } else if cores < 1.15 {
                "about one CPU core"
            } else {
                String(format: "about %.1f CPU cores", cores)
            }
            headline = "\(job.label) is using \(amount)."
        case (.cpu, nil):
            headline = tracked.isEmpty ? "The CPU is busy, with no clear leader." :
                "CPU work is spread across processes, including \(tracked.map(\.label).joined(separator: " and "))."
        case (.ram, let job?):
            let uniqueTracked = Self.uniqueNames(tracked.map(\.compactName))
            if uniqueTracked.count >= 2, ramPct >= 75, job.totalBytes < reading.memoryTotal * 0.45 {
                headline = "RAM is at \(ramPct)%, led by \(Self.formattedList(uniqueTracked))."
                var seen = Set<String>()
                let breakdown = tracked.compactMap { item -> String? in
                    guard seen.insert(item.compactName).inserted else { return nil }
                    return "\(item.compactName) (\(item.memory))"
                }
                sentences.append("\(Self.formattedList(breakdown)).")
            } else if let count = job.measuredProcesses, count > 1 {
                headline = "\(count) \(job.label) processes account for \(job.memory) of memory."
            } else {
                headline = "\(job.label) holds \(job.memory) of RAM."
            }
        case (.ram, nil):
            let uniqueTracked = Self.uniqueNames(tracked.map(\.compactName))
            headline = uniqueTracked.isEmpty ? "Memory is tight, with no single large process." :
                "Memory use is spread across apps, including \(Self.formattedList(uniqueTracked))."
        default:
            if let primary = agentSessions.first(where: \.isBusy) ?? agentSessions.first {
                let activeNames = Self.uniqueNames(agentSessions.map(\.name))
                if activeNames.count == 1, let work = primary.activity {
                    let projectSuffix = primary.project.map { " in \($0)" } ?? ""
                    headline = "\(primary.name) is \(work)\(projectSuffix)."
                } else {
                    headline = "\(Self.formattedList(activeNames)) \(activeNames.count == 1 ? "is" : "are") active on this Mac."
                }
            } else {
                headline = "No single task stands out right now."
            }
        }
        if let job, focus.metric != .ram, job.totalBytes >= 1_073_741_824 {
            sentences.append("It’s using \(job.memory) of RAM.")
        }
        if pressure == 4 { sentences.append("Memory pressure is critical.") }
        else if pressure == 2 { sentences.append("Memory pressure is elevated.") }
        else if pressure == 1 { sentences.append("Memory pressure is normal.") }
        else if sentences.isEmpty { sentences.append("\(percent(reading.point.ram)) of RAM is in use.") }
        if let label {
            let source = job?.remote == true ? " over SSH from this Mac" : ""
            sentences.insert("\(label.agent.name) started this task\(source).", at: 0)
            sentences.insert(headline, at: 0)
        }
        let launcher = origin?.tool ?? job?.via.flatMap(Self.agentDisplayName(for:))
        let simulator = tracked.first(where: { $0.simulatorApp != nil }).flatMap { item -> String? in
            guard let app = item.simulatorApp, let count = item.simulatorCount else { return nil }
            if item.uiTestRunner { return "\(app) · UI tests in Simulator" }
            return count == 1 ? "\(app) · Simulator" : "\(app) · \(count) simulators"
        }
        let connection = job?.client.map { "Connected client · \($0)" }
        let task = [connection, job?.project, launcher, label?.title].compactMap { $0 }.joined(separator: " · ")
        let attribution = task.isEmpty ? simulator : task
        // An unrelated background leader can change while the explained
        // workload is still the same. Track the process and its actual client.
        return ActivitySummary(headline: label?.title ?? headline, detail: sentences.joined(separator: " "), cpu: cpu, gpu: gpu,
                               ramPercent: ramPct, resource: focus.metric, process: job.map { "\($0.name) · PID \($0.pid)" },
                               attribution: attribution,
                               agents: agentSessions,
                               memoryHolders: memoryHolders,
                               snapshot: AgentSnapshot(self, focus, contributors: tracked, reading: reading, origin: origin, agentOrigins: agentOrigins),
                               leaderPIDs: tracked.flatMap { [$0.pid, $0.clientPID, focus.metric == .cpu ? $0.workerPID : nil].compactMap { $0 } }.sorted())
    }

    private func percent(_ value: Double) -> String { String(format: "%.0f%%", value) }

    private static func uniqueNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private static func formattedList(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) and \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", and " + items.last!
        }
    }
}
