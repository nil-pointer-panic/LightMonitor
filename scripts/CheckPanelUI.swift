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

func checkFixture(_ appURL: URL) throws {
    guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
        throw CheckFailure("Fixture preview is only allowed on an ephemeral CI runner")
    }
    // This isolated test database is deliberately synthetic. It exercises the
    // production decoder, repository and SwiftUI views without modifying the app.
    let seed = #"""
import sqlite3, json, pathlib, time, math, uuid, subprocess
base = pathlib.Path.home() / "Library" / "Application Support" / "local.lightmonitor.menu"
base.mkdir(parents=True, exist_ok=True)
path = base / "history.sqlite"
assert not path.exists(), "refuse to overwrite existing history"
conn = sqlite3.connect(path)
conn.executescript("""
PRAGMA auto_vacuum=INCREMENTAL;
CREATE TABLE app_minute (minute INTEGER NOT NULL, app_id TEXT NOT NULL, display_name TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(minute, app_id)) WITHOUT ROWID;
CREATE INDEX app_time ON app_minute(app_id, minute);
CREATE TABLE system_minute(minute INTEGER PRIMARY KEY, payload BLOB NOT NULL);
CREATE TABLE anomaly(id TEXT PRIMARY KEY, confirmed REAL NOT NULL, payload BLOB NOT NULL);
CREATE INDEX anomaly_time ON anomaly(confirmed);
CREATE TABLE history_batch(id TEXT PRIMARY KEY,minute INTEGER NOT NULL);
PRAGMA user_version=1;
""")
now = int(time.time() // 60)
apps = [("fixture-codex", "示例 · Codex"), ("fixture-chrome", "示例 · Chrome"), ("fixture-vscode", "示例 · VS Code")]
def stat(x, count=4, delta=.15):
    return {"sum": x * count, "peak": x * (1 + delta), "count": count}
def empty():
    return {"sum": 0, "count": 0}
def aggregate(cpu, mem, up, down, system=False):
    out = {"cpu":stat(cpu), "memory":stat(mem), "up":stat(up), "down":stat(down), "pressure":empty(), "partial":False}
    if system:
        out["pressure"] = {"sum":4,"peak":1,"count":4}
        out["pressureCounts"] = {"1":4}
    else:
        out.update(sent=up*60, received=down*60)
    return json.dumps(out).encode()
for m in range(now-56, now):
    i = m - (now-56)
    wave = 1.0 + .32 * math.sin(i * .42)
    peak = 1.65 if 27 <= i <= 34 else 1.0
    conn.execute("INSERT INTO system_minute VALUES(?,?)", (m,aggregate(min(86,44*wave*peak), 54+9*math.sin(i*.2), 4200*wave, 120000*wave*peak, True)))
    for j,(ident,name) in enumerate(apps):
        if j==2 and i%9==0: continue
        conn.execute("INSERT INTO app_minute VALUES(?,?,?,?)", (m,ident,name,aggregate((17-j*4)*wave*peak, (2.2-j*.55)*1024**3*(1+.1*math.sin(i*.25)), 2600*wave, (82000-j*25000)*wave*peak)))
for age,kind,peak,duration,names in [
    (9,"cpu",96.4,32,["示例 · Codex  42.1%","示例 · Chrome  27.4%","示例 · VS Code  13.8%"]),
    (23,"pressure",4,48,["示例 · Chrome  3.7 GB","示例 · Codex  2.4 GB","示例 · VS Code  1.1 GB"])]:
    confirmed = (now-age)*60+12
    event_id = str(uuid.uuid4()).upper()
    ref = 978307200
    started = confirmed-10
    event = dict(id=event_id, kind=kind, started=started-ref, date=confirmed-ref,
                 ended=started+duration-ref, lastObserved=started+duration-ref, interrupted=False,
                 peak=peak, apps=names)
    conn.execute("INSERT INTO anomaly VALUES(?,?,?)",(event_id,confirmed,json.dumps(event).encode()))
conn.commit()
conn.close()
tracked = json.dumps([dict(id=apps[0][0],name=apps[0][1])],ensure_ascii=False).encode().hex()
subprocess.run(["/usr/bin/defaults","write","local.lightmonitor.menu","historyTrackedApps","-data",tracked],check=True)
print("Created isolated synthetic data: 56 system minutes, three sample apps, two completed events.")
"""#
    try run("/usr/bin/python3", ["-c", seed])
    let metrics = "(cpu,network,memory,temperature,fans,disk,pressure)"
    try run("/usr/bin/open", [appURL.path, "--args", "-menuMetrics", metrics, "-menuMetricOrder", metrics,
                             "-recordLoad", "YES", "-recordAppHistory", "YES", "-recordSystemHistory", "YES"])
    let app = try waitFor("fixture LightMonitor launch") {
        NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == appURL && $0.isFinishedLaunching }
    }
    defer { app.terminate() }
    try run("/usr/bin/open", [appURL.path])
    let panel = try waitFor("fixture monitor panel") { VisiblePanel.find(pid: app.processIdentifier) }
    func capture(_ name: String) throws {
        Thread.sleep(forTimeInterval: 1.3)
        guard let live = VisiblePanel.find(pid: app.processIdentifier) else { throw CheckFailure("Missing " + name) }
        try run("/usr/sbin/screencapture", ["-x", "-o", "-l" + String(live.id), "work/" + name + ".png"])
    }
    panel.click(x: 250, y: 19)
    try capture("fixture-records")
    panel.click(x: 255, y: 63)
    try capture("fixture-history-list")
    panel.click(x: 61, y: 255)
    try capture("fixture-system-history")
    panel.click(x: 61, y: 246)
    panel.click(x: 65, y: 281)
    try capture("fixture-app-history")
    try run("/usr/bin/zip", ["-j", "dist/fixture-previews.zip", "work/fixture-records.png",
                             "work/fixture-history-list.png","work/fixture-system-history.png","work/fixture-app-history.png"])
    print("Synthetic-history screenshot capture completed (not physical hardware measurements).")
}

do {
    guard CommandLine.arguments.count == 2 else { throw CheckFailure("Expected path to built app") }
    try checkFixture(URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL)
    print("Fixture preview screenshots captured; inspect artifact to verify content.")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
