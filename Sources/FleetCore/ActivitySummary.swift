import Foundation

public struct ActivitySummary: Equatable, Sendable {
    public let headline: String
    public let detail: String
    public let cpu: Double
    public let gpu: Double?
    public let resource: Metric?
    public let process: String?
    /// Displayed locally with the answer. Never sent to the selected agent.
    public let attribution: String?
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
        try Task.checkCancellation()
        return sample.summarize(focus, reading: reading, origin: origin)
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
            case "com.apple.webkit": return "WebKit"
            case "com.apple.webkit.webcontent": return "A WebKit page"
            case "com.apple.webkit.gpu": return "The WebKit graphics process"
            case "ffmpeg": return "An FFmpeg media job"
            case "node": return "A Node.js job"
            case "codex": return "Codex"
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

        func context(origin: ActivityProbe.Origin?) -> String? {
            let task = script ?? (name.lowercased().hasPrefix("python") ? "Python" : name)
            if let client {
                let tool = origin?.tool ?? TaskAgent.allCases.first { $0.matches(via ?? "") }?.name
                let caller = script ?? client
                if let tool { return "\(tool) launched \(caller), a local client connected to \(name)." }
                return "\(caller) has a local connection to \(name)."
            }
            if let origin {
                let source = origin.folder.map { "this Mac’s \($0) folder" } ?? "this Mac"
                if let tool = origin.tool { return "\(tool) launched \(task) from \(source)." }
                return "\(task) started over SSH from \(source)."
            }
            let launcher = via.flatMap { name in TaskAgent.allCases.first { $0.matches(name) }?.name }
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

    init?(_ output: String, liveCPU: Double? = nil) {
        var cpu: Double?
        var gpu: Double?
        var pressure: Int?
        var jobs = [Int32: Job]()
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
            default: break
            }
        }
        guard let cpu, !jobs.isEmpty else { return nil }
        self.cpu = cpu
        self.gpu = gpu
        self.pressure = pressure
        self.jobs = Array(jobs.values)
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
        if cpu >= 35 || (processor?.totalCPU ?? 0) >= 90 || (cpu >= 15 && (processor?.totalCPU ?? 0) >= 35) {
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
            if focus.metric == .ram, let other = ranked(by: \.totalBytes).dropFirst().first,
               other.totalBytes >= job.totalBytes * 0.75 {
                return [job, other]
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
            return Array(ranked(by: \.totalBytes).prefix(2).filter { $0.totalBytes >= 128 * 1024 * 1024 })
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

    func summarize(_ focus: Focus, reading: Reading, origin: ActivityProbe.Origin? = nil) -> ActivitySummary {
        let job = focus.job
        let tracked = contributors(focus, reading: reading).map { $0.scoped(to: focus.metric) }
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
            if let count = job.measuredProcesses, count > 1 {
                headline = "\(count) \(job.label) processes account for \(job.memory) of memory."
            } else {
                headline = "\(job.label) holds \(job.memory) of RAM."
            }
        case (.ram, nil):
            headline = tracked.isEmpty ? "Memory is tight, with no single large process." :
                "Memory use is spread across apps, including \(tracked.map(\.label).joined(separator: " and "))."
        default:
            headline = "No single task stands out right now."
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
        let launcher = origin?.tool ?? TaskAgent.allCases.first { $0.matches(job?.via ?? "") }?.name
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
                               resource: focus.metric, process: job.map { "\($0.name) · PID \($0.pid)" },
                               attribution: attribution,
                               snapshot: AgentSnapshot(self, focus, contributors: tracked, reading: reading, origin: origin),
                               leaderPIDs: tracked.flatMap { [$0.pid, $0.clientPID, focus.metric == .cpu ? $0.workerPID : nil].compactMap { $0 } }.sorted())
    }

    private func percent(_ value: Double) -> String { String(format: "%.0f%%", value) }
}
