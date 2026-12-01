#!/bin/bash
# One-shot root bootstrap: installs the on-device toolchain, the iOS SDK, builds SiriAI
# and installs it. Run as root:  sudo ./bootstrap-root.sh
set -uo pipefail

cd "$(dirname "$0")"
WORKDIR="$(pwd)"

[ "$(id -u)" = "0" ] || { echo "run me as root: sudo $0" >&2; exit 1; }

export PATH=/var/jb/usr/bin:/var/jb/usr/sbin:/usr/bin:/bin:/usr/sbin:/sbin

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

say "1/6 apt update"
apt-get update -o Acquire::AllowInsecureRepositories=true -o Acquire::AllowDowngradeToInsecureRepositories=true >/tmp/siriai-apt.log 2>&1 || true

say "2/6 toolchain"
DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-unauthenticated --no-install-recommends \
    clang-16 odcctools make curl git ldid xz-utils ca-certificates \
    >/tmp/siriai-install.log 2>&1
if ! command -v clang >/dev/null 2>&1; then
    ln -sf /var/jb/usr/lib/llvm-16/bin/clang-16 /var/jb/usr/bin/clang
    ln -sf /var/jb/usr/lib/llvm-16/bin/clang++-16 /var/jb/usr/bin/clang++
fi
clang --version | head -2 || { echo "clang still missing, see /tmp/siriai-install.log" >&2; exit 1; }

say "3/6 iOS SDK (iPhoneOS16.5.sdk)"
SDK_DIR=/var/jb/opt/theos-sdks
if [ ! -d "$SDK_DIR/iPhoneOS16.5.sdk" ]; then
    mkdir -p /var/jb/opt
    rm -rf "$SDK_DIR"
    git clone --depth 1 --filter=blob:none --sparse https://github.com/theos/sdks.git "$SDK_DIR" || {
        echo "git clone failed; check network" >&2; exit 1; }
    ( cd "$SDK_DIR" && git sparse-checkout set iPhoneOS16.5.sdk )
fi
[ -d "$SDK_DIR/iPhoneOS16.5.sdk" ] || { echo "SDK not present after clone" >&2; exit 1; }

say "4/6 build"
SDK="$SDK_DIR/iPhoneOS16.5.sdk" ./build.sh || exit 1

say "5/6 install"
./install.sh || exit 1

say "6/6 restart Siri daemon"
killall -9 assistantd 2>/dev/null || true

say "done"
echo "configure with:  saircfg status ; saircfg set baseURL ... ; saircfg set apiKey ... ; saircfg set model ..."
echo "log:             tail -f /var/mobile/Library/Logs/SiriAI.log"
