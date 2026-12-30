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

    func checkDeviceTab(network: Bool) throws {
        let png = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: png) }
        try run("/usr/sbin/screencapture", ["-x", "-o", "-l" + String(id), png.path])
        guard let image = NSBitmapImageRep(data: try Data(contentsOf: png)) else { throw CheckFailure("No panel") }
        func tint(_ x: CGFloat) -> CGFloat {
            let color = image.colorAt(x: Int(x * CGFloat(image.pixelsWide) / frame.width),
                                      y: Int(61 * CGFloat(image.pixelsHigh) / frame.height))!.usingColorSpace(.sRGB)!
            return color.blueComponent - color.redComponent
        }
        let hardwareTint = tint(153), networkTint = tint(197)
        print("Device tab tints", hardwareTint, networkTint)
        guard (network ? networkTint - hardwareTint : hardwareTint - networkTint) > 0.045 else {
            throw CheckFailure("Device tab selection mismatch")
        }
    }

    func checkCornersAndReadColors() throws -> (surface: CGFloat, cpuTab: CGFloat, memoryTab: CGFloat, pin: CGFloat) {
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
        func pixel(x: CGFloat, y: CGFloat) throws -> NSColor {
            let px = Int(x * CGFloat(w) / frame.width)
            let py = Int(y * CGFloat(h) / frame.height)
            guard let color = image.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else {
                throw CheckFailure("Could not read panel color at (\(x), \(y))")
            }
            return color
        }
        // Sample the padding so the text, outline and corner radius don't affect the tint.
        func blueTint(_ x: CGFloat) throws -> CGFloat {
            let color = try pixel(x: x, y: 266)
            return color.blueComponent - color.redComponent
        }
        return try (pixel(x: 129, y: 19).greenComponent, blueTint(20), blueTint(64),
                    pixel(x: 308, y: 12).greenComponent)
    }
}

func output(_ tool: String, _ arguments: [String]) -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: tool)
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    do { try task.run() } catch { fatalError("Cannot run " + tool) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    precondition(task.terminationStatus == 0 || (tool == "/usr/bin/pgrep" && task.terminationStatus == 1))
    return String(decoding: data, as: UTF8.self)
}

func children(_ pid: pid_t) -> [pid_t] {
    output("/usr/bin/pgrep", ["-P", String(pid), "-x", "nettop"]).split(whereSeparator: \.isWhitespace)
        .compactMap { Int32($0) }
}

func usage(_ pid: pid_t) -> (time: Double, rss: Double) {
    let fields = output("/bin/ps", ["-p", String(pid), "-o", "time=,rss="]).split(whereSeparator: \.isWhitespace)
    precondition(fields.count == 2)
    let cpu = fields[0].split(separator: ":").reduce(0.0) { $0 * 60 + Double($1)! }
    return (cpu, Double(fields[1])! / 1024)
}

