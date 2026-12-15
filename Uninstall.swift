import AppKit
import Darwin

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
    private struct RootStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private static let inventoryFallback: TimeInterval = 120
    private static let confirmationDelay: TimeInterval = 20

    let roots: [URL]
    let library: URL
    let lookup: (String) -> [URL]
    private let fm = FileManager.default
    private let readBundleID: (URL) -> String?
    private var lastInventoryAt: TimeInterval?
    private var rootStamps: [RootStamp?] = []
    private var previous: [String: Installed] = [:]
    private var missing: [String: (app: Installed, since: TimeInterval)] = [:]

    init(roots: [URL] = [URL(fileURLWithPath: "/Applications"),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")],
         library: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library"),
         lookup: @escaping (String) -> [URL] = { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) },
         readBundleID: @escaping (URL) -> String? = {
             NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String
         }) {
        self.roots = roots
        self.library = library.resolvingSymlinksInPath()
        self.lookup = lookup
        self.readBundleID = readBundleID
    }

    private func stamp(_ root: URL) throws -> RootStamp? {
        var info = stat()
        guard fstatat(AT_FDCWD, root.path, &info, 0) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: root.path])
        }
        return RootStamp(device: info.st_dev, inode: info.st_ino,
                         modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                         changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }

    func inventory() throws -> [String: Installed] {
        var apps: [String: Installed] = [:]
        for root in roots {
            let urls: [URL]
            do {
                urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                    [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
                continue
            }
            for url in urls where url.pathExtension.lowercased() == "app" {
                guard let id = readBundleID(url), Self.validID(id) else { continue }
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
        // Compare directory metadata every tick, not every bundle's Info.plist.
        // Sampling it before the inventory also detects changes during a scan next time.
        let stamps = try roots.map(stamp)
        let confirmationDue = missing.values.contains { now - $0.since >= Self.confirmationDelay }
        let fallbackDue = lastInventoryAt.map { now - $0 >= Self.inventoryFallback } ?? true
        guard stamps != rootStamps || confirmationDue || fallbackDue else { return [] }
        let current = try inventory()
        lastInventoryAt = now
        rootStamps = stamps
        for (id, app) in previous where current[id] == nil { missing[id] = (app, now) }
        previous = current
        var reviews: [Review] = []
        for (id, item) in missing {
            if current[id] != nil { missing.removeValue(forKey: id); continue }
            guard now - item.since >= Self.confirmationDelay else { continue }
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
