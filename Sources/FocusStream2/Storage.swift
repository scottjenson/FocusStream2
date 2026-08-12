// Phase 1 — SQLite storage layer.
//
// Schema deliberately reserves web-source columns (see DECISIONS.md,
// "Wide-table schema for Phase 2 compatibility") even though this project
// only ever writes source="app" rows until Phase 2's Native Messaging
// bridge exists. One table, nullable-by-source, so Phase 2 becomes "start
// writing rows" rather than a migration.

import Foundation
import SQLite3

// Bound to SQLITE_TRANSIENT so SQLite copies string/blob data immediately
// rather than assuming the pointer outlives the call.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Storage {
    private var db: OpaquePointer?
    private let path: String

    init(path: String) {
        self.path = path
    }

    func open() throws {
        if sqlite3_open(path, &db) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(db))
            throw StorageError.openFailed(msg)
        }
        print("[NC storage] opened db at \(path)")
        try exec("PRAGMA journal_mode=WAL;")
        try createSchema()
    }

    func close() {
        sqlite3_close(db)
        db = nil
    }

    private func createSchema() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS sessions (
            id                TEXT PRIMARY KEY,
            source            TEXT NOT NULL,

            app_name          TEXT,
            bundle_id         TEXT,
            window_title      TEXT,
            document_path     TEXT,
            snapshot_path     TEXT,

            url               TEXT,
            favicon_url       TEXT,
            tab_id            INTEGER,
            opener_tab_id     INTEGER,
            audible_ms        INTEGER,
            audible_since_ts  INTEGER,
            page_text         TEXT,

            start_time_ms     INTEGER NOT NULL,
            end_time_ms       INTEGER NOT NULL,
            end_reason        TEXT NOT NULL,

            keys              INTEGER NOT NULL DEFAULT 0,
            clicks            INTEGER NOT NULL DEFAULT 0,
            scroll            INTEGER NOT NULL DEFAULT 0,
            copy              INTEGER NOT NULL DEFAULT 0,
            cut               INTEGER NOT NULL DEFAULT 0,
            paste             INTEGER NOT NULL DEFAULT 0,
            heartbeats        INTEGER NOT NULL DEFAULT 0
        );
        """)
        try exec("CREATE INDEX IF NOT EXISTS idx_sessions_start ON sessions(start_time_ms);")
        try exec("CREATE INDEX IF NOT EXISTS idx_sessions_source ON sessions(source);")

        try exec("""
        CREATE TABLE IF NOT EXISTS lock_intervals (
            id              TEXT PRIMARY KEY,
            start_time_ms   INTEGER NOT NULL,
            end_time_ms     INTEGER NOT NULL
        );
        """)
    }

    private func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errMsg)
            throw StorageError.execFailed(sql: sql, message: msg)
        }
    }

    // MARK: - Session insert

    func insert(_ session: AppSession) {
        let sql = """
        INSERT INTO sessions (
            id, source, app_name, bundle_id, window_title, document_path, snapshot_path,
            start_time_ms, end_time_ms, end_reason,
            keys, clicks, scroll, copy, cut, paste, heartbeats
        ) VALUES (?, 'app', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            print("[NC storage] prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return
        }
        defer { sqlite3_finalize(stmt) }

        // Safe to check the filesystem here: closeCurrentSession awaits
        // session.snapshotTask before calling insert, so any capture this
        // session triggered has already succeeded, failed, or been ruled
        // out — never still in flight (DECISIONS.md, "Per-app screenshot
        // capture").
        let snapshotURL = SnapshotCapture.path(for: session.id)
        let snapshotPath = FileManager.default.fileExists(atPath: snapshotURL.path) ? snapshotURL.path : nil

        sqlite3_bind_text(stmt, 1, session.id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, session.appName, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, session.bundleId, -1, SQLITE_TRANSIENT)
        bindOptionalText(stmt, 4, session.windowTitle)
        bindOptionalText(stmt, 5, session.documentPath)
        bindOptionalText(stmt, 6, snapshotPath)
        sqlite3_bind_int64(stmt, 7, session.startTimeMs)
        sqlite3_bind_int64(stmt, 8, session.endTimeMs)
        sqlite3_bind_text(stmt, 9, session.endReason.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 10, Int64(session.activity.keys))
        sqlite3_bind_int64(stmt, 11, Int64(session.activity.clicks))
        sqlite3_bind_int64(stmt, 12, Int64(session.activity.scroll))
        sqlite3_bind_int64(stmt, 13, Int64(session.activity.copy))
        sqlite3_bind_int64(stmt, 14, Int64(session.activity.cut))
        sqlite3_bind_int64(stmt, 15, Int64(session.activity.paste))
        sqlite3_bind_int64(stmt, 16, Int64(session.heartbeats))

        if sqlite3_step(stmt) != SQLITE_DONE {
            print("[NC storage] insert failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    func insertLockInterval(id: String, startMs: Int64, endMs: Int64) {
        let sql = "INSERT INTO lock_intervals (id, start_time_ms, end_time_ms) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            print("[NC storage] prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, startMs)
        sqlite3_bind_int64(stmt, 3, endMs)

        if sqlite3_step(stmt) != SQLITE_DONE {
            print("[NC storage] lock interval insert failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value = value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }
}

enum StorageError: Error {
    case openFailed(String)
    case execFailed(sql: String, message: String)
}
