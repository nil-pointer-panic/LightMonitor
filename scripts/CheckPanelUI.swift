// Run against the built app on a macOS runner with a graphical session.
import AppKit
import CoreGraphics

struct CheckFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 { throw CheckFailure("Failed: " + executable) }
}

func waitFor<T>(_ description: String, _ read: () -> T?) throws -> T {
    let deadline = Date().addingTimeInterval(8)
    repeat {
        if let value = read() { return value }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    } while Date() < deadline
    throw CheckFailure("Timed out waiting for " + description)
}

struct VisiblePanel {
    let id: CGWindowID
    let frame: CGRect

    static func find(pid: pid_t) -> Self? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        for window in windows as? [[String: Any]] ?? [] {
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  let bounds = window[kCGWindowBounds as String] as? [String: NSNumber],
                  let x = bounds["X"], let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"],
                  w.intValue == 382, h.intValue > 200,
                  let number = window[kCGWindowNumber as String] as? NSNumber else { continue }
            let frame = CGRect(x: x.doubleValue, y: y.doubleValue, width: w.doubleValue, height: h.doubleValue)
            return Self(id: number.uint32Value, frame: frame)
        }
        return nil
    }

    func click(x: CGFloat, y: CGFloat) {
        let point = CGPoint(x: frame.minX + x, y: frame.minY + y)
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.06)
        }
        Thread.sleep(forTimeInterval: 0.4)
    }

    func checkCornersAndReadColors() throws -> (surface: CGFloat, memoryTab: CGFloat) {
        let png = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: png) }
        try run("/usr/sbin/screencapture", ["-x", "-o", "-l" + String(id), png.path])
        guard let image = NSBitmapImageRep(data: try Data(contentsOf: png)), image.hasAlpha else {
            throw CheckFailure("Window snapshot has no alpha channel")
        }
        let w = image.pixelsWide, h = image.pixelsHigh
        for x in [0, 1, w - 2, w - 1] {
            for y in [0, 1, h - 2, h - 1] {
                guard image.colorAt(x: x, y: y)?.alphaComponent == 0 else {
                    throw CheckFailure("Window corner contains pixels at (\(x), \(y))")
                }
            }
        }
        func green(x: CGFloat, y: CGFloat) throws -> CGFloat {
            let px = Int(x * CGFloat(w) / frame.width)
            let py = Int(y * CGFloat(h) / frame.height)
            guard let color = image.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else {
                throw CheckFailure("Could not read panel color at (\(x), \(y))")
            }
            return color.greenComponent
        }
        // Empty header space and the left padding inside the memory segment.
        return try (green(x: frame.width / 2, y: 19), green(x: 64, y: 266))
    }
}

func check(_ appURL: URL) throws {
    // Keep the panel midpoint over the status item even when the panel is
    // clamped to the right edge. This launch-only layout is 207 pt wide,
    // exceeding half the panel width plus its screen margin (191 + 4 pt).
    let metrics = "(cpu,network,memory,temperature,fans,disk,pressure)"
    try run("/usr/bin/open", [appURL.path, "--args", "-menuMetrics", metrics, "-menuMetricOrder", metrics])
    let app = try waitFor("LightMonitor to launch") {
        NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == appURL && $0.isFinishedLaunching }
    }
    defer { app.terminate() }
    // A new status item can finish launching before it has a screen to anchor to.
    var nextReopen = Date.distantPast
    let panel = try waitFor("monitor panel") {
        if let panel = VisiblePanel.find(pid: app.processIdentifier) { return panel }
        if Date() >= nextReopen {
            try? run("/usr/bin/open", [appURL.path])
            nextReopen = Date().addingTimeInterval(1)
        }
        return nil
    }
    print("Panel frame: \(panel.frame)")
    panel.click(x: panel.frame.width / 2, y: -18)
    _ = try waitFor("menu-bar click to close the panel") { VisiblePanel.find(pid: app.processIdentifier) == nil ? true : nil }
    panel.click(x: panel.frame.width / 2, y: -18)
    let reopened = try waitFor("menu-bar click to reopen the panel") { VisiblePanel.find(pid: app.processIdentifier) }
    let initial = try reopened.checkCornersAndReadColors()
    reopened.click(x: reopened.frame.width * 3 / 8, y: 84)
    let selected = try reopened.checkCornersAndReadColors()
    guard abs(initial.memoryTab - selected.memoryTab) > 0.35 else {
        throw CheckFailure("The first click did not switch from CPU to memory")
    }
    print("Header green channel before and after first selection: \(initial.surface), \(selected.surface)")
    guard abs(initial.surface - selected.surface) < 0.02 else {
        throw CheckFailure("Glass tint changed after the first selection")
    }
    let automatic = initial.surface < 0.5
    for expectedDark in [true, false, automatic] {
        reopened.click(x: reopened.frame.width - 30, y: 19)
        for x in [48, reopened.frame.width - 95] as [CGFloat] {
            reopened.click(x: x, y: reopened.frame.height - 17)
            guard try (reopened.checkCornersAndReadColors().surface < 0.5) == expectedDark else {
                throw CheckFailure("Appearance mismatch after theme and footer clicks")
            }
        }
    }
}

do {
    guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected path to built app") }
    try check(URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL)
    print("Menu-bar reopen, first-click glass tint, three appearances and transparent corners passed.")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
