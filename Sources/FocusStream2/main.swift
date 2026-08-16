// Phase 0 spike — see PHASES.md.
//
// Goal: prove NSWorkspace (frontmost app + window title) and a global
// CGEventTap (key/click/scroll counts) can be joined into one coherent
// record, with acceptable permission-prompt behavior. No storage, no UI —
// stdout only. Throwaway by design; not meant to survive into Phase 1.

import AppKit
import ApplicationServices

// Force line-buffering on stdout. Swift's print() block-buffers (~4KB)
// when stdout isn't a TTY — true for every launchd-redirected LaunchAgent
// log — so output only appears once the buffer fills or the process exits.
// Confirmed live (2026-08-10): a running LaunchAgent looked frozen for
// ~10 minutes because log lines were sitting in an unflushed buffer, not
// because anything was actually stuck. Since logs are this project's
// primary debugging surface (per CLAUDE.md) until Phase 3, unbuffered
// (or at least line-buffered) output matters here more than the usual
// performance case against it.
setvbuf(stdout, nil, _IOLBF, 0)

print("[NC capture] Phase 0 spike starting")

// MARK: - Permission checks

func checkAccessibilityPermission() -> Bool {
    let trusted = AXIsProcessTrusted()
    print("[NC capture] Accessibility trusted: \(trusted)")
    if !trusted {
        // Prompts the user via a system dialog and adds this binary to
        // System Settings > Privacy & Security > Accessibility.
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options)
    }
    return trusted
}

func checkInputMonitoringPermission() -> Bool {
    // CGPreflightListenEventAccess checks without prompting;
    // CGRequestListenEventAccess prompts if not yet granted/denied.
    let granted = CGPreflightListenEventAccess()
    print("[NC capture] Input Monitoring granted: \(granted)")
    if !granted {
        _ = CGRequestListenEventAccess()
    }
    return granted
}

// MARK: - Frontmost app + window/title watcher
//
// Two different signals, deliberately not unified (see DECISIONS.md,
// "In-app window/title watching: native apps only, never Chrome tabs"):
//   1. App-focus (NSWorkspace) — fires on app-to-app switches only. Cheap,
//      always logged for every app including browsers.
//   2. Window/title-change (AXObserver + poll fallback) — fires on in-app
//      document/window switches (Preview image, TextEdit file, ...). Only
//      attached for non-browser apps. Chrome/Safari keep the coarse
//      app-focus signal only; their real document identity (URL, tabId)
//      belongs to the Chrome extension, not this layer.

final class FrontmostWatcher {
    // Bundle IDs where document identity AND activity are owned elsewhere
    // (the Chrome extension) — never AX-title-watch or accrue activity for
    // these, even coarsely. Chrome only: Safari/Firefox/Edge have no
    // extension capturing their telemetry, so nothing suppresses for them —
    // they're treated as ordinary apps, full title-watching and activity
    // accrual, same as TextEdit (see DECISIONS.md, "Safari/Firefox/Edge are
    // not suppressed").
    static let browserBundleIds: Set<String> = [
        "com.google.Chrome",
    ]

    private var workspaceObserver: NSObjectProtocol?
    private var windowWatcher: WindowTitleWatcher?
    private var pollTimer: Timer?
    private var lastPolledTitle: String?

    // Called with the outgoing app's name right before switching focus, so
    // whatever activity accrued in the tail of the current heartbeat window
    // gets flushed instead of silently lost when the next 10s timer never
    // gets a chance to fire (see DECISIONS.md, "Heartbeat flush on
    // app-switch").
    var onBeforeFocusChange: ((String) -> Void)?
    private var lastFrontmostName: String?

    // Fires on every app-focus change (after the outgoing flush above) with
    // the incoming app's identity, so SessionManager can open a new session.
    var onFocusChanged: ((_ name: String, _ bundleId: String, _ title: String?, _ path: String?) -> Void)?

    // Fires when the FOCUSED WINDOW itself changes within the same app
    // (e.g. switching from january.txt to february.txt in TextEdit) — a
    // real doc/window switch, confirmed via AXUIElement identity (see
    // WindowTitleWatcher). Never fires for browser bundle IDs — see
    // class-level doc comment.
    var onDocChanged: ((_ title: String, _ path: String?) -> Void)?

