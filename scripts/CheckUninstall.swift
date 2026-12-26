import AppKit

extension MonitorChecks {
    // Real directory changes, but no real application, user Library or system Trash.
    static func checkResidueMatches() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let apps = root.appendingPathComponent("Applications")
        let library = root.appendingPathComponent("Library")
        let bin = root.appendingPathComponent(".Trash")
        let app = apps.appendingPathComponent("Team Orbit.app")
        let id = "org.example.Orbit"
        let login = id + "Monitor", updater = id + "Update"
        let moved = bin.appendingPathComponent(app.lastPathComponent)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func bundle(_ url: URL, _ identifier: String, _ name: String) throws {
            let contents = url.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": identifier, "CFBundleName": name, "CFBundleExecutable": name
            ], format: .binary, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
        }
        func file(_ name: String) throws {
            let url = library.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        try bundle(app, id, "Team Orbit")
        let items = app.appendingPathComponent("Contents/Library/LoginItems")
        let frameworks = app.appendingPathComponent("Contents/Frameworks")
        try bundle(items.appendingPathComponent("OrbitMonitor.app"), login, "OrbitMonitor")
        try bundle(frameworks.appendingPathComponent("OrbitUpdate.app"), updater, "OrbitUpdate")
        try bundle(frameworks.appendingPathComponent("OrbitAgent.app"), id + "Agent", "OrbitAgent")
        try bundle(frameworks.appendingPathComponent("OrbitPlus.app"), id + "Plus", "OrbitPlus")
        try bundle(frameworks.appendingPathComponent("Nested/Hidden.app"), id + ".Hidden", "Hidden")
        try bundle(frameworks.appendingPathComponent("Shared.app"), "org.example.Shared", "Shared")
        let external = root.appendingPathComponent("External.app")
        try bundle(external, id + ".External", "External")
        try fm.createSymbolicLink(at: items.appendingPathComponent("External.app"), withDestinationURL: external)

        let expected = ["Caches/" + id, "HTTPStorages/" + id, "HTTPStorages/" + id + ".binarycookies",
                        "Caches/" + login, "HTTPStorages/" + login, "HTTPStorages/" + login + ".binarycookies",
                        "Preferences/" + updater + ".plist", "Logs/Team Orbit.log", "Logs/OrbitMonitor.log",
                        "Preferences/Team Orbit_packet.dat", "Preferences/OrbitMonitor_packet.dat"]
        for path in expected + ["Caches/" + id + "Agent", "Caches/" + id + "Plus", "Caches/org.example.Shared",
                               "Logs/Team Orbit.log.1", "Logs/Orbit.log", "Logs/Team Orbit Notes.log",
                               "Preferences/Team Orbit.plist", "Caches/" + id + ".Hidden", "Caches/" + id + ".External"] {
            if path.hasPrefix("Caches/") || (path.hasPrefix("HTTPStorages/") && !path.hasSuffix(".binarycookies")) {
                try fm.createDirectory(at: library.appendingPathComponent(path), withIntermediateDirectories: true)
            } else {
                try file(path)
            }
        }
        try file("Containers/" + id)
        try fm.createDirectory(at: library.appendingPathComponent("Preferences/" + id + ".plist"), withIntermediateDirectories: true)
        try fm.createDirectory(at: library.appendingPathComponent("Logs/OrbitUpdate.log"), withIntermediateDirectories: true)
        try fm.linkItem(at: library.appendingPathComponent("Logs/Orbit.log"),
                        to: library.appendingPathComponent("Preferences/OrbitUpdate_packet.dat"))
        try fm.createSymbolicLink(at: library.appendingPathComponent("WebKit"),
                                  withDestinationURL: library.appendingPathComponent("Caches"))

        var signatureReads = 0
        let index = AppInventory { _, identifier in
            signatureReads += 1
            return identifier == id + "Agent" ? "OTHER" : "TEAM"
        }
        var running = Set([login])
        var copies = [String: [URL]]()
        let monitor = UninstallMonitor(roots: [apps], library: library, index: index,
                                       isRunning: { running.contains($0) }, lookup: { copies[$0] ?? [] })
        _ = try monitor.scan(now: 0)
        let initialReads = signatureReads
        precondition(initialReads > 0)
        _ = try monitor.scan(now: 1)
        precondition(signatureReads == initialReads, "Unchanged bundles must reuse helper metadata")
        try fm.moveItem(at: app, to: moved)
        _ = try monitor.scan(now: 2)
        let pending = try monitor.scan(now: 22)
        precondition(pending.isEmpty && monitor.waitingForExit == [login])
        running.removeAll()
        let reviews = try monitor.scan(now: 23)
        precondition(reviews.count == 1)
        let review = reviews[0]
        precondition(review.files.count == 11 && review.bulkSelection.count == 7)
        precondition(review.files.filter { $0.match == .component }.count == 4)
        precondition(Set(review.files.map { $0.url.path }) == Set(expected.map { library.appendingPathComponent($0).path }))
        precondition(review.bulkSelection.allSatisfy { $0.match != .name })
        precondition(BundleOwner.stem(id: id, executable: "../Orbit", name: "../Orbit") == nil)
        precondition(BundleOwner.stem(id: id, executable: "Renamed", name: "Team Orbit") == nil)

        var movedFiles = [URL]()
        func attempt(_ files: [Residue]) throws -> Int {
            try monitor.trash(files, from: review.app) { url in
                precondition(url.path.hasPrefix(library.path + "/"))
                movedFiles.append(url)
                try fm.moveItem(at: url, to: bin.appendingPathComponent(UUID().uuidString))
            }.count
        }
        running.insert(updater)
        do {
            _ = try attempt(review.files)
            preconditionFailure("Relaunched helper must block cleanup")
        } catch { precondition((error as NSError).code == 2) }
        running.removeAll()
        copies[updater] = [external]
        let skippedCopy = try attempt(review.files.filter { $0.ownerID == updater })
        precondition(skippedCopy == 1 && movedFiles.isEmpty)
        let otherTrash = root.appendingPathComponent("Archive/.Trash/Orbit.app")
        try bundle(otherTrash, id, "Team Orbit")
        copies[id] = [otherTrash]
        do {
            _ = try attempt(review.files)
            preconditionFailure("An ordinary folder named .Trash must not hide another installed copy")
        } catch { precondition((error as NSError).code == 1 && movedFiles.isEmpty) }
        copies.removeAll()
        let other = apps.appendingPathComponent("Other.app")
        try bundle(other, "org.other.product", "Team Orbit")
        try bundle(other.appendingPathComponent("Contents/Helpers/Background.app"), login, "Background")
        let shared = review.files.filter { $0.ownerID == login || ($0.match == .name && $0.ownerID == id) }
        let skippedShared = try attempt(shared)
        precondition(shared.count == 7 && skippedShared == shared.count && movedFiles.isEmpty)
        try fm.moveItem(at: other, to: bin.appendingPathComponent("Other.app"))
        let log = review.files.first { $0.url.lastPathComponent == "Team Orbit.log" }!
        let primary = review.files.filter { $0.match == .application }
        let helper = review.files.first { $0.ownerID == login }!
        func checkBatch(_ next: Residue, change: () throws -> Void) throws {
            var calls = [URL]()
            let failed = try monitor.trash([primary[0], next], from: review.app) { path in
                calls.append(path)
                if calls.count == 1 { try change() }
            }
            precondition(calls == [primary[0].url] && failed.count == 1 && failed[next] != nil)
        }
        try checkBatch(primary[1]) { try bundle(other, id, "Team Orbit") }
        try fm.removeItem(at: other)
        try checkBatch(primary[1]) { copies[id] = [external] }
        copies.removeAll()
        try checkBatch(primary[1]) { running.insert(updater) }
        running.removeAll()
        try checkBatch(helper) {
            try bundle(other, "org.other.product", "Other")
            try bundle(other.appendingPathComponent("Contents/Helpers/Worker.app"), login, "Worker")
        }
        try fm.removeItem(at: other)
        try checkBatch(log) { try bundle(other, "com.apple.Example", "Team Orbit") }
        try fm.removeItem(at: other)
        print("Mid-batch reinstall, restored copy, helper relaunch, shared ID and name collision skipped.")
        try Data("modified".utf8).write(to: log.url)
        let changed = try attempt([log])
        precondition(changed == 1 && movedFiles.isEmpty)
        let selected = review.files.first { $0.ownerID == updater }!
        let failures = try attempt([selected])
        precondition(failures == 0 && movedFiles == [selected.url])
        precondition(review.files.filter { fm.fileExists(atPath: $0.url.path) }.count == 10)
        // Replace the next file after a batch has passed its initial validation.
        let batch = Array(review.files.filter { $0.match == .name && $0 != log }.prefix(2))
        var attempted = [URL]()
        let raced = try monitor.trash(batch, from: review.app) { url in
            attempted.append(url)
            try Data("new owner".utf8).write(to: batch[1].url, options: .atomic)
        }
        precondition(attempted == [batch[0].url] && raced.count == 1 && raced[batch[1]] != nil)
        print("Residue checks passed: 3 app, 4 component, 4 name-only. Shared, unrelated, modified and linked files protected.")

        // An app and its separately installed helper disappear within the
        // same grace period. The helper's cache belongs to one review only.
        let standalone = apps.appendingPathComponent("OrbitMonitor.app")
        try fm.moveItem(at: moved, to: app)
        try bundle(standalone, login, "OrbitMonitor")
        try bundle(other, "org.other.Orbit", "Team Orbit")
        try file("Application Support/" + id + "/Documents/user-file")
        try file("Application Scripts/" + login + "/task")
        try file("Saved Application State/" + id + ".savedState/session")
        _ = try monitor.scan(now: 30)
        try fm.moveItem(at: app, to: moved)
        try fm.moveItem(at: other, to: bin.appendingPathComponent("Copy.app"))
        _ = try monitor.scan(now: 31)
        try fm.moveItem(at: standalone, to: bin.appendingPathComponent("Standalone.app"))
        _ = try monitor.scan(now: 32)
        running.insert(login)
        let waiting = try monitor.scan(now: 52)
        precondition(waiting.isEmpty && monitor.waitingForExit == [login])
        running.removeAll()
        let together = try monitor.scan(now: 53)
        let all = together.flatMap(\.files)
        precondition(together.count == 2 && Set(all.map(\.url)).count == all.count)
        precondition(all.allSatisfy { $0.match != .name })
        precondition(together.first { $0.app.id == id }?.files.contains { $0.ownerID == login } == false)
        precondition(together.first { $0.app.id == login }?.bulkSelection.count == 3)
        precondition(all.filter { $0.match == .data }.count == 3)
        precondition(together.flatMap(\.bulkSelection).allSatisfy { $0.match == .application })
        let alias = root.appendingPathComponent("RedirectedLibrary")
        try fm.createSymbolicLink(at: alias, withDestinationURL: library)
        let redirected = UninstallMonitor(roots: [apps], library: alias, lookup: { _ in [] })
        precondition(redirected.candidates(for: id).isEmpty)
        print("Concurrent removals, shared helper exit, sensitive directories and redirected Library protected.")
    }
}
