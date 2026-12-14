import Foundation
import SQLite3

/// Only time, a stable node ID and the three plotted values leave memory.
/// Executes all SQLite I/O on a dedicated serial DispatchQueue (off MainActor and
/// Swift's cooperative thread pool), batching writes into periodic transactions.
public final class History: @unchecked Sendable {
    public static let defaultFlushInterval: TimeInterval = 45
    public static let defaultMaxPending = 256
    private static let hardPendingCap = 20_480

    private struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private final class Storage: @unchecked Sendable {
        let handle: OpaquePointer
        let insertStmt: OpaquePointer
        let loadStmt: OpaquePointer
        let devicesStmt: OpaquePointer
        let pruneDeviceStmt: OpaquePointer
        let flushInterval: TimeInterval
        let maxPending: Int
        let queue: DispatchQueue

        var pending: [(id: String, point: Point)] = []
        var lastWallFlush: Date = .distantPast
        var lastPrune: Date = .distantPast
        var flushTimer: DispatchSourceTimer?

        init(url: URL, flushInterval: TimeInterval, maxPending: Int, queue: DispatchQueue) throws {
            self.flushInterval = max(0.05, flushInterval)
            self.maxPending = max(1, maxPending)
            self.queue = queue

            var pointer: OpaquePointer?
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            let code = sqlite3_open_v2(url.path, &pointer, flags, nil)
            guard code == SQLITE_OK, let pointer else {
                let msg = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open history"
                sqlite3_close(pointer)
                throw Failure(message: msg)
            }
            self.handle = pointer

            do {
                let setup = """
                PRAGMA busy_timeout=2000;
                PRAGMA journal_mode=WAL;
                PRAGMA synchronous=NORMAL;
                PRAGMA temp_store=MEMORY;
                CREATE TABLE IF NOT EXISTS history (
                    device TEXT NOT NULL, time REAL NOT NULL, cpu REAL, gpu REAL, ram REAL,
                    PRIMARY KEY(device, time)
                ) WITHOUT ROWID;
                DROP INDEX IF EXISTS expiry;
                """
                guard sqlite3_exec(handle, setup, nil, nil, nil) == SQLITE_OK else {
                    throw Failure(message: String(cString: sqlite3_errmsg(handle)))
                }

                self.insertStmt = try Self.prepare(
                    handle,
                    sql: "INSERT OR REPLACE INTO history (device, time, cpu, gpu, ram) VALUES (?, ?, ?, ?, ?)"
                )
                self.loadStmt = try Self.prepare(
                    handle,
                    sql: "SELECT time, cpu, gpu, ram FROM history WHERE device = ? AND time BETWEEN ? AND ? ORDER BY time"
                )
                // Loose index scan (skip-scan) across the clustered PRIMARY KEY(device, time)
                // to expire old rows for every device without a secondary index.
                self.devicesStmt = try Self.prepare(
                    handle,
                    sql: """
                    WITH RECURSIVE devs(d) AS (
                        SELECT min(device) FROM history
                        UNION ALL
                        SELECT (SELECT min(device) FROM history WHERE device > d)
                        FROM devs WHERE d IS NOT NULL
                    )
                    SELECT d FROM devs WHERE d IS NOT NULL
                    """
                )
                self.pruneDeviceStmt = try Self.prepare(
                    handle,
                    sql: "DELETE FROM history WHERE device = ? AND time < ?"
                )
            } catch {
                sqlite3_close(handle)
                throw error
            }
        }

        deinit {
            flushTimer?.cancel()
            flushTimer = nil
            if !pending.isEmpty {
                let latestPointTime = pending.map(\.point.time).max() ?? .now
                try? flushLocked(pruneAt: latestPointTime, wallNow: .now)
            }
            sqlite3_finalize(insertStmt)
            sqlite3_finalize(loadStmt)
            sqlite3_finalize(devicesStmt)
            sqlite3_finalize(pruneDeviceStmt)
            sqlite3_close(handle)
        }

        func appendLocked(_ point: Point, for id: String, wallNow: Date) throws {
            pending.append((id, point))
            if pending.count > History.hardPendingCap {
                pending.removeFirst(pending.count - History.hardPendingCap)
            }
            if pending.count >= maxPending ||
                (lastWallFlush != .distantPast && wallNow.timeIntervalSince(lastWallFlush) >= flushInterval) {
                let latestPointTime = pending.map(\.point.time).max() ?? point.time
                try flushLocked(pruneAt: latestPointTime, wallNow: wallNow)
            } else {
                if lastWallFlush == .distantPast {
                    lastWallFlush = wallNow
                }
                scheduleFlushTimerLocked()
            }
        }

        func flushLocked(pruneAt: Date, wallNow: Date) throws {
            cancelFlushTimerLocked()
            let shouldPrune = lastPrune == .distantPast || abs(pruneAt.timeIntervalSince(lastPrune)) >= 300
            guard !pending.isEmpty || shouldPrune else {
                lastWallFlush = wallNow
                return
            }

            do {
                try exec("BEGIN IMMEDIATE")
            } catch {
                if !pending.isEmpty { scheduleFlushTimerLocked() }
                throw error
            }

            do {
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for entry in pending {
                    sqlite3_reset(insertStmt)
                    sqlite3_clear_bindings(insertStmt)
                    sqlite3_bind_text(insertStmt, 1, entry.id, -1, transient)
                    sqlite3_bind_double(insertStmt, 2, entry.point.time.timeIntervalSince1970)
                    sqlite3_bind_double(insertStmt, 3, entry.point.cpu)
                    if let gpu = entry.point.gpu {
                        sqlite3_bind_double(insertStmt, 4, gpu)
                    } else {
                        sqlite3_bind_null(insertStmt, 4)
                    }
                    sqlite3_bind_double(insertStmt, 5, entry.point.ram)
                    guard sqlite3_step(insertStmt) == SQLITE_DONE else {
                        throw currentFailure
                    }
                }
                sqlite3_reset(insertStmt)

                if shouldPrune {
                    try pruneAllDevicesInTransactionLocked(at: pruneAt)
                }

                try exec("COMMIT")
                pending.removeAll(keepingCapacity: true)
                lastWallFlush = wallNow
                if shouldPrune {
                    lastPrune = pruneAt
                }
            } catch {
                sqlite3_reset(insertStmt)
                sqlite3_reset(devicesStmt)
                sqlite3_reset(pruneDeviceStmt)
                _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
                if !pending.isEmpty { scheduleFlushTimerLocked() }
                throw error
            }
        }

        func loadLocked(_ id: String, now: Date) throws -> [Point] {
            var flushError: Error?
            let shouldPrune = lastPrune == .distantPast || abs(now.timeIntervalSince(lastPrune)) >= 300
            if !pending.isEmpty || shouldPrune {
                do {
                    try flushLocked(pruneAt: now, wallNow: .now)
                } catch {
                    flushError = error
                }
            }

            let cutoff = now.timeIntervalSince1970 - Trend.retention
            let upper = now.timeIntervalSince1970

            sqlite3_reset(loadStmt)
            sqlite3_clear_bindings(loadStmt)
            defer { sqlite3_reset(loadStmt) }

            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(loadStmt, 1, id, -1, transient)
            sqlite3_bind_double(loadStmt, 2, cutoff)
            sqlite3_bind_double(loadStmt, 3, upper)

            var points = [Point]()
            while true {
                switch sqlite3_step(loadStmt) {
                case SQLITE_ROW:
                    let time = Date(timeIntervalSince1970: sqlite3_column_double(loadStmt, 0))
                    let gpu = sqlite3_column_type(loadStmt, 2) == SQLITE_NULL
                        ? nil
                        : sqlite3_column_double(loadStmt, 2)
                    points.append(Point(
                        time: time,
                        cpu: sqlite3_column_double(loadStmt, 1),
                        gpu: gpu,
                        ram: sqlite3_column_double(loadStmt, 3)
                    ))
                case SQLITE_DONE:
                    if !pending.isEmpty {
                        // Merge any unflushed in-memory points (e.g. if flush failed transiently).
                        let extras = pending.compactMap { entry -> Point? in
                            guard entry.id == id else { return nil }
                            let ts = entry.point.time.timeIntervalSince1970
                            guard ts >= cutoff && ts <= upper else { return nil }
                            return entry.point
                        }
                        if !extras.isEmpty {
                            var byTime = Dictionary(points.map { ($0.time, $0) }, uniquingKeysWith: { _, latest in latest })
                            for p in extras { byTime[p.time] = p }
                            points = byTime.values.sorted { $0.time < $1.time }
                        }
                    } else if let flushError, points.isEmpty {
                        throw flushError
                    }
                    return points
                default:
                    throw currentFailure
                }
            }
        }

        private func pruneAllDevicesInTransactionLocked(at time: Date) throws {
            let cutoff = time.timeIntervalSince1970 - Trend.retention
            sqlite3_reset(devicesStmt)
            defer { sqlite3_reset(devicesStmt) }

            var devices = [String]()
            stepLoop: while true {
                switch sqlite3_step(devicesStmt) {
                case SQLITE_ROW:
                    if let text = sqlite3_column_text(devicesStmt, 0) {
                        devices.append(String(cString: text))
                    }
                case SQLITE_DONE:
                    break stepLoop
                default:
                    throw currentFailure
                }
            }

            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for deviceID in devices {
                sqlite3_reset(pruneDeviceStmt)
                sqlite3_clear_bindings(pruneDeviceStmt)
                sqlite3_bind_text(pruneDeviceStmt, 1, deviceID, -1, transient)
                sqlite3_bind_double(pruneDeviceStmt, 2, cutoff)
                guard sqlite3_step(pruneDeviceStmt) == SQLITE_DONE else {
                    sqlite3_reset(pruneDeviceStmt)
                    throw currentFailure
                }
            }
            sqlite3_reset(pruneDeviceStmt)
        }

        private func scheduleFlushTimerLocked() {
            guard flushTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let leeway = DispatchTimeInterval.milliseconds(min(5_000, max(50, Int(flushInterval * 100))))
            timer.schedule(deadline: .now() + flushInterval, repeating: .never, leeway: leeway)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.flushTimer?.cancel()
                self.flushTimer = nil
                guard !self.pending.isEmpty else { return }
                let latestPointTime = self.pending.map(\.point.time).max() ?? .now
                try? self.flushLocked(pruneAt: latestPointTime, wallNow: .now)
            }
            flushTimer = timer
            timer.resume()
        }

