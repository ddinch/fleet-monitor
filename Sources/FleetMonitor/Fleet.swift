import AppKit
import FleetCore
import Observation

@MainActor @Observable
final class Machine: Identifiable {
    let id: String
    var device: Device
    var reading: Reading?
    var points = [Point]()
    var error: String?
    @ObservationIgnored var sampling: Task<Void, Never>?
    @ObservationIgnored var started: Date?

    init(_ device: Device) {
        self.id = device.id
        self.device = device
    }

    func stop() {
        sampling?.cancel()
        sampling = nil
        started = nil
        reading = nil
        error = nil
    }

    func accept(_ reading: Reading) {
        let point = reading.point
        if let previous = points.last, previous.time >= point.time {
            points.removeAll { $0.time >= point.time }
        }
        self.reading = reading
        points.append(point)
        trim(at: point.time)
    }

    func trim(at date: Date) {
        let cutoff = date.addingTimeInterval(-Trend.retention)
        if let first = points.first, first.time < cutoff {
            points.removeFirst(Trend.window(points, since: cutoff).startIndex)
        }
    }
}

@Observable @MainActor
final class Fleet {
    var machines = [Machine(.thisMac())]
    var selectedID = Device.localID
    var paused = false
    var refreshing = false
    var discoveryProblem: String?
    var historyProblem = false
    var now = Date()
    @ObservationIgnored var didUpdate: (() -> Void)?
    @ObservationIgnored private var history: History?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var discovery: Task<Void, Never>?
    @ObservationIgnored private var lastRefresh = Date.distantPast

    var live: [Machine] { machines.filter { $0.device.canSample } }
    var others: [Machine] { machines.filter { !$0.device.canSample } }
    var selected: Machine { machines.first { $0.id == selectedID } ?? machines[0] }
    var busiest: Machine? {
        live.compactMap { machine in
            machine.reading.map { (machine, max($0.point.cpu, $0.point.gpu ?? 0)) }
        }.max { $0.1 < $1.1 }?.0
    }

    func start() {
        let url = URL.applicationSupportDirectory
            .appending(path: "Fleet Monitor/history.sqlite")
        history = try? History(url: url)
        historyProblem = history == nil
        restore(machines[0])
        resume()
    }

    func resume() {
        paused = false
        now = .now
        for machine in machines where machine.device.local { connect(machine) }
        refresh()
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Sampler.interval))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
        didUpdate?()
    }

    func pause() {
        paused = true
        polling?.cancel()
        discovery?.cancel()
        refreshing = false
        for machine in machines { machine.stop() }
        didUpdate?()
    }

    private func tick() {
        now = .now
        for machine in machines {
            machine.trim(at: now)
            if let date = machine.reading?.point.time ?? machine.started,
               now.timeIntervalSince(date) > Trend.gap {
                machine.stop()
                machine.error = "No recent samples"
            }
        }
        if now.timeIntervalSince(lastRefresh) >= 30 { refresh() }
        didUpdate?()
    }

    func refresh() {
        guard !paused, !refreshing else { return }
        refreshing = true
        lastRefresh = .now
        discovery = Task {
            do {
                let devices = try await Discovery.devices()
                guard !Task.isCancelled else { return }
                discoveryProblem = nil
                reconcile(devices)
            } catch {
                guard !Task.isCancelled else { return }
                discoveryProblem = (error as? Discovery.Problem ?? .failed).rawValue
                reconcile([.thisMac()])
            }
            refreshing = false
            didUpdate?()
        }
    }

    private func reconcile(_ devices: [Device]) {
        var previous = Dictionary(machines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var used = Set<String>()
        var next = [Machine]()
        for device in devices where used.insert(device.id).inserted {
            let machine: Machine
            if let existing = previous.removeValue(forKey: device.id) {
                machine = existing
                if !device.local && (!device.canSample || existing.device.address != device.address ||
                                    existing.device.dns != device.dns) {
                    existing.stop()
                }
                machine.device = device
            } else {
                machine = Machine(device)
                restore(machine)
            }
            next.append(machine)
            connect(machine)
        }
        for removed in previous.values { removed.stop() }
        machines = next
        if !used.contains(selectedID) { selectedID = Device.localID }
    }

    private func restore(_ machine: Machine) {
        guard let history, machine.device.supportsMetrics else { return }
        Task {
            do {
                let previous = try await history.load(machine.id, now: .now)
                let start = machine.points.first?.time ?? .distantFuture
                machine.points = previous.filter { $0.time < start } + machine.points
            } catch { historyProblem = true }
        }
    }

    private func connect(_ machine: Machine) {
        guard !paused, machine.device.canSample, machine.sampling == nil else { return }
        machine.started = .now
        machine.error = nil
        machine.sampling = Task { [weak self, weak machine] in
            guard let machine, !Task.isCancelled else { return }
            do {
                let stream = try Monitoring.stream(for: machine.device)
                for await event in stream {
                    guard !Task.isCancelled, let self else { return }
                    switch event {
                    case .sample(let reading):
                        machine.accept(reading)
                        now = max(now, reading.point.time)
                        didUpdate?()
                        do { try await history?.append(reading.point, for: machine.id) }
                        catch { historyProblem = true }
                    case .stopped(let message):
                        machine.error = message
                    }
                }
            } catch { machine.error = "Couldn’t start sampler" }
            guard !Task.isCancelled else { return }
            machine.sampling = nil
            machine.started = nil
            machine.reading = nil
            self?.didUpdate?()
        }
    }
}
