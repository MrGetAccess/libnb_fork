#!/bin/bash
# make-bundle.sh -- assemble the hot-swap bundle.
#
# The bundle is what a tester receives: the binaries, the scripts that install
# and check them, and a readme.  NOTHING ELSE.  No source: the tester is
# hot-swapping files onto a device, not reading a program, and a bundle that
# carries the shim's source tree invites the reader to treat the source as
# the thing being tested instead of the binary.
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

VERSION=v0.3.0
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
TABLE=$REPO/src/houdini_17_39885_patches.cpp

[ -f "$LIBNB_SO" ] || die "$LIBNB_SO is not there -- build it first (m libnb)"
[ -f "$HOUDINI_DIR/bin/houdini64" ] || die "$HOUDINI_DIR/bin/houdini64 is not there"
[ -f "$HOUDINI_DIR/etc/houdini/cpuinfo.arm64.txt" ] || die "the guest cpuinfo is not there"
[ -f "$TABLE" ] || die "the patch table is not there ($TABLE)"

# The binfmt runner has to load the translator through the shim.
python3 "$REPO/tools/patch-houdini64-bridge.py" --check "$HOUDINI_DIR/bin/houdini64" >/dev/null \
    || die "the binfmt runner does not load the bridge through libnb.so -- run tools/patch-houdini64-bridge.py on it first"

STAGE="$OUT/libnb-amd-$VERSION"
rm -rf "$STAGE"
mkdir -p "$STAGE/lib" "$STAGE/binfmt"

info "assembling $STAGE"

# --- the scripts and the readme ------------------------------------------------
cp "$HERE/install.sh" "$HERE/rollback.sh" "$HERE/verify.sh" "$HERE/collect-logs.sh" "$STAGE/"
cp "$HERE/README.md" "$STAGE/README.md"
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

# --- the patch sites, as data -------------------------------------------------
# verify.sh has to know WHERE the patch goes, and the bundle carries no
# source.  So the table is exported as data: one line per site, the address,
# the stock byte and the patched byte.  The table in the repo stays the one
# source of truth; this file is generated from it and never edited by hand.
#
# "{0x291357, 0x01, 0x10, ...}"  ->  "0x291357 01 10"
grep -oE '\{[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+' "$TABLE" \
    | sed -E 's/\{[[:space:]]*//; s/[[:space:]]*,[[:space:]]*/ /g; s/0x([0-9a-fA-F]+)/0x\1 /g' \
    | awk '{print $1, substr($2,3), substr($3,3)}' > "$STAGE/patch-sites.txt"

SITES_IN_TABLE=$(grep -cE '^[[:space:]]*\{[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+[[:space:]]*,[[:space:]]*0x[0-9a-fA-F]+' "$TABLE" || true)
SITES_EXPORTED=$(grep -c . "$STAGE/patch-sites.txt" || true)
[ "$SITES_IN_TABLE" = "$SITES_EXPORTED" ] \
    || die "the table has $SITES_IN_TABLE sites but $SITES_EXPORTED were exported"
[ "$SITES_EXPORTED" -gt 0 ] || die "no patch sites in the table"
info "patch-sites.txt holds $SITES_EXPORTED sites"

# --- the digests --------------------------------------------------------------
# SHA256SUMS covers everything in the bundle, so the tester can check that
# what arrived is what was sent.  The logs/ directory is left out: it is
# filled in by the scripts when they run, and its contents differ on every
# machine.
( cd "$STAGE" && find . -type f ! -name SHA256SUMS ! -path './logs/*' -print0 | sort -z \
    | xargs -0 sha256sum > SHA256SUMS )
info "SHA256SUMS covers $(grep -c . "$STAGE/SHA256SUMS") files"

rm -rf "$STAGE/logs"

TARBALL="$OUT/libnb-amd-$VERSION.tar.gz"
tar -czf "$TARBALL" -C "$OUT" "libnb-amd-$VERSION"
info "wrote $TARBALL"
ls -l "$TARBALL"
sha256sum "$TARBALL"
