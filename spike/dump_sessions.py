#!/usr/bin/env python3
"""
Phase 3 spike — dumps this project's SQLite store into the SessionBlock-
shaped JSON that FocusStream's dashboard/timeline.js already expects, plus a
folder of snapshot JPEGs it can load by relative path.

Not a native integration — see PHASES.md Phase 3. This is the fastest way
to look at combined app+web data in the *real*, unmodified ribbon renderer
before committing to any native-window/WKWebView work. Rerun any time you
want fresher data; nothing here is live.

Usage:
    python3 spike/dump_sessions.py
    open spike/dashboard/  (or: cd spike/dashboard && python3 -m http.server)

Field mapping notes (see PHASES.md Phase 3 discussion, 2026-08-13):
  - web rows: nearly 1:1 with spec/capture.md's SessionBlock — this is the
    "should just work" side.
  - app rows have no URL/host/favicon. Mapped onto the same URL-shaped
    fields via a synthetic `app://<bundleId>` URL, so timeline.js's
    `hostOf()` (new URL(s.url).hostname) resolves to the bundle id and every
    host-keyed rule (merge/chain/container/atomicity) keeps working
    unmodified. No favicon is supplied for app rows (null favIconUrl) —
    timeline.js already handles that gracefully (no icon drawn); good
    enough for a first look, not a design decision to revisit lightly.
  - SQLite's short column names (keys/clicks/scroll) are renamed to the
    activity vocabulary timeline.js reads (keyboard/click/scroll) here in
    one place, so a naming mismatch shows up as a script diff, not a
    silent zero in the ribbon.
"""
import hashlib
import json
import shutil
import sqlite3
from pathlib import Path

DB_PATH = Path.home() / ".focusstream2" / "capture.sqlite3"
OUT_DIR = Path(__file__).parent / "dashboard"
SNAP_OUT_DIR = OUT_DIR / "snapshots"


def app_url(bundle_id: str, session_id: str) -> str:
    # bundle_id is the natural host key (stable, unique per app); session id
    # disambiguates in case bundle_id is ever empty (defensive, not expected
    # given real data checked 2026-08-13).
    host = bundle_id or f"unknown-{session_id}"
    return f"app://{host}"


def stable_tab_id(key: str) -> int:
    # Found 2026-08-13: Python's built-in hash() is salted per-interpreter-
    # run (PYTHONHASHSEED randomization) — using it here meant the same
    # bundle_id got a DIFFERENT synthetic tabId on every dump run, silently
    # reshuffling which app sessions shared a tree and could containerize
    # (timeline.js's chain/container logic is keyed off tabId-derived tree
    # identity — spec §6). A rerun could make the same real activity
    # containerize or not purely by chance of that run's hash seed, which
    # is exactly what looked like the title fix "causing" containerization
    # in the 2026-08-13 spike session — it didn't; this did. hashlib is
    # unsalted and deterministic across runs, restoring "same app, same
    # synthetic tabId, always" as an actual invariant instead of an
    # accident of one run.
    digest = hashlib.sha256(key.encode()).hexdigest()
    return int(digest[:8], 16) % (2**31)


