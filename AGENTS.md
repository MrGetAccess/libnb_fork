# AGENTS.md — libnb

`libnb` is a **native-bridge shim** for Intel Houdini 17 on Android 17 x86_64.
ART loads it as the native bridge, it loads the real translator
(`libhoudini.so`), patches **7 bytes of it in memory**, and forwards every
ART callback.

This file is the guide for an AI agent working in this repo. The README is the
user-facing document; this one is the list of things that will bite you.

## What this repo is, in one line

The Intel blob ships **unmodified**; the patch lives in source, in
`src/houdini_17_39885_patches.cpp`, next to a table that says what each byte
does. The shim checks the byte before it writes it, so a blob that is not the
one the table was written for is detected and left alone.

## The three commands

```sh
# host regression tests -- no NDK, no device, ~1 second
cmake -S test -B /tmp/libnb-test && cmake --build /tmp/libnb-test
ctest --test-dir /tmp/libnb-test --output-on-failure

# the shipped blob must still match the patch table
python3 tools/check-patches.py <path to libhoudini.so>

# the binfmt runner must load the translator through libnb
python3 tools/patch-houdini64-bridge.py --check <path to houdini64>
```

**Run the tests before you claim anything works.** They are the only guard this
repo has.

## Two build systems, two sets of traps

`Android.bp` is what ships. `CMakeLists.txt` is the standalone NDK build. They
must produce **the same artifact**, and there is nothing that enforces that —
so when you change one, check the other.

- **The NDK toolchain file has to be set BEFORE `project()`.** Set after it,
  CMake configures a plain **host** build and links a Linux `.so` that cannot
  run on the device — and it says nothing about it. Every setting the NDK
  toolchain reads (`CMAKE_ANDROID_NDK`, `CMAKE_ANDROID_ARCH_ABI`,
  `CMAKE_ANDROID_API`, `CMAKE_ANDROID_STL_TYPE`) has to be set first too. This
  was a real bug here: the standalone build produced a host `.so` and reported
  success.
- **`-fvisibility=hidden` alone does NOT keep libc++ out of the dynamic
  symbol table.** A statically linked libc++ puts its own symbols in there
  anyway, and the shim is `dlopen()`ed into the zygote — whose namespace every
  app inherits — so those symbols interpose on **every app's** libc++ symbols,
  on the whole device. `-Wl,--exclude-libs,ALL` is what actually does it.
  Without that flag the standalone build exported ~20 `__ndk1` symbols that
  the Soong build does not. **Both** flags are needed, and both build systems
  must have both.
- **`HOUDINI_LIB` is not optional in the standalone build.** The translator is
  not in the NDK, so it is linked by path. Without it the artifact has no
  `DT_NEEDED` on `libhoudini.so` — and the exec path (`houdini64`) then loads
  and runs the translator **unpatched**. The artifact looks perfectly fine and
  every ARM64 game still freezes. The build warns when it is missing.
- **The two builds must agree on the exported set.** Check it, do not assume
  it: `readelf --dyn-syms --wide libnb.so | awk '$7 != "UND" && $8 != ""'`
  must show `NativeBridgeItf` and little else. `NativeBridgeItf` must also be
  **168 bytes** — that is ART's callback table size, and `main.cpp` has a
  `static_assert` on it.

## Rules that came from bugs, not from style

Every one of these is a mistake that was actually made, and the consequence is
in the last clause.

- **Never read an address the patch engine has not proved is mapped.** Two
  bugs here had the same shape — reading something that was not there — and
  both killed the zygote inside `Runtime::Init`, which from the outside looks
  like **a device that boot-loops**, not a crash in a shim. The first kept the
  `dl_phdr_info*` that bionic's `dl_iterate_phdr()` builds on its own stack
  frame and read it after the call returned. The second read a patch site
  **back** after refusing it: `base + vaddr` points nowhere, so reading it is
  a wild read. Copy anything a callback lends you; only touch an address whose
  segment you have already found.
- **A refused site is never read back.** A site is refused when its vaddr is
  in no loaded segment, or when the byte carries neither the expected nor the
  replacement value. The read-back loop must cover only the sites that were
  written (or that already carried the replacement). `test/patch_engine_test.cpp`
  is the guard: it patches a byte in a real shared object and checks that a
  refused site is neither written nor read.
- **Per-page `mprotect()`, never a range.** The implementation this is
  modelled on mprotects a hard-coded range covering `.text` **and** `.data`,
  then puts the whole range back to `r-x` — which strips the write permission
  from `.data`, and the translator then faults on its first global write. The
  test checks that a writable page elsewhere in the module is still writable
  afterwards. Do not "simplify" this into a range.
- **The patch is applied in an ELF constructor, not on the first callback.**
  There are **two** paths into the translator: ART `dlopen()`s the bridge
  named in `ro.dalvik.vm.native.bridge`, and `binfmt_misc` hands an arm64
  *executable* to `/system/bin/houdini64`, which **links** the translator
  directly and calls its symbols. Nothing in that second process ever calls a
  libnb callback, so a shim that patched on the first callback would leave the
  exec path unpatched. The constructor runs before `houdini64` executes a
  single instruction.
