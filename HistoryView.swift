import SwiftUI

// Query only on entry, selection or explicit refresh, not each sampling tick.
struct AppHistoryView: View {
    @ObservedObject var state: PanelState
    let palette: PanelPalette
    @State private var apps: [HistoryApp] = []
    @State private var selected: HistoryApp?
    @State private var clearing = false
    @State private var loading = false
    @State private var request = UUID()

    private var choices: [HistoryApp] {
        let tracked = Set(state.historyTracked.map(\.id))
        return state.historyTracked + apps.filter { !tracked.contains($0.id) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("记录应用历史", isOn: $state.recordAppHistory).toggleStyle(.switch).controlSize(.small)
                Spacer()
                Button("刷新") { reload() }.disabled(loading)
                Button("清空") { clearing = true }
            }.font(.system(size: 12, weight: .medium))
            Toggle("保存整机历史", isOn: $state.recordSystemHistory).toggleStyle(.switch).controlSize(.small)
                .font(.system(size: 12, weight: .medium))
            Text("整机历史复用基础趋势，关闭后台趋势时仅在面板打开期间采集，不增加进程扫描。应用历史开启后，每分钟保存已观察样本。CPU、内存、上传、下载各前 5 名及指定应用；流量仅在原有应用流量采集运行时记录。关注名单从下一分钟生效。最长保留 7 天，容量不足时优先淘汰旧分钟。")
                .font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            if state.historyFailed { HistoryFailureView(state: state, palette: palette) }
            Divider()
            HStack {
                Text("关注应用 \(state.historyTracked.count)/10").foregroundStyle(palette.quiet)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }.font(.caption)
            if let selected {
                Button { self.selected = nil } label: { Label("返回应用列表", systemImage: "chevron.left") }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(palette.controlAccent)
                ScrollView { AppHistoryDetail(state: state, app: selected, palette: palette) }
            } else {
                Button { selected = .system } label: {
                    HStack { Label("整机历史", systemImage: "chart.xyaxis.line"); Spacer(); Image(systemName: "chevron.right") }
                }.buttonStyle(.plain).foregroundStyle(palette.controlAccent).font(.system(size: 12)).padding(.vertical, 4)
                if choices.isEmpty {
                    Text("暂无应用历史；可在应用详情中添加关注。")
                        .font(.callout).foregroundStyle(palette.quiet).padding(.vertical, 20)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(choices) { app in
                            HStack {
                                Button { selected = app } label: {
                                    HStack { Text(app.name).lineLimit(1); Spacer(); Image(systemName: "chevron.right").font(.caption) }
                                }.buttonStyle(.plain)
                                HistoryTrackButton(state: state, app: app, palette: palette)
                            }.font(.system(size: 12)).padding(.vertical, 7)
                            Divider()
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }.onAppear { reload() }
         .alert("清空应用及系统分钟历史？", isPresented: $clearing) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                state.clearAppHistory? { success in
                    if success { selected = nil; reload() }
                }
            }
        } message: { Text("不影响异常记录或关注列表。此操作不可撤销。") }
    }
    private func reload() {
        guard let load = state.loadHistoryApps else { return }
        let token = UUID(); request = token; loading = true
        load { rows in
            guard request == token else { return }
            apps = rows; loading = false
        }
    }
}

struct HistoryFailureView: View {
    @ObservedObject var state: PanelState
    let palette: PanelPalette
    var body: some View {
        HStack {
            Text("历史存储暂不可用，已暂停写入。")
            Spacer()
            Button("重试") { state.retryHistory?() }
        }.font(.caption).foregroundStyle(palette.amber)
    }
}

struct HistoryTrackButton: View {
    @ObservedObject var state: PanelState
    let app: HistoryApp
    let palette: PanelPalette
    private var tracked: Bool { state.historyTracked.contains { $0.id == app.id } }
    var body: some View {
        Button { state.toggleHistoryTrack(app) } label: {
            Image(systemName: tracked ? "star.fill" : "star")
                .foregroundStyle(tracked ? palette.amber : palette.quiet)
        }.buttonStyle(.plain).help(tracked ? "取消关注" : "关注此应用（最多 10 个）")
         .accessibilityLabel(tracked ? "取消关注" : "关注应用")
         .disabled(!tracked && state.historyTracked.count >= 10)
    }
}

