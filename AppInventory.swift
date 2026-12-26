import AppKit
import Security

// Keep the identity and change time, not just the path. Replacement, edits in
// place and changes to a directory's immediate entries invalidate a snapshot.
struct FileStamp: Hashable {
    let device: dev_t
    let inode: ino_t
    let seconds: Int
    let nanoseconds: Int
    let size: off_t
    let owner: uid_t
    let links: nlink_t
    let type: mode_t

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        seconds = info.st_ctimespec.tv_sec
        nanoseconds = info.st_ctimespec.tv_nsec
        size = info.st_size
        owner = info.st_uid
        links = info.st_nlink
        type = info.st_mode & S_IFMT
    }
}

struct BundleOwner {
    let id: String
    var fileStem: String?

    static func validID(_ id: String) -> Bool {
        id.utf8.count <= 220 && id.contains(".") && !id.lowercased().hasPrefix("com.apple.") &&
        id.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
        }
    }

    // A renamed .app or localized display name alone must never nominate a file.
    static func stem(id: String, executable: String?, name: String?) -> String? {
        guard let value = executable, value == name, let leaf = id.split(separator: ".").last,
              leaf.count >= 4, value.count >= 5, value.utf8.count <= 180,
              value.hasSuffix(leaf), !value.hasPrefix("."),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              value.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/:\\"))) == nil
        else { return nil }
        return value
    }
}

struct Installed {
    var owner: BundleOwner
    var helpers: [BundleOwner]
    let url: URL
    let reference: NSURL?
    var sharedHelpers = Set<String>()
    var id: String { owner.id }
    var name: String { url.deletingPathExtension().lastPathComponent }

    mutating func excludeShared(identifiers: Set<String>, names: Set<String>) {
        for helper in helpers where identifiers.contains(helper.id.lowercased()) {
            sharedHelpers.insert(helper.id)
        }
        guard !names.isEmpty else { return }
        if let stem = owner.fileStem, names.contains(stem.lowercased()) { owner.fileStem = nil }
        for i in helpers.indices {
            if let stem = helpers[i].fileStem, names.contains(stem.lowercased()) { helpers[i].fileStem = nil }
        }
    }
}

// A bounded, in-memory snapshot of an app before it disappears. No need to
// examine the Trash or walk a user's Library when an uninstall is detected.
final class AppInventory {
    typealias TeamLookup = (URL, String) -> String?
    private let team: TeamLookup
    private let fm = FileManager.default

    private struct Entry {
        var app: Installed?
        let stamps: [(URL, FileStamp?)]
        let identifiers: Set<String>
        let names: Set<String>
    }

    private var cache: [URL: Entry] = [:]
    private(set) var incompletePlists: [URL] = []
    private(set) var identifiers = Set<String>()
    private(set) var names = Set<String>()

    init(team: @escaping TeamLookup = AppInventory.signingTeam) { self.team = team }

