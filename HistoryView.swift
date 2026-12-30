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
            Text("显式开启后，每分钟保存已观察样本。CPU、内存、上传、下载各前 5 名及指定应用；流量仅在原有应用流量采集运行时记录。关注名单从下一分钟生效。最长保留 7 天，容量不足时优先淘汰旧分钟。")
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
            } else if choices.isEmpty {
                Text("暂无历史；可在应用详情中添加关注。")
                    .font(.callout).foregroundStyle(palette.quiet).padding(.vertical, 30)
            } else {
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
    @State private var points: [HistoryPoint] = []
    @State private var loading = false
    @State private var request = UUID()
    private var end: Int64 { Int64(floor(Date().timeIntervalSince1970 / 60)) }
    private var start: Int64 { end - Int64(minutes) + 1 }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(app.name).fontWeight(.medium).lineLimit(1)
                HistoryTrackButton(state: state, app: app, palette: palette)
                Spacer()
                Button("刷新") { reload() }.disabled(loading)
            }.font(.system(size: 12))
            PanelSegments(label: "历史范围", selection: $minutes, options: [(60, "1 小时"), (1440, "24 小时"), (10080, "7 天")])
            if loading { ProgressView().controlSize(.small) }
            else if points.isEmpty { Text("该时段暂无已保存样本").font(.caption).foregroundStyle(palette.quiet) }
            else {
                chart("CPU", metric: \.cpu, color: palette.controlAccent, format: { String(format: "%.1f%%", $0) })
                chart("内存", metric: \.memory, color: palette.controlAccent, format: { capacity(Int64($0)) })
                chart("上传", metric: \.up, color: palette.controlAccent, format: { speed($0) })
                chart("下载", metric: \.down, color: palette.controlAccent, format: { speed($0) })
                let sent = points.compactMap { $0.values.sent }
                let received = points.compactMap { $0.values.received }
                Text("已采集上传 \(sent.isEmpty ? "—" : capacity(Int64(sent.reduce(0,+)))) · 下载 \(received.isEmpty ? "—" : capacity(Int64(received.reduce(0,+))))")
                    .font(.caption).foregroundStyle(palette.quiet)
            }
            if points.contains(where: { $0.values.partial }) {
                Text("部分分钟候选过多，仅保留有限样本。统计并非完整总量。").font(.caption).foregroundStyle(palette.amber)
            }
            Text("仅展示已观察样本；空白不代表 0，非前列应用可能不连续。关闭记录不会删除历史。")
                .font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            if !state.recordAppHistory { Text("应用历史采集已关闭").font(.caption).foregroundStyle(palette.quiet) }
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
            points = data; loading = false
        }
    }
    private func chart(_ title: String, metric: KeyPath<HistoryAggregate, HistoryStats>, color: Color,
                       format: (Double) -> String) -> some View {
        let data = points.map { ($0.minute, $0.values[keyPath: metric]) }
        let maximum = max(1, data.compactMap { $0.1.peak }.max() ?? 0)
        let count = data.reduce(0) { $0 + $1.1.count }
        let sum = data.reduce(0.0) { $0 + $1.1.sum }
        let average = count > 0 ? format(sum / Double(count)) : "—"
        let peak = data.compactMap { $0.1.peak }.max().map(format) ?? "—"
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).fontWeight(.medium); Spacer()
                Text("均值 \(average)  峰值 \(peak)").foregroundStyle(palette.quiet)
            }.font(.caption).monospacedDigit()
            Canvas { context, size in
                let lower = start, upper = end
                var averagePath = Path(), peakPath = Path()
                var previous: Int64?
                for (minute, stats) in data {
                    guard let value = stats.average, let high = stats.peak, minute >= lower, minute <= upper else { previous = nil; continue }
                    let x = size.width * CGFloat(Double(minute - lower) / Double(max(1, upper - lower)))
                    let y = size.height - size.height * CGFloat(value / maximum)
                    let highY = size.height - size.height * CGFloat(high / maximum)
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
