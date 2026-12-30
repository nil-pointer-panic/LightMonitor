import SwiftUI
import AppKit

enum DetailDemand { case none, cpu, memory, network, disk, records }
enum Page { case system, residue, menu, application, records, device }

final class PanelState: ObservableObject {
    let device = DeviceModel()
    @Published var page: Page = .system {
        didSet {
            guard oldValue != page else { return }
            if oldValue == .device { device.close() }
            detailChanged?()
        }
    }
    func showDevice(_ tab: DeviceTab) {
        page = .device
        device.open(tab)
    }
    @Published var metric: PanelMetric = .cpu { didSet { if oldValue != metric { detailChanged?() } } }
    @Published var cards = CardLayout(UserDefaults.standard.stringArray(forKey: CardLayout.key)) {
        didSet {
            if cards != oldValue { UserDefaults.standard.set(cards.items.map(\.rawValue), forKey: CardLayout.key) }
        }
    }
    @Published var pinned = false
    @Published var backgroundTrend = UserDefaults.standard.object(forKey: "backgroundTrend") as? Bool ?? true {
        didSet {
            guard oldValue != backgroundTrend else { return }
            UserDefaults.standard.set(backgroundTrend, forKey: "backgroundTrend")
            configureBackgroundTrend?(backgroundTrend)
        }
    }
    var configureBackgroundTrend: ((Bool) -> Void)?
    @Published var collectTraffic = UserDefaults.standard.bool(forKey: "collectTraffic") {
        didSet { configureRecords?(collectTraffic, recordLoad) }
    }
    @Published var recordLoad = UserDefaults.standard.bool(forKey: "recordLoad") {
        didSet { configureRecords?(collectTraffic, recordLoad) }
    }
    @Published var trafficFailed = false
    @Published var totals: [TrafficTotal] = []
    @Published var events: [LoadEvent] = []
    @Published var recordTab: RecordTab = .anomaly
    var showTotals: Bool {
        get { recordTab == .traffic }
        set { recordTab = newValue ? .traffic : .anomaly }
    }
    @Published var storedEvents: [LoadEvent] = []
    var displayedEvents: [LoadEvent] {
        var merged = Dictionary(uniqueKeysWithValues: storedEvents.map { ($0.id, $0) })
        for event in events { merged[event.id] = event }
        return Array(merged.values.sorted { $0.date > $1.date }.prefix(1000))
    }
    @Published var historyFailed = false
    @Published var recordAppHistory = UserDefaults.standard.bool(forKey: "recordAppHistory") {
        didSet {
            UserDefaults.standard.set(recordAppHistory, forKey: "recordAppHistory")
            configureAppHistory?(recordAppHistory, recordSystemHistory, historyTracked)
        }
    }
    @Published var recordSystemHistory = UserDefaults.standard.bool(forKey: "recordSystemHistory") {
        didSet {
            UserDefaults.standard.set(recordSystemHistory, forKey: "recordSystemHistory")
            configureAppHistory?(recordAppHistory, recordSystemHistory, historyTracked)
        }
    }
    @Published var historyTracked = HistoryApp.loadTracked() {
        didSet {
            if let data = try? JSONEncoder().encode(historyTracked) { UserDefaults.standard.set(data, forKey: "historyTrackedApps") }
            configureAppHistory?(recordAppHistory, recordSystemHistory, historyTracked)
        }
    }
    func toggleHistoryTrack(_ app: HistoryApp) {
        if historyTracked.contains(where: { $0.id == app.id }) { historyTracked.removeAll { $0.id == app.id } }
        else if historyTracked.count < 10 { historyTracked.append(app) }
    }
    var configureAppHistory: ((Bool, Bool, [HistoryApp]) -> Void)?
    var loadHistoryApps: ((@escaping ([HistoryApp]) -> Void) -> Void)?
    var loadHistoryPoints: ((HistoryApp, Int, @escaping ([HistoryPoint]) -> Void) -> Void)?
    var clearAppHistory: ((@escaping (Bool) -> Void) -> Void)?
    var retryHistory: (() -> Void)?
    var configureRecords: ((Bool, Bool) -> Void)?
    var clearRecords: ((Bool) -> Void)?
    @Published var scrollSession: UInt = 0
    var detailChanged: (() -> Void)?
    var detailDemand: DetailDemand {
        switch (page, metric) {
        case (.records, _): return .records
        case (.system, .cpu): return .cpu
        case (.system, .memory): return .memory
        case (.system, .network): return .network
        case (.system, .disk): return .disk
        case (.residue, _), (.menu, _), (.application, _), (.device, _): return .none
        }
    }
    @Published var metrics = MetricSnapshot()
    var hardware: Hardware? { metrics.hardware }
    var pressure: Pressure { metrics.pressure }
    @Published var selectedApp: AppUsage?
    @Published var menu = MenuLayout(UserDefaults.standard.stringArray(forKey: MenuLayout.key),
                                     order: UserDefaults.standard.stringArray(forKey: MenuLayout.orderKey)) {
        didSet {
            guard oldValue != menu else { return }
            UserDefaults.standard.set(menu.items.map(\.rawValue), forKey: MenuLayout.key)
            UserDefaults.standard.set(menu.order.map(\.rawValue), forKey: MenuLayout.orderKey)
            menuChanged?(menu)
        }
    }
    var menuChanged: ((MenuLayout) -> Void)?
    var menuReadings: MenuReadings { metrics.readings(layout: menu, disk: volume, rate: rate) }
    @Published var capacitySnapshot: CapacitySnapshot?
    @Published var capacityInterval = CapacityInterval.daily
    @Published var capacityFailed = false
    var volume: VolumeUsage? { capacitySnapshot?.usage }
    var changeCapacityInterval: ((CapacityInterval) -> Void)?
    var refreshCapacity: (() -> Void)?
    @Published var history = MonitorHistory()
    @Published var cpuApps: [AppUsage]?
    @Published var memoryApps: [AppUsage] = []
    @Published var traffic: TrafficReport = .waiting
    @Published var packages: [DiskApp] = []
    @Published var scanning = false
    @Published var scanned = false
    @Published var reviews: [Review] = []
    @Published var selection = Set<Residue>()
    @Published var cleaning = false
    @Published var watcherEnabled = true
    @Published var watcherReadFailed = false
    var changeWatcherEnabled: ((Bool) -> Void)?
    var watcherStatus: String {
        guard watcherEnabled else { return "已关闭" }
        if !reviews.isEmpty { return "待确认 \(reviews.count) 项" }
        return watcherReadFailed ? "目录暂不可读" : "已开启"
    }
    @Published var result = ""
    var scan: (() -> Void)?
    var trash: (() -> Void)?
    @Published var rate: Rate?

