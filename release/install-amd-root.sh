#!/bin/bash
# install-amd-root.sh -- put the AMD-capable native bridge on a foreign
# Android, as root, in one command.
#
# Send THIS FILE (and the bundle tarball, if you want to hand it over by hand)
# and nothing else.  When the tarball is not next to this script, the script
# downloads it from the release and checks its digest.
#
#   ./install-amd-root.sh
#   ./install-amd-root.sh --serial 192.168.1.10:5555
#   ./install-amd-root.sh --tarball ./libnb-amd-v0.2.0.tar.gz --no-reboot
#
# What it does, in order:
#
#   1. gets a ROOT shell on the device (adb root, or su)
#   2. mounts /system read-write, and CHECKS that it really is writable
#   3. copies the shim, the binfmt runner, the guest cpuinfo, the binfmt
#      registration strings and the init script into /system
#   4. points ro.dalvik.vm.native.bridge at libnb.so
#   5. reboots, captures the shim's boot log, and prints the patch summary
#   6. runs the bundle's verify.sh, which compares every patch site in the
#      FILE on disk against the same site in the zygote's MEMORY
#
# Steps 5 and 6 are the point of this script.  A translator that refuses a
# non-Intel CPU says exactly one thing -- "Initialize library ... failed" --
# and stops.  Without the patch summary and the file-vs-memory comparison you
# cannot tell "the vendor gate is still there" from "the shim never ran", and
# the two look identical from the outside.
#
# The Intel translator itself is NOT in the bundle: it is Intel's, and it is
# proprietary.  The script checks the device's own copy by digest and refuses
# to continue if it is not the build this shim's patch table was written for.
#
# usage: ./install-amd-root.sh [--serial SERIAL] [--tarball PATH] [--url URL]
#                              [--no-reboot] [--no-verify] [--keep-rw] [--work DIR]
set -euo pipefail

RELEASE_URL="https://github.com/SGNight/libnb/releases/download/v0.2.0/libnb-amd-v0.2.0.tar.gz"
RELEASE_SHA="1f7e4b1a0e58e68b73d15521923b0d28b4c2a1b0a704d901061d2988b106b559"
DONOR_SHA="a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$PWD/libnb-amd-install"

SERIAL="${ADB_SERIAL:-${ANDROID_SERIAL:-}}"
TARBALL=""
REBOOT=1
VERIFY=1
KEEP_RW=0

info() { printf '== %s\n' "$*"; }
ok()   { printf 'ok  %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --serial)  SERIAL=$2; shift 2 ;;
        --tarball) TARBALL=$2; shift 2 ;;
        --url)     RELEASE_URL=$2; shift 2 ;;
        --work)    WORK=$2; shift 2 ;;
        --no-reboot) REBOOT=0; shift ;;
        --no-verify) VERIFY=0; shift ;;
        --keep-rw) KEEP_RW=1; shift ;;
        -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

# --- the payload -------------------------------------------------------------

command -v adb >/dev/null 2>&1 || die "adb is not on this host (PATH) -- install the platform-tools first"

if [ -z "$TARBALL" ]; then
    # A tarball next to this script wins: that is the hand-over case, and it
    # works on a machine with no internet.
    for cand in "$HERE/libnb-amd-v0.2.0.tar.gz" "$PWD/libnb-amd-v0.2.0.tar.gz"; do
        if [ -f "$cand" ]; then
            TARBALL="$cand"
            break
        fi
    done
fi

mkdir -p "$WORK"

if [ -n "$TARBALL" ]; then
    info "using the bundle $TARBALL"
    [ -f "$TARBALL" ] || die "$TARBALL is not there"
    cp -f "$TARBALL" "$WORK/bundle.tar.gz"
else
    info "downloading the bundle"
    info "  $RELEASE_URL"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "$WORK/bundle.tar.gz" "$RELEASE_URL" ||
            die "the download failed -- is this machine online?"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$WORK/bundle.tar.gz" "$RELEASE_URL" ||
            die "the download failed -- is this machine online?"
    else
        die "neither curl nor wget is on this host -- hand the tarball over instead"
    fi
fi

info "checking the bundle's digest"
GOT_SHA=$(sha256sum "$WORK/bundle.tar.gz" | awk '{print $1}')
if [ "$GOT_SHA" != "$RELEASE_SHA" ]; then
    die "the bundle is not the one this script was written for
     expected sha256 $RELEASE_SHA
     got            $GOT_SHA"
fi
ok "sha256 $GOT_SHA"

