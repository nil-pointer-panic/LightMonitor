import AppKit
import Darwin

func systemString(_ name: String) -> String {
    var length = 0
    guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 0 else { return "" }
    var bytes = [CChar](repeating: 0, count: length)
    guard sysctlbyname(name, &bytes, &length, nil, 0) == 0 else { return "" }
    return String(cString: bytes)
}

func pressureLevel() -> Int32? {
    var value: Int32 = 0
    var size = MemoryLayout.size(ofValue: value)
    guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0,
          [1, 2, 4].contains(value) else { return nil }
    return value
}

struct Hardware {
    let temperature: Double?
    let fans: [Double?]?
    let chip: String

    static func read() -> Hardware {
        let chip = systemString("machdep.cpu.brand_string")
        let keys: String
        if chip.hasPrefix("Apple M5") {
            keys = "Tp00 Tp04 Tp08 Tp0C Tp0G Tp0K Tp0O Tp0R Tp0U Tp0X Tp0a Tp0d Tp0g Tp0j Tp0m Tp0p Tp0u Tp0y"
        } else if chip.hasPrefix("Apple M4") {
            keys = "Te05 Te0S Te09 Te0H Tp01 Tp05 Tp09 Tp0D Tp0V Tp0Y Tp0b Tp0e"
        } else if chip.hasPrefix("Apple M3") {
            keys = "Te05 Te0L Te0P Te0S Tf04 Tf09 Tf0A Tf0B Tf0D Tf0E Tf44 Tf49 Tf4A Tf4B Tf4D Tf4E"
        } else if chip.hasPrefix("Apple M2") {
            keys = "Tp1h Tp1t Tp1p Tp1l Tp01 Tp05 Tp09 Tp0D Tp0X Tp0b Tp0f Tp0j"
        } else if chip.hasPrefix("Apple M1") {
            keys = "Tp09 Tp0T Tp01 Tp05 Tp0D Tp0H Tp0L Tp0P Tp0X Tp0b"
        } else {
            keys = "TC0D TC0E TC0F TC0P"
        }
        let hidTemperature = chip.hasPrefix("Apple M1") ? m1_cpu_temperature() : .nan
        let temperature: Double?
        if (1...125).contains(hidTemperature) {
            temperature = hidTemperature
        } else {
            let readings = keys.split(separator: " ").map { sensor_value(String($0)) }.filter { (1...125).contains($0) }
            temperature = readings.isEmpty ? nil : readings.reduce(0, +) / Double(readings.count)
        }
        let count = sensor_value("FNum")
        let fans: [Double?]? = (0...10).contains(count) ? (0..<Int(count)).map {
            let rpm = sensor_value("F\($0)Ac")
            return (0...20000).contains(rpm) ? rpm : nil
        } : nil
        return Hardware(temperature: temperature, fans: fans, chip: chip)
    }
}

struct Counters { let received: UInt64; let sent: UInt64 }
struct Rate { let down: Double; let up: Double }
struct NetworkSampler {
    var previous: [String: Counters] = [:]
    var time: TimeInterval?
    mutating func update(_ current: [String: Counters], at now: TimeInterval) -> Rate? {
        defer { previous = current; time = now }
        guard let time, (0.05...15).contains(now - time) else { return nil }
        var down = 0.0, up = 0.0, matched = false
        for (name, value) in current {
            guard let last = previous[name], value.received >= last.received, value.sent >= last.sent else { continue }
            matched = true
            down += Double(value.received - last.received)
            up += Double(value.sent - last.sent)
        }
        return matched ? Rate(down: down / (now - time), up: up / (now - time)) : nil
    }
    mutating func read() -> Rate? {
        var counters: [String: Counters] = [:]
        let ok = withUnsafeMutablePointer(to: &counters) { output in
            network_counters({ name, received, sent, context in
            guard let name, let context else { return }
            let key = String(cString: name)
            // Wi-Fi and Ethernet BSD devices. Skip loopback and VPN overlays.
            guard key.hasPrefix("en"), !key.dropFirst(2).isEmpty, key.dropFirst(2).allSatisfy(\.isNumber) else { return }
            context.assumingMemoryBound(to: [String: Counters].self).pointee[key] = Counters(received: received, sent: sent)
        }, output)
        }
        guard ok != 0 else { time = nil; return nil }
        return update(counters, at: ProcessInfo.processInfo.systemUptime)
    }
}

enum RankingScope: String {
    case topTen, all

    func visible<T>(_ ranked: [T]) -> ArraySlice<T> {
        switch self {
        case .topTen: return ranked.prefix(10)
        case .all: return ranked[...]
        }
    }
}

