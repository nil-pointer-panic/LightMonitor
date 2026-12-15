// Run against the built app on a macOS runner with a graphical session.
import AppKit
import CoreGraphics
import ApplicationServices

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
                  w.intValue == 340, h.intValue > 200,
                  let number = window[kCGWindowNumber as String] as? NSNumber else { continue }
            let frame = CGRect(x: x.doubleValue, y: y.doubleValue, width: w.doubleValue, height: h.doubleValue)
            return Self(id: number.uint32Value, frame: frame)
        }
        return nil
    }

    func click(x: CGFloat, y: CGFloat) {
        Self.click(at: CGPoint(x: frame.minX + x, y: frame.minY + y))
    }

    static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.06)
        }
        Thread.sleep(forTimeInterval: 0.35)
    }

    func wheelDown() {
        let source = CGEventSource(stateID: .hidSystemState)
        let point = CGPoint(x: frame.midX, y: frame.minY + 265)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: -325, wheel2: 0, wheel3: 0)
        wheel?.location = point
        wheel?.post(tap: .cghidEventTap)
    }

    func openContextMenu(y: CGFloat) {
        let source = CGEventSource(stateID: .hidSystemState)
        let point = CGPoint(x: frame.minX + 70, y: frame.minY + y)
        for type in [CGEventType.mouseMoved, .rightMouseDown, .rightMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .right)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.04)
        }
    }

    func overviewMask(dark: Bool) throws -> [Bool] {
        let png = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: png) }
        try run("/usr/sbin/screencapture", ["-x", "-o", "-l" + String(id), png.path])
        guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: png)) else {
            throw CheckFailure("Could not read the scroll viewport")
        }
        let scale = CGFloat(bitmap.pixelsWide) / frame.width
        var grid: [Bool] = []
        // Compare the fixed CPU-temperature / fans / disk labels, not the
        // rapidly refreshed app list or the traffic chart.
        for y in stride(from: 55, through: 104, by: 2) {
            for x in stride(from: 19, through: 319, by: 2) {
                let color = bitmap.colorAt(x: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))?.usingColorSpace(.sRGB)
                let luma = color.map { ($0.redComponent + $0.greenComponent + $0.blueComponent) / 3 }
                grid.append(luma.map { dark ? $0 > 0.68 : $0 < 0.42 } ?? false)
            }
        }
        return grid
    }

    func escape() {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false)?.post(tap: .cghidEventTap)
    }

    func checkCornersAndReadDarkMode(saveTo: URL? = nil) throws -> Bool {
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
        if let saveTo { try Data(contentsOf: png).write(to: saveTo) }
        return color.greenComponent < 0.5
    }
}

func axAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func accessibilityStatusPoint(pid: pid_t) -> CGPoint? {
    let app = AXUIElementCreateApplication(pid)
    guard let value = axAttribute(app, "AXExtrasMenuBar"),
          CFGetTypeID(value) == AXUIElementGetTypeID(),
          let children = axAttribute(value as! AXUIElement, "AXChildren") as? [AXUIElement] else { return nil }
    for child in children {
        let label = ["AXTitle", "AXDescription", "AXHelp", "AXLabel"]
            .compactMap { axAttribute(child, $0) as? String }.joined(separator: " ")
        guard children.count == 1 || label.localizedCaseInsensitiveContains("LightMonitor") else { continue }
        guard let p = axAttribute(child, "AXPosition"), let s = axAttribute(child, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { continue }
        var point = CGPoint.zero, size = CGSize.zero
        if AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size),
           size.width > 0, size.height > 0 {
            return CGPoint(x: point.x + size.width / 2, y: point.y + size.height / 2)
        }
    }
    return nil
}

