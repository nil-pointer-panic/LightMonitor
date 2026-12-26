// Run against the built app on a macOS runner with a graphical session.
import AppKit
import ApplicationServices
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

// The panel can be clamped to the edge of the screen. Its midpoint then
// misses the status item, so locate the app's own button before clicking.
func statusItemCenter(pid: pid_t) -> CGPoint? {
    func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }
    let app = AXUIElementCreateApplication(pid)
    guard let bar = attribute(app, kAXExtrasMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(),
          let items = attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement],
          items.count == 1, let button = items.first,
          let position = attribute(button, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
          let size = attribute(button, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
          dimensions.width > 0, dimensions.height > 0 else { return nil }
    return CGPoint(x: origin.x + dimensions.width / 2, y: origin.y + dimensions.height / 2)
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

    func checkCornersAndReadDarkMode() throws -> Bool {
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
        guard let color = image.colorAt(x: w / 2, y: h - 40)?.usingColorSpace(.sRGB) else {
            throw CheckFailure("Could not read panel surface color")
        }
        return color.greenComponent < 0.5
    }
}

func check(_ appURL: URL) throws {
    try run("/usr/bin/open", [appURL.path])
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
    print("Panel frame: \(panel.frame), accessibility: \(AXIsProcessTrusted())")
    let button = try waitFor("LightMonitor status item") { statusItemCenter(pid: app.processIdentifier) }
    print("Status item center: \(button)")
    panel.click(x: button.x - panel.frame.minX, y: button.y - panel.frame.minY)
    _ = try waitFor("menu-bar click to close the panel") { VisiblePanel.find(pid: app.processIdentifier) == nil ? true : nil }
    panel.click(x: button.x - panel.frame.minX, y: button.y - panel.frame.minY)
    let reopened = try waitFor("menu-bar click to reopen the panel") { VisiblePanel.find(pid: app.processIdentifier) }
    let automatic = try reopened.checkCornersAndReadDarkMode()
    for expectedDark in [true, false, automatic] {
        reopened.click(x: reopened.frame.width - 30, y: 19)
        for x in [48, reopened.frame.width - 95] as [CGFloat] {
            reopened.click(x: x, y: reopened.frame.height - 17)
            guard try reopened.checkCornersAndReadDarkMode() == expectedDark else {
                throw CheckFailure("Appearance mismatch after theme and footer clicks")
            }
        }
    }
}

do {
    guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected path to built app") }
    try check(URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL)
    print("Menu-bar reopen, three appearances and transparent corners after footer clicks passed.")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
