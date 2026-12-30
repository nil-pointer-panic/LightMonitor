import AppKit
import Combine
import CoreLocation

enum DeviceTab { case hardware, network }

struct ReadBudget {
    // Two-second scheduler with leeway. Avoid skipping an interval on an early tick.
    static let graphics: TimeInterval = 3.6
    static let battery: TimeInterval = 19.6
    static let storage: TimeInterval = 300
    private var due = -Double.infinity
    private var busy = false

    mutating func begin(_ now: TimeInterval, visible: Bool) -> Bool {
        guard visible, !busy, now >= due else { return false }
        busy = true
        return true
    }

    mutating func finish(_ time: TimeInterval, after delay: TimeInterval) {
        busy = false
        due = time + delay
    }
}

// UI state and budgets live on the main thread. Driver reads never block the sampling queue.
final class DeviceModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var tab: DeviceTab = .hardware
    @Published private(set) var gpu = Trend()
    @Published private(set) var battery: BatteryReading?
    @Published private(set) var batteryChecked = false
    @Published private(set) var drives: [DriveHealth]?
    @Published private(set) var driveDate: Date?
    @Published private(set) var link: LinkDetails?
    @Published private(set) var linkDate: Date?
    @Published private(set) var message = ""
    @Published private(set) var testing = false
    @Published private(set) var locationDenied = false
    // Count sleep as elapsed time so yesterday's charge and temperature expire on wake.
    private let origin = ContinuousClock.now
    private var elapsed: TimeInterval {
        let parts = origin.duration(to: .now).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
    private var gpuBudget = ReadBudget()
    private var batteryBudget = ReadBudget()
    private var driveBudget = ReadBudget()
    private var active = false
    private var generation = 0
    private var loadingLink = false
    private var reloadLink = false
    private var location: CLLocationManager?
    private let probe = GatewayTest()

    func open(_ destination: DeviceTab) {
        if active && tab == destination { return }
        close()
        active = true
        tab = destination
        if destination == .network {
            if location == nil {
                location = CLLocationManager()
                location?.delegate = self
            }
            refreshLink()
        } else {
            tick()
        }
    }

    func close() {
        active = false
        generation &+= 1
        stopTest()
        link = nil
        linkDate = nil
        reloadLink = false
    }

    func tick() {
        guard active && tab == .hardware else { return }
        let id = generation
        let now = elapsed
        if gpuBudget.begin(now, visible: active) {
            DispatchQueue.global(qos: .utility).async {
                let value = GraphicsLoad.read()
                let stamp = Date.timeIntervalSinceReferenceDate
                DispatchQueue.main.async {
                    self.gpuBudget.finish(now, after: value == nil ? 30 : ReadBudget.graphics)
                    guard self.generation == id else { return }
                    self.gpu.append(value, at: stamp)
                }
            }
        }
        if batteryBudget.begin(now, visible: active) {
            DispatchQueue.global(qos: .utility).async {
                let result = BatteryReading.read()
                DispatchQueue.main.async {
                    self.batteryBudget.finish(now, after: result == nil ? 60 : ReadBudget.battery)
                    self.battery = result
                    self.batteryChecked = true
                }
            }
        }
        if driveBudget.begin(now, visible: active) {
            DispatchQueue.global(qos: .utility).async {
                let result = DriveHealth.read()
                DispatchQueue.main.async {
                    self.driveBudget.finish(self.elapsed, after: ReadBudget.storage)
                    self.drives = result
                    self.driveDate = Date()
                }
            }
        }
    }

    func requestName() {
        guard active, tab == .network, let location else { return }
        if location.authorizationStatus == .notDetermined {
            NSApp.activate()
            location.requestWhenInUseAuthorization()
        } else { refreshLink() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard active && tab == .network else { return }
        refreshLink()
    }

    func refreshLink() {
        guard active && tab == .network else { return }
        stopTest()
        link = nil
        linkDate = nil
        let status = location?.authorizationStatus
        locationDenied = status == .restricted || status == .denied
        if loadingLink { reloadLink = true; return }
        loadingLink = true
        let id = generation
        let includeName = status == .authorizedAlways
        DispatchQueue.global(qos: .utility).async {
            let result = LinkDetails.read(includeName: includeName)
            DispatchQueue.main.async {
                self.loadingLink = false
                if self.reloadLink {
                    self.reloadLink = false
                    self.refreshLink()
                } else if self.generation == id {
                    self.link = result
                    self.linkDate = Date()
                }
            }
        }
    }

    func startTest() {
        guard active, tab == .network, let link, !testing else { return }
        testing = true
        message = "正在测试，最多 8 秒…"
        probe.start(snapshot: link) { [weak self] result, changed in
            guard let self else { return }
            self.testing = false
            if changed { self.message = "网络已变化，请刷新后重试。" }
            else if let result, let average = result.average {
                self.message = String(format: "平均 %.1f ms   ·   丢包 %d%%   ·   收到 %d/5", average, result.loss, result.received)
            } else if result != nil { self.message = "5 次均无响应（100%），网关可能禁用 Ping。" }
            else { self.message = "测试未完成，请检查网络或本地网络权限。" }
        }
    }

    func stopTest() {
        probe.cancel()
        testing = false
        message = ""
    }
}
