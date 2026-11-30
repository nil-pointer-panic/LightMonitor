import Foundation
import Combine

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

struct GitHubRelease: Decodable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
}

@MainActor
final class UpdateChecker: ObservableObject {
    @Published private(set) var checking = false
    @Published private(set) var message = ""
    @Published private(set) var downloadURL: URL?
    private var dismissal: Task<Void, Never>?

    func check() {
        guard !checking else { return }
        dismissal?.cancel()
        checking = true
        message = ""
        downloadURL = nil
        Task { [self] in
            defer { checking = false }
            do {
                var request = URLRequest(url: URL(string: "https://api.github.com/repos/nil-pointer-panic/LightMonitor/releases/latest")!)
                request.timeoutInterval = 15
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("LightMonitor", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                guard http.statusCode == 200 else {
                    if http.statusCode == 404 { message = "GitHub 暂无正式版本" }
                    else if http.statusCode == 403 || http.statusCode == 429 { message = "检查过于频繁，请稍后重试" }
                    else { message = "检查失败，请稍后重试" }
                    return
                }
                let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                guard !release.draft, !release.prerelease,
                      let latest = ReleaseVersion(release.tag_name),
                      let currentText = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                      let current = ReleaseVersion(currentText) else {
                    message = "版本信息无法识别，请稍后重试"
                    return
                }
                if latest > current {
                    message = "发现新版本 " + release.tag_name
                    downloadURL = URL(string: "https://github.com/nil-pointer-panic/LightMonitor/releases/tag/" + release.tag_name)
                } else {
                    message = "当前已是最新版本（" + currentText + "）"
                    dismissal = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: 5_000_000_000) }
                        catch { return }
                        self?.message = ""
                    }
                }
            } catch {
                message = "检查失败，请检查网络后重试"
            }
        }
    }
}