    func updateReviews(_ found: [Review], installed: Set<String>) {
        let superseded = Set(found.map { $0.app.id.lowercased() })
        let firstID = reviews.first?.id
        if !reviews.isEmpty {
            reviews.removeAll {
                let id = $0.app.id.lowercased()
                return installed.contains(id) || superseded.contains(id)
            }
        }
        if !found.isEmpty { reviews.append(contentsOf: found) }
        if firstID != reviews.first?.id {
            selection.removeAll()
            result = ""
        }
    }

    func keepSelected() {
        guard !cleaning, !selection.isEmpty else { return }
        finishSelection(selection, message: "已保留 \(selection.count) 项。")
    }

    func finishSelection(_ handled: Set<Residue>, message: String) {
        guard !reviews.isEmpty else { return }
        reviews[0].files.removeAll { handled.contains($0) }
        if reviews[0].files.isEmpty { reviews.removeFirst() }
        selection.removeAll()
        result = message
    }
}

// Keep all custom panel colors in one appearance-aware palette.
struct PanelPalette {
    let isDark: Bool

    var foreground: Color { isDark ? Color(white: 0.99) : Color(white: 0.051) }
    var surface: Color {
        isDark ? Color(red: 0.076, green: 0.085, blue: 0.105) : .white
    }
    var glassTint: Color { surface.opacity(isDark ? 0.65 : 0.56) }
    var glassEdge: LinearGradient {
        LinearGradient(colors: [.white.opacity(isDark ? 0.42 : 0.9), .white.opacity(0.15), .black.opacity(0.14)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    var quiet: Color {
        isDark ? Color(red: 0.79, green: 0.81, blue: 0.85) : Color(red: 0.30, green: 0.32, blue: 0.36)
    }
    var controlAccent: Color {
        isDark ? Color(red: 0.47, green: 0.72, blue: 1) : Color(red: 0.015, green: 0.34, blue: 0.77)
    }
    var onAccent: Color { isDark ? Color(white: 0.06) : .white }
    var rule: Color { foreground.opacity(isDark ? 0.105 : 0.075) }
    var stripe: Color { controlAccent.opacity(isDark ? 0.05 : 0.035) }
    var tile: Color { Color.white.opacity(isDark ? 0.07 : 0.22) }

    // Dark cards need their own contrast when the glass sits over a bright window.
    var cardAccent: Color { isDark ? Color(red: 0.63, green: 0.83, blue: 1) : controlAccent }
    var cardDetail: Color { isDark ? Color(red: 0.87, green: 0.90, blue: 0.94) : quiet }
    var cardBorder: Color { isDark ? .white.opacity(0.24) : rule }
    func cardFill(selected: Bool) -> Color {
        if !isDark { return selected ? controlAccent.opacity(0.11) : tile }
        return selected
            ? Color(red: 0.06, green: 0.15, blue: 0.26).opacity(0.72)
            : Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.62)
    }

    var amber: Color {
        isDark ? Color(red: 1.0, green: 0.69, blue: 0.13) : Color(red: 0.57, green: 0.36, blue: 0.04)
    }
    var upload: Color {
        isDark ? Color(red: 0.40, green: 0.69, blue: 1) : Color(red: 0.10, green: 0.42, blue: 0.88)
    }
    var download: Color {
        isDark ? Color(red: 0.18, green: 0.89, blue: 0.66) : Color(red: 0.0, green: 0.54, blue: 0.39)
    }
    var temperature: Color {
        isDark ? Color(red: 1.0, green: 0.51, blue: 0.32) : Color(red: 0.72, green: 0.26, blue: 0.12)
    }
    var success: Color {
        isDark ? Color(red: 0.25, green: 0.88, blue: 0.62) : Color(red: 0.0, green: 0.51, blue: 0.32)
    }

    func pressure(_ pressure: Pressure) -> Color {
        switch pressure {
        case .normal: return success
        case .warning: return amber
        case .critical: return isDark ? Color(red: 1.0, green: 0.59, blue: 0.56) : Color(red: 0.67, green: 0.13, blue: 0.16)
        case .unknown: return quiet
        }
    }
}

// Draw the selection from its binding so the active window never changes its tint.
private struct SegmentButtonStyle: ButtonStyle {
    let selected: Bool
    let palette: PanelPalette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected ? palette.cardAccent : palette.foreground)
            .background(selected ? palette.cardFill(selected: true) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(palette.cardAccent.opacity(0.32), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
            }
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct PanelSegments<Value: Hashable>: View {
    let label: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.controlSize) private var controlSize
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focused: Value?

    var body: some View {
        let palette = PanelPalette(isDark: scheme == .dark)
        let compact = controlSize == .small
        HStack(spacing: 1) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = selection == option.value
                Button {
                    if !selected { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: compact ? 11 : 12, weight: selected ? .semibold : .medium))
                        .padding(.horizontal, compact ? 7 : 9)
                        .frame(minWidth: compact ? 34 : 42, minHeight: compact ? 18 : 21)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SegmentButtonStyle(selected: selected, palette: palette))
                .focused($focused, equals: option.value)
            }
        }
        .padding(2)
        .background(palette.stripe, in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(palette.rule, lineWidth: 0.5).allowsHitTesting(false) }
        .fixedSize()
        .onKeyPress(.leftArrow) { moveFocus(by: layoutDirection == .leftToRight ? -1 : 1) }
        .onKeyPress(.rightArrow) { moveFocus(by: layoutDirection == .leftToRight ? 1 : -1) }
        .accessibilityRepresentation {
            Picker(label, selection: $selection) {
                ForEach(options.indices, id: \.self) { index in
                    Text(options[index].title).tag(options[index].value)
                }
            }.pickerStyle(.segmented)
        }
    }

    private func moveFocus(by step: Int) -> KeyPress.Result {
        guard let focused, let current = options.firstIndex(where: { $0.value == focused }) else { return .ignored }
        let next = current + step
        guard options.indices.contains(next) else { return .handled }
        selection = options[next].value
        self.focused = selection
        return .handled
    }
}

