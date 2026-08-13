// Phase 2 — Native Messaging host.
//
// Chrome's Native Messaging protocol: each message on stdin/stdout is a
// UTF-8 JSON blob prefixed by its length as a 4-byte, native-endian
// (little-endian on macOS) uint32 — see
// https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging.
//
// Chrome launches ONE process per chrome.runtime.connectNative() port and
// keeps it alive for the life of that connection — background.js opens a
// fresh port per session relay (see that repo's decisions/capture_design.md)
// and disconnects once it hears back, not one process per session. So this
// loops, reading framed messages until stdin closes (Chrome tore down the
// port — worker suspend/reload/shutdown, or background.js disconnecting
// after its ack), rather than the one-shot exit an earlier draft used
// before background.js's actual relay shape was written.
//
// Bidirectional: after handling each inbound message, this writes a small
// framed JSON ack back on stdout ({"ok": true, "id": ...} or {"ok": false,
// "error": ...}). background.js's postMessage() has no delivery callback
// of its own — Chrome's API doesn't offer one — so this ack, not a guessed
// timeout, is what tells background.js it's safe to disconnect.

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

// Writes one Native Messaging-framed message to stdout — the send-side
// counterpart to readFramedMessage, used to ack each processed message
// back to background.js (see main.swift's ack comment, and DECISIONS.md
// "Native Messaging debug bridge" in the FocusStream repo: postMessage()
// on the JS side has no delivery callback, so a real ack over this
// existing channel replaces what would otherwise be a guessed timeout).
func writeFramedMessage(_ payload: Data, to handle: FileHandle) {
    var length = UInt32(payload.count)
    let lengthData = Data(bytes: &length, count: 4)
    handle.write(lengthData)
    handle.write(payload)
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

// Chrome launches Native Messaging hosts itself and gives no visibility
// into their stderr in the normal case (no console, no log viewer) — so
// stderr alone is nearly useless for debugging a real Chrome-launched
// run, only for direct-invocation testing (scripts/test_native_messaging_host.py,
// manual `printf '' | NativeMessagingHost`). A dedicated log file is the
// only way to see what happened when Chrome is the one starting this
// process. One file, appended across runs — Chrome starts a fresh process
// per port, so this gives a real history, not just the last connection.
let logFileURL = focusstreamHome
    .appendingPathComponent("logs", isDirectory: true)
    .appendingPathComponent("nativemessaging.log")

let logFileHandle: FileHandle? = {
    let dir = logFileURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: logFileURL.path) {
        FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
    }
    let handle = try? FileHandle(forWritingTo: logFileURL)
    handle?.seekToEndOfFile()
    return handle
}()

func log(_ message: String) {
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[NC bridge] \(timestamp) \(message)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let data = line.data(using: .utf8) {
        logFileHandle?.write(data)
    }
}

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

// Opened once and kept for the process lifetime — Chrome may relay many
// sessions over one connection, and re-opening SQLite per message would be
// wasted work on what's meant to be a lightweight relay step.
let storage = Storage(path: dbPath.path)
do {
    try storage.open()
} catch {
    log("fatal: could not open storage: \(error)")
    exit(1)
}

var messageCount = 0
loop: while true {
    let body: Data
    do {
        body = try readFramedMessage(from: handle)
    } catch HostError.eof {
        // Not an error — Chrome closed the port (worker suspended/reloaded,
        // extension disabled, browser quit). Exit clean.
        log("stdin closed (\(messageCount) message(s) handled this run), exiting")
        break loop
    } catch {
        log("fatal: \(error)")
        storage.close()
        exit(1)
    }

    messageCount += 1
    log("received message #\(messageCount), \(body.count) bytes")

    let session: WebSessionBlock
    do {
        session = try JSONDecoder().decode(WebSessionBlock.self, from: body)
    } catch {
        // A single malformed message shouldn't kill the whole connection —
        // log and keep reading, same soft-fail contract as snapshot
        // decoding below. Still ack (ok:false) so background.js's
        // onMessage-driven disconnect isn't left waiting on a message that
        // will never otherwise get a reply.
        log("skip message #\(messageCount): decode failed: \(error)")
        let ackPayload: [String: Any] = ["ok": false, "error": "\(error)"]
        if let ackData = try? JSONSerialization.data(withJSONObject: ackPayload) {
            writeFramedMessage(ackData, to: FileHandle.standardOutput)
        }
        continue loop
    }
    log("decoded session id=\(session.id) url=\(session.url) endReason=\(session.endReason)")

    var snapshotPath: String? = nil
    if let dataUrl = session.snapshotDataUrl {
        snapshotPath = decodeAndWriteSnapshot(dataUrl: dataUrl, sessionId: session.id)
    }

    storage.insertWebSession(session, snapshotPath: snapshotPath)
    log("inserted session id=\(session.id) snapshot=\(snapshotPath ?? "(none)")")

    // Ack back to background.js over the same stdio channel — the
    // completion signal that replaces a guessed setTimeout on the JS side.
    // Real content (id, not just ok:true) so a future ack-mismatch bug is
    // debuggable rather than a bare boolean.
    let ackPayload: [String: Any] = ["ok": true, "id": session.id]
    if let ackData = try? JSONSerialization.data(withJSONObject: ackPayload) {
        writeFramedMessage(ackData, to: FileHandle.standardOutput)
    } else {
        log("warning: failed to encode ack for session \(session.id)")
    }
}

storage.close()
exit(0)
