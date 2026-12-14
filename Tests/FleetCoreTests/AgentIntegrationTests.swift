import Foundation
import Testing
@testable import FleetCore

private func sandbox(_ test: (AgentIntegration) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    try test(AgentIntegration(home: root, executable: "/Applications/Fleet Monitor.app/Contents/MacOS/FleetMonitor"))
}

@Test(arguments: TaskAgent.allCases)
func connectAndDisconnectOnlyManageOneSkill(_ agent: TaskAgent) throws {
    try sandbox { integration in
        let file = integration.home.appending(path: String(agent.skillPath.dropFirst(2)))
        #expect(integration.status(agent) == .available)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try integration.connect(agent)
        #expect(integration.status(agent) == .installed)
        let skill = try String(contentsOf: file, encoding: .utf8)
        #expect(skill.contains("--task-label \(agent.rawValue)"))
        #expect(skill.contains("--clear-label \(agent.rawValue)"))
        #expect(skill.contains("fleet-task"))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(throws: (any Error).self) { try integration.connect(agent) }
        for other in TaskAgent.allCases where other != agent {
            #expect(integration.status(other) == .available)
        }
        try integration.disconnect(agent)
        #expect(integration.status(agent) == .available)
        try integration.connect(agent)
        try "custom skill".write(to: file, atomically: true, encoding: .utf8)
        #expect(integration.status(agent) == .conflict)
        #expect(throws: (any Error).self) { try integration.disconnect(agent) }
        #expect(throws: (any Error).self) { try integration.connect(agent) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "custom skill")
    }
}

@Test func movedAppCanRemoveOnlyAnUnmodifiedEarlierInstallation() throws {
    try sandbox { current in
        let old = AgentIntegration(home: current.home,
                                   executable: "/Users/Alex's Mac/Fleet Monitor.app/Contents/MacOS/FleetMonitor")
        try old.connect(.codex)
        #expect(current.status(.codex) == .outdated)
        #expect(throws: (any Error).self) { try current.connect(.codex) }
        try current.disconnect(.codex)
        try current.connect(.codex)
        #expect(current.status(.codex) == .installed)
        let file = current.home.appending(path: ".agents/skills/fleet-task/SKILL.md")
        let edited = old.skill(.codex) + "Keep my changes.\n"
        try edited.write(to: file, atomically: true, encoding: .utf8)
        #expect(current.status(.codex) == .conflict)
        #expect(throws: (any Error).self) { try current.disconnect(.codex) }
        #expect(try String(contentsOf: file, encoding: .utf8) == edited)
    }
}

@Test func skillDirectoryHandlesCloseOnExec() throws {
    try sandbox { integration in
        let dir = try Directory(root: integration.home, components: ["test"], create: true)
        let flags = fcntl(dir.fd, F_GETFD)
        #expect(flags >= 0 && flags & FD_CLOEXEC != 0)
    }
}

@Test func linksAndUnexpectedSkillContentsArePreserved() throws {
    try sandbox { integration in
        let root = integration.home
        let manager = FileManager.default
        let outside = root.appending(path: "unrelated", directoryHint: .isDirectory)
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: root.appending(path: ".agents"), withDestinationURL: outside)
        #expect(integration.status(.codex) == .conflict)
        #expect(throws: (any Error).self) { try integration.connect(.codex) }
        #expect(try manager.contentsOfDirectory(atPath: outside.path).isEmpty)
        try integration.connect(.claude)
        let file = root.appending(path: ".claude/skills/fleet-task/SKILL.md")
        let moved = outside.appending(path: "copy")
        try manager.moveItem(at: file, to: moved)
        try manager.createSymbolicLink(at: file, withDestinationURL: moved)
        #expect(integration.status(.claude) == .conflict)
        #expect(throws: (any Error).self) { try integration.disconnect(.claude) }
        #expect(manager.fileExists(atPath: moved.path))
    }
}

@Test func labelsAreShortPlainText() {
    for title in ["", "private", "a b c d e f g h i", "two  words", "secret 123", "a /path", "a\nb",
                  "a\u{202E} b", "hello $(touch)", "Sending x@example.com", String(repeating: "X", count: 61) + " y"] {
        #expect(TaskLabel(agent: .codex, title: title) == nil)
    }
    #expect(TaskLabel(agent: .claude, title: "Générer une bande sonore") != nil)
}

@Test func labelsMatchOnlyConnectedAgentAndLiveShell() throws {
    try sandbox { integration in
        typealias Process = TaskLabels.ProcessInfo
        var tree: [pid_t: Process] = [
            100: .init(pid: 100, parent: 1, started: 1, name: "codex"),
            101: .init(pid: 101, parent: 100, started: 2, name: "zsh"),
            102: .init(pid: 102, parent: 101, started: 3, name: "ssh"),
            103: .init(pid: 103, parent: 100, started: 4, name: "zsh")
        ]
        let labels = TaskLabels(integration: integration) { tree[$0] }
        let label = try #require(TaskLabel(agent: .codex, title: "Generating a game soundtrack"))
        #expect(!labels.register(label, shell: 101))
        try integration.connect(.codex)
        try integration.connect(.claude)
        let wrong = try #require(TaskLabel(agent: .claude, title: "Testing the game"))
        #expect(!labels.register(wrong, shell: 101))
        #expect(!labels.register(label, shell: 102))
        #expect(labels.register(label, shell: 101))
        #expect(!labels.register(label, shell: 101))
        #expect(labels.match(localPID: 102) == label)
        #expect(labels.match(localPID: 103) == nil)
        #expect(!labels.clear(.claude, shell: 101))
        #expect(labels.clear(.codex, shell: 101))
        #expect(labels.match(localPID: 102) == nil)
        #expect(labels.register(label, shell: 101))
        tree[101] = .init(pid: 101, parent: 100, started: 99, name: "zsh")
        #expect(labels.match(localPID: 102) == nil)
        labels.prune()
        tree[101] = .init(pid: 101, parent: 100, started: 2, name: "zsh")
        #expect(labels.match(localPID: 102) == nil)
        #expect(labels.register(label, shell: 101))
        try integration.disconnect(.codex)
        #expect(labels.match(localPID: 102) == nil)
    }
}
