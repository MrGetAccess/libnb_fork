#!/usr/bin/env python3
"""Re-point the binfmt runner (houdini64) at the libnb shim.

/system/bin/houdini64 is the interpreter that binfmt_misc hands an arm64
binary to.  It LINKS the translator: libhoudini.so is its DT_NEEDED, and it
calls the translator's symbols directly.  It therefore never calls a libnb
callback, so a translator that is only patched when a callback arrives would
stay unpatched on the exec path.

The fix is one string in .dynstr: DT_NEEDED "libhoudini.so" becomes
"libnb.so".  libnb.so itself has the translator as its own DT_NEEDED, so the
loader still brings the very same translator in -- through libnb, whose
constructor patches the image before houdini64 runs a single instruction of
it.  The symbols houdini64 imports (s_0000xx) are not defined by libnb, so
they resolve to the translator as before.

The replacement is the same length ("libhoudini.so" + NUL is 13 bytes,
"libnb.so" + NUL + 3 NULs is 13 bytes), so no offset in the file moves and
nothing else has to be fixed up.

usage:
  patch-houdini64-bridge.py --in <houdini64> --out <houdini64> [--manifest <json>]
  patch-houdini64-bridge.py --check <houdini64>
"""
import argparse
import hashlib
import json
import os
import struct
import sys

OLD = "libhoudini.so"
NEW = "libnb.so"

SHT_DYNAMIC = 6
SHT_STRTAB = 3
DT_NEEDED = 1
DT_STRTAB = 5
DT_STRSZ = 10


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class Elf64:
    """Just enough ELF64 to read the dynamic section and .dynstr."""

    def __init__(self, data):
        self.data = data
        if data[:4] != b"\x7fELF":
            raise ValueError("not an ELF file")
        if data[4] != 2 or data[5] != 1:
            raise ValueError("not a little-endian 64-bit ELF")
        (self.e_shoff,) = struct.unpack_from("<Q", data, 0x28)
        (self.e_shentsize,) = struct.unpack_from("<H", data, 0x3A)
        (self.e_shnum,) = struct.unpack_from("<H", data, 0x3C)
        (self.e_shstrndx,) = struct.unpack_from("<H", data, 0x3E)
        self.sections = []
        for i in range(self.e_shnum):
            off = self.e_shoff + i * self.e_shentsize
            (name, stype, flags, addr, offset, size, link, info, align,
             entsize) = struct.unpack_from("<IIQQQQIIQQ", data, off)
            self.sections.append(dict(name=name, type=stype, offset=offset,
                                      size=size, link=link, entsize=entsize))

    def _sec(self, stype):
        for s in self.sections:
            if s["type"] == stype:
                return s
        return None

    def dynamic(self):
        """The DT_* entries of the dynamic section."""
        sec = self._sec(SHT_DYNAMIC)
        if sec is None:
            raise ValueError("no .dynamic section")
        out = []
        off = sec["offset"]
        end = off + sec["size"]
        while off < end:
            tag, val = struct.unpack_from("<qQ", self.data, off)
            if tag == 0:  # DT_NULL
                break
            out.append((tag, val))
            off += 16
        return out

    def dynstr(self):
        dyn = self.dynamic()
        strtab = None
        strsz = None
        for tag, val in dyn:
            if tag == DT_STRTAB:
                strtab = val
            elif tag == DT_STRSZ:
                strsz = val
        if strtab is None:
            raise ValueError("no DT_STRTAB")
        # DT_STRTAB is a virtual address; the file offset is the same here
        # because the first LOAD segment starts at vaddr 0 (checked below).
        return strtab, strsz

    def needed(self):
        """The DT_NEEDED strings, with the file offset of each string."""
        dyn = self.dynamic()
        strtab_addr, strsz = self.dynstr()
        # vaddr -> file offset, through the program headers
        segs = []
        (phoff,) = struct.unpack_from("<Q", self.data, 0x20)
        (phentsize,) = struct.unpack_from("<H", self.data, 0x36)
        (phnum,) = struct.unpack_from("<H", self.data, 0x38)
        for i in range(phnum):
            off = phoff + i * phentsize
            p_type, p_flags, p_offset, p_vaddr, _p_paddr, p_filesz, p_memsz, _al = \
                struct.unpack_from("<IIQQQQQQ", self.data, off)
            if p_type == 1:  # PT_LOAD
                segs.append((p_vaddr, p_offset, p_filesz))
        base = None
        for vaddr, offset, filesz in segs:
            if vaddr == 0:
                base = offset
                break
        if base is None:
            raise ValueError("no LOAD segment at vaddr 0")
        strtab_off = strtab_addr + base
        out = []
        for tag, val in dyn:
            if tag == DT_NEEDED:
                start = strtab_off + val
                end = self.data.index(b"\x00", start)
                out.append((self.data[start:end].decode("ascii"), start))
        return out, strtab_off, strsz


