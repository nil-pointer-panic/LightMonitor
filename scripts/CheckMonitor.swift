// Run with scripts/check-monitor.sh. All filesystem mutations use synthetic fixtures.
import AppKit

@main
struct MonitorChecks {
    static func main() throws {
        try checkDevice()
        var layout = MenuLayout()
        precondition(layout.width == 68 && layout.dotOrigin == CGPoint(x: 18, y: 2))
        let initialOrder = layout.order
        for item in [MenuMetric.memory, .temperature, .fans, .disk, .cpu, .network, .cpu, .network, .temperature, .memory, .disk, .fans] {
            layout.toggle(item)
            precondition(layout.order == initialOrder)
        }
        precondition(layout == MenuLayout())
        layout.toggle(.cpu)
        layout.toggle(.network)
        layout.toggle(.pressure)
        precondition(layout.items == [.pressure] && layout.width >= 20)
        layout = MenuLayout(["old", "disk", "disk", "temperature", "cpu"])
        layout.move(.cpu, to: 0)
        precondition(layout.items == [.cpu, .disk, .temperature])
        precondition(MenuLayout(layout.items.map(\.rawValue), order: layout.order.map(\.rawValue)) == layout)
        precondition(MenuLayout([]) == MenuLayout())
        for mask in 1..<(1 << MenuMetric.allCases.count) {
            let subset = MenuMetric.allCases.enumerated().filter { mask & (1 << $0.offset) != 0 }.map { $0.element.rawValue }
            let choice = MenuLayout(subset)
            if let point = choice.dotOrigin { precondition(point.x >= 0 && point.x + 6 <= choice.width) }
            let text = MetricSnapshot().readings(layout: choice, disk: nil, rate: nil).description
            precondition(!text.isEmpty)
        }
        let sample = MetricSnapshot(cpu: 14, memory: MemoryUsage(used: 60, total: 100, swap: 0), pressure: .normal,
                                    hardware: Hardware(temperature: 67, fans: [1200, nil, 2400], chip: "test"))
        let menu = sample.readings(layout: MenuLayout(["memory","fans","disk"]), disk: VolumeUsage(total: 200, free: 40), rate: nil)
        precondition(menu.values == ["60%", "2400", "80%"])
        precondition(same_user_process(getpid(), 1) == 0)
        print("Menu layouts, fallback values, memory and process safeguards passed.")
        checkCardOrder()
        checkTraffic()
        checkHistory()
        try checkPersistentHistory()
        try checkResidueMatches()
        try checkWatcher()
    }

    static func checkCardOrder() {
        let initial = CardLayout()
        precondition(initial.items == [.cpu, .memory, .network, .disk])
        precondition(CardLayout(["disk", "bad", "disk", "network"]).items == [.disk, .network, .cpu, .memory])
        precondition(initial.destination(from: 1, translation: -44, stride: 90) == 1)
        precondition(initial.destination(from: 1, translation: 46, stride: 90) == 2)
        precondition(initial.destination(from: 1, translation: -800, stride: 90) == 0)
        precondition(initial.destination(from: 2, translation: 800, stride: 90) == 3)
        precondition(initial.destination(from: 2, translation: 100, stride: 0) == 2)
        for (start, card) in initial.items.enumerated() {
            for end in initial.items.indices {
                var layout = initial
                let destination = layout.destination(from: start, translation: CGFloat(end - start) * 90, stride: 90)
                layout.move(card, to: destination)
                precondition(layout.items[end] == card)
                precondition(layout.items.filter { $0 != card } == initial.items.filter { $0 != card })
                precondition(CardLayout(layout.items.map(\.rawValue)) == layout)
                layout.move(card, to: start)
                layout.move(card, to: -1)
                layout.move(card, to: 4)
                precondition(layout == initial)
            }
        }
        print("Default and saved card orders, invalid settings and all drag destinations passed.")
    }