    // Fires when the current window's title TEXT changes without the
    // window itself changing (e.g. an untitled document being named) —
    // cosmetic, never a session boundary. Added 2026-08-13 alongside the
    // doc-switch false-positive fix (see WindowTitleWatcher's doc comment).
    var onTitleTextChanged: ((_ title: String, _ path: String?) -> Void)?

    func start() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.handleFrontmostChanged(app: app, initial: false)
        }

        // Log whatever is frontmost at launch too, not just future switches.
        if let app = NSWorkspace.shared.frontmostApplication {
            handleFrontmostChanged(app: app, initial: true)
        }
    }

    // NSRunningApplication.localizedName reads the app's self-declared
    // CFBundleName, which can diverge from what Cmd+Tab/Dock/Finder actually
    // show (VS Code declares "Code" there, not "Visual Studio Code") —
    // found 2026-08-13 via the Phase 3 spike, where "Code" as a ribbon label
    // read as meaningless to the user. The name Cmd+Tab renders comes from
    // Finder/LaunchServices' display name instead, reachable via
    // FileManager.displayName(atPath:) on the app's bundle URL (confirmed
    // against real running apps: fixes Code -> Visual Studio Code, and
    // incidentally drops a stray leading invisible character
    // localizedName was returning for WhatsApp). Falls back to
    // localizedName when bundleURL is nil (background/system processes
    // that never appear in Cmd+Tab anyway, so the fallback's accuracy
    // doesn't matter as much there).
    private static func displayName(for app: NSRunningApplication) -> String {
        if let url = app.bundleURL {
            var name = FileManager.default.displayName(atPath: url.path)
            if name.hasSuffix(".app") {
                name.removeLast(4)
            }
            return name
        }
        return app.localizedName ?? "?"
    }

    private func handleFrontmostChanged(app: NSRunningApplication, initial: Bool) {
        if !initial, let outgoingName = lastFrontmostName {
            onBeforeFocusChange?(outgoingName)
        }

        let name = Self.displayName(for: app)
        lastFrontmostName = name
        let bundleId = app.bundleIdentifier ?? "?"
        let title = Self.frontmostWindowTitle(pid: app.processIdentifier) ?? "(no title)"
        let tag = initial ? "app-focus (initial)" : "app-focus"
        print("[NC capture] \(tag) name=\(name) bundleId=\(bundleId) title=\(title) ts=\(Self.nowMs())")

        let initialPath = Self.frontmostWindowDocumentPath(pid: app.processIdentifier)
        onFocusChanged?(name, bundleId, title == "(no title)" ? nil : title, initialPath)

        // Tear down any in-app watcher from the previous frontmost app.
        windowWatcher = nil
        pollTimer?.invalidate()
        pollTimer = nil
        lastPolledTitle = nil

        guard !Self.browserBundleIds.contains(bundleId) else {
            // Browsers: app-focus only, per DECISIONS.md. No window/title
            // watching — that's the Chrome extension's job, with real
            // URL/tabId fidelity this layer can't match.
            return
        }

        lastPolledTitle = title
        let watcher = WindowTitleWatcher(pid: app.processIdentifier)
        // Real doc/window switch — window identity changed (see
        // WindowTitleWatcher). Quick Look suppression still applies: its
        // preview window reports the same generic title regardless of
        // file, so treat it as noise, not a new document — see
        // isQuickLookTitle's doc comment.
        watcher.onWindowChanged = { [weak self] newTitle, path in
            guard let self = self else { return }
            guard !Self.isQuickLookTitle(newTitle) else {
                print("[NC capture] doc-focus (suppressed, Quick Look) name=\(name) bundleId=\(bundleId) ts=\(Self.nowMs())")
                return
            }
            self.lastPolledTitle = newTitle
            let pathSuffix = path.map { " path=\($0)" } ?? ""
            print("[NC capture] doc-focus name=\(name) bundleId=\(bundleId) title=\(newTitle)\(pathSuffix) ts=\(Self.nowMs())")
            self.onDocChanged?(newTitle, path)
        }
        // Cosmetic title-text change on the SAME window (e.g. untitled doc
        // being named) — never a doc-switch, see WindowTitleWatcher's doc
        // comment and DECISIONS.md "doc-switch false positive on title
        // text." Corrects the current session's stored title in place.
        watcher.onTitleTextChanged = { [weak self] newTitle, path in
            guard let self = self else { return }
            self.lastPolledTitle = newTitle
            let pathSuffix = path.map { " path=\($0)" } ?? ""
            print("[NC capture] title-text-changed (same doc) name=\(name) bundleId=\(bundleId) title=\(newTitle)\(pathSuffix) ts=\(Self.nowMs())")
            self.onTitleTextChanged?(newTitle, path)
        }
        watcher.start()
        windowWatcher = watcher

        // Poll fallback — catches apps that don't emit AX notifications
        // reliably (title-only changes, some Electron apps, etc). Unlike
        // the AX-notification path above, this has no independent window-
        // identity signal available (polling only ever reads title text) —
        // it's structurally stuck comparing title strings, so it keeps the
        // same false-positive exposure the AX path just fixed (an untitled
        // doc being named will still read as a doc-switch for apps that
        // land here). Accepted as a known, narrower limitation of the
        // fallback path rather than silently carrying the bug forward
        // unexamined — most apps use real AX notifications and take the
        // fixed path above; this only matters for the apps that don't.
        let pid = app.processIdentifier
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard let current = Self.frontmostWindowTitle(pid: pid), current != self.lastPolledTitle else { return }
            guard !Self.isQuickLookTitle(current) else {
                // Same reasoning as the AX-notification path above: leave
                // lastPolledTitle untouched so Quick Look closing reverts
                // cleanly to "unchanged" instead of registering as new.
                print("[NC capture] doc-focus (poll, suppressed, Quick Look) name=\(name) bundleId=\(bundleId) ts=\(Self.nowMs())")
                return
            }
            self.lastPolledTitle = current
            let path = Self.frontmostWindowDocumentPath(pid: pid)
            let pathSuffix = path.map { " path=\($0)" } ?? ""
            print("[NC capture] doc-focus (poll) name=\(name) bundleId=\(bundleId) title=\(current)\(pathSuffix) ts=\(Self.nowMs())")
            self.onDocChanged?(current, path)
        }
    }

    // Quick Look's preview window reports its own window title as "Quick
    // Look" — the same string, no per-file distinction — regardless of
    // which app hosts it (Finder, Mail attachments, etc). It's a transient
    // overlay on top of whatever's already selected, not a new document, so
    // toggling it must not read as a doc-switch: not scoped to Finder,
    // since the same overlay-not-a-document reasoning holds everywhere it
    // appears. Checked at the source of doc-switch detection (both AX
    // notification and poll-fallback paths above) so no phantom session
    // ever opens for it in the first place — see the capture-flooding
    // writeup, 2026-08-12, for why suppressing the resulting screenshot
    // downstream instead (Snapshot.swift's window-candidate filter, plus a
    // since-reverted capture cooldown in SessionManager) was solving the
    // symptom rather than the cause: the session churn itself (open/close/
    // heartbeat/DB row) was still happening on every flip, just quietly.
    private static func isQuickLookTitle(_ title: String) -> Bool {
        title == "Quick Look"
    }

    static func frontmostWindowTitle(pid: pid_t) -> String? {
        let appElement = AXUIElementCreateApplication(pid)
        var windowRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
        guard err == .success, let window = windowRef else { return nil }

        var titleRef: CFTypeRef?
        let titleErr = AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &titleRef)
        guard titleErr == .success, let title = titleRef as? String else { return nil }
        return title
    }

    // AXDocument — a standard NSAccessibility window attribute that
    // NSDocument-based apps (TextEdit, Preview, ...) populate with a
    // file:// URL string. Not guaranteed present on every app; callers
    // must treat nil as "no path available," not an error.
    static func frontmostWindowDocumentPath(pid: pid_t) -> String? {
        let appElement = AXUIElementCreateApplication(pid)
        var windowRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
        guard err == .success, let window = windowRef else { return nil }
        return documentPath(of: window as! AXUIElement)
    }

    static func documentPath(of window: AXUIElement) -> String? {
        var docRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &docRef)
        guard err == .success, let urlString = docRef as? String else { return nil }
        return urlString
    }

    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}

