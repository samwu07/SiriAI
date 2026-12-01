#!/bin/bash
# Install SiriAI into a rootless jailbreak. Run as root: sudo ./install.sh
set -euo pipefail

cd "$(dirname "$0")"

[ "$(id -u)" = "0" ] || { echo "run me as root: sudo $0" >&2; exit 1; }

TWEAK_DIR=/var/jb/usr/lib/TweakInject
BIN_DIR=/var/jb/usr/bin
PREFS=/var/mobile/Library/Preferences/com.siriai.plist

[ -f build/SiriAI.dylib ] || { echo "build first: ./build.sh" >&2; exit 1; }

install -d "$TWEAK_DIR" "$BIN_DIR"
install -m 0755 -o root -g wheel build/SiriAI.dylib "$TWEAK_DIR/SiriAI.dylib"
install -m 0644 -o root -g wheel SiriAI.plist       "$TWEAK_DIR/SiriAI.plist"
install -m 0755 -o root -g wheel build/saircfg      "$BIN_DIR/saircfg"

if [ ! -f "$PREFS" ]; then
    install -d -o mobile -g mobile /var/mobile/Library/Preferences
    cat > "$PREFS" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>enabled</key>
    <true/>
    <key>debug</key>
    <true/>
    <key>interceptWiki</key>
    <true/>
    <key>speakErrors</key>
    <false/>
    <key>timeout</key>
    <real>20</real>
</dict>
</plist>
PLIST
    chown mobile:mobile "$PREFS"
    chmod 0644 "$PREFS"
    echo "wrote default (disabled) config: $PREFS"
fi

echo "installed tweak + saircfg"
echo
echo "next:"
echo "  saircfg set baseURL https://api.deepseek.com"
echo "  saircfg set apiKey  sk-..."
echo "  saircfg set model   deepseek-chat"
echo "  saircfg test"
echo "  saircfg set enabled 1"
echo "  killall -9 assistantd   # Siri picks the tweak up on next launch"
