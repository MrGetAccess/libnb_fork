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
 *
 * ---------------------------------------------------------------------------
 * 4.  the GenuineIntel gate: 24 bytes, and the port's AMD support
 * ---------------------------------------------------------------------------
 * The translator compares the host CPU's vendor string against "GenuineIntel"
 * in FOUR places, and the binary contains no "AuthenticAMD" at all -- not as a
 * constant, not as a string.  There is no AMD branch and no unknown-vendor
 * branch: the blob knows one vendor.
 *
 * Each of the four sites is the same three comparisons:
 *
 *     cpuid                     ; leaf 0: EBX/ECX/EDX = the vendor string
 *     cmp  ebx, 0x756E6547      ; "Genu"
 *     jne  <mismatch>           ; <- one branch per register
 *     cmp  edx, 0x49656E69      ; "ineI"
 *     jne  <mismatch>
 *     cmp  ecx, 0x6C65746E      ; "ntel"
 *     jne  <mismatch>
 *
 * Three of the four sites are wrapped in a self-decaying counter whose
 * counter/threshold pair lives in .data, PRE-INITIALISED TO 10 -- so the
 * check runs on the very FIRST call (++counter > threshold is 11 > 10), not
 * eventually.  The fourth has an escape hatch (the vendor compares are
 * skipped when the caller's first argument is zero) and the only caller
 * passes zero, so the hatch is never used.
 *
 * On a non-Intel CPU the four sites fail like this:
 *
 *   - the CPU-feature library returns WITHOUT publishing its feature bitmap,
 *     so its caller -- and the two tier dispatchers above it -- spin forever.
 *     The translator never translates a block; it hangs at init.
 *   - the translation dispatcher reports an error and enters a trap that ends
 *     in a jump to itself.
 *   - the two pool initialisers report an error and return early, leaving the
 *     pools uninitialised.
 *
 * THE PATCH.  Each of the twelve branches is a `jnz rel32` (0F 85).  Writing
 * the rel32 to ZERO turns it into `jnz $+0`, which jumps to the instruction
 * immediately after it -- exactly where the not-taken path goes.  The branch
 * becomes a no-op, the comparison stops deciding anything, and the "Intel"
 * path is taken unconditionally, on whatever CPU the host has.
 *
 * Only the NON-ZERO displacement bytes need to be written, so each branch
 * costs exactly two single-byte edits: 24 bytes for the whole gate.
 *
 * On an Intel host the patch is INERT: the comparison already matches there,
 * so the branch was never taken, and the flags after the third `cmp` are the
 * same whether the branch is taken or not.  Nothing about an Intel run
 * changes.  The patch exists for the AMD APU case only.
 *
 * The four alternatives were considered and rejected:
 *   - flipping `jnz` to `jz` inverts the sense: on INTEL the comparison IS
 *     equal, so `jz` would be taken and the Intel host would take the
 *     mismatch path.  It breaks the port as it stands today.
 *   - NOPping the leading 0F leaves `85 <disp32>` behind, which decodes as
 *     `test eax, [rbp+disp32]` -- a memory read at an address nobody
 *     controls.  It can fault.
 *   - rewriting the `cmp` immediates to "AuthenticAMD" makes the patch
 *     vendor-specific: it would work on AMD and break the port on Intel.
 *   - NOPping all six bytes of each `jnz` is the same effect in 72 bytes
 *     instead of 24.
 *
 * The evidence, the census and the offline verification are in
 * docs/libhoudini/10-cpu-vendor-gate.md in the port's tree.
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

    // --- the GenuineIntel gate, site 1 of 4: pool bring-up (sub_291CF0) ---
    // The mismatch target is 0x292008; the three branches are the EBX, EDX
    // and ECX halves of the vendor string.
    {0x00291dc1, 0x43, 0x00, "vnd_pool_ebx",
     "GenuineIntel gate (pool init, EBX): branch neutralised"},
    {0x00291dc2, 0x02, 0x00, "vnd_pool_ebx",
     "GenuineIntel gate (pool init, EBX): branch neutralised"},
    {0x00291dcd, 0x37, 0x00, "vnd_pool_edx",
     "GenuineIntel gate (pool init, EDX): branch neutralised"},
    {0x00291dce, 0x02, 0x00, "vnd_pool_edx",
     "GenuineIntel gate (pool init, EDX): branch neutralised"},
    {0x00291dd9, 0x2b, 0x00, "vnd_pool_ecx",
     "GenuineIntel gate (pool init, ECX): branch neutralised"},
    {0x00291dda, 0x02, 0x00, "vnd_pool_ecx",
     "GenuineIntel gate (pool init, ECX): branch neutralised"},

    // --- site 2 of 4: per-CPU pool init (sub_292B40) ---
    // The mismatch target is 0x292E29.
    {0x00292b97, 0x8e, 0x00, "vnd_cpu_ebx",
     "GenuineIntel gate (per-CPU pool init, EBX): branch neutralised"},
    {0x00292b98, 0x02, 0x00, "vnd_cpu_ebx",
     "GenuineIntel gate (per-CPU pool init, EBX): branch neutralised"},
    {0x00292ba3, 0x82, 0x00, "vnd_cpu_edx",
     "GenuineIntel gate (per-CPU pool init, EDX): branch neutralised"},
    {0x00292ba4, 0x02, 0x00, "vnd_cpu_edx",
     "GenuineIntel gate (per-CPU pool init, EDX): branch neutralised"},
    {0x00292baf, 0x76, 0x00, "vnd_cpu_ecx",
     "GenuineIntel gate (per-CPU pool init, ECX): branch neutralised"},
    {0x00292bb0, 0x02, 0x00, "vnd_cpu_ecx",
     "GenuineIntel gate (per-CPU pool init, ECX): branch neutralised"},

    // --- site 3 of 4: the translation dispatcher (sub_445B70) ---
    // The mismatch target is 0x4466ED.  This is the one that traps: the
    // mismatch path reports an error and ends in a jump to itself.
    {0x00445bd3, 0x16, 0x00, "vnd_disp_ebx",
     "GenuineIntel gate (dispatcher, EBX): branch neutralised"},
    {0x00445bd4, 0x0b, 0x00, "vnd_disp_ebx",
     "GenuineIntel gate (dispatcher, EBX): branch neutralised"},
    {0x00445bdf, 0x0a, 0x00, "vnd_disp_edx",
     "GenuineIntel gate (dispatcher, EDX): branch neutralised"},
    {0x00445be0, 0x0b, 0x00, "vnd_disp_edx",
     "GenuineIntel gate (dispatcher, EDX): branch neutralised"},
    {0x00445beb, 0xfe, 0x00, "vnd_disp_ecx",
     "GenuineIntel gate (dispatcher, ECX): branch neutralised"},
    {0x00445bec, 0x0a, 0x00, "vnd_disp_ecx",
     "GenuineIntel gate (dispatcher, ECX): branch neutralised"},

    // --- site 4 of 4: the CPU-feature library (sub_4946B1) ---
    // The mismatch target is 0x494CD4.  This is the one that hangs: the
    // library returns without publishing its feature bitmap, and the two tier
    // dispatchers above it spin forever waiting for it.
    {0x004947bb, 0x15, 0x00, "vnd_feat_ebx",
     "GenuineIntel gate (cpu feature library, EBX): branch neutralised"},
    {0x004947bc, 0x05, 0x00, "vnd_feat_ebx",
     "GenuineIntel gate (cpu feature library, EBX): branch neutralised"},
    {0x004947c9, 0x07, 0x00, "vnd_feat_edx",
     "GenuineIntel gate (cpu feature library, EDX): branch neutralised"},
    {0x004947ca, 0x05, 0x00, "vnd_feat_edx",
     "GenuineIntel gate (cpu feature library, EDX): branch neutralised"},
    {0x004947d7, 0xf9, 0x00, "vnd_feat_ecx",
     "GenuineIntel gate (cpu feature library, ECX): branch neutralised"},
    {0x004947d8, 0x04, 0x00, "vnd_feat_ecx",
     "GenuineIntel gate (cpu feature library, ECX): branch neutralised"},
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