    static func checkTraffic() {
        let header = ",bytes_in,bytes_out,\r\n"
        precondition(ProcessTraffic.parse("not a report") == nil)
        precondition(ProcessTraffic.parse(header + "Idle.10,0,0,\n")?.isEmpty == true)
        let timed = ProcessTraffic.parse("time,,bytes_in,bytes_out,\n12:00:00,测试,App.Helper.10,200,80,\n")
        precondition(timed?[10]?.name == "测试,App.Helper" && timed?[10]?.received == 200 && timed?[10]?.sent == 80)
        let output = header + "Old.99,100,300,\r\n" + header + """
        A.10,600,80,
        A.Helper.11,200,120,
        B.20,100,600,
        service.30,300,0,
        system.0,500,600,
        idle.40,0,0,
        bad.50,not-a-counter,20,
        """
        guard let samples = ProcessTraffic.parse(output) else { preconditionFailure("Missing nettop report") }
        precondition(samples.count == 4)
        func process(_ pid: Int32) -> AppProcess { AppProcess(id: pid, start: 1, bytes: 1) }
        let a = AppUsage(path: "/Applications/A.app", bytes: 2, processes: [process(10), process(11)])
        let b = AppUsage(path: "/Applications/B.app", bytes: 1, processes: [process(20)])
        var sampler = AppTrafficSampler()
        let unused: ([Int32]) -> [AppUsage] = { _ in preconditionFailure("Unnecessary process scan") }
        precondition(sampler.update(output, at: 0, apps: unused) == nil)
        precondition(sampler.update("Tail.40,600,200,\n", at: 0.2, apps: unused) == nil)
        guard case .ready(let rows) = sampler.update(output, at: 2, apps: { ids in precondition(Set(ids) == Set(samples.keys)); return [b, a] }) else {
            preconditionFailure("Missing traffic ranking")
        }
        let ranked = TrafficSort.total.ranked(rows)
        precondition(ranked.map(\.name) == ["A", "B", "service"])
        precondition(ranked[0].rate == Rate(down: 400, up: 100) && ranked[0].app?.id == a.id)
        precondition(ranked[2].rate == Rate(down: 150, up: 0) && ranked[2].app == nil)
        precondition(TrafficSort.upload.ranked(rows).map(\.name) == ["B", "A", "service"])
        precondition(TrafficSort.download.ranked(rows).map(\.name) == ["A", "service", "B"])
        guard case .waiting = sampler.update(output, at: 20, apps: unused),
              case .ready(let idle) = sampler.update(header, at: 22, apps: unused), idle.isEmpty else {
            preconditionFailure("Delayed or idle traffic report")
        }
        precondition(sampler.update("bad", at: 24, apps: unused) == nil)
        precondition(sampler.update("bad", at: 26, apps: unused) == nil)
        guard case .unavailable = sampler.update("bad", at: 28, apps: unused) else {
            preconditionFailure("Unsupported report format")
        }
        var ledger = TrafficLedger()
        ledger.skipPartial = true
        ledger.add(rows)
        precondition(ledger.entries.isEmpty)
        ledger.add(rows)
        ledger.add(rows)
        precondition(ledger.entries[a.id]?.sent == 400 && ledger.entries[a.id]?.received == 1600)
        let before = ledger.entries.values.reduce(UInt64(0)) { $0 + $1.received }
        for i in 0..<500 {
            ledger.add([AppTraffic(id: "PID 777", name: "task\(i)", app: nil, rate: Rate(down: 1, up: 0), sent: 0, received: 2)])
        }
        precondition(ledger.entries.count == 257)
        precondition(ledger.ranked.reduce(UInt64(0)) { $0 + $1.received } == before + 1000)
        print("Network headers, idle and cumulative reports, subprocess grouping, rates and sort orders passed.")
    }

