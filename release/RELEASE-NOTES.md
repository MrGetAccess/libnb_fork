# libnb v0.2.0 — the AMD vendor gate

## What this is

`libnb` is the native bridge ART loads on an x86_64 Android 17 device that
runs ARM64 apps through Intel Houdini. It loads the real translator
(`libhoudini.so`), patches **27 bytes of it in memory**, and forwards every ART
callback to it.

The Intel translator refuses to run on a CPU whose vendor string is not
`"GenuineIntel"`. **This release removes that refusal.**

## The change

24 of the 27 patched bytes are new. The translator compares the host CPU's
vendor against `"GenuineIntel"` in **four** places, and the binary contains no
`"AuthenticAMD"` at all — not as a constant, not as a string. There is no AMD
branch and no unknown-vendor branch: the blob knows one vendor.

Three of the four sites are wrapped in a counter whose threshold pair lives in
`.data` pre-initialised to 10, so the check fires on the **first** call and
not eventually; the fourth site's escape hatch (the caller's argument is
zero) is never used, because the only caller passes zero.

On a non-Intel CPU the four sites fail like this:

* the **CPU-feature library** returns without publishing its feature bitmap,
  and the two tier dispatchers above it **spin forever** — the translator
  hangs at init and never translates a block;
* the **translation dispatcher** reports an error and enters a trap that ends
  in a jump to itself;
* the two **pool initialisers** report an error and return early, leaving the
  pools uninitialised.

The patch writes the `rel32` of each of the twelve branches to **zero**:
`jnz $+0` jumps to the instruction immediately after it, which is exactly
where the not-taken path goes, so the branch becomes a no-op and the
comparison stops deciding anything. Only the non-zero displacement bytes are
written, so each branch costs two single-byte edits — 24 bytes for the whole
gate.

**On an Intel host the 24 bytes are inert**: the comparison already matches
there, so the branch was never taken, and the flags after the last `cmp` are
overwritten before anything reads them. Nothing about an Intel run changes.
That is measured on the port, not assumed.

Four alternatives were considered and rejected:

* flipping `jnz` to `jz` inverts the sense — on Intel the comparison IS
  equal, so `jz` would send the Intel host down the mismatch path;
* NOPping the leading `0F` leaves `85 <disp32>` behind, which decodes as
  `test eax, [rbp+disp32]`, a memory read at an address nobody controls;
* rewriting the `cmp` immediates to `"AuthenticAMD"` makes the patch
  vendor-specific — it would work on AMD and break the port on Intel;
* NOPping all six bytes of each `jnz` is the same effect in 72 bytes instead
  of 24.

## What else changed

Four fixes that came out of reviewing the shim before shipping it:

* **`check-patches.py` resolves the vaddr.** It compared the table's virtual
  addresses against file offsets, which only works because this blob's first
  LOAD segment starts at vaddr 0. It now goes through the program headers,
  the way the loader does.
* **`check-patches.py` refuses a site whose expected byte is its replacement
  byte.** The engine reads that as "already patched", writes nothing, and
  reports success — a patch that silently did nothing.
* **The shim publishes the bridge only after the patch has landed.** It used
  to publish the callback table pointer first, so a second thread could call
  into an *unpatched* translator. On a non-Intel host that is the difference
  between a running translator and the translator's own vendor check.
* **The device scripts no longer abort on a failed question.** `set -e` turns
  `test -f X && echo yes` on a file that is not there into a fatal error, so
  the installer used to die on its first "is this file there?" question. A
  query that finds nothing is an answer, not an error.

## How to check it

On the device:

```sh
./verify.sh
```

```
    ok       @0x291357  file=01 (stock blob)  memory=10 (patched)
    ok       @0x00291dc1  file=43 (stock blob)  memory=00 (patched)
    ...
    ok       @0x004947d8  file=04 (stock blob)  memory=00 (patched)
OK: libnb is the bridge and the patch is in memory only
```

The Intel blob on disk keeps Intel's bytes, and the running zygote's memory
holds the patched ones. That disagreement is the proof; the shim's log line
(`patch summary: 27 applied, 0 already present, 0 failed, 27/27 verified
live`) is the confirmation, and it is only in logcat's buffer for a couple of
minutes after the boot.

## What is NOT proven

**This has never run on AMD hardware.** The patch is proven to land in memory
and to be inert on Intel. Whether the translator then works on an AMD CPU is
what this bundle is being sent out to find out.

On AMD the translator takes Intel's code path. The patch does not make it
AMD-aware; it stops it from refusing to run. The translator then reads the
same CPUID leaves it reads on Intel. Most of them mean the same thing on a
modern AMD CPU, and the translator already queries the AMD-specific leaves
`0x80000001` and `0x80000008` and carries quirk handling for them, so this is
more likely to work than not — but a feature bit that means something
different on AMD could still select an optimisation that is wrong there.

Two host requirements the translator itself imposes:

* **no hypervisor** — the feature library refuses to run when CPUID leaf 1
  ECX bit 30 is set, so this has to be bare metal, not a VM;
* **BMI1 and BMI2 present, SGX / HLE / RTM absent** — every AMD CPU of the
  last decade has the first two and none of the other three.

## The commit

The shim's source for this release is the tag **`v0.2.0`** in
<https://github.com/SGNight/libnb> (branch `feature/amd-cpu-vendor-gate`).
The hot-swap bundle is attached to this release as
`libnb-amd-v0.2.0.tar.gz`.