// MARK: - In-app window/title watcher (non-browser apps only)
//
// AXObserver on a single app's PID, watching for the focused window
// changing (switching documents/windows within the app) or that window's
// title changing (e.g. an untitled document being saved with a name).
// Scoped to one app at a time; FrontmostWatcher tears this down and
// recreates it whenever the frontmost app changes.
//
// Two distinct notifications, two distinct meanings — found 2026-08-13
// (Phase 3 spike) after a real capture bug: a single undifferentiated
// handler was firing a doc-switch on ANY title text change, including a
// brand-new untitled document simply being named/saved ("Untitled" ->
// "notes.rtf" is the SAME document, not a switch — see DECISIONS.md,
// "doc-switch false positive on title text"). The fix isn't a new
// signal — kAXFocusedWindowChangedNotification was already being
// listened for — it's that the callback discarded WHICH notification
// fired and treated both identically. Now:
//   - kAXFocusedWindowChangedNotification: a genuinely different
//     AXUIElement became focused (confirmed via CFEqual identity, not
//     title text) — a real doc/window switch (january.txt -> february.txt).
//   - kAXTitleChangedNotification: the CURRENT window's title text
//     mutated — cosmetic (autosave markers, untitled-doc naming), never a
//     switch on its own; only corrects the stored title in place.
final class WindowTitleWatcher {
    private let pid: pid_t
    private var axObserver: AXObserver?
    private var appElement: AXUIElement?
    private var currentWindow: AXUIElement?

