import AppKit

struct Residue: Identifiable, Hashable {
    enum Match: CaseIterable {
        case application, component, data, name
    }

    let url: URL
    let stamp: FileStamp
    let ownerID: String
    let match: Match
    var id: URL { url }
}

struct Review: Identifiable {
    let id = UUID()
    let app: Installed
    var files: [Residue]
    var bulkSelection: Set<Residue> { Set(files.filter { $0.match == .application || $0.match == .component }) }
}

final class UninstallMonitor {
    let roots: [URL]
    let library: URL
    private let lookup: (String) -> [URL]
    private let fm = FileManager.default
    private let index: AppInventory
    private var previous: [String: Installed] = [:]
    private var missing: [String: (app: Installed, confirmAt: TimeInterval?)] = [:]
    private let confirmationDelay: TimeInterval
    fileprivate let isRunning: (String) -> Bool
    var nextConfirmation: TimeInterval? { missing.values.compactMap { $0.confirmAt }.min() }
    private(set) var waitingForExit = Set<String>()
    var incompletePlists: [URL] { index.incompletePlists }
    var installedIdentifiers: Set<String> { index.identifiers }

    init(roots: [URL] = [URL(fileURLWithPath: "/Applications"),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")],
         library: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
         confirmationDelay: TimeInterval = 20,
         index: AppInventory = AppInventory(),
         isRunning: @escaping (String) -> Bool = { id in
             NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
         },
         lookup: @escaping (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }) {
        self.roots = roots
        // Resolve system aliases in the parent, but never follow a redirected Library.
        self.library = library.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(library.lastPathComponent, isDirectory: true)
        self.lookup = lookup
        self.isRunning = isRunning
        self.confirmationDelay = confirmationDelay
        self.index = index
    }

    func inventory() throws -> [String: Installed] { try index.read(roots: roots) }

    private func existsOutsideTrash(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: path.path) else { return false }
        // A folder named .Trash elsewhere is not evidence of an uninstall.
        let trash = library.deletingLastPathComponent().appendingPathComponent(".Trash")
        if path.path.hasPrefix(trash.path + "/") { return false }
        let parts = path.pathComponents
        return !(parts.count > 5 && parts[1] == "Volumes" && parts[3] == ".Trashes" &&
                 parts[4] == String(getuid()))
    }

    private func stillInstalled(_ app: Installed) -> Bool {
        index.identifiers.contains(app.id.lowercased()) || fm.fileExists(atPath: app.url.path) ||
            lookup(app.id).contains(where: existsOutsideTrash) ||
            app.reference?.filePathURL.map(existsOutsideTrash) == true
    }

    // A separately installed helper, including one embedded in another app,
    // cannot be attributed exclusively to the removed app.
    private func owners(of app: Installed) -> [BundleOwner] {
        [app.owner] + app.helpers.filter {
            !app.sharedHelpers.contains($0.id) && !index.identifiers.contains($0.id.lowercased()) &&
                !lookup($0.id).contains(where: existsOutsideTrash)
        }
    }

    func scan(now: TimeInterval) throws -> [Review] {
        let current = try inventory()
        for (id, app) in previous where current[id] == nil { missing[id] = (app, now + confirmationDelay) }
        previous = current
        waitingForExit.removeAll(keepingCapacity: true)
        var reviews: [Review] = []
        for (id, item) in missing {
            if current[id] != nil { missing.removeValue(forKey: id); continue }
            if let due = item.confirmAt, now < due { continue }
            missing.removeValue(forKey: id)
            guard !stillInstalled(item.app) else { continue }
            let running = ([item.app.owner] + item.app.helpers).map(\.id).filter(isRunning)
            if !running.isEmpty {
                waitingForExit.formUnion(running)
                missing[id] = (item.app, nil)
                continue
            }
            let files = candidates(for: item.app, sources: owners(of: item.app))
            if !files.isEmpty { reviews.append(Review(app: item.app, files: files)) }
        }
        return reviews
    }

    private func candidate(in folder: String, named name: String, type: mode_t,
                           owner: String, match: Residue.Match) -> Residue? {
        let url = library.appendingPathComponent(folder).appendingPathComponent(name)
        guard let stamp = FileStamp(url), stamp.type == type, stamp.owner == getuid(),
              type != S_IFREG || stamp.links == 1,
              url.resolvingSymlinksInPath().path == url.path else { return nil }
        return Residue(url: url, stamp: stamp, ownerID: owner, match: match)
    }

