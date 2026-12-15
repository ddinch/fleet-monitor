import AppKit
import FleetCore
import SwiftUI

@MainActor @Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle, checking, finished(AppUpdate), failed
    }

    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    private(set) var state = State.idle

    func check() {
        guard state != .checking else { return }
        guard let build, let number = Int(build) else { state = .failed; return }
        state = .checking
        Task {
            do {
                state = .finished(try await AppUpdate.check(version: version, build: number))
            } catch {
                state = .failed
            }
        }
    }
}

struct SettingsView: View {
    static let windowID = NSUserInterfaceItemIdentifier("FleetSettings")
    let preferences: ExplanationPreferences
    let updates: UpdateChecker
    @State private var login = LoginItem()
    @State private var agent = TaskAgent.codex
    @State private var statuses = [TaskAgent: AgentIntegration.Status]()
    @State private var busy = false
    @State private var error: String?
    private let integration = AgentIntegration()
    private var active: TaskAgent? { preferences.activeAgent }
    private var source: ExplanationChoice? { preferences.active }
    private var choice: ExplanationChoice { preferences.choice(for: agent) }

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch at Login", isOn: Binding(get: { login.enabled }, set: login.setEnabled))
                    .toggleStyle(.switch)
                    .disabled(login.needsApproval)
                if login.needsApproval || login.error != nil {
                    Button("Open Login Items in System Settings…", action: login.openSettings)
                        .help(login.error ?? "Allow Fleet Monitor in Login Items")
                }
                updateControls
            }
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: source == nil ? "desktopcomputer" : "checkmark.circle.fill")
                            .foregroundStyle(source == nil ? Color.secondary : Color.green)
                        Text(source.map { "Active · \($0.source)" } ?? "Local readings only")
                            .font(.callout.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if source != nil {
                            Button("Turn Off") { preferences.enable(nil) }.controlSize(.small)
                        }
                    }
                    Divider()
                    Picker("Provider", selection: $agent) {
                        ForEach(TaskAgent.allCases, id: \.self) { choice in
                            Text(choice.name).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(busy)
                    .onChange(of: agent) { error = nil }
                    agentControls
                }
                .padding(.vertical, 4)
            } header: {
                Text("On-demand explanations")
            } footer: {
                Label {
                    Text("Opening the card, switching Macs in it or refreshing shares usage, process names and script hints with the active agent. Requests can use thousands of tokens and may be retained. Matching answers can be reused for 30 seconds.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "lock")
                }
                .font(.callout)
            }
            Section("Optional task labels") {
                DisclosureGroup("Label jobs started by \(agent.name)") {
                    connection.padding(.vertical, 6)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 492, height: 670)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if (note.object as? NSWindow)?.identifier == Self.windowID { refresh() }
        }
        .onAppear {
            if let active { agent = active }
            refresh()
        }
    }

    private var updateControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Fleet Monitor \(updates.version)")
                Spacer()
                if updates.state == .checking { ProgressView().controlSize(.small) }
                Button("Check for Updates…", action: updates.check)
                    .disabled(updates.state == .checking)
            }
            Group {
                switch updates.state {
                case .idle, .checking:
                    EmptyView()
                case .finished(.current):
                    Label("You’re up to date.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                case .finished(.available(let version)):
                    Link("Download Fleet Monitor \(version)", destination: AppUpdate.installer)
                    Text("Quit Fleet Monitor, open the disk image and replace the app in Applications.")
                        .foregroundStyle(.secondary)
                case .finished(.requiresMacOS(let minimum)):
                    Text("The latest release requires macOS \(minimum) or later.")
                case .failed:
                    Text("Couldn’t check for updates. Check your connection and try again.")
                        .foregroundStyle(.orange)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var agentControls: some View {
        modelControls
        Label {
            Text("For speed, try \(agent.speedSuggestion.title).")
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "lightbulb").foregroundStyle(Color.accentColor)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        if agent.executablePath == nil {
            Text("Install the \(agent.name) CLI and sign in first.").foregroundStyle(.orange)
        } else if active != agent {
            Button("Use \(agent.name) for summaries") {
                preferences.enable(agent)
            }.buttonStyle(.borderedProminent)
        } else {
            Text("Saved automatically. Your next request will use this model and effort.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var modelControls: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
            GridRow {
                Text("Model")
                Picker("Model", selection: Binding(get: { choice.model }, set: { model in
                    preferences.select(ExplanationChoice(model: model, effort: choice.effort))
                })) {
                    ForEach(agent.models) { model in
                        Text(model.name).tag(model)
                    }
                }
                .labelsHidden().pickerStyle(.menu).id(agent)
            }
            GridRow {
                Text("Effort")
                Picker("Effort", selection: Binding(get: { choice.effort }, set: { effort in
                    preferences.select(ExplanationChoice(model: choice.model, effort: effort))
                })) {
                    ForEach(choice.model.efforts, id: \.self) { effort in
                        Text(effort.name).tag(effort)
                    }
                }
                .labelsHidden().pickerStyle(.segmented)
            }
        }
    }

    @ViewBuilder private var connection: some View {
        let status = statuses[agent]
        let removable = status == .installed || status == .outdated
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if status == .installed {
                    Label("Skill installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else if status == .outdated {
                    Label("Reconnect needed", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                } else if status == .conflict {
                    Label("Check skill folder", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else {
                    Text("Task labels").fontWeight(.medium)
                }
                Spacer()
                Button(removable ? "Remove Skill" : "Install Skill") { changeConnection(install: !removable) }
                    .disabled(busy || status == nil || status == .conflict)
            }
            if let error {
                Text(error).foregroundStyle(.red)
            } else if status == .conflict {
                Text("The skill folder is occupied or inaccessible. Fleet Monitor will leave it untouched.")
            } else if status == .outdated {
                Text("The skill points to an older installation. Remove and reinstall it to use this copy of Fleet Monitor.")
            } else if status == .installed {
                Text("Start a new \(agent.name) session. For a long job, try “Use fleet-task when you start the render.”")
            } else {
                Text("Adds the fleet-task skill across all local projects. Summaries work without it.")
            }
            Text(verbatim: agent.skillPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .id(agent)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() {
        guard !busy else { return }
        login.refreshStatus()
        changeConnection(install: nil)
    }

    private func changeConnection(install: Bool?) {
        busy = true
        error = nil
        Task { [agent, integration] in
            let result = await Task.detached(priority: .userInitiated) {
                var failed = false
                do {
                    if let install {
                        if install { try integration.connect(agent) }
                        else { try integration.disconnect(agent) }
                    }
                } catch {
                    failed = true
                }
                let states = Dictionary(uniqueKeysWithValues: TaskAgent.allCases.map { ($0, integration.status($0)) })
                return (states, failed)
            }.value
            if statuses.isEmpty, let first = active ?? TaskAgent.allCases.first(where: { result.0[$0] == .installed }) {
                self.agent = first
            }
            statuses = result.0
            if result.1 {
                error = "Couldn’t change the skill. Check the folder and its permissions."
            }
            busy = false
        }
    }
}
