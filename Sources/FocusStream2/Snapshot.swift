// Phase 1 — per-session screenshot capture, folded in from the standalone
// spike (Sources/ScreenshotSpike) once it proved out. See PHASES.md's
// screenshot sub-gate and DECISIONS.md, "Per-app screenshot capture."
//
// Mirrors FocusStream's snapshot-preview model (decisions/
// snapshot_implementation.md there) as closely as the native mechanism
// allows, since Phase 2 needs both sides capturing comparable data to
// merge:
//   - one screenshot per session, captured once it QUALIFIES to display,
//     never at session-open (the window may not be rendered yet — the
//     "wrong content" trap FocusStream's own doc hit and fixed by tying
//     capture to the first heartbeat / transit qualification, not the
//     open instant).
//   - stored keyed by session id, never inline in the row read on every
//     query (FocusStream: snap:<id> in chrome.storage.local; here: a file
//     on disk, path in the sessions row — same non-embedding property,
//     native-appropriate shape).
//   - pruned with its session: a session that turns out inadmissible
//     (blip-discarded) has its screenshot deleted too, same as
//     FocusStream's finalize-deletes-the-snap-of-a-rejected-session rule.
//
// Native's session lifecycle has no separate "transit filter" — admission
// is AppSession.isAdmissible, decided at close. So the trigger native uses
// is the first heartbeat landing while a session is open (mirrors
// FocusStream's original "first heartbeat only" rule, pre-unification):
// by heartbeat time (10s cadence) the window is definitely rendered and
// still frontmost, same render-readiness guarantee, simpler than
// replicating the full multi-arm transit-qualification unification for a
// research prototype.

import AppKit
import ScreenCaptureKit
import CoreImage

enum SnapshotCapture {
    // Same knobs as the spike, confirmed against real captures there
    // (2026-08-12): ~120ms raw capture, ~375ms total, ~120KB output.
    static let targetWidth: CGFloat = 1280
    static let jpegQuality: CGFloat = 0.6

    static let directory: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".focusstream2")
            .appendingPathComponent("snapshots")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func path(for sessionId: String) -> URL {
        directory.appendingPathComponent("\(sessionId).jpg")
    }

    // Best-effort, mirroring FocusStream's "all soft" failure contract —
    // every failure path just logs and returns. A missing screenshot must
    // never affect session capture itself.
    //
    // SCScreenshotManager requires a live NSApplication/WindowServer
    // connection (spike finding, DECISIONS.md 2026-08-12) — this must run
    // from a process using NSApplication.run(), not a bare RunLoop.
    static func capture(sessionId: String, bundleId: String) async {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier == bundleId else {
            // Frontmost app has already moved on by heartbeat time — the
            // session this capture was meant for is stale. Skip rather
            // than photograph the wrong app (same wrong-content trap
            // FocusStream's flush-on-hidden guard exists for).
            print("[NC snapshot] skip \(sessionId): frontmost app changed before capture")
            return
        }
        let pid = frontApp.processIdentifier

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            print("[NC snapshot] skip \(sessionId): SCShareableContent failed: \(error)")
            return
        }

        // Largest on-screen window for the pid — same heuristic as the
        // spike; unvalidated against real multi-window apps, tracked as
        // an open item in PHASES.md's screenshot sub-gate.
        //
        // Finder carve-out: Finder always owns a full-screen "desktop"
        // window (the icons layer) in addition to any Finder browser
        // windows the user actually opened. That desktop window sits at
        // kCGDesktopWindowLevel (well below normal windowLayer 0), has no
        // title, and is usually the largest window by area — so the raw
        // "largest window" heuristic picked it for every Finder session,
        // producing a blank/white screenshot every time. Restrict to
        // normal-layer, titled windows so a real Finder browser window
        // wins when one exists, and skip capture entirely (rather than
        // save a blank desktop shot) when it doesn't — e.g. Finder
        // frontmost with no browser window open.
        // Quick Look carve-out: Finder's Quick Look preview is itself a
        // normal-layer, titled window ("Quick Look"), so it passes the
        // filter above. Its title also flip-flops with the underlying
        // folder title as the user arrows through files (seen live,
        // 2026-08-12: 28 flips in one session), which — combined with the
        // capture-on-first-heartbeat timing below — was minting a burst of
        // near-duplicate screenshots per flicker. It's a transient overlay,
        // not the document/folder the user is looking at, so treat it like
        // the desktop window: never a valid capture target.
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0
                && !($0.title ?? "").isEmpty && $0.title != "Quick Look"
        }
        guard let window = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        else {
            print("[NC snapshot] skip \(sessionId): no capturable window for pid=\(pid)")
            return
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.showsCursor = false

        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            // Soft-fail landing zone: occluded/minimized window, DRM
            // content, denied/not-yet-granted TCC. Mirrors FocusStream's
            // snapErr: breadcrumb intent, but logged only for now — a
            // research prototype doesn't need the breadcrumb's storage
            // round-trip until this proves worth productionizing further.
            print("[NC snapshot] capture FAILED for \(sessionId): \(error)")
            return
        }

        let srcWidth = CGFloat(cgImage.width)
        let scale = min(1.0, targetWidth / srcWidth) // never upscale a small window
        let outWidth = max(1, Int(srcWidth * scale))
        let outHeight = max(1, Int(CGFloat(cgImage.height) * scale))

        let ciImage = CIImage(cgImage: cgImage).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let scaledCG = CIContext().createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: outWidth, height: outHeight)) else {
            print("[NC snapshot] downscale FAILED for \(sessionId)")
            return
        }

        guard let jpegData = NSBitmapImageRep(cgImage: scaledCG)
            .representation(using: .jpeg, properties: [.compressionFactor: jpegQuality])
        else {
            print("[NC snapshot] JPEG encode FAILED for \(sessionId)")
            return
        }

        do {
            try jpegData.write(to: path(for: sessionId))
            print("[NC snapshot] captured \(sessionId) \(outWidth)x\(outHeight) \(jpegData.count / 1024)KB")
        } catch {
            print("[NC snapshot] write FAILED for \(sessionId): \(error)")
        }
    }

    // Called at finalize for any session that didn't pass
    // AppSession.isAdmissible — mirrors FocusStream's finalize-prunes-the-
    // snap-of-a-rejected-session rule, so a discarded blip never leaves an
    // orphaned screenshot on disk.
    static func discard(sessionId: String) {
        let url = path(for: sessionId)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
        print("[NC snapshot] discarded \(sessionId) (session inadmissible)")
    }
}