def patch(data):
    """Returns (new_data, old_offset, new_string, already_patched)."""
    elf = Elf64(data)
    needed, strtab_off, strsz = elf.needed()
    names = [n for n, _ in needed]
    if OLD not in names:
        if NEW in names:
            # already patched
            off = [o for n, o in needed if n == NEW][0]
            return data, off, NEW, True
        raise ValueError("%s is not a DT_NEEDED of this file (it has %s)" %
                         (OLD, ", ".join(names) or "none"))
    if names.count(OLD) != 1:
        raise ValueError("expected exactly one %s in the DT_NEEDED list, found %s"
                         % (OLD, ", ".join(names) or "none"))
    off = [o for n, o in needed if n == OLD][0]
    end = data.index(b"\x00", off)
    if end - off != len(OLD):
        raise ValueError("unexpected string length at %x" % off)
    new = bytearray(data)
    # The region is the string plus its NUL: it is replaced by the shorter
    # name plus NUL padding, so the file keeps its length and no offset in it
    # moves.
    region = len(OLD) + 1
    new[off:off + region] = NEW.encode("ascii") + b"\x00" * (region - len(NEW))
    return bytes(new), off, NEW, False


def check(path):
    data = open(path, "rb").read()
    elf = Elf64(data)
    needed, _, _ = elf.needed()
    names = [n for n, _ in needed]
    print("==> %s" % path)
    print("    sha256   %s" % sha256(data))
    print("    NEEDED   %s" % ", ".join(names))
    if NEW in names:
        print("  ok      the binfmt runner loads the bridge through %s" % NEW)
        return 0
    if OLD in names:
        print("  FAIL    the binfmt runner still links %s directly: the exec path"
              % OLD)
        print("          would run the translator WITHOUT libnb's patch")
        return 1
    print("  FAIL    no native bridge in the DT_NEEDED list")
    return 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--in", dest="inp")
    ap.add_argument("--out", dest="out")
    ap.add_argument("--manifest")
    ap.add_argument("--check", dest="check_path")
    args = ap.parse_args()

    if args.check_path:
        return check(args.check_path)

    if not args.inp or not args.out:
        ap.error("--in and --out are required")

    data = open(args.inp, "rb").read()
    new, off, name, already = patch(data)
    if already:
        print("already patched (%s)" % name)
        new = data
    else:
        print("patched the DT_NEEDED string at file offset 0x%x: %s -> %s"
              % (off, OLD, NEW))

    # The result has to be a valid ELF with the expected DT_NEEDED.
    elf = Elf64(new)
    needed, _, _ = elf.needed()
    names = [n for n, _ in needed]
    if NEW not in names:
        print("!! the patched file does not have %s in its DT_NEEDED" % NEW)
        return 1
    print("    NEEDED  %s" % ", ".join(names))
    print("    sha256  %s" % sha256(new))

    outdir = os.path.dirname(os.path.abspath(args.out))
    if outdir:
        os.makedirs(outdir, exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(new)
    print("    wrote   %s" % args.out)

    if args.manifest:
        manifest = {
            "file": os.path.basename(args.out),
            "sha256": sha256(new),
            "source_sha256": sha256(data),
            "change": "DT_NEEDED %s -> %s" % (OLD, NEW),
            "reason": "the binfmt runner links the translator directly; through "
                      "libnb it gets the translator that libnb patches in memory",
        }
        with open(args.manifest, "w") as f:
            json.dump(manifest, f, indent=2)
            f.write("\n")
        print("    wrote   %s" % args.manifest)
    return 0


if __name__ == "__main__":
    sys.exit(main())
