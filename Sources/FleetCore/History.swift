import Foundation
import SQLite3

/// Only time, a stable node ID and the three plotted values leave memory.
public actor History {
    private struct Failure: Error { let message: String }

    private final class Database {
        let handle: OpaquePointer

        init(url: URL) throws {
            var pointer: OpaquePointer?
            let code = sqlite3_open(url.path, &pointer)
            guard code == SQLITE_OK, let pointer else {
                sqlite3_close(pointer)
                throw Failure(message: "Could not open history")
            }
            handle = pointer
        }

        deinit { sqlite3_close(handle) }
    }

    private let db: Database
    private var lastPrune: Date = .distantPast

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        db = try Database(url: url)
        let setup = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS history (
            device TEXT NOT NULL, time REAL NOT NULL, cpu REAL, gpu REAL, ram REAL,
            PRIMARY KEY(device, time)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS expiry ON history(time);
        """
        guard sqlite3_exec(db.handle, setup, nil, nil, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(db.handle)))
        }
    }

    public func append(_ point: Point, for id: String) throws {
        try prune(at: point.time)
        let sql = "INSERT OR REPLACE INTO history VALUES (?, ?, ?, ?, ?)"
        let statement = try prepare(sql, id: id)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 2, point.time.timeIntervalSince1970)
        sqlite3_bind_double(statement, 3, point.cpu)
        if let gpu = point.gpu { sqlite3_bind_double(statement, 4, gpu) }
        sqlite3_bind_double(statement, 5, point.ram)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
    }

    public func load(_ id: String, now: Date) throws -> [Point] {
        try prune(at: now)
        let statement = try prepare(
            "SELECT time,cpu,gpu,ram FROM history WHERE device=? AND time BETWEEN ? AND ? ORDER BY time",
            id: id
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970 - Trend.retention)
        sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
        var points = [Point]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let time = Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
                let gpu = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 2)
                points.append(Point(time: time, cpu: sqlite3_column_double(statement, 1),
                                    gpu: gpu, ram: sqlite3_column_double(statement, 3)))
            case SQLITE_DONE: return points
            default: throw failure
            }
        }
    }

    private func prune(at time: Date) throws {
        guard time.timeIntervalSince(lastPrune) >= 300 else { return }
        let statement = try prepare("DELETE FROM history WHERE time < ?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, time.timeIntervalSince1970 - Trend.retention)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        lastPrune = time
    }

    private func prepare(_ sql: String, id: String? = nil) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db.handle, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else {
            throw failure
        }
        if let id {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(pointer, 1, id, -1, transient)
        }
        return pointer
    }

    private var failure: Failure { Failure(message: String(cString: sqlite3_errmsg(db.handle))) }
}
