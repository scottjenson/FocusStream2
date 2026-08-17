// Phase 4/5 — borderless, full-screen overlay panel hosting the forked
// dashboard rendering code (Sources/FocusStream2/Dashboard/, see PHASES.md
// Phase 5) in a WKWebView, shown/hidden by HotkeyWatcher's Ctrl+Opt+Cmd+H
// trigger.
//
// Data bridge: a custom `nc://` WKURLSchemeHandler, not a JSON file.
// dashboard.js can't open SQLite itself (no browser engine can); Swift
// already owns the connection (Storage.swift), so it answers
// `nc://sessions` with a live query every time dashboard.js's loadData()
// fetches it — no file ever written, so there's no staleness/regeneration
// question. Mirrors the write-side shape (JS -> Swift -> SQLite via
// Native Messaging for the Chrome extension) rather than introducing a
// new kind of bridge.
//
// fetch() against this custom scheme silently never reaches the
// registered handler in WKWebView — "TypeError: Load failed" with no
// scheme-task start log line at all. dashboard.js uses XMLHttpRequest
// instead for both the sessions and snapshot loads; this handler answers
// with an HTTPURLResponse (not a bare URLResponse) for the same reason.

import AppKit
import WebKit

// A borderless NSPanel refuses key/main status and first-responder by
// default — without this override, the hosted WKWebView never receives
// pointermove/requestAnimationFrame/keyboard events at all (not
// throttled, outright suspended while non-key). Also needs
// NSWindow.acceptsMouseMovedEvents = true (set in makePanel()) — a
// separate, unrelated default that gates mouseMoved delivery independent
// of key status.
final class KeyCapablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var acceptsFirstResponder: Bool { true }
}

final class OverlayPanel: NSObject, WKScriptMessageHandler, WKURLSchemeHandler {
    private var panel: NSPanel?
    private var webView: WKWebView?
    private let storage: Storage
    private let snapshotDir: URL

    init(storage: Storage, snapshotDir: URL) {
        self.storage = storage
        self.snapshotDir = snapshotDir
    }

    // JS console errors / uncaught exceptions inside the webview are
    // otherwise invisible outside a WebKit inspector — this project's
    // primary debugging surface is the log (CLAUDE.md), so forward them
    // there. Installed on every page load, independent of whichever
    // content the webview is currently showing.
    private static let consoleBridgeName = "ncConsoleBridge"

