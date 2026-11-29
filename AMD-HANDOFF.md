# AMD handoff — making Intel's Houdini translator run on an AMD CPU

**You are reading this because you are the agent working on the AMD machine.**
Everything below is measured, not guessed. Do not re-derive it: it is written
down so you can spend your time on the part that is still open.

---

## 1. The task in one paragraph

Android games are shipped as ARM64 binaries. On this machine they are run on an
x86_64 AMD CPU by **Intel's Houdini translator** (`libhoudini.so`), which
emulates ARM64 on x86. Houdini refuses to run on a non-Intel CPU: it compares
the host CPU's vendor string against `"GenuineIntel"` in **four places** and
stops when it does not match. There is no `"AuthenticAMD"` anywhere in the
binary and no fallback path. The goal is to neutralise that gate so the
translator starts on AMD, and to prove it on the real machine.

The gate has already been found, analysed down to the instruction bytes, and
patched on the reference machine. **What is not yet proven is that the patched
translator actually translates on AMD silicon** — that is what this document
and your session are for.

---

## 2. The machine

| | |
|---|---|
| adb | `192.168.240.112:5555` |
| CPU | AMD Ryzen 5 5625U with Radeon Graphics (family 25, model 80, step 0, microcode `0xa500012`) |
| Android | **Waydroid** — an Android container on a Wayland desktop, x86_64 |
| `ro.product.device` | `waydroid_x86_64` |
| Kernel | reports `NetBpfLoad: Unsupported kernel version (7030006)` — expected for a container, ignore it |

Connect like this:

```sh
adb connect 192.168.240.112:5555
adb devices                      # the serial must read "device"
export ANDROID_SERIAL=192.168.240.112:5555
```

**Get root before anything else.** `adb root` restarts adbd, and a command
sent before that finishes runs as the `shell` user and fails *quietly*:

```sh
adb root
for i in $(seq 1 15); do sleep 1; adb shell 'id -u' | tr -d '\r' | grep -q '^0$' && break; done
adb shell 'id -u'               # must print 0
```

Without root you cannot read `/proc/<pid>/mem` (so you cannot verify the
patch) and you cannot read `dmesg`. A previous collection on this machine was
run **without root** and therefore proved nothing: its `dmesg.txt` and
`maps-zygote*.txt` came back empty.

---

## 3. What is on the machine now, and what is wrong with it

A previous test run installed the bridge correctly. Verified digests:

| file | sha256 | verdict |
|---|---|---|
| `/system/lib64/libhoudini.so` | `a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb` | the pristine Intel donor — **do not modify it** |
| `/system/lib64/libnb.so` | `ebc1bc7eed0cce537ccfae86927593769f488154e2283b00046493830cf7eb8d` | the patched shim |
| `/system/bin/houdini64` | `ccd3ad0bf8f8eccd589d39dabf01c9a50e5b396a824efc0821d4b69768a1505d` | the binfmt runner |