func capacity(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal)
}

enum HistoryWindow: Int, CaseIterable {
    case minute = 60, five = 300, quarter = 900, hour = 3600
    var duration: TimeInterval { Double(rawValue) }
    var title: String { self == .hour ? "1小时" : "\(rawValue / 60)分" }
}

private enum ProcessorChart: String {
    case load = "CPU", temperature = "温度", fan = "风扇"
}

struct TrendChart: View {
    let metric: PanelMetric
    let history: MonitorHistory
    let window: HistoryWindow
    let palette: PanelPalette
    var graphics: Trend? = nil
    @State private var processor = ProcessorChart.load

    private var series: Trend {
        if let graphics { return graphics }
        switch metric {
        case .cpu:
            switch processor {
            case .load: return history.cpu
            case .temperature: return history.temperature
            case .fan: return history.fans
            }
        case .memory: return history.memory
        case .network: return history.network
        case .disk: return history.disk
        }
    }
    private var dual: Bool { metric == .network || metric == .disk }
    private var primaryColor: Color {
        if metric == .memory { return palette.success }
        if metric == .cpu && processor == .temperature { return palette.temperature }
        return palette.upload
    }
    private func value(_ number: Double?) -> String {
        guard let number else { return "—" }
        if dual { return speed(number) }
        if metric == .cpu && processor == .fan { return String(format: "%.0f RPM", number) }
        if metric == .cpu && processor == .temperature { return String(format: "%.1f°C", number) }
        return String(format: "%.1f%%", number)
    }

    var body: some View {
        let plotEnd = max(history.end, graphics?.points.last?.time ?? 0)
        let samples = series.recent(window.duration, endingAt: plotEnd)
        let peak = samples.lazy.compactMap(\.primary).max()
        let second = samples.lazy.compactMap(\.secondary).max()
        let autoScale = dual || (metric == .cpu && processor != .load)
        let ceiling = autoScale ? max(dual ? 1024 : 1, peak ?? 0, second ?? 0) : 100
        VStack(spacing: 4) {
            HStack(spacing: 7) {
                if graphics != nil {
                    Label("GPU 使用率", systemImage: "waveform.path.ecg").foregroundStyle(primaryColor)
                } else if metric == .cpu {
                    PanelSegments(label: "处理器趋势", selection: $processor,
                                  options: [(.load, "CPU"), (.temperature, "温度"), (.fan, "风扇")])
                        .controlSize(.small)
                } else if !dual {
                    Text("内存使用率").foregroundStyle(primaryColor)
                }
                if dual {
                    Text("峰值").foregroundStyle(palette.quiet)
                    Text((metric == .disk ? "读取 " : "上传 ") + value(peak)).foregroundStyle(primaryColor)
                    Text((metric == .disk ? "写入 " : "下载 ") + value(second)).foregroundStyle(palette.download)
                    Spacer(minLength: 0)
                } else {
                    Spacer(minLength: 0)
                    Text("峰值 " + value(peak)).foregroundStyle(primaryColor)
                }
            }.font(.system(size: 11, weight: .medium)).monospacedDigit()
             .lineLimit(1).minimumScaleFactor(0.8).frame(height: 22)
            Canvas { context, size in
                let height = size.height - 5
                var guides = Path()
                for y in [2, 2 + height / 2, 2 + height] {
                    guides.move(to: CGPoint(x: 0, y: y))
                    guides.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(guides, with: .color(palette.rule), lineWidth: 0.5)
                let end = plotEnd
                func draw(_ key: KeyPath<Trend.Point, Double?>, color: Color) {
                    var segment: [CGPoint] = []
                    func stroke() {
                        guard let first = segment.first, let last = segment.last else { return }
                        var line = Path()
                        line.move(to: first)
                        for point in segment.dropFirst() { line.addLine(to: point) }
                        var area = line
                        area.addLine(to: CGPoint(x: last.x, y: height + 2))
                        area.addLine(to: CGPoint(x: first.x, y: height + 2))
                        area.closeSubpath()
                        context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.25), color.opacity(0.04)]),
                                                                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                        context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                        context.fill(Path(ellipseIn: CGRect(x: last.x - 1.8, y: last.y - 1.8, width: 3.6, height: 3.6)), with: .color(color))
                        segment.removeAll(keepingCapacity: true)
                    }
                    var previous: TimeInterval?
                    for point in samples {
                        guard let value = point[keyPath: key] else { stroke(); continue }
                        // Break the line when sampling paused, e.g. while the panel was closed.
                        if let previous, Trend.hasGap(previous: previous, next: point.time,
                                                       maximum: graphics != nil ? 6 : metric == .network || metric == .disk ? 6 : 8) { stroke() }
                        previous = point.time
                        let x = 2 + (1 - (end - point.time) / window.duration) * (size.width - 4)
                        let y = 2 + height * (1 - min(1, max(0, value / ceiling)))
                        segment.append(CGPoint(x: x, y: y))
                    }
                    stroke()
                }
                draw(\.primary, color: primaryColor)
                if dual { draw(\.secondary, color: palette.download) }
            }
            .frame(height: 46)
            .overlay {
                if peak == nil {
                    Text(graphics != nil && !series.points.isEmpty ? "当前设备未提供 GPU 读数" : metric == .cpu && processor != .load ? "暂无传感器读数" : "等待采样…")
                        .font(.caption).foregroundStyle(palette.quiet).allowsHitTesting(false)
                } else {
                    ChartCursor(samples: samples, end: plotEnd, duration: window.duration, palette: palette) { point in
                        if dual {
                            return (metric == .network ? "上传 " : "读取 ") + value(point.primary)
                                + (metric == .network ? "   下载 " : "   写入 ") + value(point.secondary)
                        }
                        return (graphics != nil ? "GPU" : metric == .cpu ? processor.rawValue : "内存") + "  " + value(point.primary)
                    }
                }
            }
            .accessibilityLabel((graphics != nil ? "GPU" : metric == .cpu ? processor.rawValue : metric.chartLabel) + "，最近" + window.title)
        }.padding(.vertical, 6)
    }
}

