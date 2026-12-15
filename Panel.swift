import SwiftUI
import AppKit

enum DetailDemand { case none, hardware, cpu, memory }
enum Page { case system, residue }
enum Ranking { case cpu, memory, disk }

final class PanelState: ObservableObject {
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
    @Published var pressure: Pressure = .unknown
    @Published var capacitySnapshot: CapacitySnapshot?
    @Published var capacityInterval = CapacityInterval.daily
    @Published var capacityFailed = false
    var volume: VolumeUsage? { capacitySnapshot?.usage }
    var changeCapacityInterval: ((CapacityInterval) -> Void)?
    var refreshCapacity: (() -> Void)?
    @Published var history: [Rate?] = []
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
    var rate: Rate? { history.last ?? nil }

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

    var foreground: Color { isDark ? .white : Color(white: 0.10) }
    var surface: Color {
        isDark ? Color(red: 28 / 255, green: 29 / 255, blue: 32 / 255) : .white
    }
    var glassWash: LinearGradient {
        LinearGradient(colors: [surface.opacity(isDark ? 0.70 : 0.63),
                                surface.opacity(isDark ? 0.56 : 0.49)],
                       startPoint: .top, endPoint: .bottom)
    }
    var quiet: Color { isDark ? Color(white: 0.81) : Color(white: 0.27) }
    var controlAccent: Color {
        isDark ? Color(red: 139 / 255, green: 219 / 255, blue: 203 / 255)
               : Color(red: 24 / 255, green: 104 / 255, blue: 96 / 255)
    }
    var onAccent: Color { isDark ? Color(red: 0.06, green: 0.17, blue: 0.16) : .white }
    var rule: Color { foreground.opacity(isDark ? 0.15 : 0.12) }
    var stripe: Color { foreground.opacity(isDark ? 0.055 : 0.035) }
    var tile: Color { Color.white.opacity(isDark ? 0.07 : 0.22) }
    var amber: Color {
        isDark ? Color(red: 1.0, green: 0.69, blue: 0.13) : Color(red: 0.57, green: 0.36, blue: 0.04)
    }
    var upload: Color {
        isDark ? Color(red: 0.44, green: 0.76, blue: 1.0) : Color(red: 0.0, green: 0.29, blue: 0.65)
    }
    var download: Color {
        isDark ? Color(red: 0.37, green: 0.87, blue: 0.72) : Color(red: 0.0, green: 0.36, blue: 0.28)
    }
    var temperature: Color {
        isDark ? Color(red: 1.0, green: 0.51, blue: 0.32) : Color(red: 0.72, green: 0.26, blue: 0.12)
    }
    var success: Color {
        isDark ? Color(red: 0.49, green: 0.86, blue: 0.58) : Color(red: 0.06, green: 0.37, blue: 0.17)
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
            .foregroundStyle(selected ? palette.onAccent : palette.foreground)
            .background(selected ? palette.controlAccent : Color.clear, in: RoundedRectangle(cornerRadius: 5))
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

private func capacity(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal)
}

private struct TrafficPlot: View {
    let history: [Rate?]
    let palette: PanelPalette
    var body: some View {
        Canvas { context, size in
            let ceiling = max(1024, history.compactMap { $0 }.map { max($0.up, $0.down) }.max() ?? 0)
            for isUp in [true, false] {
                let color = isUp ? palette.upload : palette.download
                var segment: [CGPoint] = []
                func stroke() {
                    guard let first = segment.first, let last = segment.last else { return }
                    var line = Path()
                    line.move(to: first)
                    for point in segment.dropFirst() { line.addLine(to: point) }
                    var area = line
                    area.addLine(to: CGPoint(x: last.x, y: size.height))
                    area.addLine(to: CGPoint(x: first.x, y: size.height))
                    area.closeSubpath()
                    context.fill(area, with: .color(color.opacity(0.19)))
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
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

// Use the same outline for the SwiftUI material, AppKit blur and mouse events.
let monitorPanelCornerRadius: CGFloat = 13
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

    @ViewBuilder
    private var panelBackground: some View {
        if reduceTransparency {
            monitorPanelShape.fill(palette.surface)
        } else {
            // Leave the native highlight visible around the light panel.
            let wash = monitorPanelShape.inset(by: palette.isDark ? 0 : 1).fill(palette.glassWash)
#if LIGHTMONITOR_LIQUID_GLASS
            if #available(macOS 26.0, *) {
                wash.glassEffect(.regular, in: monitorPanelShape)
            } else {
                wash
            }
#else
            wash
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
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            overview { category in
                                state.ranking = category
                                scroll.scrollTo("ranking", anchor: .top)
                            }
                            Rectangle().fill(palette.rule).frame(height: 1)
                            rankingHeader.id("ranking")
                            ranking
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
             .background(palette.stripe)
             .overlay(alignment: .top) { Rectangle().fill(palette.rule).frame(height: 0.5) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
         .scrollIndicators(.never)
         .foregroundStyle(palette.foreground).buttonStyle(.plain)
    }

    private var panelHeader: some View {
        HStack(spacing: 8) {
            if state.page == .system {
                Text("系统监控")
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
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

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 14, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 16).padding(.top, 14)
    }

    private func metric(_ value: String, _ label: String, color: Color? = nil) -> some View {
        VStack(spacing: 7) {
            Text(value).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.60)
                .foregroundStyle(color ?? palette.foreground)
            Text(label).font(.system(size: 12)).foregroundStyle(palette.quiet)
        }.frame(maxWidth: .infinity)
    }

    private func overview(selectRanking: @escaping (Ranking) -> Void) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                metric(temperature, "CPU 温度", color: palette.temperature)
                metric(rpm, "风扇转速 · RPM")
                metric(diskPercent, "磁盘占用")
            }.padding(.vertical, 15)
            Rectangle().fill(palette.rule).frame(height: 1)
            HStack(spacing: 8) {
                Image(systemName: "internaldrive").frame(width: 17).foregroundStyle(palette.quiet)
                if let v = state.volume {
                    Text("可用 ").foregroundStyle(palette.quiet) + Text(gb(v.free)) + Text(" / 共 ").foregroundStyle(palette.quiet) + Text(gb(v.total))
                } else { Text("磁盘容量暂不可读").foregroundStyle(palette.quiet) }
                Spacer()
                Button("磁盘详情") { selectRanking(.disk) }.foregroundStyle(palette.controlAccent)
            }.font(.system(size: 12)).padding(.top, 12)
            HStack(spacing: 10) {
                Image(systemName: "globe").frame(width: 17).foregroundStyle(palette.quiet)
                network(state.rate?.up, symbol: "arrow.up.to.line", tint: palette.upload, label: "上传")
                network(state.rate?.down, symbol: "arrow.down.to.line", tint: palette.download, label: "下载")
                Spacer()
                Text("近 1 分钟").font(.system(size: 10)).foregroundStyle(palette.quiet)
            }.padding(.top, 9)
            TrafficPlot(history: state.history, palette: palette).frame(height: 42).padding(.vertical, 7)
            HStack(spacing: 8) {
                tile("内存压力", symbol: "memorychip", value: state.pressure.name, tint: palette.pressure(state.pressure)) {
                    selectRanking(.memory)
                }
                tile("卸载嗅探", symbol: "trash", value: state.watcherStatus,
                     tint: watcherTint) { state.page = .residue }
            }.padding(.bottom, 11)
        }.padding(.horizontal, 16)
    }

    private var watcherTint: Color {
        if !state.reviews.isEmpty { return palette.amber }
        guard state.watcherEnabled else { return palette.quiet }
        if state.watcherReadFailed { return palette.amber }
        return palette.success
    }

    private func gb(_ bytes: Int64) -> String { String(format: "%.0f GB", Double(bytes) / 1e9) }
    private func network(_ bytes: Double?, symbol: String, tint: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(tint).fontWeight(.bold)
            Text(speed(bytes)).monospacedDigit()
        }.font(.system(size: 12)).accessibilityElement(children: .ignore).accessibilityLabel(label + " " + speed(bytes))
    }

    private func tile(_ title: String, symbol: String, value: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack { Image(systemName: symbol).foregroundStyle(palette.quiet); Text(title).fontWeight(.semibold); Spacer() }
                HStack { Circle().fill(tint).frame(width: 5, height: 5); Text(value); Spacer(); Image(systemName: "chevron.right").font(.caption2).foregroundStyle(palette.quiet) }
                    .foregroundStyle(tint)
            }.font(.system(size: 12)).padding(9)
            .background(palette.tile, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(palette.rule, lineWidth: 0.5) }
            .contentShape(Rectangle())
        }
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
            sectionTitle("应用占用")
            Spacer()
            PanelSegments(label: "排行显示范围", selection: rankingScope,
                          options: [(.topTen, "前 10"), (.all, "全部")])
                .controlSize(.small).padding(.trailing, 16).padding(.top, 14)
        }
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
                        Text("可用 " + gb(snapshot.usage.free))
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
                                           path: app.path, shaded: index.isMultiple(of: 2) == false)
                                .id(app.path)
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
                                           path: app.path, shaded: index.isMultiple(of: 2) == false)
                                .id(app.path)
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
        }.padding(14)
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
                                path: String, shaded: Bool) -> some View {
        HStack(spacing: 6) {
            Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(primary).monospacedDigit().frame(width: 70, alignment: .trailing)
            Text(secondary).monospacedDigit().foregroundStyle(palette.quiet)
                .frame(width: 54, alignment: .trailing)
        }
        .font(.system(size: 12)).padding(.horizontal, 6).padding(.vertical, 6)
        .background { if shaded { RoundedRectangle(cornerRadius: 5).fill(palette.stripe) } }
        .contentShape(Rectangle())
        .contextMenu { applicationActions(name: name, path: path) }
        .help(path)
    }

    private func row(_ name: String, _ amount: String, path: String) -> some View {
        HStack { Text(name).lineLimit(1); Spacer(); Text(amount).monospacedDigit().foregroundStyle(palette.quiet) }
            .font(.system(size: 12)).padding(.vertical, 7)
            .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }
            .contentShape(Rectangle())
            .contextMenu { applicationActions(name: name, path: path) }
            .help(path)
    }

    @ViewBuilder
    private func applicationActions(name: String, path: String) -> some View {
        Button("复制应用名称") {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(name, forType: .string)
        }
        Button("在访达中显示") {
            // The app may be gone by the time the user opens the menu.
            guard FileManager.default.fileExists(atPath: path) else { NSSound.beep(); return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
        }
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
