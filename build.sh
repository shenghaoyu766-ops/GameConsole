#!/bin/bash
# Build GameConsole.app from this Swift package and assemble a signed .app bundle.
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
APP_DIR="build/GameConsole.app"

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"

BIN=".build/$CONFIG/GameConsole"
[ -f "$BIN" ] || { echo "error: $BIN not found" >&2; exit 1; }

echo "==> assembling $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN" "$APP_DIR/Contents/MacOS/GameConsole"
cp Info.plist "$APP_DIR/Contents/Info.plist"

echo "==> codesign (ad-hoc)"
codesign --force --sign - "$APP_DIR" >/dev/null

echo "==> ok: $APP_DIR"
echo "    install: rm -rf ~/Applications/GameConsole.app && cp -R $APP_DIR ~/Applications/"