func measure(_ label: String, _ pid: pid_t, child: pid_t? = nil) throws {
    Thread.sleep(forTimeInterval: 5)
    let pids = [pid] + (child.map { [$0] } ?? [])
    let before = pids.map(usage)
    let start = ProcessInfo.processInfo.systemUptime
    for _ in 0..<6 {
        Thread.sleep(forTimeInterval: 2)
        guard children(pid) == Array(pids.dropFirst()) else { throw CheckFailure("Unexpected nettop count in " + label) }
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    for (i, id) in pids.enumerated() {
        let now = usage(id)
        let cpu = (now.time - before[i].time) * 100 / elapsed
        print(String(format: "RESOURCE %@ %@ (%.1fs): %.2f%% of one core, RSS %.1f -> %.1f MiB", label,
                     i == 0 ? "app" : "nettop", elapsed, cpu, before[i].rss, now.rss))
        if cpu > 5 { throw CheckFailure("Persistent high idle CPU for " + label) }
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
    // One reopen must suffice even when the menu bar is still laying out the item.
    try run("/usr/bin/open", [appURL.path])
    let panel = try waitFor("monitor panel after a single reopen") { VisiblePanel.find(pid: app.processIdentifier) }
    print("Panel frame: \(panel.frame)")
    panel.click(x: panel.frame.width / 2, y: -18)
    _ = try waitFor("menu-bar click to close the panel") { VisiblePanel.find(pid: app.processIdentifier) == nil ? true : nil }
    let pid = app.processIdentifier
    try measure("closed-all-menu-metrics", pid)
    panel.click(x: panel.frame.width / 2, y: -18)
    let reopened = try waitFor("menu-bar click to reopen the panel") { VisiblePanel.find(pid: app.processIdentifier) }
    let initial = try reopened.checkCornersAndReadColors()
    reopened.click(x: reopened.frame.width * 3 / 8, y: 84)
    let selected = try reopened.checkCornersAndReadColors()
    print("CPU and memory tints before/after selection:", initial.cpuTab, initial.memoryTab,
          selected.cpuTab, selected.memoryTab)
    guard initial.cpuTab > initial.memoryTab + 0.055,
          selected.memoryTab > selected.cpuTab + 0.055 else {
        throw CheckFailure("The first click did not switch from CPU to memory")
    }
    print("Header green channel before and after first selection: \(initial.surface), \(selected.surface)")
    guard abs(initial.surface - selected.surface) < 0.02 else {
        throw CheckFailure("Glass tint changed after the first selection")
    }
    let automatic = initial.surface < 0.5
    func capture(_ name: String) throws {
        guard let live = VisiblePanel.find(pid: pid) else { throw CheckFailure("Missing " + name) }
        try run("/usr/sbin/screencapture", ["-x", "-o", "-l" + String(live.id), "work/" + name + ".png"])
    }
    reopened.click(x: 53, y: 84)
    Thread.sleep(forTimeInterval: 5)
    for (index, expectedDark) in [true, false, automatic].enumerated() {
        reopened.click(x: reopened.frame.width - 30, y: 19)
        if index < 2 { try capture(index == 0 ? "monitor-panel-dark" : "monitor-panel") }
        reopened.click(x: 46, y: reopened.frame.height - 17)
        try reopened.checkDeviceTab(network: false)
        if index == 0 { try measure("hardware-open", pid) }
        if index < 2 { try capture(index == 0 ? "hardware-dark" : "hardware") }
        reopened.click(x: 210, y: 61)
        try reopened.checkDeviceTab(network: true)
        guard output("/usr/bin/pgrep", ["-P", String(pid), "-x", "ping"]).isEmpty else {
            throw CheckFailure("Unexpected automatic ping")
        }
        reopened.click(x: 53, y: 19)
        for x in [reopened.frame.width - 95] as [CGFloat] {
            reopened.click(x: x, y: reopened.frame.height - 17)
            let colors = try reopened.checkCornersAndReadColors()
            guard colors.cpuTab > colors.memoryTab + 0.055 else {
                throw CheckFailure("Missing blue selection after appearance switch")
            }
            guard (colors.surface < 0.5) == expectedDark else {
                throw CheckFailure("Appearance mismatch after theme and footer clicks")
            }
        }
    }
    // Target a real window, not the desktop wallpaper (which can invoke Show Desktop).
    _ = NSApplication.shared
    let outside = NSPanel(contentRect: NSRect(x: reopened.frame.minX - 48,
                       y: CGDisplayBounds(CGMainDisplayID()).height - reopened.frame.minY - 180,
                       width: 40, height: 40), styleMask: [.borderless, .nonactivatingPanel],
                       backing: .buffered, defer: false)
    outside.level = .floating
    outside.orderFrontRegardless()
    defer { outside.orderOut(nil) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    let off = try reopened.checkCornersAndReadColors().pin
    reopened.click(x: 318, y: 19)
    let on = try reopened.checkCornersAndReadColors().pin
    print("Pin off/on:", off, on)
    guard abs(off - on) > 0.08 else { throw CheckFailure("Pin color unchanged") }
    reopened.click(x: -24, y: 160)
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))
    guard VisiblePanel.find(pid: pid) != nil else { throw CheckFailure("Pinned panel dismissed") }
    reopened.click(x: 318, y: 19)
    let unpinned = try reopened.checkCornersAndReadColors().pin
    print("Pin released:", unpinned)
    guard abs(off - unpinned) < 0.06 else { throw CheckFailure("Could not toggle pin off") }
    reopened.click(x: -24, y: 160)
    _ = try waitFor("unpinned outside click") { VisiblePanel.find(pid: pid) == nil ? true : nil }
    try run("/usr/bin/open", [appURL.path])
    let records = try waitFor("records window") { VisiblePanel.find(pid: pid) }
    records.click(x: 250, y: 19)
    try capture("records")
    records.click(x: 255, y: 63) // third segment: local history
    try capture("history")
    guard children(pid).isEmpty else { throw CheckFailure("History page launched nettop without opt-in") }
    records.click(x: 191, y: 63) // middle segment: cumulative traffic
    records.click(x: 28, y: 99)
    let child = try waitFor("opt-in nettop") { children(pid).first }
    records.click(x: 52, y: 19)
    records.click(x: 231, y: 84)
    Thread.sleep(forTimeInterval: 5)
    guard children(pid) == [child] else { throw CheckFailure("Duplicate traffic session") }
    try capture("network")
    records.click(x: -24, y: 160)
    _ = try waitFor("panel close with totals") { VisiblePanel.find(pid: pid) == nil ? true : nil }
    try measure("closed-with-totals", pid, child: child)
    try run("/usr/bin/open", [appURL.path])
    let final = try waitFor("reopen with totals") { VisiblePanel.find(pid: pid) }
    final.click(x: 250, y: 19)
    final.click(x: 28, y: 99)
    _ = try waitFor("nettop exit on disable") { children(pid).isEmpty ? true : nil }
    print("Pin, unpin, shared traffic session and child teardown passed.")
    final.click(x: 50, y: 19)
    final.click(x: 284, y: 19)
    final.click(x: 329, y: 63) // Restore the standard preset on the disposable runner.
    try capture("menu-settings")
    if FileManager.default.fileExists(atPath: "dist") {
        try run("/usr/bin/zip", ["-j", "dist/panel-previews.zip", "work/monitor-panel.png",
                                "work/monitor-panel-dark.png", "work/network.png", "work/records.png", "work/menu-settings.png",
                                "work/hardware.png", "work/hardware-dark.png", "work/history.png"])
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
