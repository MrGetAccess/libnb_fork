#!/bin/bash
# verify.sh -- prove that the patch is LIVE IN MEMORY on the device.
#
# The two halves have to disagree:
#
#   the FILE   on /system/lib64/libhoudini.so   -> the stock blob
#   the MEMORY the zygote has mapped             -> the patched bytes
#
# A statically patched blob cannot show that difference: its file and its
# mapping are the same bytes.  A shim that did not run cannot show it either:
# the mapping holds the stock bytes.
#
# The patch sites are read from the patch table this bundle ships, so this
# script cannot drift away from it.
#
# usage: ./verify.sh [--serial SERIAL]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

BRIDGE_PATH=${BRIDGE_PATH:-/system/lib64/libhoudini.so}
LIBNB_PATH=${LIBNB_PATH:-/system/lib64/libnb.so}

SERIAL="${ADB_SERIAL:-${ANDROID_SERIAL:-}}"
while [ $# -gt 0 ]; do
    case "$1" in
        --serial) SERIAL=$2; shift 2 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

info() { printf '== %s\n' "$*"; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

[ -n "$SERIAL" ] || SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
[ -n "$SERIAL" ] || die "no device: adb devices shows none, or pass --serial"
export ANDROID_SERIAL="$SERIAL"
export ADB_SERIAL="$SERIAL"

# --- the patch sites, from the table this bundle ships -----------------------

# `ls` on a glob that matches nothing exits 2, and under `set -e` that kills
# the script before the message that says what is missing.
TABLE=$(ls "$HERE"/src/houdini_*_patches.cpp 2>/dev/null | head -1 || true)
[ -n "$TABLE" ] || die "no patch table in $HERE/src -- this is not a bundle"

# "{0x291357, 0x01, 0x10, "pool_b_reset",  ->  "0x291357 01 10"
SITES=$(grep -oE '\{[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+' "$TABLE" \
        | sed -E 's/\{[[:space:]]*//; s/[[:space:]]*,[[:space:]]*/ /g; s/0x([0-9a-fA-F]+)/0x\1 /g' \
        | awk '{print $1, substr($2,3), substr($3,3)}')
[ -n "$SITES" ] || die "no patch sites parsed from $TABLE"

# --- root, and WAIT for it ---------------------------------------------------
# The reads go through /proc/<pid>/mem, which only root may open.  `adb root`
# restarts adbd, and a command sent before that finishes runs as the shell
# user and fails quietly -- which would turn every site into a MISMATCH and
# look exactly like a patch that did not land.
ensure_root() {
    if adb shell 'id -u' 2>/dev/null | tr -d '\r' | grep -q '^0$'; then
        return 0
    fi
    adb root >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sleep 1
        if adb shell 'id -u' 2>/dev/null | tr -d '\r' | grep -q '^0$'; then
            return 0
        fi
    done
    die "no root shell on the device -- /proc/<pid>/mem cannot be read"
}
ensure_root
adb wait-for-device

info "the bridge property"
# A query that finds nothing must not abort the script: `pidof` exits 1 when
# the process is gone, and under `set -e` an assignment from a failing command
# substitution kills the script BEFORE the message that says what is wrong.
PROP=$(adb shell 'getprop ro.dalvik.vm.native.bridge' 2>/dev/null | tr -d '\r' || true)
echo "   ro.dalvik.vm.native.bridge=$PROP"
[ "$PROP" = "libnb.so" ] || die "the bridge is $PROP, not libnb.so -- libnb is not in the path"

info "the blobs on disk"
adb shell "sha256sum $BRIDGE_PATH $LIBNB_PATH"

Z=$(adb shell 'pidof zygote64' 2>/dev/null | tr -d '\r' || true)
[ -n "$Z" ] || die "no zygote -- the device has not finished booting"
info "the zygote ($Z)"
adb shell "grep -E 'libnb|libhoudini' /proc/$Z/maps" | awk '{print "   ", $1, $6}' | sort -u

BASE=$(adb shell "grep -m1 'r-xp.*libhoudini.so' /proc/$Z/maps" 2>/dev/null | awk '{print $1}' | cut -d- -f1 || true)
[ -n "$BASE" ] || die "the zygote does not map libhoudini.so -- the bridge was never loaded"
info "libhoudini base=0x$BASE"

read_mem() {
    # </dev/null matters: adb shell reads stdin, and inside the loop below
    # stdin is the list of patch sites.  Without this, the first adb call
    # swallowed the rest of the list and only ONE site was ever checked.
    adb shell "dd if=/proc/$Z/mem bs=1 skip=$1 count=$2 iflag=skip_bytes,count_bytes 2>/dev/null | od -An -tx1" </dev/null \
        | tr -s ' \n' ' ' | sed 's/^ //;s/ $//'
}
read_file() {
    adb shell "dd if=$BRIDGE_PATH bs=1 skip=$1 count=$2 iflag=skip_bytes,count_bytes 2>/dev/null | od -An -tx1" </dev/null \
        | tr -s ' \n' ' ' | sed 's/^ //;s/ $//'
}

info "file vs memory at the patch sites"
OK=1
CHECKED=0
while read -r off expect patched; do
    [ -n "$off" ] || continue
    O=$((off))
    MEM=$(read_mem $((0x$BASE + O)) 1)
    FILE=$(read_file "$O" 1)
    CHECKED=$((CHECKED + 1))
    if [ "$MEM" = "$patched" ] && [ "$FILE" = "$expect" ]; then
        echo "    ok       @$off  file=$FILE (stock blob)  memory=$MEM (patched)"
    else
        OK=0
        echo "    MISMATCH @$off  want file=$expect memory=$patched  got file=$FILE memory=$MEM"
    fi
done <<EOF
$SITES
EOF

# A partial check must not pass.  Count the sites and compare.
EXPECTED=$(echo "$SITES" | grep -c .)
if [ "$CHECKED" -ne "$EXPECTED" ]; then
    OK=0
    echo "!! only $CHECKED of $EXPECTED patch sites were checked"
fi

info "libnb's own log"
# The shim logs its patch summary from its constructor, which runs while the
# ZYGOTE starts -- at boot.  logcat's main buffer on this device is 256 KiB
# and the boot fills it within a couple of minutes, so the summary is often
# gone by the time a human runs this script.  That is why the file-vs-memory
# comparison above, and not this log, is the evidence.
adb shell 'logcat -b all -d -s libnb:* 2>/dev/null' > "$HERE/logs-libnb.txt" 2>/dev/null || true
if grep -q 'patch summary' "$HERE/logs-libnb.txt" 2>/dev/null; then
    grep -E 'real bridge|bridge build id|patch summary|pool_b_count' "$HERE/logs-libnb.txt" | tail -10
else
    echo "   (the shim's boot-time log has already been overwritten by logcat's"
    echo "    ring buffer -- the file-vs-memory comparison above is the evidence."
    echo "    What is left of the log is in $HERE/logs-libnb.txt)"
fi
tail -5 "$HERE/logs-libnb.txt" 2>/dev/null || true

if [ "$OK" = "1" ]; then
    echo "OK: libnb is the bridge and the patch is in memory only"
else
    echo "FAIL: the in-memory patch did not land"; exit 1
fi
