import AppKit
import Combine
import SwiftUI

private final class PressureDot: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private var x: NSLayoutConstraint?
    private var y: NSLayoutConstraint?

    func attach(to button: NSStatusBarButton) {
        wantsLayer = true
        layer?.cornerRadius = 3
        setAccessibilityElement(false)
        translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(self)
        x = centerXAnchor.constraint(equalTo: button.centerXAnchor)
        y = centerYAnchor.constraint(equalTo: button.centerYAnchor)
        x?.isActive = true
        y?.isActive = true
        widthAnchor.constraint(equalToConstant: 6).isActive = true
        heightAnchor.constraint(equalToConstant: 6).isActive = true
    }

    func update(_ reading: MenuReadings) {
        guard let point = reading.layout.dotOrigin else { isHidden = true; return }
        isHidden = false
        x?.constant = point.x + 3 - reading.layout.width / 2
        y?.constant = 8 - point.y
        layer?.backgroundColor = reading.pressure.color.cgColor
    }
}

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let state = PanelState()
    private var bar: NSStatusItem!
    private lazy var panel = StatusPanel(state: state)
    private var pendingOpen: AnyCancellable?
    private let dot = PressureDot()
    private let queue = DispatchQueue(label: "local.lightmonitor.sampling", qos: .utility)
    private let diskQueue = DispatchQueue(label: "local.lightmonitor.disk", qos: .utility)
    // Metadata and file operations must never delay the regular sampling tick.
    private let uninstallQueue = DispatchQueue(label: "local.lightmonitor.uninstall", qos: .utility)
    private var watcher: UninstallMonitor?
    private var directoryWatcher: ApplicationWatcher?
    private var drawn: MenuReadings?
    private var menu = MenuLayout() // sampling queue only
    private var latest = MetricSnapshot() // sampling queue only
    private var snapshot = MetricSnapshot() // main thread
    private var history = MonitorHistory() // main thread
    private var timer: DispatchSourceTimer?
    private var backgroundMetrics: DispatchSourceTimer?
    private var capacityTimer: DispatchSourceTimer?
    private var fastTimerRunning = false
    private var backgroundTimerRunning = false
    private var backgroundTrend = true // sampling queue only
    private var lastCoreWallTime: TimeInterval?
    private var lastNetworkWallTime: TimeInterval?
    private var liveRate: Rate? // main thread only
    private var trafficMonitor: AppTrafficMonitor?
    private var collectTraffic = false
    private var recordLoad = false
    private var recordAppHistory = false
    private var recordSystemHistory = false
    private var accumulator = HistoryAccumulator()
    private var lastAppHistoryScan: TimeInterval?
    private var skipHistoryTrafficPartial = false
    private lazy var historyStore = HistoryStore { [weak self] failed in self?.state.historyFailed = failed }
    private var ledger = TrafficLedger()
    private var recorder = LoadRecorder()
    private var incidentUsage = AppUsageSampler()
    private var lastTraffic: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var network = NetworkSampler()
    private var diskActivity = DiskActivitySampler()
    private var cpu = CPUSampler()
    private var appUsage = AppUsageSampler()
    // The shared tick is 2 s with timer leeway; skip the next tick after a ranking read.
    private let cpuRankingInterval: TimeInterval = 3.7
    private var cpuRankingSampledAt: TimeInterval?
    private var hasCPUBaseline = false
    private var demand = DetailDemand.none
    private var detailsOpen = false // sampling queue only

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        bar = NSStatusBar.system.statusItem(withLength: state.menu.width)
        if let button = bar.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.target = self
            button.action = #selector(toggle)
            dot.attach(to: button)
        }
        latest.hardware = Hardware.read(temperature: false, fans: false)
        snapshot = latest
        state.metrics = latest
        showStatus()
        menu = state.menu
        state.menuChanged = { [weak self] layout in
            guard let self else { return }
            if self.bar.length != layout.width { self.bar.length = layout.width }
            self.showStatus()
            self.queue.async { self.menu = layout; self.updateTimers() }
        }
        panel.delegate = self
        state.detailChanged = { [weak self] in self?.updateDemand() }
        state.scan = { [weak self] in self?.scanDisk() }
        state.trash = { [weak self] in self?.trashSelected() }
        let defaults = UserDefaults.standard
        defaults.register(defaults: ["uninstallWatcherEnabled": true])
        state.changeWatcherEnabled = { [weak self] enabled in
            defaults.set(enabled, forKey: "uninstallWatcherEnabled")
            self?.configureWatcher(enabled: enabled)
        }
        configureWatcher(enabled: defaults.bool(forKey: "uninstallWatcherEnabled"))
        backgroundTrend = state.backgroundTrend
        state.configureBackgroundTrend = { [weak self] enabled in
            guard let self else { return }
            self.queue.async {
                self.backgroundTrend = enabled
                if !enabled && !self.detailsOpen {
                    self.markPausedTrends()
                    if !self.recordAppHistory, let bucket = self.accumulator.flush() { self.historyStore.save(bucket) }
                }
                self.updateTimers()
            }
        }
        collectTraffic = state.collectTraffic
        recordLoad = state.recordLoad
        recordAppHistory = state.recordAppHistory
        recordSystemHistory = state.recordSystemHistory
        accumulator.tracked = Set(state.historyTracked.map(\.id))
        _ = historyStore // initialize on main before sampling starts
        state.configureAppHistory = { [weak self] enabled, system, tracked in
            guard let self else { return }
            self.queue.async {
                if self.recordAppHistory != enabled {
                    self.recordAppHistory = enabled
                    self.lastAppHistoryScan = nil
                    self.skipHistoryTrafficPartial = enabled && self.trafficMonitor != nil
                }
                self.recordSystemHistory = system
                if !enabled && !system, let bucket = self.accumulator.flush() { self.historyStore.save(bucket) }
                self.accumulator.tracked = Set(tracked.map(\.id))
                self.updateTimers()
            }
        }
        state.loadHistoryApps = { [weak self] reply in self?.historyStore.apps(reply) }
        state.loadHistoryPoints = { [weak self] app, minutes, reply in self?.historyStore.points(app: app, minutes: minutes, reply) }
        state.retryHistory = { [weak self] in self?.historyStore.retry() }
        state.clearAppHistory = { [weak self] reply in
            guard let self else { return }
            self.queue.async {
                self.accumulator.discard()
                self.skipHistoryTrafficPartial = self.trafficMonitor != nil
                self.historyStore.clear(events: false, completion: reply)
            }
        }
        state.configureRecords = { [weak self] traffic, load in
            guard let self else { return }
            defaults.set(traffic, forKey: "collectTraffic")
            defaults.set(load, forKey: "recordLoad")
            self.queue.async {
                if self.collectTraffic != traffic {
                    self.collectTraffic = traffic
                    self.ledger.skipPartial = traffic && self.trafficMonitor != nil
                    self.retryAfter = 0
                }
                if self.recordLoad != load {
                    self.recordLoad = load
                    self.recorder.reset()
                    self.persistEvents()
                    self.incidentUsage = AppUsageSampler()
                }
                self.updateTimers()
                self.updateTraffic()
                self.publishRecords()
            }
        }
        state.clearRecords = { [weak self] traffic in
            guard let self else { return }
            self.queue.async {
                if traffic {
                    self.ledger = TrafficLedger(skipPartial: self.trafficMonitor != nil)
                } else {
                    self.recorder = LoadRecorder()
                    self.incidentUsage = AppUsageSampler()
                    self.historyStore.clear(events: true) { success in
                        if success { self.state.storedEvents = [] }
                    }
                }
                self.publishRecords()
            }
        }
        configureCapacity()
        let background = DispatchSource.makeTimerSource(queue: queue)
        background.setEventHandler { [weak self] in
            guard let self, self.backgroundTimerRunning else { return }
            self.sample(networkDue: false, metricsDue: true, detailDue: false)
        }
        backgroundMetrics = background
        background.resume()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self, self.fastTimerRunning else { return }
            self.sample(networkDue: self.backgroundTrend || self.detailsOpen || self.menu.items.contains(.network), metricsDue: false, detailDue: self.detailsOpen)
        }
        self.timer = timer
        timer.resume()
        queue.async { self.updateTimers(initial: true); self.updateTraffic() }
        UpdateInstaller.markLaunchReady()
    }

    // Leave existing deadlines alone when the panel opens or closes. Only
    // start a timer for a previously unmonitored metric on its next interval.
    private func updateTimers(initial: Bool = false) {
        let fast = detailsOpen || backgroundTrend || menu.items.contains(.network)
        if fast != fastTimerRunning {
            fastTimerRunning = fast
            if fast {
                timer?.schedule(deadline: initial ? .now() : .now() + 2, repeating: 2, leeway: .milliseconds(150))
            } else {
                timer?.schedule(deadline: .distantFuture)
                network = NetworkSampler()
                lastNetworkWallTime = nil
                let pauseTime = Date.timeIntervalSinceReferenceDate
                DispatchQueue.main.async {
                    self.liveRate = nil
                    self.state.rate = nil
                    self.history.network.append(nil, at: pauseTime)
                    self.showStatus()
                }
            }
        }
        let background = detailsOpen || backgroundTrend || recordLoad || collectTraffic || recordAppHistory || menu.items.contains { $0 != .network && $0 != .disk }
        if background != backgroundTimerRunning {
            backgroundTimerRunning = background
            if background {
                backgroundMetrics?.schedule(deadline: initial ? .now() : .now() + 5, repeating: 5, leeway: .milliseconds(150))
            } else {
                backgroundMetrics?.schedule(deadline: .distantFuture)
                cpu = CPUSampler()
                lastCoreWallTime = nil
            }
        }
    }

    private func markPausedTrends() {
        let time = Date.timeIntervalSinceReferenceDate
        DispatchQueue.main.async {
            self.history.cpu.append(nil, at: time)
            self.history.memory.append(nil, at: time)
            self.history.network.append(nil, at: time)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        state.device.close()
        queue.sync {
            trafficMonitor?.stop()
            recorder.reset()
            persistEvents()
            if let bucket = accumulator.flush() { historyStore.save(bucket) }
        }
        historyStore.finish()
    }

    private func showStatus() {
        guard let button = bar.button else { return }
        let reading = snapshot.readings(layout: state.menu, disk: state.volume, rate: liveRate)
        guard drawn != reading else { return }
        drawn = reading
        button.image = reading.image()
        dot.update(reading)
        button.toolTip = reading.description
        button.setAccessibilityLabel("LightMonitor，" + reading.description)
    }

    @objc private func toggle() {
        if panel.isVisible { panel.close() } else { show() }
    }

    private func show() {
        pendingOpen = nil
        guard !panel.isVisible, let button = bar.button, let window = button.window else { return }
        state.metrics = snapshot
        state.rate = liveRate
        history.end = Date.timeIntervalSinceReferenceDate
        state.history = history
        guard panel.present(at: button) else {
            // Only wait for placement on an early reopen. Coalesce the initial
            // move/resize sequence and stop observing before the panel is shown.
            let center = NotificationCenter.default
            pendingOpen = center.publisher(for: NSWindow.didMoveNotification, object: window)
                .merge(with: center.publisher(for: NSWindow.didResizeNotification, object: window))
                .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
                .first()
                .sink { [weak self] _ in self?.show() }
            return
        }
        let requested = state.detailDemand
        queue.async {
            self.resetDetailSampling(to: requested)
            self.detailsOpen = true
            self.updateTimers()
        }
    }

    func applicationDidResignActive(_ notification: Notification) { pendingOpen = nil }

    func windowWillClose(_ notification: Notification) {
        queue.async {
            self.detailsOpen = false
            if !self.backgroundTrend {
                self.markPausedTrends()
                if !self.recordAppHistory, let bucket = self.accumulator.flush() { self.historyStore.save(bucket) }
            }
            self.resetDetailSampling(to: .none)
            let time = Date.timeIntervalSinceReferenceDate
            let pauseTemperature = !self.menu.items.contains(.temperature)
            let pauseFans = !self.menu.items.contains(.fans)
            DispatchQueue.main.async {
                self.history.disk.append(nil, at: time)
                if pauseTemperature { self.history.temperature.append(nil, at: time) }
                if pauseFans { self.history.fans.append(nil, at: time) }
            }
            self.updateTimers()
        }
        state.pinned = false
        state.selectedApp = nil
        state.page = .system
        // Start the next menu-bar presentation at the top, without resetting updater state.
        state.scrollSession &+= 1
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async { self.show() }
        return false
    }

    private func updateDemand() {
        guard panel.isVisible else { return }
        let requested = state.detailDemand
        queue.async {
            guard self.detailsOpen, self.demand != requested else { return }
            self.resetDetailSampling(to: requested)
        }
    }

    private func resetDetailSampling(to requested: DetailDemand) {
        demand = requested
        // Returning to the overview needs a new baseline, not a rate averaged over a pause.
        if requested == .none || requested == .records { diskActivity = DiskActivitySampler() }
        if !recordAppHistory { appUsage = AppUsageSampler() }
        cpuRankingSampledAt = nil
        hasCPUBaseline = false
        updateTraffic()
        if requested == .records { publishRecords(); refreshStoredEvents() }
    }

    private func refreshStoredEvents() {
        historyStore.events { [weak self] rows in self?.state.storedEvents = rows }
    }

    private func persistEvents() {
        let changes = recorder.drainChanges()
        guard !changes.isEmpty else { return }
        historyStore.saveEvents(changes)
        if demand == .records { refreshStoredEvents() }
    }

    private func advanceHistory(_ time: TimeInterval) {
        guard recordAppHistory || recordSystemHistory else { return }
        if let bucket = accumulator.advance(at: Date(timeIntervalSinceReferenceDate: time)) { historyStore.save(bucket) }
    }

    private func recordApps(_ rows: [AppUsage], time: TimeInterval) {
        guard recordAppHistory else { return }
        advanceHistory(time)
        accumulator.recordApps(rows)
        lastAppHistoryScan = time
    }

    private func publishRecords() {
        guard demand == .records else { return }
        let totals = ledger.ranked
        let events = recorder.events
        let failed = collectTraffic && trafficMonitor == nil
        DispatchQueue.main.async {
            guard self.panel.isVisible, self.state.page == .records else { return }
            self.state.totals = totals
            self.state.events = events
            self.state.trafficFailed = failed
        }
    }

    // Confined to the serial sampling queue. Never run a second nettop for totals.
    private func updateTraffic() {
        guard collectTraffic || demand == .network else {
            trafficMonitor?.stop()
            trafficMonitor = nil
            retryAfter = 0
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let monitor = trafficMonitor {
            if now - lastTraffic < 25 {
                monitor.detailed = demand == .network
                return
            }
            monitor.stop()
            trafficMonitor = nil
        }
        guard now >= retryAfter else { return }
        lastTraffic = now
        skipHistoryTrafficPartial = false
        ledger.skipPartial = false // fresh sessions already drop their cumulative first report
        let monitor = AppTrafficMonitor(queue: queue) { [weak self] report in
            guard let self else { return }
            self.lastTraffic = ProcessInfo.processInfo.systemUptime
            if case .unavailable = report {
                self.trafficMonitor?.stop()
                self.trafficMonitor = nil
                self.retryAfter = self.lastTraffic + 30
                DispatchQueue.main.async {
                    self.state.trafficFailed = true
                    self.state.traffic = .unavailable
                }
            } else if case .ready(let rows) = report {
                if self.collectTraffic { self.ledger.add(rows) }
                if self.recordAppHistory {
                    if self.skipHistoryTrafficPartial { self.skipHistoryTrafficPartial = false }
                    else {
                        self.advanceHistory(Date.timeIntervalSinceReferenceDate)
                        self.accumulator.recordTraffic(rows)
                    }
                }
            }
            if self.demand == .records { self.publishRecords() }
            guard self.demand == .network else { return }
            DispatchQueue.main.async {
                guard self.panel.isVisible, self.state.detailDemand == .network else { return }
                self.state.traffic = report
            }
        }
        DispatchQueue.main.async {
            self.state.trafficFailed = false
            if case .unavailable = self.state.traffic { self.state.traffic = .waiting }
        }
        monitor.detailed = demand == .network
        trafficMonitor = monitor
        monitor.start()
    }

    // Only the periodic sample calls this. A click changes demand, never counters.
    private func details() {
        switch demand {
        case .none, .records:
            return
        case .disk:
            DispatchQueue.main.async {
                if self.panel.isVisible && self.state.detailDemand == .disk && !self.state.scanned && !self.state.scanning {
                    self.scanDisk()
                }
            }
        case .cpu:
            sampleCPURanking()
        case .memory:
            let apps = appUsage.read(cpuRanking: false)
            recordApps(apps, time: Date.timeIntervalSinceReferenceDate)
            DispatchQueue.main.async {
                guard self.panel.isVisible, self.state.detailDemand == .memory else { return }
                self.state.memoryApps = apps
            }
        case .network:
            return // updateTraffic maintains the shared session.
        }
    }

    private func sampleCPURanking() {
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = cpuRankingSampledAt, now - previous < cpuRankingInterval { return }
        let rows = appUsage.read(cpuRanking: false)
        recordApps(rows, time: Date.timeIntervalSinceReferenceDate)
        let apps = AppUsageSampler.rankedApps(rows, cpuRanking: true)
        // Establish a baseline on one regular tick and publish on the next.
        guard hasCPUBaseline else { hasCPUBaseline = true; return }
        cpuRankingSampledAt = now
        DispatchQueue.main.async {
            guard self.panel.isVisible, self.state.detailDemand == .cpu else { return }
            self.state.cpuApps = apps
        }
    }

    private func sample(networkDue: Bool, metricsDue: Bool, detailDue: Bool) {
        let time = Date.timeIntervalSinceReferenceDate
        let ordinaryTrend = backgroundTrend || detailsOpen
        let cpuDue = metricsDue && (ordinaryTrend || recordLoad || menu.items.contains(.cpu))
        let memoryDue = metricsDue && (ordinaryTrend || menu.items.contains(.memory))
        let diskDue = detailDue && demand != .none && demand != .records
        // Detailed sensor/rank reads remain visibility-gated. If explicitly
        // requested in the menu they are sampled on the core five-second tick.
        let overviewVisible = detailsOpen && demand != .none && demand != .records
        let temperature = metricsDue && (overviewVisible || menu.items.contains(.temperature))
        let fans = metricsDue && (overviewVisible || menu.items.contains(.fans))
        if cpuDue {
            if let previous = lastCoreWallTime, time - previous > 15 || time < previous { cpu = CPUSampler() }
            lastCoreWallTime = time
            latest.cpu = cpu.read()
        }
        if networkDue {
            if let previous = lastNetworkWallTime, time - previous > 15 || time < previous { network = NetworkSampler() }
            lastNetworkWallTime = time
        }
        let rate = networkDue ? network.read() : nil
        let activity = diskDue ? diskActivity.read() : nil
        if metricsDue {
            if ordinaryTrend || recordLoad || menu.items.contains(.pressure) {
                latest.pressure = Pressure(rawValue: pressureLevel() ?? 0) ?? .unknown
            }
            if memoryDue { latest.memory = MemoryUsage.read(includeSwap: detailsOpen) }
            if collectTraffic || demand == .network { updateTraffic() }
            if recordLoad {
                let changed = recorder.sample(cpu: latest.cpu, pressure: latest.pressure, at: time) {
                    self.incidentUsage.read(cpuRanking: false)
                }
                if changed { persistEvents(); publishRecords() }
            }
        }
        if temperature || fans {
            let observed = Hardware.read(temperature: temperature, fans: fans)
            latest.hardware = Hardware(temperature: temperature ? observed.temperature : latest.hardware?.temperature,
                                       fans: fans ? observed.fans : latest.hardware?.fans, chip: observed.chip)
        }
        if recordAppHistory || recordSystemHistory {
            advanceHistory(time)
            if recordSystemHistory && ordinaryTrend {
                accumulator.recordSystem(cpu: cpuDue ? latest.cpu : nil,
                                         memory: memoryDue ? latest.memory?.percent : nil,
                                         pressure: metricsDue && latest.pressure != .unknown ? Double(latest.pressure.rawValue) : nil,
                                         rate: networkDue ? rate : nil)
            }
            // Foreground rankings already supply full scans; no extra scan there.
            if recordAppHistory && metricsDue && !(detailsOpen && (demand == .cpu || demand == .memory)) &&
                (lastAppHistoryScan.map { time - $0 >= 15 || time < $0 } ?? true) {
                let rows = appUsage.read(cpuRanking: false)
                recordApps(rows, time: time)
            }
        }
        let metrics = latest
        DispatchQueue.main.async {
            self.snapshot = metrics
            self.history.end = time
            if temperature { self.history.temperature.append(metrics.hardware?.temperature, at: time) }
            if fans { self.history.fans.append(metrics.hardware?.fans?.compactMap { $0 }.max(), at: time) }
            if ordinaryTrend && cpuDue { self.history.cpu.append(metrics.cpu, at: time) }
            if ordinaryTrend && memoryDue { self.history.memory.append(metrics.memory?.percent, at: time) }
            if diskDue { self.history.disk.append(activity?.read, activity?.write, at: time) }
            if networkDue {
                self.liveRate = rate
                if ordinaryTrend { self.history.network.append(rate?.up, rate?.down, at: time) }
            }
            if self.panel.isVisible {
                if metricsDue || temperature || fans { self.state.metrics = metrics }
                if networkDue { self.state.rate = rate }
                if detailDue && self.state.page == .device { self.state.device.tick() }
                self.state.history = self.history
            }
            self.showStatus()
        }
        if detailDue { details() }
    }

    private func configureWatcher(enabled: Bool) {
        if let old = directoryWatcher { uninstallQueue.async { old.stop() } }
        directoryWatcher = nil
        watcher = nil
        state.watcherEnabled = enabled
        state.watcherReadFailed = false
        guard enabled else { return }

        let monitor = UninstallMonitor()
        watcher = monitor
        let observer = ApplicationWatcher(monitor: monitor, queue: uninstallQueue) { [weak self] found, failed in
            let installed = monitor.installedIdentifiers
            DispatchQueue.main.async {
                guard let self, self.watcher === monitor else { return }
                self.state.watcherReadFailed = failed
                self.state.updateReviews(found, installed: installed)
                if !found.isEmpty {
                    self.state.page = .residue
                    self.show()
                }
            }
        }
        directoryWatcher = observer
        uninstallQueue.async { observer.start() }
    }

    // All capacity state and its one-shot wall-clock timer are confined to the main thread.
    private func configureCapacity() {
        let defaults = UserDefaults.standard
        if let raw = defaults.object(forKey: "capacityIntervalHours") as? Int,
           let interval = CapacityInterval(rawValue: raw) { state.capacityInterval = interval }
        if let data = defaults.data(forKey: "lastCapacitySnapshot"),
           let snapshot = try? JSONDecoder().decode(CapacitySnapshot.self, from: data),
           snapshot.usage.total > 0, (0...snapshot.usage.total).contains(snapshot.usage.free),
           snapshot.date <= Date() { state.capacitySnapshot = snapshot }
        state.changeCapacityInterval = { [weak self] interval in
            guard let self else { return }
            self.state.capacityInterval = interval
            defaults.set(interval.rawValue, forKey: "capacityIntervalHours")
            self.scheduleCapacity()
        }
        state.refreshCapacity = { [weak self] in self?.readCapacity() }
        scheduleCapacity()
        showStatus()
    }

    private func scheduleCapacity() {
        capacityTimer?.cancel()
        capacityTimer = nil
        guard let snapshot = state.capacitySnapshot else { readCapacity(); return }
        guard let due = snapshot.nextUpdate(for: state.capacityInterval) else { return }
        let delay = due.timeIntervalSinceNow
        if delay <= 0 { readCapacity(); return }
        scheduleCapacityRead(after: delay)
    }

    private func scheduleCapacityRead(after delay: TimeInterval) {
        capacityTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + delay, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.readCapacity() }
        capacityTimer = timer
        timer.resume()
    }

    private func readCapacity() {
        guard let usage = VolumeUsage.read() else {
            state.capacityFailed = true
            if state.capacityInterval != .manual { scheduleCapacityRead(after: 300) }
            return
        }
        let snapshot = CapacitySnapshot(usage: usage, date: Date())
        state.capacitySnapshot = snapshot
        state.capacityFailed = false
        showStatus()
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: "lastCapacitySnapshot")
        }
        scheduleCapacity()
    }

    private func scanDisk() {
        guard !state.scanning else { return }
        state.scanning = true
        diskQueue.async {
            let packages = DiskScan.applications().map(DiskScan.measure).sorted { ($0.bytes ?? -1) > ($1.bytes ?? -1) }
            DispatchQueue.main.async {
                self.state.packages = packages
                self.state.scanned = true
                self.state.scanning = false
            }
        }
    }

    private func trashSelected() {
        guard let review = state.reviews.first, !state.selection.isEmpty, !state.cleaning else { return }
        let selected = review.files.filter { state.selection.contains($0) }
        guard !selected.isEmpty else { return }
        let monitor = watcher ?? UninstallMonitor()
        state.cleaning = true
        uninstallQueue.async {
            let handled: Set<Residue>
            let message: String
            do {
                let failures = try monitor.trash(selected, from: review.app)
                handled = Set(selected).subtracting(failures.keys)
                var seen = Set<String>()
                let details = selected.compactMap { failures[$0] }.filter { seen.insert($0).inserted }
                let summary = "已将 \(handled.count) 项移到废纸篓。" + (failures.isEmpty ? "" : "已跳过 \(failures.count) 项。")
                message = ([summary] + details).joined(separator: "\n")
            } catch {
                handled = []
                message = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.state.cleaning = false
                guard self.state.reviews.first?.id == review.id else { return }
                self.state.finishSelection(handled, message: message)
            }
        }
    }
}

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.run()
