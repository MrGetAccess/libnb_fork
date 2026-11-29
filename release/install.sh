#!/bin/bash
# install.sh -- hot-swap the AMD-capable native bridge onto a running device.
#
# WHAT THIS DOES.  It puts four things into /system and changes one property:
#
#   /system/lib64/libnb.so        the shim, with the Intel-only vendor gate
#                                 neutralised -- this is the whole point
#   /system/lib64/libhoudini.so   the PRISTINE Intel translator (only if the
#                                 device does not already carry the stock one)
#   /system/bin/houdini64         the binfmt runner, loading through libnb.so
#   /system/etc/houdini/...       the guest cpuinfo and the binfmt strings
#
#   ro.dalvik.vm.native.bridge=libnb.so
#
# The translator is NOT patched on disk.  It ships as Intel shipped it and
# libnb patches it in memory, in every process, at load time.  The file on the
# device keeps Intel's bytes; that is what verify.sh proves.
#
# WHAT IT WILL NOT DO.  It will not install a translator whose digest is not
# the stock one: the shim's byte checks would refuse every patch site, and the
# test would fail for a reason that has nothing to do with the CPU.
#
# usage:
#   ./install.sh [--serial SERIAL] [--no-reboot] [--dry-run]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- the expected translator -------------------------------------------------
# The Intel Houdini 17 build this shim's patch table was written for.
DONOR_SHA=a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb
DONOR_BUILD_ID=2747b95bd407148e139ca403d595f9f954561741
DONOR_VERSION="Intel Houdini 17.0.0_z.39885.g"

SERIAL="${ADB_SERIAL:-${ANDROID_SERIAL:-}}"
REBOOT=1
DRY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --serial) SERIAL=$2; shift 2 ;;
        --no-reboot) REBOOT=0; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

info() { printf '== %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

# --- the payload -------------------------------------------------------------

LIB_DIR="$HERE/lib"
BINFMT_DIR="$HERE/binfmt"
[ -f "$LIB_DIR/libnb.so" ] || die "$LIB_DIR/libnb.so is not there -- this is the source copy, not the bundle.  Build one with release/make-bundle.sh"

# --- the device --------------------------------------------------------------

[ -n "$SERIAL" ] || SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
[ -n "$SERIAL" ] || die "no device: adb devices shows none, or pass --serial"
export ANDROID_SERIAL="$SERIAL"
export ADB_SERIAL="$SERIAL"

info "device $SERIAL"

# ROOT FIRST, AND WAIT FOR IT.  `adb root` RESTARTS adbd: a command sent
# before that finishes runs as the shell user and fails quietly, and a remount
# that "worked" as shell leaves /system unwritable.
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
    die "cannot get a root shell on the device (needed to remount /system)"
}
ensure_root
adb wait-for-device

BACKUP=/data/local/tmp/libnb-amd-backup

sh() { adb shell "$@"; }

# A quiet query: it NEVER fails the script.  `test -f X && echo yes` on a file
# that is not there exits non-zero, and under `set -e` an assignment from a
# failing command substitution aborts the script -- so the installer died on
# the first "is this file there?" question it asked.  A query that finds
# nothing is not an error; it is an answer.
shq() { adb shell "$@" 2>/dev/null | tr -d '\r' || true; }

digest_of() { shq "sha256sum $1 2>/dev/null" | awk '{print $1}' || true; }

# --- what the device has today ------------------------------------------------

BRIDGE_NOW=$(shq 'getprop ro.dalvik.vm.native.bridge')
info "ro.dalvik.vm.native.bridge = ${BRIDGE_NOW:-<unset>}"
HOUDINI_SHA=$(digest_of /system/lib64/libhoudini.so)
HAVE_LIBNB=$(digest_of /system/lib64/libnb.so)
info "libhoudini.so  sha256 ${HOUDINI_SHA:-<absent>}"
info "libnb.so       sha256 ${HAVE_LIBNB:-<absent>}"

# --- the translator has to be the stock one ----------------------------------

if [ "$HOUDINI_SHA" != "$DONOR_SHA" ]; then
    if [ -f "$LIB_DIR/libhoudini.so" ]; then
        info "the device's translator is not the stock one; the bundle carries the stock blob"
    else
        warn "the device's /system/lib64/libhoudini.so is not the stock donor"
        warn "  expected sha256 $DONOR_SHA"
        warn "  got            ${HOUDINI_SHA:-<absent>}"
        die "the shim's byte checks would refuse every patch site, so the test would fail for the wrong reason.  Put the stock blob in $LIB_DIR and run this again."
    fi
fi

# --- two init scripts would fight over the binfmt registration ---------------