func appOwnedStatusPoints(pid: pid_t, above panel: VisiblePanel) -> [CGPoint] {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
    return (windows as? [[String: Any]] ?? []).compactMap { window in
        guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              let bounds = window[kCGWindowBounds as String] as? [String: NSNumber],
              let x = bounds["X"]?.doubleValue, let y = bounds["Y"]?.doubleValue,
              let w = bounds["Width"]?.doubleValue, let h = bounds["Height"]?.doubleValue,
              (40...120).contains(w), (12...50).contains(h),
              abs(y + h - panel.frame.minY) < 10 else { return nil }
        return CGPoint(x: x + w / 2, y: y + h / 2)
    }
}

func openPanel(_ appURL: URL, pid: pid_t) throws -> VisiblePanel {
    var nextReopen = Date.distantPast
    return try waitFor("monitor panel") {
        if let panel = VisiblePanel.find(pid: pid) { return panel }
        if Date() >= nextReopen {
            try? run("/usr/bin/open", [appURL.path])
            nextReopen = Date().addingTimeInterval(1)
        }
        return nil
    }
}

func distance(_ a: [Bool], _ b: [Bool]) -> Int {
    zip(a, b).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
}

func sendKey(_ code: CGKeyCode) {
    let source = CGEventSource(stateID: .hidSystemState)
    CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
}

func checkScrollAndContextMenu(_ appURL: URL, pid: pid_t, menuPoint: CGPoint?) throws {
    let panel = try openPanel(appURL, pid: pid)
    let dark = try panel.checkCornersAndReadDarkMode()
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    let top = try panel.overviewMask(dark: dark)
    panel.wheelDown()
    RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    panel.wheelDown()
    _ = try waitFor("mouse wheel to move the LightMonitor viewport") {
        guard let scrolled = try? panel.overviewMask(dark: dark), distance(top, scrolled) > 65 else { return nil as Bool? }
        return true
    }
    if let menuPoint {
        VisiblePanel.click(at: menuPoint)
        _ = try waitFor("status item to close the scrolled panel") { VisiblePanel.find(pid: pid) == nil ? true : nil }
        VisiblePanel.click(at: menuPoint)
    } else {
        panel.escape()
        _ = try waitFor("Escape to close the scrolled panel") { VisiblePanel.find(pid: pid) == nil ? true : nil }
    }
    let reopened = try openPanel(appURL, pid: pid)
    _ = try waitFor("new panel presentation to reset the viewport") {
        guard let topAgain = try? reopened.overviewMask(dark: dark), distance(top, topAgain) < 52 else { return nil as Bool? }
        return true
    }
    print("Mouse wheel moved the actual panel, and the next presentation returned to the top.")

    // This is a disposable CI clipboard, not the user's clipboard.
    let marker = UUID().uuidString
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(marker, forType: .string)
    let candidates: [CGFloat] = [413, 432, 449]
    for rowY in candidates {
        let target = try openPanel(appURL, pid: pid)
        target.openContextMenu(y: rowY)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        sendKey(125)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        sendKey(36)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        if let copied = pasteboard.string(forType: .string), !copied.isEmpty, copied != marker {
            print("Application context menu copied a real app name to the test clipboard.")
            return
        }
        sendKey(53)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }
    throw CheckFailure("Could not verify app-name copy through the context menu")
}

func startScrollFixture(in directory: URL) throws -> [Process] {
    var children: [Process] = []
    do {
        // Idle workers in tiny synthetic app bundles make the normal CPU
        // table long enough to scroll with zero production instrumentation.
        for index in 1...12 {
            let contents = directory.appendingPathComponent("ScrollFixture\(index).app/Contents/MacOS")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let executable = contents.appendingPathComponent("worker")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
            let child = Process()
            child.executableURL = executable
            child.arguments = ["120"]
            try child.run()
            children.append(child)
        }
        return children
    } catch {
        for child in children where child.isRunning { child.terminate() }
        throw error
    }
}