    static func checkHistory() {
        var sampler = ByteRateSampler<Int>()
        precondition(sampler.update([1: (100, 200)], at: 0) == nil)
        let rate = sampler.update([1: (400, 280), 2: (1000000, 800)], at: 2)
        precondition(rate?.input == 150 && rate?.output == 40)
        let changed = sampler.update([1: (500, 400), 2: (1000400, 800)], at: 4)
        precondition(changed?.input == 250 && changed?.output == 60)
        precondition(sampler.update([1: (0, 0)], at: 6) == nil)
        precondition(sampler.update([1: (900, 800)], at: 42) == nil)
        precondition(sampler.update([:], at: 44) == nil)
        precondition(sampler.update([2: (500, 500)], at: 46) == nil)
        precondition(speed(nil) == "—" && speed(0) == "0 B/s")
        precondition(speed(15_000) == "15 KB/s" && speed(1_500_000_000) == "1.50 GB/s")

        var history = MonitorHistory()
        for i in 0...40 {
            let time = Double(i * 2)
            history.cpu.append(100 - time, at: time)
            history.disk.append(time, time / 2, at: time)
            history.network.append(time + 1, time + 2, at: time)
        }
        precondition(history.memory.points.isEmpty)
        precondition(history.cpu.points.count == 41 && history.cpu.primaryPeak == 100)
        let recent = history.cpu.recent(60, endingAt: 80)
        precondition(recent.count == 31 && recent.first?.primary == 80)
        precondition(history.disk.primaryPeak == 80 && history.disk.secondaryPeak == 40)
        precondition(history.rate == Rate(down: 82, up: 81))
        history.network.append(nil, nil, at: 82)
        precondition(history.rate == nil && history.network.primaryPeak == 81)
        history.network.append(1, 2, at: 3800)
        precondition(history.network.points.count == 1)
        history.network.append(3, 4, at: 3800.1)
        precondition(history.network.points.count == 1 && history.network.primaryPeak == 3)
        history.cpu.append(42, at: 1)
        precondition(history.cpu.points.count == 1 && history.cpu.primaryPeak == 42)
        precondition(!Trend.hasGap(previous: 0, next: 5.8, maximum: 8))
        precondition(Trend.hasGap(previous: 0, next: 15, maximum: 8))
        var gap = Trend()
        gap.append(10, at: 0)
        gap.append(nil, at: 0.1)
        gap.append(20, at: 0.2)
        precondition(gap.points.count == 3 && gap.points.dropFirst().first?.primary == nil)
        var series = Trend()
        for tick in 0...43200 { series.append(tick == 43188 ? 100 : 1, at: Double(tick * 2)) }
        for span in [60, 300, 900, 3600] {
            let points = series.recent(Double(span), endingAt: 86400)
            precondition(points.count == span / 2 + 1 && points.compactMap(\.primary).max() == 100)
            precondition(Trend.nearest(points, at: 86376.2)?.primary == 100)
        }
        precondition(series.points.count == 1801)
        series.append(44, at: 86500)
        precondition(Trend.nearest(series.points, at: 86450) == nil)
        precondition(series.recent(60, endingAt: 86700).isEmpty)
        series.append(nil, at: 86502)
        precondition(Trend.nearest(series.points, at: 86502) == nil)

        var recorder = LoadRecorder()
        var scans = 0
        func tick(_ t: Double, _ cpu: Double?, _ pressure: Pressure) {
            _ = recorder.sample(cpu: cpu, pressure: pressure, at: t) {
                scans += 1
                return [AppUsage(path: "/Test.app", bytes: 2048, cpuPercent: 80)]
            }
        }
        for t in 0...100 { tick(Double(t), 30, .normal) }
        precondition(scans == 0)
        tick(102, 95, .warning)
        tick(104, 70, .normal)
        precondition(scans == 0)
        tick(106, 96, .critical)
        tick(111, 95, .warning)
        tick(125, 95, .critical)
        precondition(recorder.events.isEmpty)
        tick(130, 95, .warning)
        tick(135, 98, .critical)
        tick(140, 98, .critical)
        precondition(recorder.events.count == 2 && scans == 3)
        precondition(recorder.events.allSatisfy { $0.apps.first?.contains("Test") == true })
        for i in 0...30 {
            let t = Double(150 + i * 20)
            tick(t, nil, .normal)
            tick(t + 5, nil, .warning)
            tick(t + 10, nil, .warning)
            tick(t + 15, nil, .warning)
        }
        precondition(recorder.events.count == 20)
        print("24h bounded history, four windows, gaps, peaks, traffic totals, scan budget and incident deduplication passed.")
    }

