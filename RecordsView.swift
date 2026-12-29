import SwiftUI

struct RecordsView: View {
    @ObservedObject var state: PanelState
    let palette: PanelPalette

    var body: some View {
        VStack(spacing: 10) {
            PanelSegments(label: "本次运行记录", selection: $state.showTotals,
                          options: [(false, "异常记录"), (true, "累计流量")])
            HStack {
                Toggle(state.showTotals ? "持续统计应用流量" : "记录持续高负载",
                       isOn: state.showTotals ? $state.collectTraffic : $state.recordLoad)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                Text(state.showTotals ? "持续统计应用流量" : "记录持续高负载")
                Spacer()
                Button("清空") { state.clearRecords?(state.showTotals) }
                    .foregroundStyle(palette.controlAccent)
                    .disabled(state.showTotals ? state.totals.isEmpty : state.events.isEmpty)
            }.font(.system(size: 12, weight: .medium)).frame(height: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(state.showTotals
                    ? "开启后收起面板也会运行 nettop。只累计开启期间的完整采样，包含本机连接与代理转发。"
                    : "整机 CPU ≥ 85% 或内存压力偏高、紧张持续 10 秒时，记录当时排名靠前的应用，最多保留 20 条。")
                Text("记住开关设置。记录只保存在内存中，退出即清空。")
            }.font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
             .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if state.showTotals {
                if state.collectTraffic && state.trafficFailed {
                    Text("暂时无法读取流量，将自动重试").foregroundStyle(palette.amber).font(.caption)
                }
                if state.totals.isEmpty {
                    empty(state.collectTraffic ? "等待完整的流量样本" : "开启后按应用累计上传和下载量")
                } else {
                    row("应用 · 按合计排序", "上传", "下载").foregroundStyle(palette.quiet)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(state.totals) { item in
                                row(item.name, capacity(Int64(clamping: item.sent)), capacity(Int64(clamping: item.received)))
                                    .help(item.id.hasPrefix("/") ? item.id : item.name)
                                Divider()
                            }
                        }
                    }
                }
            } else if state.events.isEmpty {
                empty(state.recordLoad ? "暂未发现持续高负载" : "开启后可回看高负载时的应用")
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(state.events) { event in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(event.title).fontWeight(.semibold)
                                    Spacer()
                                    Text(event.date.formatted(.dateTime.month().day().hour().minute().second()))
                                        .foregroundStyle(palette.quiet)
                                }
                                Text(event.apps.isEmpty ? "暂无可归属的应用" : event.apps.joined(separator: "\n"))
                                    .lineSpacing(4).foregroundStyle(palette.quiet)
                            }.font(.system(size: 12)).monospacedDigit().padding(10)
                             .background(palette.stripe, in: RoundedRectangle(cornerRadius: 9))
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding(14)
    }

    private func empty(_ prompt: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: state.showTotals ? "arrow.up.arrow.down" : "waveform.path.ecg").font(.title2)
            Text(prompt).font(.callout)
        }.foregroundStyle(palette.quiet).padding(.top, 45)
    }

    private func row(_ name: String, _ up: String, _ down: String) -> some View {
        HStack {
            Text(name).frame(maxWidth: .infinity, alignment: .leading)
            Text(up).frame(width: 83, alignment: .trailing)
            Text(down).frame(width: 83, alignment: .trailing)
        }.font(.system(size: 12)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).padding(.vertical, 6)
    }
}
