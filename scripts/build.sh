#!/bin/sh
# Build + stable ad-hoc sign, so TCC (Accessibility/Input Monitoring) grants
# survive rebuilds. See DECISIONS.md, "Stable ad-hoc signing across
# rebuilds" (2026-08-10, corrected 2026-08-11).
#
# --identifier alone is NOT enough (2026-08-10's assumption was wrong — see
# DECISIONS.md 2026-08-11 correction). Plain ad-hoc signing's *designated
# requirement* defaults to `cdhash H"..."` — a content-hash pin — even when
# --identifier is set. TCC's kTCCServiceListenEvent (Input Monitoring) check
# matches grants against that designated requirement, so it silently stops
# matching on every rebuild (new bytes -> new cdhash), even though the
# identifier stays fixed and System Settings still shows the toggle "on".
# Confirmed via Console/tccd: "Failed to match existing code requirement for
# subject ... and service kTCCServiceListenEvent".
#
# Fix: pass an explicit -r designated requirement keyed on the identifier
# (and anchored to be self-signed, since this is ad-hoc), not the default
# cdhash pin. This is what actually keeps TCC grants stable across rebuilds.
#
# Usage: scripts/build.sh [debug|release] [target]   (default: debug FocusStream2)
#
# ScreenshotSpike (screenshot-capture spike, see PHASES.md/DECISIONS.md)
# needs the same stable-identifier signing for its own Screen Recording
# TCC grant, kept as a distinct identifier since it's a separate binary
# on purpose (own TCC identity, isolated from the main app's grants):
#   scripts/build.sh debug ScreenshotSpike
#
# NativeMessagingHost (Phase 2 bridge, PHASES.md) touches no TCC-gated API
# at all (stdin/stdout + SQLite only) — signed here anyway just for a
# consistent identifier across targets, not because a TCC grant depends on
# it the way the other two do:
#   scripts/build.sh debug NativeMessagingHost

set -e

CONFIG="${1:-debug}"
TARGET="${2:-FocusStream2}"

case "$TARGET" in
  FocusStream2)   IDENTIFIER="com.jenson.focusstream2.native" ;;
  ScreenshotSpike) IDENTIFIER="com.jenson.focusstream2.shotspike" ;;
  NativeMessagingHost) IDENTIFIER="com.jenson.focusstream2.nativemessaging" ;;
  *) echo "[build.sh] unknown target: $TARGET" >&2; exit 1 ;;
esac

swift build -c "$CONFIG" --product "$TARGET"

BIN=".build/$CONFIG/$TARGET"

# Requirement must be in "designated => ..." form for -r during signing
# (a bare "identifier ..." expression is valid requirement syntax per
# csreq/`-t`, but codesign's -s/-r signing path rejects it without the
# explicit "designated =>" prefix — confirmed by trial, not documented
# clearly in the man page).
REQ_FILE="$(mktemp)"
trap 'rm -f "$REQ_FILE"' EXIT
echo "designated => identifier \"$IDENTIFIER\"" > "$REQ_FILE"

codesign -s - --identifier "$IDENTIFIER" -r "$REQ_FILE" --force "$BIN"

echo "[build.sh] built + signed: $BIN (identifier=$IDENTIFIER, requirement=identifier-based, not cdhash)"