RC_HAND=$(shq 'test -f /system/etc/init/init.houdini.rc && echo yes')
RC_NB=$(shq 'test -f /system/etc/init/init.libnb.rc && echo yes')
if [ "$RC_HAND" = "yes" ] && [ "$RC_NB" = "yes" ]; then
    die "the device has BOTH init.houdini.rc and init.libnb.rc.  Two rcs writing the same binfmt registration fail the second time with 'File exists' on every boot.  Remove one (init.houdini.rc) and run this again."
fi

if [ "$DRY" = "1" ]; then
    info "dry run: nothing was written"
    exit 0
fi

# --- back up what is there now ------------------------------------------------

info "backing up the current /system bits into $BACKUP"
sh "mkdir -p $BACKUP"
for pair in "build.prop:/system/build.prop" \
            "init.houdini.rc:/system/etc/init/init.houdini.rc" \
            "init.libnb.rc:/system/etc/init/init.libnb.rc" \
            "libhoudini.so:/system/lib64/libhoudini.so" \
            "libnb.so:/system/lib64/libnb.so" \
            "houdini64:/system/bin/houdini64" \
            "cpuinfo.arm64.txt:/system/etc/houdini/cpuinfo.arm64.txt"; do
    name=${pair%%:*}
    path=${pair#*:}
    # Only back up what is NOT already backed up: a second run would
    # otherwise overwrite the good backup with the files this run just
    # installed, and the rollback would undo nothing.
    if sh "test -f $BACKUP/$name"; then
        info "keeping the existing backup of $name"
    else
        sh "test -f $path && cp $path $BACKUP/$name" || true
    fi
done

# --- /system has to be writable, and that has to be CHECKED ------------------

remount_rw() {
    adb remount >/dev/null 2>&1 || true
    sh 'mount -o remount,rw /' >/dev/null 2>&1 || true
    sh 'mount -o remount,rw /system' >/dev/null 2>&1 || true
    if sh 'touch /system/lib64/.libnb-write-test 2>/dev/null && rm -f /system/lib64/.libnb-write-test'; then
        info "/system is writable"
    else
        die "/system is not writable -- the install cannot continue"
    fi
}

remount_ro() {
    sh 'sync'
    sh 'mount -o remount,ro /' >/dev/null 2>&1 || true
    sh 'mount -o remount,ro /system' >/dev/null 2>&1 || true
    if sh 'mount | grep -q "^/dev/block/[a-z0-9]* on / .*[(,]ro[,(]"'; then
        info "/system is read-only again"
    else
        warn "/system could not be remounted read-only -- it stays writable until the next reboot"
    fi
}

remount_rw

# --- the files ---------------------------------------------------------------

set_label() {
    sh "chcon $2 $1" 2>/dev/null || sh "restorecon $1" 2>/dev/null || true
}

info "installing the shim"
adb push "$LIB_DIR/libnb.so" /data/local/tmp/libnb.so >/dev/null
sh 'cp /data/local/tmp/libnb.so /system/lib64/libnb.so'
sh 'chmod 0644 /system/lib64/libnb.so'
sh 'chown root:root /system/lib64/libnb.so'
set_label /system/lib64/libnb.so u:object_r:system_lib_file:s0

if [ -f "$LIB_DIR/libhoudini.so" ]; then
    info "installing the stock translator"
    adb push "$LIB_DIR/libhoudini.so" /data/local/tmp/libhoudini.so >/dev/null
    sh 'cp /data/local/tmp/libhoudini.so /system/lib64/libhoudini.so'
    sh 'chmod 0644 /system/lib64/libhoudini.so'
    sh 'chown root:root /system/lib64/libhoudini.so'
    set_label /system/lib64/libhoudini.so u:object_r:system_lib_file:s0
fi

info "installing the binfmt runner, loading the translator through libnb"
adb push "$LIB_DIR/houdini64" /data/local/tmp/houdini64 >/dev/null
sh 'cp /data/local/tmp/houdini64 /system/bin/houdini64'
sh 'chmod 0755 /system/bin/houdini64'
sh 'chown root:root /system/bin/houdini64'
set_label /system/bin/houdini64 u:object_r:system_file:s0

if [ -f "$LIB_DIR/cpuinfo.arm64.txt" ]; then
    info "installing the guest cpuinfo"
    sh 'mkdir -p /system/etc/houdini'
    adb push "$LIB_DIR/cpuinfo.arm64.txt" /data/local/tmp/cpuinfo.arm64.txt >/dev/null
    sh 'cp /data/local/tmp/cpuinfo.arm64.txt /system/etc/houdini/cpuinfo.arm64.txt'
    sh 'chmod 0644 /system/etc/houdini/cpuinfo.arm64.txt'
    sh 'chown root:root /system/etc/houdini/cpuinfo.arm64.txt'
    set_label /system/etc/houdini/cpuinfo.arm64.txt u:object_r:system_file:s0
fi

if [ -f "$BINFMT_DIR/arm64_exe" ]; then
    info "installing the binfmt registration strings"
    sh 'mkdir -p /system/etc/houdini/binfmt_misc'
    for f in arm64_exe arm64_dyn; do
        [ -f "$BINFMT_DIR/$f" ] || continue
        adb push "$BINFMT_DIR/$f" /data/local/tmp/$f >/dev/null
        sh "cp /data/local/tmp/$f /system/etc/houdini/binfmt_misc/$f"
        sh "chmod 0644 /system/etc/houdini/binfmt_misc/$f"
        sh "chown root:root /system/etc/houdini/binfmt_misc/$f"
        set_label "/system/etc/houdini/binfmt_misc/$f" u:object_r:system_file:s0
    done
fi

# --- the bridge property -----------------------------------------------------

info "pointing the bridge property at libnb.so"
# The 's' command is not optional: toybox sed rejects '|a|b|' with "bad
# pattern".  And sed's exit status is not proof: a pattern that matches
# nothing leaves the file unchanged and sed still exits 0.  Check the RESULT.
sh "sed -i 's|^ro.dalvik.vm.native.bridge=.*\$|ro.dalvik.vm.native.bridge=libnb.so|' /system/build.prop"
sh "grep -q '^ro.dalvik.vm.native.bridge=libnb.so\$' /system/build.prop" ||
    die "the bridge property in build.prop was not changed"

if [ "$RC_HAND" = "yes" ]; then
    info "the init script follows the bridge name"
    sh "sed -i 's|ro.dalvik.vm.native.bridge=libhoudini.so|ro.dalvik.vm.native.bridge=libnb.so|' /system/etc/init/init.houdini.rc"
    sh "grep -q 'ro.dalvik.vm.native.bridge=libnb.so' /system/etc/init/init.houdini.rc" ||
        die "the bridge trigger in init.houdini.rc was not changed"
fi

remount_ro

# --- what is on the device now -----------------------------------------------

info "state on the device"
for f in /system/lib64/libhoudini.so /system/lib64/libnb.so /system/bin/houdini64; do
    if sh "test -e $f"; then
        sh "sha256sum $f"
    else
        echo "  (absent)  $f"
    fi
done
sh 'grep -n "native.bridge" /system/build.prop'

info "the labels"
sh 'ls -Z /system/lib64/libnb.so /system/bin/houdini64 2>&1'

# --- the boot-time log -------------------------------------------------------
# The shim logs its patch summary from its constructor, which runs while the
# ZYGOTE starts -- at boot.  The device's own logcat buffer is 256 KiB and the
# boot fills it within a couple of minutes, so by the time a human looks, the
# summary is gone.  Capture it on the HOST instead: a host-side logcat keeps
# its own buffer and survives the reboot by reconnecting.
LOGFILE="$HERE/logs/libnb-boot.log"
CAP_PID=""
capture_boot_log() {
    mkdir -p "$HERE/logs"
    : > "$LOGFILE"
    if ! command -v setsid >/dev/null 2>&1; then
        warn "setsid is not on this host -- the boot log cannot be captured"
        return 0
    fi
    setsid bash -c 'while :; do timeout 900 adb logcat -b all -v threadtime -s "libnb:*"; sleep 2; done' \
        >> "$LOGFILE" 2>/dev/null &
    CAP_PID=$!
    info "capturing the shim's boot log into $LOGFILE"
}
stop_boot_log() {
    [ -n "$CAP_PID" ] || return 0
    kill -TERM -"$CAP_PID" 2>/dev/null || true
    CAP_PID=""
}

wait_for_boot() {
    for _ in $(seq 1 60); do
        sleep 5
        bc=$(shq 'getprop sys.boot_completed')
        [ "$bc" = "1" ] && return 0
    done
    return 1
}

if [ "$REBOOT" = "1" ]; then
    capture_boot_log
    info "rebooting -- the bridge property is read at boot"
    adb reboot
    if wait_for_boot; then
        info "the device is up"
    else
        warn "the device did not report sys.boot_completed within 5 minutes"
    fi
    sleep 10
    stop_boot_log

    info "the shim's boot log"
    if grep -q 'patch summary' "$LOGFILE" 2>/dev/null; then
        grep -E 'real bridge|bridge build id|patch summary|pool_b_count' "$LOGFILE" | tail -8
    else
        warn "the patch summary is not in the captured log either"
        warn "  $LOGFILE"
    fi
    echo "   the full log is in $LOGFILE"
    echo "   next:  ./verify.sh"
else
    info "no reboot -- the bridge property is only read at boot, so run:"
    echo "   adb reboot && ./verify.sh"
fi
