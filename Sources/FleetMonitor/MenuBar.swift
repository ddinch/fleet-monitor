import AppKit
import FleetCore
import Observation
import SwiftUI

@Observable @MainActor
final class MenuShellState {
    let explanations = ExplanationPreferences()
    let updates: UpdateChecker
    var isOpen = false
    var showActivity = false
    var maxHeight: CGFloat = 620
    var range = TimeRange.fiveMinutes
    var focus: Metric?

    init(prepareForRelaunch: @escaping @MainActor () -> Void) {
        self.updates = UpdateChecker(prepareForRelaunch: prepareForRelaunch)
    }
}

private struct MenuHostView: View {
    let fleet: Fleet
    let settings: () -> Void
    let state: MenuShellState
    let resize: (CGFloat) -> Void
    let quit: () -> Void

    var body: some View {
        // When the menu is closed, read no properties on `fleet`
        // so SwiftUI performs zero background observation work.
        if state.isOpen {
            FleetMenu(fleet: fleet, settings: settings, state: state, resize: resize, quit: quit)
        } else {
            Color.clear.frame(width: FleetMenu.width, height: 1)
        }
    }
}

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    private enum StatusSnapshot: Equatable {
        case paused
        case waiting
        case active(title: String, toolTip: String, accessibilityValue: String, bins: [Int?])
    }

    private let fleet: Fleet
    private var settingsWindow: NSWindow?
    private let shellState: MenuShellState
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let content = NSMenuItem()
    private var host: NSHostingView<MenuHostView>!
    private var keyMonitor: Any?

    private var pendingStatusUpdate: Task<Void, Never>?
    private var lastSnapshot: StatusSnapshot?
    private var lastActivityBins: [Int?]?
    private var cachedActivityImage: NSImage?
    private let pauseSymbol = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: "Fleet Monitor")
    private let waitingSymbol = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Fleet Monitor")
    private let activityFallbackSymbol = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil)

    init(fleet: Fleet) {
        self.fleet = fleet
        self.shellState = MenuShellState(prepareForRelaunch: { [weak fleet] in
            fleet?.pause(syncFlush: true)
        })
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(content)
        host = NSHostingView(rootView: MenuHostView(
            fleet: fleet,
            settings: { [weak self] in self?.showSettings() },
            state: shellState,
            resize: { [weak self] height in self?.size(to: height) },
            quit: { [weak self] in
                self?.menu.cancelTracking()
                NSApp.terminate(nil)
            }
        ))
        host.sizingOptions = []
        content.view = host
        item.menu = menu
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.setAccessibilityLabel("Fleet Monitor")
        fleet.didUpdate = { [weak self] immediate in
            self?.scheduleStatusUpdate(immediate: immediate)
        }
        updateStatus()
    }

    func handleCompletedUpdateIfNeeded() {
        guard AppUpdate.consumeCompletedUpdate(
            currentVersion: shellState.updates.version,
            currentBuild: shellState.updates.buildNumber
        ) else { return }
        shellState.updates.markJustUpdated()
        showSettings()
    }

    private func showSettings() {
        menu.cancelTracking()
        if settingsWindow == nil {
            let settings = SettingsView(preferences: shellState.explanations, updates: shellState.updates)
            let window = NSWindow(contentViewController: NSHostingController(rootView: settings))
            window.identifier = SettingsView.windowID
            window.title = "Fleet Monitor Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func size(to height: CGFloat) {
        let size = NSSize(width: FleetMenu.width, height: ceil(height))
        guard size.height > 1, size.height.isFinite, host.frame.size != size else { return }
        host.setFrameSize(size)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let screen = item.button?.window?.screen ?? NSScreen.main
        let available = (screen?.visibleFrame.height ?? 900) - 146
        shellState.maxHeight = max(180, available)
        shellState.isOpen = true
        fleet.setMenuOpen(true)

        host.sizingOptions = .intrinsicContentSize
        host.layoutSubtreeIfNeeded()
        let height = host.fittingSize.height
        host.sizingOptions = []
        size(to: height)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case ",": self.showSettings()
            case "r": self.fleet.refresh(manual: true)
            case "q": self.menu.cancelTracking(); NSApp.terminate(nil)
            default: return event
            }
            return nil
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        shellState.isOpen = false
        // AppKit can retain the SwiftUI menu between openings. A glance at
        // the meters must never start a new paid explanation.
        shellState.showActivity = false
        fleet.setMenuOpen(false)
    }

    private func scheduleStatusUpdate(immediate: Bool) {
        if immediate {
            pendingStatusUpdate?.cancel()
            pendingStatusUpdate = nil
            updateStatus()
            return
        }
        guard pendingStatusUpdate == nil else { return }
        pendingStatusUpdate = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400), tolerance: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.pendingStatusUpdate = nil
            self.updateStatus()
        }
    }

    private func updateStatus() {
        guard let button = item.button else { return }
        let snapshot = makeSnapshot()
        guard snapshot != lastSnapshot else { return }
        let previous = lastSnapshot
        lastSnapshot = snapshot

        switch snapshot {
        case .paused:
            if item.length != NSStatusItem.squareLength { item.length = NSStatusItem.squareLength }
            button.image = pauseSymbol
            if !button.title.isEmpty { button.title = "" }
            button.toolTip = "Fleet Monitor · Paused"
            button.setAccessibilityValue("Paused")

        case .waiting:
            if item.length != NSStatusItem.squareLength { item.length = NSStatusItem.squareLength }
            button.image = waitingSymbol
            if !button.title.isEmpty { button.title = "" }
            button.toolTip = "Fleet Monitor · Waiting for readings"
            button.setAccessibilityValue("Waiting for readings")

        case let .active(title, toolTip, accessibilityValue, bins):
            if item.length != 74 { item.length = 74 }
            if button.title != title { button.title = title }
            if button.toolTip != toolTip { button.toolTip = toolTip }
            if case .active(_, _, let prevA11y, _) = previous, prevA11y == accessibilityValue {
                // Accessibility value unchanged
            } else {
                button.setAccessibilityValue(accessibilityValue)
            }
            if bins != lastActivityBins || cachedActivityImage == nil {
                lastActivityBins = bins
                cachedActivityImage = renderActivityImage(bins: bins)
            }
            if button.image !== cachedActivityImage { button.image = cachedActivityImage }
        }
    }

    private func makeSnapshot() -> StatusSnapshot {
        guard let machine = fleet.busiest, let point = machine.reading?.point else {
            return fleet.paused ? .paused : .waiting
        }
        let value = percent(point[point.busiest])
        let title = " " + value
        let summary = "\(machine.device.name) · \(point.busiest.rawValue) \(value)"
        let toolTip = "Fleet Monitor\n\(summary)\nHighest CPU or GPU across reporting devices"
        let bins = computeActivityBins()
        return .active(title: title, toolTip: toolTip, accessibilityValue: summary, bins: bins)
    }

    /// Peak CPU or GPU across all machines in each of the last 18 five-second epochs,
    /// quantized to integer percentages so identical visual frames hit the image cache
    /// without shifting bin boundaries as staggered machines report.
    private func computeActivityBins() -> [Int?] {
        let step = Double(Sampler.interval)
        let nowEpoch = Int64(floor(fleet.now.timeIntervalSinceReferenceDate / step))
        var latestEpoch = Int64.min
        for machine in fleet.machines {
            if let time = machine.reading?.point.time {
                let epoch = Int64(floor(time.timeIntervalSinceReferenceDate / step))
                if epoch > latestEpoch { latestEpoch = epoch }
            }
        }
        let anchorEpoch = latestEpoch == Int64.min ? nowEpoch : min(nowEpoch, max(latestEpoch, nowEpoch - 1))
        var peaks = [Double?](repeating: nil, count: 18)
        for machine in fleet.machines {
            machine.withBuffer { buffer in
                buffer.forEachReversed { sample in
                    let delta = anchorEpoch - Int64(floor(sample.time.timeIntervalSinceReferenceDate / step))
                    if delta >= 18 { return false }
                    if delta < 0 { return true }
                    let index = Int(delta)
                    let peak = max(sample.cpu, sample.gpu ?? 0)
                    peaks[index] = max(peaks[index] ?? 0, peak)
                    return true
                }
            }
        }
        return peaks.map { value in
            value.map { min(100, max(0, Int($0.rounded()))) }
        }
    }

    private func renderActivityImage(bins: [Int?]) -> NSImage? {
        var populated = 0
        for b in bins where b != nil { populated += 1 }
        if populated < 3, let symbol = activityFallbackSymbol {
            return symbol
        }
        let image = NSImage(size: NSSize(width: 27, height: 16), flipped: false) { _ in
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            NSColor.black.set()
            var connected = false
            for (index, value) in bins.enumerated() {
                guard let value else { connected = false; continue }
                let p = NSPoint(x: 25 - CGFloat(index) * 1.4, y: 2 + CGFloat(value) * 0.12)
                if connected { path.line(to: p) } else { path.move(to: p) }
                if index == 0 {
                    NSBezierPath(ovalIn: NSRect(x: p.x - 1.6, y: p.y - 1.6, width: 3.2, height: 3.2)).fill()
                }
                connected = true
            }
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