// Keep mouse events local to this overlay; the plot doesn't re-render on every move.
private struct ChartCursor: View {
    let samples: ArraySlice<Trend.Point>
    let end: TimeInterval
    let duration: TimeInterval
    let palette: PanelPalette
    let describe: (Trend.Point) -> String
    @State private var fraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 4)
            ZStack(alignment: .topLeading) {
                Color.clear
                if let fraction {
                    let target = end - duration * (1 - fraction)
                    let point = Trend.nearest(samples, at: target)
                    let time = point?.time ?? target
                    let label = Date(timeIntervalSinceReferenceDate: time).formatted(.dateTime.hour().minute().second())
                    Rectangle().fill(palette.controlAccent).frame(width: 1)
                        .offset(x: 2 + width * (1 - (end - time) / duration))
                    Text(label + "   " + (point.map(describe) ?? "无采样"))
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .frame(width: geometry.size.width, height: 22)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 5))
                        .offset(y: -26).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let position): fraction = min(1, max(0, (position.x - 2) / width))
                case .ended: fraction = nil
                }
            }
        }
    }
}

// Use the same outline for Liquid Glass and the AppKit window.
let monitorPanelCornerRadius: CGFloat = 13
let monitorPanelShape = RoundedRectangle(cornerRadius: monitorPanelCornerRadius, style: .continuous)

struct PanelContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var palette: PanelPalette { PanelPalette(isDark: colorScheme == .dark) }
    let state: PanelState
    let appearancePreference: PanelAppearancePreference

    var body: some View {
        MonitorPanel(state: state, appearancePreference: appearancePreference)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                panelBackground
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    @ViewBuilder
    private var panelBackground: some View {
        if reduceTransparency {
            monitorPanelShape.fill(palette.surface)
        } else if contrast == .increased {
            Color.clear.glassEffect(.regular, in: monitorPanelShape)
        } else {
            // Blur the clear glass alone. Extend it past the outline so the
            // blur doesn't leave a transparent strip around the panel.
            let radius: CGFloat = 5.5
            Color.clear.glassEffect(.clear, in: Rectangle())
                .blur(radius: radius)
                .padding(-2 * radius)
                .clipShape(monitorPanelShape)
                .overlay(monitorPanelShape.fill(palette.glassTint))
                .overlay(monitorPanelShape.strokeBorder(palette.glassEdge, lineWidth: 0.75))
        }
    }
}

