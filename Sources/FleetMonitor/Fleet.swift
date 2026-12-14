import AppKit
import FleetCore
import Observation

@MainActor @Observable
final class Machine: Identifiable {
    let id: String
    var device: Device
    var reading: Reading?
    var error: String?
    private(set) var historyVersion: UInt64 = 0
    @ObservationIgnored private var buffer = PointBuffer()
    @ObservationIgnored var sampling: Task<Void, Never>?
    @ObservationIgnored var started: Date?
    @ObservationIgnored var backoff = ReconnectBackoff()

    init(_ device: Device) {
        self.id = device.id
        self.device = device
    }

    var pointCount: Int {
        _ = historyVersion
        return buffer.count
    }

    var hasHistory: Bool {
        _ = historyVersion
        return !buffer.isEmpty
    }

    func withBuffer<R>(_ body: (PointBuffer) -> R) -> R {
        body(buffer)
    }

    func stop(clearError: Bool = true) {
        sampling?.cancel()
        sampling = nil
        started = nil
        reading = nil
        if clearError { error = nil }
    }

    func accept(_ reading: Reading) {
        let point = reading.point
        buffer.append(point)
        buffer.trim(before: point.time.addingTimeInterval(-Trend.retention))
        self.reading = reading
        self.error = nil
        backoff.reset()
        historyVersion &+= 1
    }

    func trim(at date: Date) {
        let cutoff = date.addingTimeInterval(-Trend.retention)
        if buffer.trim(before: cutoff) > 0 {
            historyVersion &+= 1
        }
    }

    func prependHistorical(_ historical: [Point]) {
        guard !historical.isEmpty else { return }
        let beforeCount = buffer.count
        buffer.prepend(historical)
        if buffer.count != beforeCount {
            historyVersion &+= 1
        }
    }
}

@Observable @MainActor
final class Fleet {
    static let backgroundRefreshInterval: TimeInterval = 120
    static let foregroundRefreshInterval: TimeInterval = 30
    static let openRefreshStaleness: TimeInterval = 5

    var machines = [Machine(.thisMac())]
    var selectedID = Device.localID
    var paused = false
    var refreshing = false
    var discoveryProblem: String?
    var historyProblem = false
    var now = Date()
    @ObservationIgnored var didUpdate: ((_ immediate: Bool) -> Void)?
    @ObservationIgnored private var history: History?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var discovery: Task<Void, Never>?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var menuOpen = false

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

    func setMenuOpen(_ open: Bool) {
        menuOpen = open
        guard open, !paused else { return }
        now = .now
        if discoveryProblem != nil || now.timeIntervalSince(lastRefresh) >= Self.openRefreshStaleness {
            refresh(manual: false)
        }
    }

