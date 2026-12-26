import AppKit
import CoreText

enum MenuSpeed {
    static func reading(_ bytes: Double?) -> (number: String, unit: String) {
        guard let bytes, bytes.isFinite, bytes >= 0 else { return ("—", "") }
        var value = bytes / 1_000
        let units = ["K/s", "M/s", "G/s", "T/s"]
        for unit in units {
            if value.rounded() < 1000 || unit == units.last {
                let format = value < 99.95 ? "%.1f" : "%.0f"
                return (String(format: format, value), unit)
            }
            value /= 1_000
        }
        return ("—", "")
    }

    static func draw(_ bytes: Double?, upload: Bool, baseline: CGFloat, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let middle = baseline + 3
        let sign: CGFloat = upload ? 1 : -1
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 2, y: middle - 2.5, width: 1.5, height: 5))
        ctx.move(to: CGPoint(x: 0, y: middle))
        ctx.addLine(to: CGPoint(x: 2.75, y: middle + sign * 3.5))
        ctx.addLine(to: CGPoint(x: 5.5, y: middle))
        ctx.closePath()
        ctx.fillPath()

        let (number, unit) = reading(bytes)
        let label = NSMutableAttributedString(string: number, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold),
            .foregroundColor: NSColor.black
        ])
        if !unit.isEmpty {
            label.append(NSAttributedString(string: " " + unit, attributes: [
                .font: NSFont.systemFont(ofSize: 8, weight: .semibold), .foregroundColor: NSColor.black
            ]))
        }
        let line = CTLineCreateWithAttributedString(label)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let fittedWidth = min(width, 32)
        ctx.translateBy(x: 39 - fittedWidth, y: baseline)
        ctx.scaleBy(x: fittedWidth / max(1, width), y: 1)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
    }
}

enum MenuMetric: String, CaseIterable, Identifiable {
    case cpu, pressure, network, memory, temperature, fans, disk
    var id: String { rawValue }
    var title: String {
        switch self {
        case .cpu: return "CPU 使用率"
        case .pressure: return "内存压力"
        case .network: return "上下行网速"
        case .memory: return "内存使用率"
        case .temperature: return "CPU 温度"
        case .fans: return "风扇转速"
        case .disk: return "磁盘占用"
        }
    }
    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "MEM"
        case .disk: return "DISK"
        case .temperature: return "TEMP"
        case .fans: return "RPM"
        case .network, .pressure: return ""
        }
    }
    var width: CGFloat {
        switch self {
        case .network: return 39
        case .pressure: return 12
        case .temperature, .fans: return 33
        default: return 27
        }
    }
}

struct MenuLayout: Equatable {
    static let key = "menuMetrics"
    static let orderKey = "menuMetricOrder"
    static let standard: [MenuMetric] = [.cpu, .pressure, .network]
    private(set) var order: [MenuMetric]
    private var enabled: Set<MenuMetric>
    var items: [MenuMetric] { order.filter { enabled.contains($0) } }

    init(_ saved: [String]? = nil, order savedOrder: [String]? = nil) {
        let valid = (saved ?? []).compactMap(MenuMetric.init(rawValue:))
        enabled = Set(valid.isEmpty ? Self.standard : valid)
        order = []
        for metric in (savedOrder?.compactMap(MenuMetric.init(rawValue:)) ?? valid) + MenuMetric.allCases {
            if !order.contains(metric) { order.append(metric) }
        }
    }

    mutating func toggle(_ metric: MenuMetric) {
        if !enabled.contains(metric) { enabled.insert(metric) }
        else if enabled.count > 1 { enabled.remove(metric) }
    }

    mutating func move(_ metric: MenuMetric, to index: Int) {
        guard let old = order.firstIndex(of: metric), order.indices.contains(index) else { return }
        order.insert(order.remove(at: old), at: index)
    }

