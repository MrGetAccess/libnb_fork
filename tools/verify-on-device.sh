#!/bin/bash
# Verify on a device that libnb is the native bridge and that the patch landed
# IN MEMORY, in a running process, on a blob whose file on disk is stock.
#
# The two halves have to disagree:
#   the FILE   on /system/lib64/libhoudini.so  -> the stock blob (01 01 02)
#   the MEMORY the zygote has mapped          -> patched  (10 10 ff)
#
# A statically patched blob cannot show that difference: its file and its
# mapping are the same bytes.
#
# The patch sites are read from the patch table this repo ships, so this
# script cannot drift away from it.
#
# usage: tools/verify-on-device.sh
#   ANDROID_SERIAL=<serial>   pick the device (adb's own variable)
set -e

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"

BRIDGE_PATH=${BRIDGE_PATH:-/system/lib64/libhoudini.so}
LIBNB_PATH=${LIBNB_PATH:-/system/lib64/libnb.so}

# --- the patch sites, from the table -----------------------------------------

TABLE=$(ls "$REPO"/src/houdini_*_patches.cpp 2>/dev/null | head -1)
if [ -z "$TABLE" ]; then
    echo "!! no patch table in $REPO/src" >&2
    exit 1
fi

# "{0x291357, 0x01, 0x10, "pool_b_reset","  ->  "0x291357 01 10"
# The 0x prefixes come off the byte values: od prints them bare ("01").
SITES=$(grep -oE '\{[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+' "$TABLE" \
        | sed -E 's/\{[[:space:]]*//; s/[[:space:]]*,[[:space:]]*/ /g; s/0x([0-9a-fA-F]+)/0x\1 /g' \
        | awk '{print $1, substr($2,3), substr($3,3)}')
if [ -z "$SITES" ]; then
    echo "!! no patch sites parsed from $TABLE" >&2
    exit 1
fi

adb root >/dev/null 2>&1 || true
adb wait-for-device

echo "== the bridge property =="
PROP=$(adb shell 'getprop ro.dalvik.vm.native.bridge' | tr -d '\r')
echo "   ro.dalvik.vm.native.bridge=$PROP"
if [ "$PROP" != "libnb.so" ]; then
    echo "!! the bridge is $PROP, not libnb.so -- libnb is not in the path"; exit 1
fi

echo "== the blobs on disk =="
adb shell "sha256sum $BRIDGE_PATH $LIBNB_PATH"

Z=$(adb shell 'pidof zygote64' | tr -d '\r')
[ -n "$Z" ] || { echo "!! no zygote"; exit 1; }
echo "== the zygote ($Z) =="
adb shell "grep -E 'libnb|libhoudini' /proc/$Z/maps" | awk '{print "   ", $1, $6}' | sort -u

BASE=$(adb shell "grep -m1 'r-xp.*libhoudini.so' /proc/$Z/maps" | awk '{print $1}' | cut -d- -f1)
[ -n "$BASE" ] || { echo "!! the zygote does not map libhoudini.so"; exit 1; }
echo "   libhoudini base=0x$BASE"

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

echo "== file vs memory at the patch sites =="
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

echo "== libnb's own log =="
adb shell 'logcat -d -s libnb:* 2>/dev/null | tail -25' | tr -d '\r'

if [ "$OK" = "1" ]; then
    echo "OK: libnb is the bridge and the patch is in memory only"
else
    echo "FAIL: the in-memory patch did not land"; exit 1
fi