def map_row(row: sqlite3.Row) -> dict:
    activity = {
        "keyboard": row["keys"] or 0,
        "click": row["clicks"] or 0,
        "scroll": row["scroll"] or 0,
        "copy": row["copy"] or 0,
        "cut": row["cut"] or 0,
        "paste": row["paste"] or 0,
        # download has no native-side capture yet (web-only signal) —
        # omitted rather than zero-filled so it reads as "not captured",
        # matching how a pre-signal SessionBlock would look upstream.
    }

    if row["source"] == "web":
        url = row["url"]
        title = row["window_title"]
        favicon = row["favicon_url"]
        tab_id = row["tab_id"]
        opener_tab_id = row["opener_tab_id"]
        app_name = None
    else:
        url = app_url(row["bundle_id"], row["id"])
        app_name = row["app_name"]
        # Web titles carry an embedded brand suffix ("Widget — Amazon.com")
        # that timeline.js's siteNameOf() mines out by matching against the
        # hostname — the ONLY source of a display name the web side has,
        # since no site ever hands the extension its own name. App capture
        # doesn't have that gap (NSWorkspace gives us the real name
        # directly, see main.swift's FrontmostWatcher.displayName) — the
        # fix belongs here, giving app titles the same shape a web title
        # already has, not in timeline.js's inference logic, which stays
        # untouched and still does real work for the (bundle-id-keyed)
        # host it's given. Bundle id itself never appears in the string
        # siteNameOf sees; the app name is what's embedded, matching the
        # window-title/document-title format Terminal/VS Code already use.
        title = f"{row['window_title']} — {app_name}" if row["window_title"] else app_name
        favicon = None
        # Synthetic but stable per app ACROSS RUNS (see stable_tab_id), so
        # same-app sessions merge/chain the way same-tab web sessions do
        # (spec §6's tree-keying doesn't have a native equivalent yet —
        # flat per-app id is the honest approximation for a first look, not
        # a claimed match).
        tab_id = stable_tab_id(row["bundle_id"] or row["id"])
        opener_tab_id = None

    snap_rel = None
    if row["snapshot_path"]:
        src = Path(row["snapshot_path"])
        if src.exists():
            dest_name = f"{row['id']}.jpg"
            shutil.copy2(src, SNAP_OUT_DIR / dest_name)
            snap_rel = dest_name

    return {
        "id": row["id"],
        "source": row["source"],  # not read by timeline.js today, carried
                                   # for debugging/console inspection only
        "url": url,
        "title": title,
        "favIconUrl": favicon,
        # Display-only (2026-08-13): hostOf(s) in timeline.js stays
        # bundle-id-keyed (spec's host-keying feeds merge/chain/container
        # grouping and must not change), but a bundle id is meaningless to
        # a human in the score table / search results. appName carries the
        # human-readable name (now captured correctly on the Swift side —
        # see main.swift's FrontmostWatcher.displayName — for sessions
        # recorded after that fix; older rows still show whatever app_name
        # was at capture time) for dashboard.js's two display call sites to
        # prefer over hostOf() when present. null for web rows, where
        # hostOf()'s hostname is already the right display text.
        "appName": app_name,
        "tabId": tab_id,
        "openerTabId": opener_tab_id,
        "startTime": row["start_time_ms"],
        "endTime": row["end_time_ms"],
        "endReason": row["end_reason"],
        "activity": activity,
        "heartbeats": row["heartbeats"] or 0,
        "audibleMs": row["audible_ms"] or 0,
        "audibleSinceTs": row["audible_since_ts"],
        "scrollable": None,  # not captured on either side yet; absent per
                              # capture.md's own "absent if no heartbeat"
                              # convention, so scroll scoring degrades the
                              # same way it does for real un-instrumented
                              # sessions rather than reading as false.
        "_snapshotFile": snap_rel,  # consumed by dashboard.js's fetch-shim,
                                     # not by timeline.js directly
    }


def main():
    if not DB_PATH.exists():
        raise SystemExit(f"no database at {DB_PATH} — is the LaunchAgent running?")

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    SNAP_OUT_DIR.mkdir(parents=True, exist_ok=True)
    # Wipe stale snapshots from a previous dump so removed/renamed sessions
    # don't leave orphaned images behind.
    for f in SNAP_OUT_DIR.glob("*.jpg"):
        f.unlink()

    con = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row

    sessions = [map_row(r) for r in con.execute("SELECT * FROM sessions ORDER BY start_time_ms")]
    lock_intervals = [
        {"startTime": r["start_time_ms"], "endTime": r["end_time_ms"]}
        for r in con.execute("SELECT * FROM lock_intervals ORDER BY start_time_ms")
    ]
    con.close()

    (OUT_DIR / "sessions.json").write_text(
        json.dumps({"sessions": sessions, "lockIntervals": lock_intervals}, indent=2)
    )

    by_source = {}
    for s in sessions:
        by_source[s["source"]] = by_source.get(s["source"], 0) + 1
    print(f"wrote {len(sessions)} sessions ({by_source}) to {OUT_DIR / 'sessions.json'}")
    print(f"copied {len(list(SNAP_OUT_DIR.glob('*.jpg')))} snapshots to {SNAP_OUT_DIR}")
    print(f"next: cd {OUT_DIR} && python3 -m http.server, then open http://localhost:8000/")


if __name__ == "__main__":
    main()
