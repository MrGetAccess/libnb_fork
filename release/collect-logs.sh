#!/bin/bash
# collect-logs.sh -- gather everything needed to diagnose an AMD run.
#
# Run this on the device where the translator was tested, whether it worked or
# not, and send the tarball back.  It is the only thing that tells anybody
# what the CPU actually was and what the translator actually did.
#
# usage: ./collect-logs.sh [--serial SERIAL] [--out DIR]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SERIAL="${ADB_SERIAL:-${ANDROID_SERIAL:-}}"
OUT="$HERE/logs"
while [ $# -gt 0 ]; do
    case "$1" in
        --serial) SERIAL=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

info() { printf '== %s\n' "$*"; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

[ -n "$SERIAL" ] || SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
[ -n "$SERIAL" ] || die "no device: adb devices shows none, or pass --serial"
export ANDROID_SERIAL="$SERIAL"
export ADB_SERIAL="$SERIAL"

mkdir -p "$OUT"
STAMP=$(date +%Y%m%d-%H%M%S)
DIR="$OUT/amd-test-$STAMP"
mkdir -p "$DIR"

info "collecting into $DIR"

# --- the host CPU: the one fact the whole test is about ----------------------
adb shell 'cat /proc/cpuinfo' > "$DIR/cpuinfo.txt" 2>/dev/null || true
adb shell 'getprop ro.board.platform; getprop ro.hardware; getprop ro.product.board; getprop ro.product.device' \
    > "$DIR/props-device.txt" 2>/dev/null || true

# --- the bridge ---------------------------------------------------------------
adb shell 'getprop ro.dalvik.vm.native.bridge; getprop ro.dalvik.vm.isa.arm64; getprop ro.dalvik.vm.isa.arm' \
    > "$DIR/props-bridge.txt" 2>/dev/null || true
adb shell 'sha256sum /system/lib64/libhoudini.so /system/lib64/libnb.so /system/bin/houdini64 2>&1' \
    > "$DIR/digests.txt" 2>/dev/null || true

# --- the shim's own log: this is where the patch summary is ------------------
adb shell 'logcat -d -s libnb:* 2>/dev/null' > "$DIR/logcat-libnb.txt" 2>/dev/null || true

# --- everything the translator said ------------------------------------------
# The translator reports its errors through its own logger; the strings below
# are the ones that matter when a CPU is refused.
adb shell 'logcat -d -v threadtime 2>/dev/null | grep -iE "houdini|libnb|native.bridge|unsupported|not supported|illegal instruction|SIGILL|translator" | tail -400' \
    > "$DIR/logcat-houdini.txt" 2>/dev/null || true

# --- the last logcat, in case the filter missed it ---------------------------
adb shell 'logcat -d -v threadtime 2>/dev/null | tail -800' > "$DIR/logcat-tail.txt" 2>/dev/null || true

# --- the kernel: a SIGILL in the translator is a kernel message --------------
adb shell 'dmesg 2>/dev/null | tail -200' > "$DIR/dmesg.txt" 2>/dev/null || true

# --- what the running processes have mapped ----------------------------------
for p in zygote64 zygote; do
    # pidof exits 1 when the process is not there, and under `set -e` that
    # would abort the collection half way through.
    Z=$(adb shell "pidof $p" 2>/dev/null | tr -d '\r' || true)
    if [ -n "$Z" ]; then
        adb shell "cat /proc/$Z/maps" > "$DIR/maps-$p.txt" 2>/dev/null || true
    fi
done

# --- the guest's own view of the CPU -----------------------------------------
# The translator serves the GUEST this file, not /proc/cpuinfo.
adb shell 'cat /system/etc/houdini/cpuinfo.arm64.txt 2>&1' > "$DIR/guest-cpuinfo.txt" 2>/dev/null || true

info "the host CPU"
grep -m1 -E 'vendor_id|model name' "$DIR/cpuinfo.txt" 2>/dev/null || echo "   (no cpuinfo)"

info "the shim's log"
tail -12 "$DIR/logcat-libnb.txt" 2>/dev/null || true

TARBALL="$DIR.tar.gz"
tar -czf "$TARBALL" -C "$(dirname "$DIR")" "$(basename "$DIR")"

# The boot log the installer captured on the HOST, if it is there: it holds
# the shim's patch summary, which the device's own logcat buffer has already
# rolled over by now.
if [ -f "$HERE/logs/libnb-boot.log" ]; then
    cp "$HERE/logs/libnb-boot.log" "$DIR/libnb-boot.log"
    tar -czf "$TARBALL" -C "$(dirname "$DIR")" "$(basename "$DIR")"
    echo "   (the host-side boot log is in there too -- it has the patch summary)"
fi

info "wrote $TARBALL"
echo "   send that file back -- it is the whole diagnosis"