`ro.dalvik.vm.native.bridge=libnb.so`, ART really uses the bridge (the
translator's own banner is in logcat), and the guest cpuinfo
`/system/etc/houdini/cpuinfo.arm64.txt` is in place.

**The failure.** The translator's own initialisation fails:

```
I houdini : [1713] Initialize library(version: 17.0.0_z.39885.g RELEASE)... failed(0x00010002).
```

seen twice, in the game process, at 07:21:40 and 07:23:29.

**What we do not know yet, and why.** The shim logs a `patch summary` line from
its constructor, in the zygote, at boot. That line is **not** in the log
bundle from the last run, and the device's own logcat buffer rolls over within
minutes, so it is gone. The bundle also cannot show the patch state any other
way, because the file-vs-memory comparison needs root.

So the open question is binary and cheap to answer:

* the `patch summary` says **`27 applied`** → the gate is gone and the
  translator is failing for a *different* reason (go to §7);
* the `patch summary` says **`0 applied, 27 failed`** → the shim never
  patched, and the `error_print` lines next to it say why (wrong blob, failed
  `mprotect`, no program headers).

**Do not go further until you have that line.**

---

## 4. The tool: `libnb`

The shim is <https://github.com/SGNight/libnb>. Clone it; you need the
source only to read the patch table and the engine, not to build anything.

```sh
git clone https://github.com/SGNight/libnb.git
```

The whole idea, and why it is done this way:

* the **Intel blob is never modified on disk**. It ships as Intel shipped it,
  so its sha256 still matches Intel's own digest and nobody has to trust a
  re-made blob;
* `libnb.so` is a small native-bridge shim that ART loads (ART resolves one
  symbol, `NativeBridgeItf`). It `dlopen`s the real translator, **patches a few
  bytes in the already-mapped image, in memory, in every process, at load
  time**, and then forwards every callback to the translator;
* every patched byte carries the value the unpatched build has there, so a
  blob that is not the one the table was written for is detected and left
  alone instead of being corrupted.

The release bundle (binaries + scripts) is at
<https://github.com/SGNight/libnb/releases/tag/v0.2.0>.

---

## 5. The blocker, exactly

Four code sites, twelve conditional branches. Each site does this:

```asm
    cpuid                       ; leaf 0: EAX=max leaf, EBX/ECX/EDX = vendor string
    cmp  ebx, 0x756E6547        ; "Genu"
    jnz  <mismatch>             ; <-- one branch per register
    cmp  edx, 0x49656E69        ; "ineI"
    jnz  <mismatch>
    cmp  ecx, 0x6C65746E        ; "ntel"
    jnz  <mismatch>
```

`0x756E6547` / `0x49656E69` / `0x6C65746E` are `"Genu"` / `"ineI"` / `"ntel"`.
A byte-level sweep of the whole `.text` found exactly **4** hits of each and
**zero** hits of `"Auth"` / `"enti"` / `"cAMD"` (`0x68747541` / `0x69746E65` /
`0x444D4163`) — the census is exhaustive, because the constants are distinctive
enough that a raw search cannot miss them.

The first three sites are wrapped in a self-decaying counter, so the check
fires on the **very first call**: the counter/threshold pairs live in `.data`,
pre-initialised to 10, and the test is `++counter > threshold` → `11 > 10`.

### The four sites and what each does on a non-Intel CPU

| # | function | what it is | on a non-Intel CPU |
|---|---|---|---|
| 1 | `sub_291CF0` @ `0x291CF0` | pool / CPU bring-up | reports an error, then **returns early** — the pool work is skipped |
| 2 | `sub_292B40` @ `0x292B40` | per-CPU pool init, once per core | reports an error, then **returns early** — that core's pool is not initialised |
| 3 | `sub_445B70` @ `0x445B70` | **the translation dispatcher** — the hot path | reports an error, then ends in a jump to itself: fatal error and an infinite spin |
| 4 | `sub_4946B1` @ `0x4946B1` | the CPU-feature library that feeds the translator's capability tier | returns **without publishing the feature bitmap**, so its caller spins forever |

Site 4 is the one that bites first. It publishes into `xmmword_9F9C90` (`.bss`)
on the success path only; the mismatch path writes a *different* global and
returns. Its caller is a spin loop:

```asm
0x43E639  lea  rcx, xmmword_9F9C90
0x43E640  mov  rax, [rcx]
0x43E643  test rax, rax
0x43E646  jnz  short loc_43E64F      ; published -> done
0x43E648  call sub_495461            ; ask the feature library again
0x43E64D  jmp  short loc_43E640      ; <- and again, forever
```

and the wait is doubled and nested — the feature bitmap, then the capability
*tier* (`dword_9F9C00`), which selects one of eleven code-generation
strategies. Neither is ever written on a non-Intel CPU, so the translator
**hangs in CPU-feature detection before translating a single block**. It is
not a crash; it is a 100 %-CPU spin.

### Everything else in the blob is vendor-neutral

Measured, not assumed — this is why removing the gate is worth doing:

* **no MSR access at all.** A raw sweep finds seven `0F 32` (`rdmsr`) and
  three `0F 30` (`wrmsr`) candidates and **IDA decodes none of them as an
  instruction** — every hit is an immediate operand, a jump-table entry or
  data. There is no `IA32_TSC_ADJUST` / `IA32_MISC_ENABLE` / `IA32_PERF_CTL`
  dependency, all of which would raise `#GP` on an AMD part.
* **no host CPU identity parsing.** The blob opens `/proc/cpuinfo` in two
  places and **both are the guest interception** — they answer the *guest's*
  `open("/proc/cpuinfo")` with `/system/etc/houdini/cpuinfo.arm64.txt`. Neither
  reads `vendor_id`.
* the `AMD3DNOW` / `AMD_K10` / `SYSCALL_AMD` strings are **Intel XED CPU-model
  name tables** used by the embedded disassembler — data, not decisions.
* the **ISA floor** is a feature question, not a vendor question: SSE4.2,
  SSSE3, MOVBE and POPCNT are used unconditionally, and this AMD 5625U has
  all four (`ssse3 sse4_1 sse4_2 movbe popcnt` in `flags`), plus `bmi1 bmi2`.
* the blob refuses to run when CPUID leaf 1 ECX bit 30 (hypervisor) is set —
  bare metal only. This machine is bare metal.

**So the vendor string is the only thing standing in the way.**

---

## 6. The patch

### Method: neutralise the branch, do not rewrite the comparison

Each of the twelve branches is a 6-byte `jnz rel32` (`0F 85`), and the `rel32`
is always small enough that **its high two bytes are already `00 00`**. Zeroing
the low two bytes makes the displacement exactly `0`, i.e. `jnz $+0` — the
instruction falls through to the next one, which is the *not-taken* path.

This is the safest possible edit, and the reasons matter:

* it is **flag-neutral**. The flags the comparison set are dead by the time
  the next instruction runs: after each neutralised `jnz` comes a fresh
  `cmp` / `lea` / `cpuid`, and the first conditional read of the flags always
  follows a fresh `test`. The translator's own flag-sensitive code is
  unaffected.
* it is **control-flow-neutral on Intel**. On an Intel CPU the comparison
  *succeeds*, so the `jnz` was never taken and never will be. The patch changes
  nothing at all. It is not a behaviour change on the reference machine — it is
  measured to be inert there.
* it is **vendor-agnostic**. It does not compare against `"AuthenticAMD"`, so
  it does not care what the vendor string actually is.

**Rejected alternatives, and why:** flipping the branch to `jz` breaks Intel
(it would take the mismatch path on every Intel machine); NOPping the opcode
leaves the `test eax,[rbp+disp32]` behind; rewriting the immediates to
`"AuthenticAMD"` is vendor-specific and would break every other CPU; NOPping
six bytes at each site is 72 bytes instead of 24.

### The twelve branches, with their bytes

The `rel32` column is the displacement relative to the **next** instruction
(`jnz_addr + 6`). `patch` lists the two bytes to zero.

| # | site | `jnz` @ | bytes | `rel32` | → target | patch (vaddr) | patch bytes |
|---|---|---|---|---|---|---|---|
| 1 | pool bring-up | `0x291DBF` | `0f 85 43 02 00 00` | `0x00000243` | `0x292008` | `0x00291DC1` `0x00291DC2` | `43`→`00`, `02`→`00` |
| 1 | pool bring-up | `0x291DCB` | `0f 85 37 02 00 00` | `0x00000237` | `0x292008` | `0x00291DCD` `0x00291DCE` | `37`→`00`, `02`→`00` |
| 1 | pool bring-up | `0x291DD7` | `0f 85 2b 02 00 00` | `0x0000022B` | `0x292008` | `0x00291DD9` `0x00291DDA` | `2b`→`00`, `02`→`00` |
| 2 | per-CPU pool | `0x292B95` | `0f 85 8e 02 00 00` | `0x0000028E` | `0x292E29` | `0x00292B97` `0x00292B98` | `8e`→`00`, `02`→`00` |
| 2 | per-CPU pool | `0x292BA1` | `0f 85 82 02 00 00` | `0x00000282` | `0x292E29` | `0x00292BA3` `0x00292BA4` | `82`→`00`, `02`→`00` |
| 2 | per-CPU pool | `0x292BAD` | `0f 85 76 02 00 00` | `0x00000276` | `0x292E29` | `0x00292BAF` `0x00292BB0` | `76`→`00`, `02`→`00` |
| 3 | dispatcher | `0x445BD1` | `0f 85 16 0b 00 00` | `0x00000B16` | `0x4466ED` | `0x00445BD3` `0x00445BD4` | `16`→`00`, `0b`→`00` |
| 3 | dispatcher | `0x445BDD` | `0f 85 0a 0b 00 00` | `0x00000B0A` | `0x4466ED` | `0x00445BDF` `0x00445BE0` | `0a`→`00`, `0b`→`00` |
| 3 | dispatcher | `0x445BE9` | `0f 85 fe 0a 00 00` | `0x00000AFE` | `0x4466ED` | `0x00445BEB` `0x00445BEC` | `fe`→`00`, `0a`→`00` |
| 4 | feature library | `0x4947B9` | `0f 85 15 05 00 00` | `0x00000515` | `0x494CD4` | `0x004947BB` `0x004947BC` | `15`→`00`, `05`→`00` |
| 4 | feature library | `0x4947C7` | `0f 85 07 05 00 00` | `0x00000507` | `0x494CD4` | `0x004947C9` `0x004947CA` | `07`→`00`, `05`→`00` |
| 4 | feature library | `0x4947D5` | `0f 85 f9 04 00 00` | `0x000004F9` | `0x494CD4` | `0x004947D7` `0x004947D8` | `f9`→`00`, `04`→`00` |

All twelve `rel32` values were recomputed from `target - (jnz_addr + 6)` and
match the bytes in the file exactly. **24 bytes in total.**

### Three further sites (not the vendor gate)

These are part of the same patch set and are already in the shipped shim. They
are listed so you can recognise them in a diff and so you can tell "the shim
is a different build" from "the shim is this build".

| vaddr | expect → replace | what |
|---|---|---|
| `0x291357` | `01` → `10` | `mov dword ptr [pool_b_count], 1` → `..., 16` — the pool-B workspace count, **the reset path** (`0x87AEDC`) |
| `0x2917CC` | `01` → `10` | the same store, in the **gate function** (`0x87AEDC`) |
| `0x445D11` | `02` → `ff` | the immediate of `cmp dword ptr [rip+…], 0x2` (global `0x67466C`) → compare against `-1`, which makes the `jae` shared-ring path unreachable |

The patched byte is the **last byte of the instruction**, i.e. the low byte of
the immediate — not the opcode. Getting that wrong corrupts the instruction.

**27 sites total: 24 vendor-gate bytes + 3 pool/ring bytes.**

### The site list as data

This is the exact list the shipped bundle carries as `patch-sites.txt`
(`vaddr expect replace`, one per line, comments allowed):

```
0x291357 01 10
0x2917cc 01 10
0x445d11 02 ff
0x00291dc1 43 00
0x00291dc2 02 00
0x00291dcd 37 00
0x00291dce 02 00
0x00291dd9 2b 00
0x00291dda 02 00
0x00292b97 8e 00
0x00292b98 02 00
0x00292ba3 82 00
0x00292ba4 02 00
0x00292baf 76 00
0x00292bb0 02 00
0x00445bd3 16 00
0x00445bd4 0b 00
0x00445bdf 0a 00
0x00445be0 0b 00
0x00445beb fe 00
0x00445bec 0a 00
0x004947bb 15 00
0x004947bc 05 00
0x004947c9 07 00
0x004947ca 05 00
0x004947d7 f9 00
0x004947d8 04 00
```

**`vaddr` is a virtual address, not a file offset.** For *this* blob the first
`PT_LOAD` has `offset 0x0` and `vaddr 0x0`, so for the text segment
`vaddr == file offset` — but that is a property of this file, not of the
format. Resolve through the program headers if you write a new tool.

### The blob

| | |
|---|---|
| sha256 | `a252c506ea7435d99839f8ae741908f8c19e2d67a445919146128eabe7fee9cb` |
| size | 7 391 632 B |
| build id | `2747b95bd407148e139ca403d595f9f954561741` |
| version | `Intel Houdini 17.0.0_z.39885.g` |
| `.text` | `0xB9B60` + `0x3DC995` = 4 049 301 B |

---

## 7. What to do

### Step 1 — get the one file you need

```sh
curl -fLO https://github.com/SGNight/libnb/releases/download/v0.2.0/install-amd-root.sh
curl -fLO https://github.com/SGNight/libnb/releases/download/v0.2.0/libnb-amd-v0.2.0.tar.gz
```

Or download them from the release page by hand:
<https://github.com/SGNight/libnb/releases/tag/v0.2.0>

Check the tarball:

```sh
sha256sum libnb-amd-v0.2.0.tar.gz
# 1f7e4b1a0e58e68b73d15521923b0d28b4c2a1b0a704d901061d2988b106b559
```

### Step 2 — run the installer

```sh
chmod +x install-amd-root.sh
./install-amd-root.sh --serial 192.168.240.112:5555
```

It does, in order: gets root (`adb root`, with `su` as fallback) → remounts
`/system` read-write and **verifies** it with a write test → copies the shim,
the binfmt runner, the guest cpuinfo, the binfmt registration strings and the
init script → points `ro.dalvik.vm.native.bridge` at `libnb.so` → puts
`/system` back the way it found it → **reboots** → captures the shim's boot
log on the host across the reboot → runs the file-vs-memory verification.

It downloads the bundle itself if the tarball is not next to it.

The Intel blob is **not** in the bundle — it is Intel's and it is proprietary.
The installer checks the device's own copy by digest and refuses to continue if
it is not the build the patch table was written for. That is deliberate: a
different blob means every patch site is refused, and the test would fail for a
reason that has nothing to do with the CPU.

### Step 3 — read the result

The two lines that matter, in this order:

**a) the boot log** (host side, `$WORK/logs/libnb-boot.log`):

