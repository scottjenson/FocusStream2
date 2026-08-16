// Phase 5 — live SQLite → dashboard JSON, the Swift successor to the
// deleted spike/dump_sessions.py. Same field mapping (see that script's
// history in git for the original field-by-field notes), ported to Swift
// so OverlayPanel's WKURLSchemeHandler can answer `nc://sessions` with a
// fresh query every time the panel opens — no file ever written, so
// there's no "did I remember to rerun the dump" staleness question.
//
// document_path IS included here (dump_sessions.py never carried it into
// its JSON at all — the literal cause of "click to reopen does nothing
// for app rows" noted in PHASES.md Phase 3/5a). Wiring dashboard.js /
// timeline.js to actually USE it for reopen is separate work (5c, native
// reopen bridge) — this just stops silently dropping the column.

import Foundation
import SQLite3
import CryptoKit

enum DashboardQuery {
    // Same deterministic-hash approach dump_sessions.py used (and the same
    // reasoning): Swift's String.hashValue is randomized per process
    // launch (like Python's un-seeded hash()), so it would reshuffle which
    // sessions "look like the same tab" on every relaunch if used here.
    // SHA256-based and unsalted keeps "same bundle id -> same synthetic
    // tabId" a real invariant across restarts, not an accident of a given
    // run. NOTE: this is still the flat per-app tab-tree stand-in flagged
    // as STRUCTURAL/unresolved in PHASES.md Phase 5 (5d) — chaining every
    // session of one app into one fake tree, not a real fix.
    private static func stableTabId(_ key: String) -> Int64 {
        let digest = SHA256.hash(data: Data(key.utf8))
        let bytes = Array(digest.prefix(4))
        let value = bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return Int64(value % 0x7FFFFFFF)
    }

    private static func appURL(bundleId: String?, sessionId: String) -> String {
        let host = (bundleId?.isEmpty == false ? bundleId! : nil) ?? "unknown-\(sessionId)"
        return "app://\(host)"
    }

    // Builds the same {sessions, lockIntervals} JSON shape
    // Sources/Dashboard/dashboard.js already expects (unchanged from the
    // old sessions.json), as a UTF-8 Data ready to hand back as an HTTP
    // response body.
    static func sessionsJSON(storage: Storage) -> Data {
        let sessions = storage.withConnection { db -> [[String: Any]] in
            queryRows(db, sql: "SELECT * FROM sessions ORDER BY start_time_ms;", map: mapSessionRow)
        }
        let lockIntervals = storage.withConnection { db -> [[String: Any]] in
            queryRows(db, sql: "SELECT * FROM lock_intervals ORDER BY start_time_ms;", map: mapLockRow)
        }

        let payload: [String: Any] = ["sessions": sessions, "lockIntervals": lockIntervals]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
    }

    // Snapshot JPEGs are read straight from ~/.focusstream2/snapshots/ by
    // id — no copy, no second directory (see PHASES.md Phase 5 fork notes:
    // the old spike/dashboard/snapshots/ was always just a subset copy of
    // this same real directory, never an independent store).
    static func snapshotData(sessionId: String, snapshotDir: URL) -> Data? {
        // Guard against path traversal via a crafted nc://snapshot/<id>
        // request — id must look like the UUIDs this project actually
        // generates, never a path component.
        guard sessionId.allSatisfy({ $0.isHexDigit || $0 == "-" }), !sessionId.isEmpty else {
            return nil
        }
        let path = snapshotDir.appendingPathComponent("\(sessionId).jpg")
        return try? Data(contentsOf: path)
    }

    // MARK: - Row mapping