    // Real doc/window switch — the focused AXUIElement changed identity.
    var onWindowChanged: ((String, String?) -> Void)?
    // Cosmetic — same window, title text mutated. Never a session boundary.
    var onTitleTextChanged: ((String, String?) -> Void)?

    init(pid: pid_t) {
        self.pid = pid
    }

    func start() {
        let appElement = AXUIElementCreateApplication(pid)
        self.appElement = appElement

        var observer: AXObserver?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon = refcon else { return }
            let watcher = Unmanaged<WindowTitleWatcher>.fromOpaque(refcon).takeUnretainedValue()
            watcher.handleNotification(element: element, notification: notification as String)
        }

        let err = AXObserverCreate(pid, callback, &observer)
        guard err == .success, let observer = observer else {
            print("[NC capture] WindowTitleWatcher: failed to create AXObserver for pid=\(pid) err=\(err.rawValue)")
            return
        }
        self.axObserver = observer

        // Watch the app element for focused-window changes, and register
        // for title changes on whatever window is focused right now.
        AXObserverAddNotification(observer, appElement, kAXFocusedWindowChangedNotification as CFString, selfPtr)
        if let window = Self.focusedWindow(of: appElement) {
            currentWindow = window
            AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, selfPtr)
        }

        CFRunLoopAddSource(
            CFRunLoopGetCurrent(),
            AXObserverGetRunLoopSource(observer),
            .commonModes
        )
    }

    private func handleNotification(element: AXUIElement, notification: String) {
        if notification == kAXFocusedWindowChangedNotification as String {
            handleFocusedWindowChanged()
        } else if notification == kAXTitleChangedNotification as String {
            handleTitleTextChanged(element: element)
        }
    }

    // A different window came forward. Re-attach the title-changed
    // notification to it (each window is a distinct AXUIElement, so the
    // old registration doesn't carry over), then fire the real doc-switch
    // signal — window IDENTITY changed, confirmed via CFEqual, not title
    // text (two windows can share a title; the same window's title can
    // also change without a switch — text alone can't disambiguate either
    // direction).
    private func handleFocusedWindowChanged() {
        guard let observer = axObserver, let appElement = appElement,
              let window = Self.focusedWindow(of: appElement) else { return }

        let isSameWindow = currentWindow.map { CFEqual($0, window) } ?? false
        currentWindow = window
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(observer, window, kAXTitleChangedNotification as CFString, selfPtr)

        guard !isSameWindow else { return } // defensive: notification fired but AX reports the same element
        guard let title = Self.title(of: window) else { return }
        let path = FrontmostWatcher.documentPath(of: window)
        onWindowChanged?(title, path)
    }

    // The current window's title text changed — not a switch. Only fires
    // for the window we're already tracking (a stale registration on a
    // window that's no longer focused could otherwise still deliver here).
    private func handleTitleTextChanged(element: AXUIElement) {
        guard let currentWindow, CFEqual(currentWindow, element) else { return }
        guard let title = Self.title(of: element) else { return }
        let path = FrontmostWatcher.documentPath(of: element)
        onTitleTextChanged?(title, path)
    }

    private static func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        var windowRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
        guard err == .success, let window = windowRef else { return nil }
        return (window as! AXUIElement)
    }

    private static func title(of element: AXUIElement) -> String? {
        var titleRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef)
        guard err == .success, let title = titleRef as? String, !title.isEmpty else { return nil }
        return title
    }

    deinit {
        if let observer = axObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetCurrent(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
        }
    }
}