func check(_ appURL: URL) throws {
    let environment = ProcessInfo.processInfo.environment
    let verifyScroll = environment["LIGHTMONITOR_TEST_SCROLL"] == "1"
    guard !verifyScroll || environment["GITHUB_ACTIONS"] == "true" else {
        throw CheckFailure("The scroll/clipboard fixture is only for disposable CI runners")
    }
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let workers = verifyScroll ? try startScrollFixture(in: fixture) : []
    defer {
        for worker in workers where worker.isRunning { worker.terminate(); worker.waitUntilExit() }
        try? FileManager.default.removeItem(at: fixture)
    }
    try run("/usr/bin/open", [appURL.path])
    let app = try waitFor("LightMonitor to launch") {
        NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == appURL && $0.isFinishedLaunching }
    }
    defer { app.terminate() }
    let pid = app.processIdentifier
    let panel = try openPanel(appURL, pid: pid)
    let automatic = try panel.checkCornersAndReadDarkMode()

    let captureDirectory = ProcessInfo.processInfo.environment["LIGHTMONITOR_UI_CAPTURE_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    if let captureDirectory {
        for (index, expectedDark) in [true, false, automatic].enumerated() {
            panel.click(x: panel.frame.width - 30, y: 19)
            let name = expectedDark ? "LightMonitor-Dark.png" : "LightMonitor-Light.png"
            let target = index < 2 ? captureDirectory.appendingPathComponent(name) : nil
            guard try panel.checkCornersAndReadDarkMode(saveTo: target) == expectedDark else {
                throw CheckFailure("Appearance mismatch in the preview image")
            }
        }
    }

    var candidates = appOwnedStatusPoints(pid: pid, above: panel)
    if let exact = accessibilityStatusPoint(pid: pid) { candidates.insert(exact, at: 0) }
    // The panel is clamped to its display. Its center is only a good guess
    // when the status item is not near an edge.
    let y = panel.frame.minY - 16
    for x in [panel.frame.midX, panel.frame.maxX - 46, panel.frame.maxX - 82, panel.frame.maxX - 116,
              panel.frame.minX + 46, panel.frame.minX + 82, panel.frame.minX + 116] {
        let fallback = CGPoint(x: x, y: y)
        if !candidates.contains(where: { abs($0.x - x) < 4 && abs($0.y - y) < 4 }) { candidates.append(fallback) }
    }

    var reopened: VisiblePanel?
    var actualMenuPoint: CGPoint?
    for point in candidates {
        VisiblePanel.click(at: point)
        if VisiblePanel.find(pid: pid) != nil { continue }
        VisiblePanel.click(at: point)
        if let byMenu = VisiblePanel.find(pid: pid) {
            reopened = byMenu
            actualMenuPoint = point
            print("Verified same-point status item close and reopen.")
            break
        }
        // Another menu item may have deactivated the window. That is not
        // evidence that our status item handled the click.
        _ = try openPanel(appURL, pid: pid)
    }
    if reopened == nil {
        let focused = try openPanel(appURL, pid: pid)
        focused.click(x: 30, y: 19)
        focused.escape()
        _ = try waitFor("Escape to close the focused panel") { VisiblePanel.find(pid: pid) == nil ? true : nil }
        reopened = try openPanel(appURL, pid: pid)
        print("Verified Escape close and application-event reopen; status item click not located on this runner.")
    }
    guard let reopened else { throw CheckFailure("Could not reopen panel") }
    for expectedDark in [true, false, automatic] {
        reopened.click(x: reopened.frame.width - 30, y: 19)
        for x in [48, reopened.frame.width - 95] as [CGFloat] {
            reopened.click(x: x, y: reopened.frame.height - 17)
            guard try reopened.checkCornersAndReadDarkMode() == expectedDark else {
                throw CheckFailure("Appearance mismatch after theme and footer clicks")
            }
        }
    }
    print("Three appearances and transparent corners after footer clicks passed.")
    if verifyScroll { try checkScrollAndContextMenu(appURL, pid: pid, menuPoint: actualMenuPoint) }
}

do {
    guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected path to built app") }
    try check(URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL)
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
