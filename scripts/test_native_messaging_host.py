#!/usr/bin/env python3
"""
Phase 2 test harness for NativeMessagingHost — see PHASES.md, "Native
Messaging host (standalone)" testing step.

Chrome's real background.js doesn't relay messages yet (blocked on
FocusStream's own SPEC.md approval, per that repo's CLAUDE.md), so this
fabricates a wire-compatible message and pipes it into the host exactly as
Chrome's Native Messaging framing would: a 4-byte native-endian (i.e.
little-endian on macOS) length prefix followed by that many bytes of UTF-8
JSON. Spec:
https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging

Usage:
    swift build
    python3 scripts/test_native_messaging_host.py [--malformed] [--no-snapshot] [--multi N]

Exits non-zero if the host doesn't accept the message(s).
"""

import argparse
import base64
import json
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
HOST_BINARY = REPO_ROOT / ".build" / "debug" / "NativeMessagingHost"

# Scratch ".focusstream2"-shaped directory, not the real
# ~/.focusstream2/ — this harness fabricates test data and should never
# mix it into the real capture history. The host reads NC_HOME_OVERRIDE
# (see main.swift) to point its DB/snapshot paths here instead.
SCRATCH_HOME = Path(tempfile.mkdtemp(prefix="nc-bridge-test-"))
DB_PATH = SCRATCH_HOME / "capture.sqlite3"
SNAPSHOT_DIR = SCRATCH_HOME / "snapshots"

# Smallest valid JPEG we can construct without a real image library: a 1x1
# black pixel, base64-encoded, embedded as a data: URL exactly the shape
# FocusStream's snapshot-preview feature already produces.
TINY_JPEG_BASE64 = (
    "/9j/4AAQSKZJRgABAQEAYABgAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkI"
    "CQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAA"
    "AAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="
)


def make_session_block(*, with_snapshot: bool, session_id: str) -> dict:
    now = int(time.time() * 1000)
    block = {
        "id": session_id,
        "url": "https://example.com/test-article",
        "title": "Test Article — Native Messaging Harness",
        "favIconUrl": "https://example.com/favicon.ico",
        "tabId": 42,
        "openerTabId": None,
        "startTime": now - 15000,
        "endTime": now,
        "endReason": "tab_hidden",
        "activity": {"keyboard": 12, "clicks": 3, "scroll": 4, "copy": 1, "cut": 0, "paste": 0},
        "heartbeats": 1,
        "audibleMs": 0,
        "audibleSinceTs": None,
    }
    if with_snapshot:
        block["snapshotDataUrl"] = f"data:image/jpeg;base64,{TINY_JPEG_BASE64}"
    else:
        block["snapshotDataUrl"] = None
    return block


def frame(payload: bytes) -> bytes:
    return struct.pack("<I", len(payload)) + payload


def unframe_all(data: bytes) -> list:
    """Decodes zero or more Native Messaging-framed JSON messages back to
    back, as the host writes acks to stdout — the send-side counterpart of
    the host's own readFramedMessage. Used to check the ack contract
    (see NativeMessagingHost/main.swift), not just exit code + SQLite."""
    messages = []
    offset = 0
    while offset + 4 <= len(data):
        (length,) = struct.unpack_from("<I", data, offset)
        offset += 4
        chunk = data[offset:offset + length]
        offset += length
        try:
            messages.append(json.loads(chunk))
        except json.JSONDecodeError:
            messages.append({"_undecodable_raw": chunk.decode(errors="replace")})
    return messages


def run(argv_message: bytes, *, label: str, expected_acks: int = None) -> int:
    if not HOST_BINARY.exists():
        print(f"error: {HOST_BINARY} not found — run `swift build` first", file=sys.stderr)
        return 1

    print(f"--- {label} ---")
    env = {"NC_HOME_OVERRIDE": str(SCRATCH_HOME)}
    proc = subprocess.run([str(HOST_BINARY)], input=argv_message, capture_output=True, env=env)
    print(proc.stderr.decode(errors="replace"))
    print(f"exit code: {proc.returncode}")

    acks = unframe_all(proc.stdout)
    print(f"acks received: {acks}")
    if expected_acks is not None:
        assert len(acks) == expected_acks, f"expected {expected_acks} ack(s), got {len(acks)}"
        for ack in acks:
            assert "ok" in ack, f"ack missing 'ok' field: {ack}"
        print(f"PASS: got exactly {expected_acks} well-formed ack(s)")
    return proc.returncode