    static func checkWatcher() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).standardizedFileURL.resolvingSymlinksInPath()
        let apps = root.appendingPathComponent("Applications")
        let library = root.appendingPathComponent("Library")
        let cache = library.appendingPathComponent("Caches/local.test.monitor")
        let app = apps.appendingPathComponent("Test.app")
        let moved = root.appendingPathComponent(".Trash/Test.app")
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: library.appendingPathComponent("Logs"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: library.appendingPathComponent("Logs/local.test.monitor"), withDestinationURL: cache)
        let monitor = UninstallMonitor(roots: [apps], library: library, confirmationDelay: 1.5, lookup: { _ in [] })
        precondition(monitor.candidates(for: "local.test.monitor").count == 1)
        precondition(monitor.candidates(for: "com.apple.test").isEmpty)
        let queue = DispatchQueue(label: "test.watcher")
        let tick = DispatchSemaphore(value: 0)
        var reviews: [Review] = []
        var count = 0
        let watcher = ApplicationWatcher(monitor: monitor, queue: queue) { found, failed in
            precondition(!failed)
            reviews += found
            count += 1
            tick.signal()
        }
        func waitForScan() {
            precondition(tick.wait(timeout: .now() + 5) == .success, "Missing directory event")
        }
        queue.sync { watcher.start() }
        waitForScan()
        // Only creating the .app changes the root. Later installation steps
        // must still be noticed without a timed rescan of Applications.
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        waitForScan()
        precondition(queue.sync { monitor.incompletePlists.count == 1 })
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        waitForScan()
        let plist = app.appendingPathComponent("Contents/Info.plist")
        try Data().write(to: plist)
        waitForScan()
        precondition(queue.sync { monitor.incompletePlists.count == 1 })
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "local.test.monitor"],
                                                      format: .xml, options: 0)
        try info.write(to: plist)
        waitForScan()
        precondition(queue.sync { monitor.incompletePlists.isEmpty })
        var running = true
        let deferred = UninstallMonitor(roots: [apps], library: library, confirmationDelay: 20,
                                        isRunning: { _ in running }, lookup: { _ in [] })
        _ = try deferred.scan(now: 0)
        try fm.moveItem(at: app, to: moved)
        waitForScan()
        precondition(queue.sync { monitor.nextConfirmation != nil && reviews.isEmpty })
        _ = try deferred.scan(now: 1)
        let pending = try deferred.scan(now: 21)
        precondition(pending.isEmpty && deferred.waitingForExit == ["local.test.monitor"] && deferred.nextConfirmation == nil)
        running = false
        let afterExit = try deferred.scan(now: 60)
        precondition(afterExit.count == 1 && deferred.waitingForExit.isEmpty)
        running = true
        do {
            _ = try deferred.trash([], from: afterExit[0].app)
            preconditionFailure("Must refuse cleanup when the application is running again")
        } catch { precondition((error as NSError).domain == "Uninstall" && (error as NSError).code == 2) }
        print("Deferred uninstall while running and blocked cleanup on relaunch.")
        try fm.moveItem(at: moved, to: app)
        waitForScan()
        precondition(queue.sync { monitor.nextConfirmation == nil && reviews.isEmpty })
        try fm.moveItem(at: app, to: moved)
        waitForScan()
        waitForScan()
        let result = queue.sync { reviews }
        precondition(result.count == 1 && result[0].files.count == 1)
        let original = result[0].files
        try fm.moveItem(at: cache, to: root.appendingPathComponent("previous"))
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        let failures = try queue.sync {
            try monitor.trash(original, from: result[0].app) { _ in preconditionFailure("Replaced directory") }
        }
        precondition(failures.count == 1 && fm.fileExists(atPath: cache.path))
        try fm.moveItem(at: moved, to: app)
        waitForScan()
        do {
            _ = try queue.sync {
                try monitor.trash(original, from: result[0].app) { _ in preconditionFailure("Reinstalled app") }
            }
            preconditionFailure("Must refuse when the app has returned")
        } catch { precondition((error as NSError).domain == "Uninstall") }
        let scans = queue.sync { count }
        precondition(tick.wait(timeout: .now() + 9) == .timedOut, "Unexpected idle scan")
        queue.sync { watcher.stop() }
        try fm.moveItem(at: app, to: moved)
        precondition(tick.wait(timeout: .now() + 1) == .timedOut)
        print("Watcher passed: \(scans) scans including initial inventory and delayed recheck, 0 idle scans in 9s. Restore, symlink, replacement, reinstallation and cancellation passed.")
    }
}
