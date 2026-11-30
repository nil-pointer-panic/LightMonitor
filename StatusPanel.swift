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

final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }

    private static let preferredSize = NSSize(width: 340, height: 560)
    private weak var anchorButton: NSStatusBarButton?
    private let state: PanelState
    private var localMonitor: Any?
    private var globalMonitor: Any?

    init(state: PanelState) {
        self.state = state
        super.init(contentRect: NSRect(origin: .zero, size: Self.preferredSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingController(rootView: AnchoredPanelContent(state: state))
        host.sizingOptions = []
        contentViewController = host
        appearance = nil // Follow the application's effective system appearance.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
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
        makeKeyAndOrderFront(nil)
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
        if state.tipX != placement.tipX { state.tipX = placement.tipX }
        if frame != placement.frame { setFrame(placement.frame, display: true) }
        invalidateShadow()
    }

    @objc private func spaceChanged() { close() }

    override func close() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor); self.globalMonitor = nil }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: anchorButton?.window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: anchorButton?.window)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        anchorButton = nil
        super.close()
    }
}
