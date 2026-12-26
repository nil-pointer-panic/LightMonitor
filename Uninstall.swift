import AppKit

struct Installed {
    let id: String
    let name: String
    let url: URL
    let reference: NSURL?
}

struct Residue: Identifiable, Hashable {
    let url: URL
    let device: dev_t
    let inode: ino_t
    var id: URL { url }
}

struct Review: Identifiable {
    let app: Installed
    var files: [Residue]
    var id: String { app.id }
}

final class UninstallMonitor {
    let roots: [URL]
    let library: URL
    let lookup: (String) -> [URL]
    private let fm = FileManager.default
    private var previous: [String: Installed] = [:]
    // A nil deadline means the grace period elapsed but the app is still running.
    private var missing: [String: (app: Installed, confirmAt: TimeInterval?)] = [:]
    private let confirmationDelay: TimeInterval
    fileprivate let isRunning: (String) -> Bool
    var nextConfirmation: TimeInterval? { missing.values.compactMap { $0.confirmAt }.min() }
    var waitingForExit: Set<String> { Set(missing.compactMap { $0.value.confirmAt == nil ? $0.key : nil }) }
    private(set) var incompletePlists: [URL] = []

    init(roots: [URL] = [URL(fileURLWithPath: "/Applications"),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")],
         library: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
         confirmationDelay: TimeInterval = 20,
         isRunning: @escaping (String) -> Bool = { id in
             NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
         },
         lookup: @escaping (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }) {
        self.roots = roots
        self.library = library.resolvingSymlinksInPath()
        self.lookup = lookup
        self.isRunning = isRunning
        self.confirmationDelay = confirmationDelay
    }

    func inventory() throws -> [String: Installed] {
        incompletePlists.removeAll(keepingCapacity: true)
        var apps: [String: Installed] = [:]
        for root in roots {
            let urls: [URL]
            do {
                urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                continue
            }
            for url in urls where url.pathExtension.lowercased() == "app" {
                let plist = url.appendingPathComponent("Contents/Info.plist")
                guard let info = NSDictionary(contentsOf: plist) else {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                        incompletePlists.append(plist)
                    }
                    continue
                }
                guard let id = info["CFBundleIdentifier"] as? String,
                      Self.validID(id) else { continue }
                apps[id] = Installed(id: id, name: url.deletingPathExtension().lastPathComponent,
                                     url: url, reference: (url as NSURL).fileReferenceURL() as NSURL?)
            }
        }
        return apps
    }

    private static func validID(_ id: String) -> Bool {
        id.contains(".") && !id.lowercased().hasPrefix("com.apple.") &&
        id.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }
    }

    func stillInstalled(_ app: Installed, inventory: [String: Installed]) -> Bool {
        if inventory[app.id] != nil || fm.fileExists(atPath: app.url.path) { return true }
        var urls = lookup(app.id)
        if let resolved = app.reference?.filePathURL { urls.append(resolved) }
        return urls.contains {
            let path = $0.resolvingSymlinksInPath()
            return !path.pathComponents.contains(".Trash") && !path.pathComponents.contains(".Trashes") && fm.fileExists(atPath: path.path)
        }
    }

    func scan(now: TimeInterval) throws -> [Review] {
        let current = try inventory()
        for (id, app) in previous where current[id] == nil { missing[id] = (app, now + confirmationDelay) }
        previous = current
        var reviews: [Review] = []
        for (id, item) in missing {
            if current[id] != nil { missing.removeValue(forKey: id); continue }
            if let due = item.confirmAt, now < due { continue }
            if isRunning(id) {
                missing[id] = (item.app, nil)
                continue
            }
            missing.removeValue(forKey: id)
            guard !stillInstalled(item.app, inventory: current) else { continue }
            let files = candidates(for: id)
            if !files.isEmpty { reviews.append(Review(app: item.app, files: files)) }
        }
        return reviews
    }

    func candidates(for id: String) -> [Residue] {
        guard Self.validID(id) else { return [] }
        let locations = [("Caches", id), ("Preferences", id + ".plist"), ("Application Support", id),
                         ("Logs", id), ("HTTPStorages", id), ("HTTPStorages", id + ".binarycookies"),
                         ("Saved Application State", id + ".savedState"), ("WebKit", id),
                         ("Containers", id), ("Application Scripts", id), ("Cookies", id + ".binarycookies")]
        return locations.compactMap { folder, name in
            let url = library.appendingPathComponent(folder).appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK,
                  url.resolvingSymlinksInPath().path == url.path else { return nil }
            return Residue(url: url, device: info.st_dev, inode: info.st_ino)
        }
    }

    func trash(_ selected: [Residue], from app: Installed) throws -> [Residue: String] {
        guard !isRunning(app.id) else {
            throw NSError(domain: "Uninstall", code: 2, userInfo: [NSLocalizedDescriptionKey: "应用仍在运行，请退出后再清理。"])
        }
        guard !stillInstalled(app, inventory: try inventory()) else {
            throw NSError(domain: "Uninstall", code: 1, userInfo: [NSLocalizedDescriptionKey: "检测到应用仍然存在，本次清理已取消。"])
        }
        let available = Set(candidates(for: app.id))
        var failures: [Residue: String] = [:]
        for file in selected {
            guard available.contains(file) else {
                failures[file] = "\(file.url.path) 已变动，已跳过。"
                continue
            }
            do { try fm.trashItem(at: file.url, resultingItemURL: nil) }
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
