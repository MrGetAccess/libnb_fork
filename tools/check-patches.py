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
was derived from, and it resolves every vaddr through the blob's program
headers, so the check does not quietly assume that a vaddr is also a file
offset.

A site whose expected byte is the same as its replacement byte is refused:
the engine would read that as "already patched", write nothing, and report
success.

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


def program_headers(data):
    """The program headers of an ELF64 little-endian object.

    Each entry is (p_type, p_offset, p_vaddr, p_filesz, p_memsz).
    """
    if len(data) < 64 or data[:4] != b'\x7fELF':
        return []
    e_phoff, = struct.unpack_from('<Q', data, 32)
    e_phentsize, e_phnum = struct.unpack_from('<HH', data, 54)
    out = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if off + 56 > len(data):
            break
        p_type, = struct.unpack_from('<I', data, off)
        p_offset, p_vaddr, _p_paddr, p_filesz, p_memsz = struct.unpack_from('<QQQQQ', data, off + 8)
        out.append((p_type, p_offset, p_vaddr, p_filesz, p_memsz))
    return out


def vaddr_to_offset(phdrs, vaddr):
    """The file offset of a virtual address, or None if it is not in the file.

    The table gives VIRTUAL addresses.  In this image the first LOAD segment
    starts at vaddr 0, so a vaddr happens to be a file offset as well -- but
    that is a property of THIS blob, not of the format, and a new Intel build
    may not have it.  Resolving the address the way the loader does is what
    keeps this check honest.
    """
    for p_type, p_offset, p_vaddr, p_filesz, _p_memsz in phdrs:
        if p_type != 1:  # PT_LOAD
            continue
        if p_vaddr <= vaddr < p_vaddr + p_filesz:
            return p_offset + (vaddr - p_vaddr)
    return None


def elf_build_id(data):
    """The GNU build id of an ELF64 little-endian object, as a hex string."""
    for p_type, p_offset, _p_vaddr, p_filesz, _p_memsz in program_headers(data):
        if p_type != 4:  # PT_NOTE
            continue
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
    phdrs = program_headers(data)
    for off, expect, replace, name in sites:
        o = int(off, 16)
        e = int(expect, 16)
        r = int(replace, 16)
        if e == r:
            # The engine reads "the byte already carries the replacement" as
            # "already patched" and writes nothing.  A site whose expected byte
            # IS its replacement would therefore never be applied, and the
            # shim would report success while the patch did nothing.
            print(f'!! {name}: vaddr {off} has the same expected and replacement byte '
                  f'({expect}) -- the patch could never be applied',
                  file=sys.stderr)
            bad += 1
            continue
        foff = vaddr_to_offset(phdrs, o)
        if foff is None:
            print(f'!! {name}: vaddr {off} is in no loaded segment of the blob',
                  file=sys.stderr)
            bad += 1
            continue
        if foff >= len(data):
            print(f'!! {name}: vaddr {off} is past the end of the blob', file=sys.stderr)
            bad += 1
            continue
        got = data[foff]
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
