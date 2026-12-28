import Foundation
import Combine
import AppKit

struct ReleaseVersion: Comparable {
    let parts: [Int]

    init?(_ value: String) {
        let version = value.hasPrefix("v") ? String(value.dropFirst()) : value
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count),
              fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = fields.compactMap { Int($0) }
        guard numbers.count == fields.count else { return nil }
        parts = numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }
}

struct GitHubReleaseAsset: Codable {
    let name: String
    let size: Int
}

struct GitHubRelease: Codable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [GitHubReleaseAsset]

    var officialVersion: ReleaseVersion? {
        guard !draft, !prerelease,
              tag_name.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return ReleaseVersion(tag_name)
    }
}

enum ReleaseLookup {
    static let endpoint = "/repos/nil-pointer-panic/LightMonitor/releases/latest"

    // Finder-launched apps usually lack Homebrew's PATH. Let gh handle credentials.
    static func viaCLI(paths: [String] = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]) -> GitHubRelease? {
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["api", "--hostname", "github.com", endpoint]
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_DEBUG"] = nil
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        do { try process.run() } catch { return nil }
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
              release.officialVersion != nil else { return nil }
        return release
    }

    struct HTTPFailure: Error { let status: Int }

    static func latest(cli: @escaping @Sendable () -> GitHubRelease? = { viaCLI() },
                       session: URLSession = .shared) async throws -> GitHubRelease {
        if let release = await Task.detached(priority: .utility, operation: cli).value {
            return release
        }
        var request = URLRequest(url: URL(string: "https://api.github.com" + endpoint)!)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("LightMonitor", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw HTTPFailure(status: http.statusCode) }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }
}

private struct AvailableUpdate {
    let version: String
    let archiveURL: URL
    let signatureURL: URL
    let archiveSize: Int
    let publicKey: Data
}

@MainActor
final class UpdateChecker: ObservableObject {
    @Published private(set) var checking = false
    @Published private(set) var installing = false
    @Published private(set) var canInstall = false
    @Published private(set) var message = ""
    @Published private(set) var noticeTag: String?
    @Published private(set) var downloadURL: URL?
    private var available: AvailableUpdate?
    private var statusTimer: Task<Void, Never>?
    private let defaults: UserDefaults
    private static let cachedNoticeKey = "cachedUpdateNotice"
    private static let dismissedTagKey = "dismissedUpdateNoticeTag"

    let installedVersionText = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.cachedNoticeKey),
           let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
           let candidate = release.officialVersion,
           let current = installedVersionText.flatMap(ReleaseVersion.init),
           candidate > current, shouldShowNotice(for: candidate) {
            showNotice(for: release)
        } else {
            defaults.removeObject(forKey: Self.cachedNoticeKey)
        }
    }

    private func shouldShowNotice(for version: ReleaseVersion) -> Bool {
        guard let dismissed = defaults.string(forKey: Self.dismissedTagKey).flatMap(ReleaseVersion.init) else { return true }
        return version > dismissed
    }

    private func showNotice(for release: GitHubRelease) {
        noticeTag = release.tag_name
        downloadURL = URL(string: "https://github.com/nil-pointer-panic/LightMonitor/releases/tag/" + release.tag_name)
        available = signedUpdate(release)
        canInstall = available != nil
        if let data = try? JSONEncoder().encode(release) {
            defaults.set(data, forKey: Self.cachedNoticeKey)
        }
    }

    private func clearNotice() {
        noticeTag = nil
        downloadURL = nil
        canInstall = false
        available = nil
        defaults.removeObject(forKey: Self.cachedNoticeKey)
    }

    func dismissNotice() {
        guard !installing, let tag = noticeTag else { return }
        defaults.set(tag, forKey: Self.dismissedTagKey)
        clearNotice()
        statusTimer?.cancel()
        message = ""
    }

    private func briefStatus(_ text: String) {
        message = text
        statusTimer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) }
            catch { return }
            self?.message = ""
        }
    }

    func check() {
        guard !checking, !installing else { return }
        statusTimer?.cancel()
        checking = true
        message = ""
        Task { [self] in
            defer { checking = false }
            do {
                let release = try await ReleaseLookup.latest()
                guard let latest = release.officialVersion,
                      let currentText = installedVersionText, let current = ReleaseVersion(currentText) else {
                    message = "版本信息无法识别，请稍后重试"
                    return
                }
                if latest > current {
                    if shouldShowNotice(for: latest) {
                        showNotice(for: release)
                    } else {
                        clearNotice()
                        briefStatus("发现新版 " + release.tag_name + "，已关闭提示")
                    }
                } else {
                    clearNotice()
                    briefStatus("当前已是最新版本（" + currentText + "）")
                }
            } catch let error as ReleaseLookup.HTTPFailure {
                switch error.status {
                case 404: message = "GitHub 暂无正式版本，可前往官网下载"
                case 403, 429: message = "检查受限，请稍后重试或前往官网下载"
                default: message = "检查失败，请稍后重试或前往官网下载"
                }
            } catch {
                message = "检查失败，请检查网络或前往官网下载"
            }
        }
    }

    private func signedUpdate(_ release: GitHubRelease) -> AvailableUpdate? {
        guard let key = UpdateInstaller.publicKey(), UpdateInstaller.canInstallHere() else { return nil }
        let version = String(release.tag_name.dropFirst())
        let name = "LightMonitor-\(version)-macOS-arm64.zip"
        let signatureName = name + ".sig"
        guard let archive = release.assets.first(where: { $0.name == name }),
              archive.size > 0, archive.size <= UpdateSignature.maxArchiveBytes,
              release.assets.contains(where: { $0.name == signatureName && $0.size == 64 }) else { return nil }
        let base = URL(string: "https://github.com/nil-pointer-panic/LightMonitor/releases/download/" + release.tag_name + "/")!
        return AvailableUpdate(version: version, archiveURL: base.appendingPathComponent(name),
                               signatureURL: base.appendingPathComponent(signatureName),
                               archiveSize: archive.size, publicKey: key)
    }

    func install() {
        guard !installing, !checking, let update = available else { return }
        installing = true
        canInstall = false
        message = "正在下载更新…"
        Task { [self] in
            defer { installing = false }
            do {
                let signatureFile = try await download(update.signatureURL, size: 64)
                defer { try? FileManager.default.removeItem(at: signatureFile) }
                let signature = try Data(contentsOf: signatureFile)
                let archive = try await download(update.archiveURL, size: update.archiveSize)
                defer { try? FileManager.default.removeItem(at: archive) }

                message = "正在验证更新…"
                let target = Bundle.main.bundleURL.standardizedFileURL
                let prepared = try await Task.detached(priority: .utility) {
                    try UpdateInstaller.prepare(archive: archive, signature: signature,
                                                publicKey: update.publicKey, version: update.version, target: target)
                }.value
                message = "正在安装更新，即将重启…"
                try UpdateInstaller.launch(prepared)
                NSApplication.shared.terminate(nil)
            } catch {
                if let error = error as? UpdateInstallError {
                    message = error.localizedDescription
                    if case .signature = error { downloadURL = nil }
                } else {
                    message = "更新失败，请手动更新"
                }
                available = nil
            }
        }
    }

    private func download(_ url: URL, size: Int) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue("LightMonitor", forHTTPHeaderField: "User-Agent")
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https",
              (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size else {
            throw UpdateInstallError.download
        }
        let saved = FileManager.default.temporaryDirectory.appendingPathComponent("lightmonitor-" + UUID().uuidString)
        try FileManager.default.moveItem(at: temporary, to: saved)
        return saved
    }
}
