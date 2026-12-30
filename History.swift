import Foundation
import CryptoKit

// Salted local identity: no executable paths or process IDs leave the sampler.
struct HistoryApp: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    private static let salt: String = {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "historyIdentitySalt"), !saved.isEmpty { return saved }
        let new = UUID().uuidString
        defaults.set(new, forKey: "historyIdentitySalt")
        return new
    }()

    init(_ app: AppUsage) {
        let path = URL(fileURLWithPath: app.path).standardizedFileURL.path
        id = Data(SHA256.hash(data: Data((Self.salt + path).utf8))).base64EncodedString()
        name = String(app.name.prefix(120))
    }

    init(id: String, name: String) {
        self.id = id
        self.name = String(name.prefix(120))
    }

    static let system = Self(id: "@system", name: "整机历史")

    static func loadTracked() -> [Self] {
        guard let bytes = UserDefaults.standard.data(forKey: "historyTrackedApps"),
              let decoded = try? JSONDecoder().decode([Self].self, from: bytes) else { return [] }
        var seen = Set<String>()
        return Array(decoded.filter { !$0.id.isEmpty && $0.id != Self.system.id && seen.insert($0.id).inserted }.prefix(10))
    }
}

struct HistoryStats: Codable {
    private(set) var sum: Double = 0
    private(set) var peak: Double?
    private(set) var count = 0
    var average: Double? { count == 0 ? nil : sum / Double(count) }
    mutating func merge(_ other: Self) {
        guard other.count > 0, (sum + other.sum).isFinite else { return }
        count += other.count
        sum += other.sum
        if let value = other.peak { peak = max(peak ?? value, value) }
    }
    mutating func add(_ value: Double?) {
        guard let value, value.isFinite, value >= 0 else { return }
        let next = sum + value
        guard next.isFinite else { return }
        sum = next
        peak = max(peak ?? value, value)
        count += 1
    }
}

struct HistoryAggregate: Codable {
    var cpu = HistoryStats()
    var memory = HistoryStats() // application physical footprint bytes; system memory uses %
    var pressure = HistoryStats() // retained peak and count only; not a numeric utilization rate
    private(set) var pressureCounts: [String: Int]? // categories, not a pressure average
    var partial: Bool? // candidate trimming or attribution coverage limited
    mutating func addPressure(_ level: Double?) {
        guard let level, [1.0, 2.0, 4.0].contains(level) else { return }
        pressure.add(level)
        var counts = pressureCounts ?? [:]
        counts[String(Int(level)), default: 0] += 1
        pressureCounts = counts
    }
    var up = HistoryStats()
    var down = HistoryStats()
    private(set) var sent: Double?
    private(set) var received: Double?
    mutating func addTraffic(upRate: Double, downRate: Double, sent: UInt64, received: UInt64) {
        up.add(upRate)
        down.add(downRate)
        self.sent = (self.sent ?? 0) + Double(sent)
        self.received = (self.received ?? 0) + Double(received)
    }
    mutating func merge(_ other: Self) {
        cpu.merge(other.cpu); memory.merge(other.memory); pressure.merge(other.pressure)
        if let counts = other.pressureCounts {
            var combined = pressureCounts ?? [:]
            for (key, count) in counts { combined[key, default: 0] += count }
            pressureCounts = combined
        }
        partial = partial == true || other.partial == true
        up.merge(other.up); down.merge(other.down)
        if let value = other.sent { sent = (sent ?? 0) + value }
        if let value = other.received { received = (received ?? 0) + value }
    }
    var observed: Bool { cpu.count + memory.count + pressure.count + up.count + down.count > 0 }
}

struct HistoryAppRow: Codable {
    let app: HistoryApp
    var values = HistoryAggregate()
}

struct HistoryMinute: Codable {
    var batchID = UUID()
    let minute: Int64 // UTC unix minute
    var system: HistoryAggregate?
    let apps: [HistoryAppRow]
    let trackedIDs: Set<String>
}

struct HistoryPoint: Identifiable {
    let minute: Int64
    let values: HistoryAggregate
    var id: Int64 { minute }
}

