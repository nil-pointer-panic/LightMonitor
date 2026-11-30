import Foundation
import Darwin

enum UpdateInstallError: LocalizedError {
    case download, signature, archive, bundle, location, permission, helper

    var errorDescription: String? {
        switch self {
        case .download: return "更新下载失败，请手动更新"
        case .signature: return "更新签名验证失败，请勿安装此更新包"
        case .archive: return "无法解压更新包，请手动更新"
        case .bundle: return "更新包版本或应用标识不匹配"
        case .location: return "请将应用放入「应用程序」后再更新"
        case .permission: return "无法写入应用程序目录，请手动更新"
        case .helper: return "无法启动安装程序，请手动更新"
        }
    }
}

struct PreparedUpdate {
    let target: URL
    let stage: URL
    let inode: String
}

enum UpdateInstaller {
    static func publicKey() -> Data? {
        guard let url = Bundle.main.url(forResource: "UpdatePublicKey", withExtension: "txt") else { return nil }
        return try? UpdateSignature.readKey(at: url)
    }

    private static func allowedLocation(_ target: URL) -> Bool {
        let parent = target.deletingLastPathComponent().standardizedFileURL.path
        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true).standardizedFileURL.path
        return target.pathExtension == "app" && (parent == "/Applications" || parent == homeApps)
    }

    static func canInstallHere() -> Bool {
        let target = Bundle.main.bundleURL.standardizedFileURL
        return allowedLocation(target)
            && FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path)
            && (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
    }

    static func prepare(archive: URL, signature: Data, publicKey: Data,
                        version: String, target: URL) throws -> PreparedUpdate {
        let fm = FileManager.default
        guard (try? UpdateSignature.verify(archive: archive, signature: signature, publicKey: publicKey)) == true else {
            throw UpdateInstallError.signature
        }
        guard allowedLocation(target),
              (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
            throw UpdateInstallError.location
        }
        guard let inode = try fm.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber else {
            throw UpdateInstallError.location
        }
        let stage = target.deletingLastPathComponent()
            .appendingPathComponent(".lightmonitor-update-" + UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch { throw UpdateInstallError.permission }

        var prepared = false
        defer { if !prepared { try? fm.removeItem(at: stage) } }
        let unpacked = stage.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: false)
        guard run("/usr/bin/ditto", ["-x", "-k", archive.path, unpacked.path]) else {
            throw UpdateInstallError.archive
        }

        let candidate = unpacked.appendingPathComponent("LightMonitor.app", isDirectory: true)
        let plist = candidate.appendingPathComponent("Contents/Info.plist")
        guard (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              (try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let bytes = try? Data(contentsOf: plist),
              let info = (try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "local.lightmonitor.menu",
              info["CFBundleExecutable"] as? String == "LightMonitor",
              info["CFBundleShortVersionString"] as? String == version else {
            throw UpdateInstallError.bundle
        }
        guard let nextKey = try? UpdateSignature.readKey(at: candidate.appendingPathComponent("Contents/Resources/UpdatePublicKey.txt")),
              nextKey == publicKey,
              run("/usr/bin/codesign", ["--verify", "--strict", "--all-architectures", candidate.path]) else {
            throw UpdateInstallError.signature
        }
        prepared = true
        return PreparedUpdate(target: target, stage: stage, inode: inode.stringValue)
    }

    private static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit(); return process.terminationStatus == 0 }
        catch { return false }
    }

    static func launch(_ update: PreparedUpdate) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", installScript, "lightmonitor-update",
                             String(ProcessInfo.processInfo.processIdentifier),
                             update.target.path, update.stage.path, update.inode]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch {
            try? FileManager.default.removeItem(at: update.stage)
            throw UpdateInstallError.helper
        }
    }

    // Only a private staging directory beside the running app may receive a startup marker.
    static func markLaunchReady() {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--lightmonitor-update-stage"), index + 1 < args.count else { return }
        let stage = URL(fileURLWithPath: args[index + 1], isDirectory: true).standardizedFileURL
        let target = Bundle.main.bundleURL.standardizedFileURL
        let prefix = ".lightmonitor-update-"
        let name = stage.lastPathComponent
        let fm = FileManager.default
        guard allowedLocation(target), name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              stage.deletingLastPathComponent().path == target.deletingLastPathComponent().path,
              let attributes = try? fm.attributesOfItem(atPath: stage.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              fm.fileExists(atPath: stage.appendingPathComponent("previous.app").path) else { return }
        try? Data().write(to: stage.appendingPathComponent("ready"), options: .withoutOverwriting)
    }

    // Arguments are passed separately, never interpolated into shell commands.
    // The original app remains in the private staging directory until startup is acknowledged.
    private static let installScript = #"""
    set -u
    pid="$1"
    target="$2"
    stage="$3"
    inode="$4"
    candidate="$stage/unpacked/LightMonitor.app"
    backup="$stage/previous.app"
    alert() {
        /usr/bin/osascript -e 'on run argv' \
            -e 'display alert "LightMonitor更新" message (item 1 of argv)' \
            -e 'end run' "$1" >/dev/null 2>&1 || true
    }
    cleanup() { /bin/rm -rf "$stage"; }
    recover() {
        if [ ! -e "$target" ] && /bin/mv "$backup" "$target"; then
            cleanup
            /usr/bin/open "$target" || true
            alert "安装失败，已恢复旧版本。"
        else
            alert "安装失败，旧版本仍保存在更新备份目录，请手动恢复。"
            /usr/bin/open "$stage" || true
        fi
        exit 1
    }

    i=0
    while /bin/kill -0 "$pid" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -ge 30 ]; then
            cleanup
            alert "旧版本未退出，已取消安装。"
            exit 1
        fi
        /bin/sleep 1
    done

    if [ ! -d "$target" ] || [ -L "$target" ] ||
        [ "$(/usr/bin/stat -f '%i' "$target")" != "$inode" ] ||
        [ ! -d "$candidate" ]; then
        cleanup
        alert "应用位置发生变化，已取消安装。"
        exit 1
    fi

    if ! /bin/mv "$target" "$backup"; then
        cleanup
        /usr/bin/open "$target" || true
        alert "无法移动旧版本，请手动更新。"
        exit 1
    fi
    if [ -e "$target" ] || ! /bin/mv "$candidate" "$target"; then
        recover
    fi

    if ! /usr/bin/open -n "$target" --args --lightmonitor-update-stage "$stage"; then
        if /bin/mv "$target" "$stage/failed.app"; then recover; fi
        alert "无法打开新版，旧版本仍保存在更新备份目录。"
        /usr/bin/open "$stage" || true
        exit 1
    fi

    i=0
    while [ "$i" -lt 30 ]; do
        if [ -f "$stage/ready" ]; then cleanup; exit 0; fi
        i=$((i + 1))
        /bin/sleep 1
    done
    alert "新版本未确认启动，旧版本已保留，请检查应用或手动恢复。"
    /usr/bin/open "$stage" || true
    """#
}
