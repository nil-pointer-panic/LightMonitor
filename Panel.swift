import SwiftUI
import AppKit

enum DetailDemand { case none, hardware, cpu, memory }
enum Page { case system, residue }
enum Ranking { case cpu, memory, disk }

struct OverviewSample {
    var cpu: Int?
    var pressure = Pressure.unknown
    var history: [Rate?] = []
    var rate: Rate? { history.last ?? nil }
}

// Only the compact overview observes these readings. Ranking, footer and other
// controls do not have to redraw just because the two-second network tick fired.
final class OverviewReadings: ObservableObject {
    @Published private(set) var sample = OverviewSample()

    func update(cpu: Double?, pressure: Pressure, networkDue: Bool, rate: Rate?) {
        let roundedCPU = cpu.map { Int($0.rounded()) }
        guard networkDue || sample.cpu != roundedCPU || sample.pressure != pressure else { return }
        var next = sample
        next.cpu = roundedCPU
        next.pressure = pressure
        if networkDue {
            next.history.append(rate)
            if next.history.count > 30 { next.history.removeFirst() }
        }
        sample = next
    }
}

final class PanelState: ObservableObject {
    let overview = OverviewReadings()
    @Published var page: Page = .system { didSet { if oldValue != page { detailChanged?() } } }
    @Published var ranking: Ranking = .cpu { didSet { if oldValue != ranking { detailChanged?() } } }
    @Published var scrollSession: UInt = 0
    var detailChanged: (() -> Void)?
    var detailDemand: DetailDemand {
        switch (page, ranking) {
        case (.system, .cpu): return .cpu
        case (.system, .memory): return .memory
        case (.system, .disk): return .hardware
        case (.residue, _): return .none
        }
    }
    @Published var hardware: Hardware?
    @Published var capacitySnapshot: CapacitySnapshot?
    @Published var capacityInterval = CapacityInterval.daily
    @Published var capacityFailed = false
    var volume: VolumeUsage? { capacitySnapshot?.usage }
    var changeCapacityInterval: ((CapacityInterval) -> Void)?
    var refreshCapacity: (() -> Void)?
    @Published var cpuRankingSnapshot: CPURankingSnapshot?
    var cpuApps: [AppUsage]? { cpuRankingSnapshot?.freshApps() }

    func expireCPURanking() {
        if cpuRankingSnapshot != nil, cpuApps == nil { cpuRankingSnapshot = nil }
    }
    @Published var memoryApps: [AppUsage] = []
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
        if !reviews.isEmpty { return "待确认 \(reviews.count) 项" }
        guard watcherEnabled else { return "已关闭" }
        return watcherReadFailed ? "目录暂不可读" : "已开启"
    }
    @Published var result = ""
    var scan: (() -> Void)?
    var trash: (() -> Void)?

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
private struct PanelPalette {
    let isDark: Bool

    private func rgb(_ color: UInt32) -> Color {
        Color(red: Double((color >> 16) & 255) / 255,
              green: Double((color >> 8) & 255) / 255,
              blue: Double(color & 255) / 255)
    }