def check_sqlite_row(session_id: str) -> None:
    import sqlite3

    if not DB_PATH.exists():
        print(f"FAIL: {DB_PATH} does not exist")
        sys.exit(1)
    conn = sqlite3.connect(str(DB_PATH))
    row = conn.execute(
        "SELECT source, url, window_title, snapshot_path, start_time_ms, end_time_ms, "
        "end_reason, keys, clicks, scroll, heartbeats FROM sessions WHERE id = ?",
        (session_id,),
    ).fetchone()
    conn.close()
    if row is None:
        print(f"FAIL: no row with id={session_id} in {DB_PATH}")
        sys.exit(1)
    cols = ["source", "url", "window_title", "snapshot_path", "start_time_ms",
            "end_time_ms", "end_reason", "keys", "clicks", "scroll", "heartbeats"]
    print("row found:")
    for col, val in zip(cols, row):
        print(f"  {col:15} = {val}")
    assert row[0] == "web", f"expected source='web', got {row[0]!r}"
    snapshot_path = row[3]
    if snapshot_path is not None:
        p = Path(snapshot_path)
        assert p.exists(), f"snapshot_path {p} does not point at a real file"
        assert p.parent == SNAPSHOT_DIR, f"snapshot written outside {SNAPSHOT_DIR}: {p}"
        print(f"  snapshot file size = {p.stat().st_size} bytes, confirmed on disk")
    print("PASS: row shape and snapshot (if any) check out")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--malformed", action="store_true",
                         help="send a truncated frame instead of a valid message")
    parser.add_argument("--no-snapshot", action="store_true",
                         help="omit the screenshot data: URL from the message")
    parser.add_argument("--multi", type=int, default=None, metavar="N",
                         help="send N messages over one connection (exercises the read loop, "
                              "not just single-message-then-EOF)")
    args = parser.parse_args()

    if args.multi:
        ids = [str(uuid.uuid4()) for _ in range(args.multi)]
        message = b"".join(
            frame(json.dumps(make_session_block(with_snapshot=(i % 2 == 0), session_id=sid)).encode("utf-8"))
            for i, sid in enumerate(ids)
        )
        code = run(message, label=f"{args.multi} messages over one connection", expected_acks=args.multi)
        if code != 0:
            print("FAIL: host exited non-zero on well-formed multi-message input")
            sys.exit(1)
        for sid in ids:
            check_sqlite_row(sid)
        print(f"PASS: all {args.multi} messages landed as separate rows over one connection")
        return

    if args.malformed:
        # A length prefix promising more bytes than we actually send —
        # exercises the host's truncatedBody path without a real dropped
        # connection. No ack expected: the frame itself never completes,
        # so the host never gets far enough to send one.
        payload = json.dumps(make_session_block(with_snapshot=False, session_id=str(uuid.uuid4()))).encode()
        bogus_length = struct.pack("<I", len(payload) + 500)
        message = bogus_length + payload
        code = run(message, label="malformed message (truncated body)", expected_acks=0)
        if code == 0:
            print("FAIL: host exited 0 on a truncated message — expected non-zero")
            sys.exit(1)
        print("PASS: host rejected the truncated message without crashing hard")
        return

    session_id = str(uuid.uuid4())
    block = make_session_block(with_snapshot=not args.no_snapshot, session_id=session_id)
    message = frame(json.dumps(block).encode("utf-8"))

    code = run(message, label=f"well-formed message (snapshot={not args.no_snapshot})", expected_acks=1)
    if code != 0:
        print("FAIL: host exited non-zero on a well-formed message")
        sys.exit(1)

    check_sqlite_row(session_id)


if __name__ == "__main__":
    print(f"(using scratch home: {SCRATCH_HOME} — never touches your real ~/.focusstream2/)")
    try:
        main()
    finally:
        shutil.rmtree(SCRATCH_HOME, ignore_errors=True)