```
I libnb : patch summary: 27 applied, 0 already present, 0 failed, 27/27 verified live
I libnb : pool_b_count   = 0x0 (expected before initialize: 0x0)
```

`pool_b_count` must be `0x0`: it lives in `.bss` and is written by the pool
initializer, so a non-zero value here means the pool was sized by the
*unpatched* code before the patch was applied, and the patched byte never
governed the pool size. That shows up later as a pool-B deadlock.

**b) the file-vs-memory comparison** (the primary evidence, 27 lines):

```
    ok       @0x00291dc1  file=43 (stock blob)  memory=00 (patched)
    ...
OK: libnb is the bridge and the patch is in memory only
```

The two halves must **disagree**: the FILE on disk is the stock blob, the
MEMORY the zygote has mapped is patched. A statically patched blob cannot show
that difference — its file and its mapping are the same bytes. A shim that did
not run cannot show it either — the mapping holds the stock bytes.

### Step 4 — if the summary says `0 applied, 27 failed`

Read the `error_print` lines that come with it. There are only three possible
messages:

| message | meaning | what to do |
|---|---|---|
| `byte at vaddr 0x… is 0xNN, expected 0xMM -- wrong build, not patching` | the blob is not the donor | check the sha256 against §6; the device's translator is a different Intel build and needs its own patch table |
| `mprotect(…) failed: …` | the page could not be made writable | SELinux or a hardened loader; check `dmesg` for avc denials on `mprotect` |
| `no program headers for the bridge at 0x… -- nothing patched` | the engine could not find the module | the translator was loaded from somewhere unexpected; check `/proc/<pid>/maps` |

