// Phase 1 — owns the single currently-open AppSession, opening/closing it
// on the boundaries FocusStream's own SessionBlock lifecycle recognizes:
// app switch, in-app doc/window switch, idle split, screen lock, shutdown.
//
// One session open at a time, mirroring FocusStream's "switching tabs
// finalizes the session" rule (spec/capture.md) — switching apps/docs here
// finalizes the current AppSession and starts a new one.

import Foundation

final class SessionManager {
    private let storage: Storage
    private let eventCounter: EventCounter
    private var current: AppSession?

    // Remembers the last session's app identity across a close, so
    // lock/unlock can reopen a session for the same app without depending
    // on NSWorkspace firing a fresh app-focus notification — it won't if
    // the same app is still frontmost after unlock (see handleScreenUnlocked).
    private var lastKnownApp: (name: String, bundleId: String, title: String?, path: String?)?

    // Idle-split: mirrors FocusStream's IDLE_SPLIT_MS (5 min). Derived from
    // the event tap's own last-input timestamp, not a separate OS API —
    // Phase 1 build note in PHASES.md ("event-tap idle-since is simpler to
    // derive here than Chrome's `idle` permission was").
    static let idleSplitMs: Int64 = 5 * 60 * 1000
    private var idleCheckTimer: Timer?

    init(storage: Storage, eventCounter: EventCounter) {
        self.storage = storage
        self.eventCounter = eventCounter
    }

