#!/bin/bash
# rollback.sh -- put the device back the way it was before install.sh.
#
# It restores every file install.sh touched from the backup install.sh took,
# removes the shim, and puts the bridge property back.  It is safe to run
# twice: a file with no backup is simply left alone.
#
# usage: ./rollback.sh [--serial SERIAL] [--no-reboot]
set -euo pipefail

SERIAL="${ADB_SERIAL:-${ANDROID_SERIAL:-}}"
REBOOT=1
while [ $# -gt 0 ]; do
    case "$1" in
        --serial) SERIAL=$2; shift 2 ;;
        --no-reboot) REBOOT=0; shift ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

info() { printf '== %s\n' "$*"; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

[ -n "$SERIAL" ] || SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
[ -n "$SERIAL" ] || die "no device: adb devices shows none, or pass --serial"
export ANDROID_SERIAL="$SERIAL"
export ADB_SERIAL="$SERIAL"

BACKUP=/data/local/tmp/libnb-amd-backup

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
    die "cannot get a root shell on the device"
}
ensure_root
adb wait-for-device

sh() { adb shell "$@"; }
# A quiet query never fails the script: a `test` that finds nothing exits
# non-zero, and under `set -e` that would abort the rollback.
shq() { adb shell "$@" 2>/dev/null | tr -d '\r' || true; }

sh "test -d $BACKUP" || die "no backup in $BACKUP -- nothing to roll back"

remount_rw() {
    adb remount >/dev/null 2>&1 || true
    sh 'mount -o remount,rw /' >/dev/null 2>&1 || true
    sh 'mount -o remount,rw /system' >/dev/null 2>&1 || true
    if sh 'touch /system/lib64/.libnb-write-test 2>/dev/null && rm -f /system/lib64/.libnb-write-test'; then
        info "/system is writable"
    else
        die "/system is not writable -- the rollback cannot continue"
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

restore() {
    name=$1
    path=$2
    if sh "test -f $BACKUP/$name"; then
        sh "cp $BACKUP/$name $path"
        sh "chown root:root $path"
        info "restored $path"
    else
        info "no backup of $name -- leaving $path alone"
    fi
}

info "restoring the files"
restore build.prop           /system/build.prop
restore init.houdini.rc     /system/etc/init/init.houdini.rc
restore init.libnb.rc       /system/etc/init/init.libnb.rc
restore libhoudini.so       /system/lib64/libhoudini.so
restore houdini64           /system/bin/houdini64
restore cpuinfo.arm64.txt   /system/etc/houdini/cpuinfo.arm64.txt

# The shim has no backup of its own: it is what install.sh ADDED.  Leaving it
# behind with the property pointing at libhoudini.so is harmless, but leaving
# it behind with the property pointing at libnb.so is not.
if sh 'test -f /system/lib64/libnb.so'; then
    sh 'rm -f /system/lib64/libnb.so'
    info "removed the shim"
fi

remount_ro

info "state on the device"
sh 'grep -n "native.bridge" /system/build.prop' || true
for f in /system/lib64/libhoudini.so /system/lib64/libnb.so /system/bin/houdini64; do
    if sh "test -e $f"; then
        sh "sha256sum $f"
    else
        echo "  (absent)  $f"
    fi
done

if [ "$REBOOT" = "1" ]; then
    info "rebooting"
    adb reboot
fi
