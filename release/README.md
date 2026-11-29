# libnb — AMD hot-swap bundle

`libnb` is the native bridge ART loads on an x86_64 Android 17 device that
runs ARM64 apps through Intel Houdini. It loads the real translator
(`libhoudini.so`), patches **27 bytes of it in memory**, and forwards every ART
callback to it.

```
ART ──dlopen("libnb.so")──▶ libnb ──dlopen("libhoudini.so")──▶ libhoudini.so
                              │                                 (patched here)
                              └── forwards NativeBridgeItf ─────────┘
```

**This bundle is the AMD build of that shim.** Intel's translator refuses to
run on a CPU that does not say `"GenuineIntel"`, and 24 of these 27 bytes are
what removes that refusal. On an Intel host they change nothing at all.

The Intel blob ships **unmodified**. The patch lives in source, next to a
table that says what each byte does, and the shim checks the byte before it
writes it — so a blob that is not the one the table was written for is
detected and left alone, with a line in logcat saying so.

---

## What you need

* An **AMD** x86_64 machine running the port (the same Android 17 image this
  was built for).
* `adb` on the host, connected to the device.
* Root on the device (`adb root` — the installer asks for it).

You do **not** need to rebuild the image. The bundle hot-swaps the files into
a running `/system` and changes one property.

## What you get

```
libnb-amd-v0.2.0/
├── install.sh              hot-swap the shim onto the device
├── rollback.sh             put everything back
├── verify.sh               prove the patch is live IN MEMORY
├── collect-logs.sh         gather everything needed to diagnose a failure
├── SHA256SUMS              digests of every file in the bundle
├── RELEASE-NOTES.md        what changed in this release
├── lib/
│   ├── libnb.so            the shim (64-bit)  <-- the point of the bundle
│   ├── houdini64           the binfmt runner, loading through libnb.so
│   └── cpuinfo.arm64.txt   the CPU identity the translator serves to the guest
├── binfmt/
│   ├── arm64_exe           the binfmt registration strings
│   └── arm64_dyn
├── src/                    the shim's source at this release
└── docs/
    ├── cpu-vendor-gate.md  the full analysis of the vendor gate
    └── PORTING.md          how to add the shim to your own tree
```

**The Intel translator (`libhoudini.so`) is deliberately not in this bundle.**
It is Intel's proprietary binary and it is already on the device. The
installer checks the device's copy against the expected digest and refuses to
continue if it is not the stock build:

```
sha256  a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb
build id 2747b95bd407148e139ca403d595f9f954561741
```

If your device does not have it, get it from
<https://github.com/SGNight/vendor_intel_proprietary_houdini> and drop it in
`lib/` before running `install.sh` — the installer will then install it too.

## Install

```sh
tar xzf libnb-amd-v0.2.0.tar.gz
cd libnb-amd-v0.2.0
./install.sh
```

The installer:

1. checks that it can get a root shell and that `/system` is writable;
2. backs up the files it is about to replace into
   `/data/local/tmp/libnb-amd-backup`;
3. writes `/system/lib64/libnb.so`, `/system/bin/houdini64`,
   `/system/etc/houdini/cpuinfo.arm64.txt` and the binfmt strings;
4. sets `ro.dalvik.vm.native.bridge=libnb.so` in `/system/build.prop`, and
   follows the bridge name in the init script that registers the binfmt
   entries;
5. puts `/system` back read-only and reboots.

It checks the **result** of every step, not just the exit status: a `sed`
that matched nothing still exits 0, and a remount that silently failed leaves
`/system` writable for the rest of the session.

## Verify

After the reboot:

```sh
./verify.sh
```

It prints, for each of the 27 patch sites, the byte in the **file** and the
byte in the **running zygote's memory**:

```
    ok       @0x291357  file=01 (stock blob)  memory=10 (patched)
    ok       @0x291dc1  file=43 (stock blob)  memory=00 (patched)
    ...
    ok       @0x4947d8  file=04 (stock blob)  memory=00 (patched)
OK: libnb is the bridge and the patch is in memory only
```

