#!/bin/sh
# Build + stable ad-hoc sign, so TCC (Accessibility/Input Monitoring) grants
# survive rebuilds. See DECISIONS.md, "Stable ad-hoc signing across
# rebuilds (Phase 0 gate, confirmed 2026-08-10)".
#
# TCC keys grants on the code *identifier*, not the content hash (CDHash
# changes every build regardless — that's expected and harmless). What
# matters is --identifier staying fixed across rebuilds, which plain
# `swift build` does NOT give you: SwiftPM's default ad-hoc identifier is
# derived from the build path, so it drifts across checkouts/build dirs.
#
# Usage: scripts/build.sh [debug|release]   (default: debug)

set -e

CONFIG="${1:-debug}"
IDENTIFIER="com.jenson.focusstream2.native"

swift build -c "$CONFIG"

BIN=".build/$CONFIG/FocusStream2"
codesign -s - --identifier "$IDENTIFIER" --force "$BIN"

echo "[build.sh] built + signed: $BIN (identifier=$IDENTIFIER)"
