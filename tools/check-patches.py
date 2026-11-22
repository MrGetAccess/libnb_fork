#!/usr/bin/env python3
"""Check that the patch table matches the libhoudini.so that ships.

    tools/check-patches.py [blob] [patch-table.cpp]

Why this is a build step and not a habit:

libnb patches libhoudini.so in memory, and it does so at addresses that belong
to ONE Intel build.  If Intel ships a new blob, those addresses move and the
shim's byte checks fail -- which is safe, but it means the image would ship a
bridge that nobody patched: the pool-B deadlock comes back and every game
freezes, with no visible cause.

So the build checks the OTHER direction as well: every site in the table must
still hold the byte the table says the unpatched build has there.  A new Intel
blob fails here, at build time, with a message that says what to do.

The check also verifies the GNU build id of the blob against the one the table
was derived from.

Defaults are the layout of a tree where the blob comes from
https://github.com/SGNight/vendor_intel_proprietary_houdini :
    <tree>/vendor/houdini/lib64/libhoudini.so
Pass both arguments to check a blob from somewhere else.
"""
import hashlib
import os
import re
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)

# {0x291357, 0x01, 0x10, "pool_b_reset",
SITE_RE = re.compile(
    r'\{\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*,\s*"([^"]+)"',
    re.S)
BUILD_ID_RE = re.compile(r'BridgeBuildId\(\)\s*\{\s*return\s*"([0-9a-f]+)"', re.S)

NT_GNU_BUILD_ID = 3


def default_blob():
    """The blob of the translator tree, found next to this repo.

    The translator repo (https://github.com/SGNight/vendor_intel_proprietary_houdini)
    can sit in a few places in a tree -- as a sibling of this repo, or under
    vendor/ -- so a few layouts are tried before giving up.
    """
    rels = (
        '../houdini/lib64/libhoudini.so',              # sibling
        '../../houdini/lib64/libhoudini.so',
        '../vendor/houdini/lib64/libhoudini.so',        # vendor/houdini
        '../../vendor/houdini/lib64/libhoudini.so',
        '../../../vendor/houdini/lib64/libhoudini.so',
    )
    for rel in rels:
        path = os.path.normpath(os.path.join(REPO, rel))
        if os.path.exists(path):
            return path
    return None


def default_table():
    """The one patch table this repo ships."""
    import glob
    tables = sorted(glob.glob(os.path.join(REPO, 'src', 'houdini_*_patches.cpp')))
    return tables[0] if len(tables) == 1 else None


def elf_build_id(data):
    """The GNU build id of an ELF64 little-endian object, as a hex string."""
    if len(data) < 64 or data[:4] != b'\x7fELF':
        return ''
    e_phoff, = struct.unpack_from('<Q', data, 32)
    e_phentsize, e_phnum = struct.unpack_from('<HH', data, 54)
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if off + 56 > len(data):
            break
        p_type, = struct.unpack_from('<I', data, off)
        if p_type != 4:  # PT_NOTE
            continue
        p_offset, p_filesz = struct.unpack_from('<QQ', data, off + 8)
        note = data[p_offset:p_offset + p_filesz]
        pos = 0
        while pos + 12 <= len(note):
            namesz, descsz, ntype = struct.unpack_from('<III', note, pos)
            name = note[pos + 12:pos + 12 + namesz]
            desc = note[pos + 12 + namesz:pos + 12 + namesz + descsz]
            if ntype == NT_GNU_BUILD_ID and name.startswith(b'GNU'):
                return desc.hex()
            pos += 12 + ((namesz + 3) & ~3) + ((descsz + 3) & ~3)
    return ''


def main():
    blob = sys.argv[1] if len(sys.argv) > 1 else default_blob()
    table = sys.argv[2] if len(sys.argv) > 2 else default_table()

    if not blob:
        print('!! no libhoudini.so given and none found in the vendor tree.\n'
              '   usage: check-patches.py <libhoudini.so> [<patch-table.cpp>]',
              file=sys.stderr)
        return 1
    if not table:
        print('!! no patch table given and src/houdini_*_patches.cpp is not unique',
              file=sys.stderr)
        return 1

    try:
        data = open(blob, 'rb').read()
        src = open(table).read()
    except OSError as e:
        print(f'!! cannot read {e.filename}: {e.strerror}', file=sys.stderr)
        return 1

    sites = SITE_RE.findall(src)
    if not sites:
        print(f'!! no patch sites found in {table} -- the table format changed, '
              f'this check needs updating', file=sys.stderr)
        return 1

    m = BUILD_ID_RE.search(src)
    want_id = m.group(1) if m else ''
    have_id = elf_build_id(data)

    print(f'==> libhoudini.so  {blob}')
    print(f'    sha256         {hashlib.sha256(data).hexdigest()}')
    print(f'    build id       {have_id or "(none)"}')
    if want_id and have_id and want_id != have_id:
        print(f'!! the patch table is for build id {want_id}, the blob is {have_id}.\n'
              f'   A new Intel blob needs a new table: re-run the analysis that\n'
              f'   produced {table} against the new blob, then update it.',
              file=sys.stderr)
        return 1

    bad = 0
    for off, expect, replace, name in sites:
        o = int(off, 16)
        e = int(expect, 16)
        r = int(replace, 16)
        if o >= len(data):
            print(f'!! {name}: vaddr {off} is past the end of the blob', file=sys.stderr)
            bad += 1
            continue
        got = data[o]
        if got == e:
            print(f'  ok      {name:<14} {off} holds {expect} (the unpatched build)')
        elif got == r:
            print(f'  WARN    {name:<14} {off} already holds {replace} -- the blob is '
                  f'PATCHED; it must ship the unpatched stock blob, libnb does '
                  f'the patching at run time')
            bad += 1
        else:
            print(f'!! {name:<14} {off} holds 0x{got:02x}, the table says 0x{e:02x} '
                  f'-- this is a different build, the patch table has to be redone',
                  file=sys.stderr)
            bad += 1

    if bad:
        print(f'\n!! {bad} of {len(sites)} patch sites do not match the blob that ships.',
              file=sys.stderr)
        return 1

    print(f'  ok      all {len(sites)} patch sites match the blob that ships')
    return 0


if __name__ == '__main__':
    sys.exit(main())
