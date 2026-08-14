// Phase 1 — SessionBlock-equivalent model.
//
// Mirrors FocusStream's SessionBlock (spec/capture.md) with app+window
// identity substituted for URL identity. See DECISIONS.md for the
// wide-table schema reasoning (this struct maps 1:1 to the "app" half of
// the sessions table's nullable-by-source columns).

import Foundation

struct ActivityTotals {
    var keys = 0
    var clicks = 0
    var scroll = 0
    var copy = 0
    var cut = 0
    var paste = 0

    var isZero: Bool {
        keys == 0 && clicks == 0 && scroll == 0 && copy == 0 && cut == 0 && paste == 0
    }
}

enum SessionEndReason: String {
    case appSwitch = "app_switch"     // frontmost app changed
    case docSwitch = "doc_switch"     // in-app document/window changed
    case idleSplit = "idle_split"     // no activity for IDLE_SPLIT_MS
    case lock = "lock"                // screen locked
    case shutdown = "shutdown"        // process exiting
}

final class AppSession {
    let id: String
    let appName: String
    let bundleId: String
    var windowTitle: String?
    var documentPath: String?
    let startTimeMs: Int64
    private(set) var endTimeMs: Int64
    private(set) var endReason: SessionEndReason = .shutdown

    private(set) var activity = ActivityTotals()
    private(set) var heartbeats = 0

    // Set to the in-flight capture Task once SnapshotCapture.capture() has
    // been fired for this session (not necessarily succeeded — capture is
    // best-effort/soft-fail). Non-nil doubles as "already triggered, don't
    // re-fire on a later heartbeat." SessionManager.closeCurrentSession
    // awaits this before inserting/discarding — otherwise a short session
    // can close (and query snapshotExists) before the async capture has
    // finished writing its file, the same heartbeat-path race FocusStream
    // hit and fixed by awaiting (DECISIONS.md). See Snapshot.swift.
    var snapshotTask: Task<Void, Never>?

    // Best-effort Spotlight-recency path resolution (DocPathResolver.swift)
    // for sessions where AXDocument came back empty. `pathResolutionTask`
    // non-nil doubles as "an attempt is currently in flight" (same
    // convention as snapshotTask) so accrueHeartbeat doesn't fire a second
    // overlapping mdfind call while one is still running. Capped by
    // attempts, not a wall-clock timeout, since it rides the heartbeat
    // cadence rather than its own timer — see SessionManager.accrueHeartbeat.
    var pathResolutionTask: Task<Void, Never>?
    var pathResolutionAttempts = 0
    static let maxPathResolutionAttempts = 3

    init(appName: String, bundleId: String, windowTitle: String?, documentPath: String?, startTimeMs: Int64) {
        self.id = UUID().uuidString
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.documentPath = documentPath
        self.startTimeMs = startTimeMs
        self.endTimeMs = startTimeMs
    }

    // Called every heartbeat window (10s) or activity flush while this
    // session is still open, folding in that window's counts.
    func accrue(_ snapshot: (key: Int, click: Int, scroll: Int, copy: Int, cut: Int, paste: Int), nowMs: Int64) {
        activity.keys += snapshot.key
        activity.clicks += snapshot.click
        activity.scroll += snapshot.scroll
        activity.copy += snapshot.copy
        activity.cut += snapshot.cut
        activity.paste += snapshot.paste
        let hadActivity = snapshot.key > 0 || snapshot.click > 0 || snapshot.scroll > 0
            || snapshot.copy > 0 || snapshot.cut > 0 || snapshot.paste > 0
        if hadActivity {
            heartbeats += 1
        }
        endTimeMs = nowMs
    }

    // Advances the end boundary without accruing any activity — used for
    // browser sessions (see SessionManager.accrueHeartbeat / DECISIONS.md
    // browser-suppression rule), where presence is recorded but counts are
    // deliberately discarded, never attributed.
    func touch(nowMs: Int64) {
        endTimeMs = nowMs
    }

    // Finalizes this session's end boundary. Does NOT decide admission —
    // callers check `isAdmissible` before persisting (see DECISIONS.md /
    // FocusStream's rung-1 admission filter).
    func finalize(reason: SessionEndReason, atMs: Int64) {
        endReason = reason
        endTimeMs = atMs
    }

    // Rung-1 admission filter (mirrors FocusStream's BLIP_MS rule): discard
    // sessions under 2s with zero heartbeats and zero activity — the
    // fingerprint of rapid app-switch flicker (Cmd-Tab flicks, Spotlight),
    // not real attention. One heartbeat or one activity event keeps it.
    static let blipMs: Int64 = 2000

    var isAdmissible: Bool {
        let duration = endTimeMs - startTimeMs
        if duration >= Self.blipMs { return true }
        return heartbeats > 0 || !activity.isZero
    }
}
