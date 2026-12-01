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

* the `patch summary` says **`7 applied`** → the gate is gone and the
  translator is failing for a *different* reason (go to §7);
* the `patch summary` says **`0 applied, 7 failed`** → the shim never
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

Four code sites, four guard branches, twelve vendor comparisons. Each
site does this:

```asm
    <guard>                     ; a conditional branch that skips the check
    cpuid                       ; leaf 0: EAX=max leaf, EBX/ECX/EDX = vendor string
    cmp  ebx, 0x756E6547        ; "Genu"
    jnz  <mismatch>             ; <-- one branch per register
    cmp  edx, 0x49656E69        ; "ineI"
    jnz  <mismatch>
    cmp  ecx, 0x6C65746E        ; "ntel"
    jnz  <mismatch>
    <the check falls through to here>
```

The guard's target is that last address: **the instruction the check falls
through to**. So making the guard unconditional skips the whole check and
lands exactly where the check would have landed.

`0x756E6547` / `0x49656E69` / `0x6C65746E` are `"Genu"` / `"ineI"` / `"ntel"`.
A byte-level sweep of the whole `.text` found exactly **4** hits of each and
**zero** hits of `"Auth"` / `"enti"` / `"cAMD"` (`0x68747541` / `0x69746E65` /
`0x444D4163`) — the census is exhaustive, because the constants are distinctive
enough that a raw search cannot miss them.

The first three sites are wrapped in a self-decaying counter, so the check
fires on the **very first call**: the counter/threshold pairs live in `.data`,
pre-initialised to 10, and the test is `++counter > threshold` → `11 > 10`.

### The four sites and what each does on a non-Intel CPU

| # | function | what it is | on a non-Intel CPU (re-read from IDA 9.5) |
|---|---|---|---|
| 1 | `sub_291CF0` @ `0x291CF0` | pool / CPU bring-up | mismatch handler `0x292008`: builds the error, logs it (`sub_47B050`), then **falls into the next function** — the pool is never brought up |
| 2 | `sub_292B40` @ `0x292B40` | per-CPU pool init, once per core | mismatch handler `0x292E29`: logs the error, then **retries the next CPU** (`mov edi, 4…7` / `call sub_292B40`) — every core reports the error and no pool is initialised |
| 3 | `sub_445B70` @ `0x445B70` | **the translation dispatcher** — the hot path | mismatch handler `0x4466ED`: logs the error, then `sub_D9F80` — **fatal** |
| 4 | `sub_4946B1` @ `0x4946B1` | the CPU-feature library that feeds the translator's capability tier | **the compares never run on the shipped path** (see below) |

Site 4's three compares are reached only through the escape hatch being
*closed*: the caller copies its first argument into `ebp` (`mov ebp, eax` at
`0x494756`) and the guard is `test ebp, ebp` / `je 0x4947DB`, so a zero
argument skips the compares entirely. The live caller is the wrapper
`sub_495461` (`xor eax, eax` at `0x495466`), which passes **zero** — so on
the shipped path the vendor string at that site is never compared. The only
wrapper that passes **one** (`0x49469F`) has **no callers at all**, by code
or by pointer. That is why the byte at `0x4947AF` is kept anyway: the compare
is dead today, not absent.

If that dead path is ever taken, the mismatch handler at `0x494CD4` publishes
an **empty** feature bitmap into `xmmword_9F9C80` and returns 0 — it never
writes `xmmword_9F9C90`, which is the global the caller waits for:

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
strategies. Neither is written on that path, so the translator would **hang in
CPU-feature detection before translating a single block**: not a crash, a
100 %-CPU spin. On the shipped path this does not happen — the escape hatch
is taken and the bitmap is published normally.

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
* **there is no hypervisor-bit refusal.** An earlier version of this
  document claimed the blob refuses to run when CPUID leaf 1 ECX bit 30 is
  set. That was wrong twice over: bit 30 is `RDRAND`, the hypervisor bit is
  bit 15, and a sweep of the whole `.text` for a test against `0x8000`
  finds **nothing** — the translator does not care whether it is virtualised.
