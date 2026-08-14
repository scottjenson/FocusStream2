#!/usr/bin/env python3
"""
Standalone diagnostic probe — NOT wired into capture, throwaway spike tool.

Tests "Approach B" from the click-to-reopen investigation (2026-08-13/14):
given a document's window title (what capture would see via AXTitle), can
Spotlight's kMDItemLastUsedDate recency signal resolve the real file path —
specifically for DOCUMENT-BASED apps (Acorn, TextEdit, Preview, Word,
Excel, etc.), the refocused, more representative population Scott asked
for after yesterday's Finder/utility-heavy sample was ruled non-
representative.

No pyobjc dependency (not installed in this environment) — this script
does NOT read AX title/document itself. Scott provides the window title
by hand (what he sees in the title bar) plus the true filename he knows he
just opened; that's exactly the two pieces of info the real Swift capture
already has (AXTitle) or could have (ground truth for comparison). This
isolates the one genuinely new thing being tested: does mdfind's recency
signal find the right file from a title-derived fragment.

Usage:
    Open a document in some app, then run:
      python3 doc_title_resolve.py --title "mastodon_logo" --true mastodon_logo.png

    --title is what the app's window title bar shows (may lack extension).
    --true is optional ground truth (the real filename) for comparison —
    omit it if you just want to see what the title alone finds.
"""

import argparse
import subprocess
import sys
import time
from datetime import datetime, timedelta

RECENCY_WINDOWS_SEC = [3, 10, 30, 120]


def mdfind_recent(name_fragment, seconds):
    """Run mdfind for files whose name begins with name_fragment and whose
    kMDItemLastUsedDate is within the last `seconds` seconds."""
    if not name_fragment:
        return []
    cutoff = (datetime.now() - timedelta(seconds=seconds)).strftime("%Y-%m-%d %H:%M:%S")
    query = (
        f'kMDItemFSName == "{name_fragment}*"cd && '
        f'kMDItemLastUsedDate >= $time.iso("{cutoff.replace(" ", "T")}")'
    )
    try:
        out = subprocess.run(
            ["mdfind", query], capture_output=True, text=True, timeout=5
        )
        if out.returncode != 0:
            return [f"(mdfind exited {out.returncode}: {out.stderr.strip()})"]
        lines = [l for l in out.stdout.splitlines() if l.strip()]
        return lines[:10]
    except Exception as e:
        return [f"(mdfind error: {e})"]


def strip_app_suffix(title):
    """Rough filename guess from a window title: drop common app-added
    suffixes like ' — AppName' or ' - AppName'."""
    for sep in (" — ", " – ", " - ", "|"):
        if sep in title:
            return title.split(sep)[0].strip()
    return title.strip()


def watch_mode(title, true_filename, poll_interval, max_wait):
    """Poll mdfind every poll_interval seconds, starting now, until a hit
    appears or max_wait elapses. Prints the actual elapsed time at the
    moment of first hit — removes human-reaction-time from the timing
    measurement. Run this BEFORE opening the file (or immediately after),
    and it does the stopwatch work for you."""
    title_guess = strip_app_suffix(title)
    frag = true_filename or title_guess
    print(f"Watching for file matching {frag!r} (polling every {poll_interval}s, up to {max_wait}s)...")
    print("Open the document now if you haven't already.")
    print()

    start = time.monotonic()
    while True:
        elapsed = time.monotonic() - start
        if elapsed > max_wait:
            print(f"❌ No hit after {max_wait}s — giving up.")
            return
        # Use a generous lookback window (max_wait + buffer) so we're only
        # testing "has mdfind indexed it yet," not re-testing the recency
        # cutoff logic (already validated separately).
        results = mdfind_recent(frag, max_wait + 30)
        if results and not results[0].startswith("(mdfind"):
            print(f"✅ First hit at {elapsed:.1f}s elapsed:")
            for r in results[:5]:
                print(f"     {r}")
            return
        time.sleep(poll_interval)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--title", required=True, help="Window title bar text (what capture sees)")
    p.add_argument("--true", dest="true_filename", default=None, help="Ground-truth real filename, for comparison")
    p.add_argument("--watch", action="store_true", help="Poll starting now until a hit appears, to measure real indexing latency without relying on human reaction time")
    p.add_argument("--poll-interval", type=float, default=1.0)
    p.add_argument("--max-wait", type=float, default=60.0)
    args = p.parse_args()

    if args.watch:
        watch_mode(args.title, args.true_filename, args.poll_interval, args.max_wait)
        return

    title_guess = strip_app_suffix(args.title)
    print(f"Given title:          {args.title!r}")
    print(f"Filename guess:       {title_guess!r}")
    if args.true_filename:
        print(f"Ground truth:         {args.true_filename!r}")
    print()

    fragments = [("title-derived", title_guess)]
    if args.true_filename:
        fragments.append(("true-filename", args.true_filename))
        base = args.true_filename.rsplit(".", 1)[0]
        if base != args.true_filename:
            fragments.append(("true-filename-no-ext", base))

    any_hit = False
    for label, frag in fragments:
        print(f"--- mdfind using {label} = {frag!r} ---")
        for secs in RECENCY_WINDOWS_SEC:
            results = mdfind_recent(frag, secs)
            hit = bool(results) and not results[0].startswith("(mdfind")
            any_hit = any_hit or hit
            marker = "✅" if hit else "—"
            print(f"  {marker} last {secs:>4}s: {len(results)} result(s)")
            for r in results[:5]:
                print(f"       {r}")
        print()

    if not any_hit:
        print("No hits at all across any fragment/window — this app/title is a miss.")


if __name__ == "__main__":
    main()