    func start() {
        idleCheckTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.checkIdleSplit()
        }
    }

    // MARK: - Session boundaries

    func openSession(appName: String, bundleId: String, windowTitle: String?, documentPath: String?, atMs: Int64) {
        current = AppSession(
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            documentPath: documentPath,
            startTimeMs: atMs
        )
        lastKnownApp = (appName, bundleId, windowTitle, documentPath)
        print("[NC session] open app=\(appName) title=\(windowTitle ?? "(no title)") ts=\(atMs)")
        maybeStartPathResolution(for: current!)
    }

    // Shared by openSession/handleDocChanged/handleTitleTextChanged: if
    // AXDocument already gave us a real path, there's nothing to resolve —
    // it's ground truth and free. Otherwise, if the title looks like it
    // could name a real file, mark this session eligible for the
    // heartbeat-driven Spotlight resolution attempt (see accrueHeartbeat).
    private func maybeStartPathResolution(for session: AppSession) {
        guard session.documentPath == nil else { return }
        let fragment = DocPathResolver.filenameFragment(fromTitle: session.windowTitle ?? "")
        guard !fragment.isEmpty else { return }
        session.pathResolutionAttempts = 0
    }

    // Closes the current session (if any) with the given reason, persists
    // it if admissible, and clears `current`. Callers open the next session
    // afterward, if any. Returns the (unstructured) Task doing the actual
    // insert/discard, so shutdown() can await it before closing storage
    // out from under a still-pending write — see shutdown() below.
    @discardableResult
    func closeCurrentSession(reason: SessionEndReason, atMs: Int64) -> Task<Void, Never>? {
        guard let session = current else { return nil }
        accrueHeartbeat(atMs: atMs)
        session.finalize(reason: reason, atMs: atMs)
        current = nil

        return Task {
            // Wait for any in-flight capture before deciding insert vs.
            // discard — prevents the same race FocusStream's "heartbeat-
            // path race" fix addressed: an unawaited capture landing
            // after finalize already judged the session (DECISIONS.md).
            await session.snapshotTask?.value

            if session.isAdmissible {
                // Safe to check the filesystem here: we just awaited
                // session.snapshotTask above, so any capture this session
                // triggered has already succeeded, failed, or been ruled
                // out — never still in flight (DECISIONS.md, "Per-app
                // screenshot capture"). Storage.insert itself no longer
                // derives this — see Storage.swift.
                let snapshotURL = SnapshotCapture.path(for: session.id)
                let snapshotPath = FileManager.default.fileExists(atPath: snapshotURL.path) ? snapshotURL.path : nil
                storage.insert(session, snapshotPath: snapshotPath)
                print("[NC session] close app=\(session.appName) reason=\(reason.rawValue) duration=\(session.endTimeMs - session.startTimeMs)ms heartbeats=\(session.heartbeats)")
            } else {
                print("[NC session] discard (blip) app=\(session.appName) duration=\(session.endTimeMs - session.startTimeMs)ms")
                // A blip can still have fired a snapshot (heartbeat and
                // blip-discard are decided independently), so prune it
                // here — mirrors FocusStream's finalize-deletes-the-snap-
                // of-a-rejected-session rule (DECISIONS.md).
                if session.snapshotTask != nil {
                    SnapshotCapture.discard(sessionId: session.id)
                }
            }
        }
    }

    // Folds the event counter's current snapshot into whatever session is
    // open right now, without closing it. Shared by the periodic heartbeat
    // timer and session-close paths (see DECISIONS.md, "Heartbeat flush on
    // app-switch") so activity is never silently dropped in a window a
    // boundary cuts short.
    //
    // Browser-suppression rule (DECISIONS.md, "double-counting risk"):
    // activity counts are discarded, never accrued, while a known browser
    // is frontmost — this is a capture-time decision, not a later
    // reconciliation. Phase 1 can't tell "extension-covered tab time" apart
    // from "browser chrome the extension will never see" (it only knows
    // "Chrome is frontmost"), so recording real counts for either risks
    // double-counting once Phase 2's extension-side sessions land for the
    // same window. The session itself still opens/closes normally — end_time
    // still advances below — so the timeline has no gap, just zero activity.
    func accrueHeartbeat(atMs: Int64) {
        guard let session = current else {
            // No open session (e.g. at startup before the first app-focus
            // event) — drop counts rather than accruing to nothing.
            _ = eventCounter.snapshotAndReset()
            return
        }
        let snap = eventCounter.snapshotAndReset()
        let isBrowser = FrontmostWatcher.browserBundleIds.contains(session.bundleId)
        if isBrowser {
            session.touch(nowMs: atMs)
        } else {
            session.accrue(snap, nowMs: atMs)
        }

        // Screenshot capture (Snapshot.swift / DECISIONS.md, "Per-app
        // screenshot capture"): fire on the first heartbeat this session
        // sees, never at open — the window may not be rendered yet at the
        // open instant (the "wrong content" trap FocusStream's own
        // snapshot feature hit and fixed the same way: tie capture to
        // dwell time, not the transition edge). Never fires for browser
        // sessions — same suppression rule as activity counts: the
        // extension owns Chrome's screenshot, this layer would only ever
        // double-capture or capture browser chrome, not tab content.
        if !isBrowser && session.snapshotTask == nil {
            let sessionId = session.id
            let bundleId = session.bundleId
            session.snapshotTask = Task { await SnapshotCapture.capture(sessionId: sessionId, bundleId: bundleId) }
        }

        maybeAttemptPathResolution(for: session)
    }

    // Rides the existing 10s heartbeat cadence rather than a dedicated
    // timer (Scott, 2026-08-14: "ten seconds might be a reasonable
    // compromise" given the ~8.4s measured Spotlight-indexing latency —
    // one heartbeat after the title/doc becomes eligible won't reliably
    // hit yet, but the second nearly always will). Capped at
    // maxPathResolutionAttempts so sessions that will never resolve
    // (Finder, non-filename titles) don't retry for their whole lifetime —
    // they just persist with documentPath == nil, same as today.
    private func maybeAttemptPathResolution(for session: AppSession) {
        guard session.documentPath == nil else { return }
        guard session.pathResolutionTask == nil else { return } // already in flight
        guard session.pathResolutionAttempts < AppSession.maxPathResolutionAttempts else { return }

        let fragment = DocPathResolver.filenameFragment(fromTitle: session.windowTitle ?? "")
        guard !fragment.isEmpty else { return }

        session.pathResolutionAttempts += 1
        let attempt = session.pathResolutionAttempts
        let sessionId = session.id
        session.pathResolutionTask = Task { [weak self, weak session] in
            let resolved = await DocPathResolver.resolve(fragment: fragment)
            session?.pathResolutionTask = nil
            guard let resolved else {
                print("[NC docpath] miss \(sessionId) attempt=\(attempt) fragment=\(fragment)")
                return
            }
            // Only apply if this is still the same session the caller
            // resolved for — it may have closed/moved on while the mdfind
            // subprocess was running. Cheap correctness check, mirrors the
            // "frontmost app changed before capture" guard in Snapshot.swift.
            guard let session, self?.current === session else {
                print("[NC docpath] resolved \(sessionId) but session no longer current, discarding: \(resolved)")
                return
            }
            session.documentPath = resolved
            print("[NC docpath] resolved \(sessionId) attempt=\(attempt): \(resolved)")
        }
    }

    // Called from FrontmostWatcher when a DIFFERENT AXUIElement window
    // becomes focused within the same app (e.g. switching from january.txt
    // to february.txt in TextEdit) — a real doc/window switch, closes the
    // current session and opens a new one.
    func handleDocChanged(windowTitle: String, documentPath: String?, atMs: Int64) {
        guard let session = current else { return }
        closeCurrentSession(reason: .docSwitch, atMs: atMs)
        openSession(
            appName: session.appName,
            bundleId: session.bundleId,
            windowTitle: windowTitle,
            documentPath: documentPath,
            atMs: atMs
        )
    }

    // Called from FrontmostWatcher when the FOCUSED window's title text
    // changes without the window itself changing (e.g. an untitled
    // TextEdit document being named/saved: "Untitled" -> "notes.rtf") —
    // corrects the current session's stored title/path in place. No
    // session boundary: same window, same document, cosmetic text change
    // only. Found 2026-08-13 (Phase 3 spike): the old handleDocChanged was
    // firing on title text alone, so naming an untitled document produced
    // a phantom doc-switch even though the user never left the document —
    // see DECISIONS.md, "doc-switch false positive on title text."
    func handleTitleTextChanged(windowTitle: String, documentPath: String?, atMs: Int64) {
        guard let session = current else { return }
        session.windowTitle = windowTitle
        if let documentPath { session.documentPath = documentPath }
        // A title-text-only change is exactly the untitled-doc-gets-saved
        // case (DECISIONS.md, "doc-switch false positive on title text")
        // that motivated retrying resolution here, not just at open — the
        // filename becomes real/searchable only after the save, so the
        // fragment we'd search on may not have existed at session-open time.
        maybeStartPathResolution(for: session)
    }

    private func checkIdleSplit() {
        guard let session = current else { return }
        let now = FrontmostWatcher.nowMs()
        let lastInput = eventCounter.lastInputTimeMs
        // No activity ever seen this run — don't split on startup silence.
        guard lastInput > 0 else { return }
        guard now - lastInput >= Self.idleSplitMs else { return }

        // Finalize at last-input time, not now — the idle gap itself isn't
        // attention (mirrors FocusStream's idle-split: end = lastActiveTs + 10s
        // clamp; here the tail clamp is the 30s idle-check cadence itself).
        let splitAtMs = lastInput
        closeCurrentSession(reason: .idleSplit, atMs: splitAtMs)
        openSession(
            appName: session.appName,
            bundleId: session.bundleId,
            windowTitle: session.windowTitle,
            documentPath: session.documentPath,
            atMs: now
        )
    }

    // Called by the screen-lock observer (main.swift) on lock. Closes the
    // current session with reason "lock" — distinct from idle-split, since
    // this is real OS ground truth, not a derived heuristic (mirrors
    // FocusStream's lock-interval philosophy: DECISIONS.md, "Lock
    // intervals").
    func handleScreenLocked(atMs: Int64) {
        closeCurrentSession(reason: .lock, atMs: atMs)
        // lastKnownApp deliberately survives this close (unlike the normal
        // close path, which has a fresh app-focus event coming right after)
        // — handleScreenUnlocked needs it to reopen the same app.
    }

    // Called by the screen-lock observer on unlock. Reopens a session for
    // whatever app was frontmost before the lock — NSWorkspace does NOT
    // reliably fire a fresh app-focus notification here (only does so if
    // the frontmost app actually changed across the lock screen, e.g. via
    // fast user switching), so this can't rely on onFocusChanged alone.
    func handleScreenUnlocked(atMs: Int64) {
        guard let app = lastKnownApp else { return }
        openSession(appName: app.name, bundleId: app.bundleId, windowTitle: app.title, documentPath: app.path, atMs: atMs)
    }

    // Awaitable so callers (main.swift's SIGINT handler) can be sure the
    // final session's insert (and any capture it was waiting on) has
    // actually landed before closing storage — without this, storage.close()
    // could run while the unstructured Task from closeCurrentSession is
    // still mid-insert, corrupting the handle out from under it (seen live:
    // "prepare failed: bad parameter or other API misuse" on shutdown,
    // 2026-08-12 — this fixed it).
    func shutdown() async {
        await closeCurrentSession(reason: .shutdown, atMs: FrontmostWatcher.nowMs())?.value
    }
}
