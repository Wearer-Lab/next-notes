import AppKit
import Foundation

/// Lightweight native visual cursor overlay that glides to AX/CDP/click targets during
/// computer-use automation, stays invisible to `ScreenCapture` (`sharingType = .none`),
/// respects Reduce Motion, and vanishes immediately on human input yield (Roadmap 05 U2.2).
@MainActor
final class AgentCursorOverlay {
    static let shared = AgentCursorOverlay()

    private var window: NSWindow?
    private let size: CGFloat = 24

    private init() {}

    func glide(to screenPoint: CGPoint) {
        let overlay = ensureWindow()
        let origin = CGPoint(x: screenPoint.x - size / 2, y: screenPoint.y - size / 2)
        let targetFrame = NSRect(origin: origin, size: NSSize(width: size, height: size))

        if !overlay.isVisible {
            overlay.setFrame(targetFrame, display: true)
            overlay.alphaValue = 0.92
            overlay.orderFrontRegardless()
            return
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            overlay.setFrame(targetFrame, display: true)
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            overlay.animator().setFrame(targetFrame, display: true)
        }
    }

    /// Immediately hides the overlay (e.g. when `HumanInputWatch` detects human mouse/keyboard input).
    func vanish() {
        window?.orderOut(nil)
    }

    private func ensureWindow() -> NSWindow {
        if let window { return window }
        let frame = NSRect(x: 0, y: 0, width: size, height: size)
        let win = NSWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.level = .screenSaver
        // Critical: invisible to ScreenCaptureKit / CGWindowListCreateImage so screenshots
        // sent to vision models never include the synthetic agent cursor.
        win.sharingType = .none
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        let view = NSView(frame: frame)
        view.wantsLayer = true
        view.layer?.cornerRadius = size / 2
        view.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.30).cgColor
        view.layer?.borderWidth = 2.0
        view.layer?.borderColor = NSColor.systemBlue.cgColor
        win.contentView = view

        self.window = win
        return win
    }
}