- **A byte that carries neither value means a different build: write
  nothing.** Log `wrong build, not patching` and forward to the unpatched
  bridge. The apps then behave exactly as with a vanilla blob — slow, and the
  pool-B deadlock is back — but nothing is corrupted and nothing crashes. This
  fail-safe is the reason the shim is safe to point at a blob you do not
  control. Never "make it work" by relaxing the byte check.
- **The `lib` prefix must not be applied twice.** `USE_NATIVEBRIDGE` may or
  may not already carry it (`Android.bp` passes `libhoudini`, `CMakeLists.txt`
  accepts either). Gluing `"lib"` on unconditionally produced
  `liblibhoudini.so`, which never resolves. The prefix is added only when it is
  missing. **When two build systems spell a macro differently, check the
  strings in the built artifact, not the source** —
  `llvm-strings out/.../libnb.so | grep houdini`.
- **`adb shell` inside a `while read` loop eats the loop's stdin.** adb
  forwards stdin to the device, so the first call swallows the rest of the
  list: only the *first* patch site was ever checked and the script still
  printed `OK` — a green result measuring a third of what it claimed.
  Redirect `</dev/null` on every `adb` call inside such a loop, and **count
  what you checked**: a script that verifies N things must fail when it
  verified fewer than N. `tools/verify-on-device.sh` does both.
- **The shim must export exactly one symbol.** ART `dlsym()`s
  `NativeBridgeItf` and nothing else. The shim is `dlopen()`ed into the
  zygote, and the zygote's namespace is the one every app in the system
  inherits — so a statically linked libc++ leaking ~1600 symbols into the
  dynamic symbol table would **interpose on every app's own libc++ symbols**,
  on the whole device, for a shim with no business exporting anything. Keep
  `-fvisibility=hidden` and `-Wl,--exclude-libs,ALL`; `LIBNB_EXPORT` in
  `main.cpp` forces back the one symbol that must be visible.
- **The pool-B count must read `0x0` before `initialize`.** The shim logs
  `pool_b_count` right after loading. If it reads `0x1`, the translator
  initialised its pools during `dlopen`, **before** the patch landed, so the
  patched byte never governed the pool size — and the pool-B deadlock is back.
  The diagnostic is the difference between "the patch governs the pool" and
  "the patch landed but was too late". Read that log line; do not skip it.
- **The blob on disk must be the stock blob.** The proof that the patch is
  **in memory** is that the file and the mapping disagree: the file holds
  `01 01 02` and the vendor bytes, the mapping holds `10 10 ff` and the
  zeroed vendor bytes. A statically patched blob cannot show that
  difference, and `tools/check-patches.py` fails the build if the blob
  already carries a replacement byte.
- **The translator compares the host CPU's vendor against "GenuineIntel" in
  FOUR places**, and the binary has no "AuthenticAMD" in it at all. Three of
  the four sites are wrapped in a counter whose threshold pair lives in
  `.data` pre-initialised to 10, so the check fires on the FIRST call, and
  the fourth one's escape hatch (the caller's argument is zero) is never
  used. On a non-Intel CPU the CPU-feature library returns without
  publishing its feature bitmap and the tier dispatchers above it spin
  forever -- the translator hangs before it translates anything.
  `src/houdini_17_39885_patches.cpp` skips each check by making its
  GUARD unconditional (`76`/`74` -> `eb`): the guard's target is the
  address the check falls through to, so the jump lands where the check
  would have landed.  One byte per site.
  Do not "fix" this by flipping the branch to `jz`: on INTEL the comparison
  IS equal, so `jz` would send the Intel host down the mismatch path. Do
  not rewrite the immediates to "AuthenticAMD" either -- that is
  vendor-specific and breaks the port on Intel. The patch is INERT on
  Intel, and that is measured, not assumed.
- **A site whose expected byte equals its replacement byte can never be
  applied.** The engine reads "the byte already carries the replacement" as
  "already patched" and writes nothing, so the shim would report success
  while the patch did nothing. `tools/check-patches.py` refuses such a
  site; keep it that way.
- **The bridge must be published only AFTER it is patched.** A thread that
  finds the callback table pointer set may call straight into the
  translator. Publishing it before the patch lands lets a second thread
  use an UNPATCHED translator -- on a non-Intel host that is the
  difference between a running translator and the translator's own vendor
  check.

## Things that look like bugs but are not

- **`ro.dalvik.vm.native.bridge=libnb.so` and the init rc must agree.** The
  binfmt entries are registered on that exact property value. Rename the
  bridge and the rc has to follow, or the standalone arm64-executable path
  silently stops being registered and only the JNI path keeps working. The
  shipped rc is `etc/init/init.libnb.rc`.
- **The init rc needs two SELinux permissions that init does not have by
  default.** `allow init proc:dir mounton;` to mount `binfmt_misc`, and
  `allow init binfmt_miscfs:file w_file_perms;` to write the registration
  strings. Without them the exec path is silently not registered **on an
  enforcing build** — a permissive build logs the denials and carries on,
  which is how this stays invisible until the policy is turned on. The rules
  are in `sepolicy/libnb_binfmt.te`; AOSP's cuttlefish and goldfish carry
  the same two lines next to their own binfmt rules.