// MARK: - Global event tap (keys, clicks, scroll — counts only)

final class EventCounter {
    // Physical-key virtual keycodes (layout-independent position, not the
    // character produced) — ANSI-C/X/V, per Carbon's HIToolbox key codes.
    private static let keycodeC: Int64 = 8
    private static let keycodeX: Int64 = 7
    private static let keycodeV: Int64 = 9

    private(set) var keyCount = 0
    private(set) var clickCount = 0
    private(set) var scrollCount = 0
    private(set) var copyCount = 0
    private(set) var cutCount = 0
    private(set) var pasteCount = 0
    private var tap: CFMachPort?

    // Epoch ms of the last key/click/scroll seen — the idle-split signal
    // (SessionManager, Step 3). 0 until the first event arrives; not reset
    // by snapshotAndReset(), since idle-split cares about wall-clock
    // silence, not per-heartbeat counts.
    private(set) var lastInputTimeMs: Int64 = 0

    func start() {
        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly, // never modify/consume events
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let counter = Unmanaged<EventCounter>.fromOpaque(refcon).takeUnretainedValue()
                switch type {
                case .keyDown:
                    counter.keyCount += 1
                    // Cut/copy/paste: Cmd-chord only, keycode only — never
                    // inspects clipboard content (see DECISIONS.md).
                    if event.flags.contains(.maskCommand) {
                        let keycode = event.getIntegerValueField(.keyboardEventKeycode)
                        switch keycode {
                        case EventCounter.keycodeC: counter.copyCount += 1
                        case EventCounter.keycodeX: counter.cutCount += 1
                        case EventCounter.keycodeV: counter.pasteCount += 1
                        default: break
                        }
                    }
                case .leftMouseDown, .rightMouseDown: counter.clickCount += 1
                case .scrollWheel: counter.scrollCount += 1
                default: break
                }
                counter.lastInputTimeMs = FrontmostWatcher.nowMs()
                return Unmanaged.passUnretained(event) // pass through untouched
            },
            userInfo: selfPtr
        ) else {
            print("[NC capture] FAILED to create event tap — check Input Monitoring permission")
            return
        }

        self.tap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("[NC capture] event tap installed")
    }

    func snapshotAndReset() -> (key: Int, click: Int, scroll: Int, copy: Int, cut: Int, paste: Int) {
        let snap = (keyCount, clickCount, scrollCount, copyCount, cutCount, pasteCount)
        keyCount = 0
        clickCount = 0
        scrollCount = 0
        copyCount = 0
        cutCount = 0
        pasteCount = 0
        return snap
    }
}

// MARK: - Wiring