    func resume() {
        paused = false
        now = .now
        for machine in machines {
            machine.backoff.reset()
            if machine.device.local { connect(machine) }
        }
        refresh(manual: true)
        polling?.cancel()
        polling = Task { [weak self] in
            let clock = ContinuousClock()
            let step = Duration.seconds(Sampler.interval)
            let tolerance = Duration.milliseconds(500)
            var nextTick = clock.now.advanced(by: step)
            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: nextTick, tolerance: tolerance)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.tick()
                let current = clock.now
                nextTick = nextTick.advanced(by: step)
                if nextTick <= current {
                    nextTick = current.advanced(by: step)
                }
            }
        }
        didUpdate?(true)
    }

    func pause(syncFlush: Bool = false) {
        paused = true
        polling?.cancel()
        polling = nil
        discovery?.cancel()
        discovery = nil
        refreshing = false
        for machine in machines { machine.stop() }
        if syncFlush {
            do {
                try history?.flushSync()
            } catch {
                historyProblem = true
            }
        } else if let history {
            Task { [weak self] in
                do {
                    try await history.flush()
                } catch {
                    self?.historyProblem = true
                }
            }
        }
        didUpdate?(true)
    }

    private func tick() {
        now = .now
        for machine in machines {
            machine.trim(at: now)
            if let date = machine.reading?.point.time ?? machine.started,
               now.timeIntervalSince(date) > Trend.gap {
                machine.stop(clearError: false)
                machine.error = "No recent samples"
                if !machine.device.local {
                    machine.backoff.recordFailure(at: now, kind: .transient)
                }
            } else if !machine.device.local, machine.device.canSample,
                      machine.sampling == nil, machine.backoff.canAttempt(at: now) {
                connect(machine)
            }
        }
        let interval = menuOpen ? Self.foregroundRefreshInterval : Self.backgroundRefreshInterval
        if now.timeIntervalSince(lastRefresh) >= interval {
            refresh(manual: false)
        }
        didUpdate?(false)
    }

    func refresh(manual: Bool = false) {
        guard !paused else { return }
        if manual {
            for machine in machines { machine.backoff.reset() }
            if refreshing {
                discovery?.cancel()
                discovery = nil
                refreshing = false
            }
        }
        guard !refreshing else { return }
        refreshing = true
        lastRefresh = .now
        discovery = Task { [weak self] in
            guard let self else { return }
            do {
                let devices = try await Discovery.devices()
                guard !Task.isCancelled else { return }
                if self.discoveryProblem != nil { self.discoveryProblem = nil }
                self.reconcile(devices)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                let problem = error as? Discovery.Problem ?? .failed
                if self.discoveryProblem != problem.rawValue {
                    self.discoveryProblem = problem.rawValue
                }
                if !problem.retainsExistingFleet {
                    // Explicit Tailscale missing/disconnected state tears down remote peers.
                    self.reconcile([.thisMac()])
                }
                // Transient discovery failures retain existing healthy fleet streams.
            }
            self.refreshing = false
            self.didUpdate?(manual)
        }
    }

    private func reconcile(_ devices: [Device]) {
        var previous = Dictionary(machines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var used = Set<String>()
        var next = [Machine]()
        next.reserveCapacity(devices.count)

        for device in devices where used.insert(device.id).inserted {
            let machine: Machine
            if let existing = previous.removeValue(forKey: device.id) {
                machine = existing
                let endpointChanged = existing.device.address != device.address ||
                    existing.device.dns != device.dns ||
                    existing.device.os != device.os
                let becameSampleable = !existing.device.canSample && device.canSample
                if !device.local && (!device.canSample || endpointChanged) {
                    existing.stop()
                }
                if becameSampleable || endpointChanged {
                    existing.backoff.reset()
                }
                if existing.device != device {
                    existing.device = device
                }
            } else {
                machine = Machine(device)
                restore(machine)
            }
            next.append(machine)
            connect(machine)
        }
        for removed in previous.values { removed.stop() }

        let orderChanged = machines.count != next.count ||
            zip(machines, next).contains { $0.id != $1.id }
        if orderChanged {
            machines = next
        }
        if !used.contains(selectedID) {
            selectedID = Device.localID
        }
    }

    private func restore(_ machine: Machine) {
        guard let history, machine.device.supportsMetrics else { return }
        Task { [weak self, weak machine] in
            do {
                guard let machine else { return }
                let previous = try await history.load(machine.id, now: .now)
                machine.prependHistorical(previous)
            } catch {
                self?.historyProblem = true
            }
        }
    }

    private func connect(_ machine: Machine) {
        guard !paused, machine.device.canSample, machine.sampling == nil else { return }
        if !machine.device.local, !machine.backoff.canAttempt(at: .now) {
            return
        }
        let hadReading = machine.reading != nil
        machine.started = .now
        if machine.error != nil { machine.error = nil }
        machine.sampling = Task { [weak self, weak machine] in
            guard let machine, !Task.isCancelled else { return }
            do {
                let stream = try Monitoring.stream(for: machine.device)
                for await event in stream {
                    guard !Task.isCancelled, let self else { return }
                    switch event {
                    case .sample(let reading):
                        let isFirst = !hadReading && machine.reading == nil
                        machine.accept(reading)
                        if reading.point.time > self.now {
                            self.now = reading.point.time
                        }
                        self.didUpdate?(isFirst)
                        if let history = self.history {
                            do {
                                try await history.append(reading.point, for: machine.id)
                                if self.historyProblem { self.historyProblem = false }
                            } catch {
                                self.historyProblem = true
                            }
                        }
                    case .stopped(let message):
                        machine.error = message
                        if !machine.device.local {
                            machine.backoff.recordFailure(
                                at: .now,
                                kind: ReconnectBackoff.classify(errorMessage: message)
                            )
                        }
                    }
                }
            } catch {
                machine.error = "Couldn’t start sampler"
                if !machine.device.local {
                    machine.backoff.recordFailure(at: .now, kind: .transient)
                }
            }
            guard !Task.isCancelled else { return }
            machine.sampling = nil
            machine.started = nil
            machine.reading = nil
            self?.didUpdate?(false)
        }
    }
}