    var columns: [(item: MenuMetric, x: CGFloat)] {
        var result: [(MenuMetric, CGFloat)] = []
        var x: CGFloat = 0
        for item in items {
            // Keep the original 68 pt layout when pressure follows CPU.
            if item == .pressure, let last = result.last, last.0 == .cpu {
                result.append((item, last.1 + 18))
            } else {
                result.append((item, x))
                x += item.width + 2
            }
        }
        return result
    }
    var width: CGFloat { max(20, columns.map { $0.x + ($0.item == .pressure ? 9 : $0.item.width) }.max() ?? 0) }
    var dotOrigin: CGPoint? {
        guard let col = columns.first(where: { $0.item == .pressure }) else { return nil }
        let attached = columns.contains { $0.item == .cpu && col.x == $0.x + 18 }
        return CGPoint(x: items.count == 1 ? 7 : col.x + (attached ? 0 : 3), y: attached ? 2 : 8)
    }
}

// Render the preview and real menu item from identical, rounded readings.
struct MenuReadings: Equatable {
    let layout: MenuLayout
    let values: [String]
    let rate: Rate?
    let pressure: Pressure

    init(layout: MenuLayout, cpu: Double?, memory: MemoryUsage?, pressure: Pressure,
         hardware: Hardware?, disk: VolumeUsage?, rate: Rate?) {
        self.layout = layout
        self.rate = layout.items.contains(.network) ? rate : nil
        self.pressure = layout.items.contains(.pressure) ? pressure : .unknown
        values = layout.items.map { metric in
            switch metric {
            case .cpu: return cpu.map { String(format: "%.0f%%", $0) } ?? "—"
            case .memory: return memory.map { String(format: "%.0f%%", $0.percent) } ?? "—"
            case .temperature: return hardware?.temperature.map { String(format: "%.0f°", $0) } ?? "—"
            case .fans:
                if hardware?.fans?.isEmpty == true { return "无" }
                return hardware?.fans?.compactMap { $0 }.max().map { String(format: "%.0f", $0) } ?? "—"
            case .disk: return disk.map { String(format: "%.0f%%", Double($0.used) / Double($0.total) * 100) } ?? "—"
            case .network: return "上传 " + speed(rate?.up) + "，下载 " + speed(rate?.down)
            case .pressure: return pressure.name
            }
        }
    }

    var description: String {
        zip(layout.items, values).map { metric, value in
            metric == .network ? value : metric.title + " " + value
        }.joined(separator: "，")
    }

    func image() -> NSImage {
        let result = NSImage(size: NSSize(width: layout.width, height: 22), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            for (column, value) in zip(layout.columns, values) where column.item != .pressure {
                ctx.saveGState()
                ctx.translateBy(x: column.x, y: 0)
                defer { ctx.restoreGState() }
                if column.item == .network {
                    MenuSpeed.draw(rate?.up, upload: true, baseline: 13, in: ctx)
                    MenuSpeed.draw(rate?.down, upload: false, baseline: 2, in: ctx)
                    continue
                }
                let number = NSAttributedString(string: value, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.black
                ])
                ctx.saveGState()
                ctx.translateBy(x: 0, y: 9)
                ctx.scaleBy(x: min(1, column.item.width / number.size().width), y: 1)
                number.draw(at: .zero)
                ctx.restoreGState()
                (column.item.label as NSString).draw(at: .zero, withAttributes: [
                    .font: NSFont.systemFont(ofSize: 7.5, weight: .medium), .foregroundColor: NSColor.black
                ])
            }
            return true
        }
        result.isTemplate = true
        return result
    }
}

struct MetricSnapshot {
    var cpu: Double?
    var memory: MemoryUsage?
    var pressure: Pressure = .unknown
    var hardware: Hardware?

    func readings(layout: MenuLayout, disk: VolumeUsage?, rate: Rate?) -> MenuReadings {
        MenuReadings(layout: layout, cpu: cpu, memory: memory, pressure: pressure,
                     hardware: hardware, disk: disk, rate: rate)
    }
}
