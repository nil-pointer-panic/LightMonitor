import Foundation

private struct CheckFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CheckFailure(message: message) }
}

@main
struct CheckMonitoring {
    static func main() throws {
        try checkCPUFreshness()
        try checkUninstallInventory()
        print("CPU cache expiry, inventory caching, delayed uninstall confirmation and reinstall passed.")
    }

    private static func checkCPUFreshness() throws {
        let now = ContinuousClock.now
        let snapshot = CPURankingSnapshot(apps: [AppUsage(path: "/Applications/Test.app", bytes: 1024, cpuPercent: 10)], sampledAt: now)
        let fresh = snapshot.freshApps(at: now.advanced(by: .seconds(4)))?.first
        try expect(fresh?.cpuPercent == 10 && fresh?.bytes == 1024, "Recent CPU and memory readings should remain visible")
        try expect(snapshot.freshApps(at: now.advanced(by: .seconds(6))) == nil, "Expired CPU ranking must not be displayed")
    }

    private static func checkUninstallInventory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let otherApps = root.appendingPathComponent("UserApplications", isDirectory: true)
        let trash = root.appendingPathComponent(".Trash", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let app = apps.appendingPathComponent("Example.app", isDirectory: true)
        let removed = trash.appendingPathComponent("Example.app", isDirectory: true)
        let bundleID = "org.lightmonitor.test.app"
        let residue = library.appendingPathComponent("Caches/" + bundleID, isDirectory: true)
        for url in [app, trash, residue] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }

        var bundleReads = 0
        let monitor = UninstallMonitor(roots: [apps, otherApps], library: library, lookup: { _ in [] }, readBundleID: { _ in
            bundleReads += 1
            return bundleID
        })
        try expect(try monitor.scan(now: 0).isEmpty && bundleReads == 1, "Initial inventory must tolerate a missing Applications folder")
        try expect(try monitor.scan(now: 8).isEmpty && bundleReads == 1, "Unchanged folders must not reopen bundle metadata")
        try expect(try monitor.scan(now: 120).isEmpty && bundleReads == 2, "A periodic inventory must catch in-place bundle edits")

        try fm.moveItem(at: app, to: removed)
        try expect(try monitor.scan(now: 128).isEmpty, "A missing app must not prompt immediately")
        try fm.moveItem(at: removed, to: app)
        try expect(try monitor.scan(now: 152).isEmpty && bundleReads == 3, "Restoring the app must cancel the pending uninstall")

        try fm.moveItem(at: app, to: removed)
        try expect(try monitor.scan(now: 160).isEmpty, "A newly missing app must restart the confirmation delay")
        try expect(try monitor.scan(now: 176).isEmpty, "The confirmation must not fire before the delay")
        let confirmed = try monitor.scan(now: 184)
        try expect(confirmed.count == 1 && confirmed.first?.app.id == bundleID, "A stable removal should enqueue exactly one review")
        try expect(confirmed.first?.files.count == 1, "Only matching residual files should be included")
        try expect(try monitor.scan(now: 192).isEmpty, "An already processed disappearance must not enqueue duplicate reviews")
    }
}