    private static let consoleBridgeScript = """
    (function () {
      function send(kind, text) {
        try {
          window.webkit.messageHandlers.\(consoleBridgeName).postMessage(kind + ': ' + text);
        } catch (e) {}
      }
      window.addEventListener('error', function (e) {
        send('error', e.message + ' (' + e.filename + ':' + e.lineno + ')');
      });
      window.addEventListener('unhandledrejection', function (e) {
        send('unhandledrejection', String(e.reason));
      });
      var origError = console.error;
      console.error = function () {
        send('console.error', Array.from(arguments).map(String).join(' '));
        origError.apply(console, arguments);
      };
    })();
    """

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        print("[NC overlay] webview \(message.body)")
    }

    // MARK: - nc:// scheme handler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }

        switch url.host {
        case "sessions":
            let data = DashboardQuery.sessionsJSON(storage: storage)
            respond(urlSchemeTask, data: data, mimeType: "application/json")

        case "snapshot":
            // nc://snapshot/<id> — id is the last path component (host is
            // "snapshot", path is "/<id>").
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let data = DashboardQuery.snapshotData(sessionId: id, snapshotDir: snapshotDir) {
                respond(urlSchemeTask, data: data, mimeType: "image/jpeg")
            } else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            }

        case "dashboard":
            // nc://dashboard/<file> — the static dashboard files
            // (index.html, dashboard.js, timeline.js, scoring.js,
            // assembly.js, transit.js), bundled as a resource (see
            // Package.swift). Serving these through nc:// too, rather
            // than file://, is what makes dashboard.js's
            // `location.protocol === "nc:"` check a reliable "am I in the
            // real native host" signal.
            serveDashboardFile(urlSchemeTask, path: url.path)

        case "open":
            // nc://open/<sessionId> — 5c native reopen bridge (PHASES.md
            // Phase 5c). Handles BOTH web and app sessions: window.open()
            // inside this WKWebView has no WKUIDelegate to escape it, so
            // it just navigates the panel's own webview to the URL
            // in-place (discovered live 2026-08-17 — a web-card click
            // loaded Google Calendar right into the overlay). Routing
            // both cases through NSWorkspace.shared.open here means the
            // click always leaves the panel for real, the same way it
            // would from an actual browser tab or Finder. Looks the
            // target up fresh by id rather than trusting anything from
            // the request body — the webview names WHICH session, Swift
            // alone decides what that resolves to and whether to act on
            // it.
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let opened: Bool
            switch DashboardQuery.openTarget(sessionId: id, storage: storage) {
            case .document(let path) where !path.isEmpty:
                opened = NSWorkspace.shared.open(URL(fileURLWithPath: path))
                print("[NC overlay] nc://open \(id) -> document \(path) (opened: \(opened))")
            case .url(let urlString) where !urlString.isEmpty:
                if let target = URL(string: urlString) {
                    opened = NSWorkspace.shared.open(target)
                    print("[NC overlay] nc://open \(id) -> url \(urlString) (opened: \(opened))")
                } else {
                    opened = false
                    print("[NC overlay] nc://open \(id) -> malformed url \(urlString)")
                }
            default:
                opened = false
                print("[NC overlay] nc://open \(id) -> no url or document_path")
            }
            respond(urlSchemeTask, data: Data(#"{"opened":\#(opened)}"#.utf8), mimeType: "application/json")
            // Opening something is a commit-and-leave action — the panel's
            // job (glance, pick, go) is done; matches Phase 4's "borderless
            // panel ... hidden on release or dismiss" framing.
            if opened { hide() }

        default:
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
        }
    }

    private func serveDashboardFile(_ task: WKURLSchemeTask, path: String) {
        let fileName = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !fileName.isEmpty,
              !fileName.contains(".."), // no path traversal out of the bundled resource dir
              let resourceURL = Bundle.module.url(forResource: "Dashboard/\(fileName)", withExtension: nil),
              let data = try? Data(contentsOf: resourceURL)
        else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mimeType: String
        switch (fileName as NSString).pathExtension {
        case "html": mimeType = "text/html"
        case "js": mimeType = "application/javascript"
        case "css": mimeType = "text/css"
        default: mimeType = "application/octet-stream"
        }
        respond(task, data: data, mimeType: mimeType)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // Requests here complete synchronously within start(), nothing to
        // cancel mid-flight.
    }

    private func respond(_ task: WKURLSchemeTask, data: Data, mimeType: String) {
        guard let url = task.request.url else { return }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mimeType,
                "Content-Length": String(data.count),
                "Access-Control-Allow-Origin": "*",
            ]
        )!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func toggle() {
        if let panel, panel.isVisible {
            hide()
            return
        }
        show()
    }

    // Also called after a successful nc://open (below) — opening something
    // is a "done, get out of the way" action, same as Escape/click-outside
    // would be once those exist (PHASES.md Phase 4 "panel polish" gap).
    private func hide() {
        panel?.orderOut(nil)
        print("[NC overlay] hidden")
    }

    private func show() {
        let panel: NSPanel
        if let existing = self.panel {
            panel = existing
        } else {
            panel = makePanel()
            self.panel = panel
        }
        // Reload on every show rather than keep one warm page across
        // toggles — guarantees fresh JS and fresh session data each time,
        // at the cost of a brief reload flash. Simple and always-correct;
        // a "keep the page warm, just refresh the data" version is a
        // possible later optimization if the flash ever matters.
        webView?.load(URLRequest(url: URL(string: "nc://dashboard/index.html")!))
        fillActiveScreen(panel)
        // NSApp.activate + makeKeyAndOrderFront: this app runs as a
        // background .accessory (main.swift). orderFrontRegardless alone
        // shows the window without activating the app, but then the panel
        // never becomes key — activating first is what makes real
        // visibility AND real key status (see KeyCapablePanel) both land.
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        print("[NC overlay] shown")
    }

    private func makePanel() -> NSPanel {
        // Provisional size only — fillActiveScreen() (called from show(),
        // every time) immediately resizes this to the active display's
        // full frame.
        let size = NSSize(width: 900, height: 600)
        let panel = KeyCapablePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.acceptsMouseMovedEvents = true // see KeyCapablePanel's comment

        let contentController = WKUserContentController()
        contentController.add(self, name: Self.consoleBridgeName)
        contentController.addUserScript(WKUserScript(
            source: Self.consoleBridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.setURLSchemeHandler(self, forURLScheme: "nc")

        let webView = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.load(URLRequest(url: URL(string: "nc://dashboard/index.html")!))
        panel.contentView = webView
        self.webView = webView

        return panel
    }

    // Fills the active screen's full frame. "Active screen" = whichever
    // display the mouse cursor is on, not NSScreen.main (the screen with
    // the key window) — this overlay is meant to appear wherever the user
    // currently is. Recomputed on every show(), not just once at panel
    // creation, so multi-monitor setups and screen changes between
    // presses work correctly.
    private func fillActiveScreen(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        guard let screen else { return }
        panel.setFrame(screen.frame, display: true)
    }
}
