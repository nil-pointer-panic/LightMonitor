import SwiftUI

struct DeviceView: View {
    @ObservedObject var model: DeviceModel
    let history: MonitorHistory
    @Binding var window: HistoryWindow
    let palette: PanelPalette

    var body: some View {
        VStack(spacing: 10) {
            PanelSegments(label: "设备详情", selection: Binding(get: { model.tab }, set: { model.open($0) }),
                          options: [(.hardware, "硬件"), (.network, "网络")])
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.tab == .hardware { hardware } else { network }
                }.padding(.horizontal, 14).padding(.bottom, 8)
            }.id(model.tab)
        }.font(.system(size: 12)).padding(.top, 10)
    }

    private func card<Content: View>(_ title: String, _ icon: String, note: String = "",
                                     @ViewBuilder body: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(note).font(.caption).foregroundStyle(palette.quiet)
            }
            body()
        }.padding(11)
         .background(palette.stripe, in: RoundedRectangle(cornerRadius: 11))
         .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(palette.rule).allowsHitTesting(false) }
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(key).foregroundStyle(palette.quiet).fixedSize()
            Spacer(minLength: 0)
            Text(verbatim: value).monospacedDigit().multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func batteryMetric(_ title: String, value: Double?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(palette.quiet)
            Text(value.map { String(format: "%.0f%%", $0) } ?? "—")
                .font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func timestamp(_ date: Date?) -> String {
        date?.formatted(.dateTime.hour().minute().second()) ?? ""
    }

    @ViewBuilder private var hardware: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.gpu.points.last?.primary.map { String(format: "%.1f%%", $0) } ?? "—")
                    .font(.system(size: 21, weight: .semibold, design: .rounded)).monospacedDigit()
                Spacer()
                PanelSegments(label: "GPU 历史范围", selection: $window,
                              options: HistoryWindow.allCases.map { ($0, $0.title) }).controlSize(.small)
            }
            TrendChart(metric: .cpu, history: history, window: window, palette: palette, graphics: model.gpu)
        }.padding(.horizontal, 10).padding(.top, 8)
         .background(palette.stripe, in: RoundedRectangle(cornerRadius: 11))

        card("电池", "battery.75", note: model.battery?.state ?? "") {
            if let b = model.battery {
                HStack(spacing: 18) {
                    batteryMetric("电池健康" + (b.healthEstimated ? "（估算）" : ""), value: b.health)
                    Divider().frame(height: 34)
                    batteryMetric("当前电量", value: b.charge)
                }
                if let condition = b.condition { row("电池状况", condition) }
                row("循环次数", b.cycles.map { String($0) } ?? "—")
                row("电池功率", b.watts.map { value in
                    let direction = value < 0 ? "放电 " : value > 0 ? "充电 " : ""
                    return direction + String(format: "%.2f W", abs(value))
                } ?? "—")
                row(b.charging ? "预计充满" : "预计续航", b.minutes.map {
                    $0 >= 60 ? "\($0 / 60) 小时 \($0 % 60) 分钟" : "\($0) 分钟"
                } ?? "—")
            } else {
                note(model.batteryChecked ? "未检测到可读取的内置电池。" : "正在读取电池…")
            }
        }
        card("NVMe SSD", "internaldrive", note: timestamp(model.driveDate)) {
            if let drives = model.drives {
                if drives.isEmpty { note("当前设备未提供可读取的 NVMe SMART 数据。") }
                ForEach(drives.indices, id: \.self) { index in
                    let drive = drives[index]
                    let name = drive.disk.isEmpty ? "设备 \(index + 1)" : drive.disk
                    row(name, drive.warning == 0 ? "无重要警告" : String(format: "SMART 警告 0x%02X", Int(drive.warning)))
                    row("累计写入", drive.writtenTB.map { String(format: "%.3f TB", $0) } ?? "—")
                    row("已用寿命估计", drive.used == 255 ? "≥255%" : "\(drive.used)%")
                    row("温度", drive.celsius.map { String(format: "%.0f°C", $0) } ?? "—")
                    if index < drives.count - 1 { Divider() }
                }
            } else { note("正在读取设备健康信息…") }
        }
        note("仅在此页采集。GPU 趋势保留最多一小时，SSD 读数缓存 5 分钟。")
    }

    @ViewBuilder private var network: some View {
        if let link = model.link {
            card("当前连接", "network", note: timestamp(model.linkDate)) {
                row("主接口", link.primary ?? "—")
                row("本机 IP", link.addresses.isEmpty ? "—" : link.addresses.joined(separator: "\n"))
                row("IPv4 网关", link.gateway ?? "—")
                Button("刷新网络详情") { model.refreshLink() }.disabled(model.testing)
                    .foregroundStyle(palette.controlAccent)
            }
            card("Wi-Fi", "wifi", note: link.wifi ?? "") {
                row("网络名称", link.ssid ?? "—")
                row("信号强度", link.signal.map { "\($0) dBm" } ?? "—")
                if link.wifi != nil && link.ssid == nil {
                    if model.locationDenied {
                        note("显示名称需在系统设置的定位服务中允许 LightMonitor。")
                    } else {
                        Button("显示 Wi-Fi 名称") { model.requestName() }.foregroundStyle(palette.controlAccent)
                        note("需要已连接 Wi-Fi 和定位授权，不读取坐标。")
                    }
                }
            }
            card("网关延迟与丢包", "waveform.path.ecg") {
                if let gateway = link.gateway {
                    note("向 \(gateway) 发送 5 次 Ping，只反映到网关的连接质量。")
                    if !model.message.isEmpty { Text(model.message).monospacedDigit().fixedSize(horizontal: false, vertical: true) }
                    Button(model.testing ? "停止测试" : "开始测试") {
                        if model.testing { model.stopTest() } else { model.startTest() }
                    }.foregroundStyle(palette.controlAccent)
                } else { note("当前没有可测试的 IPv4 网关。") }
            }
        } else {
            ProgressView("正在读取网络详情…").frame(maxWidth: .infinity).padding(.top, 40)
        }
    }
}
