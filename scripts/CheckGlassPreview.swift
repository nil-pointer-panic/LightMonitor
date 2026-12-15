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

final class GlassProof {
    let screen: NSScreen
    let workspace = NSWorkspace.shared
    let original: URL?
    let originalOptions: [NSWorkspace.DesktopImageOptionKey: Any]
    let directory: URL
    let coolURL: URL
    let warmURL: URL
    let panelFrame: CGRect
    let crop: CGRect

    init(_ panel: VisiblePanel) throws {
        guard let primary = NSScreen.screens.first else { throw CheckFailure("No screen for the glass fixture") }
        screen = primary
        original = workspace.desktopImageURL(for: primary)
        originalOptions = workspace.desktopImageOptions(for: primary) ?? [:]
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        coolURL = directory.appendingPathComponent("Backdrop-Cool.png")
        warmURL = directory.appendingPathComponent("Backdrop-Warm.png")
        panelFrame = panel.frame
        let display = CGRect(origin: .zero, size: primary.frame.size)
        crop = panel.frame.insetBy(dx: -12, dy: -12).intersection(display).integral
        guard crop.width >= panel.frame.width, crop.height >= panel.frame.height else {
            throw CheckFailure("Panel extends outside the test capture")
        }
        try Self.drawBackdrop(at: coolURL, size: primary.frame.size, warm: false)
        try Self.drawBackdrop(at: warmURL, size: primary.frame.size, warm: true)
    }

    private static func drawBackdrop(at url: URL, size: CGSize, warm: Bool) throws {
        let image = NSImage(size: size, flipped: false) { rect in
            let a = warm ? NSColor(srgbRed: 0.75, green: 0.34, blue: 0.21, alpha: 1)
                         : NSColor(srgbRed: 0.23, green: 0.52, blue: 0.79, alpha: 1)
            let b = warm ? NSColor(srgbRed: 0.71, green: 0.51, blue: 0.24, alpha: 1)
                         : NSColor(srgbRed: 0.54, green: 0.38, blue: 0.74, alpha: 1)
            NSGradient(starting: a, ending: b)?.draw(in: rect, angle: 5)
            NSColor(white: 1, alpha: 0.18).setFill()
            for x in stride(from: -rect.height, to: rect.width, by: 140) {
                let band = NSBezierPath()
                band.move(to: NSPoint(x: x, y: 0))
                band.line(to: NSPoint(x: x + 38, y: 0))
                band.line(to: NSPoint(x: x + 198, y: rect.height))
                band.line(to: NSPoint(x: x + 160, y: rect.height))
                band.close()
                band.fill()
            }
            return true
        }
        guard let data = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: data),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CheckFailure("Could not draw the desktop fixture")
        }
        try png.write(to: url)
    }

    func close() {
        if let original { try? workspace.setDesktopImageURL(original, for: screen, options: originalOptions) }
        try? FileManager.default.removeItem(at: directory)
    }

    func capture(_ url: URL, warm: Bool) throws -> NSBitmapImageRep {
        try workspace.setDesktopImageURL(warm ? warmURL : coolURL, for: screen,
                                         options: [.imageScaling: NSImageScaling.scaleAxesIndependently.rawValue])
        RunLoop.current.run(until: Date().addingTimeInterval(1.6))
        let rect = [crop.minX, crop.minY, crop.width, crop.height].map { String(Int($0)) }.joined(separator: ",")
        try run("/usr/sbin/screencapture", ["-x", "-R", rect, url.path])
        guard let image = NSBitmapImageRep(data: try Data(contentsOf: url)) else {
            throw CheckFailure("Could not read the composited glass capture")
        }
        return image
    }

    func check(mode: String, directory: URL) throws {
        let cool = try capture(directory.appendingPathComponent("Glass-\(mode)-Cool.png"), warm: false)
        let warm = try capture(directory.appendingPathComponent("Glass-\(mode)-Warm.png"), warm: true)
        guard cool.pixelsWide == warm.pixelsWide, cool.pixelsHigh == warm.pixelsHigh else {
            throw CheckFailure("Glass captures have different dimensions")
        }
        let scale = CGFloat(cool.pixelsWide) / crop.width
        var changes: [CGFloat] = []
        // Sample static panel background, not the timestamp, CPU list, or chart.
        for y in stride(from: 51, through: 138, by: 10) {
            for x in stride(from: 24, through: 316, by: 15) {
                let px = Int((panelFrame.minX - crop.minX + CGFloat(x)) * scale)
                let py = Int((panelFrame.minY - crop.minY + CGFloat(y)) * scale)
                guard let a = cool.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                      let b = warm.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                changes.append((abs(a.redComponent - b.redComponent) +
                                abs(a.greenComponent - b.greenComponent) +
                                abs(a.blueComponent - b.blueComponent)) / 3)
            }
        }
        guard !changes.isEmpty else { throw CheckFailure("No comparable glass samples") }
        let median = changes.sorted()[changes.count / 2]
        print(String(format: "Composited %@ glass backdrop A/B median RGB delta: %.3f", mode, median))
        if median < 0.028 {
            throw CheckFailure("The \(mode) panel does not visibly respond to the desktop backdrop")
        }
    }
}

func check(_ appURL: URL) throws {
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
        // Prove standard controls and render before touching the test desktop.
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
    for point in candidates {
        VisiblePanel.click(at: point)
        if VisiblePanel.find(pid: pid) != nil { continue }
        VisiblePanel.click(at: point)
        if let byMenu = VisiblePanel.find(pid: pid) {
            reopened = byMenu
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
    if let captureDirectory {
        let transparencyIsReduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        print("NSWorkspace Reduce Transparency during capture: \(transparencyIsReduced)")
        if transparencyIsReduced { throw CheckFailure("Runner still has Reduce Transparency enabled") }
        let proof = try GlassProof(reopened)
        defer { proof.close() }
        for expectedDark in [true, false] {
            reopened.click(x: reopened.frame.width - 30, y: 19)
            try proof.check(mode: expectedDark ? "Dark" : "Light", directory: captureDirectory)
        }
    }
}

do {
    guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected path to built app") }
    try check(URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL)
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
