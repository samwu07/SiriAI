#!/bin/bash
# Package the built tweak as a rootless .deb (install with Sileo/Filza/dpkg).
set -euo pipefail

cd "$(dirname "$0")"

[ -f build/SiriAI.dylib ] || { echo "build first: ./build.sh" >&2; exit 1; }

ROOT="build/deb"
rm -rf "$ROOT"
mkdir -p "$ROOT/DEBIAN" \
         "$ROOT/var/jb/usr/lib/TweakInject" \
         "$ROOT/var/jb/usr/bin"

cp control "$ROOT/DEBIAN/control"
install -m 0755 postinst "$ROOT/DEBIAN/postinst"
install -m 0755 postrm  "$ROOT/DEBIAN/postrm"

install -m 0755 build/SiriAI.dylib "$ROOT/var/jb/usr/lib/TweakInject/SiriAI.dylib"
install -m 0644 SiriAI.plist      "$ROOT/var/jb/usr/lib/TweakInject/SiriAI.plist"
install -m 0755 build/saircfg     "$ROOT/var/jb/usr/bin/saircfg"

dpkg-deb -Z gzip --root-owner-group -b "$ROOT" SiriAI_1.9.4_iphoneos-arm64.deb
echo "==> SiriAI_1.9.4_iphoneos-arm64.deb"
