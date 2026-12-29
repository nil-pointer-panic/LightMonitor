import SwiftUI
import AppKit

// Clip the hosting view and its glass material to the same window outline.
private final class PanelSurfaceView: NSView {
    init(frame: NSRect, content: PanelContent) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = monitorPanelCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        // The window server skips fully transparent pixels when routing mouse events.
        layer?.backgroundColor = CGColor(gray: 0.5, alpha: 0.025)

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

    private static let preferredSize = NSSize(width: 382, height: 550)
    private let state: PanelState
    private weak var anchorButton: NSStatusBarButton?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    init(state: PanelState) {
        self.state = state
        super.init(contentRect: NSRect(origin: .zero, size: Self.preferredSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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

    func present(at button: NSStatusBarButton) -> Bool {
        guard let target = Self.placement(at: button) else { return false }
        anchorButton = button
        applyPlacement(target)
        // Take key focus directly. Waiting for app activation can leave the
        // glass inactive until the first click inside the panel.
        makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDeactivated),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        // Keep this presentation still while editing. A single status-item width
        // change can move its window twice. Re-anchor on next open or screen change.
        NotificationCenter.default.addObserver(self, selector: #selector(reposition), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, !self.state.pinned, event.window !== self, event.window !== self.anchorButton?.window { self.close() }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            guard let self, !self.state.pinned, let button = self.anchorButton, let window = button.window else { return }
            // Recent macOS versions deliver a status-item click through a system-owned window.
            let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
            if !anchor.contains(NSEvent.mouseLocation) { self.close() }
        }
        return true
    }

    private static func placement(at button: NSStatusBarButton) -> NSRect? {
        guard let window = button.window, let screen = window.screen else { return nil }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        // AppKit can assign a screen before the status item has a real frame.
        guard !window.frame.isEmpty, !anchor.isEmpty else { return nil }
        let margin: CGFloat = 4
        let visible = screen.visibleFrame
        let top = min(anchor.minY, visible.maxY) - margin
        var size = Self.preferredSize
        size.height = min(size.height, top - visible.minY - margin)
        guard size.height > 0 else { return nil }
        let x = min(max(anchor.midX - size.width / 2, visible.minX + margin),
                    visible.maxX - margin - size.width)
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }

    @objc private func reposition() {
        guard let button = anchorButton, let target = Self.placement(at: button) else { return }
        applyPlacement(target)
    }

    private func applyPlacement(_ panelFrame: NSRect) {
        if frame != panelFrame {
            setFrame(panelFrame, display: true)
            invalidateShadow()
        }
    }

    @objc private func spaceChanged() { close() }
    @objc private func applicationDeactivated() { if !state.pinned { close() } }

    override func close() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        anchorButton = nil
        super.close()
    }
}