// Screenshot capture (Snapshot.swift) needs a live NSApplication/
// WindowServer connection — SCScreenshotManager.captureImage hard-crashes
// (CGS_REQUIRE_INIT) under a bare RunLoop.main.run(), confirmed via the
// ScreenshotSpike prototype (DECISIONS.md, "Per-app screenshot capture").
// So the whole wiring now runs from an NSApplicationDelegate instead of
// top-level statements + RunLoop.main.run(). .accessory activation policy
// is the LSUIElement-equivalent (no Dock icon), so this stays
// LaunchAgent-compatible exactly as before.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var storage: Storage!
    var sessionManager: SessionManager!
    var lockWatcher: LockWatcher!
    var frontmostWatcher: FrontmostWatcher!
    var hotkeyWatcher: HotkeyWatcher!
    var overlayPanel: OverlayPanel!
    var heartbeatTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = checkAccessibilityPermission()
        _ = checkInputMonitoringPermission()

        let dbPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".focusstream2")
            .appendingPathComponent("capture.sqlite3")
        try! FileManager.default.createDirectory(
            at: dbPath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        storage = Storage(path: dbPath.path)
        try! storage.open()

        let eventCounter = EventCounter()
        eventCounter.start()

        sessionManager = SessionManager(storage: storage, eventCounter: eventCounter)
        sessionManager.start()

        lockWatcher = LockWatcher(storage: storage, sessionManager: sessionManager)
        lockWatcher.start()

        frontmostWatcher = FrontmostWatcher()

        // Flush pending activity into the outgoing session, then close it,
        // right before focus moves — so the tail of the current heartbeat
        // window isn't silently lost to a switch the fixed 10s timer never
        // got a chance to see (see DECISIONS.md, "Heartbeat flush on
        // app-switch").
        frontmostWatcher.onBeforeFocusChange = { [sessionManager] _ in
            sessionManager?.closeCurrentSession(reason: .appSwitch, atMs: FrontmostWatcher.nowMs())
        }

        frontmostWatcher.onFocusChanged = { [sessionManager] name, bundleId, title, path in
            sessionManager?.openSession(
                appName: name,
                bundleId: bundleId,
                windowTitle: title,
                documentPath: path,
                atMs: FrontmostWatcher.nowMs()
            )
        }

        frontmostWatcher.onDocChanged = { [sessionManager] title, path in
            sessionManager?.handleDocChanged(windowTitle: title, documentPath: path, atMs: FrontmostWatcher.nowMs())
        }

        frontmostWatcher.onTitleTextChanged = { [sessionManager] title, path in
            sessionManager?.handleTitleTextChanged(windowTitle: title, documentPath: path, atMs: FrontmostWatcher.nowMs())
        }

        frontmostWatcher.start()

        // Every 10s, fold activity into whatever session is currently open
        // — mirrors FocusStream's heartbeat window. Also the trigger point
        // for screenshot capture (Snapshot.swift): see SessionManager.
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [sessionManager] _ in
            sessionManager?.accrueHeartbeat(atMs: FrontmostWatcher.nowMs())
        }

        // Phase 4/5 — hotkey toggles the overlay panel, now hosting the
        // forked Sources/Dashboard/ code reading live via nc:// (PHASES.md
        // Phase 5). Same snapshot directory Snapshot.swift already writes
        // to — one real store, not a second copy (see Phase 5 fork notes).
        overlayPanel = OverlayPanel(storage: storage, snapshotDir: SnapshotCapture.directory)
        hotkeyWatcher = HotkeyWatcher()
        hotkeyWatcher.onTriggered = { [overlayPanel] in
            overlayPanel?.toggle()
        }
        hotkeyWatcher.start()

        print("[NC capture] running — Ctrl-C to stop")
    }

    // Awaits the final session's insert (and any capture it was blocked
    // on) before closing storage — see SessionManager.shutdown()'s doc
    // comment for the corruption this fixes.
    func shutdown() async {
        await sessionManager?.shutdown()
        storage?.close()
    }
}

let delegate = AppDelegate()

// Best-effort flush on normal termination (Ctrl-C). Not a substitute for
// launchd's KeepAlive/crash-restart (Step 6) — this only covers the clean
// exit path. signal()'s handler can't be `async` itself, so it hands off
// to a Task and exits from there once shutdown() actually completes.
signal(SIGINT) { _ in
    Task {
        await delegate.shutdown()
        exit(0)
    }
}

let app = NSApplication.shared
app.delegate = delegate
app.setActivationPolicy(.accessory) // LSUIElement-equivalent: no Dock icon
app.run()
