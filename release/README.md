# libnb — AMD hot-swap bundle

`libnb.so` is the native bridge on an x86_64 Android 17 device. It loads
Intel's Houdini translator and **patches 27 bytes of it in memory** — 24 of
them to take out the translator's `"GenuineIntel"` check, so the translator
also runs on an AMD CPU.

Nothing is patched on disk: the translator file on the device keeps Intel's
bytes. The patch lives in the shim, in memory, in every process that uses it.

## What you need

* an AMD x86_64 machine running this port, with `adb` connected;
* root on the device (`adb root` — the installer does it for you).

No rebuild, no reflash: the bundle hot-swaps the files into a running
`/system` and changes one property.

## Install

```sh
tar xzf libnb-amd-v0.2.0.tar.gz
cd libnb-amd-v0.2.0
./install.sh
```

The installer backs up what it replaces into `/data/local/tmp/libnb-amd-backup`,
writes the files into `/system`, sets `ro.dalvik.vm.native.bridge=libnb.so`,
puts `/system` back read-only and reboots. It checks the result of every
step, not just the exit status.

## Verify

```sh
./verify.sh
```

It prints, for each of the 27 patch sites, the byte in the **file** (Intel's)
and the byte in the **running zygote's memory** (patched):

```
    ok       @0x291357  file=01 (stock blob)  memory=10 (patched)
    ok       @0x00291dc1  file=43 (stock blob)  memory=00 (patched)
    ...
    ok       @0x004947d8  file=04 (stock blob)  memory=00 (patched)
OK: libnb is the bridge and the patch is in memory only
```

That disagreement is the proof: a blob patched on disk would show the same
bytes in both places, and a shim that did not run would show Intel's bytes in
memory too.

The shim's own log line (`patch summary: 27 applied, 0 already present, 0
failed, 27/27 verified live`) is a confirmation, not the evidence — it is
written at boot and logcat's 256 KiB buffer overwrites it within a couple of
minutes. `install.sh` captures it on the host into `logs/libnb-boot.log`.

## Test a game

```sh
adb shell settings put global policy_control 'immersive.full=*'
adb shell am start -n <package>/<activity> --windowingMode 1
```

Fullscreen and immersive, or the game measures a different screen than it
would on a phone. Look for a drawn first frame and a usable frame rate.

## If it does not work

```sh
./collect-logs.sh
```

writes `logs/amd-test-<timestamp>.tar.gz` with the host's `/proc/cpuinfo`
(the proof the CPU really was AMD), the shim's log, logcat, `dmesg` and the
file digests. **Send that tarball back** — it is the whole diagnosis.

## Roll back

```sh
./rollback.sh
```

## What is in the bundle

```
lib/libnb.so            the patched native bridge   <- the whole fix
lib/houdini64           the binfmt runner, loading through libnb.so
lib/cpuinfo.arm64.txt   the CPU identity the translator serves to the guest
binfmt/arm64_exe        the binfmt registration strings
binfmt/arm64_dyn
patch-sites.txt         where the patch goes (data, for verify.sh)
install.sh verify.sh rollback.sh collect-logs.sh
SHA256SUMS
```

Intel's translator (`libhoudini.so`) is **not** in here: it is proprietary and
already on the device. The installer checks the device's copy against the
stock digest and refuses to continue if it is not that build.

## Known limits

* **This has never run on AMD hardware.** The patch is proven to land in
  memory and to change nothing on Intel; whether the translator then works on
  AMD is what this bundle is for. A crash or a hang is a possible answer.
* **Bare metal, no VM.** The translator refuses to run when the hypervisor
  CPUID bit is set.
* **BMI1 and BMI2 must be present**, SGX/HLE/RTM absent — true of every AMD
  CPU of the last decade.
* On AMD the translator still takes Intel's code path. The patch only stops
  it from *refusing* to run.

The shim is MIT. Intel's translator is Intel's and is not covered by that.
