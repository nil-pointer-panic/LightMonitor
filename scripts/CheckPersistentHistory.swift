import Foundation
import AppKit

extension MonitorChecks {
    static func checkPersistentHistory() throws {
        let now = Int64(floor(Date().timeIntervalSince1970 / 60))
        let date = Date(timeIntervalSince1970: Double(now * 60))
        let apps = (0..<40).map { AppUsage(path: "/synthetic/private/App\($0).app", bytes: UInt64($0 + 1) * 100, cpuPercent: Double($0)) }
        let first = HistoryApp(apps[0]); let tracked = HistoryApp(apps[1])
        precondition(first == HistoryApp(apps[0]) && first.id != tracked.id && !first.id.contains("synthetic"))
        var acc = HistoryAccumulator()
        acc.tracked = [first.id, tracked.id]
        precondition(acc.advance(at: date) == nil)
        acc.recordApps(apps)
        acc.recordSystem(cpu: 20, memory: 55, pressure: 2, rate: Rate(down: 10, up: 20))
        let rows = [AppTraffic(id: apps[0].id, name: apps[0].name, app: apps[0], rate: Rate(down: 3, up: 5), sent: 10, received: 6)]
        acc.recordTraffic(rows)
        let bucket = acc.flush()!
        precondition(bucket.apps.count <= 30 && bucket.apps.contains { $0.app.id == first.id })
        precondition(bucket.apps.contains { $0.app.id == HistoryApp(apps[39]).id })
        precondition(bucket.system?.pressureCounts?["2"] == 1)
        precondition(bucket.apps.first { $0.app.id == first.id }?.values.sent == 10)
        precondition(bucket.apps.first { $0.app.id == tracked.id }?.values.sent == nil)
        var crowded = HistoryAccumulator()
        crowded.tracked = [first.id]
        _ = crowded.advance(at: date)
        crowded.recordApps((0..<500).map { AppUsage(path: "/fixture/B\($0).app", bytes: UInt64($0), cpuPercent: Double($0 % 100)) })
        crowded.recordApps([apps[0]])
        let limited = crowded.flush()!
        precondition(limited.apps.count <= HistoryAccumulator.rowLimit && limited.apps.allSatisfy { $0.values.partial == true })
        precondition(limited.apps.contains { $0.app.id == first.id })
        var recorder = LoadRecorder()
        func tick(_ time: Double, _ cpu: Double?, _ pressure: Pressure = .normal) {
            _ = recorder.sample(cpu: cpu, pressure: pressure, at: time) { [apps[39]] }
            _ = recorder.drainChanges()
        }
        tick(1, 90); tick(6, 90); tick(11, 90); tick(16, 99); tick(21, .nan)
        precondition(recorder.events.first?.interrupted == true && recorder.events.first?.duration == 15)
        // An ongoing CPU event is retained through > 20 independent pressure events.
        var t = 26.0
        tick(t, 90); t += 5; tick(t, 90); t += 5; tick(t, 90)
        let active = recorder.events.first!.id
        for _ in 0..<25 {
            for _ in 0..<3 { t += 5; tick(t, 90, .critical) }
            t += 5; tick(t, 90)
        }
        precondition(recorder.events.count == 20 && recorder.events.contains { $0.id == active && $0.ended == nil })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("history.sqlite")
        do {
            let db = try HistoryDatabase(file: file)
            try db.save(bucket, now: now)
            try db.save(bucket, now: now) // duplicate batch must not double-count
            let original = try db.points(appID: first.id, now: now, minutes: 60)
            precondition(original.count == 1 && original[0].values.sent == 10 && original[0].values.cpu.count == 1)
            try db.save(HistoryMinute(minute: now - HistoryDatabase.retentionMinutes, system: bucket.system,
                                      apps: bucket.apps, trackedIDs: bucket.trackedIDs), now: now)
            let partial = HistoryMinute(minute: now, system: bucket.system, apps: bucket.apps, trackedIDs: bucket.trackedIDs)
            try db.save(partial, now: now)
            let merged = try db.points(appID: first.id, now: now, minutes: 10080)
            precondition(merged.count == 1 && merged[0].values.sent == 20 && merged[0].values.cpu.count == 2)
            let systemPoints = try db.points(appID: HistoryApp.system.id, now: now, minutes: 60)
            precondition(systemPoints.count == 1 && systemPoints[0].values.pressureCounts?["2"] == 2 && systemPoints[0].values.sent == nil)
            try db.verify()
            let event = LoadEvent(kind: "cpu", started: date, date: date, lastObserved: date, peak: 90, apps: ["Synthetic"])
            try db.saveEvents([event], now: now)
            let events = try db.events(now: now)
            precondition(events.count == 1 && events[0].ended == nil)
        }
        do {
            let db = try HistoryDatabase(file: file)
            let events = try db.events(now: now)
            precondition(events.count == 1 && events[0].interrupted && events[0].duration == 0)
            let points = try db.points(appID: first.id, now: now, minutes: 60)
            precondition(points.count == 1 && points[0].values.sent == 20)
            try db.clear(events: true)
            let emptyEvents = try db.events(now: now)
            precondition(emptyEvents.isEmpty)
            let remaining = try db.points(appID: first.id, now: now, minutes: 60)
            precondition(!remaining.isEmpty)
            try db.clear(events: false)
            let oldMinute = now - HistoryDatabase.retentionMinutes + 1
            let old = HistoryMinute(minute: oldMinute, system: bucket.system, apps: bucket.apps, trackedIDs: bucket.trackedIDs)
            try db.save(old, now: now)
            let present = try db.points(appID: first.id, now: now, minutes: 10080)
            precondition(present.count == 1 && present[0].minute == oldMinute)
            _ = try db.apps(now: now + 61) // real TTL pruning, not only range masking
            let expired = try db.points(appID: first.id, now: now, minutes: 10080)
            precondition(expired.isEmpty)
            let emptyApps = try db.apps(now: now)
            precondition(emptyApps.isEmpty)
        }
        // Small SQLite page cap exercises SQLITE_FULL without filling the real disk.
        let small = directory.appendingPathComponent("small.sqlite")
        let capped = try HistoryDatabase(file: small, maxPageBytes: 256 * 1024)
        let count = 400
        for i in 0..<count {
            let minute = now - Int64(count - i - 1)
            try capped.save(HistoryMinute(minute: minute, system: bucket.system, apps: bucket.apps, trackedIDs: bucket.trackedIDs), now: now)
        }
        let bounded = try capped.points(appID: first.id, now: now, minutes: 10080)
        precondition(!bounded.isEmpty && bounded.count < count && bounded.last?.minute == now)
        try capped.verify()
        print("Minute history deduplication, partial merge, missing traffic, retention, interruption on restart and independent clear passed.")
    }
}
