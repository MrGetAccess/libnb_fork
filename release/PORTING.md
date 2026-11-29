# Adding the shim to your own tree

This is the short version of the `README.md` in `src/`. If you are adding the
shim to an AOSP tree that already runs Intel Houdini, this is all of it.

## 1. Get the two pieces

* The shim: <https://github.com/SGNight/libnb> — copy `device/<vendor>/<device>/libnb`
  into your tree.
* The translator: <https://github.com/SGNight/vendor_intel_proprietary_houdini> —
  copy it next to the shim as `houdini/`.

The translator repo ships the blob (`libhoudini.so`), its companion
(`libtcb.so`), the binfmt runner (`houdini64`) and the ARM64 guest libraries.

## 2. Wire it up

In your `device.mk`, one line:

```make
include $(LOCAL_PATH)/libnb/libnb.mk
```

In your `BoardConfig.mk`, two lines — both are board variables, so they
cannot be set from the product makefile:

```make
TARGET_NATIVE_BRIDGE_ABI := arm64-v8a
BOARD_VENDOR_SEPOLICY_DIRS += $(LOCAL_PATH)/libnb/sepolicy
```

`TARGET_NATIVE_BRIDGE_ABI` is what puts arm64 into the framework's abilist at
all: without it no arm64 app is ever offered, and nothing below matters.

## 3. The translator's own files

```make
PRODUCT_PACKAGES += \
    libhoudini \
    libtcb \
    houdini64 \
    houdini_guest_libc

include $(LOCAL_PATH)/houdini/guest-libs.mk

PRODUCT_COPY_FILES += \
    $(LOCAL_PATH)/houdini/etc/houdini/cpuinfo.arm64.txt:$(TARGET_COPY_OUT_SYSTEM)/etc/houdini/cpuinfo.arm64.txt \
    $(LOCAL_PATH)/houdini/etc/houdini/binfmt_misc/arm64_exe:$(TARGET_COPY_OUT_SYSTEM)/etc/houdini/binfmt_misc/arm64_exe \
    $(LOCAL_PATH)/houdini/etc/houdini/binfmt_misc/arm64_dyn:$(TARGET_COPY_OUT_SYSTEM)/etc/houdini/binfmt_misc/arm64_dyn
```

**Do not also copy the translator's `init.houdini.rc`.** The shim's own rc
replaces it, and two rcs writing the same binfmt registration fail the second
time with "File exists" on every boot.

## 4. Point the binfmt runner at the shim

`/system/bin/houdini64` is the binfmt_misc interpreter for arm64 binaries and
it **links** the translator directly, so it never calls a shim callback — a
shim that only patched on the first callback would leave that path unpatched.
Point it at the shim instead; the rewrite is one string in `.dynstr` and the
replacement is the same length, so no offset in the file moves:

```sh
python3 tools/patch-houdini64-bridge.py \
    --in  houdini/bin/houdini64 \
    --out houdini/bin/houdini64
```

Now `/system/bin/houdini64` → `libnb.so` → `libhoudini.so`, and the shim's
constructor patches the translator before houdini64 runs a single instruction
of it.

## 5. Build and check

```sh
m libnb
python3 tools/check-patches.py <path to libhoudini.so>
```

The check refuses to pass if the blob on disk and the patch table disagree —
a new Intel blob moves every address, and a table from another build must
never be reused.

On the device:

```sh
tools/verify-on-device.sh      # file vs memory at the patch sites
adb logcat -d -s libnb         # the patch summary
```

A green build is not evidence the patch is live. The evidence is the log line
and the disagreement between the file and the running process's memory.
