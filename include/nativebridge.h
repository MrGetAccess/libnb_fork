/*
 * Copyright (C) 2014 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/*
 * The native-bridge contract, copied from
 *   art/libnativebridge/include/nativebridge/native_bridge.h
 * of this tree (Android 17, interface version 8) with the ART-side entry
 * points removed -- a bridge *implementation* only needs the two structs.
 *
 * The struct layout below IS the ABI: ART dlsym()s the symbol
 * "NativeBridgeItf" and calls through this table, so the field order and
 * the types must match ART's header byte for byte.  Do not "improve" it.
 */

#ifndef LIBNB_NATIVEBRIDGE_H_
#define LIBNB_NATIVEBRIDGE_H_

#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

#include "jni.h"

#ifdef __cplusplus
namespace android {
extern "C" {
#endif  // __cplusplus

enum JNICallType {
  kJNICallTypeRegular = 1,
  kJNICallTypeCriticalNative = 2,
};

struct NativeBridgeRuntimeCallbacks;
struct NativeBridgeRuntimeValues;

// Function pointer type for sigaction. This is mostly the signature of a signal handler, except
// for the return type. The runtime needs to know whether the signal was handled or should be given
// to the chain.
typedef bool (*NativeBridgeSignalHandlerFn)(int, siginfo_t*, void*);  // NOLINT

struct native_bridge_namespace_t;

// Native bridge interfaces to runtime.
struct NativeBridgeCallbacks {
  // Version number of the interface.
  uint32_t version;

  // Initialize native bridge. Native bridge's internal implementation must ensure MT safety and
  // that the native bridge is initialized only once. Thus it is OK to call this interface for an
  // already initialized native bridge.
  //
  // Parameters:
  //   runtime_cbs [IN] the pointer to NativeBridgeRuntimeCallbacks.
  // Returns:
  //   true if initialization was successful.
  bool (*initialize)(const struct NativeBridgeRuntimeCallbacks* runtime_cbs,
                     const char* private_dir, const char* instruction_set);

  // Load a shared library that is supported by the native bridge.
  void* (*loadLibrary)(const char* libpath, int flag);

  // Get a native bridge trampoline for specified native method.
  void* (*getTrampoline)(void* handle, const char* name, const char* shorty, uint32_t len);

  // Check whether library paths are supported by the native bridge.
  bool (*isSupported)(const char* libpath);

  // Provide environment values required by the app running with native bridge according to the
  // instruction set.
  const struct NativeBridgeRuntimeValues* (*getAppEnv)(const char* instruction_set);

  // Added callbacks in version 2.

  // Check whether the bridge is compatible with the given version.
  bool (*isCompatibleWith)(uint32_t bridge_version);

  // A callback to retrieve a native bridge's signal handler for the specified signal.
  NativeBridgeSignalHandlerFn (*getSignalHandler)(int signal);

  // Added callbacks in version 3.

  // Decrements the reference count on the dynamic library handle.
  int (*unloadLibrary)(void* handle);

  // Dump the last failure message of native bridge when fail to load library
  // or lookup symbol.
  const char* (*getError)();

  // Check whether library paths are supported by the native bridge.
  bool (*isPathSupported)(const char* library_path);

  // Initializes anonymous namespace.
  bool (*initAnonymousNamespace)(const char* public_ns_sonames,
                                  const char* anon_ns_library_path);

  // Create new namespace in which native libraries will be loaded.
  struct native_bridge_namespace_t* (*createNamespace)(const char* name,
                                                       const char* ld_library_path,
                                                       const char* default_library_path,
                                                       uint64_t type,
                                                       const char* permitted_when_isolated_path,
                                                       struct native_bridge_namespace_t* parent_ns);

  // Creates a link which shares some libraries from one namespace to another.
  bool (*linkNamespaces)(struct native_bridge_namespace_t* from,
                         struct native_bridge_namespace_t* to,
                         const char* shared_libs_sonames);

  // Load a shared library with namespace key that is supported by the native bridge.
  void* (*loadLibraryExt)(const char* libpath, int flag,
                           struct native_bridge_namespace_t* ns);

  // Get native bridge version of vendor namespace.
  struct native_bridge_namespace_t* (*getVendorNamespace)();

  // Get native bridge version of exported namespace.
  struct native_bridge_namespace_t* (*getExportedNamespace)(const char* name);

  // If native bridge is used in app-zygote (in doPreload()) this callback is
  // required to clean-up the environment before the fork (see b/146904103).
  void (*preZygoteFork)();

  // This replaces previous getTrampoline call starting with version 7 of the
  // interface.
  void* (*getTrampolineWithJNICallType)(void* handle,
                                        const char* name,
                                        const char* shorty,
                                        uint32_t len,
                                        enum JNICallType jni_call_type);

  // Get native bridge trampoline for specified native method implementation pointer.
  void* (*getTrampolineForFunctionPointer)(const void* method,
                                            const char* shorty,
                                            uint32_t len,
                                            enum JNICallType jni_call_type);

  // Introduced in: version 8
  bool (*isNativeBridgeFunctionPointer)(const void* method);
};

// Runtime interfaces to native bridge.
struct NativeBridgeRuntimeCallbacks {
  // Get shorty of a Java method.
  const char* (*getMethodShorty)(JNIEnv* env, jmethodID mid);

  // Get number of native methods for specified class.
  uint32_t (*getNativeMethodCount)(JNIEnv* env, jclass clazz);

  // Get at most 'method_count' native methods for specified class 'clazz'.
  uint32_t (*getNativeMethods)(JNIEnv* env, jclass clazz, JNINativeMethod* methods,
                               uint32_t method_count);
};

#ifdef __cplusplus
}  // extern "C"
}  // namespace android
#endif  // __cplusplus

#endif  // LIBNB_NATIVEBRIDGE_H_
