import AppKit
import FleetCore
import SwiftUI

struct FleetMenu: View {
    static let width: CGFloat = 404
    private let inset: CGFloat = 14
    private let column: CGFloat = 61
    let fleet: Fleet
    let settings: () -> Void
    @Bindable var state: MenuShellState
    let resize: (CGFloat) -> Void
    let quit: () -> Void
    @State private var bodyHeight: CGFloat = 0
    private var showActivity: Bool { state.showActivity }
    @State private var activity: ActivityResult?
    @State private var refreshID = 0
    private var choice: ExplanationChoice? { state.explanations.active }

    // Changes to display names or Tailscale last-seen times don't change
    // the sampling endpoint and shouldn't cancel an in-flight SSH check.
    private struct Inspection: Equatable {
        let device: Device
        let choice: ExplanationChoice?
        let refreshID: Int
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device.id == rhs.device.id && lhs.device.address == rhs.device.address &&
                lhs.device.dns == rhs.device.dns && lhs.choice == rhs.choice && lhs.refreshID == rhs.refreshID
        }
    }

    private struct ActivityResult {
        enum Content {
            case asking
            case local(ActivitySummary)
            case answer(ActivitySummary, String)
            case failed(String)
        }
        let inspection: Inspection
        var content: Content
        var time = Date.now
        var reused = false
    }

    private var activityDevice: Device? {
        guard state.isOpen, !fleet.paused, fleet.selected.reading != nil,
              fleet.selected.device.platform == .macOS else { return nil }
        return fleet.selected.device
    }

    private var inspection: Inspection? {
        guard showActivity, let device = activityDevice else { return nil }
        return Inspection(device: device, choice: choice, refreshID: refreshID)
    }

    private var currentActivity: ActivityResult? {
        guard let inspection else { return nil }
        if activity?.inspection == inspection { return activity }
        return cachedResult(for: inspection)
    }

    /// Reopening before the meters tick can draw the previous, timestamped
    /// answer on the first frame, without launching a sampler or a provider.
    private func cachedResult(for inspection: Inspection) -> ActivityResult? {
        let machine = fleet.selected
        guard let choice = inspection.choice, let point = machine.reading?.point,
              let recent = machine.recentExplanation,
              recent.isSameReading(point, on: inspection.device, using: choice) else { return nil }
        return ActivityResult(inspection: inspection, content: .answer(recent.summary, recent.answer),
                              time: recent.time, reused: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, inset).padding(.top, 3).padding(.bottom, 5)
            separator
            if bodyHeight > state.maxHeight {
                ScrollView { devices }.frame(height: state.maxHeight)
            } else {
                devices
            }
            separator
            Button {
                settings()
                state.updates.check()
            } label: {
                Text("Check for Updates…").frame(maxWidth: .infinity, alignment: .leading).frame(height: 25)
            }
            .buttonStyle(MenuStyle())
            .padding(.horizontal, 5).padding(.top, 4)
            Button(action: quit) {
                HStack {
                    Text("Quit")
                    Spacer()
                    Text("⌘Q").foregroundStyle(.tertiary)
                }
                .frame(height: 25)
            }
            .buttonStyle(MenuStyle())
            .padding(.horizontal, 5).padding(.bottom, 1)
        }
        .font(.system(size: 13))
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resize($0) }
        .task(id: inspection) { [inspection] in
            guard let inspection else { activity = nil; return }
            activity = cachedResult(for: inspection)
            if activity != nil { return }
            while !Task.isCancelled, self.inspection == inspection, let reading = fleet.selected.reading {
                let summary = try? await ActivitySummary.inspect(inspection.device, reading: reading, quick: inspection.choice != nil)
                guard !Task.isCancelled, self.inspection == inspection else { return }
                if let choice = inspection.choice {
                    guard let summary else {
                        activity = ActivityResult(inspection: inspection, content: .failed("Couldn’t take a sample. No request was sent."))
                        return
                    }
                    if let recent = fleet.selected.recentExplanation, recent.matches(summary, on: inspection.device, using: choice) {
                        activity = ActivityResult(inspection: inspection, content: .answer(recent.summary, recent.answer),
                                                  time: recent.time, reused: true)
                        return
                    }
                    fleet.selected.recentExplanation = nil
                    let sample = ActivityResult(inspection: inspection, content: .asking)
                    activity = sample
                    do {
                        let answer = try await summary.explain(using: choice)
                        guard !Task.isCancelled, self.inspection == inspection else { return }
                        fleet.selected.recentExplanation = RecentExplanation(
                            device: inspection.device, source: choice, time: sample.time,
                            summary: summary, answer: answer, point: reading.point)
                        activity?.content = .answer(summary, answer)
                    } catch {
                        guard !Task.isCancelled, self.inspection == inspection else { return }
                        activity?.content = .failed((error as? ExplanationError ?? .unavailable).message(for: choice.agent))
                    }
                    return
                }
                activity = ActivityResult(inspection: inspection, content: summary.map(ActivityResult.Content.local)
                    ?? .failed("Couldn’t read current activity. Retrying shortly…"))
                try? await Task.sleep(for: .seconds(10), tolerance: .seconds(1))
            }
        }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text("Fleet Monitor").bold()
            Spacer(minLength: 4)
            if fleet.paused {
                Text("Paused").font(.caption).foregroundStyle(Color.caption)
            }
            Button(action: settings) {
                Image(systemName: "gearshape").font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(GlyphStyle())
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
            Button {
                if fleet.paused { fleet.resume() } else { fleet.pause() }
            } label: {
                Image(systemName: fleet.paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(GlyphStyle())
            .help(fleet.paused ? "Resume monitoring" : "Pause monitoring and close SSH connections")
            .accessibilityLabel(fleet.paused ? "Resume monitoring" : "Pause monitoring")
            Button {
                fleet.refresh(manual: true)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .rotationEffect(.degrees(fleet.refreshing ? 360 : 0))
                    .animation(.easeInOut(duration: 0.45), value: fleet.refreshing)
            }
            .disabled(fleet.paused || fleet.refreshing)
            .buttonStyle(GlyphStyle())
            .help("Refresh Tailscale devices and reconnect (⌘R)")
            .accessibilityLabel("Refresh devices")
        }
    }

    private var separator: some View { Divider().padding(.horizontal, inset) }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let problem = fleet.discoveryProblem { warning(problem) }
            if fleet.historyProblem { warning("History is available for this session only.") }
            HStack(spacing: 0) {
                Text("Devices").foregroundStyle(Color.caption)
                Spacer()
                ForEach(Metric.allCases) { metric in
                    Button {
                        state.focus = state.focus == metric ? nil : metric
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(metric.color).frame(width: 7, height: 7)
                            Text(metric.rawValue)
                                .foregroundStyle(state.focus == metric ? Color.primary : Color.caption)
                        }
                        .opacity(state.focus == nil || state.focus == metric ? 1 : 0.78)
                        .frame(width: column, height: 21)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(state.focus == metric ? "Show all trends" : "Show only \(metric.rawValue) in the chart")
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, inset).padding(.top, 5).padding(.bottom, 2)

            ForEach(fleet.live) { machine in
                machineRow(machine).padding(.horizontal, 5)
            }
            separator.padding(.vertical, 8)
            detail(fleet.selected).padding(.horizontal, inset).padding(.bottom, 10)
            if activityDevice != nil {
                activitySection.padding(.horizontal, inset).padding(.bottom, 11)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary).font(.caption)
            .padding(.horizontal, inset).padding(.top, 8)
    }

    private func machineRow(_ machine: Machine) -> some View {
        let selected = machine.id == fleet.selectedID
        let reading = machine.reading
        let series = ChartSeries(machine: machine, now: reading?.point.time ?? fleet.now, range: .fiveMinutes)
        return Button {
            fleet.selectedID = machine.id
        } label: {
            HStack(spacing: 0) {
                badge(machine, selected: selected).padding(.trailing, 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(machine.device.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 4) {
                        if let reading {
                            Text(reading.chip.replacingOccurrences(of: "Apple ", with: ""))
                            if machine.device.local {
                                Text("· This Mac")
                            } else if let battery = reading.battery {
                                Text("·")
                                Image(systemName: batterySymbol(battery, onAC: reading.onAC))
                                    .foregroundStyle(!reading.onAC && battery < 20 ? Color.orange : .secondary)
                                Text("\(battery)%")
                            }
                        } else {
                            Text(status(machine))
                        }
                    }
                    .font(.system(size: 11)).lineLimit(1).foregroundStyle(Color.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Metric.allCases) { metric in
                    let value = reading?.point[metric]
                    VStack(spacing: 2) {
                        Text(percent(value))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(highlight(value, metric: metric))
                        if value != nil {
                            Plot(series: series, mini: metric)
                                .equatable()
                                .frame(width: 49, height: 14)
                        }
                    }
                    .frame(width: column)
                    .accessibilityLabel("\(metric.rawValue) \(percent(value))")
                }
            }
            .frame(height: 45)
        }
        .buttonStyle(MenuStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(tooltip(machine))
    }

    private func highlight(_ value: Double?, metric: Metric) -> Color {
        guard let value else { return .secondary }
        if metric != .ram && value >= 90 { return .orange }
        return .primary
    }

    private func badge(_ machine: Machine, selected: Bool) -> some View {
        Image(systemName: symbol(machine))
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(selected ? Color.white : .primary)
            .frame(width: 28, height: 28)
            .background(selected ? Color.accentColor : Color.primary.opacity(0.085), in: Circle())
    }

    private func symbol(_ machine: Machine) -> String {
        let name = machine.device.name.lowercased()
        switch machine.device.platform {
        case .ios:
            if name.contains("ipad") { return "ipad" }
            if name.contains("tv") { return "appletv" }
            return "iphone"
        case .android:
            if name.contains("tab") || name.contains("pad") { return "ipad" }
            return "iphone"
        case .linux:
            return "server.rack"
        case .windows:
            if machine.reading?.battery != nil || name.contains("laptop") || name.contains("surface") {
                return "laptopcomputer"
            }
            return "pc"
        case .macOS:
            if name.contains("studio") { return "macstudio" }
            if name.contains("mini") { return "macmini" }
            if machine.reading?.battery != nil || name.contains("book") || name.contains("mbp") { return "macbook" }
            return "desktopcomputer"
        case .other:
            return "desktopcomputer"
        }
    }

    private func batterySymbol(_ battery: Int, onAC: Bool) -> String {
        if onAC { return "battery.100percent.bolt" }
        return "battery.\(Int((Double(battery)/25).rounded()) * 25)percent"
    }

    private func status(_ machine: Machine) -> String {
        if !machine.device.online { return "Offline" }
        if fleet.paused { return "Paused" }
        return machine.error ?? "Connecting…"
    }

    private func sshRequirement(for platform: Device.Platform) -> String {
        switch platform {
        case .macOS:
            "Remote Login and trusted, passwordless SSH"
        case .windows:
            "OpenSSH Server and trusted, passwordless SSH"
        default:
            "SSH access and trusted, passwordless login"
        }
    }

    private func tooltip(_ machine: Machine) -> String {
        let device = machine.device
        var lines = [device.name, device.dns, device.address].compactMap { $0 }
        if let reading = machine.reading {
            if let load = reading.load {
                lines.append("\(reading.cores) cores · Load \(String(format: "%.2f", load))")
            } else {
                lines.append("\(reading.cores) cores")
            }
            lines.append("Mini charts show the last 5 minutes")
        } else if device.canSample, machine.error != nil, !device.local {
            lines.append("Requires \(sshRequirement(for: device.platform)).")
        } else if !device.supportsMetrics {
            lines.append("Tailscale connection status only")
        }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func detail(_ machine: Machine) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(machine.device.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Picker("History", selection: $state.range) {
                    ForEach(TimeRange.allCases) { item in Text(item.label).tag(item) }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
            }
            let series = ChartSeries(machine: machine, now: fleet.now, range: state.range)
            HistoryChart(series: series, focus: state.focus, paused: fleet.paused)
                .id(machine.id)
            if let reading = machine.reading {
                resources(reading)
            } else {
                Text(explanation(machine)).foregroundStyle(.secondary).font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func explanation(_ machine: Machine) -> String {
        if fleet.paused { return "Monitoring paused. Resume to collect new samples." }
        if !machine.device.online { return "Offline · \(lastSeen(machine.device))" }
        if !machine.device.supportsMetrics { return "Online · Tailscale status only." }
        guard let error = machine.error else { return "Waiting for the first reading…" }
        if machine.device.local { return error }
        return "\(error). Check \(sshRequirement(for: machine.device.platform)) for \(machine.device.dns ?? machine.device.address ?? machine.device.name)."
    }

    private func resources(_ reading: Reading) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(spacing: 6) {
                stat("Memory", "\(gib(reading.memoryUsed, digits: 1)) / \(gib(reading.memoryTotal)) GB")
                let free = reading.diskFree.map { "\(gib($0)) GB free" } ?? "—"
                stat("Disk", free).help(reading.diskTotal.map { "\(gib($0)) GB total" } ?? "")
            }
            VStack(spacing: 6) {
                stat("Network", "↓ \(rate(reading.download))  ↑ \(rate(reading.upload))")
                stat("Uptime", duration(reading.uptime))
            }
        }
        .font(.system(size: 11.5).monospacedDigit())
        .lineLimit(1).minimumScaleFactor(0.85)
        .padding(.top, 2)
    }

    private func stat(_ name: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(name).foregroundStyle(Color.caption)
            Spacer(minLength: 0)
            Text(value)
        }
        .frame(maxWidth: .infinity)
    }

    private func gib(_ value: Double, digits: Int = 0) -> String {
        String(format: "%.*f", digits, value / 1_073_741_824)
    }

    private func rate(_ bytes: Double?) -> String {
        guard var amount = bytes else { return "—" }
        for unit in ["B/s", "KB/s", "MB/s", "GB/s"] {
            if amount < 999.5 || unit == "GB/s" {
                return String(format: amount >= 10 || unit == "B/s" ? "%.0f" : "%.1f", amount) + unit
            }
            amount /= 1000
        }
        return "—"
    }

    private func duration(_ seconds: Double) -> String {
        let minutes = Int(min(seconds / 60, 999_999_999))
        if minutes >= 1440 { return "\(minutes/1440)d \(minutes/60%24)h" }
        return "\(minutes/60)h \(minutes%60)m"
    }

    private var activitySection: some View {
        let current = currentActivity
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if !showActivity { refreshID &+= 1 }
                state.showActivity.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(Color.accentColor)
                        .font(.system(size: 14, weight: .semibold))
                    Text("What’s happening?").fontWeight(.medium)
                    Spacer()
                    if let choice, !showActivity {
                        Text(choice.title).font(.caption).foregroundStyle(Color.caption)
                            .lineLimit(1).minimumScaleFactor(0.9)
                            .help(choice.source)
                    } else if showActivity, let current {
                        if current.reused { Text("Recent").font(.caption).foregroundStyle(Color.caption) }
                        Text(current.time, format: .dateTime.hour().minute().second())
                            .font(.system(size: 11).monospacedDigit()).foregroundStyle(Color.caption)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showActivity ? 90 : 0))
                }
                .padding(.horizontal, 3)
                .frame(height: 35)
            }
            .buttonStyle(MenuStyle())
            .accessibilityValue(showActivity ? "Expanded" : (choice.map { "Collapsed, \($0.source)" } ?? "Collapsed"))
            if showActivity {
                VStack(alignment: .leading, spacing: 9) {
                    switch current?.content {
                    case .local(let summary):
                        ActivityView(summary: summary, answer: nil)
                    case .answer(let summary, let text):
                        ActivityView(summary: summary, answer: text)
                    case .failed(let message):
                        Text(message).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    case .asking, nil:
                        HStack(spacing: 7) {
                            ProgressView().controlSize(.small)
                            Text(current == nil ? "Checking current activity…" : "Waiting for an explanation…")
                        }
                    }
                    if let choice {
                        HStack(spacing: 6) {
                            Label(choice.source, systemImage: "sparkles")
                                .lineLimit(1).minimumScaleFactor(0.9)
                                .help(choice.modelArgument)
                            Spacer(minLength: 2)
                            switch current?.content {
                            case .answer: refreshButton("Refresh", choice)
                            case .failed: refreshButton("Retry", choice)
                            default: EmptyView()
                            }
                        }
                        .font(.caption).foregroundStyle(Color.caption)
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
        }
        .background(Color.accentColor.opacity(0.075), in: shape)
        .overlay(shape.strokeBorder(Color.accentColor.opacity(0.16)).allowsHitTesting(false))
    }


    private func refreshButton(_ title: String, _ choice: ExplanationChoice) -> some View {
        Button {
            fleet.selected.recentExplanation = nil
            refreshID &+= 1
        } label: {
            Label(title, systemImage: "arrow.clockwise")
        }
        .buttonStyle(.link)
        .help("Take a new sample and ask \(choice.source)")
    }

    private func lastSeen(_ device: Device) -> String {
        guard let date = device.lastSeen else { return "Offline" }
        return "Seen " + date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

extension Color {
    static var caption: Color { primary.opacity(0.64) }
}

private struct MenuStyle: ButtonStyle {
    var selected = false
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 9)
            .contentShape(Rectangle())
            .background(Color.primary.opacity(configuration.isPressed ? 0.14 : (hover && enabled ? 0.09 : (selected ? 0.055 : 0))),
                        in: RoundedRectangle(cornerRadius: 9))
            .onHover { hover = $0 }
    }
}

private struct GlyphStyle: ButtonStyle {
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 23, height: 23)
            .contentShape(Circle())
            .background(Color.primary.opacity(configuration.isPressed ? 0.15 : (hover ? 0.09 : 0)), in: Circle())
            .foregroundStyle(enabled ? .primary : .secondary)
            .onHover { hover = $0 }
    }
}