rm -rf "$WORK/bundle"
mkdir -p "$WORK/bundle"
tar -xzf "$WORK/bundle.tar.gz" -C "$WORK/bundle" --strip-components=1
[ -f "$WORK/bundle/lib/libnb.so" ] || die "the bundle has no lib/libnb.so in it"

# The init script is NOT in the bundle: it belongs to the port's own device
# recipe, and a foreign Android does not have it.  It is what registers the
# arm64 executables with binfmt_misc, so it goes in here.
cat > "$WORK/bundle/etc-init-libnb.rc" <<'RC'
# Native bridge exec path for libnb.so.
#
# The bridge is libnb.so: ART dlopen()s it, and it loads libhoudini.so and
# patches it in memory.  The binfmt entries below are registered for the SAME
# property, so they follow the bridge name.
#
# AOSP's own init.rc does not mount binfmt_misc, so the mount below is ours to
# do.
on early-init
    mount binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc

on property:ro.dalvik.vm.native.bridge=libnb.so
    copy /etc/houdini/binfmt_misc/arm64_exe /proc/sys/fs/binfmt_misc/register
    copy /etc/houdini/binfmt_misc/arm64_dyn /proc/sys/fs/binfmt_misc/register
RC

# --- the device --------------------------------------------------------------

[ -n "$SERIAL" ] || SERIAL=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
[ -n "$SERIAL" ] || die "no device: adb devices shows none, or pass --serial"
export ANDROID_SERIAL="$SERIAL"
export ADB_SERIAL="$SERIAL"

info "device $SERIAL"

# --- root, and WAIT for it ---------------------------------------------------
# `adb root` RESTARTS adbd.  A command sent before that finishes runs as the
# shell user and fails quietly -- and a "remount" that quietly did nothing
# leaves /system read-only, which is the one failure this script must not
# have.

ROOT_MODE=""

sh_root() {
    if [ "$ROOT_MODE" = "su" ]; then
        adb shell "su -c '$1'" </dev/null
    else
        adb shell "$1" </dev/null
    fi
}

ensure_root() {
    if adb shell 'id -u' </dev/null 2>/dev/null | tr -d '\r' | grep -q '^0$'; then
        ROOT_MODE="direct"
        return 0
    fi
    info "asking adbd for a root shell"
    adb root >/dev/null 2>&1 || true
    for _ in $(seq 1 15); do
        sleep 1
        if adb shell 'id -u' </dev/null 2>/dev/null | tr -d '\r' | grep -q '^0$'; then
            ROOT_MODE="direct"
            return 0
        fi
    done
    # adbd refused to become root (a user build).  su is the other way in.
    if adb shell 'su -c "id -u"' </dev/null 2>/dev/null | tr -d '\r' | grep -q '^0$'; then
        ROOT_MODE="su"
        return 0
    fi
    die "no root on the device: 'adb root' did not work and su is not available.
     On a userdebug build: run 'adb root', wait for it, then run this again."
}

ensure_root
adb wait-for-device
info "root shell: $ROOT_MODE"

# --- the device-side installer ----------------------------------------------
# It runs INSIDE the Android system, as root, where the mounts are.

cat > "$WORK/nb-install-device.sh" <<'DEVICE_SCRIPT'
#!/system/bin/sh
# The device half of install-amd-root.sh.  Runs as root inside the Android
# system: it makes /system writable, copies the files in, and points the
# bridge property at libnb.so.
#
# No "set -e": a failed test here is an ANSWER, not a crash.  Every step
# checks its own result.

DONOR_SHA=a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb
PAYLOAD=/data/local/tmp/nb-payload
BACKUP=/data/local/tmp/libnb-amd-backup

# "keep-rw" is the one thing the host passes down: whether /system has to go
# back to read-only at the end.
KEEP_RW=0
if [ "$1" = "keep-rw" ]; then
    KEEP_RW=1
fi

