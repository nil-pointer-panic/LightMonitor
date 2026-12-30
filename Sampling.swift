import AppKit
import Darwin
import IOKit.storage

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

struct MemoryUsage {
    let used: UInt64
    let total: UInt64
    let swap: UInt64?
    var percent: Double { 100 * Double(used) / Double(total) }

    static func read(includeSwap: Bool) -> Self? {
        let total = ProcessInfo.processInfo.physicalMemory
        var used: UInt64 = 0
        guard total > 0, memory_used(&used) != 0, used <= total else { return nil }
        var swap = xsw_usage()
        var count = MemoryLayout.size(ofValue: swap)
        let valid = includeSwap && sysctlbyname("vm.swapusage", &swap, &count, nil, 0) == 0
        return Self(used: used, total: total, swap: valid ? swap.xsu_used : nil)
    }
}

struct Hardware {
    let temperature: Double?
    let fans: [Double?]?
    let chip: String

    static func read(temperature: Bool = true, fans: Bool = true) -> Hardware {
        let chip = systemString("machdep.cpu.brand_string")
        return Hardware(temperature: temperature ? readTemperature(chip) : nil,
                        fans: fans ? readFans() : nil, chip: chip)
    }

    private static func readTemperature(_ chip: String) -> Double? {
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
            // 仅使用已知 M 系列机型的传感器，未知型号暂不显示温度。
            return nil
        }
        let hidTemperature = chip.hasPrefix("Apple M1") ? m1_cpu_temperature() : .nan
        let temperature: Double?
        if (1...125).contains(hidTemperature) {
            temperature = hidTemperature
        } else {
            let readings = keys.split(separator: " ").map { sensor_value(String($0)) }.filter { (1...125).contains($0) }
            temperature = readings.isEmpty ? nil : readings.reduce(0, +) / Double(readings.count)
        }
        return temperature
    }

    private static func readFans() -> [Double?]? {
        let count = sensor_value("FNum")
        return (0...10).contains(count) ? (0..<Int(count)).map {
            let rpm = sensor_value("F\($0)Ac")
            return (0...20000).contains(rpm) ? rpm : nil
        } : nil
    }
}

struct Rate: Equatable { let down: Double; let up: Double }

// Compare counters per source so attaching or removing a device cannot create a spike.
struct ByteRateSampler<Source: Hashable> {
    typealias Counts = (input: UInt64, output: UInt64)
    private var previous: [Source: Counts] = [:]
    private var time: TimeInterval?

    mutating func update(_ current: [Source: Counts], at now: TimeInterval) -> (input: Double, output: Double)? {
        defer { previous = current; time = now }
        guard let time, (0.05...15).contains(now - time) else { return nil }
        var input = 0.0, output = 0.0, matched = false
        for (key, value) in current {
            guard let last = previous[key], value.input >= last.input, value.output >= last.output else { continue }
            matched = true
            input += Double(value.input - last.input)
            output += Double(value.output - last.output)
        }
        return matched ? (input / (now - time), output / (now - time)) : nil
    }
}

struct NetworkSampler {
    private var sampler = ByteRateSampler<String>()

    mutating func read() -> Rate? {
        typealias Interfaces = [String: ByteRateSampler<String>.Counts]
        var counters: Interfaces = [:]
        let ok = withUnsafeMutablePointer(to: &counters) { output in
            network_counters({ name, received, sent, context in
                guard let name, let context else { return }
                let key = String(cString: name)
                // Wi-Fi and Ethernet BSD devices. Skip loopback and VPN overlays.
                guard key.hasPrefix("en"), !key.dropFirst(2).isEmpty, key.dropFirst(2).allSatisfy(\.isNumber) else { return }
                context.assumingMemoryBound(to: Interfaces.self).pointee[key] = (received, sent)
            }, output)
        }
        let rates = sampler.update(ok != 0 ? counters : [:], at: ProcessInfo.processInfo.systemUptime)
        return rates.map { Rate(down: $0.input, up: $0.output) }
    }
}

struct DiskActivitySampler {
    private var sampler = ByteRateSampler<UInt64>()

    mutating func read() -> (read: Double, write: Double)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOBlockStorageDriverClass),
                                           &iterator) == KERN_SUCCESS else {
            sampler = ByteRateSampler()
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var counters: [UInt64: ByteRateSampler<UInt64>.Counts] = [:]
        while case let service = IOIteratorNext(iterator), service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  let stats = IORegistryEntryCreateCFProperty(service, kIOBlockStorageDriverStatisticsKey as CFString,
                                                              nil, 0)?.takeRetainedValue() as? [String: NSNumber],
                  let read = stats[kIOBlockStorageDriverStatisticsBytesReadKey],
                  let write = stats[kIOBlockStorageDriverStatisticsBytesWrittenKey] else { continue }
            counters[id] = (read.uint64Value, write.uint64Value)
        }
        return sampler.update(counters, at: ProcessInfo.processInfo.systemUptime).map { ($0.input, $0.output) }
    }
}

