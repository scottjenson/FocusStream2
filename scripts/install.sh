#!/bin/sh
# Installs FocusStream2 as a per-user LaunchAgent, and (Phase 2 debug
# bridge, PHASES.md) registers the Native Messaging host so Chrome can
# launch it on demand — that one isn't a LaunchAgent at all, launchd never
# runs it; Chrome starts/stops the process itself per connection.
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
#   5. Builds NativeMessagingHost, copies it alongside FocusStream2, and
#      writes its Chrome host manifest to Chrome's NativeMessagingHosts
#      directory with __INSTALL_DIR__ substituted for the real path.
#
# Re-running this after a rebuild is the normal update path: unload, copy
# the new binary in, reload. The signing identifier stays fixed (see
# DECISIONS.md, "Stable ad-hoc signing"), so TCC permissions are NOT
# re-prompted by a reinstall.

set -e

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LABEL="com.jenson.focusstream2.native"
BRIDGE_LABEL="com.jenson.focusstream2.nativemessaging"
INSTALL_DIR="$HOME/Library/Application Support/FocusStream2"
LOG_DIR="$HOME/Library/Logs/FocusStream2"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_DEST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
CHROME_NM_DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"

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

# Sources/FocusStream2/Dashboard/ (Phase 5 fork) ships as a SwiftPM
# resource bundle, Bundle.module looks for it next to the executable at
# runtime — without this copy, OverlayPanel's nc://dashboard/* requests
# fail with "file does not exist" even though the binary itself is fine.
rm -rf "$INSTALL_DIR/FocusStream2_FocusStream2.bundle"
cp -R "$REPO_DIR/.build/release/FocusStream2_FocusStream2.bundle" "$INSTALL_DIR/FocusStream2_FocusStream2.bundle"

echo "[install] writing plist to $PLIST_DEST"
sed "s|__HOME__|$HOME|g" "$REPO_DIR/scripts/$LABEL.plist" > "$PLIST_DEST"

echo "[install] loading agent..."
launchctl load "$PLIST_DEST"

echo "[install] building Native Messaging host (debug bridge, PHASES.md Phase 2)..."
"$REPO_DIR/scripts/build.sh" release NativeMessagingHost
cp "$REPO_DIR/.build/release/NativeMessagingHost" "$INSTALL_DIR/NativeMessagingHost"

echo "[install] registering Native Messaging host with Chrome"
mkdir -p "$CHROME_NM_DIR"
sed "s|__INSTALL_DIR__|$INSTALL_DIR|g" "$REPO_DIR/scripts/$BRIDGE_LABEL.json" > "$CHROME_NM_DIR/$BRIDGE_LABEL.json"

echo "[install] done. Logs: $LOG_DIR/stdout.log"
echo "[install] check status: launchctl list | grep focusstream2"
echo "[install] Native Messaging host manifest: $CHROME_NM_DIR/$BRIDGE_LABEL.json"
echo "[install] (Chrome re-reads this on next background.js startup / port connect, no relaunch needed for a fresh install; reload the extension if updating an existing manifest)"