    func candidates(for id: String, match: Residue.Match = .application) -> [Residue] {
        guard BundleOwner.validID(id) else { return [] }
        let locations: [(String, String, mode_t)] = [
            ("Caches", id, S_IFDIR), ("Preferences", id + ".plist", S_IFREG),
            ("Logs", id, S_IFDIR),
            ("HTTPStorages", id, S_IFDIR), ("HTTPStorages", id + ".binarycookies", S_IFREG),
            ("Cookies", id + ".binarycookies", S_IFREG)
        ]
        // These directories can hold documents, scripts or other persistent data.
        // Never include them in a bulk selection, even with an exact identifier.
        let data = [("Application Support", id), ("Containers", id), ("Application Scripts", id),
                    ("Saved Application State", id + ".savedState"), ("WebKit", id)]
        return locations.compactMap { candidate(in: $0.0, named: $0.1, type: $0.2, owner: id, match: match) }
            + data.compactMap { candidate(in: $0.0, named: $0.1, type: S_IFDIR, owner: id, match: .data) }
    }

    private func candidates(for app: Installed, sources: [BundleOwner]) -> [Residue] {
        var files = sources.flatMap { candidates(for: $0.id, match: $0.id == app.id ? .application : .component) }
        let stems = Dictionary(grouping: sources.compactMap(\.fileStem), by: { $0.lowercased() })
        // Only two literal filenames, never a substring search or a directory.
        for owner in sources {
            guard let stem = owner.fileStem, stems[stem.lowercased()]?.count == 1,
                  !index.names.contains(stem.lowercased()) else { continue }
            for (folder, file) in [("Logs", stem + ".log"), ("Preferences", stem + "_packet.dat")] {
                if let item = candidate(in: folder, named: file, type: S_IFREG, owner: owner.id, match: .name) {
                    files.append(item)
                }
            }
        }
        var seen = Set<URL>()
        return files.filter { seen.insert($0.url).inserted }
    }

    private func cleanupOwners(for app: Installed) throws -> [BundleOwner] {
        _ = try inventory()
        guard !stillInstalled(app) else {
            throw NSError(domain: "Uninstall", code: 1, userInfo: [NSLocalizedDescriptionKey: "检测到应用仍然存在，已停止清理。"])
        }
        guard !isRunning(app.id), !app.helpers.contains(where: { isRunning($0.id) }) else {
            throw NSError(domain: "Uninstall", code: 2, userInfo: [NSLocalizedDescriptionKey: "应用或内置组件仍在运行，请退出后再清理。"])
        }
        return owners(of: app)
    }

    func trash(_ selected: [Residue], from app: Installed,
               move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws -> [Residue: String] {
        var sources = try cleanupOwners(for: app)
        let available = Set(candidates(for: app, sources: sources))
        var failures: [Residue: String] = [:]
        for (offset, file) in selected.enumerated() {
            // A previous move can take long enough for a reinstall, a helper
            // restart or a new owner to appear. Keep prior successes on failure.
            if offset > 0 {
                do { sources = try cleanupOwners(for: app) }
                catch {
                    for pending in selected[offset...] { failures[pending] = error.localizedDescription }
                    break
                }
            }
            guard available.contains(file), let owner = sources.first(where: { $0.id == file.ownerID }),
                  file.match != .name || owner.fileStem.map({ !index.names.contains($0.lowercased()) }) == true,
                  file.url.resolvingSymlinksInPath().path == file.url.path,
                  FileStamp(file.url) == file.stamp else {
                failures[file] = "\(file.url.lastPathComponent) 已变动或仍在使用，已跳过。"
                continue
            }
            do { try move(file.url) }
            catch { failures[file] = "\(file.url.path)　\(error.localizedDescription)" }
        }
        return failures
    }
}

// All mutations run on the same serial queue as inventory and trash validation.
// A vnode watch sees changes to the directory itself, not every write inside an app.
final class ApplicationWatcher {
    let monitor: UninstallMonitor
    private let queue: DispatchQueue
    private let receive: ([Review], Bool) -> Void
    private var sources: [DispatchSourceFileSystemObject] = []
    private var bundleSources: [DispatchSourceFileSystemObject] = []
    private var exitObserver: NSObjectProtocol?
    private var observedIDs = Set<String>()
    private var pending: DispatchWorkItem?
    private var deadline: TimeInterval?
    private var needsRebind = true
    private var active = false

    init(monitor: UninstallMonitor, queue: DispatchQueue, receive: @escaping ([Review], Bool) -> Void) {
        self.monitor = monitor
        self.queue = queue
        self.receive = receive
    }

    func start() {
        active = true
        scan()
    }

    func stop() {
        active = false
        pending?.cancel()
        pending = nil
        deadline = nil
        observeExits([])
        clearSources()
    }

