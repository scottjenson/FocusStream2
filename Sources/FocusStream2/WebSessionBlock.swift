// Phase 2 — wire shape received from FocusStream's background.js over
// Native Messaging. Field names/types mirror the SessionBlock interface in
// FocusStream's spec/capture.md exactly (this is the "relay, don't
// reshape" contract the bridge is meant to hold) — see PHASES.md Phase 2.
//
// `snapshotDataUrl` is the one addition beyond capture.md's SessionBlock:
// the `data:image/jpeg;base64,...` string carrying the session's
// screenshot, per the 2026-08-12 decision to converge web- and app-sourced
// screenshots on one `snapshot_path` file convention (DECISIONS.md,
// "Screenshot bridging"). The host decodes and discards this string —
// nothing downstream of insertWebSession ever sees base64/data: text.

import Foundation

struct WebSessionBlock: Decodable {
    let id: String
    let url: String
    let title: String?
    let favIconUrl: String?
    let tabId: Int64
    let openerTabId: Int64?
    let startTime: Int64
    let endTime: Int64
    let endReason: String
    let activity: [String: Int]
    let heartbeats: Int
    let audibleMs: Int64
    let audibleSinceTs: Int64?
    let snapshotDataUrl: String?
}