struct MonitorPanel: View {
    private static let buildSuffix = (Bundle.main.object(forInfoDictionaryKey: "LightMonitorBuildLabel") as? String)
        .map { "（\($0)）" } ?? ""
    @Environment(\.colorScheme) private var colorScheme
    private var palette: PanelPalette { PanelPalette(isDark: colorScheme == .dark) }
    @StateObject private var updater = UpdateChecker()
    @AppStorage("historyWindow") private var window = HistoryWindow.minute
    @AppStorage("memoryRankingAsPercent") private var memoryAsPercent = false
    @AppStorage("cpuRankingScope") private var cpuRankingScope = RankingScope.topTen
    @AppStorage("memoryRankingScope") private var memoryRankingScope = RankingScope.topTen
    @AppStorage("networkRankingScope") private var networkRankingScope = RankingScope.topTen
    @AppStorage("networkSort") private var networkSort = TrafficSort.total
    @AppStorage("diskRankingScope") private var diskRankingScope = RankingScope.topTen
    private let physicalMemory = ProcessInfo.processInfo.physicalMemory
    private func memoryValue(_ bytes: UInt64) -> String {
        memoryAsPercent ? memoryPercent(bytes) : capacity(Int64(bytes))
    }
    private func cpuValue(_ percent: Double?) -> String {
        percent.map { String(format: "%.1f%%", $0) } ?? "—"
    }
    private func memoryPercent(_ bytes: UInt64) -> String {
        guard physicalMemory > 0 else { return "—" }
        let percent = 100 * Double(bytes) / Double(physicalMemory)
        if bytes > 0 && percent < 0.1 { return "< 0.1%" }
        return String(format: "%.1f%%", percent)
    }
    @ObservedObject var state: PanelState
    @ObservedObject var appearancePreference: PanelAppearancePreference
    private var temperature: String { state.hardware?.temperature.map { String(format: "%.0f°C", $0) } ?? "—" }
    private var rpm: String {
        guard let fans = state.hardware?.fans else { return "—" }
        return fans.isEmpty ? "无风扇" : fans.map { $0.map { String(format: "%.0f", $0) } ?? "—" }.joined(separator: " / ")
    }
    private var diskPercent: String {
        state.volume.map { String(format: "%.0f%%", Double($0.used) / Double($0.total) * 100) } ?? "—"
    }
    var body: some View {
        VStack(spacing: 0) {
            panelHeader
            if state.page == .system {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        overview
                        Rectangle().fill(palette.rule).frame(height: 1)
                        rankingHeader
                        ranking
                    }
                }
                .id(state.scrollSession)
            } else {
                Rectangle().fill(palette.rule).frame(height: 1)
                Group {
                    if state.page == .device {
                        DeviceView(model: state.device, history: state.history, window: $window, palette: palette)
                    } else if state.page == .records {
                        RecordsView(state: state, palette: palette)
                    } else if state.page == .menu {
                        MenuEditor(state: state, palette: palette)
                    } else if state.page == .application, let app = state.selectedApp {
                        ApplicationDetails(app: app, palette: palette, state: state)
                    } else {
                        ResiduePanel(state: state, palette: palette)
                    }
                }.frame(maxHeight: .infinity, alignment: .topLeading)
            }
            if updater.noticeTag != nil || !updater.message.isEmpty {
                updateNotice
            }
            HStack {
                Button { state.showDevice(.hardware) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                        Text(state.hardware?.chip ?? "硬件与网络").lineLimit(1).truncationMode(.tail)
                        Image(systemName: "chevron.right").font(.system(size: 9))
                    }.foregroundStyle(palette.controlAccent).contentShape(Rectangle())
                }.help("查看硬件与网络").accessibilityLabel("硬件与网络")
                Spacer()
                Button("活动监视器") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                }.foregroundStyle(palette.controlAccent)
                Spacer()
                Button("官网") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/nil-pointer-panic/LightMonitor/releases/latest")!)
                }.foregroundStyle(palette.controlAccent).help("在 GitHub 下载最新正式版")
                Spacer()
                Button(updater.checking ? "检查中…" : "检查更新") { updater.check() }
                    .foregroundStyle(palette.controlAccent)
                    .disabled(updater.checking || updater.installing)
                Spacer()
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.disabled(updater.installing).help("退出LightMonitor").accessibilityLabel("退出LightMonitor")
            }.font(.system(size: 11, weight: .medium)).padding(.horizontal, 16)
             .frame(height: 34)
             .background(palette.stripe)
             .overlay(alignment: .top) { Rectangle().fill(palette.rule).frame(height: 0.5) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
         .scrollIndicators(.never)
         .foregroundStyle(palette.foreground).buttonStyle(.plain)
    }

    private var panelHeader: some View {
        HStack(spacing: 6) {
            if state.page == .system {
                Text("系统监控")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let version = updater.installedVersionText {
                    Text(verbatim: version + Self.buildSuffix).minimumScaleFactor(0.75)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.quiet)
                        .lineLimit(1)
                }
            } else {
                Button { state.page = .system; state.selectedApp = nil } label: {
                    Label("返回监控", systemImage: "chevron.left")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            Spacer(minLength: 0)
            if state.page == .system {
                Button { state.page = .residue } label: {
                    HStack(spacing: 4) {
                        Circle().fill(watcherTint).frame(width: 6, height: 6)
                        Text(state.reviews.isEmpty ? "卸载嗅探" : "待确认 \(state.reviews.count)")
                    }.font(.system(size: 11, weight: .medium)).padding(.horizontal, 6)
                     .frame(height: 26).background(palette.tile, in: RoundedRectangle(cornerRadius: 7))
                }.help("卸载嗅探 · " + state.watcherStatus).accessibilityValue(state.watcherStatus)
                Button { state.page = .records } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .frame(width: 28, height: 26)
                        .background(palette.tile, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(palette.controlAccent)
                }.help("异常记录与累计流量").accessibilityLabel("异常记录与累计流量")
                Button { state.page = .menu } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 28, height: 26)
                        .background(palette.tile, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(palette.controlAccent)
                }.accessibilityLabel("自定义菜单栏").help("自定义菜单栏")
            } else {
                Text(state.page == .device ? "硬件与网络" : state.page == .records ? "本次运行记录" : state.page == .menu ? "菜单栏设置" : state.page == .application ? "应用详情" : "卸载嗅探")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(palette.quiet)
            }
            Button { state.pinned.toggle() } label: {
                Image(systemName: state.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(state.pinned ? Color.white : palette.controlAccent)
                    .frame(width: 28, height: 26)
                    .background(state.pinned ? Color.accentColor : palette.tile, in: RoundedRectangle(cornerRadius: 7))
            }.help(state.pinned ? "取消固定" : "固定面板")
             .accessibilityLabel(state.pinned ? "取消固定" : "固定面板")
            Button(action: appearancePreference.cycle) {
                Image(systemName: appearancePreference.mode.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.controlAccent)
                    .frame(width: 28, height: 26)
                    .background(palette.tile, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(palette.rule, lineWidth: 0.5) }
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("面板外观")
            .accessibilityValue(appearancePreference.mode.title)
            .accessibilityHint("切换为" + appearancePreference.mode.next.title)
            .help("当前外观为" + appearancePreference.mode.title + "，点击切换为" + appearancePreference.mode.next.title)
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
    }

    private var updateNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tag = updater.noticeTag {
                HStack {
                    Text("发现新版本 " + tag)
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if !updater.installing {
                        Button { updater.dismissNotice() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.quiet)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭此版本的更新提示")
                        .help("关闭此版本的更新提示")
                    }
                }
            }
            if !updater.message.isEmpty || updater.installing || (!updater.canInstall && updater.downloadURL != nil) {
                HStack(spacing: 8) {
                    if !updater.message.isEmpty {
                        Text(updater.message).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if updater.installing {
                        ProgressView().controlSize(.small)
                    } else if !updater.canInstall, let url = updater.downloadURL {
                        Link("前往下载", destination: url).foregroundStyle(palette.controlAccent)
                    }
                }
                .font(.caption)
            }
            if updater.canInstall && !updater.installing {
                Button { updater.install() } label: {
                    Label("安装更新", systemImage: "arrow.down.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 25)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.controlAccent)
                .foregroundStyle(palette.onAccent)
                .controlSize(.large)
                .disabled(updater.checking)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func metricCard(_ metric: PanelMetric, _ label: String, _ value: String = "", _ detail: String = "") -> some View {
        let selected = state.metric == metric
        let shape = RoundedRectangle(cornerRadius: 10)
        return Button { state.metric = metric } label: {
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    if metric == .memory { Circle().fill(palette.pressure(state.pressure)).frame(width: 6, height: 6) }
                    Text(label).font(.system(size: 11, weight: .medium))
                }.foregroundStyle(selected ? palette.cardAccent : palette.cardDetail)
                if metric == .network {
                    VStack(alignment: .leading, spacing: 5) {
                        networkSpeed(state.rate?.up, upload: true)
                        networkSpeed(state.rate?.down, upload: false)
                    }.frame(height: 44)
                } else {
                    Text(value).font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(selected ? palette.cardAccent : palette.foreground)
                    Text(detail).font(.system(size: 10.5, weight: palette.isDark ? .medium : .regular))
                        .monospacedDigit().foregroundStyle(palette.cardDetail)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.78)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity).frame(height: 78)
            .background(palette.cardFill(selected: selected), in: shape)
            .overlay { shape.strokeBorder(selected ? palette.cardAccent : palette.cardBorder, lineWidth: selected ? 1 : 0.5) }
            .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
         .accessibilityHint("查看" + metric.chartLabel + "趋势")
    }

    private func networkSpeed(_ bytes: Double?, upload: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: upload ? "arrow.up" : "arrow.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(upload ? palette.upload : palette.download)
            Text(speed(bytes)).monospacedDigit()
        }
        .font(.system(size: 11.5, weight: .semibold))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((upload ? "上传 " : "下载 ") + speed(bytes))
    }

    private func memorySummary(_ m: MemoryUsage) -> String {
        String(format: "%.1f / %.0f GB", Double(m.used) / 1073741824, Double(m.total) / 1073741824)
    }

    private var overview: some View {
        VStack(spacing: 0) {
            MetricCardStrip(layout: $state.cards) { metric in
                switch metric {
                case .cpu:
                    metricCard(.cpu, "整机 CPU", state.metrics.cpu.map { String(format: "%.0f%%", $0) } ?? "—", temperature)
                case .memory:
                    metricCard(.memory, "内存" + (state.pressure == .unknown ? "" : " · " + state.pressure.name),
                               state.metrics.memory.map { String(format: "%.0f%%", $0.percent) } ?? "—",
                               state.metrics.memory.map(memorySummary) ?? "暂不可读")
                case .network:
                    metricCard(.network, "网速")
                case .disk:
                    metricCard(.disk, "磁盘占用", diskPercent, state.volume.map { "可用 " + gb($0.free) } ?? "暂不可读")
                }
            }.padding(.top, 7)
            HStack(spacing: 4) {
                HStack(spacing: 3) {
                    Image(systemName: "fanblades")
                    Text(state.hardware?.fans?.compactMap { $0 }.max().map { String(format: "%.0f RPM", $0) } ?? rpm)
                }.frame(maxWidth: .infinity, alignment: .leading).help("风扇转速（RPM）：" + rpm)
                PanelSegments(label: "历史范围", selection: $window,
                              options: HistoryWindow.allCases.map { ($0, $0.title) }).controlSize(.small)
                Text(state.metrics.memory?.swap.map { "交换 " + ($0 == 0 ? "0 MB" : capacity(Int64($0))) } ?? "交换 —")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.font(.system(size: 11)).foregroundStyle(palette.quiet).monospacedDigit()
             .lineLimit(1).minimumScaleFactor(0.78).frame(height: 31)
            Rectangle().fill(palette.rule).frame(height: 0.5)
            TrendChart(metric: state.metric, history: state.history, window: window, palette: palette)
        }.padding(.horizontal, 14)
    }

    private var watcherTint: Color {
        guard state.watcherEnabled else { return palette.quiet }
        if state.watcherReadFailed || !state.reviews.isEmpty { return palette.amber }
        return palette.success
    }

    private func gb(_ bytes: Int64) -> String { String(format: "%.0f GB", Double(bytes) / 1e9) }

    private var rankingScope: Binding<RankingScope> {
        switch state.metric {
        case .cpu: return $cpuRankingScope
        case .memory: return $memoryRankingScope
        case .disk: return $diskRankingScope
        case .network: return $networkRankingScope
        }
    }

    private var rankingHeader: some View {
        HStack {
            PanelSegments(label: "监控指标", selection: $state.metric,
                          options: state.cards.items.map { ($0, $0.title) })
            Spacer()
            PanelSegments(label: "排行显示范围", selection: rankingScope,
                          options: [(.topTen, "前 10"), (.all, "全部")]).controlSize(.small)
        }.padding(.horizontal, 14).padding(.top, 12)
    }

    private var ranking: some View {
        VStack(spacing: 8) {
            if state.metric == .memory || state.metric == .disk {
                HStack {
                    Text(state.metric == .disk ? "应用安装包" : "内存显示").foregroundStyle(palette.quiet)
                    Spacer()
                    if state.metric == .disk {
                        Button(state.scanning ? "统计中…" : "重算安装包") { state.scan?() }
                            .disabled(state.scanning).foregroundStyle(palette.controlAccent)
                    } else {
                        PanelSegments(label: "内存显示单位", selection: $memoryAsPercent,
                                      options: [(false, "数值"), (true, "百分比")])
                            .controlSize(.small)
                            .help("百分比为应用物理内存足迹占本机物理内存的比例")
                    }
                }.font(.caption)
            }
            if state.metric == .disk {
                HStack(spacing: 8) {
                    Text("容量更新").foregroundStyle(palette.quiet)
                    PanelSegments(label: "容量更新",
                                  selection: Binding(get: { state.capacityInterval },
                                                     set: { state.changeCapacityInterval?($0) }),
                                  options: CapacityInterval.allCases.map { ($0, $0.title) })
                        .controlSize(.small)
                }.font(.caption)
                HStack {
                    if let snapshot = state.capacitySnapshot {
                        Text("共 " + gb(snapshot.usage.total))
                        Spacer()
                        Text(snapshot.date.formatted(.dateTime.month().day().hour().minute().second()))
                            .help("上次成功更新容量的时间")
                    }
                    if state.capacityFailed { Text("读取失败").foregroundStyle(palette.amber) }
                    Button("刷新容量") { state.refreshCapacity?() }.foregroundStyle(palette.controlAccent)
                }.font(.caption2).foregroundStyle(palette.quiet)
            }
            switch state.metric {
            case .cpu:
                LazyVStack(spacing: 0) {
                    if let apps = state.cpuApps, !apps.isEmpty {
                        metricTableHeader("CPU %", "内存 %")
                        ForEach(cpuRankingScope.visible(apps)) { app in
                            metricTableRow(app, cpuValue(app.cpuPercent), memoryPercent(app.bytes))
                        }
                    } else {
                        Text(state.cpuApps == nil ? "正在采样 CPU…" : "暂无可读取的应用 CPU 数据")
                            .foregroundStyle(palette.quiet).padding()
                    }
                }.id("cpu-ranking")
            case .memory:
                LazyVStack(spacing: 0) {
                    if state.memoryApps.isEmpty {
                        Text("等待读取应用内存").foregroundStyle(palette.quiet).padding()
                    } else {
                        metricTableHeader(memoryAsPercent ? "内存 %" : "内存", "CPU %")
                        ForEach(memoryRankingScope.visible(state.memoryApps)) { app in
                            metricTableRow(app, memoryValue(app.bytes), cpuValue(app.cpuPercent))
                        }
                    }
                }.id("memory-ranking")
            case .disk:
                LazyVStack(spacing: 0) {
                    ForEach(diskRankingScope.visible(state.packages)) { app in
                        row(app.url.deletingPathExtension().lastPathComponent, (app.partial ? "部分 " : "") + (app.bytes.map(capacity) ?? "—"), path: app.url.path)
                    }
                    if state.packages.isEmpty { Text(state.scanning || !state.scanned ? "正在统计应用安装包…" : "暂无应用数据").foregroundStyle(palette.quiet).padding() }
                }.id("disk-ranking")
            case .network:
                networkRanking
            }
        }.padding(.horizontal, 14).padding(.vertical, 8)
    }

    private let speedColumn: CGFloat = 79

    private var networkRanking: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Button { state.showDevice(.network) } label: {
                    Label("网络详情", systemImage: "network")
                }.font(.caption).foregroundStyle(palette.controlAccent)
                Divider().frame(height: 12)
                totalsLink
            }
            networkTable
        }.id("network-ranking")
    }

    private var totalsLink: some View {
        Button {
            state.showTotals = true
            state.page = .records
        } label: {
            HStack {
                Label("应用累计流量", systemImage: "chart.bar")
                Spacer()
                Text(state.collectTraffic ? (state.trafficFailed ? "等待重试" : "记录中") : "未开启")
                Image(systemName: "chevron.right")
            }.contentShape(Rectangle())
        }.font(.caption).foregroundStyle(palette.controlAccent)
    }

    private var networkTable: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                sortHeading(.total, "应用 · 合计").frame(maxWidth: .infinity, alignment: .leading)
                sortHeading(.upload, "上传").frame(width: speedColumn, alignment: .trailing)
                sortHeading(.download, "下载").frame(width: speedColumn, alignment: .trailing)
                Color.clear.frame(width: 12, height: 1)
            }.padding(.horizontal, 6).padding(.vertical, 5)
            switch state.traffic {
            case .waiting:
                Text("正在采样应用网速…").foregroundStyle(palette.quiet).padding(.vertical, 12)
            case .unavailable:
                Text("暂时无法读取应用网速，将自动重试。")
                    .foregroundStyle(palette.quiet).padding(.vertical, 12)
            case .ready(let rows):
                if rows.isEmpty {
                    Text("当前没有检测到应用流量").foregroundStyle(palette.quiet).padding(.vertical, 12)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(networkRankingScope.visible(networkSort.ranked(rows))) { row in
                            if let app = row.app {
                                metricTableRow(app, speed(row.rate.up), speed(row.rate.down), rate: row.rate)
                            } else {
                                trafficProcessRow(row)
                            }
                        }
                    }
                }
            }
            Text("含本机连接和代理转发，合计可能与网卡速率不同。")
                .font(.caption2).foregroundStyle(palette.quiet)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            DisclosureGroup("近 1 分钟网卡统计") { networkSummary }
                .font(.caption).foregroundStyle(palette.quiet)
        }
    }

    private func sortHeading(_ sort: TrafficSort, _ label: String) -> some View {
        let selected = networkSort == sort
        return Button { networkSort = sort } label: {
            HStack(spacing: 3) {
                if sort != .total {
                    Image(systemName: sort == .upload ? "arrow.up" : "arrow.down")
                        .foregroundStyle(sort == .upload ? palette.upload : palette.download)
                }
                Text(label)
                if selected { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
            }.contentShape(Rectangle())
        }
        .font(.caption.weight(selected ? .semibold : .regular))
        .foregroundStyle(selected ? palette.controlAccent : palette.quiet)
        .help("按" + (sort == .total ? "上传和下载合计" : label) + "速度从高到低排列")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func trafficProcessRow(_ row: AppTraffic) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "terminal").frame(width: 19, height: 19).foregroundStyle(palette.quiet)
            Text(row.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(speed(row.rate.up)).frame(width: speedColumn, alignment: .trailing)
            Text(speed(row.rate.down)).frame(width: speedColumn, alignment: .trailing)
            Color.clear.frame(width: 12, height: 1)
        }
        .font(.system(size: 12)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 6).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name + "，上传 " + speed(row.rate.up) + "，下载 " + speed(row.rate.down))
        .help("独立进程 · " + row.name + " · " + row.id)
    }

    private var networkSummary: some View {
        let samples = state.history.network.recent(60, endingAt: state.history.end)
        let upload = samples.compactMap(\.primary)
        let download = samples.compactMap(\.secondary)
        return VStack(spacing: 0) {
            HStack {
                Text("网络速率")
                Spacer()
                Text("Wi-Fi 与以太网合计")
            }.font(.caption).foregroundStyle(palette.quiet).padding(.vertical, 5)
            Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 10) {
                GridRow {
                    Text("方向").frame(width: 52, alignment: .leading)
                    Text("当前").frame(maxWidth: .infinity, alignment: .trailing)
                    Text("平均").frame(maxWidth: .infinity, alignment: .trailing)
                    Text("峰值").frame(maxWidth: .infinity, alignment: .trailing)
                }.font(.caption).foregroundStyle(palette.quiet)
                Divider()
                transferRow("上传", color: palette.upload, current: state.rate?.up, values: upload)
                Divider()
                transferRow("下载", color: palette.download, current: state.rate?.down, values: download)
            }
            .font(.system(size: 12)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 6).padding(.vertical, 10)
        }
    }

    private func transferRow(_ title: String, color: Color, current: Double?, values: [Double]) -> some View {
        GridRow {
            HStack(spacing: 5) {
                Capsule().fill(color).frame(width: 11, height: 3)
                Text(title)
            }.gridColumnAlignment(.leading)
            Text(speed(current))
            Text(speed(values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)))
            Text(speed(values.max()))
        }
    }

    private func metricTableHeader(_ primary: String, _ secondary: String) -> some View {
        HStack(spacing: 6) {
            Text("应用").frame(maxWidth: .infinity, alignment: .leading)
            Text(primary).frame(width: 70, alignment: .trailing)
            Text(secondary).frame(width: 54, alignment: .trailing)
            Color.clear.frame(width: 12, height: 1)
        }
        .font(.caption).foregroundStyle(palette.quiet)
        .padding(.horizontal, 6).padding(.vertical, 5)
        .accessibilityAddTraits(.isHeader)
    }

    private func metricTableRow(_ app: AppUsage, _ primary: String, _ secondary: String, rate: Rate? = nil) -> some View {
        Button {
            var selection = app
            selection.transferRate = rate
            state.selectedApp = selection
            state.page = .application
        } label: {
            HStack(spacing: 6) {
                ApplicationIcon(path: app.path)
                Text(app.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text(primary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    .frame(width: rate == nil ? 70 : speedColumn, alignment: .trailing)
                Text(secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(rate == nil ? palette.quiet : palette.foreground)
                    .frame(width: rate == nil ? 54 : speedColumn, alignment: .trailing)
                Image(systemName: "ellipsis").frame(width: 12).foregroundStyle(palette.quiet)
            }
            .font(.system(size: 12)).padding(.horizontal, 6).padding(.vertical, 6)
            .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }
            .contentShape(Rectangle())
        }.help("查看应用详情和退出选项 · " + app.path)
         .accessibilityLabel(rate == nil ? "\(app.name)、\(primary)、\(secondary)" : "\(app.name)，上传 \(primary)，下载 \(secondary)")
         .accessibilityHint("查看进程详情和退出选项")
    }

    private func row(_ name: String, _ amount: String, path: String) -> some View {
        HStack {
            ApplicationIcon(path: path)
            Text(name).lineLimit(1)
            Spacer()
            Text(amount).monospacedDigit()
        }
        .font(.system(size: 12)).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }.help(path)
    }

}
