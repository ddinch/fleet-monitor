import AppKit
import FleetCore
import SwiftUI

@MainActor @Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle
        case checking
        case justUpdated
        case finished(AppUpdate)
        case downloading(AppUpdate.Release, received: Int64, total: Int64)
        case verifying(AppUpdate.Release)
        case installing(AppUpdate.Release)
        case failed
        case installFailed(AppUpdate.Release, String)
    }

    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
    let buildNumber = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)
    private(set) var state = State.idle
    private(set) var eligibility = AppUpdateInstaller.eligibility()
    @ObservationIgnored private let prepareForRelaunch: @MainActor () -> Void
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeRunID: UInt64 = 0

    init(prepareForRelaunch: @escaping @MainActor () -> Void = {}) {
        self.prepareForRelaunch = prepareForRelaunch
    }

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing: true
        case .idle, .justUpdated, .finished, .failed, .installFailed: false
        }
    }

    var canCancel: Bool {
        switch state {
        case .downloading, .verifying: true
        default: false
        }
    }

    func refreshEligibility() {
        eligibility = AppUpdateInstaller.eligibility()
    }

    func markJustUpdated() {
        refreshEligibility()
        state = .justUpdated
    }

    func check() {
        guard !isBusy else { return }
        refreshEligibility()
        guard let buildNumber else { state = .failed; return }
        state = .checking
        activeTask = Task {
            do {
                let result = try await AppUpdate.check(version: version, build: buildNumber)
                guard !Task.isCancelled else { return }
                state = .finished(result)
            } catch is CancellationError {
                state = .idle
            } catch {
                state = .failed
            }
            activeTask = nil
        }
    }

    func install(_ release: AppUpdate.Release) {
        guard !isBusy, let buildNumber else { return }
        refreshEligibility()
        if case .ineligible(let reason) = eligibility {
            state = .installFailed(release, reason)
            return
        }
        activeRunID &+= 1
        let runID = activeRunID
        state = .downloading(release, received: 0, total: release.bytes)
        activeTask = Task { [weak self, version, buildNumber, prepareForRelaunch] in
            guard let self else { return }
            do {
                try await AppUpdateInstaller.install(
                    release,
                    installedVersion: version,
                    installedBuild: buildNumber,
                    onStage: { [weak self] stage in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeRunID == runID else { return }
                            switch stage {
                            case let .downloading(received, total):
                                self.state = .downloading(release, received: received, total: total)
                            case .verifying:
                                self.state = .verifying(release)
                            case .installing:
                                self.state = .installing(release)
                            }
                        }
                    },
                    beforeReplace: {
                        await MainActor.run { prepareForRelaunch() }
                    },
                    relaunchAndTerminate: { appURL in
                        do {
                            try AppUpdateInstaller.spawnRelauncher(for: appURL)
                        } catch {
                            throw AppUpdateInstaller.Failure.installFailed(
                                "Fleet Monitor \(release.displayVersion) was installed, but couldn’t reopen automatically. Quit and reopen the app to finish."
                            )
                        }
                        await MainActor.run {
                            NSApp.terminate(nil)
                        }
                    }
                )
            } catch is CancellationError {
                if self.activeRunID == runID {
                    self.state = .finished(.available(release))
                }
            } catch let failure as AppUpdateInstaller.Failure {
                if self.activeRunID == runID {
                    self.state = .installFailed(release, failure.message)
                }
            } catch {
                if self.activeRunID == runID {
                    self.state = .installFailed(release, "Couldn’t install the update. Try again or download the disk image manually.")
                }
            }
            if self.activeRunID == runID {
                self.activeRunID &+= 1
                self.activeTask = nil
            }
        }
    }

    func cancel() {
        guard canCancel else { return }
        if case .downloading(let release, _, _) = state {
            activeRunID &+= 1
            activeTask?.cancel()
            activeTask = nil
            state = .finished(.available(release))
        } else if case .verifying(let release) = state {
            activeRunID &+= 1
            activeTask?.cancel()
            activeTask = nil
            state = .finished(.available(release))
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
                    Text("Opening or refreshing can share resource and memory details, app and helper names, file types, project type and filtered script words. Paths, project titles, client connections and task labels stay out of the prompt. Requests can use thousands of tokens and may be retained. Answers can be reused for 30 seconds.")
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
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Fleet Monitor \(updates.version)")
                Spacer()
                if updates.state == .checking {
                    ProgressView().controlSize(.small)
                }
                if updates.canCancel {
                    Button("Cancel", action: updates.cancel)
                } else {
                    Button("Check for Updates…", action: updates.check)
                        .disabled(updates.isBusy)
                }
            }
            Group {
                switch updates.state {
                case .idle, .checking:
                    EmptyView()
                case .justUpdated:
                    Label("Updated to Fleet Monitor \(updates.version).", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .finished(.current):
                    Label("You’re up to date.", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                case .finished(.available(let release)):
                    switch updates.eligibility {
                    case .eligible:
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fleet Monitor \(release.displayVersion) is available.")
                                Text("\(release.formattedSize) · Signed and notarized")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Install & Relaunch") {
                                updates.install(release)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    case .ineligible(let reason):
                        VStack(alignment: .leading, spacing: 4) {
                            Link("Download Fleet Monitor \(release.displayVersion) (\(release.formattedSize))",
                                 destination: AppUpdate.installer)
                            Text(reason).foregroundStyle(.secondary)
                        }
                    }
                case let .downloading(release, received, total):
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: total > 0 ? min(1, Double(received) / Double(total)) : 0)
                        HStack {
                            Text("Downloading Fleet Monitor \(release.displayVersion)…")
                            Spacer()
                            Text("\(Self.formatBytes(received)) of \(Self.formatBytes(total))")
                                .monospacedDigit()
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                case .verifying(let release):
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small)
                        Text("Verifying Fleet Monitor \(release.displayVersion)…")
                            .foregroundStyle(.secondary)
                    }
                case .installing(let release):
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small)
                        Text("Installing Fleet Monitor \(release.displayVersion) and relaunching…")
                            .foregroundStyle(.secondary)
                    }
                case .finished(.requiresMacOS(let minimum)):
                    Text("The latest release requires macOS \(minimum) or later.")
                case .failed:
                    Text("Couldn’t check for updates. Check your connection and try again.")
                        .foregroundStyle(.orange)
                case let .installFailed(release, message):
                    VStack(alignment: .leading, spacing: 6) {
                        Text(message).foregroundStyle(.orange)
                        HStack(spacing: 12) {
                            if case .eligible = updates.eligibility {
                                Button("Try Again") { updates.install(release) }
                                    .controlSize(.small)
                            }
                            Link("Download Disk Image", destination: AppUpdate.installer)
                        }
                    }
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func formatBytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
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
        updates.refreshEligibility()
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
