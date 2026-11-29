#!/bin/bash
# make-bundle.sh -- assemble the hot-swap bundle.
#
# The bundle is what a tester receives: the shim, the files it needs, the
# scripts that install and check it, and the documentation that says what it
# is for.  It is a directory that becomes a tarball.
#
# The Intel translator is NOT in the bundle by default: it is Intel's
# proprietary binary, it is already on the device, and the installer checks
# its digest anyway.  --with-blob puts it in for a private hand-off.
#
# usage:
#   release/make-bundle.sh [--port DIR] [--out DIR] [--version V] [--with-blob]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HERE")"

VERSION=v0.2.0
OUT=""
PORT=""
WITH_BLOB=0

while [ $# -gt 0 ]; do
    case "$1" in
        --port) PORT=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --version) VERSION=$2; shift 2 ;;
        --with-blob) WITH_BLOB=1; shift ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

info() { printf '== %s\n' "$*"; }
die()  { printf '!! %s\n' "$*" >&2; exit 1; }

# The port tree: the libnb repo lives inside it, five levels down
# (libnb -> aopc -> device -> aopc -> android_17 -> the port tree).
[ -n "$PORT" ] || PORT="$(cd "$REPO/../../../../.." && pwd)"
# The bundles land NEXT TO the port tree, not inside it: the port tree is a
# git repository, and a tarball and a staging directory inside it are files
# nobody wants in a commit.
[ -n "$OUT" ] || OUT="$PORT/../libnb-releases"

[ -d "$PORT" ] || die "$PORT is not a directory (--port)"

PRODUCT=aopc
LIBNB_SO=${LIBNB_SO:-$PORT/android_17/out/target/product/$PRODUCT/system/lib64/libnb.so}
HOUDINI_DIR=$PORT/android_17/device/aopc/aopc/houdini
DONOR=${DONOR:-/run/media/lenovo/Dev/libhoudini/lib64/libhoudini.so}
ANALYSIS=$PORT/docs/libhoudini/10-cpu-vendor-gate.md

[ -f "$LIBNB_SO" ] || die "$LIBNB_SO is not there -- build it first (m libnb)"
[ -f "$HOUDINI_DIR/bin/houdini64" ] || die "$HOUDINI_DIR/bin/houdini64 is not there"
[ -f "$HOUDINI_DIR/etc/houdini/cpuinfo.arm64.txt" ] || die "the guest cpuinfo is not there"

# The binfmt runner has to load the translator through the shim.
python3 "$REPO/tools/patch-houdini64-bridge.py" --check "$HOUDINI_DIR/bin/houdini64" >/dev/null \
    || die "the binfmt runner does not load the bridge through libnb.so -- run tools/patch-houdini64-bridge.py on it first"

STAGE="$OUT/libnb-amd-$VERSION"
rm -rf "$STAGE"
mkdir -p "$STAGE/lib" "$STAGE/binfmt" "$STAGE/src" "$STAGE/docs"

info "assembling $STAGE"

# --- the scripts and the docs -------------------------------------------------
cp "$HERE/install.sh" "$HERE/rollback.sh" "$HERE/verify.sh" "$HERE/collect-logs.sh" "$STAGE/"
cp "$HERE/README.md" "$STAGE/README.md"
cp "$HERE/RELEASE-NOTES.md" "$STAGE/RELEASE-NOTES.md"
cp "$HERE/PORTING.md" "$STAGE/docs/PORTING.md"
chmod +x "$STAGE"/*.sh

# --- the payload --------------------------------------------------------------
cp "$LIBNB_SO" "$STAGE/lib/libnb.so"
cp "$HOUDINI_DIR/bin/houdini64" "$STAGE/lib/houdini64"
cp "$HOUDINI_DIR/etc/houdini/cpuinfo.arm64.txt" "$STAGE/lib/cpuinfo.arm64.txt"
for f in arm64_exe arm64_dyn; do
    cp "$HOUDINI_DIR/etc/houdini/binfmt_misc/$f" "$STAGE/binfmt/$f"
done

if [ "$WITH_BLOB" = "1" ]; then
    [ -f "$DONOR" ] || die "$DONOR is not there (the donor blob)"
    cp "$DONOR" "$STAGE/lib/libhoudini.so"
    info "the Intel blob is in the bundle -- this bundle is NOT for a public release"
else
    info "the Intel blob is NOT in the bundle (it is proprietary, and the device has it)"
fi

# --- the source, so the bundle can be read and rebuilt ------------------------
# The bundle's root IS the shim's source tree, with the payload added next to
# it.  The patch table therefore stays at src/houdini_*_patches.cpp, exactly
# where it is in the repo, and the script that reads the sites out of it
# cannot go looking in the wrong place.
for f in Android.bp CMakeLists.txt libnb.mk LICENSE; do
    cp "$REPO/$f" "$STAGE/$f"
done
cp -r "$REPO/src" "$REPO/include" "$REPO/test" "$REPO/tools" "$REPO/etc" "$REPO/sepolicy" "$STAGE/"
# The two documents that describe the shim live in docs/, because the bundle's
# own README.md is at the top and two files with one name is a trap.
cp "$REPO/README.md" "$STAGE/docs/libnb-README.md"
cp "$REPO/AGENTS.md" "$STAGE/docs/AGENTS.md"
rm -rf "$STAGE/src/.git"
# No Python caches in a bundle: they are build detritus, they are not the same
# on every machine, and they make the digest of the bundle meaningless.
find "$STAGE" -name '__pycache__' -type d -prune -exec rm -rf {} +
find "$STAGE" -name '*.pyc' -delete

# --- the analysis -------------------------------------------------------------
if [ -f "$ANALYSIS" ]; then
    cp "$ANALYSIS" "$STAGE/docs/cpu-vendor-gate.md"
else
    warn "$ANALYSIS is not there -- the bundle ships without the analysis"
fi

# --- the digests --------------------------------------------------------------
# SHA256SUMS covers everything in the bundle, so the tester can check that
# what arrived is what was sent.  The logs/ directory is left out: it is
# filled in by the scripts when they run, and its contents differ on every
# machine.
( cd "$STAGE" && find . -type f ! -name SHA256SUMS ! -path './logs/*' -print0 | sort -z \
    | xargs -0 sha256sum > SHA256SUMS )
info "SHA256SUMS covers $(wc -l < "$STAGE/SHA256SUMS") files"

rm -rf "$STAGE/logs"

TARBALL="$OUT/libnb-amd-$VERSION.tar.gz"
tar -czf "$TARBALL" -C "$OUT" "libnb-amd-$VERSION"
info "wrote $TARBALL"
ls -l "$TARBALL"
sha256sum "$TARBALL"
