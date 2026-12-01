# libnb v0.3.0 — the gate is four bytes

Intel's Houdini translator refuses to run unless the CPU says
`"GenuineIntel"`. This release takes that check out: the native bridge
(`libnb.so`) patches 4 bytes of the translator **in memory** — the file on
disk keeps Intel's bytes — so the translator runs on an AMD CPU.

v0.2.0 took the same check out with **24 bytes** at 12 sites. This release
takes it out with **4 bytes** at 4 sites: the guard of each vendor compare is
flipped to an unconditional jump, so the compare never runs. The instruction
lengths and the displacements stay as Intel left them, and what is skipped is
the block Intel's own success path already runs.

## Changes since v0.2.0

* **The vendor gate: 24 bytes at 12 sites → 4 bytes at 4 sites.** Each of the
  four guards (`0x291d91`, `0x292b67`, `0x445ba3`, `0x4947af`) is one
  byte: `0x76 → 0xeb` on the first three, `0x74 → 0xeb` on the fourth. The
  three pool and ring patches are untouched, so the table went from 27 sites
  to 7 — `verify.sh` now expects 7/7, not 27/27.
* **The CPU-feature chain was read to the end**, and it cannot fail on AMD:
  the feature library is a feature engine and not a second vendor check, and
  none of the 78 demanded feature ids is fatal. It honours `INTEL_ISA_DISABLE`.
* **The patch is measured on a running device now.** On the Intel port the
  shim's own summary reads `patch summary: 7 applied, 0 already present, 0
  failed, 7/7 verified live`, and the bytes read out of the **running
  zygote's** mapped translator are the four guards at `0xeb` while the four
  bytes the old 24-byte table would have written still read Intel's
  (`0x43`, `0x8e`, `0x16`, `0x15`). An arm64 game (Angry Birds 2) ran on
  it, and the translator's deadlock signature was 0.
* **The release notes say what is not proven** — see the last section, which
  grew: the vendor gate was never the AMD box's blocker.

## Use it

The one-liner, if you just want it installed:

```sh
curl -fLO https://github.com/SGNight/libnb/releases/download/v0.3.0/install-amd-root.sh
chmod +x install-amd-root.sh
./install-amd-root.sh     # root, remount /system, install, reboot, verify
```

Or from the bundle:

```sh
tar xzf libnb-amd-v0.3.0.tar.gz
cd libnb-amd-v0.3.0
./install.sh        # install and reboot
./verify.sh         # expect 7/7
./collect-logs.sh   # if it fails, send the tarball back
./rollback.sh       # undo
```

`AMD-HANDOFF.md` is the long version: what the blocker is, the patch sites
down to the instruction bytes, and what to do with each result. It is written
for an agent working on the AMD machine on its own.

## In the bundle

`lib/libnb.so` (the fix), `lib/houdini64`, `lib/cpuinfo.arm64.txt`,
`binfmt/arm64_{exe,dyn}`, `patch-sites.txt`, the four scripts and
`SHA256SUMS`. Binaries only — no source.

Intel's `libhoudini.so` is not included: it is proprietary and already on the
device, and the installer checks the device's copy against the stock digest.

## Not proven

**This has never run on AMD hardware.** The patch is proven to land in memory
and to be inert on Intel; whether the translator then works on AMD is the point
of the test. Bare metal only (the translator refuses to run under a
hypervisor), and the CPU needs BMI1 and BMI2.

And the thing to know before the test: on the AMD box the translator already
fails to initialise **with the vendor gate removed** —
`Initialize library(version: 17.0.0_z.39885.g RELEASE)... failed(0x00010002)`.
So the gate was never the blocker there, and what does fail is still unknown.
The gate reduction buys a smaller, more honest patch; it is not a fix for
`0x00010002`.
