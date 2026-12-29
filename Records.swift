import Foundation

struct TrafficTotal: Identifiable {
    let id: String
    let name: String
    var sent: UInt64 = 0
    var received: UInt64 = 0
}

struct TrafficLedger {
    private(set) var entries: [String: TrafficTotal] = [:]
    var skipPartial = false
    init(skipPartial: Bool = false) { self.skipPartial = skipPartial }

    mutating func add(_ rows: [AppTraffic]) {
        if skipPartial { skipPartial = false; return }
        for row in rows {
            let key = row.app?.path ?? "service:" + row.name
            let overflow = entries.count >= 256 && entries[key] == nil
            let id = overflow ? "overflow" : key
            var entry = entries[id] ?? TrafficTotal(id: id, name: overflow ? "其他（超过 256 项）" : row.name)
            entry.sent += row.sent
            entry.received += row.received
            entries[id] = entry
        }
    }

    var ranked: [TrafficTotal] {
        entries.values.sorted {
            let a = $0.sent + $0.received, b = $1.sent + $1.received
            return a == b ? $0.id < $1.id : a > b
        }
    }
}

struct LoadEvent: Identifiable {
    let id = UUID()
    let date: Date
    let title: String
    let apps: [String]
}

struct LoadRecorder {
    private var last: TimeInterval?
    private var cpuStart: TimeInterval?
    private var pressureStart: TimeInterval?
    private var primed = false
    private var cpuReported = false
    private var memoryReported = false
    private(set) var events: [LoadEvent] = []

    mutating func reset() {
        last = nil
        cpuStart = nil
        pressureStart = nil
        cpuReported = false
        memoryReported = false
        primed = false
    }

    // Take one baseline and one confirmation per sustained CPU episode. A
    // concurrent pressure event can use the same scan, including its footprints.
    mutating func sample(cpu: Double?, pressure: Pressure, at time: TimeInterval,
                         read: () -> [AppUsage]) -> Bool {
        if let last, time <= last || time - last > 7 { reset() }
        last = time
        if (cpu ?? 0) >= 85 {
            if cpuStart == nil { cpuStart = time }
        } else {
            cpuStart = nil
            cpuReported = false
            primed = false
        }
        if pressure == .warning || pressure == .critical {
            if pressureStart == nil { pressureStart = time }
        } else {
            pressureStart = nil
            memoryReported = false
        }
        let elapsed = time - (cpuStart ?? time)
        let baseline = !cpuReported && !primed && elapsed >= 4
        let cpuHit = !cpuReported && primed && elapsed >= 10
        let memoryHit = !memoryReported && time - (pressureStart ?? time) >= 10
        guard baseline || cpuHit || memoryHit else { return false }
        let rows = read()
        if baseline { primed = true }
        let date = Date(timeIntervalSinceReferenceDate: time)
        if cpuHit {
            cpuReported = true
            let top = AppUsageSampler.rankedApps(rows, cpuRanking: true).filter { ($0.cpuPercent ?? 0) > 0 }.prefix(3)
            let apps = top.map { $0.name + String(format: "  %.1f%%", $0.cpuPercent ?? 0) }
            events.insert(LoadEvent(date: date, title: String(format: "CPU  %.1f%%", cpu ?? 0), apps: apps), at: 0)
        }
        if memoryHit {
            memoryReported = true
            let apps = rows.prefix(3).map { $0.name + "  " + ByteCountFormatter.string(fromByteCount: Int64($0.bytes), countStyle: .memory) }
            events.insert(LoadEvent(date: date, title: "内存压力" + pressure.name, apps: apps), at: 0)
        }
        if events.count > 20 { events.removeLast(events.count - 20) }
        return cpuHit || memoryHit
    }
}
