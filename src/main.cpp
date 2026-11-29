/*
 * libnb -- a native-bridge shim for Intel Houdini.
 *
 * ART loads the native bridge named in ro.dalvik.vm.native.bridge and
 * resolves ONE symbol from it: "NativeBridgeItf".  libnb is that library.
 * It loads the real translator (libhoudini.so), patches a few bytes of it in
 * memory, and then forwards every callback to it.
 *
 * Why bother, when the blob could simply be patched on disk?
 *
 *  * The Intel blob ships UNMODIFIED.  A prebuilt blob that is not the blob
 *    Intel shipped is a blob nobody can verify against Intel's own digest,
 *    and it is a blob that has to be re-made for every new Intel release.
 *    Here the patch lives in source, in this repository, next to the table
 *    that says what it does.
 *
 *  * The patch is verifiable at runtime.  Every byte carries the value the
 *    unpatched build has there, so a blob that is not the one the table was
 *    written for is detected and left alone -- with a line in logcat saying
 *    so -- instead of being corrupted.
 *
 *  * A new Intel build only needs a new table.  The engine finds the bytes
 *    through the module's program headers, so nothing here depends on where
 *    the loader put the image.
 *
 * The upstream project this is modelled on is
 * https://github.com/qwerty12356-wart/test_libnb -- it carries patch tables
 * for houdini 11/12/13/14 and for ndk_translation.  This one is for the
 * houdini 17 that ships in Android 17 (see README.md).
 */

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include <dlfcn.h>
#include <pthread.h>

#include <log.h>
#include <nativebridge.h>
#include <patches.h>

#ifndef USE_NATIVEBRIDGE
#define USE_NATIVEBRIDGE "houdini"
#endif

// Where the real translator lives.  Overridable at build time.
#ifndef REAL_BRIDGE_PATH
#define REAL_BRIDGE_PATH "/system/lib64/lib" USE_NATIVEBRIDGE ".so"
#endif

// Hand the real bridge the GUEST isa ("arm64") instead of whatever ART
// passed, because this translator is arm64-only.
//
// Off by default: the zygote path already hands the bridge the guest isa
// (dalvik_system_ZygoteHooks.cc), and the games run through that path.  It
// matters for the non-zygote path -- a bare app_process, where ART passes
// the HOST isa ("x86_64") and the translator's initialize() rejects it.
#ifdef FORCE_GUEST_ISA
static const char* const kGuestIsa = "arm64";
#endif

