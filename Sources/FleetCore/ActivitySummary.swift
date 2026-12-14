import Foundation

public struct ActivitySummary: Equatable, Sendable {
    public let headline: String
    public let detail: String
    public let cpu: Double
    public let gpu: Double?
    public let resource: Metric?
    public let process: String?
    let snapshot: AgentSnapshot
    let leaderPIDs: [Int32]

    public static func inspect(_ device: Device, reading: Reading, quick: Bool = false) async throws -> Self {
        let recent = quick && (0...6).contains(-reading.point.time.timeIntervalSinceNow)
        guard let command = ActivityProbe.command(for: device, quick: recent) else { throw Discovery.Problem.failed }
        let data = try await Discovery.runCommand(path: command.path, arguments: command.arguments,
                                                  timeout: 10, maxBytes: 16_384)
        guard let sample = ActivitySample(String(decoding: data, as: UTF8.self), liveCPU: recent ? reading.point.cpu : nil)
        else { throw Discovery.Problem.failed }
        let focus = sample.focus(reading)
        var origin: ActivityProbe.Origin?
        if device.local, let job = focus.job, let label = TaskLabels().match(localPID: job.pid) {
            origin = ActivityProbe.Origin(tool: label.agent.name, folder: nil, label: label)
        } else if !device.local, let job = focus.job, job.remote {
            origin = try? await ActivityProbe.origin(for: job.links, device: device)
        }
        try Task.checkCancellation()
        return sample.summarize(focus, reading: reading, origin: origin)
    }
}

struct ActivitySample {
    struct Job {
        let pid: Int32
        let name: String
        let cpu: Double   // percent of one logical core
        let gpu: Double   // GPU time relative to elapsed time, not device utilization
        let bytes: Double
        var script: String?
        var directory: String?
        var via: String?
        var remote = false
        var links = [String]()
        var mlx = false
        var torch = false
        var audio = false

        var memory: String { String(format: "%.1f GB", bytes / 1_073_741_824) }

        static func role(for name: String) -> String? {
            switch name.lowercased() {
            case "windowserver": return "WindowServer"
            case "mds", "mds_stores", "mdworker", "mdworker_shared", "corespotlightd": return "Spotlight indexing"
            case "photoanalysisd", "mediaanalysisd": return "Media analysis"
            case "backupd": return "Time Machine"
            case "swift-frontend", "swiftc", "clang", "clang++", "rustc", "xcodebuild": return "A software build"
            case "com.apple.webkit.webcontent": return "A WebKit page"
            case "com.apple.webkit.gpu": return "The WebKit graphics process"
            case "ffmpeg": return "An FFmpeg media job"
            case "node": return "A Node.js job"
            case "codex": return "Codex"
            case "ollama", "ollama_llama_server", "llama-server": return "A local AI model"
            default: return nil
            }
        }

        var label: String {
            if audio && (mlx || torch) { return "An AI audio job" }
            if mlx { return "An MLX job" }
            if torch { return "A PyTorch job" }
            if via == "xcodebuild" || via == "swift-build" { return "A software build" }
            if name.lowercased().hasPrefix("python") { return "A Python job" }
            return Self.role(for: name) ?? name.components(separatedBy: " Helper").first ?? name
        }

        func context(origin: ActivityProbe.Origin?) -> String? {
            let task = script ?? (name.lowercased().hasPrefix("python") ? "Python" : name)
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
            case "TASK":
                guard fields.count == 6, let kb = Double(fields[2]), (0...1e12).contains(kb),
                      let cpu = Double(fields[3]), (0...1e6).contains(cpu),
                      let gpu = Double(fields[4]), (0...1e6).contains(gpu),
                      let name = Self.clean(String(fields[5])) else { continue }
                jobs[pid] = Job(pid: pid, name: name, cpu: cpu, gpu: gpu, bytes: kb * 1024)
            case "REMOTE": jobs[pid]?.remote = true
            case "LINK":
                if let count = jobs[pid]?.links.count, count < 8, value.utf8.count <= 128 {
                    jobs[pid]?.links.append(value)
                }
            case "SCRIPT": jobs[pid]?.script = Self.clean(value)
            case "DIR": jobs[pid]?.directory = Self.clean(value)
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

    typealias Focus = (metric: Metric?, job: Job?)

    func focus(_ reading: Reading) -> Focus {
        let memory = jobs.max { $0.bytes < $1.bytes }
        let graphics = jobs.max { $0.gpu < $1.gpu }
        let processor = jobs.max { $0.cpu < $1.cpu }
        let gpuLoad = gpu ?? 0
        if pressure == 4 || (pressure == 2 && max(cpu, gpuLoad) < 70) {
            return (.ram, memory.flatMap { $0.bytes >= reading.memoryTotal * 0.05 ? $0 : nil })
        }
        if gpuLoad >= 40, gpuLoad >= cpu {
            // GPU time can overlap across queues. Only attribute significant measured work.
            return (.gpu, graphics.flatMap { $0.gpu >= gpuLoad * 0.25 ? $0 : nil })
        }
        if cpu >= 35 || (processor?.cpu ?? 0) >= 90 {
            let minimum = cpu * Double(reading.cores) * 0.15
            return (.cpu, processor.flatMap { $0.cpu >= minimum ? $0 : nil })
        }
        if let memory, memory.bytes >= reading.memoryTotal * 0.20 {
            return (.ram, memory)
        }
        return (nil, nil)
    }

    func summarize(_ focus: Focus, reading: Reading, origin: ActivityProbe.Origin? = nil) -> ActivitySummary {
        let job = focus.job
        let headline: String
        var sentences = [String]()
        let label = job == nil ? nil : origin?.label
        if label == nil, let context = job?.context(origin: origin) { sentences.append(context) }
        switch (focus.metric, job) {
        case (.gpu, let job?):
            let heavy = (gpu ?? 0) >= 90 && job.gpu >= 85
            headline = heavy ? "\(job.label) is using most of the GPU." : "\(job.label) is keeping the GPU busy."
        case (.gpu, nil):
            headline = "The GPU is busy."
            sentences.append("macOS didn’t identify a clear source.")
        case (.cpu, let job?):
            let cores = job.cpu / 100
            let amount = if cores < 0.85 {
                "\(percent(job.cpu)) of one CPU core"
            } else if cores < 1.15 {
                "about one CPU core"
            } else {
                String(format: "about %.1f CPU cores", cores)
            }
            headline = "\(job.label) is using \(amount)."
        case (.cpu, nil):
            headline = "The CPU is busy, with no clear leader."
        case (.ram, let job?):
            headline = "\(job.label) holds \(job.memory) of RAM."
        case (.ram, nil):
            headline = "Memory is tight, with no single large process."
        default:
            headline = "No single task stands out right now."
        }
        if let job, focus.metric != .ram, job.bytes >= 1_073_741_824 {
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
        return ActivitySummary(headline: label?.title ?? headline, detail: sentences.joined(separator: " "), cpu: cpu, gpu: gpu,
                               resource: focus.metric, process: job.map { "\($0.name) · PID \($0.pid)" },
                               snapshot: AgentSnapshot(self, focus, reading: reading, origin: origin),
                               leaderPIDs: jobs.map(\.pid).sorted())
    }

    private func percent(_ value: Double) -> String { String(format: "%.0f%%", value) }
}
