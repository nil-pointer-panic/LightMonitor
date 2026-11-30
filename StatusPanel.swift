import SwiftUI
import AppKit

struct PanelPlacement {
    let frame: NSRect
    let tipX: CGFloat

    init(anchor: NSRect, screen: NSRect, size: NSSize) {
        let inset: CGFloat = 4
        let x = min(max(anchor.midX - size.width / 2, screen.minX + inset),
                    screen.maxX - inset - size.width)
        frame = NSRect(origin: NSPoint(x: x, y: anchor.minY - size.height), size: size)
        tipX = anchor.midX - x
    }
}

private final class PanelBackdrop: NSVisualEffectView {
    var tipX: CGFloat = 170 {
        didSet { if oldValue != tipX { needsLayout = true } }
    }
    private var maskSize = CGSize.zero
    private var maskTip: CGFloat?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 0, size.height > 0,
              maskSize != size || maskTip != tipX else { return }
        let shape = AnchoredPanelShape(tipX: tipX)
        maskSize = size
        maskTip = tipX
        maskImage = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(shape.path(in: rect).cgPath)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillPath()
            return true
        }
    }
}

// The window server may skip invisible pixels in a transparent window. Give
// the panel a faint surface inside its outline, without filling the corners.
private final class PanelInteractionSurface: NSView {
    var tipX: CGFloat = 170 {
        didSet { if oldValue != tipX { needsDisplay = true } }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.addPath(AnchoredPanelShape(tipX: tipX).path(in: bounds).cgPath)
        context.setFillColor(CGColor(gray: 0.5, alpha: 0.025))
        context.fillPath()
    }
}

final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }

    private static let preferredSize = NSSize(width: 340, height: 560)
    private weak var anchorButton: NSStatusBarButton?
    private let state: PanelState
    private let backdrop = PanelBackdrop()
    private let interactionSurface = PanelInteractionSurface()
    private var localMonitor: Any?
    private var globalMonitor: Any?

    init(state: PanelState) {
        self.state = state
        super.init(contentRect: NSRect(origin: .zero, size: Self.preferredSize),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingController(rootView: AnchoredPanelContent(state: state))
        host.sizingOptions = []
        let container = NSViewController()
        container.view = NSView(frame: NSRect(origin: .zero, size: Self.preferredSize))
        backdrop.frame = container.view.bounds
        backdrop.autoresizingMask = [.width, .height]
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.setAccessibilityElement(false)
        interactionSurface.frame = container.view.bounds
        interactionSurface.autoresizingMask = [.width, .height]
        interactionSurface.setAccessibilityElement(false)
        container.view.addSubview(interactionSurface)
        if !supportsLiquidGlassPanel { container.view.addSubview(backdrop) }
        container.addChild(host)
        host.view.frame = container.view.bounds
        host.view.autoresizingMask = [.width, .height]
        container.view.addSubview(host.view)
        contentViewController = container
        appearance = nil // Follow the application's effective system appearance.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        isMovable = false
        level = .popUpMenu
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
    }

    func present(at button: NSStatusBarButton) {
        guard let window = button.window, window.screen != nil else { return }
        anchorButton = button
        reposition()
        // A menu-bar click can leave the previous app active. Request focus
        // only after this explicit click, not during startup or sampling.
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDeactivated),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(reposition), name: NSWindow.didMoveNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(reposition), name: NSWindow.didResizeNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(reposition), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, event.window !== self, event.window !== self.anchorButton?.window { self.close() }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            guard let self, let button = self.anchorButton, let window = button.window else { return }
            // Recent macOS versions deliver a status-item click through a system-owned window.
            let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
            if !anchor.contains(NSEvent.mouseLocation) { self.close() }
        }
    }

    @objc private func reposition() {
        guard let button = anchorButton, let window = button.window, let screen = window.screen else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        var size = Self.preferredSize
        size.height = min(size.height, max(1, anchor.minY - screen.visibleFrame.minY - 4))
        let placement = PanelPlacement(anchor: anchor, screen: screen.visibleFrame, size: size)
        if state.tipX != placement.tipX {
            state.tipX = placement.tipX
            backdrop.tipX = placement.tipX
            interactionSurface.tipX = placement.tipX
        }
        if frame != placement.frame {
            setFrame(placement.frame, display: true)
            interactionSurface.needsDisplay = true
        }
        invalidateShadow()
    }

    @objc private func spaceChanged() { close() }
    @objc private func applicationDeactivated() { close() }

    override func close() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: anchorButton?.window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: anchorButton?.window)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        anchorButton = nil
        super.close()
    }
}
