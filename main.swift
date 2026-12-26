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
    private var trafficMonitor: AppTrafficMonitor?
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
        showStatus()
        menu = state.menu
        state.menuChanged = { [weak self] layout in
            guard let self else { return }
            if self.bar.length != layout.width { self.bar.length = layout.width }
            self.showStatus()
            self.queue.async { self.menu = layout }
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
        configureCapacity()
        let background = DispatchSource.makeTimerSource(queue: queue)
        background.setEventHandler { [weak self] in
            guard let self, self.backgroundTimerRunning, !self.detailsOpen else { return }
            self.sample(networkDue: false, metricsDue: true)
        }
        backgroundMetrics = background
        background.resume()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self, self.fastTimerRunning else { return }
            self.sample(networkDue: true, metricsDue: self.detailsOpen)
        }
        self.timer = timer
        timer.resume()
        queue.async { self.updateTimers(initial: true) }
        UpdateInstaller.markLaunchReady()
    }

    // Leave existing deadlines alone when the panel opens or closes. Only
    // start a timer for a previously unmonitored metric on its next interval.
    private func updateTimers(initial: Bool = false) {
        let fast = detailsOpen || menu.items.contains(.network)
        if fast != fastTimerRunning {
            fastTimerRunning = fast
            if fast {
                timer?.schedule(deadline: initial ? .now() : .now() + 2, repeating: 2, leeway: .milliseconds(150))
            } else {
                timer?.schedule(deadline: .distantFuture)
                network = NetworkSampler()
                DispatchQueue.main.async { self.history.network = Trend() }
            }
        }
        let background = menu.items.contains { $0 != .network && $0 != .disk }
        if background != backgroundTimerRunning {
            backgroundTimerRunning = background
            if background {
                backgroundMetrics?.schedule(deadline: initial ? .now() : .now() + 5, repeating: 5, leeway: .milliseconds(150))
            } else {
                backgroundMetrics?.schedule(deadline: .distantFuture)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        queue.sync { trafficMonitor?.stop() }
    }

    private func showStatus() {
        guard let button = bar.button else { return }
        let reading = snapshot.readings(layout: state.menu, disk: state.volume, rate: history.rate)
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
            self.resetDetailSampling(to: .none)
            self.updateTimers()
        }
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
        if requested == .none { diskActivity = DiskActivitySampler() }
        appUsage = AppUsageSampler()
        cpuRankingSampledAt = nil
        hasCPUBaseline = false
        trafficMonitor?.stop()
        trafficMonitor = nil
    }

    // Only the periodic sample calls this. A click changes demand, never counters.
    private func details() {
        switch demand {
        case .none:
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
            DispatchQueue.main.async {
                guard self.panel.isVisible, self.state.detailDemand == .memory else { return }
                self.state.memoryApps = apps
            }
        case .network:
            guard trafficMonitor == nil else { return }
            let monitor = AppTrafficMonitor(queue: queue) { [weak self] report in
                DispatchQueue.main.async {
                    guard let self, self.panel.isVisible, self.state.detailDemand == .network else { return }
                    self.state.traffic = report
                }
            }
            trafficMonitor = monitor
            monitor.start()
        }
    }

    private func sampleCPURanking() {
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = cpuRankingSampledAt, now - previous < cpuRankingInterval { return }
        let apps = appUsage.read(cpuRanking: true)
        // Establish a baseline on one regular tick and publish on the next.
        guard hasCPUBaseline else { hasCPUBaseline = true; return }
        cpuRankingSampledAt = now
        DispatchQueue.main.async {
            guard self.panel.isVisible, self.state.detailDemand == .cpu else { return }
            self.state.cpuApps = apps
        }
    }

    private func sample(networkDue: Bool, metricsDue: Bool) {
        let time = Date.timeIntervalSinceReferenceDate
        let cpuDue = metricsDue && (detailsOpen || menu.items.contains(.cpu))
        let memoryDue = metricsDue && (detailsOpen || menu.items.contains(.memory))
        let diskDue = metricsDue && detailsOpen && demand != .none
        let rate = networkDue ? network.read() : nil
        let activity = diskDue ? diskActivity.read() : nil
        if metricsDue {
            if cpuDue { latest.cpu = cpu.read() }
            if detailsOpen || menu.items.contains(.pressure) {
                latest.pressure = Pressure(rawValue: pressureLevel() ?? 0) ?? .unknown
            }
            if memoryDue {
                latest.memory = MemoryUsage.read(includeSwap: detailsOpen)
            }
            let temperature = detailsOpen || menu.items.contains(.temperature)
            let fans = detailsOpen || menu.items.contains(.fans)
            if temperature || fans { latest.hardware = Hardware.read(temperature: temperature, fans: fans) }
        }
        let metrics = latest
        DispatchQueue.main.async {
            self.snapshot = metrics
            if cpuDue { self.history.cpu.append(metrics.cpu, at: time) }
            if memoryDue { self.history.memory.append(metrics.memory?.percent, at: time) }
            if diskDue { self.history.disk.append(activity?.read, activity?.write, at: time) }
            if networkDue { self.history.network.append(rate?.up, rate?.down, at: time) }
            if self.panel.isVisible {
                if metricsDue { self.state.metrics = metrics }
                self.state.history = self.history
            }
            self.showStatus()
        }
        if metricsDue && detailsOpen { details() }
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