    // Only subscribe during an actual pending removal. Do not periodically
    // poll running apps while the user finishes work in an uninstalled app.
    private func observeExits(_ ids: Set<String>) {
        guard ids != observedIDs else { return }
        observedIDs = ids
        let center = NSWorkspace.shared.notificationCenter
        if let exitObserver { center.removeObserver(exitObserver); self.exitObserver = nil }
        guard !ids.isEmpty else { return }
        exitObserver = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                          object: nil, queue: nil) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let id = app?.bundleIdentifier
            if let id, !ids.contains(id) { return }
            self?.queue.async { [weak self] in
                guard let self, self.active, self.observedIDs == ids else { return }
                // The terminated bundle may already be gone. If the notification
                // lacks an identifier, check only the pending apps first.
                if id == nil && ids.allSatisfy(self.monitor.isRunning) { return }
                self.schedule(at: ProcessInfo.processInfo.systemUptime + 0.7)
            }
        }
        // Catch an exit that occurred between the scan and subscribing.
        if ids.contains(where: { !monitor.isRunning($0) }) {
            schedule(at: ProcessInfo.processInfo.systemUptime + 0.7)
        }
    }

    private func clearSources() {
        for source in sources { source.cancel() }
        sources.removeAll()
        clearBundleSources()
        needsRebind = true
    }

    private func clearBundleSources() {
        for source in bundleSources { source.cancel() }
        bundleSources.removeAll()
    }

    // A slow install can create the app, Contents and Info.plist minutes apart.
    // Watch the deepest existing item until metadata becomes readable, then
    // drop that watch. A completed app never needs a recursive watch or poll.
    private func watchIncompleteBundles() {
        clearBundleSources()
        for plist in monitor.incompletePlists {
            let contents = plist.deletingLastPathComponent()
            let paths = [plist, contents, contents.deletingLastPathComponent()]
            let flags = O_EVTONLY | O_CLOEXEC | O_NOFOLLOW
            var descriptor: Int32 = -1
            for path in paths {
                descriptor = open(path.path, flags)
                if descriptor >= 0 { break }
            }
            guard descriptor >= 0 else {
                needsRebind = true
                continue
            }
            let fd = descriptor
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .revoke, .attrib], queue: queue)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                guard let self, self.active else { return }
                self.schedule(at: ProcessInfo.processInfo.systemUptime + 0.7)
            }
            bundleSources.append(source)
            source.resume()
            // Installation may have completed between inventory and registration.
            if NSDictionary(contentsOf: plist) != nil {
                schedule(at: ProcessInfo.processInfo.systemUptime + 0.7)
            }
        }
    }

    private func bind(_ root: URL) -> Bool {
        // ~/Applications need not exist yet. Watch its parent until it appears.
        var fd = open(root.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        let waitingForRoot = fd < 0 && errno == ENOENT
        if waitingForRoot {
            fd = open(root.deletingLastPathComponent().path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard fd >= 0 else { return false }
        let descriptor = fd
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename, .revoke], queue: queue)
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [weak self] in
            guard let self, self.active else { return }
            let invalid = !source.data.intersection([.delete, .rename, .revoke]).isEmpty
            if waitingForRoot, !invalid, !FileManager.default.fileExists(atPath: root.path) { return }
            if waitingForRoot || invalid { self.needsRebind = true }
            self.schedule(at: ProcessInfo.processInfo.systemUptime + 0.7)
        }
        sources.append(source)
        source.resume()
        if waitingForRoot && FileManager.default.fileExists(atPath: root.path) {
            // The directory appeared between opening the parent and arming it.
            source.cancel()
            return false
        }
        return true
    }

    // Never postpone an existing confirmation when more directory events arrive.
    private func schedule(at time: TimeInterval) {
        if let deadline, deadline <= time { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        pending = work
        deadline = time
        queue.asyncAfter(deadline: .now() + max(0.01, time - ProcessInfo.processInfo.systemUptime), execute: work)
    }

    private func scan() {
        guard active else { return }
        pending = nil
        deadline = nil
        if needsRebind {
            clearSources()
            needsRebind = false
            for root in monitor.roots where !bind(root) { needsRebind = true }
        }
        let now = ProcessInfo.processInfo.systemUptime
        do {
            let found = try monitor.scan(now: now)
            if let due = monitor.nextConfirmation { schedule(at: due) }
            observeExits(monitor.waitingForExit)
            watchIncompleteBundles()
            receive(found, needsRebind)
        } catch {
            receive([], true)
            schedule(at: now + 60)
        }
        if needsRebind { schedule(at: now + 60) }
    }
}
