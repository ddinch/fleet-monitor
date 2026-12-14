import AppKit
import FleetCore
import SwiftUI

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    private let fleet: Fleet
    private let loginItem = LoginItem()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let content = NSMenuItem()
    private var host: NSHostingView<FleetMenu>!
    private var keyMonitor: Any?

    init(fleet: Fleet) {
        self.fleet = fleet
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(content)
        host = NSHostingView(rootView: view(maxHeight: 620))
        host.sizingOptions = []
        content.view = host
        item.menu = menu
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.setAccessibilityLabel("Fleet Monitor")
        fleet.didUpdate = { [weak self] in self?.updateStatus() }
        updateStatus()
    }

    private func view(maxHeight: CGFloat) -> FleetMenu {
        FleetMenu(fleet: fleet, loginItem: loginItem, maxHeight: maxHeight, resize: { [weak self] height in
            self?.size(to: height)
        }, quit: { [weak self] in
            self?.menu.cancelTracking()
            NSApp.terminate(nil)
        })
    }

    private func size(to height: CGFloat) {
        let size = NSSize(width: FleetMenu.width, height: ceil(height))
        guard size.height > 1, size.height.isFinite, host.frame.size != size else { return }
        host.setFrameSize(size)
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginItem.refresh()
        let screen = item.button?.window?.screen ?? NSScreen.main
        let available = (screen?.visibleFrame.height ?? 900) - 146
        host.rootView = view(maxHeight: max(180, available))
        host.sizingOptions = .intrinsicContentSize
        let height = host.fittingSize.height
        host.sizingOptions = []
        size(to: height)
        if !fleet.paused { fleet.refresh() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": self.fleet.refresh()
            case "q": self.menu.cancelTracking(); NSApp.terminate(nil)
            default: return event
            }
            return nil
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func updateStatus() {
        guard let button = item.button else { return }
        guard let machine = fleet.busiest, let point = machine.reading?.point else {
            item.length = NSStatusItem.squareLength
            let name = fleet.paused ? "pause.circle" : "waveform.path.ecg"
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: "Fleet Monitor")
            button.title = ""
            button.toolTip = fleet.paused ? "Fleet Monitor · Paused" : "Fleet Monitor · Waiting for readings"
            return
        }
        item.length = 74
        let value = percent(point[point.busiest])
        button.title = " " + value
        let summary = "\(machine.device.name) · \(point.busiest.rawValue) \(value)"
        button.toolTip = "Fleet Monitor\n\(summary)\nHighest CPU or GPU across reporting devices"
        button.setAccessibilityValue(summary)
        button.image = activityImage()
    }

    /// Peak CPU or GPU across all machines in each of the last 18 five-second intervals.
    private func activityImage() -> NSImage {
        let step = Double(Sampler.interval)
        var peaks = Array<Double?>(repeating: nil, count: 18)
        for machine in fleet.machines {
            for sample in machine.points.reversed() {
                let age = fleet.now.timeIntervalSince(sample.time)
                if age >= step * Double(peaks.count) { break }
                let index = max(0, Int(age / step))
                peaks[index] = max(peaks[index] ?? 0, sample.cpu, sample.gpu ?? 0)
            }
        }
        let data = peaks
        if data.compactMap({ $0 }).count < 3,
           let symbol = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil) {
            return symbol
        }
        let image = NSImage(size: NSSize(width: 27, height: 16), flipped: false) { _ in
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            NSColor.black.set()
            var connected = false
            for (index, value) in data.enumerated() {
                guard let value else { connected = false; continue }
                let p = NSPoint(x: 25 - CGFloat(index) * 1.4, y: 2 + value * 0.12)
                if connected { path.line(to: p) } else { path.move(to: p) }
                if index == 0 {
                    NSBezierPath(ovalIn: NSRect(x: p.x-1.6, y: p.y-1.6, width: 3.2, height: 3.2)).fill()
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
