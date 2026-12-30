import Foundation
import SystemConfiguration
import CoreWLAN
import Darwin

struct LinkDetails {
    let primary: String?
    let addresses: [String]
    let gateway: String?
    let wifi: String?
    let ssid: String?
    let signal: Int?

    static func route() -> (String?, String?) {
        let ipv4 = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let ipv6 = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv6" as CFString) as? [String: Any]
        let name = ipv4?["PrimaryInterface"] as? String ?? ipv6?["PrimaryInterface"] as? String
        let router = (ipv4?["Router"] as? String).flatMap { GatewayTest.validAddress($0) ? $0 : nil }
        return (name, router)
    }

    static func read(includeName: Bool) -> Self {
        let (name, router) = route()
        var addresses: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        if let name, getifaddrs(&list) == 0, let first = list {
            defer { freeifaddrs(first) }
            var next: UnsafeMutablePointer<ifaddrs>? = first
            while let current = next?.pointee {
                next = current.ifa_next
                guard String(cString: current.ifa_name) == name, let addr = current.ifa_addr,
                      [AF_INET, AF_INET6].contains(Int32(addr.pointee.sa_family)) else { continue }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    addresses.append(String(cString: host))
                }
            }
        }
        let wireless = CWWiFiClient.shared().interface()
        let signal = wireless?.rssiValue() ?? 0
        return Self(primary: name, addresses: addresses, gateway: name == nil ? nil : router,
                    wifi: wireless?.interfaceName, ssid: includeName ? wireless?.ssid() : nil,
                    signal: (-127 ... -1).contains(signal) ? signal : nil)
    }
}

struct ProbeResult {
    let received: Int
    let average: Double?
    var loss: Int { (5 - received) * 20 }

    static func parse(_ text: String, status: Int32) -> Self? {
        let lines = text.components(separatedBy: .newlines)
        guard let line = lines.first(where: { $0.hasPrefix("5 packets transmitted, ") && $0.contains("packet loss") }),
              let count = Int(line.split(separator: ",")[1].trimmingCharacters(in: .whitespaces)
                .prefix(while: { $0.isNumber })), (0...5).contains(count),
              status == (count == 0 ? 2 : 0) else { return nil }
        if count == 0 { return Self(received: 0, average: nil) }
        guard let timing = lines.first(where: { $0.contains("min/avg/max") }),
              let values = timing.components(separatedBy: " = ").last?.split(separator: "/"),
              values.count >= 3, let avg = Double(values[1]), avg.isFinite, avg >= 0 else { return nil }
        return Self(received: count, average: avg)
    }
}

final class GatewayTest {
    static func validAddress(_ address: String) -> Bool {
        var ip = in_addr()
        guard !address.utf8.contains(0), inet_pton(AF_INET, address, &ip) == 1 else { return false }
        let first = UInt32(bigEndian: ip.s_addr) >> 24
        return (1...223).contains(first) && first != 127
    }

    // Only the system-provided gateway can be selected by the app. Tests use loopback.
    static func process(_ address: String, output: Pipe) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/ping")
        process.arguments = ["-n", "-q", "-c", "5", "-t", "8", address]
        process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        return process
    }

    private var running: Process?
    private let route: () -> (String?, String?)
    private let makeProcess: (String, Pipe) -> Process

    init(route: @escaping () -> (String?, String?) = LinkDetails.route,
         makeProcess: @escaping (String, Pipe) -> Process = GatewayTest.process) {
        self.route = route
        self.makeProcess = makeProcess
    }

    func cancel() {
        let task = running
        running = nil
        if let task, task.isRunning { task.terminate() }
    }

    func start(snapshot: LinkDetails, completion: @escaping (ProbeResult?, Bool) -> Void) {
        guard running == nil, let ip = snapshot.gateway, Self.validAddress(ip),
              route() == (snapshot.primary, ip) else { completion(nil, true); return }
        let pipe = Pipe()
        let task = makeProcess(ip, pipe)
        let currentRoute = route
        task.terminationHandler = { [weak self] finished in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let result = ProbeResult.parse(String(decoding: data, as: UTF8.self), status: finished.terminationStatus)
            let changed = currentRoute() != (snapshot.primary, ip)
            DispatchQueue.main.async {
                guard let self, self.running === finished else { return }
                self.running = nil
                completion(changed ? nil : result, changed)
            }
        }
        running = task
        do { try task.run() } catch { running = nil; completion(nil, false) }
    }

    deinit { cancel() }
}
