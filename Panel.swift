import SwiftUI
import AppKit

enum DetailDemand { case none, hardware, cpu, memory }
enum Page { case system, residue }
enum Ranking { case cpu, memory, disk }

final class PanelState: ObservableObject {
    @Published var page: Page = .system { didSet { if oldValue != page { detailChanged?() } } }
    @Published var ranking: Ranking = .cpu { didSet { if oldValue != ranking { detailChanged?() } } }
    @Published var tipX: CGFloat = 170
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
    @Published var cpuApps: [AppUsage]?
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
        guard watcherEnabled else { return "已关闭" }
        if !reviews.isEmpty { return "待确认 \(reviews.count) 项" }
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

    var foreground: Color { isDark ? .white : Color(red: 0.12, green: 0.13, blue: 0.17) }
    var surface: Color {
        isDark ? Color(red: 0.142, green: 0.148, blue: 0.191) : .white
    }
    var rule: Color { foreground.opacity(0.10) }
    var footer: Color { foreground.opacity(isDark ? 0.055 : 0.024) }
    var tile: Color { foreground.opacity(isDark ? 0.025 : 0.014) }
    var frostedTint: Color { surface.opacity(isDark ? 0.20 : 0.64) }
    var quiet: Color {
        isDark ? Color(red: 0.64, green: 0.65, blue: 0.70) : Color(red: 0.33, green: 0.35, blue: 0.42)
    }
    var amber: Color {
        isDark ? Color(red: 1.0, green: 0.69, blue: 0.13) : Color(red: 0.57, green: 0.36, blue: 0.04)
    }
    var upload: Color {
        isDark ? Color(red: 0.19, green: 0.60, blue: 1.0) : Color(red: 0.0, green: 0.33, blue: 0.76)
    }
    var download: Color {
        isDark ? Color(red: 0.06, green: 0.84, blue: 0.65) : Color(red: 0.0, green: 0.45, blue: 0.35)
    }
    var temperature: Color {
        isDark ? Color(red: 1.0, green: 0.51, blue: 0.32) : Color(red: 0.72, green: 0.26, blue: 0.12)
    }
    var success: Color {
        isDark ? Color(nsColor: .systemGreen) : Color(red: 0.10, green: 0.47, blue: 0.23)
    }

    func pressure(_ pressure: Pressure) -> Color {
        if isDark { return Color(nsColor: pressure.color) }
        switch pressure {
        case .normal: return success
        case .warning: return amber
        case .critical: return Color(red: 0.75, green: 0.16, blue: 0.19)
        case .unknown: return quiet
        }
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

struct AnchoredPanelShape: Shape {
    let tipX: CGFloat

    func path(in rect: CGRect) -> Path {
        let top = min(10, rect.height)
        let r = max(0, min(13, min(rect.width, rect.height - top) / 2))
        let x = min(max(tipX, r + 9), max(r + 9, rect.width - r - 9))
        let w = rect.width
        let h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: r, y: top))
        path.addLine(to: CGPoint(x: x - 9, y: top))
        path.addLine(to: CGPoint(x: x, y: 0))
        path.addLine(to: CGPoint(x: x + 9, y: top))
        path.addLine(to: CGPoint(x: w - r, y: top))
        path.addQuadCurve(to: CGPoint(x: w, y: top + r), control: CGPoint(x: w, y: top))
        path.addLine(to: CGPoint(x: w, y: h - r))
        path.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
        path.addLine(to: CGPoint(x: r, y: h))
        path.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
        path.addLine(to: CGPoint(x: 0, y: top + r))
        path.addQuadCurve(to: CGPoint(x: r, y: top), control: CGPoint(x: 0, y: top))
        path.closeSubpath()
        return path
    }
}

var supportsLiquidGlassPanel: Bool {
#if LIGHTMONITOR_LIQUID_GLASS
    if #available(macOS 26.0, *) { return true }
#endif
    return false
}

