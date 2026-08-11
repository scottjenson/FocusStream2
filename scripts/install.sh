#!/bin/sh
# Installs FocusStream2 as a per-user LaunchAgent.
#
# What this does:
#   1. Builds + stably signs the release binary (scripts/build.sh).
#   2. Copies it to a stable location outside .build/ (which a clean build
#      wipes) — ~/Library/Application Support/FocusStream2/.
#   3. Installs the LaunchAgent plist to ~/Library/LaunchAgents/, with
#      __HOME__ substituted for the real path (launchd doesn't expand
#      env vars in plists).
#   4. Loads it via launchctl — starts now (RunAtLoad) and on every login,
#      restart-on-crash via KeepAlive (see the plist itself for details).
#
# Re-running this after a rebuild is the normal update path: unload, copy
# the new binary in, reload. The signing identifier stays fixed (see
# DECISIONS.md, "Stable ad-hoc signing"), so TCC permissions are NOT
# re-prompted by a reinstall.

set -e

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="com.jenson.focusstream2.native"
INSTALL_DIR="$HOME/Library/Application Support/FocusStream2"
LOG_DIR="$HOME/Library/Logs/FocusStream2"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_DEST="$LAUNCH_AGENTS_DIR/$LABEL.plist"

echo "[install] building release binary..."
"$REPO_DIR/scripts/build.sh" release

echo "[install] installing to $INSTALL_DIR"
mkdir -p "$INSTALL_DIR" "$LOG_DIR" "$LAUNCH_AGENTS_DIR"

# Unload first if already running, so we're not overwriting a binary
# launchd currently has open (fine on macOS either way, but cleaner).
if launchctl list "$LABEL" >/dev/null 2>&1; then
    echo "[install] unloading existing agent..."
    launchctl unload "$PLIST_DEST" 2>/dev/null || true
fi

cp "$REPO_DIR/.build/release/FocusStream2" "$INSTALL_DIR/FocusStream2"

echo "[install] writing plist to $PLIST_DEST"
sed "s|__HOME__|$HOME|g" "$REPO_DIR/scripts/$LABEL.plist" > "$PLIST_DEST"

echo "[install] loading agent..."
launchctl load "$PLIST_DEST"

echo "[install] done. Logs: $LOG_DIR/stdout.log"
echo "[install] check status: launchctl list | grep focusstream2"
