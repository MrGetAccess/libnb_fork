# libnb — in-memory patcher for Intel Houdini 17

`libnb` is the native bridge ART loads on an x86_64 Android 17 device that
runs ARM64 apps through Intel Houdini. It loads the real translator
(`libhoudini.so`), patches **three bytes of it in memory**, and forwards every
ART callback to it.

```
ART ──dlopen("libnb.so")──▶ libnb ──dlopen("libhoudini.so")──▶ libhoudini.so
                              │                                 (patched here)
                              └── forwards NativeBridgeItf ─────────┘
```

The Intel blob ships **unmodified**. The patch lives in source, next to a
table that says what each byte does, and the shim checks the byte before it
writes it — so a blob that is not the one the table was written for is
detected and left alone, with a line in logcat saying so.

## The translator you need

The blob this patches is the stock Intel Houdini that ships in the Android 17
GoogleBook image:

<https://github.com/SGNight/vendor_intel_proprietary_houdini>

That repo ships the translator (`libhoudini.so`), its init companion
(`libtcb.so`), the binfmt runner (`houdini64`) and the ARM64 guest libraries,
as a Soong tree you drop into your own source. Use it as-is — the blob it
ships is byte-identical to the one this patch table was written for:

| | |
|---|---|
| build | Intel Houdini 17.0.0_z.39885.g |
| build id | `2747b95bd407148e139ca403d595f9f954561741` |
| sha256 | `a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb` |
| size | 7 391 632 B, x86-64 |

Every byte in a Houdini image moves between releases, so **a table from
another build must never be reused here**. `tools/check-patches.py` fails if
the blob and the table disagree.

## The three patches