// All state belongs to the serial sampling queue. Keep a finite number of
// candidates, protecting the top-five peaks seen for every metric and tracked
// apps before discarding other candidates. Never substitute absent rows with zero.
struct HistoryAccumulator {
    static let topN = 5
    static let candidateLimit = 256
    static let rowLimit = 30
    private var minute: Int64?
    private var rows: [String: HistoryAppRow] = [:]
    private var system = HistoryAggregate()
    private var trimmed = false
    private var minuteTracked: Set<String> = []
    var tracked: Set<String> = []

    mutating func advance(at date: Date) -> HistoryMinute? {
        let next = Int64(floor(date.timeIntervalSince1970 / 60))
        guard let minute else { self.minute = next; minuteTracked = tracked; return nil }
        guard next != minute else { return nil }
        let result = flush()
        self.minute = next; minuteTracked = tracked
        return result
    }

    mutating func recordSystem(cpu: Double? = nil, memory: Double? = nil, pressure: Double? = nil,
                               rate: Rate? = nil) {
        system.cpu.add(cpu)
        system.memory.add(memory)
        system.addPressure(pressure)
        system.up.add(rate?.up)
        system.down.add(rate?.down)
    }

    mutating func recordApps(_ apps: [AppUsage]) {
        for app in apps {
            let identity = HistoryApp(app)
            var row = rows[identity.id] ?? HistoryAppRow(app: identity)
            row.values.cpu.add(app.cpuPercent)
            row.values.memory.add(Double(app.bytes))
            rows[identity.id] = row
        }
        trimCandidates()
    }

    mutating func recordTraffic(_ traffic: [AppTraffic]) {
        for observed in traffic {
            guard let app = observed.app else { continue } // standalone PID/service is not a stable identity
            let identity = HistoryApp(app)
            var row = rows[identity.id] ?? HistoryAppRow(app: identity)
            row.values.addTraffic(upRate: observed.rate.up, downRate: observed.rate.down,
                                  sent: observed.sent, received: observed.received)
            rows[identity.id] = row
        }
        trimCandidates()
    }

    static func topIDs(_ rows: [String: HistoryAppRow]) -> Set<String> {
        var result = Set<String>()
        let metrics: [KeyPath<HistoryAggregate, HistoryStats>] = [\.cpu, \.memory, \.up, \.down]
        for metric in metrics {
            let observed = rows.values.filter { $0.values[keyPath: metric].peak != nil }
            let ranked = observed.sorted {
                let left = $0.values[keyPath: metric].peak ?? 0, right = $1.values[keyPath: metric].peak ?? 0
                return left == right ? $0.app.id < $1.app.id : left > right
            }
            result.formUnion(ranked.prefix(Self.topN).map { $0.app.id })
        }
        return result
    }

    private mutating func trimCandidates() {
        guard rows.count > Self.candidateLimit else { return }
        trimmed = true
        let protected = Self.topIDs(rows).union(minuteTracked)
        // Stable deterministic fill; protected per-metric leaders never evicted.
        let spare = rows.keys.filter { !protected.contains($0) }.sorted()
        let keep = protected.union(spare.prefix(max(0, Self.candidateLimit - protected.count)))
        rows = rows.filter { keep.contains($0.key) }
    }

    mutating func flush() -> HistoryMinute? {
        guard let date = minute else { return nil }
        let selected = Self.select(rows, tracked: minuteTracked).map { row -> HistoryAppRow in
            var updated = row
            updated.values.partial = updated.values.partial == true || trimmed
            return updated
        }
        let result = HistoryMinute(minute: date, system: system.observed ? system : nil,
                                   apps: selected, trackedIDs: minuteTracked)
        minute = nil; rows.removeAll(keepingCapacity: true); system = HistoryAggregate(); trimmed = false
        return result.system != nil || !result.apps.isEmpty ? result : nil
    }

    static func select(_ rows: [String: HistoryAppRow], tracked: Set<String>) -> [HistoryAppRow] {
        let selected = topIDs(rows).union(tracked)
        let ordered = selected.compactMap { rows[$0] }.filter { $0.values.observed }.sorted {
            let lhs = tracked.contains($0.app.id), rhs = tracked.contains($1.app.id)
            return lhs == rhs ? $0.app.id < $1.app.id : lhs
        }
        return Array(ordered.prefix(rowLimit))
    }

    mutating func discard() {
        minute = nil; rows.removeAll(keepingCapacity: true); system = HistoryAggregate(); trimmed = false
    }
}
