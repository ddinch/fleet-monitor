import AppKit
import FleetCore
import SwiftUI

struct FleetMenu: View {
    static let width: CGFloat = 404
    private let inset: CGFloat = 14
    private let column: CGFloat = 61
    let fleet: Fleet
    let loginItem: LoginItem
    @Bindable var state: MenuShellState
    let resize: (CGFloat) -> Void
    let quit: () -> Void
    @State private var bodyHeight: CGFloat = 0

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
            Toggle(isOn: Binding(get: { loginItem.enabled }, set: loginItem.setEnabled)) {
                Text("Launch at Login").frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(loginItem.needsApproval)
            .padding(.horizontal, inset)
            .frame(height: 32)
            if loginItem.needsApproval || loginItem.error != nil {
                Button(action: loginItem.openSettings) {
                    HStack {
                        Text(loginItem.needsApproval ? "Allow Fleet Monitor in Login Items…" : "Couldn’t update login item. Open Settings…")
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                    }
                    .foregroundStyle(Color.secondary)
                    .font(.system(size: 12))
                    .frame(height: 24)
                }
                .buttonStyle(MenuStyle())
                .padding(.horizontal, 5)
                .help(loginItem.error ?? "Open Login Items in System Settings")
            }
            separator
            Button(action: quit) {
                HStack {
                    Text("Quit Fleet Monitor")
                    Spacer()
                    Text("⌘Q").foregroundStyle(.tertiary)
                }
                .frame(height: 25)
            }
            .buttonStyle(MenuStyle())
            .padding(.horizontal, 5).padding(.top, 4).padding(.bottom, 1)
        }
        .font(.system(size: 13))
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resize($0) }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Text("Fleet Monitor").bold()
            Spacer(minLength: 4)
            let online = fleet.machines.filter(\.device.online).count
            let summary: String = if fleet.paused {
                "Paused"
            } else if fleet.discoveryProblem != nil && fleet.machines.count == 1 {
                "This Mac only"
            } else {
                "\(online) of \(fleet.machines.count) online"
            }
            Text(summary)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(Color.caption)
                .padding(.trailing, 2)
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
            if !fleet.others.isEmpty {
                separator
                disclosure.padding(.horizontal, 5).padding(.vertical, 3)
                if state.expanded {
                    ForEach(fleet.others) { machine in
                        otherRow(machine).padding(.horizontal, 5)
                    }
                    Color.clear.frame(height: 5)
                }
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

    private var disclosure: some View {
        Button {
            state.expanded.toggle()
        } label: {
            HStack {
                Text("Other Devices")
                Spacer()
                let online = fleet.others.filter(\.device.online).count
                Text(online == 0 ? "\(fleet.others.count) offline" : "\(online) online")
                    .font(.system(size: 12)).foregroundStyle(Color.caption)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(state.expanded ? 90 : 0))
            }
            .frame(height: 26)
        }
        .buttonStyle(MenuStyle())
    }

    private func otherRow(_ machine: Machine) -> some View {
        let device = machine.device
        let hasHistory = machine.hasHistory
        return Button {
            if hasHistory { fleet.selectedID = machine.id }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol(machine)).frame(width: 18)
                Text(device.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(device.online ? "Online · Status only" : lastSeen(device))
                    .font(.system(size: 11)).foregroundStyle(Color.caption)
                if hasHistory { Image(systemName: "chart.xyaxis.line").foregroundStyle(.secondary) }
            }
            .frame(height: 28)
        }
        .buttonStyle(MenuStyle(selected: machine.id == fleet.selectedID))
        .disabled(!hasHistory)
        .help(tooltip(machine))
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
