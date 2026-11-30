import SwiftUI
import AppKit

// Own the window outline here. Every content layer, including legacy blur, is inside it.
private final class PanelSurfaceView: NSView {
    init(frame: NSRect, content: PanelContent) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = monitorPanelCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        // The window server skips fully transparent pixels when routing mouse events.
        layer?.backgroundColor = CGColor(gray: 0.5, alpha: 0.025)

        if !supportsLiquidGlassPanel {
            let blur = NSVisualEffectView(frame: bounds)
            blur.autoresizingMask = [.width, .height]
            blur.material = .popover
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.setAccessibilityElement(false)
            addSubview(blur)
        }

        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }

    private static let preferredSize = NSSize(width: 340, height: 550)
    private weak var anchorButton: NSStatusBarButton?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    init(state: PanelState) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.preferredSize),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        let preference = PanelAppearancePreference { [weak self] in self?.appearance = $0 }
        contentView = PanelSurfaceView(frame: NSRect(origin: .zero, size: Self.preferredSize),
                                       content: PanelContent(state: state, appearancePreference: preference))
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
        let margin: CGFloat = 4
        let visible = screen.visibleFrame
        let top = min(anchor.minY, visible.maxY) - margin
        var size = Self.preferredSize
        size.height = min(size.height, max(1, top - visible.minY - margin))
        let x = min(max(anchor.midX - size.width / 2, visible.minX + margin),
                    visible.maxX - margin - size.width)
        let panelFrame = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        if frame != panelFrame {
            setFrame(panelFrame, display: true)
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