All three are single bytes in `.text`, at the vaddr == file offset of the
first LOAD segment (the engine does not rely on that: it resolves vaddrs
through the module's program headers).

| # | vaddr | byte | what it does |
|---|---|---|---|
| 1 | `0x291357` | `01` → `10` | pool-B workspace count, reset path: 1 → 16 |
| 2 | `0x2917cc` | `01` → `10` | pool-B workspace count, gate function: 1 → 16 |
| 3 | `0x445d11` | `02` → `ff` | shared-ring translation path made unreachable |

**1 + 2 — the pool-B workspace deadlock.** Houdini translates guest code in a
*workspace* taken from a free-list bitmap. Pool A holds the translator's
worker threads; pool B holds the workspaces that **guest threads** execute
translated code in. The stock blob ships pool B = 1, hard-coded as the
immediate of two `movl $1, pool_b_count(%rip)` instructions. A guest thread
returns its workspace only when the **thread exits**, not when the translated
block finishes — so with one workspace, the second guest thread that needs one
spins forever in the raw `sched_yield` loop at `0x291c20`: no timeout, no
abort, no fallback. The app freezes with every core at 100 % and only a new
process clears it. Changing the immediate from 1 to 16 gives sixteen guest
threads a workspace each (the free bitmap is a single u32, so 16 is well
inside the limit of 31).

**3 — the shared-ring translation path.** For every translation request
Houdini decides between translating **inline** and handing the request to a
shared "contexts ring", gated by one global counter:

```
0x445d0b  83 3d 5a e9 22 00 02   cmp dword [0x67466c], 2
0x445d12  0f 83 c6 09 00 00      jae 0x4466de      ; -> ring consumer
```

The counter starts at 1, and six direct stores plus one **indirect** writer
raise it to 2. At 2 the `jae` is taken and the request goes to the ring
consumer. But the ring only exists after the pool initialiser at `0x291550`
has run, and that initialiser is only reached on the **eighth** translation
request of a context. If the counter reaches 2 first, the guest thread takes
the ring path, there is no ring, and the process spins in the ring-empty wait
at `0x291b42` forever: **the game never draws a first frame**. The immediate
of the `cmp` is a sign-extended byte, so changing it from `02` to `ff`
compares against −1: `jae` is then taken only when the counter is
`>= 0xffffffff`, i.e. never. One byte, and it also covers the indirect writer
that a per-site patch cannot reach.

## Adding it to your tree

Copy this directory into your AOSP tree — `device/<vendor>/<device>/libnb` is
the usual place — and copy the translator repo next to it as `houdini/`.

In your `BoardConfig.mk`, so the framework offers arm64 apps at all:

```make
TARGET_NATIVE_BRIDGE_ABI := arm64-v8a
```

In your `device.mk`:

```make
PRODUCT_PACKAGES += \
    libnb \
    libhoudini \
    libtcb \
    houdini64 \
    houdini_guest_libc

include $(LOCAL_PATH)/houdini/guest-libs.mk

PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.native.bridge=libnb.so \
    ro.dalvik.vm.isa.arm64=x86_64 \
    ro.dalvik.vm.isa.arm=x86 \
    ro.enable.native.bridge.exec=1
```

`ro.dalvik.vm.native.bridge` names the file ART dlopen()s, so it becomes
`libnb.so`. The translator's non-ELF assets go in as files, not packages:

```make
PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/houdini/etc/houdini/cpuinfo.arm64.txt:$(TARGET_COPY_OUT_SYSTEM)/etc/houdini/cpuinfo.arm64.txt \
    $(LOCAL_PATH)/houdini/etc/houdini/binfmt_misc/arm64_exe:$(TARGET_COPY_OUT_SYSTEM)/etc/houdini/binfmt_misc/arm64_exe \
    $(LOCAL_PATH)/houdini/etc/houdini/binfmt_misc/arm64_dyn:$(TARGET_COPY_OUT_SYSTEM)/etc/houdini/binfmt_misc/arm64_dyn \
    $(LOCAL_PATH)/houdini/etc/init/init.houdini.rc:$(TARGET_COPY_OUT_SYSTEM)/etc/init/init.houdini.rc
```

Two other things have to follow the bridge rename:

**The init rc.** The translator's `init.houdini.rc` registers the binfmt
entries on `ro.dalvik.vm.native.bridge=libhoudini.so`, so with the bridge
renamed it has to follow — otherwise the standalone arm64-executable path
stops being registered and only the JNI path keeps working. Either change
that one property line in your copy, or use the rc this repo ships:

```
tools/init.libnb.rc  ->  <your tree>/houdini/etc/init/init.houdini.rc
```

**The binfmt runner.** `/system/bin/houdini64` is the binfmt_misc interpreter
for arm64 binaries and it **links** the translator directly, so it never calls
a libnb callback — a shim that only patched on the first callback would leave
that path unpatched. Point it at libnb instead; the rewrite is one string in
`.dynstr` and the replacement is the same length, so no offset in the file
moves:

```sh
python3 tools/patch-houdini64-bridge.py \
    --in  houdini/bin/houdini64 \
    --out houdini/bin/houdini64
```

Now `/system/bin/houdini64` → `libnb.so` → `libhoudini.so`, and libnb's
constructor patches the translator before houdini64 runs a single instruction
of it.

## Building

In the tree:

```sh
m libnb
# -> out/target/product/<product>/system/lib64/libnb.so
```

Standalone, with an NDK:

```sh
export ANDROID_NDK_HOME=/path/to/ndk
cmake -B build -DCOMPILE_ARCH=x86_64 \
      -DHOUDINI_LIB=/path/to/libhoudini.so
cmake --build build
# -> build/libnb.so
```

`HOUDINI_LIB` is the translator you are shipping, and it is not optional in
practice. Without it the artifact has **no `DT_NEEDED` on `libhoudini.so`**, so
the exec path (`houdini64`) would load and run the translator **unpatched** —
the artifact looks fine and every ARM64 game still freezes. The build warns
loudly when it is missing.

Two things the standalone build gets right that are easy to get wrong, and
that the build now guards:

- **It is an Android build, not a host build.** The NDK toolchain file has to
  be selected *before* `project()` runs; set afterwards, CMake configures a
  plain Linux build and links a `.so` that cannot run on the device — and says
  nothing about it. The build now fails loudly if the NDK is missing.
- **It exports one symbol.** `-fvisibility=hidden` alone is not enough for a
  statically linked libc++: the runtime's own symbols still land in the
  dynamic symbol table, and in the zygote's namespace they would interpose on
  **every app's** libc++ symbols. `-Wl,--exclude-libs,ALL` is what actually
  keeps the exported set to `NativeBridgeItf`, and the standalone build uses
  it.

The regression tests build on the host, with no NDK and no device:

```sh
cmake -S test -B /tmp/libnb-test
cmake --build /tmp/libnb-test
ctest --test-dir /tmp/libnb-test --output-on-failure
```

## Checking and verifying

Before you ship an image, check that the blob you are shipping still matches
the patch table:

```sh
python3 tools/check-patches.py <path to libhoudini.so>
```

On a device, prove the patch is **in memory** and not in the file — the two
have to disagree: the file on the device is the stock blob, and the bytes the
zygote has mapped are the patched ones. A statically patched blob cannot show
that difference.

```sh
tools/verify-on-device.sh
```

```
    ok       @0x291357  file=01 (stock blob)  memory=10 (patched)
    ok       @0x2917cc  file=01 (stock blob)  memory=10 (patched)
    ok       @0x445d11  file=02 (stock blob)  memory=ff (patched)
```

And the shim's own log:

```sh
adb logcat -d -s libnb
```

```
libnb: real bridge /system/lib64/libhoudini.so loaded, NativeBridgeItf version 8
libnb: bridge build id 2747b95bd407148e139ca403d595f9f954561741 (Intel Houdini 17.0.0_z.39885.g)
libnb: pool_b_reset   0x01 -> 0x10 at vaddr 0x291357 -- pool-B workspace count 1 -> 16 (the reset path)
libnb: pool_b_init    0x01 -> 0x10 at vaddr 0x2917cc -- pool-B workspace count 1 -> 16 (the gate function)
libnb: ring_path_test 0x02 -> 0xff at vaddr 0x445d11 -- shared-ring translation path made unreachable
libnb: patch summary: 3 applied, 0 already present, 0 failed, 3/3 verified live
libnb: pool_b_count   = 0x0 (expected before initialize: 0x0)
```

The last line matters: it proves the pool was **not** already sized by the
unpatched code before the patch went in. If it reads `0x1`, the translator
initialised its pools during `dlopen`, before the patch landed, and the
patched byte never governed the pool size — the failure mode would be the
pool-B deadlock again.

## Failure behaviour

* A byte that carries neither the expected nor the replacement value means the
  module is a **different build**. Nothing is written, the shim logs
  `wrong build, not patching`, and it forwards to the unpatched bridge. The
  apps then behave exactly as they do with a vanilla blob — slow, and the
  pool-B deadlock is back — but nothing is corrupted and nothing crashes.
* The real bridge is loaded with `RTLD_LAZY`; if it is missing, `initialize`
  returns false and ART falls back to "no native bridge".

## Options

| build flag | default | what it does |
|---|---|---|
| `LOG_DEBUG` | off | debug-level logging |
| `FORCE_GUEST_ISA` | off | hand the real bridge the guest isa (`arm64`) instead of whatever ART passed |
| `USE_NATIVEBRIDGE` | `libhoudini` | the name of the real bridge |
| `REAL_BRIDGE_PATH` | `/system/lib64/libhoudini.so` | where to load it from |

`FORCE_GUEST_ISA` is off because the zygote path already hands the bridge the
guest isa, and the games run through that path. It matters for the
non-zygote path — a bare `app_process`, where ART passes the **host** isa
(`x86_64`) and the translator's `initialize` rejects it.

## Layout

```
libnb/
├── Android.bp                          the module that ships
├── CMakeLists.txt                      standalone NDK build
├── include/                            nativebridge.h, patches.h, log.h, nbtools/
├── src/                                main.cpp, patch_engine.cpp, the patch table
├── test/                               host regression tests
└── tools/
    ├── check-patches.py                the blob must match the table
    ├── patch-houdini64-bridge.py       houdini64 must load the bridge via libnb
    ├── init.libnb.rc                   the init rc for the libnb.so bridge name
    └── verify-on-device.sh             file vs memory at the patch sites
```

Modelled on <https://github.com/qwerty12356-wart/test_libnb>, which carries
patch tables for houdini 11/12/13/14 and for `ndk_translation`.
