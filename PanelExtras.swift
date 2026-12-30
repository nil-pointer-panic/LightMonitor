import SwiftUI
import AppKit

struct MenuEditor: View {
    @ObservedObject var state: PanelState
    let palette: PanelPalette
    @GestureState private var dragging: (MenuMetric, CGFloat)?
    private let rowHeight: CGFloat = 36

    var body: some View {
        let menu = state.menu
        let readings = state.menuReadings
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("菜单栏显示").font(.headline)
                    Spacer()
                    Button("恢复默认") { state.menu = MenuLayout() }
                        .foregroundStyle(palette.controlAccent)
                }
                Image(nsImage: readings.image()).renderingMode(.template)
                    .frame(width: menu.width, height: 22)
                    .overlay(alignment: .topLeading) {
                        if let point = menu.dotOrigin {
                            Circle().fill(Color(nsColor: readings.pressure.color)).frame(width: 6, height: 6)
                                .offset(x: point.x, y: 16 - point.y)
                        }
                    }
                    .accessibilityLabel(readings.description)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.tile, in: RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.rule) }
                PanelSegments(label: "菜单栏预设", selection: Binding(
                    get: { menu.items },
                    set: { state.menu = MenuLayout($0.map(\.rawValue), order: []) }
                ), options: [(MenuLayout.standard, "标准"), ([.cpu, .pressure], "精简"), ([.network], "仅网速")])
                Text("勾选后立即生效，拖动右侧手柄调整顺序。")
                    .font(.caption).foregroundStyle(palette.quiet)
                VStack(spacing: 0) {
                    ForEach(menu.order) { item in
                        row(item, menu: menu)
                            .background(dragging?.0 == item ? palette.surface : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .zIndex(dragging?.0 == item ? 1 : 0)
                            .offset(y: dragging?.0 == item ? dragging?.1 ?? 0 : 0)
                    }
                }
                Divider()
                Toggle("后台趋势", isOn: $state.backgroundTrend).toggleStyle(.switch)
                Text("开启后，CPU 与内存每 5 秒、整机网速每 2 秒持续记录；关闭后收起面板仅保留菜单栏实时读数与独立开启的记录功能。")
                    .font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
                Text("至少保留一项。风扇显示最高转速，磁盘沿用容量刷新设置。菜单栏空间不足时可切换到精简模式。")
                    .font(.caption).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 16).padding(.vertical, 10)
        }
    }

    private func row(_ item: MenuMetric, menu: MenuLayout) -> some View {
        let selected = menu.items.contains(item)
        return HStack(spacing: 8) {
            Toggle(item.title, isOn: Binding(get: { selected }, set: { _ in state.menu.toggle(item) }))
                .toggleStyle(.checkbox).disabled(selected && menu.items.count == 1)
            Spacer()
            if selected, let index = menu.order.firstIndex(of: item) {
                ForEach([-1, 1], id: \.self) { step in
                    Button { state.menu.move(item, to: index + step) } label: {
                        Image(systemName: step < 0 ? "chevron.up" : "chevron.down")
                            .font(.caption).frame(width: 20, height: 28).contentShape(Rectangle())
                    }.accessibilityLabel((step < 0 ? "上移" : "下移") + item.title)
                     .disabled(!menu.order.indices.contains(index + step))
                }
                Image(systemName: "line.3.horizontal").frame(width: 26, height: rowHeight)
                    .foregroundStyle(palette.quiet).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                        .updating($dragging) { value, drag, _ in
                            drag = (item, min(max(value.translation.height, -CGFloat(index) * rowHeight),
                                              CGFloat(menu.order.count - 1 - index) * rowHeight))
                        }.onEnded { value in
                            let target = index + Int((value.translation.height / rowHeight).rounded())
                            state.menu.move(item, to: min(menu.order.count - 1, max(0, target)))
                        })
                    .help("拖动排序")
            }
        }
        .frame(height: rowHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.rule).frame(height: 0.5) }
    }
}

// Keep the dragged card under the pointer. Only save the order on mouse-up.
struct MetricCardStrip<Content: View>: View {
    @Binding var layout: CardLayout
    @ViewBuilder var card: (PanelMetric) -> Content
    @GestureState private var drag: (index: Int, offset: CGFloat)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var direction
    private let spacing: CGFloat = 6

    var body: some View {
        GeometryReader { geometry in
            let stride = (geometry.size.width + spacing) / CGFloat(layout.items.count)
            let sign: CGFloat = direction == .rightToLeft ? -1 : 1
            let target = drag.map { layout.destination(from: $0.index, translation: $0.offset, stride: stride) }
            HStack(spacing: spacing) {
                ForEach(Array(layout.items.enumerated()), id: \.element) { index, metric in
                    let active = drag?.index == index
                    card(metric)
                        .frame(width: stride - spacing)
                        .shadow(color: .black.opacity(active ? 0.18 : 0), radius: 5, y: 2)
                        .offset(x: sign * offset(for: index, target: target, stride: stride))
                        .zIndex(active ? 1 : 0)
                        .animation(reduceMotion || active ? nil : .easeOut(duration: 0.14), value: target)
                        .highPriorityGesture(DragGesture(minimumDistance: 5, coordinateSpace: .global)
                            .updating($drag) { value, state, _ in
                                let x = sign * value.translation.width
                                state = (index, min(max(x, -CGFloat(index) * stride),
                                                    CGFloat(layout.items.count - 1 - index) * stride))
                            }
                            .onEnded { value in
                                let destination = layout.destination(from: index, translation: sign * value.translation.width, stride: stride)
                                layout.move(metric, to: destination)
                            })
                        .help("点击查看趋势，左右拖动调整顺序")
                        .accessibilityAction(named: "向前移动") { layout.move(metric, to: index - 1) }
                        .accessibilityAction(named: "向后移动") { layout.move(metric, to: index + 1) }
                        .contextMenu {
                            Button("向前移动") { layout.move(metric, to: index - 1) }.disabled(index == 0)
                            Button("向后移动") { layout.move(metric, to: index + 1) }.disabled(index == layout.items.count - 1)
                            Divider()
                            Button("恢复默认顺序") { layout = CardLayout() }
                        }
                }
            }
        }.frame(height: 78)
    }