        private func cancelFlushTimerLocked() {
            flushTimer?.cancel()
            flushTimer = nil
        }

        private func exec(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
                throw currentFailure
            }
        }

        private var currentFailure: Failure {
            Failure(message: String(cString: sqlite3_errmsg(handle)))
        }

        private static func prepare(_ handle: OpaquePointer, sql: String) throws -> OpaquePointer {
            var pointer: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else {
                throw Failure(message: String(cString: sqlite3_errmsg(handle)))
            }
            return pointer
        }
    }

    private let queue = DispatchQueue(label: "FleetMonitor.History", qos: .utility)
    private let storage: Storage

    public init(url: URL,
                flushInterval: TimeInterval = defaultFlushInterval,
                maxPending: Int = defaultMaxPending) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        self.storage = try Storage(url: url, flushInterval: flushInterval, maxPending: maxPending, queue: queue)
    }

    public func append(_ point: Point, for id: String) async throws {
        try await runOnQueue { storage in
            try storage.appendLocked(point, for: id, wallNow: .now)
        }
    }

    public func load(_ id: String, now: Date) async throws -> [Point] {
        try await runOnQueue { storage in
            try storage.loadLocked(id, now: now)
        }
    }

    public func flush(now: Date = .now) async throws {
        try await runOnQueue { storage in
            try storage.flushLocked(pruneAt: now, wallNow: .now)
        }
    }

    /// Synchronous flush for lifecycle hooks (willSleep / applicationWillTerminate).
    public func flushSync(now: Date = .now) throws {
        try queue.sync {
            try storage.flushLocked(pruneAt: now, wallNow: .now)
        }
    }

    /// Number of samples currently buffered in memory awaiting commit (useful for diagnostics/tests).
    public var pendingCount: Int {
        queue.sync { storage.pending.count }
    }

    private func runOnQueue<T: Sendable>(_ work: @escaping @Sendable (Storage) throws -> T) async throws -> T {
        let storage = self.storage
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work(storage))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
