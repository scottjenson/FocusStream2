#!/bin/sh
# Reverses install.sh: unloads and removes the LaunchAgent, and deregisters
# the Native Messaging host (Phase 2 debug bridge, PHASES.md) from Chrome.
# Leaves the SQLite store (~/.focusstream2/capture.sqlite3) untouched —
# this is data, not install artifacts; delete it manually if you actually
# want it gone.

set -e

LABEL="com.jenson.focusstream2.native"
BRIDGE_LABEL="com.jenson.focusstream2.nativemessaging"
PLIST_DEST="$HOME/Library/LaunchAgents/$LABEL.plist"
INSTALL_DIR="$HOME/Library/Application Support/FocusStream2"
CHROME_NM_MANIFEST="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts/$BRIDGE_LABEL.json"

if launchctl list "$LABEL" >/dev/null 2>&1; then
    echo "[uninstall] unloading agent..."
    launchctl unload "$PLIST_DEST"
fi

rm -f "$PLIST_DEST"
rm -rf "$INSTALL_DIR"
rm -f "$CHROME_NM_MANIFEST"

echo "[uninstall] done. Capture data left in place at ~/.focusstream2/capture.sqlite3"
