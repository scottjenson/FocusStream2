// Phase 2 — Native Messaging host.
//
// Chrome's Native Messaging protocol: each message on stdin/stdout is a
// UTF-8 JSON blob prefixed by its length as a 4-byte, native-endian
// (little-endian on macOS) uint32 — see
// https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging.
// Chrome launches one process per connection and pipes exactly that
// framing; this host is deliberately tested here against a hand-built
// harness that reproduces the same framing, since background.js doesn't
// relay real messages yet (PHASES.md Phase 2 — FocusStream's own
// SPEC.md-approval-first rule blocks that side).
//
// One message in, one row out: reads exactly one framed message from
// stdin, writes it to SQLite (source="web"), and exits — matching Chrome's
// own per-connection process lifecycle rather than trying to hold a
// long-running loop open against a channel Chrome itself may close at any
// point.

import Foundation

enum HostError: Error, CustomStringConvertible {
    case eof
    case truncatedLength
    case truncatedBody(expected: Int, got: Int)
    case invalidUTF8
    case decodeFailed(String)

    var description: String {
        switch self {
        case .eof: return "stdin closed before a message arrived"
        case .truncatedLength: return "stdin closed mid length-prefix"
        case .truncatedBody(let expected, let got):
            return "stdin closed mid message body (expected \(expected) bytes, got \(got))"
        case .invalidUTF8: return "message body was not valid UTF-8"
        case .decodeFailed(let msg): return "JSON decode failed: \(msg)"
        }
    }
}

// Reads exactly one Native Messaging-framed message from the given file
// handle. Returns the raw JSON bytes (frame contents), not yet decoded.
func readFramedMessage(from handle: FileHandle) throws -> Data {
    let lengthData = handle.readData(ofLength: 4)
    if lengthData.isEmpty { throw HostError.eof }
    guard lengthData.count == 4 else { throw HostError.truncatedLength }

    let length = lengthData.withUnsafeBytes { $0.load(as: UInt32.self) }
    // Native-endian per spec — macOS is little-endian, matches UInt32's
    // in-memory layout directly, no byte-swap needed.
    let expected = Int(length)

    var body = Data()
    while body.count < expected {
        let chunk = handle.readData(ofLength: expected - body.count)
        if chunk.isEmpty { throw HostError.truncatedBody(expected: expected, got: body.count) }
        body.append(chunk)
    }
    return body
}

func log(_ message: String) {
    // Native Messaging reserves stdout for framed protocol traffic only —
    // logging must go to stderr (mirrors PHASES.md's `[NC ...]` prefix
    // convention, see CLAUDE.md "Logging convention").
    FileHandle.standardError.write("[NC bridge] \(message)\n".data(using: .utf8)!)
}

// Same directory convention as Snapshot.swift's SnapshotCapture.directory —
// deliberately not shared code (see Package.swift comment): this process
// has no business importing AppKit/ScreenCaptureKit to get one constant.
// Both paths are overridable via env vars so the test harness
// (scripts/test_native_messaging_host.py) can point at a scratch directory
// instead of the real capture store — Chrome itself never sets these, so
// production launches always fall through to the real ~/.focusstream2/
// paths, matching the rest of the app's convention (main.swift).
let focusstreamHome = ProcessInfo.processInfo.environment["NC_HOME_OVERRIDE"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".focusstream2")

let snapshotDirectory: URL = {
    let dir = focusstreamHome.appendingPathComponent("snapshots")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()

let dbPath = focusstreamHome.appendingPathComponent("capture.sqlite3")

// Decodes the data: URL FocusStream sends and writes it to the same
// <sessionId>.jpg path convention Snapshot.swift uses for app-sourced
// captures — the 2026-08-12 "converge on one shape" decision (DECISIONS.md,
// "Screenshot bridging"). Soft-fail: a missing/malformed image must not
// block the session row itself from landing, same contract as the native
// capture side.
func decodeAndWriteSnapshot(dataUrl: String, sessionId: String) -> String? {
    let prefix = "base64,"
    guard let commaRange = dataUrl.range(of: prefix) else {
        log("skip snapshot for \(sessionId): not a base64 data: URL")
        return nil
    }
    let base64 = String(dataUrl[commaRange.upperBound...])
    guard let imageData = Data(base64Encoded: base64) else {
        log("skip snapshot for \(sessionId): base64 decode failed")
        return nil
    }
    let destination = snapshotDirectory.appendingPathComponent("\(sessionId).jpg")
    do {
        try imageData.write(to: destination)
        return destination.path
    } catch {
        log("skip snapshot for \(sessionId): write failed: \(error)")
        return nil
    }
}

let handle = FileHandle.standardInput

log("host starting, pid=\(ProcessInfo.processInfo.processIdentifier)")

do {
    let body = try readFramedMessage(from: handle)
    log("received message, \(body.count) bytes")

    let session: WebSessionBlock
    do {
        session = try JSONDecoder().decode(WebSessionBlock.self, from: body)
    } catch {
        throw HostError.decodeFailed("\(error)")
    }
    log("decoded session id=\(session.id) url=\(session.url) endReason=\(session.endReason)")

    var snapshotPath: String? = nil
    if let dataUrl = session.snapshotDataUrl {
        snapshotPath = decodeAndWriteSnapshot(dataUrl: dataUrl, sessionId: session.id)
    }

    let storage = Storage(path: dbPath.path)
    try storage.open()
    storage.insertWebSession(session, snapshotPath: snapshotPath)
    storage.close()

    log("inserted session id=\(session.id) snapshot=\(snapshotPath ?? "(none)")")
    exit(0)
} catch {
    log("fatal: \(error)")
    exit(1)
}
