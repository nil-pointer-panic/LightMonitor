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

struct LoadEvent: Identifiable, Codable {
    var id = UUID()
    let kind: String
    let started: Date
    let date: Date // first confirmed sustained load
    var ended: Date?
    var lastObserved: Date?
    var interrupted = false
    var peak: Double
    let apps: [String]
    var title: String {
        kind == "cpu" ? String(format: "CPU 峰值 %.1f%%", peak) :
            "内存压力" + (peak >= Double(Pressure.critical.rawValue) ? "紧张" : "偏高")
    }
    var duration: TimeInterval? { ended.map { max(0, $0.timeIntervalSince(started)) } }
}

struct LoadRecorder {
    private var last: TimeInterval?
    private var cpuStart: TimeInterval?
    private var pressureStart: TimeInterval?
    private var cpuPeak = 0.0
    private var pressurePeak = 0.0
    private var primed = false
    private var activeCPU: UUID?
    private var activeMemory: UUID?
    private var changes: [LoadEvent] = []
    private var lastCheckpointMinute: Int64?
    private(set) var events: [LoadEvent] = []

    mutating func reset() {
        if let last { close(activeCPU, at: last, interrupted: true); close(activeMemory, at: last, interrupted: true) }
        last = nil; cpuStart = nil; pressureStart = nil
        activeCPU = nil; activeMemory = nil; cpuPeak = 0; pressurePeak = 0; primed = false
    }

    mutating func drainChanges() -> [LoadEvent] {
        defer { changes.removeAll(keepingCapacity: true) }
        return changes
    }

    private mutating func close(_ id: UUID?, at time: TimeInterval, interrupted: Bool) {
        guard let id, let index = events.firstIndex(where: { $0.id == id }) else { return }
        events[index].ended = Date(timeIntervalSinceReferenceDate: time)
        events[index].interrupted = interrupted
        changes.append(events[index])
    }

    private mutating func update(_ id: UUID?, peak: Double, time: TimeInterval) {
        guard let id, let index = events.firstIndex(where: { $0.id == id }) else { return }
        events[index].peak = max(events[index].peak, peak)
        events[index].lastObserved = Date(timeIntervalSinceReferenceDate: time)
    }

    private mutating func checkpoint(at time: TimeInterval) {
        let minute = Int64(floor(time / 60))
        guard lastCheckpointMinute != minute else { return }
        lastCheckpointMinute = minute
        for id in [activeCPU, activeMemory].compactMap({ $0 }) {
            if let event = events.first(where: { $0.id == id }) { changes.append(event) }
        }
    }

    // Two observed snapshots provide a valid CPU baseline. An interrupted
    // observation is closed at its last known sample, never inferred as recovery.
    mutating func sample(cpu: Double?, pressure: Pressure, at time: TimeInterval,
                         read: () -> [AppUsage]) -> Bool {
        let before = changes.count
        if let last, time <= last || time - last > 8 { reset() }
        let previous = last
        last = time
        if let cpu, cpu.isFinite, (85...100).contains(cpu) {
            if cpuStart == nil { cpuStart = time; cpuPeak = cpu }
            cpuPeak = max(cpuPeak, cpu)
            update(activeCPU, peak: cpuPeak, time: time)
        } else {
            close(activeCPU, at: cpu == nil ? previous ?? time : time, interrupted: cpu == nil || !(cpu?.isFinite ?? false) || !(0...100).contains(cpu ?? -1))
            cpuStart = nil; activeCPU = nil; cpuPeak = 0; primed = false
        }
        if pressure == .warning || pressure == .critical {
            if pressureStart == nil { pressureStart = time; pressurePeak = Double(pressure.rawValue) }
            pressurePeak = max(pressurePeak, Double(pressure.rawValue))
            update(activeMemory, peak: pressurePeak, time: time)
        } else {
            close(activeMemory, at: pressure == .unknown ? previous ?? time : time, interrupted: pressure == .unknown)
            pressureStart = nil; activeMemory = nil; pressurePeak = 0
        }
        let elapsed = time - (cpuStart ?? time)
        let baseline = activeCPU == nil && !primed && elapsed >= 4
        let cpuHit = activeCPU == nil && primed && elapsed >= 10
        let memoryHit = activeMemory == nil && time - (pressureStart ?? time) >= 10
        guard baseline || cpuHit || memoryHit else { checkpoint(at: time); return changes.count != before }
        let rows = read()
        if baseline { primed = true }
        let date = Date(timeIntervalSinceReferenceDate: time)
        if cpuHit, let cpuStart {
            let top = AppUsageSampler.rankedApps(rows, cpuRanking: true).filter { ($0.cpuPercent ?? 0) > 0 }.prefix(3)
            let apps = top.map { String($0.name.prefix(120)) + String(format: "  %.1f%%", $0.cpuPercent ?? 0) }
            let event = LoadEvent(kind: "cpu", started: Date(timeIntervalSinceReferenceDate: cpuStart),
                                  date: date, lastObserved: date, peak: cpuPeak, apps: apps)
            activeCPU = event.id
            events.insert(event, at: 0); changes.append(event)
        }
        if memoryHit, let pressureStart {
            let apps = rows.prefix(3).map { String($0.name.prefix(120)) + "  " + ByteCountFormatter.string(fromByteCount: Int64(clamping: $0.bytes), countStyle: .memory) }
            let event = LoadEvent(kind: "pressure", started: Date(timeIntervalSinceReferenceDate: pressureStart),
                                  date: date, lastObserved: date, peak: pressurePeak, apps: apps)
            activeMemory = event.id
            events.insert(event, at: 0); changes.append(event)
        }
        while events.count > 20 {
            guard let index = events.lastIndex(where: { $0.id != activeCPU && $0.id != activeMemory }) else { break }
            events.remove(at: index)
        }
        checkpoint(at: time)
        return changes.count != before
    }
}
