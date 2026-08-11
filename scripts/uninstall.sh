#!/bin/sh
# Reverses install.sh: unloads and removes the LaunchAgent. Leaves the
# SQLite store (~/.focusstream2/capture.sqlite3) untouched — this is data,
# not install artifacts; delete it manually if you actually want it gone.

set -e

LABEL="com.jenson.focusstream2.native"
PLIST_DEST="$HOME/Library/LaunchAgents/$LABEL.plist"
INSTALL_DIR="$HOME/Library/Application Support/FocusStream2"

if launchctl list "$LABEL" >/dev/null 2>&1; then
    echo "[uninstall] unloading agent..."
    launchctl unload "$PLIST_DEST"
fi

rm -f "$PLIST_DEST"
rm -rf "$INSTALL_DIR"

echo "[uninstall] done. Capture data left in place at ~/.focusstream2/capture.sqlite3"