info() { printf '== %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "this has to run as root (uid $(id -u))"
[ -d "$PAYLOAD" ] || die "no payload at $PAYLOAD"

sha_of() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

# --- the translator has to be the stock one ----------------------------------

BRIDGE_SHA=$(sha_of /system/lib64/libhoudini.so)
[ -n "$BRIDGE_SHA" ] || die "there is no /system/lib64/libhoudini.so on this device.
     The shim has nothing to load, and there is no translator to patch."
if [ "$BRIDGE_SHA" != "$DONOR_SHA" ]; then
    die "the translator on this device is not the stock Intel Houdini 17 build
     expected sha256 $DONOR_SHA
     got            $BRIDGE_SHA
     The shim's byte checks would refuse every patch site, and the test would
     fail for a reason that has nothing to do with the CPU."
fi
info "the translator is the stock one (sha256 $BRIDGE_SHA)"

# --- /system has to be writable, and that has to be CHECKED ------------------

MOUNT_OPTS=$(awk '$2=="/system"{print $4; exit}' /proc/mounts 2>/dev/null)
MOUNT_SRC=$(awk '$2=="/system"{print $1; exit}' /proc/mounts 2>/dev/null)
MOUNT_OPTS=$(awk '$2=="/system"{print $4; exit}' /proc/mounts 2>/dev/null)

# /system is not always a mount point of its own: on a system-as-root image it
# lives on the root filesystem, and it is the ROOT mount that has to be
# remounted.  The mount that governs /system is the one that gets remounted,
# and it is the one that gets put back the way it was found.
SYS_MP="/system"
if [ -z "$MOUNT_OPTS" ]; then
    SYS_MP="/"
    MOUNT_SRC=$(awk '$2=="/"{print $1; exit}' /proc/mounts 2>/dev/null)
    MOUNT_OPTS=$(awk '$2=="/"{print $4; exit}' /proc/mounts 2>/dev/null)
fi
info "/system lives on $SYS_MP (${MOUNT_SRC:-?}, options ${MOUNT_OPTS:-?})"

sys_writable() {
    probe=/system/.libnb-write-test.$$
    if ( : > "$probe" ) 2>/dev/null; then
        rm -f "$probe" 2>/dev/null
        return 0
    fi
    return 1
}

remount_rw() {
    mount -o remount,rw "$SYS_MP" 2>/dev/null || true
    sys_writable && return 0
    [ "$SYS_MP" = "/system" ] || mount -o remount,rw / 2>/dev/null || true
    sys_writable && return 0
    # An image mounted through a loop device (this is how a Waydroid or a
    # system-as-root image mounts its /system): the backing device has to be
    # writable before /system can be.
    case "$MOUNT_SRC" in
        /dev/loop*|/dev/block/*)
            info "remounting the backing device $MOUNT_SRC"
            mount -o remount,rw "$MOUNT_SRC" 2>/dev/null || true
            mount -o remount,rw "$SYS_MP" 2>/dev/null || true
            sys_writable && return 0
            ;;
    esac
    return 1
}

if sys_writable; then
    info "/system is already writable"
elif remount_rw; then
    info "/system is writable now"
else
    info "the mount table:"
    cat /proc/mounts 2>/dev/null | grep -E ' / | /system ' || true
    die "/system cannot be made writable.
     On a system-as-root image the /system partition itself has to be
     writable, or the files have to go into the image before it is mounted."
fi

WAS_RO=0
case ",$MOUNT_OPTS," in
    *,ro,*) WAS_RO=1 ;;
esac

# --- back up what is there now ------------------------------------------------

info "backing up the current /system bits into $BACKUP"
mkdir -p "$BACKUP" 2>/dev/null || true
for pair in build.prop:/system/build.prop \
            init.libnb.rc:/system/etc/init/init.libnb.rc \
            init.houdini.rc:/system/etc/init/init.houdini.rc \
            libnb.so:/system/lib64/libnb.so \
            houdini64:/system/bin/houdini64 \
            cpuinfo.arm64.txt:/system/etc/houdini/cpuinfo.arm64.txt; do
    name=${pair%%:*}
    path=${pair#*:}
    if [ -f "$BACKUP/$name" ]; then
        continue
    fi
    if [ -f "$path" ]; then
        cp -f "$path" "$BACKUP/$name" 2>/dev/null || true
    fi
done

# --- does an init script already do the binfmt registration? -----------------
#
# The registration is PROPERTY-TRIGGERED, so a stock init.houdini.rc -- which
# triggers on ro.dalvik.vm.native.bridge=libhoudini.so -- never fires while
# the bridge is libnb.so.  There is no conflict with it and it is NOT touched.
#
# But an rc that ALREADY registers for libnb.so would collide with ours: the
# second "copy ... register" fails with "File exists" on every boot.  In that
# case ours is not installed, because theirs already does the job.
#
# Nothing is ever DELETED here: a stock init script belongs to the image.

BINFMT_RC=""
for rc in /system/etc/init/*.rc; do
    [ -f "$rc" ] || continue
    if grep -q 'binfmt_misc/register' "$rc" 2>/dev/null &&
       grep -q 'native.bridge=libnb\.so' "$rc" 2>/dev/null; then
        BINFMT_RC="$rc"
        break
    fi
done

# --- the files ----------------------------------------------------------------

install_file() {
    src=$1
    dst=$2
    mode=$3
    label=$4
    if [ ! -f "$src" ]; then
        die "the payload is missing $src"
    fi
    mkdir -p "$(dirname "$dst")" 2>/dev/null || true
    if ! cp -f "$src" "$dst" 2>/dev/null; then
        die "could not write $dst"
    fi
    chmod "$mode" "$dst" 2>/dev/null || true
    chown 0:0 "$dst" 2>/dev/null || true
    # The label: restorecon knows the right one for the path; chcon is the
    # fallback for a device whose policy has no entry for it.
    restorecon "$dst" 2>/dev/null || chcon "$label" "$dst" 2>/dev/null || true
    info "installed $dst"
}

install_file "$PAYLOAD/lib/libnb.so" /system/lib64/libnb.so 0644 u:object_r:system_lib_file:s0
install_file "$PAYLOAD/lib/houdini64" /system/bin/houdini64 0755 u:object_r:system_file:s0
install_file "$PAYLOAD/lib/cpuinfo.arm64.txt" /system/etc/houdini/cpuinfo.arm64.txt 0644 u:object_r:system_file:s0
install_file "$PAYLOAD/binfmt/arm64_exe" /system/etc/houdini/binfmt_misc/arm64_exe 0644 u:object_r:system_file:s0
install_file "$PAYLOAD/binfmt/arm64_dyn" /system/etc/houdini/binfmt_misc/arm64_dyn 0644 u:object_r:system_file:s0
if [ -n "$BINFMT_RC" ]; then
    info "$BINFMT_RC already registers the binfmt entries for libnb.so -- ours is not installed"
else
    install_file "$PAYLOAD/init.libnb.rc" /system/etc/init/init.libnb.rc 0644 u:object_r:system_file:s0
fi

# --- the bridge property ------------------------------------------------------

# Every file that sets the property is set to libnb.so, not just the first
# one: init reads them in a fixed order and the LAST one wins, so changing
# only /system/build.prop loses to a vendor or odm file that still says
# libndk_translation.so.
for f in /system/build.prop /system/etc/build.prop /system/etc/prop.default \
         /system_ext/build.prop /system_ext/etc/build.prop \
         /system/product/build.prop /system/product/etc/build.prop \
         /system/vendor/build.prop /system/vendor/etc/build.prop \
         /system/odm/build.prop /system/odm/etc/build.prop \
         /system/oem/build.prop /system/oem/etc/build.prop; do
    [ -f "$f" ] || continue
    if grep -q '^ro\.dalvik\.vm\.native\.bridge=' "$f" 2>/dev/null; then
        sed -i 's|^ro\.dalvik\.vm\.native\.bridge=.*|ro.dalvik.vm.native.bridge=libnb.so|' "$f"
        info "set the bridge property in $f"
    fi
done

if ! grep -q '^ro\.dalvik\.vm\.native\.bridge=libnb\.so$' /system/build.prop 2>/dev/null; then
    echo 'ro.dalvik.vm.native.bridge=libnb.so' >> /system/build.prop
    info "added the bridge property to /system/build.prop"
fi

if ! grep -q '^ro\.dalvik\.vm\.native\.bridge=libnb\.so$' /system/build.prop 2>/dev/null; then
    die "the bridge property in /system/build.prop did not take"
fi

# --- /system back to how it was ----------------------------------------------

if [ "$WAS_RO" = "1" ]; then
    sync
    mount -o remount,ro "$SYS_MP" 2>/dev/null || true
    info "$SYS_MP is read-only again"
elif [ "$KEEP_RW" != "1" ]; then
    info "$SYS_MP was writable before this script and stays writable"
fi

# --- what is on the device now ------------------------------------------------

info "state on the device"
for f in /system/lib64/libhoudini.so /system/lib64/libnb.so /system/bin/houdini64; do
    if [ -f "$f" ]; then
        sha256sum "$f"
    else
        echo "  (absent)  $f"
    fi
done
grep -n 'native.bridge' /system/build.prop 2>/dev/null || true
exit 0
DEVICE_SCRIPT

# --- push and run ------------------------------------------------------------

info "pushing the payload"
adb push "$WORK/bundle/lib/libnb.so" /data/local/tmp/libnb.so >/dev/null
adb push "$WORK/bundle/lib/houdini64" /data/local/tmp/houdini64 >/dev/null
adb push "$WORK/bundle/lib/cpuinfo.arm64.txt" /data/local/tmp/cpuinfo.arm64.txt >/dev/null
adb push "$WORK/bundle/binfmt/arm64_exe" /data/local/tmp/arm64_exe >/dev/null
adb push "$WORK/bundle/binfmt/arm64_dyn" /data/local/tmp/arm64_dyn >/dev/null
adb push "$WORK/bundle/etc-init-libnb.rc" /data/local/tmp/init.libnb.rc >/dev/null
adb push "$WORK/nb-install-device.sh" /data/local/tmp/nb-install-device.sh >/dev/null

sh_root "mkdir -p /data/local/tmp/nb-payload/lib /data/local/tmp/nb-payload/binfmt"
sh_root "cp -f /data/local/tmp/libnb.so /data/local/tmp/nb-payload/lib/libnb.so"
sh_root "cp -f /data/local/tmp/houdini64 /data/local/tmp/nb-payload/lib/houdini64"
sh_root "cp -f /data/local/tmp/cpuinfo.arm64.txt /data/local/tmp/nb-payload/lib/cpuinfo.arm64.txt"
sh_root "cp -f /data/local/tmp/arm64_exe /data/local/tmp/nb-payload/binfmt/arm64_exe"
sh_root "cp -f /data/local/tmp/arm64_dyn /data/local/tmp/nb-payload/binfmt/arm64_dyn"
sh_root "cp -f /data/local/tmp/init.libnb.rc /data/local/tmp/nb-payload/init.libnb.rc"

info "installing"
DEVICE_ARGS=""
[ "$KEEP_RW" = "1" ] && DEVICE_ARGS=" keep-rw"
sh_root "sh /data/local/tmp/nb-install-device.sh$DEVICE_ARGS"

# --- the boot-time log --------------------------------------------------------
# The shim logs its patch summary from its constructor, which runs while the
# ZYGOTE starts -- at boot.  The device's own logcat buffer rolls over within
# a couple of minutes, so the summary is gone by the time a human looks.  It
# is captured HERE, on the host, across the reboot.

LOGFILE="$WORK/logs/libnb-boot.log"
CAP_PID=""

capture_boot_log() {
    mkdir -p "$WORK/logs"
    : > "$LOGFILE"
    if ! command -v setsid >/dev/null 2>&1; then
        warn "setsid is not on this host -- the boot log cannot be captured"
        return 0
    fi
    setsid bash -c 'while :; do timeout 900 adb logcat -b all -v threadtime libnb:I "*:S"; sleep 2; done' \
        >> "$LOGFILE" 2>/dev/null &
    CAP_PID=$!
    info "capturing the shim's boot log into $LOGFILE"
}

stop_boot_log() {
    [ -n "$CAP_PID" ] || return 0
    kill -TERM -"$CAP_PID" 2>/dev/null || true
    CAP_PID=""
}

# A script that is interrupted must not leave a "while :" logcat loop running
# on this host for the next hour.
trap stop_boot_log EXIT INT TERM

wait_for_boot() {
    for _ in $(seq 1 60); do
        sleep 5
        bc=$(adb shell 'getprop sys.boot_completed' </dev/null 2>/dev/null | tr -d '\r' || true)
        [ "$bc" = "1" ] && return 0
    done
    return 1
}

if [ "$REBOOT" = "1" ]; then
    capture_boot_log
    info "rebooting -- the bridge property is read at boot"
    adb reboot
    adb wait-for-device
    if wait_for_boot; then
        ok "the device is up"
    else
        warn "the device did not report sys.boot_completed within 5 minutes"
    fi
    sleep 10
    stop_boot_log

    info "the shim's boot log"
    if grep -q 'patch summary' "$LOGFILE" 2>/dev/null; then
        grep -E 'real bridge|bridge build id|patch summary|pool_b_count' "$LOGFILE" | tail -8
    else
        warn "the patch summary is not in the captured log either -- see $LOGFILE"
    fi
else
    info "no reboot -- the bridge property is only read at boot, so run:"
    echo "   adb reboot && $WORK/bundle/verify.sh --serial $SERIAL"
fi

# --- the proof ----------------------------------------------------------------

if [ "$VERIFY" = "1" ]; then
    info "the file-vs-memory comparison"
    if [ "$REBOOT" = "1" ]; then
        if "$WORK/bundle/verify.sh" --serial "$SERIAL"; then
            ok "the patch is live in memory only -- the vendor gate is neutralised"
        else
            warn "verify.sh did not pass -- the shim's log is in $WORK/bundle/logs-libnb.txt"
        fi
    fi
fi

# --- what to send back --------------------------------------------------------

info "send this back"
echo "   $WORK"
echo "   it holds the bundle, the boot log with the patch summary, and"
echo "   the logs-libnb.txt the verification wrote."