### Step 5 — if the summary says `27 applied` but the translator still fails

Then the vendor gate is **gone** and the failure is something else. The
translator's own error is the lead:

```
I houdini : [1713] Initialize library(version: 17.0.0_z.39885.g RELEASE)... failed(0x00010002).
```

Collect `logcat -b all -v threadtime` and `dmesg` and look for:

* a **SIGILL** in the translator — the emulator executing an instruction the
  host does not implement. That would point at a host-feature assumption, not
  at the vendor gate.
* a **hang** instead of an error: the translator is spinning in
  CPU-feature detection (`xmmword_9F9C90` never published). Check whether the
  patch summary really said `27 applied` — if it did, the spin has another
  cause and the feature library's success path needs a look.

### Step 6 — prove translation actually works

The patch landing is not the same as the translator running. Launch a real
ARM64 game and watch it draw:

```sh
adb shell am start -n com.epicgames.fortnite/com.epicgames.fortnite.GameActivity
```

or the game that was already installed on this machine,
`com.dts.freefiremax/com.dts.freefireth.FFMainActivity`.

Then check the evidence that it is *translating* and not falling back:

```sh
adb shell 'cat /proc/$(pidof com.dts.freefiremax)/maps | grep -i houdini'
```

The process must have `libhoudini.so` mapped — and, because the shim patches
the mapping in memory, the mapping's bytes at the patch sites differ from the
file. `verify.sh` does exactly that comparison and is in the bundle.

