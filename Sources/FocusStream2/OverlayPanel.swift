// Phase 4 — borderless overlay panel hosting a WKWebView, shown/hidden by
// HotkeyWatcher's Ctrl+Opt+Cmd+H trigger. Static placeholder content only
// (see PHASES.md Phase 4) — deliberately no live data wiring yet; that's
// scoped separately (5c's webview<->Swift bridge applies here too, once
// this step is confirmed working).
//
// NSPanel (not NSWindow) + .nonactivatingPanel: lets the panel show without
// stealing focus/activating the app, closer to the Spotlight/Expose feel
// this is meant to have. .floating level keeps it above normal windows.

import AppKit
import WebKit

final class OverlayPanel {
    private var panel: NSPanel?

    func toggle() {
        if let panel, panel.isVisible {
            panel.orderOut(nil)
            print("[NC overlay] hidden")
            return
        }
        show()
    }

    private func show() {
        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
        } else {
            panel = makePanel()
            self.panel = panel
        }
        centerOnActiveScreen(panel)
        panel.orderFrontRegardless() // show without activating FocusStream2 or stealing focus
        print("[NC overlay] shown")
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 900, height: 600)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let webView = WKWebView(frame: NSRect(origin: .zero, size: size))
        webView.autoresizingMask = [.width, .height]
        webView.layer?.cornerRadius = 12
        webView.layer?.masksToBounds = true
        webView.loadHTMLString(Self.placeholderHTML, baseURL: nil)
        panel.contentView = webView

        return panel
    }

    private func centerOnActiveScreen(_ panel: NSPanel) {
        // NSPanel.center() centers on the *main* window's screen, which is
        // wrong for a global-hotkey overlay meant to appear wherever the
        // user currently is — use the screen the mouse cursor is on.
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        guard let screen else { return }
        let frame = panel.frame
        let x = screen.frame.midX - frame.width / 2
        let y = screen.frame.midY - frame.height / 2
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private static let placeholderHTML = """
    <!DOCTYPE html>
    <html>
    <head>
    <meta charset="utf-8">
    <style>
      html, body {
        margin: 0; height: 100%;
        background: rgba(28, 28, 30, 0.92);
        color: #f2f2f2;
        font-family: -apple-system, BlinkMacSystemFont, sans-serif;
        display: flex; align-items: center; justify-content: center;
        -webkit-user-select: none;
      }
      h1 { font-size: 20px; font-weight: 500; opacity: 0.8; }
    </style>
    </head>
    <body>
      <h1>NC overlay placeholder — Ctrl+Opt+Cmd+H to hide</h1>
    </body>
    </html>
    """
}
