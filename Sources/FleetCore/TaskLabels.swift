import Darwin
import Foundation

struct TaskLabel: Equatable {
    let agent: TaskAgent
    let title: String

    init?(agent: TaskAgent, title: String) {
        guard title.utf8.count <= 128, title.count <= 60, title == title.trimmingCharacters(in: .whitespaces),
              (2...8).contains(title.split(separator: " ").count), !title.contains("  "),
              title.unicodeScalars.allSatisfy({ $0 == " " || CharacterSet.letters.contains($0) })
        else { return nil }
        self.agent = agent
        self.title = title
    }
}

/// Labels are hints, never commands. The CLI can label only its own parent
/// shell. Check process identity again before using a label on a live sample.
public struct TaskLabels {
    struct ProcessInfo {
        let pid: pid_t
        let parent: pid_t
        let started: UInt64
        let name: String

        static func lookup(_ pid: pid_t) -> Self? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid(), info.pbi_ruid == getuid() else { return nil }
            let name = withUnsafeBytes(of: info.pbi_comm) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            return Self(pid: pid, parent: pid_t(info.pbi_ppid),
                        started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec, name: name)
        }

        var key: String { "task-\(pid)-\(started)" }
        var isShell: Bool { ["sh", "bash", "zsh", "dash"].contains(name) }
    }

    private let integration: AgentIntegration
    private let root: URL
    private let lookup: (pid_t) -> ProcessInfo?
    private let folder = "io.github.ddinch.fleetmonitor.labels"

    init(integration: AgentIntegration,
         lookup: @escaping (pid_t) -> ProcessInfo? = ProcessInfo.lookup) {
        self.integration = integration
        self.root = integration.temporaryDirectory
        self.lookup = lookup
    }

    public init() {
        self.init(integration: AgentIntegration())
    }

    public func command(_ arguments: [String]) -> Bool {
        guard arguments.count >= 2, let agent = TaskAgent(rawValue: arguments[1]) else { return false }
        switch (arguments[0], arguments.count) {
        case ("--task-label", 3):
            guard let label = TaskLabel(agent: agent, title: arguments[2]) else { return false }
            return register(label, shell: getppid())
        case ("--clear-label", 2):
            return clear(agent, shell: getppid())
        default: return false
        }
    }

    private func launched(_ shell: ProcessInfo, by agent: TaskAgent) -> Bool {
        var pid = shell.parent
        for _ in 0..<8 {
            guard let process = lookup(pid) else { break }
            if let owner = TaskAgent.allCases.first(where: { $0.matches(process.name) }) {
                return owner == agent
            }
            pid = process.parent
        }
        return false
    }

    func register(_ label: TaskLabel, shell pid: pid_t) -> Bool {
        guard let shell = lookup(pid), shell.isShell, launched(shell, by: label.agent),
              integration.status(label.agent) == .installed,
              let dir = try? Directory(root: root, components: [folder], create: true) else { return false }
        prune()
        let data = Data("\(label.agent.rawValue)\n\(label.title)".utf8)
        return (try? dir.create(shell.key, data: data)) != nil
    }

    private func read(_ key: String, from dir: Directory) -> TaskLabel? {
        guard let data = try? dir.read(key, limit: 160), let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.components(separatedBy: "\n")
        guard parts.count == 2, let agent = TaskAgent(rawValue: parts[0]) else { return nil }
        return TaskLabel(agent: agent, title: parts[1])
    }

    func clear(_ agent: TaskAgent, shell pid: pid_t) -> Bool {
        guard let shell = lookup(pid), let dir = try? Directory(root: root, components: [folder], create: false),
              read(shell.key, from: dir)?.agent == agent else { return false }
        return unlinkat(dir.fd, shell.key, 0) == 0
    }

    func match(localPID: pid_t) -> TaskLabel? {
        guard let dir = try? Directory(root: root, components: [folder], create: false) else { return nil }
        var pid = localPID
        for _ in 0..<12 {
            guard let process = lookup(pid) else { break }
            if process.isShell, let label = read(process.key, from: dir),
               launched(process, by: label.agent), integration.status(label.agent) == .installed {
                return label
            }
            pid = process.parent
        }
        return nil
    }

    // EXIT normally clears the entry. Reap leftovers from killed shells on
    // launch or the next registration. Clear this agent on disconnect.
    public func prune(removing agent: TaskAgent? = nil) {
        guard let dir = try? Directory(root: root, components: [folder], create: false) else { return }
        let copy = fcntl(dir.fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return }
        guard let stream = fdopendir(copy) else { close(copy); return }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let key = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard let match = key.wholeMatch(of: /task-([0-9]+)-[0-9]+/), let pid = pid_t(match.1),
                  let label = read(key, from: dir) else { continue }
            if agent == label.agent || lookup(pid)?.key != key {
                unlinkat(dir.fd, key, 0)
            }
        }
    }
}