**Launch games fullscreen and immersive.** A freeform window is a different
device as far as the game is concerned, so two runs are not comparable.

---

## 8. Traps already paid for

Each of these has cost time on the reference machine. They are not
hypothetical.

* **`adb root` restarts adbd.** Wait for the root shell before sending
  anything. A command sent in between runs as `shell` and fails quietly — and
  a "remount" that quietly did nothing leaves `/system` read-only, which looks
  like the installer worked.
* **`adb shell` eats stdin inside a loop.** Redirect `</dev/null` on every
  `adb shell` that runs inside a `while read` loop, or the first call swallows
  the rest of your list.
* **A failed `test` inside a command substitution is fatal under `set -e`.**
  `X=$(test -f /path && echo yes)` aborts the script when the file is absent.
  A query that finds nothing is an answer, not an error.
* **`sed` exits 0 even when it matched nothing.** Check the *result*, not the
  exit status.
* **`ls` on this platform prints `Invalid argument` for a path that does not
  exist** — ENOENT comes out as EINVAL. `stat` tells the truth; `[ -e path ]`
  is better still.
* **A `ls` on a non-matching glob exits 2** and aborts a `set -e` script.
* **logcat's buffer rolls over within minutes.** The boot-time `patch summary`
  is gone by the time a human looks. Capture it on the host across the reboot,
  which is what the installer does.
