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
            let emptyApps = try db.apps(now: now)
            precondition(emptyApps.isEmpty)
        }
        print("Minute history deduplication, partial merge, missing traffic, retention, interruption on restart and independent clear passed.")
    }
}
