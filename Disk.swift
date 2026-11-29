import Foundation

struct VolumeUsage: Codable {
    let total: Int64
    let free: Int64
    var used: Int64 { total - free }

    static func read() -> VolumeUsage? {
        let url = FileManager.default.homeDirectoryForCurrentUser
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity,
              total > 0, free >= 0, free <= total else { return nil }
        return VolumeUsage(total: Int64(total), free: Int64(free))
    }
}

enum CapacityInterval: Int, CaseIterable {
    case hourly = 1, halfDay = 12, daily = 24, manual = 0
    var title: String { self == .manual ? "仅手动" : "\(rawValue) 小时" }
}

struct CapacitySnapshot: Codable {
    let usage: VolumeUsage
    let date: Date

    func nextUpdate(for interval: CapacityInterval) -> Date? {
        guard interval != .manual else { return nil }
        return date.addingTimeInterval(Double(interval.rawValue) * 3600)
    }
}

struct DiskApp: Identifiable {
    let url: URL
    let bytes: Int64?
    let partial: Bool
    var id: URL { url }
}

enum DiskScan {
    static func applications() -> [URL] {
        let roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var result = Set<URL>()
        for root in roots {
            guard let contents = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in contents where url.pathExtension.lowercased() == "app" {
                contents.skipDescendants()
                let resource = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if resource?.isDirectory == true, resource?.isSymbolicLink == false {
                    result.insert(url.standardizedFileURL)
                }
            }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func measure(_ url: URL) -> DiskApp {
        let du = Process()
        let pipe = Pipe()
        du.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        du.arguments = ["-skx", url.path]
        du.standardOutput = pipe
        du.standardError = FileHandle.nullDevice
        do {
            try du.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            du.waitUntilExit()
            let kib = String(decoding: data, as: UTF8.self).split(whereSeparator: { $0.isWhitespace }).first.flatMap { Int64($0) }
            return DiskApp(url: url, bytes: kib.map { $0 * 1024 }, partial: du.terminationStatus != 0)
        } catch { return DiskApp(url: url, bytes: nil, partial: true) }
    }
}
