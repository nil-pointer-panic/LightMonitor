import AppKit
import CoreText

enum MenuSpeed {
    static let imageSize = NSSize(width: 68, height: 22)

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

    static func image(for rate: Rate?, cpu: Double?) -> NSImage {
        let result = NSImage(size: imageSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // The numeric column and both speed rows use the system menu tint.
            let number = cpu.map { String(format: "%.0f%%", $0) } ?? "—"
            let percent = NSAttributedString(string: number, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.black
            ])
            ctx.saveGState()
            ctx.translateBy(x: 0, y: 9)
            ctx.scaleBy(x: min(1, 28 / percent.size().width), y: 1)
            percent.draw(at: .zero)
            ctx.restoreGState()
            ("CPU" as NSString).draw(at: NSPoint(x: 0, y: 0), withAttributes: [
                .font: NSFont.systemFont(ofSize: 7.5, weight: .medium), .foregroundColor: NSColor.black
            ])
            ctx.saveGState()
            defer { ctx.restoreGState() }
            ctx.translateBy(x: 29, y: 0)
            draw(rate?.up, upload: true, baseline: 13.0, in: ctx)
            draw(rate?.down, upload: false, baseline: 2.0, in: ctx)
            return true
        }
        result.isTemplate = true
        return result
    }

    private static func draw(_ bytes: Double?, upload: Bool, baseline: CGFloat, in ctx: CGContext) {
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