* **the CPU-feature library is a feature engine, not a vendor check.** It
  demands about ninety host features one at a time (`sub_496244`), each one
  looked up in a 92-entry table at `0x9F9CB0` (`sub_4961E8`); the entry
  holds the bit the feature occupies in the published bitmap, and the entry
  that has no bit — id 32, `KNCNI`, Intel's Knights Corner — is the only one
  that can fail a demand. Nothing else in the table is refused, and id 32 is
  never demanded, so **the feature chain cannot fail on AMD**. It reads
  leaves 1, 7, `0x80000001`, `0x80000008`, `0x14`, `0x19` and `0x24` —
  the AMD-extended leaves are read on purpose.
* **Intel left an escape hatch for exactly this:** the library reads the
  environment variable **`INTEL_ISA_DISABLE`** (`0x494BC3`) and accepts a
  comma-separated list of feature names to switch off. That is a way to take
  an ISA feature away from the translator **without patching a byte** — try
  it before reaching for a patch if the translator refuses a feature.

**So the vendor string is the only thing standing in the way — and if the
translator still refuses after the patch lands, it is not the vendor string
any more.**

---

## 6. The patch

### Method: make the guard unconditional, do not rewrite the comparison

Each of the four checks sits behind a two-byte conditional branch — a `jcc rel8` — that
skips over it, and **the guard's target is the instruction the check falls
through to**. Writing `0xeb` (`jmp rel8`) over the guard's opcode turns it into
an unconditional jump: the displacement is untouched, so the target does not
move, and the whole check is skipped. **One byte per site, four bytes for the
whole gate.**

This is the safest possible edit, and the reasons matter:

* it is **flag-neutral**. The instruction the guard jumps to is a fresh
  `cmp` / `lea` / `mov`, so the flags the guard left behind are dead before
  anything reads them. The translator's own flag-sensitive code is unaffected.
* it is **control-flow-neutral on Intel**. On an Intel CPU the comparison
  *succeeds*, so the check was never going to fail — and nothing outside the
  check reads what it computes: the three registers `cpuid` filled are read only
  inside the check block, and the counter/threshold pair each guard keeps in
  `.data` is read and written only inside its own function. The patch changes
  nothing at all on the reference machine — it is measured to be inert there.
* it is **vendor-agnostic**. It does not compare against `"AuthenticAMD"`, so
  it does not care what the vendor string actually is.

**Rejected alternatives, and why:** flipping the vendor branches to `jz` breaks
Intel (they would take the mismatch path on every Intel machine); NOPping a
vendor opcode leaves the `test eax,[rbp+disp32]` behind; rewriting the
immediates to `"AuthenticAMD"` is vendor-specific and would break every other CPU;
NOPping six bytes at each of the twelve vendor branches is 72 bytes instead
of 4. Zeroing the `rel32` of the twelve vendor branches — the patch this one
replaces — is the same effect in 24 bytes, and it leaves the check itself
running.

### The four guards, with their bytes

`disp` is the displacement of the guard's own `jcc rel8`; the target column is
where the branch goes, which is the address the check falls through to. The
patch is the guard's opcode: `0xeb` turns `jbe`/`je` into `jmp`, and the
displacement is not touched, so the target does not move.

| # | site | guard @ | bytes | `disp` | → target | patch (vaddr) | patch byte |
|---|---|---|---|---|---|---|---|
| 1 | pool bring-up | `0x291D91` | `76 4a` | `+0x4A` | `0x291DDD` | `0x00291D91` | `76`→`eb` |
| 2 | per-CPU pool | `0x292B67` | `76 4a` | `+0x4A` | `0x292BB3` | `0x00292B67` | `76`→`eb` |
| 3 | dispatcher | `0x445BA3` | `76 4a` | `+0x4A` | `0x445BEF` | `0x00445BA3` | `76`→`eb` |
| 4 | feature library | `0x4947AF` | `74 2a` | `+0x2A` | `0x4947DB` | `0x004947AF` | `74`→`eb` |