    private func offset(for index: Int, target: Int?, stride: CGFloat) -> CGFloat {
        guard let drag, let target else { return 0 }
        if index == drag.index { return drag.offset }
        if drag.index < index && index <= target { return -stride }
        if target <= index && index < drag.index { return stride }
        return 0
    }
}

struct ApplicationIcon: View {
    let path: String
    var size: CGFloat = 19
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100
        return cache
    }()

    private var icon: NSImage {
        if let cached = Self.cache.object(forKey: path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        Self.cache.setObject(image, forKey: path as NSString)
        return image
    }

    var body: some View {
        Image(nsImage: icon).resizable().frame(width: size, height: size).accessibilityHidden(true)
    }
}

extension AppUsage {
    // Only operate on an unambiguous GUI application still in this exact sample.
    // Never target child helpers by name, or a new instance at a reused PID.
    func runningApp() -> NSRunningApplication? {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let matches = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular && !app.isTerminated &&
            app.bundleURL?.standardizedFileURL == url &&
            processes.contains { $0.id == app.processIdentifier && same_user_process($0.id, $0.start) != 0 }
        }
        return matches.count == 1 ? matches.first : nil
    }

    func canQuit(_ target: NSRunningApplication) -> Bool {
        guard let id = target.bundleIdentifier else { return false }
        return !["com.apple.finder", "com.apple.dock", "com.apple.systemuiserver", "com.apple.loginwindow",
                 Bundle.main.bundleIdentifier].contains(id)
    }

    enum Action { case activate, quit, force }
    enum Result { case unavailable, refused, requested }

    func perform(_ action: Action, on original: NSRunningApplication?) -> Result {
        guard let original, let current = runningApp(),
              original.isEqual(current), !original.isTerminated else { return .unavailable }
        if action == .activate {
            return current.activate(options: []) ? .requested : .refused
        }
        guard canQuit(current) else { return .unavailable }
        let sent = action == .force ? current.forceTerminate() : current.terminate()
        return sent ? .requested : .refused
    }
}

struct ApplicationDetails: View {
    let app: AppUsage
    let palette: PanelPalette
    @ObservedObject var state: PanelState
    @State private var target: NSRunningApplication?
    @State private var confirming = false
    @State private var message = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ApplicationIcon(path: app.path, size: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name).font(.headline).lineLimit(2)
                        Text("\(app.processes.count) 个进程 · \(capacity(Int64(app.bytes)))")
                            .font(.caption).foregroundStyle(palette.quiet)
                    }
                }
                if let rate = app.transferRate {
                    HStack {
                        Text("网速快照").foregroundStyle(palette.quiet)
                        Spacer()
                        Text("上传 " + speed(rate.up))
                        Text("下载 " + speed(rate.down))
                    }.font(.system(size: 12)).monospacedDigit()
                }
                Text(app.path).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("切换到应用") { perform(.activate) }.disabled(target == nil)
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.path)])
                    }
                }.buttonStyle(.bordered)
                if confirming {
                    Text("强制退出「\(app.name)」？未保存的更改会丢失。")
                        .fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("取消") { confirming = false }
                        Button("确认强制退出", role: .destructive) { perform(.force) }
                    }.buttonStyle(.bordered)
                } else if let target, app.canQuit(target) {
                    HStack {
                        Button("退出应用") { perform(.quit) }
                        Button("强制退出…", role: .destructive) { confirming = true }
                    }.buttonStyle(.bordered)
                } else if message.isEmpty {
                    Text("应用已退出、受保护或无法唯一识别，仅显示采样信息。").font(.caption).foregroundStyle(palette.quiet)
                }
                if !message.isEmpty { Text(message).font(.caption).foregroundStyle(palette.controlAccent) }
                Divider()
                Text("应用历史").font(.headline)
                AppHistoryDetail(state: state, app: HistoryApp(app), palette: palette)
                Divider()
                Text("进程快照").font(.headline)
                ForEach(app.processes.sorted { $0.bytes > $1.bytes }) { process in
                    HStack {
                        Text("PID \(String(process.id))")
                        if process.id == target?.processIdentifier { Text("主进程").foregroundStyle(palette.controlAccent) }
                        Spacer()
                        Text(capacity(Int64(process.bytes)))
                    }.font(.system(size: 12)).monospacedDigit()
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }.onAppear { target = app.runningApp() }
    }

    private func perform(_ action: AppUsage.Action) {
        confirming = false
        switch app.perform(action, on: target) {
        case .unavailable:
            target = nil
            message = "应用已退出或发生变化，请返回排行重新选择。"
        case .refused:
            message = action == .activate ? "无法切换到此应用。" : "退出请求未被接受。"
        case .requested:
            if action != .activate {
                message = "已发送退出请求。"
                target = nil
            }
        }
    }
}
