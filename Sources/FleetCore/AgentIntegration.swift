import Darwin
import Foundation

public enum TaskAgent: String, CaseIterable, Sendable {
    case claude, codex, antigravity

    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    var components: [String] {
        switch self {
        case .claude: [".claude", "skills"]
        case .codex: [".agents", "skills"]
        case .antigravity: [".gemini", "config", "skills"]
        }
    }

    public var skillPath: String {
        "~/" + components.joined(separator: "/") + "/fleet-task/SKILL.md"
    }

    func matches(_ process: String) -> Bool {
        switch self {
        case .claude: process == "claude"
        case .codex: process == "codex"
        case .antigravity: ["agy", "antigravity", "antigravity-cli", "Antigravity"].contains(process)
        }
    }
}

/// Each integration consists of a single, inspectable skill. No edits to agent
/// settings, hooks, permissions or credentials. The file itself is the opt-in.
public struct AgentIntegration: Sendable {
    public enum Status: Sendable { case available, installed, outdated, conflict }
    let home: URL
    let executable: String
    let temporaryDirectory: URL

    public init() {
        home = FileManager.default.homeDirectoryForCurrentUser
        executable = Bundle.main.executableURL?.path ?? ""
        // Agent sandboxes may override TMPDIR. Always use this login's private
        // macOS temp directory so the app and its command see the same entries.
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
        temporaryDirectory = (2...path.count).contains(length) && path[0] == 47
            ? URL(fileURLWithPath: String(decoding: path.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self))
            : FileManager.default.temporaryDirectory
    }

    init(home: URL, executable: String) {
        self.home = home
        self.executable = executable
        temporaryDirectory = home
    }

    func skill(_ agent: TaskAgent) -> String {
        Self.skillV1(agent, executable: executable)
    }

    // Keep released templates immutable so an update can recognize and
    // disconnect an older installation without accepting arbitrary edits.
    private static func skillV1(_ agent: TaskAgent, executable: String) -> String {
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        ---
        name: fleet-task
        description: Label a long-running render, build, training run or other resource-intensive command for Fleet Monitor when starting it locally or over direct SSH. Skip quick commands and existing jobs.
        ---

        Use only for an already authorized foreground job launched by \(agent.name) on this Mac.
        Keep normal approval and sandbox restrictions. Never request extra permissions for a label.
        In a single fresh noninteractive shell invocation, use this pattern. Replace the example
        with a generic action in 2 to 8 words, using only letters and spaces. Omit names,
        prompts, paths, URLs, identifiers, credentials and private details.

        ~~~sh
        fleet=\(quoted)
        if "$fleet" --task-label \(agent.rawValue) 'Generating a game soundtrack' 2>/dev/null; then
          trap '"$fleet" --clear-label \(agent.rawValue) 2>/dev/null || true' EXIT
        fi
        # Run the original foreground command here, unchanged.
        ~~~

        Keep the shell alive until the command exits. For SSH, label the local client only.
        Skip labeling if this would change the command's behavior, approvals or existing traps.
        If registration fails, continue normally. Never run the job twice.

        """
    }

    private func classify(_ agent: TaskAgent, in folder: Directory) throws -> Status {
        let bytes = try folder.read("SKILL.md", limit: 4096)
        if bytes == Data(skill(agent).utf8) { return .installed }
        // Never open or run a path read from a skill. Reconstruct the full
        // original bytes, including shell quoting, before offering removal.
        guard let text = String(data: bytes, encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("fleet='/") }),
              line.hasSuffix(".app/Contents/MacOS/FleetMonitor'") else { return .conflict }
        let oldPath = line.dropFirst("fleet='".count).dropLast().replacingOccurrences(of: "'\\''", with: "'")
        guard !oldPath.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              bytes == Data(Self.skillV1(agent, executable: oldPath).utf8) else { return .conflict }
        return .outdated
    }

    public func status(_ agent: TaskAgent) -> Status {
        do {
            let folder = try Directory(root: home, components: agent.components + ["fleet-task"], create: false)
            return try classify(agent, in: folder)
        } catch Directory.Failure.missing {
            return .available
        } catch {
            return .conflict
        }
    }

    public func connect(_ agent: TaskAgent) throws {
        guard executable.first == "/", executable.utf8.count < 1024,
              !executable.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !executable.contains("/AppTranslocation/") else { throw Directory.Failure.unsafe }
        let parent = try Directory(root: home, components: agent.components, create: true)
        guard mkdirat(parent.fd, "fleet-task", 0o700) == 0 else { throw Directory.Failure.unsafe }
        do {
            let folder = try Directory(parent: parent.fd, name: "fleet-task", create: false)
            try folder.create("SKILL.md", data: Data(skill(agent).utf8))
        } catch {
            unlinkat(parent.fd, "fleet-task", AT_REMOVEDIR)
            throw error
        }
    }

    public func disconnect(_ agent: TaskAgent) throws {
        let parent = try Directory(root: home, components: agent.components, create: false)
        let folder = try Directory(parent: parent.fd, name: "fleet-task", create: false)
        let status = try classify(agent, in: folder)
        guard status == .installed || status == .outdated,
              unlinkat(folder.fd, "SKILL.md", 0) == 0 else { throw Directory.Failure.unsafe }
        // Never recursively remove a directory, even if someone added other files.
        unlinkat(parent.fd, "fleet-task", AT_REMOVEDIR)
        TaskLabels(integration: self).prune(removing: agent)
    }
}

/// Traverse by file descriptor so a symlink in a user-configured directory
/// cannot redirect a write or deletion outside the selected location.
final class Directory {
    enum Failure: Error { case missing, unsafe }
    let fd: Int32

    private init(_ descriptor: Int32) throws {
        guard descriptor >= 0 else { throw errno == ENOENT ? Failure.missing : Failure.unsafe }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            close(descriptor)
            throw Failure.unsafe
        }
        fd = descriptor
    }

    convenience init(parent: Int32, name: String, create: Bool) throws {
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw Failure.unsafe }
        try self.init(openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY))
    }

    convenience init(root: URL, components: [String], create: Bool) throws {
        var parent = try Directory(open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW))
        for component in components {
            parent = try Directory(parent: parent.fd, name: component, create: create)
        }
        try self.init(fcntl(parent.fd, F_DUPFD_CLOEXEC, 0))
    }

    deinit { close(fd) }

    func read(_ name: String, limit: Int) throws -> Data {
        let file = openat(fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { throw Failure.unsafe }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o022 == 0, (1...limit).contains(Int(info.st_size))
        else { throw Failure.unsafe }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
        guard count == info.st_size else { throw Failure.unsafe }
        return data
    }

    func create(_ name: String, data: Data) throws {
        let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.unsafe }
        defer { close(file) }
        guard data.withUnsafeBytes({ Darwin.write(file, $0.baseAddress, $0.count) }) == data.count else {
            unlinkat(fd, name, 0)
            throw Failure.unsafe
        }
    }
}
