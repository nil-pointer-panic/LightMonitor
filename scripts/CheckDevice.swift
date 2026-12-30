import Foundation

func checkDevice() throws {
    precondition(GraphicsLoad.percent(0) == 0 && GraphicsLoad.percent(100) == 100)
    precondition(GraphicsLoad.percent(true) == nil && GraphicsLoad.percent(105) == nil && GraphicsLoad.percent(-1) == nil)
    let battery = BatteryReading(source: ["Current Capacity": 60, "Max Capacity": 100,
                                          "Power Source State": "Battery Power", "Time to Empty": 140],
                                 registry: ["InstantAmperage": NSNumber(value: UInt64.max - 999),
                                            "Voltage": 12000, "BatteryData": ["DesignCapacity": 5000,
                                            "NominalChargeCapacity": 4500, "CycleCount": 16]])
    precondition(battery.charge == 60 && battery.health == 90 && battery.cycles == 16)
    precondition(battery.watts == -12 && battery.minutes == 140)
    precondition(battery.healthEstimated && battery.condition == nil)
    let reported = BatteryReading(source: ["BatteryHealth": "Good"], registry: [
        "MaximumCapacityPercent": 101, "BatteryData": ["MaximumCapacityPercent": 96,
        "DesignCapacity": 5000, "NominalChargeCapacity": 4200]])
    precondition(reported.health == 96 && !reported.healthEstimated && reported.condition == "正常")
    let fallback = BatteryReading(source: [:], registry: ["MaximumCapacityPercent": 0,
       "DesignCapacity": -10, "NominalChargeCapacity": 0,
       "BatteryData": ["DesignCapacity": 5000, "AppleRawMaxCapacity": 4800]])
    precondition(fallback.health == 96 && fallback.healthEstimated && fallback.condition == nil)
    let preferred = BatteryReading(source: ["BatteryHealth": "Unknown", "Battery Health": "Service Recommended"],
        registry: ["MaximumCapacityPercent": 100, "BatteryData": ["MaximumCapacityPercent": 93]])
    precondition(preferred.health == 100 && !preferred.healthEstimated && preferred.condition == "建议检查或维修")
    precondition(BatteryReading(source: [:], registry: ["MaximumCapacityPercent": 0]).health == nil)
    let ac = BatteryReading(source: ["Power Source State": "AC Power", "Time to Empty": 360],
                            registry: ["MaxCapacity": 100, "DesignCapacity": 5000])
    precondition(ac.health == nil && ac.minutes == nil && ac.watts == nil)
    let charging = BatteryReading(source: ["Is Charging": true, "Time to Full Charge": 25],
                                  registry: ["Amperage": 2000, "Voltage": 11000])
    precondition(charging.watts == 22 && charging.minutes == 25 && charging.charging)

    var log = [UInt8](repeating: 0, count: 512)
    precondition(DriveHealth(disk: "", bytes: log) == nil)
    log[1] = 44; log[2] = 1; log[5] = 106; log[48] = 1; log[49] = 1
    let drive = DriveHealth(disk: "test", bytes: log)!
    precondition(abs(drive.celsius! - 26.85) < 0.01 && drive.used == 106)
    precondition(drive.writtenTB == 257 * 512000.0 / 1e12)
    log[1] = 0; log[2] = 0; log[56] = 1
    let large = DriveHealth(disk: "test", bytes: log)!
    precondition(large.celsius == nil && large.writtenTB! > 9e12)

    for (delay, expected) in [(ReadBudget.graphics, 15), (ReadBudget.battery, 3), (ReadBudget.storage, 1)] {
        var cadence = ReadBudget()
        var reads = 0
        for t in stride(from: 0, to: 120, by: 2) {
            if cadence.begin(Double(t), visible: t < 60) {
                reads += 1
                cadence.finish(Double(t), after: delay)
            }
        }
        precondition(reads == expected)
    }
    var budget = ReadBudget()
    precondition(!budget.begin(0, visible: false))
    precondition(budget.begin(0, visible: true) && !budget.begin(1, visible: true))
    budget.finish(1, after: 300)
    precondition(!budget.begin(300, visible: true) && budget.begin(301, visible: true))
    budget.finish(301, after: 300)
    precondition(!budget.begin(5000, visible: false))
    precondition(budget.begin(5000, visible: true) && !budget.begin(5001, visible: true))

    precondition(GatewayTest.validAddress("192.168.0.1"))
    for bad in ["-c", "router", "0.0.0.0", "127.0.0.1", "224.0.0.1", "192.0.2.1\n"] {
        precondition(!GatewayTest.validAddress(bad))
    }
    let sample = "5 packets transmitted, 3 packets received, 40.0% packet loss\nround-trip min/avg/max/stddev = 1.000/2.000/4.000/1.300 ms"
    let partial = ProbeResult.parse(sample, status: 0)
    precondition(partial?.loss == 40 && partial?.average == 2)
    let none = "5 packets transmitted, 0 packets received, 100.0% packet loss"
    precondition(ProbeResult.parse(none, status: 2)?.loss == 100)
    precondition(ProbeResult.parse(none, status: 1) == nil && ProbeResult.parse("failure", status: 0) == nil)
    precondition(ProbeResult.parse("1 packets transmitted, 0 packets received, 100.0% packet loss", status: 2) == nil)
    let pipe = Pipe()
    let local = GatewayTest.process("127.0.0.1", output: pipe)
    try local.run()
    local.waitUntilExit()
    let localData = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(decoding: localData, as: UTF8.self)
    guard ProbeResult.parse(text, status: local.terminationStatus)?.received == 5 else {
        fatalError("Loopback check failed: \(local.terminationStatus) \(text)")
    }
    var child: Process?
    let probe = GatewayTest(route: { ("test", "192.0.2.1") }, makeProcess: { _, pipe in
        let process = GatewayTest.process("127.0.0.1", output: pipe)
        child = process
        return process
    })
    let snapshot = LinkDetails(primary: "test", addresses: [], gateway: "192.0.2.1", wifi: nil, ssid: nil, signal: nil)
    probe.start(snapshot: snapshot) { _, _ in preconditionFailure("Cancelled probe published a stale result") }
    guard let child, child.isRunning else { preconditionFailure("No loopback child") }
    let start = ProcessInfo.processInfo.systemUptime
    probe.cancel()
    child.waitUntilExit()
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    precondition(!child.isRunning && ProcessInfo.processInfo.systemUptime - start < 3)
    print("Hardware decoding, read budgets, loopback ping, cancellation and loss checks passed.")
    print("Runner availability: battery=\(BatteryReading.read() != nil), GPU=\(GraphicsLoad.read() != nil), NVMe count=\(DriveHealth.read().count), primary interface=\(LinkDetails.read(includeName: false).primary != nil)")
}
