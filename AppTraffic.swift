import Foundation
import Darwin

struct ProcessTraffic {
    let name: String
    let received: UInt64
    let sent: UInt64

    // -P emits one row per process. Parse from the right because names can
    // contain commas and dots. Some macOS versions prepend a time column.
    static func parse(_ output: String) -> [Int32: ProcessTraffic]? {
        var rows: [Int32: ProcessTraffic]?
        var hasTime = false
        for line in output.split(whereSeparator: \.isNewline) {
            var fields = line.split(separator: ",", omittingEmptySubsequences: false)
            if fields.last?.isEmpty == true { fields.removeLast() }
            guard fields.count >= 3 else { continue }
            if fields.suffix(2) == ["bytes_in", "bytes_out"] {
                hasTime = fields.first == "time"
                rows = [:]
                continue
            }
            guard rows != nil, let sent = UInt64(fields.removeLast()),
                  let received = UInt64(fields.removeLast()), sent > 0 || received > 0 else { continue }
            if hasTime { fields.removeFirst() }
            let process = fields.joined(separator: ",").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard let dot = process.lastIndex(of: "."),
                  let pid = Int32(process[process.index(after: dot)...]), pid > 1 else { continue }
            let name = String(process[..<dot])
            rows?[pid] = ProcessTraffic(name: name.isEmpty ? "PID \(pid)" : name, received: received, sent: sent)
        }
        return rows
    }
}

struct AppTraffic: Identifiable {
    let id: String
    let name: String
    let app: AppUsage?
    let rate: Rate
    let sent: UInt64
    let received: UInt64
}

struct AppTrafficSampler {
    private var previous: TimeInterval?
    private var missingHeaders = 0

    // The first nettop report is cumulative, even in delta mode. Keep the
    // last displayed ranking until a full interval has elapsed on re-entry.
    mutating func update(_ output: String, at now: TimeInterval,
                         apps: ([Int32]) -> [AppUsage]) -> TrafficReport? {
        // A busy system may pause between complete lines of a report. Ignore
        // an isolated continuation without disturbing the next timed sample.
        guard let samples = ProcessTraffic.parse(output) else {
            missingHeaders += 1
            return missingHeaders >= 3 ? .unavailable : nil
        }
        missingHeaders = 0
        let last = previous
        previous = now
        guard let last else { return nil }
        let seconds = now - last
        guard (0.5...6).contains(seconds) else { return .waiting }
        guard !samples.isEmpty else { return .ready([]) }
        return .ready(grouped(samples, apps: apps(Array(samples.keys)), seconds: seconds))
    }

    // Use the same application and parent-process attribution as the CPU table.
    // Keep standalone services visible without giving them any app controls.
    private func grouped(_ samples: [Int32: ProcessTraffic], apps: [AppUsage], seconds: Double) -> [AppTraffic] {
        var pending = samples
        var rows: [AppTraffic] = []
        for app in apps {
            var up: UInt64 = 0, down: UInt64 = 0
            for process in app.processes {
                guard let bytes = pending.removeValue(forKey: process.id) else { continue }
                up += bytes.sent
                down += bytes.received
            }
            guard up > 0 || down > 0 else { continue }
            let rate = Rate(down: Double(down) / seconds, up: Double(up) / seconds)
            rows.append(AppTraffic(id: app.id, name: app.name, app: app, rate: rate, sent: up, received: down))
        }
        for (pid, bytes) in pending {
            let rate = Rate(down: Double(bytes.received) / seconds, up: Double(bytes.sent) / seconds)
            rows.append(AppTraffic(id: "PID \(pid)", name: bytes.name, app: nil, rate: rate, sent: bytes.sent, received: bytes.received))
        }
        return rows
    }
}

enum TrafficSort: String {
    case total, upload, download

    func ranked(_ rows: [AppTraffic]) -> [AppTraffic] {
        func value(_ row: AppTraffic) -> Double {
            switch self {
            case .total: return row.rate.up + row.rate.down
            case .upload: return row.rate.up
            case .download: return row.rate.down
            }
        }
        return rows.sorted {
            value($0) == value($1) ? $0.id < $1.id : value($0) > value($1)
        }
    }
}

enum TrafficReport {
    case waiting, unavailable, ready([AppTraffic])
}

// A shared session for visible network rankings and opt-in totals on the sampling
// queue. The system supplies deltas, so no extra polling timer is necessary.
final class AppTrafficMonitor {
    private let queue: DispatchQueue
    var detailed = false
    private var source: DispatchSourceRead?
    private var pending: DispatchWorkItem?
    private var buffer = Data()
    private var sampler = AppTrafficSampler()
    private let publish: (TrafficReport) -> Void

    init(queue: DispatchQueue, publish: @escaping (TrafficReport) -> Void) {
        self.queue = queue
        self.publish = publish
    }

    func start() {
        guard source == nil else { return }
        var fd: Int32 = -1
        let child = start_network_usage(&fd)
        guard child > 0 else { publish(.unavailable); return }
        let descriptor = fd
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader.setCancelHandler {
            close(descriptor)
            DispatchQueue.global(qos: .utility).async {
                // An immediate close can precede the child's terminal setup.
                // In that race there is no SIGHUP. Signal only our live child.
                var status: Int32
                repeat { status = waitpid(child, nil, WNOHANG) } while status == -1 && errno == EINTR
                if status == 0 {
                    kill(child, SIGTERM)
                    while waitpid(child, nil, 0) < 0 && errno == EINTR {}
                }
            }
        }
        reader.setEventHandler { [weak self] in self?.receive(descriptor) }
        source = reader
        reader.resume()
    }

    func stop() {
        pending?.cancel()
        pending = nil
        source?.cancel()
        source = nil
        sampler = AppTrafficSampler()
        buffer.removeAll()
    }

    deinit { stop() }

    private func receive(_ fd: Int32) {
        guard source != nil else { return }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = read(fd, &bytes, bytes.count)
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard count > 0 else { stop(); publish(.unavailable); return }
        buffer.append(contentsOf: bytes.prefix(count))
        guard buffer.count <= 4 * 1024 * 1024 else { stop(); publish(.unavailable); return }
        // A CSV update can span many terminal reads. Coalesce that burst before
        // mapping PIDs to apps, keeping the 2 s update intervals separate.
        pending?.cancel()
        guard buffer.last == 0x0a else { return }
        let now = Date.timeIntervalSinceReferenceDate
        let item = DispatchWorkItem { [weak self] in self?.consume(at: now) }
        pending = item
        queue.asyncAfter(deadline: .now() + .milliseconds(80), execute: item)
    }

    private func consume(at now: TimeInterval) {
        guard source != nil else { return }
        pending = nil
        let output = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: true)
        let report = sampler.update(output, at: now) { pids in
            var usage = AppUsageSampler()
            return usage.read(cpuRanking: false, active: detailed ? nil : pids)
        }
        if case .unavailable = report { stop() }
        if let report { publish(report) }
    }
}