    private static func mapSessionRow(_ stmt: OpaquePointer?) -> [String: Any] {
        let source = columnText(stmt, "source") ?? "app"
        let id = columnText(stmt, "id") ?? ""

        let activity: [String: Any] = [
            "keyboard": columnInt(stmt, "keys"),
            "click": columnInt(stmt, "clicks"),
            "scroll": columnInt(stmt, "scroll"),
            "copy": columnInt(stmt, "copy"),
            "cut": columnInt(stmt, "cut"),
            "paste": columnInt(stmt, "paste"),
        ]

        var url: String
        var title: String?
        var favIconUrl: String?
        var tabId: Int64?
        var openerTabId: Int64?
        var appName: String?

        if source == "web" {
            url = columnText(stmt, "url") ?? ""
            title = columnText(stmt, "window_title")
            favIconUrl = columnText(stmt, "favicon_url")
            tabId = columnOptionalInt64(stmt, "tab_id")
            openerTabId = columnOptionalInt64(stmt, "opener_tab_id")
            appName = nil
        } else {
            let bundleId = columnText(stmt, "bundle_id")
            url = appURL(bundleId: bundleId, sessionId: id)
            appName = columnText(stmt, "app_name")
            let windowTitle = columnText(stmt, "window_title")
            // Same brand-embedding as dump_sessions.py: gives app titles
            // the "Title — AppName" shape siteNameOf() already mines out
            // of web titles, rather than teaching that inference logic a
            // second, app-specific path.
            if let windowTitle, !windowTitle.isEmpty {
                title = "\(windowTitle) — \(appName ?? "")"
            } else {
                title = appName
            }
            favIconUrl = nil
            tabId = stableTabId(bundleId?.isEmpty == false ? bundleId! : id)
            openerTabId = nil
        }

        var row: [String: Any] = [
            "id": id,
            "source": source,
            "url": url,
            "title": title as Any,
            "favIconUrl": favIconUrl as Any,
            "appName": appName as Any,
            "tabId": tabId as Any,
            "openerTabId": openerTabId as Any,
            "startTime": columnInt64(stmt, "start_time_ms"),
            "endTime": columnInt64(stmt, "end_time_ms"),
            "endReason": columnText(stmt, "end_reason") ?? "",
            "activity": activity,
            "heartbeats": columnInt(stmt, "heartbeats"),
            "audibleMs": columnInt64(stmt, "audible_ms"),
            "audibleSinceTs": columnOptionalInt64(stmt, "audible_since_ts") as Any,
            "scrollable": NSNull(),
        ]
        // document_path: carried through so click-to-reopen has something
        // to act on once 5c builds the reopen bridge — deliberately not
        // yet consumed anywhere in dashboard.js/timeline.js (that's 5c's
        // job), just no longer silently dropped at the data layer.
        row["documentPath"] = columnText(stmt, "document_path") as Any
        if let snapshotPath = columnText(stmt, "snapshot_path"), !snapshotPath.isEmpty {
            // dashboard.js's resolveSnap() fetches nc://snapshot/<id> — see
            // OverlayPanel's scheme handler — so the id alone is enough;
            // the on-disk path under snapshot_path is Swift-side detail.
            row["_hasSnapshot"] = true
        }
        return row
    }

    private static func mapLockRow(_ stmt: OpaquePointer?) -> [String: Any] {
        [
            "startTime": columnInt64(stmt, "start_time_ms"),
            "endTime": columnInt64(stmt, "end_time_ms"),
        ]
    }

    // MARK: - Generic query + column helpers

    private static func queryRows(
        _ db: OpaquePointer?,
        sql: String,
        map: (OpaquePointer?) -> [String: Any]
    ) -> [[String: Any]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            FileHandle.standardError.write(
                "[NC dashboard-query] prepare failed: \(String(cString: sqlite3_errmsg(db)))\n".data(using: .utf8)!
            )
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(map(stmt))
        }
        return rows
    }

    private static func columnIndex(_ stmt: OpaquePointer?, _ name: String) -> Int32? {
        let count = sqlite3_column_count(stmt)
        for i in 0..<count {
            if let cName = sqlite3_column_name(stmt, i), String(cString: cName) == name {
                return i
            }
        }
        return nil
    }

    private static func columnText(_ stmt: OpaquePointer?, _ name: String) -> String? {
        guard let idx = columnIndex(stmt, name), sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr)
    }

    private static func columnInt(_ stmt: OpaquePointer?, _ name: String) -> Int {
        guard let idx = columnIndex(stmt, name) else { return 0 }
        return Int(sqlite3_column_int64(stmt, idx))
    }

    private static func columnInt64(_ stmt: OpaquePointer?, _ name: String) -> Int64 {
        guard let idx = columnIndex(stmt, name) else { return 0 }
        return sqlite3_column_int64(stmt, idx)
    }

    private static func columnOptionalInt64(_ stmt: OpaquePointer?, _ name: String) -> Int64? {
        guard let idx = columnIndex(stmt, name), sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, idx)
    }
}
