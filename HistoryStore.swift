import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private enum HistoryFailure: Error {
    case sqlite(Int32), unavailable, incompatible, capacity
}

// The connection is confined to HistoryStore's utility queue (or a synchronous
// isolated test). No SQL or filesystem operation runs on the sampling/main queue.
final class HistoryDatabase {
    static let targetBytes: Int64 = 50 * 1024 * 1024
    static let retentionMinutes: Int64 = 7 * 24 * 60
    private let file: URL
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var lastPruned: Int64?

    init(file: URL, maxPageBytes: Int64 = 40 * 1024 * 1024) throws {
        self.file = file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let rc = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK else { if let db { sqlite3_close(db) }; db = nil; throw HistoryFailure.sqlite(rc) }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            sqlite3_busy_timeout(db, 500)
            let version = try scalar("PRAGMA user_version")
            guard version == 0 || version == 1 else { throw HistoryFailure.incompatible }
            // Small transactions and rollback journal: no unbounded retained WAL.
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA synchronous=NORMAL")
            if version == 0 {
                try execute("PRAGMA auto_vacuum=INCREMENTAL")
                try transaction {
                    try execute("""
                        CREATE TABLE IF NOT EXISTS app_minute (
                          minute INTEGER NOT NULL, app_id TEXT NOT NULL, display_name TEXT NOT NULL, payload BLOB NOT NULL,
                          PRIMARY KEY (minute, app_id)
                        ) WITHOUT ROWID
                        """)
                    try execute("CREATE INDEX IF NOT EXISTS app_time ON app_minute(app_id, minute)")
                    try execute("CREATE TABLE IF NOT EXISTS system_minute(minute INTEGER PRIMARY KEY, payload BLOB NOT NULL)")
                    try execute("CREATE TABLE IF NOT EXISTS anomaly(id TEXT PRIMARY KEY, confirmed REAL NOT NULL, payload BLOB NOT NULL)")
                    try execute("CREATE INDEX IF NOT EXISTS anomaly_time ON anomaly(confirmed)")
                    try execute("CREATE TABLE IF NOT EXISTS history_batch(id TEXT PRIMARY KEY,minute INTEGER NOT NULL)")
                    try execute("PRAGMA user_version=1")
                }
            }
            if version == 1 {
                try execute("CREATE TABLE IF NOT EXISTS history_batch(id TEXT PRIMARY KEY,minute INTEGER NOT NULL)")
            }
            let pageSize = max(1, try scalar("PRAGMA page_size"))
            // Leave room for transaction journal and small metadata. Actual file
            // + sidecars are also checked; this is a target, not a hard FS quota.
            try execute("PRAGMA max_page_count=\(maxPageBytes / pageSize)")
            // Existing unfinished events are from a previous process. Never
            // infer a recovery or extend their duration beyond the last observation.
            try closeUnfinished()
            try prune(now: Int64(floor(Date().timeIntervalSince1970 / 60)))
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
    }
    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw HistoryFailure.sqlite(rc) }
    }
    private func statement<T>(_ sql: String, _ work: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { if let stmt { sqlite3_finalize(stmt) }; throw HistoryFailure.sqlite(rc) }
        defer { sqlite3_finalize(stmt) }
        return try work(stmt)
    }
    private func check(_ rc: Int32) throws {
        guard rc == SQLITE_OK else { throw HistoryFailure.sqlite(rc) }
    }
    private func done(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else { throw HistoryFailure.sqlite(rc) }
    }
    private func bind(_ text: String, at index: Int32, to stmt: OpaquePointer) throws {
        try check(sqlite3_bind_text(stmt, index, text, -1, sqliteTransient))
    }
    private func bind<T: Encodable>(_ value: T, blob index: Int32, to stmt: OpaquePointer) throws {
        let data = try encoder.encode(value)
        guard data.count < 64 * 1024 else { throw HistoryFailure.capacity }
        let rc = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(data.count), sqliteTransient) }
        try check(rc)
    }
    private func decode<T: Decodable>(_ type: T.Type, column: Int32, stmt: OpaquePointer) throws -> T {
        guard let bytes = sqlite3_column_blob(stmt, column) else { throw HistoryFailure.incompatible }
        return try decoder.decode(type, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column))))
    }
    private func scalar(_ sql: String) throws -> Int64 {
        try statement(sql) { stmt in
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { throw HistoryFailure.sqlite(rc) }
            return sqlite3_column_int64(stmt, 0)
        }
    }
    private func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try work(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }

    func diskBytes() -> Int64 {
        ["", "-journal", "-wal", "-shm"].reduce(0) { sum, suffix in
            let attrs = try? FileManager.default.attributesOfItem(atPath: file.path + suffix)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }
    private func prune(now: Int64, aggressive: Bool = false) throws {
        let cutoff = now - Self.retentionMinutes + 1
        try transaction {
            try execute("DELETE FROM app_minute WHERE minute < \(cutoff)")
            try execute("DELETE FROM history_batch WHERE minute < \(cutoff)")
            try execute("DELETE FROM system_minute WHERE minute < \(cutoff)")
            try execute("DELETE FROM anomaly WHERE confirmed < \(cutoff * 60)")
            try execute("DELETE FROM anomaly WHERE id IN (SELECT id FROM anomaly ORDER BY confirmed DESC, id LIMIT -1 OFFSET 1000)")
            if aggressive {
                // Never delete the whole history to recover from pressure. Remove
                // the oldest minute groups; release unused free pages in batches.
                // Following a clock change, out-of-range future rows are not
                // visible. Under space pressure reclaim those before valid rows.
                let future = try scalar("SELECT (SELECT COUNT(*) FROM app_minute WHERE minute > \(now)) + (SELECT COUNT(*) FROM system_minute WHERE minute > \(now)) + (SELECT COUNT(*) FROM history_batch WHERE minute > \(now)) + (SELECT COUNT(*) FROM anomaly WHERE confirmed >= \((now + 1) * 60))")
                let hadApps = try scalar("SELECT COUNT(*) FROM app_minute") > 0
                if future > 0 {
                    try execute("DELETE FROM app_minute WHERE minute > \(now)")
                    try execute("DELETE FROM history_batch WHERE minute > \(now)")
                    try execute("DELETE FROM system_minute WHERE minute > \(now)")
                    try execute("DELETE FROM anomaly WHERE confirmed >= \((now + 1) * 60)")
                } else {
                    try execute("DELETE FROM app_minute WHERE minute IN (SELECT DISTINCT minute FROM app_minute ORDER BY minute LIMIT 240)")
                }
                // Prefer retaining system aggregates under app-history pressure.
                if future == 0 && !hadApps {
                    try execute("DELETE FROM system_minute WHERE minute IN (SELECT minute FROM system_minute ORDER BY minute LIMIT 240)")
                }
            }
        }
        try execute("PRAGMA incremental_vacuum(128)")
        lastPruned = now
    }
    private func prepareWrite(now: Int64, _ work: () throws -> Void) throws {
        if lastPruned == nil || now - lastPruned! >= 60 || now < lastPruned! { try prune(now: now) }
        if diskBytes() > Self.targetBytes - 2 * 1024 * 1024 {
            try prune(now: now, aggressive: true)
            guard diskBytes() <= Self.targetBytes else { throw HistoryFailure.capacity }
        }
        do { try transaction(work) }
        catch HistoryFailure.sqlite(let code) where code == SQLITE_FULL {
            try prune(now: now, aggressive: true)
            try transaction(work)
        }
        // A committed batch must not be presented as an uncommitted transaction.
        // Space maintenance runs before the next write.
    }

    func save(_ bucket: HistoryMinute, now: Int64) throws {
        guard bucket.minute >= now - Self.retentionMinutes + 1, bucket.minute <= now else { return }
        try prepareWrite(now: now) {
            var duplicate = false
            try statement("INSERT OR IGNORE INTO history_batch VALUES(?,?)") { stmt in
                try bind(bucket.batchID.uuidString, at: 1, to: stmt)
                try check(sqlite3_bind_int64(stmt, 2, bucket.minute))
                try done(stmt)
                duplicate = sqlite3_changes(db) == 0
            }
            guard !duplicate else { return }
            // Merge partial minute observations across quit/reopen rather than
            // overwrite genuine earlier samples. Re-rank and bound the union.
            var merged: [String: HistoryAppRow] = [:]
            try statement("SELECT app_id,display_name,payload FROM app_minute WHERE minute=?") { stmt in
                try check(sqlite3_bind_int64(stmt, 1, bucket.minute))
                var rc = sqlite3_step(stmt)
                while rc == SQLITE_ROW {
                    if let id = sqlite3_column_text(stmt, 0), let name = sqlite3_column_text(stmt, 1) {
                        let app = HistoryApp(id: String(cString: id), name: String(cString: name))
                        merged[app.id] = HistoryAppRow(app: app, values: try decode(HistoryAggregate.self, column: 2, stmt: stmt))
                    }
                    rc = sqlite3_step(stmt)
                }
                guard rc == SQLITE_DONE else { throw HistoryFailure.sqlite(rc) }
            }
            for row in bucket.apps {
                var previous = merged[row.app.id] ?? HistoryAppRow(app: row.app)
                previous.values.merge(row.values)
                merged[row.app.id] = previous
            }
            try execute("DELETE FROM app_minute WHERE minute=\(bucket.minute)")
            try statement("INSERT INTO app_minute VALUES(?,?,?,?)") { stmt in
                for row in HistoryAccumulator.select(merged, tracked: bucket.trackedIDs) {
                    try check(sqlite3_bind_int64(stmt, 1, bucket.minute))
                    try bind(row.app.id, at: 2, to: stmt)
                    try bind(row.app.name, at: 3, to: stmt)
                    try bind(row.values, blob: 4, to: stmt)
                    try done(stmt)
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_clear_bindings(stmt))
                }
            }
            if var value = bucket.system {
                if var old = try statement("SELECT payload FROM system_minute WHERE minute=?", { stmt -> HistoryAggregate? in
                    try check(sqlite3_bind_int64(stmt, 1, bucket.minute))
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { return nil }
                    guard rc == SQLITE_ROW else { throw HistoryFailure.sqlite(rc) }
                    return try decode(HistoryAggregate.self, column: 0, stmt: stmt)
                }) { old.merge(value); value = old }
                try statement("INSERT OR REPLACE INTO system_minute VALUES(?,?)") { stmt in
                    try check(sqlite3_bind_int64(stmt, 1, bucket.minute))
                    try bind(value, blob: 2, to: stmt)
                    try done(stmt)
                }
            }
        }
    }

    func saveEvents(_ events: [LoadEvent], now: Int64) throws {
        guard !events.isEmpty else { return }
        try prepareWrite(now: now) {
            try statement("INSERT OR REPLACE INTO anomaly VALUES(?,?,?)") { stmt in
                for event in events {
                    let seconds = event.date.timeIntervalSince1970
                    guard seconds >= Double((now - Self.retentionMinutes + 1) * 60), seconds < Double((now + 1) * 60) else { continue }
                    try bind(event.id.uuidString, at: 1, to: stmt)
                    try check(sqlite3_bind_double(stmt, 2, seconds))
                    try bind(event, blob: 3, to: stmt)
                    try done(stmt)
                    try check(sqlite3_reset(stmt))
                    try check(sqlite3_clear_bindings(stmt))
                }
            }
            try execute("DELETE FROM anomaly WHERE id IN (SELECT id FROM anomaly ORDER BY confirmed DESC, id LIMIT -1 OFFSET 1000)")
        }
    }
    private func closeUnfinished() throws {
        var unfinished: [LoadEvent] = []
        try statement("SELECT payload FROM anomaly ORDER BY confirmed DESC LIMIT 1000") { stmt in
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                var event = try decode(LoadEvent.self, column: 0, stmt: stmt)
                if event.ended == nil {
                    event.ended = event.lastObserved ?? event.date
                    event.interrupted = true
                    unfinished.append(event)
                }
                rc = sqlite3_step(stmt)
            }
            guard rc == SQLITE_DONE else { throw HistoryFailure.sqlite(rc) }
        }
        if !unfinished.isEmpty { try saveEvents(unfinished, now: Int64(floor(Date().timeIntervalSince1970 / 60))) }
    }
    private func pruneForRead(_ now: Int64) throws {
        if lastPruned == nil || now - lastPruned! >= 60 || now < lastPruned! { try prune(now: now) }
    }
    func verify() throws {
        _ = try scalar("SELECT COUNT(*) FROM anomaly")
        guard diskBytes() <= Self.targetBytes else { throw HistoryFailure.capacity }
        try transaction {
            let id = UUID().uuidString
            try statement("INSERT INTO history_batch VALUES(?,?)") { stmt in
                try bind(id, at: 1, to: stmt)
                try check(sqlite3_bind_int64(stmt, 2, Int64.min))
                try done(stmt)
            }
            try statement("DELETE FROM history_batch WHERE id=?") { stmt in
                try bind(id, at: 1, to: stmt)
                try done(stmt)
            }
        }
    }
    func events(now: Int64) throws -> [LoadEvent] {
        try pruneForRead(now)
        return try statement("SELECT payload FROM anomaly WHERE confirmed >= ? AND confirmed < ? ORDER BY confirmed DESC, id LIMIT 1000") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, (now - Self.retentionMinutes + 1) * 60))
            try check(sqlite3_bind_int64(stmt, 2, (now + 1) * 60))
            var result: [LoadEvent] = []
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW { result.append(try decode(LoadEvent.self, column: 0, stmt: stmt)); rc = sqlite3_step(stmt) }
            guard rc == SQLITE_DONE else { throw HistoryFailure.sqlite(rc) }
            return result
        }
    }
    func apps(now: Int64) throws -> [HistoryApp] {
        try pruneForRead(now)
        return try statement("""
            SELECT app_id, display_name FROM app_minute WHERE minute BETWEEN ? AND ?
            GROUP BY app_id ORDER BY MAX(minute) DESC, app_id LIMIT 200
            """) { stmt in
            try check(sqlite3_bind_int64(stmt, 1, now - Self.retentionMinutes + 1))
            try check(sqlite3_bind_int64(stmt, 2, now))
            var result: [HistoryApp] = []
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                if let id = sqlite3_column_text(stmt, 0), let name = sqlite3_column_text(stmt, 1) {
                    result.append(HistoryApp(id: String(cString: id), name: String(cString: name)))
                }
                rc = sqlite3_step(stmt)
            }
            guard rc == SQLITE_DONE else { throw HistoryFailure.sqlite(rc) }
            return result
        }
    }
    func points(appID: String, now: Int64, minutes: Int) throws -> [HistoryPoint] {
        try pruneForRead(now)
        let system = appID == HistoryApp.system.id
        let sql = system ? "SELECT minute,payload FROM system_minute WHERE minute BETWEEN ? AND ? ORDER BY minute LIMIT 10080" :
            "SELECT minute,payload FROM app_minute WHERE app_id=? AND minute BETWEEN ? AND ? ORDER BY minute LIMIT 10080"
        return try statement(sql) { stmt in
            let offset: Int32 = system ? 0 : 1
            if !system { try bind(appID, at: 1, to: stmt) }
            try check(sqlite3_bind_int64(stmt, offset + 1, now - Int64(max(1, min(10080, minutes))) + 1))
            try check(sqlite3_bind_int64(stmt, offset + 2, now))
            var result: [HistoryPoint] = []
            var rc = sqlite3_step(stmt)
            while rc == SQLITE_ROW {
                result.append(HistoryPoint(minute: sqlite3_column_int64(stmt, 0),
                                           values: try decode(HistoryAggregate.self, column: 1, stmt: stmt)))
                rc = sqlite3_step(stmt)
            }
            guard rc == SQLITE_DONE else { throw HistoryFailure.sqlite(rc) }
            return result
        }
    }
    func clear(events: Bool) throws {
        try transaction {
            if events { try execute("DELETE FROM anomaly") }
            else { try execute("DELETE FROM app_minute"); try execute("DELETE FROM system_minute"); try execute("DELETE FROM history_batch") }
        }
        try execute("PRAGMA incremental_vacuum(128)")
    }
}

