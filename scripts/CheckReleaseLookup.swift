import Foundation

private final class AnonymousRelease: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        precondition(request.url?.absoluteString == "https://api.github.com" + ReleaseLookup.endpoint)
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"tag_name":"v1.1.3","draft":false,"prerelease":false,"assets":[]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct CheckReleaseLookup {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AnonymousRelease.self]
        let session = URLSession(configuration: config)
        let path = URL(fileURLWithPath: "work/checks/gh").path
        func stub(_ body: String) throws {
            try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        }
        try stub("""
        test "$*" = "api --hostname github.com /repos/nil-pointer-panic/LightMonitor/releases/latest" || exit 1
        echo '{"tag_name":"v999.0.0","draft":false,"prerelease":false,"assets":[]}'
        """)
        let cli: @Sendable () -> GitHubRelease? = { ReleaseLookup.viaCLI(paths: [path]) }
        let authenticated = try await ReleaseLookup.latest(cli: cli, session: session)
        let info = try Data(contentsOf: URL(fileURLWithPath: "Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as! [String: Any]
        let current = ReleaseVersion(plist["CFBundleShortVersionString"] as! String)!
        precondition(authenticated.officialVersion! > current)
        for command in ["exit 4", "echo invalid"] {
            try stub(command)
            let fallback = try await ReleaseLookup.latest(cli: cli, session: session)
            precondition(fallback.tag_name == "v1.1.3")
        }
        try FileManager.default.removeItem(atPath: path)
        let missing = try await ReleaseLookup.latest(cli: cli, session: session)
        precondition(missing.tag_name == "v1.1.3")
        print("GitHub CLI priority, anonymous fallback and version checks passed.")
    }
}