// Each series has its own timestamps. Menu-only updates can be slower than panel updates.
struct Trend {
    struct Point {
        let time: TimeInterval
        let primary: Double?
        let secondary: Double?
    }
    private var storage: [Point] = []
    private var head = 0
    var points: ArraySlice<Point> { storage[head...] }

    mutating func append(_ primary: Double?, _ secondary: Double? = nil, at time: TimeInterval) {
        if let last = storage.last, time < last.time { self = Trend() }
        if let last = storage.last, time - last.time < 0.5,
           primary != nil || secondary != nil, last.primary != nil || last.secondary != nil { storage.removeLast() }
        if let last = storage.last, primary == nil, secondary == nil,
           last.primary == nil, last.secondary == nil { return }
        while head < storage.count && time - storage[head].time > 3600 { head += 1 }
        if head >= 256 { storage.removeFirst(head); head = 0 }
        storage.append(Point(time: time, primary: primary, secondary: secondary))
    }

    static func hasGap(previous: TimeInterval, next: TimeInterval, maximum: TimeInterval) -> Bool {
        next < previous || next - previous > maximum
    }

    static func lowerBound(_ samples: ArraySlice<Point>, _ time: TimeInterval) -> Int {
        var low = samples.startIndex, high = samples.endIndex
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].time < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func recent(_ duration: TimeInterval, endingAt end: TimeInterval) -> ArraySlice<Point> {
        let samples = points
        let start = Self.lowerBound(samples, end - duration)
        return samples[start..<Self.lowerBound(samples, end.nextUp)]
    }

    static func nearest(_ samples: ArraySlice<Point>, at time: TimeInterval) -> Point? {
        let i = lowerBound(samples, time)
        let before = i > samples.startIndex ? samples[i - 1] : nil
        let after = i < samples.endIndex ? samples[i] : nil
        let point = [before, after].compactMap { $0 }.min { abs($0.time - time) < abs($1.time - time) }
        guard let point, abs(point.time - time) <= 3, point.primary != nil || point.secondary != nil else { return nil }
        return point
    }

    var primaryPeak: Double? { points.compactMap(\.primary).max() }
    var secondaryPeak: Double? { points.compactMap(\.secondary).max() }
}

struct MonitorHistory {
    var cpu = Trend()
    var memory = Trend()
    var disk = Trend()
    var network = Trend()
    var temperature = Trend()
    var fans = Trend()
    var end: TimeInterval = 0

    var rate: Rate? {
        guard let up = network.points.last?.primary, let down = network.points.last?.secondary else { return nil }
        return Rate(down: down, up: up)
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

struct AppProcess: Identifiable {
    let id: Int32
    let start: UInt64
    let bytes: UInt64
}

struct AppUsage: Identifiable {
    let path: String
    var bytes: UInt64
    var cpuPercent: Double?
    var processes: [AppProcess] = []
    var transferRate: Rate?
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

private struct ProcessSample {
    let parent: Int32
    let app: String?
    let usage: ProcessUsage
}

struct AppUsageSampler {
    private var previous: [Int32: ProcessSample] = [:]
    private var timestamp: UInt64?
    private var previousWall: TimeInterval?

    mutating func read(cpuRanking: Bool, active: [Int32]? = nil) -> [AppUsage] {
        var samples: [Int32: ProcessSample] = [:]
        let now = mach_absolute_time()
        let wall = Date.timeIntervalSinceReferenceDate
        let validBaseline = previousWall.map { wall > $0 && wall - $0 <= 20 } ?? false
        withUnsafeMutablePointer(to: &samples) { output in
            let visit: ProcessVisitor = { pid, parent, path, usage, context in
                guard let context else { return }
                let executable = path.map { String(cString: $0) } ?? ""
                let root = executable.range(of: ".app/", options: .caseInsensitive).map {
                    String(executable[..<executable.index(before: $0.upperBound)])
                }
                context.assumingMemoryBound(to: [Int32: ProcessSample].self).pointee[pid] =
                    ProcessSample(parent: parent, app: root, usage: usage)
            }
            if let active {
                // Background totals only need the ancestry of PIDs with actual traffic.
                var visited = Set<Int32>()
                for pid in active {
                    var next = pid
                    for _ in 0..<64 {
                        guard next > 1, visited.insert(next).inserted else { break }
                        next = visit_process(next, visit, output)
                    }
                }
            } else {
                process_samples(visit, output)
            }
        }
        defer { previous = samples; timestamp = now; previousWall = wall }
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
                    group.processes.append(AppProcess(id: pid, start: usage.start_ticks, bytes: usage.footprint))
                    if validBaseline, let timestamp, now > timestamp {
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
    guard let value, value.isFinite, value >= 0 else { return "—" }
    if value.rounded() < 1000 { return String(format: "%.0f B/s", value) }
    if (value / 1000).rounded() < 1000 { return String(format: "%.0f KB/s", value / 1000) }
    if value < 999_950_000 { return String(format: "%.1f MB/s", value / 1_000_000) }
    return String(format: "%.2f GB/s", value / 1_000_000_000)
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