struct AppHistoryDetail: View {
    @ObservedObject var state: PanelState
    let app: HistoryApp
    let palette: PanelPalette
    @State private var minutes = 60
    @State private var charts: [HistoryChartData] = []
    @State private var partial = false
    @State private var totals = ""
    @State private var pressureText = ""
    @State private var end: Int64 = 0
    @State private var loading = false
    @State private var request = UUID()
    private var isSystem: Bool { app.id == HistoryApp.system.id }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(app.name).fontWeight(.medium).lineLimit(1)
                if !isSystem { HistoryTrackButton(state: state, app: app, palette: palette) }
                Spacer()
                Button("刷新") { reload() }.disabled(loading)
            }.font(.system(size: 12))
            PanelSegments(label: "历史范围", selection: $minutes, options: [(60, "1 小时"), (1440, "24 小时"), (10080, "7 天")])
            if loading { ProgressView().controlSize(.small) }
            else if charts.isEmpty { Text("该时段暂无已保存样本").font(.caption).foregroundStyle(palette.quiet) }
            else {
                ForEach(charts) { item in
                    HistoryChartView(data: item, palette: palette, end: end, minutes: minutes).equatable()
                }
                if !totals.isEmpty { Text(totals).font(.caption).foregroundStyle(palette.quiet) }
                if !pressureText.isEmpty { Text(pressureText).font(.caption).foregroundStyle(palette.quiet) }
            }
            if partial { Text("部分分钟候选过多，仅保留有限样本。统计并非完整总量。").font(.caption).foregroundStyle(palette.amber) }
            if !isSystem { Text("应用网络均值来自 nettop 有流量的样本，不等于全时段均速。").font(.caption).foregroundStyle(palette.quiet) }
            Text("仅展示已观察样本；空白不代表 0，非前列应用可能不连续。关闭记录不会删除历史。")
                .font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            if (isSystem ? !state.recordSystemHistory : !state.recordAppHistory) { Text(isSystem ? "整机历史采集已关闭" : "应用历史采集已关闭").font(.caption).foregroundStyle(palette.quiet) }
            if state.historyFailed { HistoryFailureView(state: state, palette: palette) }
        }.onAppear { reload() }
         .onChange(of: minutes) { _, _ in reload() }
         .onChange(of: app.id) { _, _ in reload() }
    }
    private func reload() {
        guard let load = state.loadHistoryPoints else { return }
        let token = UUID(); request = token; loading = true
        load(app, minutes) { data in
            guard request == token else { return }
            end = Int64(floor(Date().timeIntervalSince1970 / 60))
            let metrics: [(String, KeyPath<HistoryAggregate, HistoryStats>, (Double) -> String)] = [
                ("CPU", \.cpu, { String(format: "%.1f%%", $0) }),
                ("内存", \.memory, { isSystem ? String(format: "%.1f%%", $0) : capacity(Int64($0)) }),
                ("上传", \.up, { speed($0) }), ("下载", \.down, { speed($0) })
            ]
            charts = data.isEmpty ? [] : metrics.map { HistoryChartData(title: $0.0, points: data, metric: $0.1, format: $0.2) }
            partial = data.contains { $0.values.partial == true }
            let sent = data.compactMap { $0.values.sent }, received = data.compactMap { $0.values.received }
            totals = isSystem ? "网络保存速率，不推算流量总量。" : "已采集上传 \(sent.isEmpty ? "—" : capacity(Int64(sent.reduce(0,+)))) · 下载 \(received.isEmpty ? "—" : capacity(Int64(received.reduce(0,+))))"
            let counts = data.compactMap { $0.values.pressureCounts }.reduce(into: [String:Int]()) { result, next in
                for (key, count) in next { result[key, default: 0] += count }
            }
            pressureText = !isSystem || counts.isEmpty ? "" : "内存压力样本：正常 \(counts["1", default: 0]) · 偏高 \(counts["2", default: 0]) · 紧张 \(counts["4", default: 0])"
            loading = false
        }
    }
}

// Derived once per explicit query. The Equatable canvas prevents repeated full
// series path construction when parent live sampling publishes unrelated state.
struct HistoryChartData: Identifiable {
    let id = UUID()
    let title: String
    let data: [(Int64, HistoryStats)]
    let maximum: Double
    let average: String
    let peak: String
    init(title: String, points: [HistoryPoint], metric: KeyPath<HistoryAggregate, HistoryStats>, format: (Double) -> String) {
        self.title = title
        data = points.map { ($0.minute, $0.values[keyPath: metric]) }
        maximum = max(1, data.compactMap { $0.1.peak }.max() ?? 0)
        let count = data.reduce(0) { $0 + $1.1.count }
        let sum = data.reduce(0.0) { $0 + $1.1.sum }
        average = count > 0 ? format(sum / Double(count)) : "—"
        peak = data.compactMap { $0.1.peak }.max().map(format) ?? "—"
    }
}

struct HistoryChartView: View, Equatable {
    let data: HistoryChartData
    let palette: PanelPalette
    let end: Int64
    let minutes: Int
    static func ==(left: Self, right: Self) -> Bool {
        left.data.id == right.data.id && left.palette.isDark == right.palette.isDark && left.end == right.end && left.minutes == right.minutes
    }
    var body: some View {
        let color = palette.controlAccent
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(data.title).fontWeight(.medium); Spacer()
                Text("样本均值 \(data.average)  峰值 \(data.peak)").foregroundStyle(palette.quiet)
            }.font(.caption).monospacedDigit()
            Canvas { context, size in
                let lower = end - Int64(minutes) + 1, upper = end
                var averagePath = Path(), peakPath = Path()
                var previous: Int64?
                for (minute, stats) in data.data {
                    guard let value = stats.average, let high = stats.peak, minute >= lower, minute <= upper else { previous = nil; continue }
                    let x = size.width * CGFloat(Double(minute - lower) / Double(max(1, upper - lower)))
                    let y = size.height - size.height * CGFloat(value / data.maximum)
                    let highY = size.height - size.height * CGFloat(high / data.maximum)
                    let a = CGPoint(x: x, y: y), p = CGPoint(x: x, y: highY)
                    if previous == minute - 1 { averagePath.addLine(to: a); peakPath.addLine(to: p) }
                    else { averagePath.move(to: a); peakPath.move(to: p); averagePath.addEllipse(in: CGRect(x: x-1, y: y-1, width: 2, height: 2)); averagePath.move(to: a) }
                    previous = minute
                }
                context.stroke(peakPath, with: .color(color.opacity(0.35)), lineWidth: 1)
                context.stroke(averagePath, with: .color(color), lineWidth: 1.2)
            }.frame(height: 30).padding(5).background(palette.stripe, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
