#!/bin/bash
# Build SiriAI on-device (rootless). Requires: clang, iPhoneOS SDK, ldid.
set -euo pipefail

cd "$(dirname "$0")"

SDK="${SDK:-${THEOS:-/var/jb/opt/theos}/sdks/iPhoneOS16.5.sdk}"
CC="${CC:-clang}"
LDID="${LDID:-ldid}"
OUT="build"

if [ ! -d "$SDK" ]; then
    echo "error: SDK not found at $SDK (set SDK=/path/to/iPhoneOS16.5.sdk)" >&2
    exit 1
fi

mkdir -p "$OUT"

COMMON=(-target arm64-apple-ios15.0 -isysroot "$SDK" -fobjc-arc -fblocks -O2
        -Wall -Wno-unused-function -Wno-deprecated-declarations)

echo "==> SiriAI.dylib"
"$CC" "${COMMON[@]}" -dynamiclib \
    -install_name /var/jb/usr/lib/TweakInject/SiriAI.dylib \
    -framework Foundation -lobjc \
    -o "$OUT/SiriAI.dylib" \
    SiriAI.m SAIConfig.m SAIClient.m

echo "==> saircfg"
"$CC" "${COMMON[@]}" -o "$OUT/saircfg" \
    saircfg.m SAIConfig.m SAIClient.m -framework Foundation -lobjc

echo "==> signing"
"$LDID" -S "$OUT/SiriAI.dylib"
"$LDID" -S"$PWD/saircfg.entitlements" "$OUT/saircfg"

echo "==> done"
ls -l "$OUT"