namespace android {

// ART dlsym()s this exact name, so it has to survive any -fvisibility=hidden.
#define LIBNB_EXPORT __attribute__((visibility("default")))

// The ABI guard.  ART's NativeBridgeCallbacks is a version field followed by
// 20 pointers: 4 + 4 padding + 160 = 168 bytes, which is exactly the size of
// the table the real translator exports.  If a future ART changes the struct,
// this fails the build instead of letting the shim pass a table that ART
// reads at the wrong offsets.
static_assert(sizeof(NativeBridgeCallbacks) == 168,
              "NativeBridgeCallbacks does not match ART's layout -- the shim would "
              "pass a table ART reads at the wrong offsets");

namespace {

void* g_handle = nullptr;
NativeBridgeCallbacks* g_cb = nullptr;
void* g_base = nullptr;
pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

// The real bridge, loaded and patched.  Idempotent.
//
// g_cb is published only AFTER the patch has landed.  A thread that finds it
// non-null on the fast path below therefore knows the translator is already
// patched -- publishing it first would let a second thread call into an
// UNPATCHED translator, and on a non-Intel host that is the difference
// between a running translator and the translator's own vendor check.
bool RealBridge() {
  if (g_cb != nullptr) return true;

  pthread_mutex_lock(&g_lock);
  if (g_cb == nullptr) {
    g_handle = dlopen(REAL_BRIDGE_PATH, RTLD_LAZY | RTLD_LOCAL);
    if (g_handle == nullptr) {
      // Fall back to the soname: the bridge may sit in another directory of
      // the same linker namespace.
      //
      // USE_NATIVEBRIDGE may or may not already carry the "lib" prefix --
      // Android.bp passes "libhoudini", CMake passes "houdini" -- so the
      // prefix is added only when it is missing.  Blindly gluing "lib" on
      // produced the nonsense name "liblibhoudini.so", which never resolves.
      const char* name = USE_NATIVEBRIDGE;
      static char soname[64];
      if (strncmp(name, "lib", 3) == 0) {
        snprintf(soname, sizeof(soname), "%s.so", name);
      } else {
        snprintf(soname, sizeof(soname), "lib%s.so", name);
      }
      g_handle = dlopen(soname, RTLD_LAZY | RTLD_LOCAL);
    }
    if (g_handle == nullptr) {
      error_print("dlopen(%s) failed: %s", REAL_BRIDGE_PATH, dlerror());
      pthread_mutex_unlock(&g_lock);
      return false;
    }

    NativeBridgeCallbacks* cb =
        reinterpret_cast<NativeBridgeCallbacks*>(dlsym(g_handle, "NativeBridgeItf"));
    if (cb == nullptr) {
      error_print("%s does not export NativeBridgeItf", REAL_BRIDGE_PATH);
      pthread_mutex_unlock(&g_lock);
      return false;
    }

    void* base = nullptr;
    Dl_info info{};
    if (dladdr(reinterpret_cast<void*>(cb), &info) != 0 && info.dli_fbase != nullptr) {
      base = info.dli_fbase;
    }

    info_print("real bridge %s loaded, NativeBridgeItf version %u", REAL_BRIDGE_PATH,
               cb->version);

    if (base != nullptr) {
      libnb::ApplyBridgePatches(base);
      libnb::LogBridgeDiagnostics(base);
      g_base = base;
    } else {
      warn_print("could not locate the load base of %s -- the bridge is NOT patched",
                 REAL_BRIDGE_PATH);
    }

    // Published last: from here on another thread may call the bridge, and it
    // has to be the patched one.
    g_cb = cb;
  }
  pthread_mutex_unlock(&g_lock);
  return g_cb != nullptr;
}

const char* IsaFor(const char* isa) {
#ifdef FORCE_GUEST_ISA
  (void)isa;
  return kGuestIsa;
#else
  return isa;
#endif
}

// Load the real bridge and patch it NOW, at load time, and not on the first
// callback.
//
// The exec path needs it: binfmt_misc hands an arm64 binary to
// /system/bin/houdini64, which LINKS the translator (libhoudini.so is its
// DT_NEEDED) and calls its symbols directly.  Nothing in that process ever
// calls a libnb callback, so a patch that waited for the first callback would
// never be applied there and the exec path would run the unpatched blob.
//
// Doing it in the constructor is also the right order in the ART path: ART
// dlopen()s libnb.so, the constructor patches the translator, and only then
// does ART call initialize().  The translator is therefore never used
// unpatched.
__attribute__((constructor)) void nb_load_bridge_at_load_time() { RealBridge(); }

// --- the forwarded callbacks ------------------------------------------------

bool nb_initialize(const NativeBridgeRuntimeCallbacks* runtime_cbs, const char* private_dir,
                   const char* isa) {
  if (!RealBridge()) return false;
  const char* use_isa = IsaFor(isa);
  info_print("initialize: private_dir=%s isa=%s (forwarded as %s)",
             private_dir ? private_dir : "(null)", isa ? isa : "(null)", use_isa);
  return g_cb->initialize(runtime_cbs, private_dir, use_isa);
}

void* nb_loadLibrary(const char* libpath, int flag) {
  if (!RealBridge()) return nullptr;
  return g_cb->loadLibrary(libpath, flag);
}

void* nb_getTrampoline(void* handle, const char* name, const char* shorty, uint32_t len) {
  if (!RealBridge()) return nullptr;
  return g_cb->getTrampoline(handle, name, shorty, len);
}

bool nb_isSupported(const char* libpath) {
  if (!RealBridge()) return false;
  return g_cb->isSupported(libpath);
}

const NativeBridgeRuntimeValues* nb_getAppEnv(const char* isa) {
  if (!RealBridge()) return nullptr;
  return g_cb->getAppEnv(IsaFor(isa));
}

bool nb_isCompatibleWith(uint32_t bridge_version) {
  if (!RealBridge()) return false;
  // The real bridge knows its own version; ask it.
  return g_cb->isCompatibleWith(bridge_version);
}

NativeBridgeSignalHandlerFn nb_getSignalHandler(int signal) {
  if (!RealBridge()) return nullptr;
  return g_cb->getSignalHandler(signal);
}

int nb_unloadLibrary(void* handle) {
  if (!RealBridge()) return -1;
  return g_cb->unloadLibrary(handle);
}

const char* nb_getError() {
  if (!RealBridge()) return "libnb: the real native bridge is not loaded";
  return g_cb->getError();
}

bool nb_isPathSupported(const char* path) {
  if (!RealBridge()) return false;
  return g_cb->isPathSupported(path);
}

bool nb_initAnonymousNamespace(const char* public_ns_sonames,
                               const char* anon_ns_library_path) {
  if (!RealBridge()) return false;
  return g_cb->initAnonymousNamespace(public_ns_sonames, anon_ns_library_path);
}

native_bridge_namespace_t* nb_createNamespace(const char* name, const char* ld_library_path,
                                              const char* default_library_path, uint64_t type,
                                              const char* permitted_when_isolated_path,
                                              native_bridge_namespace_t* parent_ns) {
  if (!RealBridge()) return nullptr;
  return g_cb->createNamespace(name, ld_library_path, default_library_path, type,
                               permitted_when_isolated_path, parent_ns);
}

bool nb_linkNamespaces(native_bridge_namespace_t* from, native_bridge_namespace_t* to,
                       const char* shared_libs_sonames) {
  if (!RealBridge()) return false;
  return g_cb->linkNamespaces(from, to, shared_libs_sonames);
}

void* nb_loadLibraryExt(const char* libpath, int flag, native_bridge_namespace_t* ns) {
  if (!RealBridge()) return nullptr;
  return g_cb->loadLibraryExt(libpath, flag, ns);
}

native_bridge_namespace_t* nb_getVendorNamespace() {
  if (!RealBridge()) return nullptr;
  return g_cb->getVendorNamespace();
}

native_bridge_namespace_t* nb_getExportedNamespace(const char* name) {
  if (!RealBridge()) return nullptr;
  return g_cb->getExportedNamespace(name);
}

void nb_preZygoteFork() {
  if (!RealBridge()) return;
  g_cb->preZygoteFork();
}

void* nb_getTrampolineWithJNICallType(void* handle, const char* name, const char* shorty,
                                      uint32_t len, enum JNICallType jni_call_type) {
  if (!RealBridge()) return nullptr;
  return g_cb->getTrampolineWithJNICallType(handle, name, shorty, len, jni_call_type);
}

void* nb_getTrampolineForFunctionPointer(const void* method, const char* shorty, uint32_t len,
                                          enum JNICallType jni_call_type) {
  if (!RealBridge()) return nullptr;
  return g_cb->getTrampolineForFunctionPointer(method, shorty, len, jni_call_type);
}

bool nb_isNativeBridgeFunctionPointer(const void* method) {
  if (!RealBridge()) return false;
  return g_cb->isNativeBridgeFunctionPointer(method);
}

__attribute__((destructor)) void on_dlclose() {
  if (g_handle != nullptr) {
    dlclose(g_handle);
    g_handle = nullptr;
    g_cb = nullptr;
    g_base = nullptr;
  }
}

}  // namespace

extern "C" {
LIBNB_EXPORT NativeBridgeCallbacks NativeBridgeItf = {
    // v1
    .version = 8,
    .initialize = nb_initialize,
    .loadLibrary = nb_loadLibrary,
    .getTrampoline = nb_getTrampoline,
    .isSupported = nb_isSupported,
    .getAppEnv = nb_getAppEnv,
    // v2
    .isCompatibleWith = nb_isCompatibleWith,
    .getSignalHandler = nb_getSignalHandler,
    // v3
    .unloadLibrary = nb_unloadLibrary,
    .getError = nb_getError,
    .isPathSupported = nb_isPathSupported,
    .initAnonymousNamespace = nb_initAnonymousNamespace,
    .createNamespace = nb_createNamespace,
    .linkNamespaces = nb_linkNamespaces,
    .loadLibraryExt = nb_loadLibraryExt,
    // v4
    .getVendorNamespace = nb_getVendorNamespace,
    // v5
    .getExportedNamespace = nb_getExportedNamespace,
    // v6
    .preZygoteFork = nb_preZygoteFork,
    // v7
    .getTrampolineWithJNICallType = nb_getTrampolineWithJNICallType,
    // v8
    .getTrampolineForFunctionPointer = nb_getTrampolineForFunctionPointer,
    .isNativeBridgeFunctionPointer = nb_isNativeBridgeFunctionPointer,
};
}

}  // namespace android
