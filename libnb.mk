# libnb.mk -- the product-side wiring for the native bridge.
#
# Include it from your product's device.mk:
#
#   include $(LOCAL_PATH)/libnb/libnb.mk
#
# Two things cannot be set here, because they are board variables, so they go
# in your BoardConfig.mk instead:
#
#   TARGET_NATIVE_BRIDGE_ABI := arm64-v8a
#   BOARD_VENDOR_SEPOLICY_DIRS += <tree>/device/<vendor>/<device>/libnb/sepolicy
#
# TARGET_NATIVE_BRIDGE_ABI is what puts arm64 into the framework's abilist at
# all: without it no arm64 app is ever offered, and nothing below matters.
# The sepolicy directory carries the two permissions init needs to register
# the binfmt entries -- without them the arm64 exec path is silently not
# registered on an enforcing build.
#
# If libnb does not live under your product's device directory, it also needs
# its own Soong namespace:
#
#   PRODUCT_SOONG_NAMESPACES += <tree>/device/<vendor>/<device>/libnb

# Where this file lives.  Deliberately NOT $(call my-dir): that macro evals
# LOCAL_MODULE_MAKEFILE as a side effect, which would misattribute every
# module the including makefile defines after this include.
LIBNB_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))

PRODUCT_PACKAGES += \
    libnb

# The bridge ART loads.  ART reads this in the zygote and dlopen()s that exact
# name (frameworks/base/core/jni/AndroidRuntime.cpp).  Anything else and there
# is no bridge at all.
PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.native.bridge=libnb.so

# Which ISA an arm guest is translated to.  The framework reads
# ro.dalvik.vm.isa.<guest isa> to decide that an arm64 app can run here at all
# (art/libartservice, Utils.getTranslatedIsa).
PRODUCT_SYSTEM_PROPERTIES += \
    ro.dalvik.vm.isa.arm64=x86_64 \
    ro.dalvik.vm.isa.arm=x86

# Nothing in ART and nothing in the translator reads this one: the translator's
# only properties are ro.hardware.egl and ro.product.device.  It is the flag
# AOSP's own riscv bridge (berberis) gates its binfmt rc on, and it is part
# of the translator's documented property set -- so it is set for parity, and
# it costs nothing.
PRODUCT_SYSTEM_PROPERTIES += \
    ro.enable.native.bridge.exec=1

# The init rc that registers the binfmt entries.  It replaces the translator
# repo's own init.houdini.rc, which registers on
# ro.dalvik.vm.native.bridge=libhoudini.so and therefore does nothing at all
# once the bridge is renamed.  Do not copy that one as well: two rcs writing
# the same registration fail the second time with "File exists" on every boot.
PRODUCT_COPY_FILES += \
    $(LIBNB_DIR)/etc/init/init.libnb.rc:$(TARGET_COPY_OUT_SYSTEM)/etc/init/init.libnb.rc
