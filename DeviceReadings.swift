import Foundation
import IOKit
import IOKit.ps

private func number(_ value: Any?) -> NSNumber? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
    return n
}

enum GraphicsLoad {
    static func percent(_ raw: Any?) -> Double? {
        guard let n = number(raw)?.doubleValue, (0...100).contains(n) else { return nil }
        return n
    }

    static func read() -> Double? {
        for service in ["IOAccelerator", "AGXAccelerator", "IOGPU"] {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(service), &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while case let device = IOIteratorNext(iterator), device != 0 {
                defer { IOObjectRelease(device) }
                let data = IORegistryEntryCreateCFProperty(device, "PerformanceStatistics" as CFString, nil, 0)?
                    .takeRetainedValue() as? [String: Any]
                if let value = percent(data?["Device Utilization %"]) { return value }
            }
        }
        return nil
    }
}

struct BatteryReading {
    let charge: Double?
    let health: Double?
    let cycles: Int?
    let watts: Double?
    let state: String
    let minutes: Int?
    let charging: Bool

    init(source: [String: Any], registry: [String: Any]) {
        let details = registry["BatteryData"] as? [String: Any] ?? [:]
        func value(_ key: String) -> NSNumber? { number(registry[key]) ?? number(details[key]) }
        if let current = number(source["Current Capacity"])?.doubleValue,
           let max = number(source["Max Capacity"])?.doubleValue, max > 0, (0...max).contains(current) {
            charge = 100 * current / max
        } else { charge = nil }
        if let reported = value("MaximumCapacityPercent")?.doubleValue, reported > 0 && reported <= 100 {
            health = reported
        } else if let capacity = (value("NominalChargeCapacity") ?? value("AppleRawMaxCapacity"))?.doubleValue,
                  let design = value("DesignCapacity")?.doubleValue, design > 0, capacity > 0, capacity <= design * 1.3 {
            health = min(100, 100 * capacity / design)
        } else { health = nil }
        cycles = value("CycleCount").flatMap { (0...100000).contains($0.intValue) ? $0.intValue : nil }
        if let mv = value("Voltage")?.doubleValue, (1000...30000).contains(mv),
           let raw = (value("InstantAmperage") ?? value("Amperage"))?.int64Value {
            let ma = raw > Int32.max && raw <= UInt32.max ? Int64(Int32(truncatingIfNeeded: raw)) : raw
            watts = (-30000...30000).contains(ma) ? mv * Double(ma) / 1e6 : nil
        } else { watts = nil }
        let chargingNow = source["Is Charging"] as? Bool == true
        charging = chargingNow
        let supply = source["Power Source State"] as? String
        let draining = supply == "Battery Power"
        state = chargingNow ? "充电中" : draining ? "使用电池" : supply == "AC Power" ? "外接电源" : "—"
        let estimate = number(source[chargingNow ? "Time to Full Charge" : "Time to Empty"])?.intValue
        minutes = (chargingNow || draining) ? estimate.flatMap { (1...10080).contains($0) ? $0 : nil } : nil
    }

    static func read() -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for item in list {
            guard let source = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                  source["Type"] as? String == "InternalBattery", source["Is Present"] as? Bool != false else { continue }
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            var registry: [String: Any] = [:]
            if service != 0 {
                defer { IOObjectRelease(service) }
                for key in ["BatteryData", "MaximumCapacityPercent", "NominalChargeCapacity", "AppleRawMaxCapacity",
                            "DesignCapacity", "CycleCount", "Voltage", "InstantAmperage", "Amperage"] {
                    registry[key] = IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue()
                }
            }
            return BatteryReading(source: source, registry: registry)
        }
        return nil
    }
}

struct DriveHealth {
    let disk: String
    let warning: UInt8
    let used: Int
    let celsius: Double?
    let writtenTB: Double?

    // NVMe SMART log 02h: Kelvin at bytes 1–2, wear at 5, 128-bit LE write units at 48–63.
    init?(disk: String, bytes: [UInt8]) {
        guard bytes.count == 512, bytes.contains(where: { $0 != 0 }), bytes.contains(where: { $0 != 255 }) else { return nil }
        self.disk = disk
        warning = bytes[0]
        used = Int(bytes[5])
        let kelvin = Int(bytes[1]) + 256 * Int(bytes[2])
        celsius = (223...473).contains(kelvin) ? Double(kelvin) - 273.15 : nil
        let units = bytes[48..<64].reversed().reduce(0.0) { $0 * 256 + Double($1) }
        writtenTB = units > 0 && !bytes[48..<64].allSatisfy({ $0 == 255 }) ? units * 512000 / 1e12 : nil
    }

    static func read() -> [DriveHealth] {
        var readings: [DriveHealth] = []
        withUnsafeMutablePointer(to: &readings) { result in
            read_nvme_health({ name, page, context in
                guard let page, let context,
                      let row = DriveHealth(disk: name.map { String(cString: $0) } ?? "",
                                            bytes: Array(UnsafeBufferPointer(start: page, count: 512))) else { return }
                context.assumingMemoryBound(to: [DriveHealth].self).pointee.append(row)
            }, result)
        }
        return readings
    }
}
