import AppKit
import FleetCore
import SwiftUI

@main @MainActor
enum FleetMonitor {
    static func main() {
        if let flag = CommandLine.arguments.dropFirst().first, ["--task-label", "--clear-label"].contains(flag) {
            exit(TaskLabels().command(Array(CommandLine.arguments.dropFirst())) ? 0 : 1)
        }
        if CommandLine.arguments.dropFirst().first == "--launch-at-login" {
            guard Bundle.main.bundleURL.pathExtension == "app" else {
                print("Run this command from the installed Fleet Monitor app.")
                exit(1)
            }
            let login = LoginItem()
            switch CommandLine.arguments.dropFirst(2).first {
            case "on": login.setEnabled(true)
            case "off": login.setEnabled(false)
            case "status", nil: break
            default:
                print("Usage: FleetMonitor --launch-at-login [on|off|status]")
                exit(2)
            }
            if let error = login.error { print(error) }
            print(login.needsApproval ? "Requires approval in Login Items" : (login.enabled ? "Enabled" : "Disabled"))
            exit(login.error == nil && !login.needsApproval ? 0 : 1)
        }
        if CommandLine.arguments.contains("--probe") {
            Task { await probe() }
            RunLoop.main.run()
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func probe() async {
        let fleet = Fleet()
        fleet.start()
        let deadline = Date.now.addingTimeInterval(17)
        repeat {
            try? await Task.sleep(for: .milliseconds(200))
        } while Date.now < deadline && (fleet.refreshing || fleet.live.contains { $0.reading == nil && $0.error == nil })
        if let problem = fleet.discoveryProblem { print(problem) }
        for machine in fleet.machines {
            let device = machine.device
            if let reading = machine.reading {
                print("\(device.name) · \(reading.chip) · \(reading.cores) cores",
                      "CPU \(Int(reading.point.cpu))% GPU \(reading.point.gpu.map { "\(Int($0))%" } ?? "—")",
                      "RAM \(Int(reading.point.ram))% Battery \(reading.battery.map(String.init) ?? "—")",
                      "↓ \(reading.download.map { String(format: "%.0f", $0) } ?? "—") B/s",
                      "↑ \(reading.upload.map { String(format: "%.0f", $0) } ?? "—") B/s",
                      "History \(machine.pointCount)")
            } else {
                print(device.name, machine.error ?? (device.online ? "Online" : "Offline"))
            }
        }
        let failed = fleet.live.contains { $0.reading == nil } || fleet.discoveryProblem != nil
        fleet.pause(syncFlush: true)
        exit(failed || fleet.historyProblem ? 1 : 0)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let fleet = Fleet()
    var bar: MenuBar?

    func applicationDidFinishLaunching(_ notification: Notification) {
        bar = MenuBar(fleet: fleet)
        Task.detached(priority: .background) { TaskLabels().prune() }
        fleet.start()
        bar?.handleCompletedUpdateIfNeeded()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private var resumeAfterWake = false
    @objc private func willSleep() {
        resumeAfterWake = !fleet.paused
        fleet.pause(syncFlush: true)
    }
    @objc private func didWake() {
        if resumeAfterWake { fleet.resume() }
    }
    func applicationWillTerminate(_ notification: Notification) {
        fleet.pause(syncFlush: true)
    }
}