- **`ro.enable.native.bridge.exec=1` is inert for Houdini.** Nothing in ART
  and nothing in the translator reads it — the translator's only properties
  are `ro.hardware.egl` and `ro.product.device`. It is the flag AOSP's own
  riscv bridge (berberis) gates its binfmt rc on, and it is part of the
  translator's documented property set, so it is set for parity. Do not build
  anything on it.
- **Two rcs must not both write the registration.** libnb's rc replaces the
  translator's `init.houdini.rc`; shipping both makes the second `copy` fail
  with "File exists" on every boot.
- **`ro.dalvik.vm.isa.arm64=x86_64` is not a mistake.** It names the *host*
  isa the translator runs on, not the guest.
- **`FORCE_GUEST_ISA` is off by default.** The zygote path already hands the
  bridge the guest isa. It only matters for a bare `app_process`, where ART
  passes the *host* isa (`x86_64`) and the translator's `initialize` rejects
  it.
- **`compile_multilib: "64"`** — the bridge is loaded by the 64-bit zygote,
  and the translator is arm64-only. There is no 32-bit variant to build.
- **The patch table's addresses are vaddrs, not file offsets.** In this image
  they happen to be equal (the first LOAD segment starts at vaddr 0), but the
  engine does not rely on that: it resolves vaddrs through the module's
  program headers. Do not "simplify" the engine to use file offsets.

## The table is per-build — never reuse another one

The table here is for **Intel Houdini 17.0.0_z.39885.g**, build id
`2747b95bd407148e139ca403d595f9f954561741`. Every byte in a Houdini image
moves between releases.

The upstream project this is modelled on
(<https://github.com/qwerty12356-wart/test_libnb>) carries tables for houdini
11/12/13/14 and for `ndk_translation`. **A table from another build must never
be reused here.** A new Intel blob needs a new table, and the old one must not
survive next to it.

## Layout

```
libnb/
├── Android.bp                          the module that ships
├── CMakeLists.txt                      standalone NDK build
├── libnb.mk                            the product-side wiring
├── include/
│   ├── nativebridge.h                  ART's native-bridge contract (v8)
│   ├── patches.h                       the patch table interface
│   ├── log.h                           logcat helpers
│   └── nbtools/patchHex.h              module introspection + patching
├── src/
│   ├── main.cpp                        the shim
│   ├── patch_engine.cpp                the patcher
│   └── houdini_17_39885_patches.cpp    the table for THIS build
├── test/                               host regression tests
├── etc/init/init.libnb.rc              the init rc for the libnb.so bridge name
├── sepolicy/libnb_binfmt.te            the SELinux init needs to register binfmt
└── tools/
    ├── check-patches.py                the blob must match the table
    ├── patch-houdini64-bridge.py       houdini64 must load the bridge via libnb
    └── verify-on-device.sh             file vs memory at the patch sites
```

`include/nativebridge.h` is a **copy of ART's `native_bridge.h`** with the
ART-side entry points removed. The struct layout is the ABI: ART reads the
callback table at fixed offsets. Do not "improve" it, do not reorder fields,
do not change a type. `main.cpp` has a `static_assert` on the struct size for
the same reason.

## Adding this to a tree

The translator itself is a separate repo:
<https://github.com/SGNight/vendor_intel_proprietary_houdini>. Its blob is
byte-identical to the one this table was written for.

The README has the `device.mk` and `BoardConfig.mk` snippets. The product
side is `libnb.mk` — one `include` line from `device.mk` sets the package, the
properties and the init rc. Three things must agree, and all three are easy to
get half-right:

1. `ro.dalvik.vm.native.bridge=libnb.so`, set by `libnb.mk`.
2. The init rc registering the binfmt entries on that same property value —
   `etc/init/init.libnb.rc`, copied by `libnb.mk`.
3. `houdini64`'s `DT_NEEDED` pointing at `libnb.so`, not the translator.

Two things are board variables and cannot be set from the product makefile, so
they live in `BoardConfig.mk`:

* `TARGET_NATIVE_BRIDGE_ABI := arm64-v8a` — what puts arm64 into the
  framework's abilist at all. Without it the apps are never offered.
* `BOARD_VENDOR_SEPOLICY_DIRS += <libnb>/sepolicy` — the two permissions init
  needs to register the binfmt entries. Without them the exec path is not
  registered on an enforcing build, and nothing says so.

## Verifying on a device

```sh
tools/verify-on-device.sh          # file vs memory at the patch sites
adb logcat -d -s libnb             # 7 sites applied, pool_b_count = 0x0
```

A green build is not evidence the patch is live. The evidence is the log line
and the file/memory disagreement.

## House style

- C++17/20, 4-space indent, `snake_case` for functions and variables,
  `kCamelCase` for constants, `//` comments that explain **why**, not what.
- The code is read by people debugging a device that will not boot. A comment
  that explains a trap is worth more than a comment that restates the code.
- Say what was measured. "The patch applied" is a claim; "the mapping holds
  `10 10 ff` where the file holds `01 01 02`" is evidence.