    var foreground: Color { rgb(isDark ? 0xEDF2F8 : 0x1D2735) }
    var quiet: Color { rgb(isDark ? 0xB1BECF : 0x536173) }
    var surface: Color { rgb(isDark ? 0x20232A : 0xFCFCFD) }
    var rule: Color { rgb(isDark ? 0x3A404B : 0xE1E4E9) }
    var control: Color { rgb(isDark ? 0x293444 : 0xEFF2F7) }
    var selectedControl: Color { rgb(isDark ? 0x2F466A : 0xE8EFFD) }
    var controlAccent: Color { rgb(isDark ? 0xA2C2FF : 0x225CCE) }
    var onAccent: Color { rgb(isDark ? 0x19263B : 0xFFFFFF) }
    var amber: Color { rgb(isDark ? 0xF2BF78 : 0x865216) }
    var success: Color { rgb(isDark ? 0x8CDAB3 : 0x137451) }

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
            .foregroundStyle(selected ? palette.controlAccent : palette.quiet)
            .background(selected ? palette.selectedControl : palette.control,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

private struct PanelSegments<Value: Hashable>: View {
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
        HStack(spacing: 3) {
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

private func capacity(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal)
}

private struct TrafficPlot: View {
    let history: [Rate?]
    let palette: PanelPalette
    var body: some View {
        Canvas { context, size in
            let ceiling = max(1024, history.compactMap { $0 }.map { max($0.up, $0.down) }.max() ?? 0)
            var grid = Path()
            let gridlines: [CGFloat] = [0.2, 0.55, 0.9]
            for fraction in gridlines {
                let y = size.height * fraction
                grid.move(to: CGPoint(x: 1, y: y))
                grid.addLine(to: CGPoint(x: size.width - 1, y: y))
            }
            context.stroke(grid, with: .color(palette.rule), lineWidth: 0.5)
            for isUp in [true, false] {
                let color = isUp ? palette.quiet : palette.controlAccent
                var segment: [CGPoint] = []
                func stroke() {
                    guard let first = segment.first, let last = segment.last else { return }
                    var line = Path()
                    line.move(to: first)
                    for point in segment.dropFirst() { line.addLine(to: point) }
                    if !isUp {
                        var area = line
                        area.addLine(to: CGPoint(x: last.x, y: size.height))
                        area.addLine(to: CGPoint(x: first.x, y: size.height))
                        area.closeSubpath()
                        context.fill(area, with: .color(color.opacity(0.085)))
                    }
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: isUp ? 1.15 : 1.65,
                                                                                  lineJoin: .round, dash: isUp ? [3, 2] : []))
                    if segment.count == 1 { context.fill(Path(ellipseIn: CGRect(x: first.x - 1, y: first.y - 1, width: 2, height: 2)), with: .color(color)) }
                    segment.removeAll(keepingCapacity: true)
                }
                for (i, sample) in history.enumerated() {
                    guard let sample else { stroke(); continue }
                    let x = 1 + CGFloat(30 - history.count + i) / 29 * (size.width - 2)
                    let y = size.height - 2 - (isUp ? sample.up : sample.down) / ceiling * (size.height - 6)
                    segment.append(CGPoint(x: x, y: y))
                }
                stroke()
            }
        }
        .accessibilityLabel("最近一分钟的上传和下载速率，共用纵轴")
    }
}

private struct LiveOverview: View {
    @ObservedObject var readings: OverviewReadings
    @Environment(\.colorScheme) private var colorScheme
    let openMemory: () -> Void

    private var palette: PanelPalette { PanelPalette(isDark: colorScheme == .dark) }

    var body: some View {
        let sample = readings.sample
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 9) {
                VStack(alignment: .leading, spacing: 3) {
                    label("整机 CPU")
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(sample.cpu.map { String($0) } ?? "—")
                            .font(.system(size: 26, weight: .semibold)).monospacedDigit()
                        if sample.cpu != nil {
                            Text("%").font(.system(size: 13, weight: .medium)).foregroundStyle(palette.quiet)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button(action: openMemory) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 3) {
                            label("内存压力")
                            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.controlAccent)
                        }
                        Text(sample.pressure.name)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(palette.pressure(sample.pressure))
                            .lineLimit(1).minimumScaleFactor(0.65)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 2) {
                    label("网络 · 整机")
                    rateLine(sample.rate?.down, label: "下载", arrow: "arrow.down")
                    rateLine(sample.rate?.up, label: "上传", arrow: "arrow.up")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .center, spacing: 5) {
                TrafficPlot(history: sample.history, palette: palette).frame(height: 21)
                Text("近 1 分钟").font(.system(size: 9)).foregroundStyle(palette.quiet)
            }
        }
        .padding(.horizontal, 16).padding(.top, 9).padding(.bottom, 9)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(palette.quiet)
    }

    private func rateLine(_ rate: Double?, label: String, arrow: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: arrow).frame(width: 9).foregroundStyle(palette.quiet)
            Text(speed(rate)).fontWeight(.medium).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label + " " + speed(rate))
    }
}

// Use the same outline for the SwiftUI material, AppKit blur and mouse events.
let monitorPanelCornerRadius: CGFloat = 13
private let monitorHeaderHeight: CGFloat = 44
let monitorPanelShape = RoundedRectangle(cornerRadius: monitorPanelCornerRadius, style: .continuous)

var supportsLiquidGlassPanel: Bool {
#if LIGHTMONITOR_LIQUID_GLASS
    if #available(macOS 26.0, *) { return true }
#endif
    return false
}

struct PanelContent: View {
    @Environment(\.colorScheme) private var colorScheme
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

