#!/bin/bash
# Build and install Game Console for the current user.
# Options:
#   --login   also install a LaunchAgent so the menu-bar app starts at login
# Environment:
#   GAMECONSOLE_APP_DIR   app destination (default: ~/Applications)
#   GAMECONSOLE_BIN_DIR   CLI symlink directory (default: ~/.local/bin)
set -euo pipefail
cd "$(dirname "$0")/.."

APP_DIR="${GAMECONSOLE_APP_DIR:-$HOME/Applications}"
BIN_DIR="${GAMECONSOLE_BIN_DIR:-$HOME/.local/bin}"
INSTALL_LOGIN=0

for arg in "$@"; do
    case "$arg" in
        --login) INSTALL_LOGIN=1 ;;
        -h|--help)
            sed -n '2,7p' "$0"
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

./build.sh

mkdir -p "$APP_DIR" "$BIN_DIR"
NEW_APP="$APP_DIR/.GameConsole.app.new"
OLD_APP="$APP_DIR/.GameConsole.app.old"
rm -rf "$NEW_APP" "$OLD_APP"
cp -R build/GameConsole.app "$NEW_APP"
if [ -d "$APP_DIR/GameConsole.app" ]; then
    mv "$APP_DIR/GameConsole.app" "$OLD_APP"
fi
mv "$NEW_APP" "$APP_DIR/GameConsole.app"
rm -rf "$OLD_APP"
ln -sf "$APP_DIR/GameConsole.app/Contents/MacOS/GameConsole" "$BIN_DIR/game-mode"

echo "installed app: $APP_DIR/GameConsole.app"
echo "installed cli: $BIN_DIR/game-mode"
echo "note: if the old app is still running, quit it from its menu-bar panel (退出) and reopen it."

if [ "$INSTALL_LOGIN" -eq 1 ]; then
    BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Info.plist 2>/dev/null || true)"
    [ -n "$BUNDLE_ID" ] || BUNDLE_ID="com.gameconsole.app"
    PLIST="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"
    mkdir -p "$(dirname "$PLIST")"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$BUNDLE_ID</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-g</string>
        <string>-a</string>
        <string>$APP_DIR/GameConsole.app</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || echo "warning: launchctl bootstrap failed for $PLIST" >&2
    echo "login item: $PLIST"
fi
