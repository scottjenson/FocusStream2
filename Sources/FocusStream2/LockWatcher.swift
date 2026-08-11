// Phase 1 — screen lock/unlock detection.
//
// Mirrors FocusStream's lock-interval philosophy (DECISIONS.md, "Lock
// intervals"): only the locked state is recorded as ground truth — never
// idle/active polling. A lock→unlock round-trip appends one {start, end}
// interval to the `lock_intervals` table, consumed at display-time later
// (Phase 3), not rendered anywhere here.
//
// com.apple.screenIsLocked / com.apple.screenIsUnlocked are distributed
// notifications posted by loginwindow — undocumented but long-stable API,
// the standard way third-party tools observe screen lock on macOS (no
// public NSWorkspace equivalent exists).

import Foundation

final class LockWatcher {
    private let storage: Storage
    private let sessionManager: SessionManager
    private var lockStartMs: Int64?

    init(storage: Storage, sessionManager: SessionManager) {
        self.storage = storage
        self.sessionManager = sessionManager
    }

    func start() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(
            self,
            selector: #selector(handleLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        print("[NC lock] observing screen lock/unlock")
    }

    @objc private func handleLocked() {
        let now = FrontmostWatcher.nowMs()
        lockStartMs = now
        print("[NC lock] screen locked ts=\(now)")
        sessionManager.handleScreenLocked(atMs: now)
    }

    @objc private func handleUnlocked() {
        let now = FrontmostWatcher.nowMs()
        print("[NC lock] screen unlocked ts=\(now)")
        guard let start = lockStartMs else {
            // Unlock without a prior observed lock (e.g. process started
            // while already locked) — nothing coherent to record.
            return
        }
        lockStartMs = nil
        storage.insertLockInterval(id: UUID().uuidString, startMs: start, endMs: now)
        sessionManager.handleScreenUnlocked(atMs: now)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }
}