struct AnchoredPanelContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var palette: PanelPalette { PanelPalette(isDark: colorScheme == .dark) }
    @ObservedObject var state: PanelState

    var body: some View {
        let shape = AnchoredPanelShape(tipX: state.tipX)
        let content = MonitorPanel(state: state)
            .padding(.top, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(shape)

        if reduceTransparency {
            content.background { shape.fill(palette.surface) }
        } else {
            glassPanel(content.background {
                if !palette.isDark {
                    // A white glass tint still responds to the desktop. Keep the
                    // reading surface solid and leave the native glass rim visible.
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.white)
                        .padding(.horizontal, 4)
                        .padding(.top, 14)
                        .padding(.bottom, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }, shape: shape)
        }
    }

    @ViewBuilder
    private func glassPanel<Content: View>(_ content: Content, shape: AnchoredPanelShape) -> some View {
#if LIGHTMONITOR_LIQUID_GLASS
        if #available(macOS 26.0, *) {
            let material: Glass = palette.isDark ? .regular : .regular.tint(.white.opacity(0.60))
            content.background {
                Color.clear.glassEffect(material, in: shape)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            frostedPanel(content, shape: shape)
        }
#else
        frostedPanel(content, shape: shape)
#endif
    }

    private func frostedPanel<Content: View>(_ content: Content, shape: AnchoredPanelShape) -> some View {
        content.background { shape.fill(palette.frostedTint) }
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
            if state.page == .system {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            sectionTitle("系统监控")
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
                Button { state.page = .system } label: {
                    Label("返回监控", systemImage: "chevron.left")
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                Rectangle().fill(palette.rule).frame(height: 1)
                residues.frame(maxHeight: .infinity, alignment: .topLeading)
            }
            if updater.noticeTag != nil || !updater.message.isEmpty {
                updateNotice
                Rectangle().fill(palette.rule).frame(height: 1)
            }
            HStack {
                Image(systemName: "cpu").foregroundStyle(palette.quiet)
                Text(state.hardware?.chip ?? "CPU").foregroundStyle(palette.quiet)
                Spacer()
                Button("活动监视器") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
                }
                Spacer()
                Button(updater.checking ? "检查中…" : "检查更新") { updater.check() }
                    .disabled(updater.checking || updater.installing)
                Spacer()
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.disabled(updater.installing).help("退出LightMonitor").accessibilityLabel("退出LightMonitor")
            }.font(.system(size: 11, weight: .medium)).padding(.horizontal, 16)
             .frame(height: 34).background(palette.footer)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
         .scrollIndicators(.never)
         .foregroundStyle(palette.foreground).buttonStyle(.plain)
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
                        Link("前往下载", destination: url).foregroundStyle(palette.upload)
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
            Text(value).font(.system(size: 22, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.60)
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
                Button("磁盘详情") { selectRanking(.disk) }.foregroundStyle(palette.upload)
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
        guard state.watcherEnabled else { return palette.quiet }
        if state.watcherReadFailed || !state.reviews.isEmpty { return palette.amber }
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
            .background(RoundedRectangle(cornerRadius: 5).fill(palette.tile))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(palette.rule))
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
            Picker("排行显示范围", selection: rankingScope) {
                Text("前 10").tag(RankingScope.topTen)
                Text("全部").tag(RankingScope.all)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                .font(.caption).padding(.trailing, 16).padding(.top, 14)
        }
    }

    private var ranking: some View {
        VStack(spacing: 9) {
            HStack {
                Picker("应用占用", selection: $state.ranking) {
                    Text("CPU").tag(Ranking.cpu)
                    Text("内存").tag(Ranking.memory)
                    Text("磁盘").tag(Ranking.disk)
                }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if state.ranking == .disk {
                    Button(state.scanning ? "统计中…" : "重算安装包") { state.scan?() }.disabled(state.scanning)
                } else if state.ranking == .memory {
                    Picker("内存显示单位", selection: $memoryAsPercent) {
                        Text("数值").tag(false)
                        Text("百分比").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                     .help("百分比为应用物理内存足迹占本机物理内存的比例")
                }
            }.font(.caption)
            if state.ranking == .disk {
                HStack(spacing: 8) {
                    Text("容量更新").foregroundStyle(palette.quiet)
                    Picker("容量更新", selection: Binding(get: { state.capacityInterval }, set: { state.changeCapacityInterval?($0) })) {
                        ForEach(CapacityInterval.allCases, id: \.self) { interval in
                            Text(interval.title).tag(interval)
                        }
                    }.pickerStyle(.segmented).labelsHidden().controlSize(.small)
                }.font(.caption)
                HStack {
                    if let snapshot = state.capacitySnapshot {
                        Text("可用 " + gb(snapshot.usage.free))
                        Spacer()
                        Text(snapshot.date.formatted(.dateTime.month().day().hour().minute().second()))
                            .help("上次成功更新容量的时间")
                    }
                    if state.capacityFailed { Text("读取失败").foregroundStyle(palette.amber) }
                    Button("刷新容量") { state.refreshCapacity?() }.foregroundStyle(palette.upload)
                }.font(.caption2).foregroundStyle(palette.quiet)
            }
            switch state.ranking {
            case .cpu:
                LazyVStack(spacing: 0) {
                    if let apps = state.cpuApps, !apps.isEmpty {
                        metricTableHeader("CPU %", "内存 %")
                        ForEach(cpuRankingScope.visible(apps).indices, id: \.self) { index in
                            let app = apps[index]
                            metricTableRow(app.name, cpuValue(app.cpuPercent), memoryPercent(app.bytes),
                                           path: app.path, shaded: index.isMultiple(of: 2) == false)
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
                        ForEach(memoryRankingScope.visible(state.memoryApps).indices, id: \.self) { index in
                            let app = state.memoryApps[index]
                            metricTableRow(app.name, memoryValue(app.bytes), cpuValue(app.cpuPercent),
                                           path: app.path, shaded: index.isMultiple(of: 2) == false)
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
        .background { if shaded { RoundedRectangle(cornerRadius: 5).fill(palette.footer) } }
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