final class HistoryStore {
    private let queue = DispatchQueue(label: "local.lightmonitor.history", qos: .utility)
    private let file: URL
    private var db: HistoryDatabase?
    private var paused = false
    private let receiveError: (Bool) -> Void
    init(receiveError: @escaping (Bool) -> Void) {
        file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("local.lightmonitor.menu", isDirectory: true)
            .appendingPathComponent("history.sqlite")
        self.receiveError = receiveError
    }
    private var now: Int64 { Int64(floor(Date().timeIntervalSince1970 / 60)) }
    private func database(create: Bool) throws -> HistoryDatabase? {
        if let db { return db }
        guard create || FileManager.default.fileExists(atPath: file.path) else { return nil }
        let opened = try HistoryDatabase(file: file)
        db = opened
        return opened
    }
    private func report(_ error: Bool) {
        DispatchQueue.main.async { self.receiveError(error) }
    }
    private func write(_ action: @escaping (HistoryDatabase, Int64) throws -> Void) {
        queue.async {
            guard !self.paused else { return }
            do {
                if let db = try self.database(create: true) { try action(db, self.now) }
            } catch { self.paused = true; self.report(true) }
        }
    }
    func save(_ minute: HistoryMinute) { write { db, now in try db.save(minute, now: now) } }
    func saveEvents(_ events: [LoadEvent]) {
        guard !events.isEmpty else { return }
        write { db, now in try db.saveEvents(events, now: now) }
    }
    func finish() {
        let finished = DispatchSemaphore(value: 0)
        queue.async { finished.signal() }
        _ = finished.wait(timeout: .now() + .milliseconds(300))
    }
    func retry() {
        queue.async {
            do { try self.database(create: true)?.verify(); self.paused = false; self.report(false) }
            catch { self.paused = true; self.report(true) }
        }
    }
    func events(_ reply: @escaping ([LoadEvent]) -> Void) {
        queue.async {
            do {
                let rows = try self.database(create: false)?.events(now: self.now) ?? []
                DispatchQueue.main.async { reply(rows) }
            } catch { self.paused = true; self.report(true); DispatchQueue.main.async { reply([]) } }
        }
    }
    func apps(_ reply: @escaping ([HistoryApp]) -> Void) {
        queue.async {
            do {
                let rows = try self.database(create: false)?.apps(now: self.now) ?? []
                DispatchQueue.main.async { reply(rows) }
            } catch { self.paused = true; self.report(true); DispatchQueue.main.async { reply([]) } }
        }
    }
    func points(app: HistoryApp, minutes: Int, _ reply: @escaping ([HistoryPoint]) -> Void) {
        queue.async {
            do {
                let rows = try self.database(create: false)?.points(appID: app.id, now: self.now, minutes: minutes) ?? []
                DispatchQueue.main.async { reply(rows) }
            } catch { self.paused = true; self.report(true); DispatchQueue.main.async { reply([]) } }
        }
    }
    func clear(events: Bool, completion: @escaping (Bool) -> Void) {
        queue.async {
            do {
                try self.database(create: false)?.clear(events: events)
                self.paused = false
                self.report(false)
                DispatchQueue.main.async { completion(true) }
            } catch { self.paused = true; self.report(true); DispatchQueue.main.async { completion(false) } }
        }
    }
}
