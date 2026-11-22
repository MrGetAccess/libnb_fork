/*
 * The patch interface between the shim and the per-build patch table.
 *
 * libnb is a shim: it loads the real native bridge, patches a few bytes of
 * it in memory, and then forwards every ART callback to it.  WHICH bytes are
 * patched depends on the bridge build, so the table lives in a per-build
 * file (src/houdini_17_39885_patches.cpp) and this header is the contract
 * between the two.
 */

#ifndef LIBNB_PATCHES_H_
#define LIBNB_PATCHES_H_

#include <cstddef>
#include <cstdint>
#include <string>

// NOTE: nativebridge.h is NOT included here.  Nothing in this header needs
// it -- the patch table is plain data -- and it pulls in <jni.h>, which would
// drag the JNI headers into the host regression test as well.

namespace libnb {

// One byte to patch in the loaded bridge.
struct PatchSite {
  uint32_t vaddr;     // virtual address inside the bridge image
  uint8_t expect;     // the byte the UNPATCHED build has there
  uint8_t replace;    // the byte to write
  const char* name;   // short id, for the log
  const char* what;   // what the byte does, for the log
};

// What the patcher did with one site.
enum class SiteResult {
  kApplied,   // the byte was written
  kAlready,   // the byte already carried the replacement
  kFailed,    // the byte carried neither -> wrong build, nothing written
};

// A global in the bridge whose value proves a patch took effect.
// The engine reads it right after the module is loaded and logs it.
struct BridgeDiagnostic {
  uint32_t vaddr;
  const char* name;
  uint32_t expect_pre_init;  // the value it must have before initialize()
};

// Implemented by the per-build file.
PatchSite const* BridgePatchSites(size_t* count);
BridgeDiagnostic const* BridgeDiagnostics(size_t* count);
const char* BridgeBuildId();
const char* BridgeVersionString();

// The engine.  `base` is the load bias of the bridge module.
void ApplyBridgePatches(void* base);

// The same engine with an explicit table.
//
// The build's own table names addresses inside the Intel blob, which cannot
// be loaded on the host (it wants bionic).  With the table as an argument
// the engine can be run against a module that IS loadable here, which is
// what the host regression test does: it patches a byte in a real loaded
// object and checks that the write happened, that it is visible, and that
// the page's protection was put back the way it was.
void ApplyBridgePatchesWith(const PatchSite* sites, size_t count, void* base);

// Read the build's diagnostic globals and log them.
void LogBridgeDiagnostics(void* base);

}  // namespace libnb

#endif  // LIBNB_PATCHES_H_