struct AppUsage: Identifiable {
    let path: String
    var bytes: UInt64
    var cpuPercent: Double?
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

struct CPURankingSnapshot {
    let apps: [AppUsage]
    let sampledAt: ContinuousClock.Instant

    func freshApps(at now: ContinuousClock.Instant = .now) -> [AppUsage]? {
        let age = sampledAt.duration(to: now)
        // A normal update is every ~4 seconds. Do not pass off older readings as live.
        return age >= .zero && age <= .seconds(5) ? apps : nil
    }
}

private struct ProcessSample {
    let parent: Int32
    let app: String?
    let usage: ProcessUsage
}

struct AppUsageSampler {
    private var previous: [Int32: ProcessSample] = [:]
    private var timestamp: UInt64?

    mutating func read(cpuRanking: Bool) -> [AppUsage] {
        var samples: [Int32: ProcessSample] = [:]
        let now = mach_absolute_time()
        withUnsafeMutablePointer(to: &samples) { output in
            process_samples({ pid, parent, path, usage, context in
                guard let context else { return }
                let executable = path.map { String(cString: $0) } ?? ""
                let root = executable.range(of: ".app/", options: .caseInsensitive).map {
                    String(executable[..<executable.index(before: $0.upperBound)])
                }
                context.assumingMemoryBound(to: [Int32: ProcessSample].self).pointee[pid] =
                    ProcessSample(parent: parent, app: root, usage: usage)
            }, output)
        }
        defer { previous = samples; timestamp = now }
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        var groups: [String: AppUsage] = [:]
        for (pid, process) in samples {
            let usage = process.usage
            guard usage.readable != 0 else { continue }
            var parent = pid, visited = Set<Int32>()
            while parent > 1, visited.insert(parent).inserted, let sample = samples[parent] {
                if let path = sample.app {
                    var group = groups[path] ?? AppUsage(path: path, bytes: 0)
                    group.bytes += usage.footprint
                    if let timestamp, now > timestamp {
                        let old = previous[pid]?.usage
                        var delta: UInt64?
                        if let old, old.readable != 0, old.start_ticks == usage.start_ticks,
                           usage.cpu_ticks >= old.cpu_ticks {
                            delta = usage.cpu_ticks - old.cpu_ticks
                        } else if usage.start_ticks >= timestamp {
                            delta = usage.cpu_ticks
                        }
                        if let delta {
                            let share = 100 * Double(delta) / Double(now - timestamp) / Double(cores)
                            group.cpuPercent = (group.cpuPercent ?? 0) + share
                        }
                    }
                    groups[path] = group
                    break
                }
                parent = sample.parent
            }
        }
        return Self.rankedApps(groups.values, cpuRanking: cpuRanking)
    }

    static func rankedApps(_ apps: some Sequence<AppUsage>, cpuRanking: Bool) -> [AppUsage] {
        let sorted: [AppUsage]
        if cpuRanking {
            sorted = apps.filter { $0.cpuPercent != nil }.sorted {
                $0.cpuPercent == $1.cpuPercent ? $0.path < $1.path : ($0.cpuPercent ?? 0) > ($1.cpuPercent ?? 0)
            }
        } else {
            sorted = apps.sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
        }
        return sorted
    }
}

func speed(_ value: Double?) -> String {
    guard let value else { return "—" }
    if value < 1000 { return String(format: "%.0f B/s", value) }
    if value < 1_000_000 { return String(format: "%.0f KB/s", value / 1000) }
    return String(format: "%.1f MB/s", value / 1_000_000)
}

struct CPUSampler {
    private var last: CPUCounts?
    private var lastTime: TimeInterval?
    mutating func read() -> Double? {
        var current = CPUCounts()
        guard cpu_counts(&current) != 0 else { last = nil; return nil }
        let now = ProcessInfo.processInfo.systemUptime
        defer { last = current; lastTime = now }
        guard let last, let lastTime, (0.05...15).contains(now - lastTime) else { return nil }
        let busy = Double(current.user &- last.user) + Double(current.system &- last.system) + Double(current.nice &- last.nice)
        let total = busy + Double(current.idle &- last.idle)
        return total > 0 ? 100 * busy / total : nil
    }
}

enum Pressure: Int32 {
    case unknown = 0, normal = 1, warning = 2, critical = 4
    var name: String {
        switch self { case .normal: return "正常"; case .warning: return "偏高"; case .critical: return "紧张"; case .unknown: return "暂不可读" }
    }
    var color: NSColor {
        switch self { case .normal: return .systemGreen; case .warning: return .systemYellow; case .critical: return .systemRed; case .unknown: return .systemGray }
    }
}
