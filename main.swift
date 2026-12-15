import AppKit
import SwiftUI

private final class PressureDot: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let state = PanelState()
    private var bar: NSStatusItem!
    private lazy var panel = StatusPanel(state: state)
    private let dot = PressureDot()
    private let queue = DispatchQueue(label: "local.lightmonitor.sampling", qos: .utility)
    private let diskQueue = DispatchQueue(label: "local.lightmonitor.disk", qos: .utility)
    private let watcherQueue = DispatchQueue(label: "local.lightmonitor.uninstall", qos: .utility)
    private var watcher: UninstallMonitor?
    private var watcherTimer: DispatchSourceTimer?
    private var timer: DispatchSourceTimer?
    private var backgroundMetrics: DispatchSourceTimer?
    private var capacityTimer: DispatchSourceTimer?
    private var latestCPU: Double?
    private var latestPressure = Pressure.unknown
    private var network = NetworkSampler()
    private var cpu = CPUSampler()
    private var appUsage = AppUsageSampler()
    // One short warm-up only when CPU ranking becomes visible, never in the background.
    private let cpuWarmupInterval: TimeInterval = 0.5
    // The shared tick is 2 s with timer leeway; skip the next tick after a ranking read.
    private let cpuRankingInterval: TimeInterval = 3.7
    private var cpuRankingSampledAt: TimeInterval?
    private var cpuWarmup: DispatchWorkItem?
    private var demand = DetailDemand.none
    private var detailsOpen = false // sampling queue only
    private var samplingGeneration: UInt = 0 // sampling queue only
    private var detailGeneration: UInt = 0 // main thread only
    private var panelSessionOpen = false // main thread only

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        bar = NSStatusBar.system.statusItem(withLength: MenuSpeed.imageSize.width)
        if let button = bar.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.target = self
            button.action = #selector(toggle)
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3
            dot.setAccessibilityElement(false)
            button.addSubview(dot)
        }
        showStatus(rate: nil, cpu: nil, pressure: .unknown)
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
            guard let self, !self.detailsOpen else { return }
            self.sample(networkDue: false, metricsDue: true)
        }
        background.schedule(deadline: .now(), repeating: 5, leeway: .milliseconds(150))
        backgroundMetrics = background
        background.resume()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.sample(networkDue: true, metricsDue: self.detailsOpen)
        }
        self.timer = timer
        timer.resume()
        UpdateInstaller.markLaunchReady()
    }

    private func showStatus(rate: Rate?, cpu: Double?, pressure: Pressure) {
        guard let button = bar.button else { return }
        button.image = MenuSpeed.image(for: rate, cpu: cpu)
        let marginX = (button.bounds.width - MenuSpeed.imageSize.width) / 2
        let marginY = (button.bounds.height - MenuSpeed.imageSize.height) / 2
        dot.frame = NSRect(x: marginX + 18, y: marginY + (button.isFlipped ? 14 : 2), width: 6, height: 6)
        dot.layer?.backgroundColor = pressure.color.cgColor
        let load = cpu.map { String(format: "%.0f%%", $0) } ?? "—"
        let pending = state.reviews.isEmpty ? "" : "，卸载残留待确认 \(state.reviews.count) 项"
        let info = "CPU " + load + "，内存压力" + pressure.name + "，上传 " + speed(rate?.up) + "，下载 " + speed(rate?.down) + pending
        button.toolTip = info
        button.setAccessibilityLabel("LightMonitor，" + info)
    }

    @objc private func toggle() {
        if panel.isVisible { panel.close() } else { show() }
    }

    private func show() {
        guard !panel.isVisible, let button = bar.button, button.window?.screen != nil else { return }
        panelSessionOpen = true
        state.expireCPURanking()
        detailGeneration &+= 1
        let generation = detailGeneration
        let requested = state.detailDemand
        queue.async {
            self.resetDetailSampling(to: requested, generation: generation)
            self.detailsOpen = true
            self.backgroundMetrics?.schedule(deadline: .distantFuture)
            self.sample(networkDue: false, metricsDue: true)
        }
        panel.present(at: button)
    }

    func windowWillClose(_ notification: Notification) {
        panelSessionOpen = false
        detailGeneration &+= 1
        let generation = detailGeneration
        queue.async {
            self.detailsOpen = false
            self.resetDetailSampling(to: .none, generation: generation)
            self.backgroundMetrics?.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(150))
        }
        state.memoryApps = []
        state.page = .system
        // Start the next menu-bar presentation at the top, without resetting updater state.
        state.scrollSession &+= 1
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async { self.show() }
        return false
    }

    private func updateDemand() {
        guard panelSessionOpen else { return }
        state.expireCPURanking()
        detailGeneration &+= 1
        let generation = detailGeneration
        let requested = state.detailDemand
        state.memoryApps = []
        queue.async {
            guard self.detailsOpen else { return }
            self.resetDetailSampling(to: requested, generation: generation)
            self.details()
        }
    }

    private func resetDetailSampling(to requested: DetailDemand, generation: UInt) {
        demand = requested
        samplingGeneration = generation
        appUsage = AppUsageSampler()
        cpuRankingSampledAt = nil
        cpuWarmup?.cancel()
        cpuWarmup = nil
    }

    private func details() {
        let requested = demand
        guard requested != .none else { return }
        let generation = samplingGeneration
        let hardware = Hardware.read()
        DispatchQueue.main.async {
            guard self.panelSessionOpen, self.detailGeneration == generation else { return }
            self.state.hardware = hardware
        }
        if requested == .cpu {
            sampleCPURanking()
        } else if requested == .memory {
            let apps = appUsage.read(cpuRanking: false)
            DispatchQueue.main.async {
                guard self.panelSessionOpen, self.detailGeneration == generation else { return }
                self.state.memoryApps = apps
            }
        }
    }

    private func sampleCPURanking() {
        guard detailsOpen, demand == .cpu else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let previous = cpuRankingSampledAt
        let minimumInterval = cpuWarmup == nil ? cpuRankingInterval : cpuWarmupInterval
        if let previous, now - previous < minimumInterval { return }
        let generation = samplingGeneration
        let timestamp = ContinuousClock.now
        let apps = appUsage.read(cpuRanking: true)
        cpuRankingSampledAt = now
        guard previous != nil else {
            // The first read only establishes the baseline.
            let warmup = DispatchWorkItem { [weak self] in
                guard let self, self.samplingGeneration == generation else { return }
                self.sampleCPURanking()
            }
            cpuWarmup = warmup
            queue.asyncAfter(deadline: .now() + cpuWarmupInterval, execute: warmup)
            return
        }
        cpuWarmup?.cancel()
        cpuWarmup = nil
        DispatchQueue.main.async {
            guard self.panelSessionOpen, self.detailGeneration == generation else { return }
            self.state.cpuRankingSnapshot = CPURankingSnapshot(apps: apps, sampledAt: timestamp)
        }
    }

    private func sample(networkDue: Bool, metricsDue: Bool) {
        let rate = networkDue ? network.read() : nil
        if metricsDue {
            latestCPU = cpu.read()
            latestPressure = Pressure(rawValue: pressureLevel() ?? 0) ?? .unknown
        }
        let usage = latestCPU, pressure = latestPressure
        DispatchQueue.main.async {
            if networkDue {
                self.state.history.append(rate)
                if self.state.history.count > 30 { self.state.history.removeFirst() }
            }
            if self.state.pressure != pressure { self.state.pressure = pressure }
            self.showStatus(rate: self.state.rate, cpu: usage, pressure: pressure)
        }
        if metricsDue && detailsOpen { details() }
    }

    private func configureWatcher(enabled: Bool) {
        watcherTimer?.cancel()
        watcherTimer = nil
        watcher = nil
        state.watcherEnabled = enabled
        state.watcherReadFailed = false
        guard enabled else { return }

        // Each enabled period starts with a fresh inventory.
        let monitor = UninstallMonitor()
        watcher = monitor
        let timer = DispatchSource.makeTimerSource(queue: watcherQueue)
        timer.setEventHandler { [weak self] in self?.scanUninstalls(monitor) }
        timer.schedule(deadline: .now(), repeating: 8, leeway: .milliseconds(150))
        watcherTimer = timer
        timer.resume()
    }

    private func scanUninstalls(_ monitor: UninstallMonitor) {
        do {
            let found = try monitor.scan(now: ProcessInfo.processInfo.systemUptime)
            DispatchQueue.main.async {
                guard self.watcher === monitor else { return }
                if self.state.watcherReadFailed { self.state.watcherReadFailed = false }
                let known = Set(self.state.reviews.map(\.id))
                let fresh = found.filter { !known.contains($0.id) }
                if !fresh.isEmpty {
                    self.state.reviews.append(contentsOf: fresh)
                    // The overview and menu-bar tooltip show the pending count.
                    // Do not interrupt the frontmost app or the tab the user is reading.
                }
            }
        } catch {
            DispatchQueue.main.async {
                guard self.watcher === monitor else { return }
                self.state.watcherReadFailed = true
            }
        }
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
        let monitor = watcher ?? UninstallMonitor()
        state.cleaning = true
        watcherQueue.async {
            let handled: Set<Residue>
            let message: String
            do {
                let failures = try monitor.trash(selected, from: review.app)
                handled = Set(selected).subtracting(failures.keys)
                message = (["已将 \(handled.count) 项移到废纸篓。"] + selected.compactMap { failures[$0] }).joined(separator: "\n")
            } catch {
                handled = []
                message = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.state.cleaning = false
                self.state.finishSelection(handled, message: message)
            }
        }
    }
}

let app = NSApplication.shared
let controller = Controller()
app.delegate = controller
app.run()