All four targets were recomputed from the blob, and each one is the address
the check falls through to — which is what makes the unconditional jump land
where the check would have landed. ```tools/check-patches.py```
re-derives this from the blob on every run, so a new Intel build that moves
the check fails the check instead of shipping a gate that is still in place.

**4 bytes in total.**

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

**7 sites total: 4 vendor-gate bytes + 3 pool/ring bytes.**

### The site list as data

This is the exact list the shipped bundle carries as `patch-sites.txt`
(`vaddr expect replace`, one per line, comments allowed):

```
0x291357 01 10
0x2917cc 01 10
0x445d11 02 ff
0x00291d91 76 eb
0x00292b67 76 eb
0x00445ba3 76 eb
0x004947af 74 eb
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
I libnb : patch summary: 7 applied, 0 already present, 0 failed, 7/7 verified live
I libnb : pool_b_count   = 0x0 (expected before initialize: 0x0)
```

`pool_b_count` must be `0x0`: it lives in `.bss` and is written by the pool
initializer, so a non-zero value here means the pool was sized by the
*unpatched* code before the patch was applied, and the patched byte never
governed the pool size. That shows up later as a pool-B deadlock.

**b) the file-vs-memory comparison** (the primary evidence, 7 lines):

```
    ok       @0x00291d91  file=76 (stock blob)  memory=eb (patched)
    ...
OK: libnb is the bridge and the patch is in memory only
```

The two halves must **disagree**: the FILE on disk is the stock blob, the
MEMORY the zygote has mapped is patched. A statically patched blob cannot show
that difference — its file and its mapping are the same bytes. A shim that did
not run cannot show it either — the mapping holds the stock bytes.

### Step 4 — if the summary says `0 applied, 7 failed`

Read the `error_print` lines that come with it. There are only three possible
messages:

| message | meaning | what to do |
|---|---|---|
| `byte at vaddr 0x… is 0xNN, expected 0xMM -- wrong build, not patching` | the blob is not the donor | check the sha256 against §6; the device's translator is a different Intel build and needs its own patch table |
| `mprotect(…) failed: …` | the page could not be made writable | SELinux or a hardened loader; check `dmesg` for avc denials on `mprotect` |
| `no program headers for the bridge at 0x… -- nothing patched` | the engine could not find the module | the translator was loaded from somewhere unexpected; check `/proc/<pid>/maps` |

### Step 5 — if the summary says `7 applied` but the translator still fails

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
  patch summary really said `7 applied` — if it did, the spin has another
  cause and the feature library's success path needs a look.

**Read the translator's own state, not just its log.** These four globals
answer "where did it stop" in one shot, and they are all in the translator's
own `.bss`:

| address | what it is | a healthy run |
|---|---|---|
| `0x87AEDC` | pool-B workspace count | `0x10` (the patched value) |
| `0x67466C` | the translation-mode counter | `1` |
| `0x9F9C90` | the published CPU-feature bitmap | non-zero |
| `0x9F9C00` | the capability tier | non-zero |

A zero `0x9F9C90` with a zero `0x9F9C00` means the feature library never
finished; a non-zero `0x9F9C90` with a zero `0x67466C` means it finished and
the problem is the mode switch; `0x87AEDC` still at `1` means the pool
initialiser ran before the patch, or not at all.

**Do not chase `0x10002` in the binary.** That constant appears five times in
the code generator (it is a guest-code offset: `add r8, 10002h` next to
`add rdx, 10000h`), and it is **not** the translator's error code. The
`0x00010002` in the log line is the translator's own numbering, and its
strings are encrypted, so it cannot be matched to a source line statically —
it has to be read off a live run.

**Before patching anything else, try the lever Intel left:**
`INTEL_ISA_DISABLE` is read by the feature library at `0x494BC3` and takes
a comma-separated list of feature names (`avx512f`, `avx2`, …). Setting it
for the game process removes that ISA feature from the translator's feature
set without touching the binary.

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
2. the **file-vs-memory comparison** output (7 lines);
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