Both halves matter. The file holding the patched bytes would mean the blob
was patched on disk (Intel's bytes are supposed to survive); the memory
holding the stock bytes would mean the shim did not run.

**The shim's own log is a bonus, not the evidence.** It writes its patch
summary from its constructor, which runs while the zygote starts — at boot.
logcat's main buffer on this device is 256 KiB and the boot fills it within a
couple of minutes, so by the time a human runs `verify.sh` the summary is
usually gone. `verify.sh` says so when it cannot find it, and the
file-vs-memory comparison above is what proves the patch is live.

If you want the summary, run `verify.sh` right after the boot:

```sh
adb logcat -b all -d -s libnb
```

```
libnb: real bridge /system/lib64/libhoudini.so loaded, NativeBridgeItf version 8
libnb: bridge build id 2747b95bd407148e139ca403d595f9f954561741 (Intel Houdini 17.0.0_z.39885.g)
libnb: patch summary: 27 applied, 0 already present, 0 failed, 27/27 verified live
libnb: pool_b_count   = 0x0 (expected before initialize: 0x0)
```

The last line matters: `pool_b_count` must read `0x0`. If it reads `0x1`, the
translator sized its pools during `dlopen`, **before** the patch landed, and
the patched byte never governed the pool size — the pool-B deadlock is back.

## Test a game

Launch it **fullscreen and immersive**. The desktop shell presents apps in a
freeform window, and a game that measures its own screen sees a different
device in a 1612x907 window than in a 1920x1080 one:

```sh
adb shell settings put global policy_control 'immersive.full=*'
adb shell am start -n <package>/<activity> --windowingMode 1
```

What you are looking for:

* the game draws its first frame (no black screen, no frozen spinner);
* the frame rate is usable — the translator is doing the work, so it will not
  be native speed;
* more than one thread works (the pool-B patch gives 16 guest threads a
  workspace; without it the second thread spins forever).

## If it does not work

**Collect the logs and send them back.** This is the whole diagnosis:

```sh
./collect-logs.sh
```

It writes `logs/amd-test-<timestamp>.tar.gz` with the host `/proc/cpuinfo`
(the proof the CPU really was AMD), the shim's log, the translator's messages
from logcat, `dmesg`, the zygote's memory maps and the file digests.

## Roll back

```sh
./rollback.sh
```

It restores every file from the backup `install.sh` took, removes the shim,
puts the bridge property back and reboots.

## Known limits

Read these before you report a failure.

* **This has never been run on AMD hardware.** The patch is proven to land in
  memory and to be inert on Intel, but the translator's behaviour on an AMD
  CPU is not proven. That is what this bundle is for.
* **On AMD the translator takes Intel's code path.** The patch does not make
  the translator AMD-aware; it stops the translator from *refusing* to run.
  The translator then reads the same CPUID leaves it reads on Intel. Most of
  them mean the same thing on a modern AMD CPU, and the translator already
  queries the AMD-specific leaves `0x80000001` and `0x80000008` and has
  quirk handling for them — so this is more likely to work than not. But a
  feature bit that means something different on AMD could still select an
  optimisation that is wrong there. A crash, a hang or a wrong result are all
  possible outcomes.
* **A hypervisor must not be present.** The translator's feature library
  refuses to run when CPUID leaf 1 ECX bit 30 (the hypervisor bit) is set, so
  this must be bare metal, not a VM.
* **The translator wants BMI1 and BMI2**, and refuses to run on a CPU that
  has SGX, HLE or RTM. Every AMD CPU of the last decade has BMI1 and BMI2 and
  none of the other three.
* **The three non-vendor patches are still needed.** They are not optional:
  without them the second guest thread deadlocks and the game never draws a
  first frame.

## The three patches, in one paragraph each

**1 + 2 — the pool-B workspace deadlock.** Houdini translates guest code in a
*workspace* taken from a free-list bitmap. Pool A holds the translator's
worker threads; pool B holds the workspaces that **guest threads** execute
translated code in. The stock blob ships pool B = 1, hard-coded as the
immediate of two `movl $1, pool_b_count(%rip)` instructions. A guest thread
returns its workspace only when the **thread exits**, not when the translated
block finishes — so with one workspace, the second guest thread that needs one
spins forever in the raw `sched_yield` loop: no timeout, no abort, no
fallback. The app freezes with every core at 100 % and only a new process
clears it. Changing the immediate from 1 to 16 gives sixteen guest threads a
workspace each.

**3 — the shared-ring translation path.** For every translation request
Houdini decides between translating **inline** and handing the request to a
shared "contexts ring", gated by one global counter. The counter starts at 1,
and six direct stores plus one **indirect** writer raise it to 2. At 2 the
request goes to the ring consumer. But the ring only exists after the pool
initialiser has run, and that initialiser is only reached on the **eighth**
translation request of a context. If the counter reaches 2 first, the guest
thread takes the ring path, there is no ring, and the process spins in the
ring-empty wait forever: **the game never draws a first frame**. The
immediate of the compare is a sign-extended byte, so changing it from `02` to
`ff` compares against −1: the branch is taken only when the counter is
`>= 0xffffffff`, i.e. never. One byte, and it also covers the indirect
writer that a per-site patch cannot reach.

**4–27 — the `"GenuineIntel"` gate.** The translator compares the host CPU's
vendor string against `"GenuineIntel"` in **four** places, and the binary
contains no `"AuthenticAMD"` at all — no constant, no string. There is no AMD
branch and no unknown-vendor branch. Three of the four sites are wrapped in a
counter whose threshold pair lives in `.data` pre-initialised to 10, so the
check fires on the **first** call, not eventually. On a non-Intel CPU the
CPU-feature library returns without publishing its feature bitmap and the two
tier dispatchers above it **spin forever** — the translator hangs at init and
never translates a block; the translation dispatcher reports an error and
enters a trap that ends in a jump to itself; and the two pool initialisers
report an error and return early, leaving the pools uninitialised.

The patch writes the `rel32` of each of the twelve branches to **zero**:
`jnz $+0` jumps to the instruction immediately after it, which is exactly
where the not-taken path goes, so the branch becomes a no-op and the
comparison stops deciding anything. Only the non-zero displacement bytes are
written, so each branch costs two single-byte edits — 24 bytes for the whole
gate.

**On an Intel host these 24 bytes are inert**: the comparison already
matches there, so the branch was never taken. They exist for the AMD case
only.

## Licence

The shim (`src/`, `include/`, the tools, this bundle) is MIT — see `LICENSE`
in `src/`. The translator (`libhoudini.so`) is Intel's, is not in this bundle,
and is not covered by that licence.
