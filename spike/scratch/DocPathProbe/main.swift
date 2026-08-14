// Standalone diagnostic probe — NOT wired into main.swift capture, NOT
// production code. Tests the other-LLM-proposed file-path-resolution
// signals against REAL currently-running apps, printing raw results so we
// can look at actual data before deciding whether any of it is worth
// building into the real capture pipeline. See
// spike/scratch/document-path-question.md for the original question and
// spike/dashboard's PHASES.md Phase 3 discussion (2026-08-13) for context.
//
// Run: swift spike/scratch/DocPathProbe/main.swift
// (or build as its own executable if iterating — kept as a single file
// for now since it's throwaway diagnostic tooling, not a shipped target.)

import AppKit
import ApplicationServices
import Darwin
import Foundation

// MARK: - Signal 1: AXDocument (existing baseline, for comparison)

func axDocument(pid: pid_t) -> String? {
    let appElement = AXUIElementCreateApplication(pid)
    var windowRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
          let window = windowRef else { return nil }
    var docRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXDocumentAttribute as CFString, &docRef) == .success,
          let doc = docRef as? String, !doc.isEmpty else { return nil }
    return doc
}

func axTitle(pid: pid_t) -> String? {
    let appElement = AXUIElementCreateApplication(pid)
    var windowRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
          let window = windowRef else { return nil }
    var titleRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &titleRef) == .success,
          let title = titleRef as? String else { return nil }
    return title
}

// MARK: - Signal 2: open file descriptors (libproc)

// Returns every regular-file path the process currently holds open —
// candidate signal for "the file it's actively reading/writing." Tested
// live against Preview 2026-08-13: returned Metal shader caches, NOT the
// displayed image — Preview doesn't keep the shown file open via a raw fd
// the whole time it's on screen. Kept in the probe to see if it behaves
// differently for other apps (e.g. an editor with unsaved changes might
// hold its file open for writing).
func openFilePaths(pid: pid_t) -> [String] {
    let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard bufferSize > 0 else { return [] }
    let count = Int(bufferSize) / MemoryLayout<proc_fdinfo>.stride
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
    let actual = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bufferSize)
    guard actual > 0 else { return [] }

    var paths: [String] = []
    for fd in fds.prefix(Int(actual) / MemoryLayout<proc_fdinfo>.stride) {
        guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { continue }
        var info = vnode_fdinfowithpath()
        let sz = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
        guard sz > 0 else { continue }
        let path = withUnsafePointer(to: &info.pvip.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        // Filter out framework/system noise so real candidates are legible
        // at a glance — a real integration would need a smarter filter
        // than this (excluding /System, /usr, app bundle's own Resources).
        if !path.isEmpty, !path.hasPrefix("/System"), !path.hasPrefix("/usr"),
           !path.contains(".metallib"), !path.contains("/com.apple.metal/") {
            paths.append(path)
        }
    }
    return paths
}

// MARK: - Signal 3: Spotlight by filename (NSMetadataQuery, synchronous
// polling version for probe simplicity — a real version would be async).

func spotlightCandidates(filename: String, timeoutSeconds: Double = 2.0) -> [String] {
    guard !filename.isEmpty else { return [] }
    let query = NSMetadataQuery()
    query.predicate = NSPredicate(format: "kMDItemFSName == %@", filename)
    query.searchScopes = [NSMetadataQueryLocalComputerScope]

    var results: [String] = []
    let sem = DispatchSemaphore(value: 0)
    var observer: NSObjectProtocol?
    observer = NotificationCenter.default.addObserver(
        forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main
    ) { _ in
        for item in query.results as? [NSMetadataItem] ?? [] {
            if let path = item.value(forAttribute: NSMetadataItemPathKey) as? String {
                results.append(path)
            }
        }
        query.stop()
        sem.signal()
    }
    defer { if let observer { NotificationCenter.default.removeObserver(observer) } }

    DispatchQueue.main.async { query.start() }
    _ = sem.wait(timeout: .now() + timeoutSeconds)
    return Array(results.prefix(20))
}

// MARK: - Signal 4: per-app "recent documents" — realistic availability
// check. LSSharedFileList's backing store
// (~/Library/Application Support/com.apple.sharedfilelist) is TCC-gated —
// confirmed 2026-08-13, plain `ls` returned "Operation not permitted"
// without Full Disk Access. Checking here whether it's readable from THIS
// process without extra entitlement, since that determines whether this
// signal is viable at all without asking for a fourth sensitive
// permission beyond Accessibility/Input Monitoring/Screen Recording.

func canReadSharedFileList() -> Bool {
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.sharedfilelist")
    return (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) != nil
}

// MARK: - Title parsing (rough, matches the other-LLM proposal's Step 1)

func extractFilenameGuess(fromTitle title: String) -> String {
    // Strip common app-added suffixes ("file.txt — AppName",
    // "file.txt - AppName") and take the first segment as the filename
    // guess. Deliberately crude — this is what Step 1 of the proposal
    // does, kept simple to see how often it's even the right shape.
    let seps = CharacterSet(charactersIn: "—–-|")
    let firstSeg = title.components(separatedBy: seps).first ?? title
    return firstSeg.trimmingCharacters(in: .whitespaces)
}

// MARK: - Runner

print("=== Doc-path resolution probe (spike/scratch, throwaway) ===")
print("LSSharedFileList readable without extra permission:", canReadSharedFileList())
print()

let workspace = NSWorkspace.shared
let targets = workspace.runningApplications.filter { $0.activationPolicy == .regular }

for app in targets {
    guard let name = app.localizedName, let bundleId = app.bundleIdentifier else { continue }
    let pid = app.processIdentifier
    print("=== \(name) (\(bundleId)) pid=\(pid) ===")

    let doc = axDocument(pid: pid)
    print("  AXDocument:        ", doc ?? "(none)")

    let title = axTitle(pid: pid) ?? "(no title)"
    print("  window title:      ", title)

    let guess = extractFilenameGuess(fromTitle: title)
    print("  filename guess:    ", guess)

    let fds = openFilePaths(pid: pid)
    print("  open file fds (non-system):", fds.isEmpty ? "(none)" : "")
    for p in fds.prefix(10) { print("    -", p) }

    // Only run Spotlight if the guess looks like a real filename (has an
    // extension) — otherwise every app-name-only title floods the query.
    if guess.contains("."), doc == nil {
        let candidates = spotlightCandidates(filename: guess)
        print("  spotlight candidates for '\(guess)':", candidates.isEmpty ? "(none)" : "")
        for c in candidates.prefix(5) { print("    -", c) }
    }

    print()
}