    private var panelBackground: some View {
        VStack(spacing: 0) {
            titleMaterial.frame(height: monitorHeaderHeight)
            palette.surface
        }
    }

    @ViewBuilder
    private var titleMaterial: some View {
        if reduceTransparency {
            palette.surface
        } else {
            let top = UnevenRoundedRectangle(topLeadingRadius: monitorPanelCornerRadius,
                                             topTrailingRadius: monitorPanelCornerRadius)
#if LIGHTMONITOR_LIQUID_GLASS
            if #available(macOS 26.0, *) {
                top.fill(palette.surface.opacity(0.68)).glassEffect(.regular, in: top)
            } else {
                top.fill(palette.surface.opacity(0.82))
            }
#else
            top.fill(palette.surface.opacity(0.82))
#endif
        }
    }
}

struct MonitorPanel: View {
    @Environment(\.colorScheme) private var colorScheme
    private var palette: PanelPalette { PanelPalette(isDark: colorScheme == .dark) }
    @StateObject private var updater = UpdateChecker()
    @AppStorage("memoryRankingAsPercent") private var memoryAsPercent = false
    @AppStorage("cpuRankingScope") private var cpuRankingScope = RankingScope.topTen
    @AppStorage("memoryRankingScope") private var memoryRankingScope = RankingScope.topTen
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
    private var sensors: String? {
        guard let hardware = state.hardware else { return nil }
        var pieces: [String] = []
        if let temperature = hardware.temperature { pieces.append(String(format: "CPU 温度 %.0f°C", temperature)) }
        let speeds = hardware.fans?.compactMap { $0 }.map { String(format: "%.0f", $0) } ?? []
        if !speeds.isEmpty { pieces.append("风扇 " + speeds.joined(separator: " / ") + " RPM") }
        return pieces.isEmpty ? nil : pieces.joined(separator: "   ·   ")
    }
    var body: some View {
        VStack(spacing: 0) {
            panelHeader
            if state.page == .system {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            let selectRanking: (Ranking) -> Void = { category in
                                state.ranking = category
                                scroll.scrollTo("ranking", anchor: .top)
                            }
                            LiveOverview(readings: state.overview) { selectRanking(.memory) }
                            Rectangle().fill(palette.rule).frame(height: 0.5).padding(.horizontal, 16)
                            rankingHeader.id("ranking")
                            ranking
                            hostDetails { selectRanking(.disk) }
                        }
                    }
                }
                .id(state.scrollSession)
            } else {
                Rectangle().fill(palette.rule).frame(height: 1)
                residues.frame(maxHeight: .infinity, alignment: .topLeading)
            }
            if updater.noticeTag != nil || !updater.message.isEmpty {
                updateNotice
            }
            HStack {
                Image(systemName: "cpu").foregroundStyle(palette.quiet)
                Text(state.hardware?.chip ?? "CPU").foregroundStyle(palette.quiet)
                Spacer()
                Button("活动监视器") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                }.foregroundStyle(palette.controlAccent)
                Spacer()
                Button(updater.checking ? "检查中…" : "检查更新") { updater.check() }
                    .foregroundStyle(palette.controlAccent)
                    .disabled(updater.checking || updater.installing)
                Spacer()
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.disabled(updater.installing).help("退出LightMonitor").accessibilityLabel("退出LightMonitor")
            }.font(.system(size: 11, weight: .medium)).padding(.horizontal, 16)
             .frame(height: 34)
             .background(palette.control)
             .overlay(alignment: .top) { Rectangle().fill(palette.rule).frame(height: 0.5) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
         .scrollIndicators(.never)
         .foregroundStyle(palette.foreground).buttonStyle(.plain)
    }

    private var panelHeader: some View {
        HStack(spacing: 8) {
            if state.page == .system {
                HStack(spacing: 7) {
                    Text("LightMonitor").font(.system(size: 16, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("实时监控").font(.system(size: 10)).foregroundStyle(palette.quiet)
                }
            } else {
                Button { state.page = .system } label: {
                    Label("返回监控", systemImage: "chevron.left")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            Spacer(minLength: 0)
            Button(action: appearancePreference.cycle) {
                Image(systemName: appearancePreference.mode.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.controlAccent)
                    .frame(width: 28, height: 26)
                    .background(palette.control, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(palette.rule, lineWidth: 0.5) }
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("面板外观")
            .accessibilityValue(appearancePreference.mode.title)
            .accessibilityHint("切换为" + appearancePreference.mode.next.title)
            .help("当前外观为" + appearancePreference.mode.title + "，点击切换为" + appearancePreference.mode.next.title)
        }
        .padding(.horizontal, 16)
        .frame(height: monitorHeaderHeight)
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

    private func hostDetails(showDisk: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(palette.rule).frame(height: 0.5)
            Text("本机详情").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.quiet)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 10).padding(.bottom, 3)
            Button(action: showDisk) {
                detailRow("磁盘详情", symbol: "internaldrive", value: diskSummary)
            }
            Button { state.page = .residue } label: {
                detailRow("卸载嗅探", symbol: "trash", value: state.watcherStatus,
                          notice: !state.reviews.isEmpty || state.watcherReadFailed)
            }
            if let sensors {
                Text(sensors).font(.system(size: 10)).foregroundStyle(palette.quiet)
                    .padding(.top, 4).padding(.bottom, 5)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private var diskSummary: String {
        guard let volume = state.volume, volume.total > 0 else { return "容量暂不可读" }
        let used = Double(volume.used) / Double(volume.total) * 100
        return String(format: "%.0f%% · 可用 %.0f / %.0f GB", used, Double(volume.free) / 1e9, Double(volume.total) / 1e9)
    }

    private func detailRow(_ title: String, symbol: String, value: String, notice: Bool = false) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).frame(width: 15).foregroundStyle(palette.quiet)
            Text(title)
            Spacer(minLength: 5)
            Text(value).foregroundStyle(notice ? palette.amber : palette.quiet)
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.controlAccent)
        }
        .font(.system(size: 11))
        .frame(minHeight: 26)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var rankingScope: Binding<RankingScope> {
        switch state.ranking {
        case .cpu: return $cpuRankingScope
        case .memory: return $memoryRankingScope
        case .disk: return $diskRankingScope
        }
    }

    private var rankingHeader: some View {
        HStack {
            Text("应用占用").font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            PanelSegments(label: "排行显示范围", selection: rankingScope,
                          options: [(.topTen, "前 10"), (.all, "全部")])
                .controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 7)
    }

    private var ranking: some View {
        VStack(spacing: 9) {
            HStack {
                PanelSegments(label: "应用占用", selection: $state.ranking,
                              options: [(.cpu, "CPU"), (.memory, "内存"), (.disk, "磁盘")])
                Spacer()
                if state.ranking == .disk {
                    Button(state.scanning ? "统计中…" : "重算安装包") { state.scan?() }.disabled(state.scanning)
                } else if state.ranking == .memory {
                    PanelSegments(label: "内存显示单位", selection: $memoryAsPercent,
                                  options: [(false, "数值"), (true, "百分比")])
                        .controlSize(.small)
                        .help("百分比为应用物理内存足迹占本机物理内存的比例")
                }
            }.font(.caption)
            if state.ranking == .disk {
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
                        Text("可用 " + capacity(snapshot.usage.free))
                        Spacer()
                        Text(snapshot.date.formatted(.dateTime.month().day().hour().minute().second()))
                            .help("上次成功更新容量的时间")
                    }
                    if state.capacityFailed { Text("读取失败").foregroundStyle(palette.amber) }
                    Button("刷新容量") { state.refreshCapacity?() }.foregroundStyle(palette.controlAccent)
                }.font(.caption2).foregroundStyle(palette.quiet)
            }
            switch state.ranking {
            case .cpu:
                LazyVStack(spacing: 0) {
                    let currentApps = state.cpuApps
                    if let apps = currentApps, !apps.isEmpty {
                        metricTableHeader("CPU %", "内存 %")
                        ForEach(cpuRankingScope.visible(apps).indices, id: \.self) { index in
                            let app = apps[index]
                            metricTableRow(app.name, cpuValue(app.cpuPercent), memoryPercent(app.bytes),
                                           path: app.path)
                        }
                    } else {
                        Text(currentApps == nil ? "—" : "暂无可读取的应用 CPU 数据")
                            .accessibilityLabel(currentApps == nil ? "正在采样 CPU" : "暂无可读取的应用 CPU 数据")
                            .foregroundStyle(palette.quiet).padding()
                    }
                }.id("cpu-ranking")
            case .memory:
                LazyVStack(spacing: 0) {
                    if state.memoryApps.isEmpty {
                        Text("等待读取应用内存").foregroundStyle(palette.quiet).padding()
                    } else {
                        metricTableHeader(memoryAsPercent ? "内存 %" : "内存", "CPU %")
                        ForEach(memoryRankingScope.visible(state.memoryApps).indices, id: \.self) { index in
                            let app = state.memoryApps[index]
                            metricTableRow(app.name, memoryValue(app.bytes), cpuValue(app.cpuPercent),
                                           path: app.path)
                        }
                    }
                }.id("memory-ranking")
            case .disk:
                LazyVStack(spacing: 0) {
                    ForEach(diskRankingScope.visible(state.packages)) { app in
                        row(app.url.deletingPathExtension().lastPathComponent, (app.partial ? "部分 " : "") + (app.bytes.map(capacity) ?? "—"), path: app.url.path)
                    }
                    if state.packages.isEmpty { Text(state.scanning ? "正在统计应用安装包…" : "暂无应用数据").foregroundStyle(palette.quiet).padding() }
                }.id("disk-ranking")
            }
        }.padding(.horizontal, 16).padding(.bottom, 10)
         .onAppear { if state.ranking == .disk && !state.scanned { state.scan?() } }
         .onChange(of: state.ranking) { _, r in if r == .disk && !state.scanned { state.scan?() } }
    }
    private func metricTableHeader(_ primary: String, _ secondary: String) -> some View {
        HStack(spacing: 6) {
            Text("应用").frame(maxWidth: .infinity, alignment: .leading)
            Text(primary).frame(width: 70, alignment: .trailing)
            Text(secondary).frame(width: 54, alignment: .trailing)
        }
        .font(.caption).foregroundStyle(palette.quiet)
        .padding(.horizontal, 6).padding(.vertical, 5)
        .accessibilityAddTraits(.isHeader)
    }

    private func metricTableRow(_ name: String, _ primary: String, _ secondary: String,
                                path: String) -> some View {
        HStack(spacing: 6) {
            Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(primary).monospacedDigit().frame(width: 70, alignment: .trailing)
            Text(secondary).monospacedDigit().foregroundStyle(palette.quiet)
                .frame(width: 54, alignment: .trailing)
        }
        .font(.system(size: 12)).padding(.horizontal, 6).padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }
        .help(path)
    }

    private func row(_ name: String, _ amount: String, path: String) -> some View {
        HStack { Text(name).lineLimit(1); Spacer(); Text(amount).monospacedDigit().foregroundStyle(palette.quiet) }
            .font(.system(size: 12)).padding(.vertical, 7).overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }.help(path)
    }

    @ViewBuilder private var residues: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("卸载嗅探", isOn: Binding(get: { state.watcherEnabled }, set: { state.changeWatcherEnabled?($0) }))
                .toggleStyle(.switch).font(.headline)
            Divider()
            Text("卸载残留").font(.headline)
            if let review = state.reviews.first {
                Text(review.app.name)
                HStack {
                    Toggle("全选", isOn: Binding(get: {
                        state.selection.count == review.files.count
                    }, set: { selectAll in
                        state.selection = selectAll ? Set(review.files) : []
                    })).toggleStyle(.checkbox)
                    Spacer()
                    Text("已选 \(state.selection.count) / \(review.files.count) 项")
                        .font(.caption).foregroundStyle(palette.quiet)
                }
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(review.files) { file in
                            Toggle(isOn: Binding(get: { state.selection.contains(file) }, set: {
                                if $0 { state.selection.insert(file) } else { state.selection.remove(file) }
                            })) { Text((file.url.path as NSString).abbreviatingWithTildeInPath).font(.caption).fixedSize(horizontal: false, vertical: true) }
                            .toggleStyle(.checkbox)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("保留") { state.keepSelected() }.buttonStyle(.bordered)
                        .help("忽略所选项目，保留原文件")
                    Spacer()
                    Button("删除") { state.trash?() }.buttonStyle(.borderedProminent)
                        .help("将所选项目移到废纸篓")
                }.disabled(state.selection.isEmpty)
            } else {
                Text("暂无待确认的文件").foregroundStyle(palette.quiet)
            }
            if !state.result.isEmpty { ScrollView { Text(state.result).font(.caption).textSelection(.enabled) }.frame(maxHeight: 65) }
            Spacer(minLength: 0)
        }.disabled(state.cleaning).frame(maxWidth: .infinity, alignment: .leading).padding(16)
    }
}
