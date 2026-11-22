/*
 * The patch table for Intel Houdini 17.0.0_z.39885.g
 * (the translator shipped in the Android 17 GoogleBook image,
 *  build id 2747b95bd407148e139ca403d595f9f954561741).
 *
 * This is the build that ships in Android 17 (GoogleBook).  Its addresses are
 * NOT the ones in the upstream test_libnb project -- that one carries tables
 * for houdini 11/12/13/14, and every byte in a houdini image moves between
 * releases, so a table from another build must never be reused here.
 *
 * The three bytes below are the fixes the stock blob needs before ARM64
 * games run.  They are applied here, in memory, at load time, so the Intel
 * blob itself ships unmodified.
 *
 * ---------------------------------------------------------------------------
 * 1+2.  pool-B workspace count: 1 -> 16      (vaddr 0x291357, 0x2917cc)
 * ---------------------------------------------------------------------------
 * Houdini translates guest code in a *workspace* taken from a free-list
 * bitmap.  Pool A holds the translator's worker threads; pool B holds the
 * workspaces that GUEST THREADS execute translated code in.
 *
 * The stock blob ships pool B = 1, hard-coded as the immediate of two
 * "movl $1, pool_b_count(%rip)" instructions:
 *
 *     0x291351  c7 05 81 9b 5e 00 01 00 00 00   movl $1, 0x87aedc
 *     0x2917c6  c7 05 0c 97 5e 00 01 00 00 00   movl $1, 0x87aedc
 *
 * A guest thread returns its workspace only when the THREAD EXITS, not when
 * the translated block finishes.  With one workspace, the second guest thread
 * that needs one spins forever in the raw sched_yield loop at 0x291c20: no
 * timeout, no abort, no fallback.  The app freezes with every core at 100 %
 * and only a new process clears it.
 *
 * Changing the immediate from 1 to 16 gives sixteen guest threads a
 * workspace each.  The free bitmap is a single u32, so 16 is well inside
 * the limit of 31.
 *
 * ---------------------------------------------------------------------------
 * 3.  shared-ring translation path: unreachable   (vaddr 0x445d11)
 * ---------------------------------------------------------------------------
 * For every translation request Houdini decides between translating INLINE
 * and handing the request to a shared "contexts ring", with one global
 * counter:
 *
 *     0x445d0b  83 3d 5a e9 22 00 02   cmp dword [0x67466c], 2
 *     0x445d12  0f 83 c6 09 00 00      jae 0x4466de   ; -> ring consumer
 *
 * The counter starts at 1.  Six direct stores and one INDIRECT writer (which
 * saves the counter's address in a struct field and stores through it later)
 * raise it to 2.  At 2, the `jae` is taken and the request goes to the ring
 * consumer at 0x291a70.
 *
 * But the ring only exists after the pool initialiser at 0x291550 has run,
 * and the initialiser is only reached from the dispatcher at 0x472e10,
 * which only runs on the EIGHTH translation request of a context
 * (cmp ecx, 8 at 0x4464ce).  If the counter reaches 2 first, the guest
 * thread takes the ring path, there is no ring, and the process spins in the
 * ring-empty wait at 0x291b42 forever: THE GAME NEVER DRAWS A FIRST FRAME.
 *
 * The immediate of the `cmp` is a sign-extended byte, so changing it from
 * 02 to ff compares against -1: `jae` is then taken only when the counter is
 * >= 0xffffffff, i.e. never.  One byte, and it also covers the indirect
 * writer that a per-site patch cannot reach.
 *
 * Note that the counter itself still reads 2 in a healthy process -- what
 * matters is whether the ring PATH is taken, not what the counter says.
 */

#include <cstddef>

#include <patches.h>

namespace libnb {

namespace {

// vaddr, expect (unpatched), replace, name, what
const PatchSite kHoudini17Sites[] = {
    {0x291357, 0x01, 0x10, "pool_b_reset",
     "pool-B workspace count 1 -> 16 (the reset path)"},
    {0x2917cc, 0x01, 0x10, "pool_b_init",
     "pool-B workspace count 1 -> 16 (the gate function)"},
    {0x445d11, 0x02, 0xff, "ring_path_test",
     "shared-ring translation path made unreachable (compare against -1)"},
};

// The pool-B count itself, 0x87aedc.  It lives in .bss, so it reads 0 until
// the pool initialiser runs.  If it already reads 1 here, the pool was
// sized by the UNPATCHED code before we got to patch it, and the patched
// byte never governed the pool size -- which would show up later as a
// pool-B deadlock.
const BridgeDiagnostic kHoudini17Diagnostics[] = {
    {0x87aedc, "pool_b_count", 0},
};

}  // namespace

PatchSite const* BridgePatchSites(size_t* count) {
  *count = sizeof(kHoudini17Sites) / sizeof(kHoudini17Sites[0]);
  return kHoudini17Sites;
}

BridgeDiagnostic const* BridgeDiagnostics(size_t* count) {
  *count = sizeof(kHoudini17Diagnostics) / sizeof(kHoudini17Diagnostics[0]);
  return kHoudini17Diagnostics;
}

const char* BridgeBuildId() {
  return "2747b95bd407148e139ca403d595f9f954561741";
}

const char* BridgeVersionString() {
  return "Intel Houdini 17.0.0_z.39885.g";
}

}  // namespace libnb
