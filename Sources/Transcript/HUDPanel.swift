import AppKit
import SwiftUI
import TranscriptCore

/// A floating caption window that survives fullscreen calls and never steals
/// focus.
@MainActor
public final class HUDPanel {
    private let panel: NSPanel

    public init(store: CaptionStore, status: HUDStatus, onToggle: @escaping () -> Void) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 120),
            // `.nonactivatingPanel` is what keeps a click on the HUD from
            // pulling focus out of the call app.
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .statusBar
        // Calls run fullscreen. Without these the HUD disappears behind them.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true

        let visualEffect = NSVisualEffectView()
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 12
        visualEffect.layer?.masksToBounds = true

        let hosting = NSHostingView(
            rootView: HUDView(store: store, status: status, onToggle: onToggle))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
        ])

        panel.contentView = visualEffect
        // Reopens where it was left. Set after contentView so the saved frame
        // is not overwritten by the content's intrinsic size.
        panel.setFrameAutosaveName("TranscriptHUD")

        if panel.frame.origin == .zero, let screen = NSScreen.main {
            let visible = screen.visibleFrame
            panel.setFrameOrigin(
                NSPoint(x: visible.midX - panel.frame.width / 2, y: visible.minY + 80))
        }
    }

    public func show() {
        // `orderFrontRegardless`, not `makeKeyAndOrderFront`: an LSUIElement app
        // has no activation to borrow, and taking key would defeat the
        // non-activating panel.
        panel.orderFrontRegardless()
    }

    public func hide() {
        panel.orderOut(nil)
    }

    public var isVisible: Bool { panel.isVisible }
}