* **A module that loads is not proof that the module you built is the one that
  loaded.** After any install that changes a library, compare the sha256 on
  the device against the sha256 of the build you pushed.
* **`ro.*` properties are write-once and `exported_default_prop`.** A vendor
  shell may never set them, and init refuses to overwrite one that already
  exists. Change them in `build.prop` and reboot.
* **Two init scripts registering the same binfmt names** fail the second time
  with `File exists` on every boot. The binfmt registration is
  property-triggered, so a stock `init.houdini.rc` (triggered on
  `…=libhoudini.so`) never fires while the bridge is `libnb.so` — it is not
  the problem, and it must not be deleted.
* **The device's adb address is not a constant.** It is on wifi and takes its
  address from the AP's DHCP server.

---

## 9. What to send back

Whatever the outcome, these are the artefacts that make it diagnosable:

1. the **`patch summary`** line and the `error_print` lines around it, from
   the host-side boot log;
2. the **file-vs-memory comparison** output (27 lines);
3. `logcat -b all -v threadtime` and `dmesg` from a run that fails;
4. `cat /proc/cpuinfo`;
5. the digests of the three files on the device.

The bundle's `collect-logs.sh` gathers 2–5, but it must be run **as root**, or
`dmesg` and the zygote's `/proc/<pid>/maps` come back empty and the bundle
proves nothing. That is exactly what happened the first time.

---

## 10. Reference

| what | where |
|---|---|
| the shim's source, the patch table, the engine | <https://github.com/SGNight/libnb> |
| the patch table in C++ | `src/houdini_17_39885_patches.cpp` |
| the patch engine | `src/patch_engine.cpp` |
| the shim (dlopen, patch, forward) | `src/main.cpp` |
| the offline gate that checks the table against a blob | `tools/check-patches.py` |
| the release (binaries + scripts) | <https://github.com/SGNight/libnb/releases/tag/v0.2.0> |
| the full written analysis | the port's `docs/libhoudini/10-cpu-vendor-gate.md` |
| the IDA 9.4 scripts and raw output | `/run/media/lenovo/Dev/libhoudini/cpu-vendor-gate/` (reference machine) |

The reference machine is Intel (`GenuineIntel`, Core i7-14650HX). Everything in
this document was measured **there**; the patch is provably inert on Intel and
provably *applied* in memory. What is unproven is AMD translation — that is
the whole point of your session.
