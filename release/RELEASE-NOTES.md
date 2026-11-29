# libnb v0.2.0 — Houdini on AMD

Intel's Houdini translator refuses to run unless the CPU says
`"GenuineIntel"`. This release takes that check out: the native bridge
(`libnb.so`) patches 24 bytes of the translator **in memory** — the file on
disk keeps Intel's bytes — so the translator runs on an AMD CPU.

## Use it

```sh
tar xzf libnb-amd-v0.2.0.tar.gz
cd libnb-amd-v0.2.0
./install.sh        # install and reboot
./verify.sh         # expect 27/27
./collect-logs.sh   # if it fails, send the tarball back
./rollback.sh       # undo
```

## In the bundle

`lib/libnb.so` (the fix), `lib/houdini64`, `lib/cpuinfo.arm64.txt`,
`binfmt/arm64_{exe,dyn}`, `patch-sites.txt`, the four scripts and
`SHA256SUMS`. Binaries only — no source.

Intel's `libhoudini.so` is not included: it is proprietary and already on the
device, and the installer checks the device's copy against the stock digest.

## Not proven

This has never run on AMD hardware. The patch is proven to land in memory and
to be inert on Intel; whether the translator then works on AMD is the point of
the test. Bare metal only (the translator refuses to run under a hypervisor),
and the CPU needs BMI1 and BMI2.