    // Only inspect local signature metadata for possible app/helper pairs.
    // Don't hash every executable and resource or start a network evaluation.
    static func signingTeam(at url: URL, id: String) -> String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        let flags: SecCSFlags = [.noNetworkAccess, SecCSFlags(rawValue: kSecCSBasicValidateOnly)]
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any], fields[kSecCodeInfoIdentifier as String] as? String == id,
              let team = fields[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty else { return nil }
        return team
    }

    func read(roots: [URL]) throws -> [String: Installed] {
        var next: [URL: Entry] = [:]
        var apps: [String: Installed] = [:]
        var pending = [URL]()
        var ids = Set<String>(), aliases = Set<String>()
        var sharedIDs = Set<String>(), sharedNames = Set<String>()
        for root in roots {
            let urls: [URL]
            do {
                urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                continue
            }
            for url in urls where url.pathExtension.lowercased() == "app" {
                let entry: Entry
                if let old = cache[url], old.stamps.allSatisfy({ FileStamp($0.0) == $0.1 }) {
                    entry = old
                } else if let fresh = load(url, pending: &pending) {
                    entry = fresh
                } else {
                    let name = url.deletingPathExtension().lastPathComponent.lowercased()
                    if !aliases.insert(name).inserted { sharedNames.insert(name) }
                    continue
                }
                next[url] = entry
                sharedIDs.formUnion(ids.intersection(entry.identifiers))
                sharedNames.formUnion(aliases.intersection(entry.names))
                ids.formUnion(entry.identifiers)
                aliases.formUnion(entry.names)
            }
        }
        // Remember ambiguities for the lifetime of this bundle snapshot. If
        // both apps disappear together (or seconds apart), neither can claim
        // a shared helper or filename. Standalone apps keep their own ID.
        for (url, entry) in next {
            guard var app = entry.app else { continue }
            if !sharedIDs.isEmpty || !sharedNames.isEmpty {
                app.excludeShared(identifiers: sharedIDs, names: sharedNames)
                next[url]?.app = app
            }
            apps[app.id] = app
        }
        cache = next
        incompletePlists = pending
        identifiers = ids
        names = aliases
        return apps
    }

    private func load(_ url: URL, pending: inout [URL]) -> Entry? {
        guard let folder = FileStamp(url), folder.type == S_IFDIR else { return nil }
        var stamps: [(URL, FileStamp?)] = [(url, folder)]
        var ids = Set<String>()
        var aliases: Set<String> = [url.deletingPathExtension().lastPathComponent.lowercased()]
        func snapshot(_ item: URL) -> FileStamp? {
            let stamp = FileStamp(item)
            stamps.append((item, stamp))
            return stamp
        }
        func owner(_ bundle: URL, main: Bool) -> BundleOwner? {
            let plist = bundle.appendingPathComponent("Contents/Info.plist")
            let contents = snapshot(bundle.appendingPathComponent("Contents"))
            guard contents?.type == S_IFDIR else {
                if main && contents == nil { pending.append(plist) }
                return nil
            }
            guard let stamp = snapshot(plist) else {
                if main { pending.append(plist) }
                return nil
            }
            guard stamp.type == S_IFREG, stamp.size <= 2 * 1024 * 1024 else { return nil }
            guard let info = NSDictionary(contentsOf: plist) else {
                if main { pending.append(plist) }
                return nil
            }
            let name = info["CFBundleName"] as? String
            let executable = info["CFBundleExecutable"] as? String
            for value in [name, executable, info["CFBundleDisplayName"] as? String].compactMap({ $0 }) {
                aliases.insert(value.lowercased())
            }
            guard let id = info["CFBundleIdentifier"] as? String, BundleOwner.validID(id) else { return nil }
            ids.insert(id.lowercased())
            return BundleOwner(id: id, fileStem: BundleOwner.stem(id: id, executable: executable, name: name))
        }
        let pendingCount = pending.count
        guard let primary = owner(url, main: true) else {
            // An excluded app (for example a system app) still owns its names.
            if pending.count != pendingCount { return nil }
            return Entry(app: nil, stamps: stamps, identifiers: ids, names: aliases)
        }
        var helpers = [BundleOwner]()
        var seen: Set<String> = [primary.id.lowercased()]
        lazy var mainTeam = team(url, primary.id)
        let contents = url.appendingPathComponent("Contents")
        var locations = ["Frameworks", "Helpers"]
        if snapshot(contents.appendingPathComponent("Library"))?.type == S_IFDIR {
            locations.append("Library/LoginItems")
        }
        for path in locations {
            let directory = contents.appendingPathComponent(path)
            guard snapshot(directory)?.type == S_IFDIR,
                  let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { continue }
            for child in items where child.pathExtension.lowercased() == "app" {
                guard snapshot(child)?.type == S_IFDIR else { continue }
                aliases.insert(child.deletingPathExtension().lastPathComponent.lowercased())
                guard let component = owner(child, main: false), component.id.hasPrefix(primary.id),
                      seen.insert(component.id.lowercased()).inserted else { continue }
                let suffix = component.id.dropFirst(primary.id.count)
                guard suffix.hasPrefix(".") || ["Monitor", "Update", "Updater", "Helper", "Agent", "Launcher", "LoginItem"].contains(suffix),
                      let mainTeam, team(child, component.id) == mainTeam else { continue }
                helpers.append(component)
            }
        }
        let app = Installed(owner: primary, helpers: helpers.sorted { $0.id < $1.id }, url: url,
                            reference: (url as NSURL).fileReferenceURL() as NSURL?)
        return Entry(app: app, stamps: stamps, identifiers: ids, names: aliases)
    }
}
