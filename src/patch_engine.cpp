/*
 * The patch engine.
 *
 * It writes a handful of bytes into the already-mapped native bridge, and it
 * refuses to write any of them unless the byte it found is exactly the one
 * the unpatched build has there.  See include/nbtools/patchHex.h for why the
 * addressing and the mprotect() have to be done the way they are.
 */

#include <cerrno>
#include <cstring>

#include <dlfcn.h>
#include <sys/mman.h>
#include <unistd.h>

#include <log.h>
#include <nbtools/patchHex.h>
#include <patches.h>

namespace libnb {

namespace {

uintptr_t PageSize() {
  static const uintptr_t kPage = static_cast<uintptr_t>(sysconf(_SC_PAGESIZE));
  return kPage;
}

uintptr_t PageDown(uintptr_t v, uintptr_t page) {
  return v & ~(page - 1);
}

}  // namespace

void ApplyBridgePatches(void* base) {
  size_t count = 0;
  const PatchSite* sites = BridgePatchSites(&count);
  ApplyBridgePatchesWith(sites, count, base);
}

void ApplyBridgePatchesWith(const PatchSite* sites, size_t count, void* base) {
  if (sites == nullptr || count == 0) {
    info_print("no patch table for this bridge -- nothing to do");
    return;
  }

  ModuleView view;
  view.base = reinterpret_cast<uintptr_t>(base);
  if (dl_iterate_phdr(FindModule, &view) == 0 || !view.found || view.phdr == nullptr) {
    error_print("no program headers for the bridge at %p -- nothing patched", base);
    return;
  }

  const std::string want_id = BridgeBuildId();
  const std::string have_id = ModuleBuildId(view);
  if (!have_id.empty()) {
    if (!want_id.empty() && want_id != have_id) {
      warn_print("bridge build id %s, patch table is for %s -- the byte checks decide",
                 have_id.c_str(), want_id.c_str());
    } else {
      info_print("bridge build id %s (%s)", have_id.c_str(), BridgeVersionString());
    }
  }

  const uintptr_t page = PageSize();
  int applied = 0;
  int already = 0;
  int failed = 0;
  int live = 0;

  for (size_t i = 0; i < count; i++) {
    const PatchSite& s = sites[i];
    const ElfW(Phdr)* ph = SegmentFor(view, s.vaddr);
    if (ph == nullptr) {
      // Nothing here is mapped, so there is no address to write to and --
      // more importantly -- no address to READ either.  The read-back below
      // used to run over every site in the table, including this one, and
      // dereferenced base+vaddr: a wild read, and a SIGSEGV inside the
      // zygote's Runtime::Init.  That is the same class of failure as the
      // dl_iterate_phdr bug: a shim that kills the zygote does not look
      // like a crash in the shim, it looks like a device that boot-loops.
      error_print("%s: vaddr 0x%x is in no loaded segment -- not patching", s.name, s.vaddr);
      failed++;
      continue;
    }

    uint8_t* addr = reinterpret_cast<uint8_t*>(view.base + s.vaddr);
    uintptr_t page_start = PageDown(reinterpret_cast<uintptr_t>(addr), page);
    const int orig = ProtOf(ph->p_flags);
    const int want = orig | PROT_WRITE;

    if (want != orig && mprotect(reinterpret_cast<void*>(page_start), page, want) != 0) {
      error_print("%s: mprotect(%p, %lu, %d) failed: %s", s.name,
                  reinterpret_cast<void*>(page_start), static_cast<unsigned long>(page), want,
                  strerror(errno));
      failed++;
      continue;
    }

    const uint8_t cur = *addr;
    SiteResult result = SiteResult::kFailed;
    if (cur == s.replace) {
      result = SiteResult::kAlready;
      already++;
      info_print("%-14s already patched (0x%02x) at vaddr 0x%x -- %s", s.name, cur, s.vaddr, s.what);
    } else if (cur == s.expect) {
      *addr = s.replace;
      result = SiteResult::kApplied;
      applied++;
      info_print("%-14s 0x%02x -> 0x%02x at vaddr 0x%x -- %s", s.name, cur, s.replace, s.vaddr,
                 s.what);
    } else {
      failed++;
      error_print("%-14s byte at vaddr 0x%x is 0x%02x, expected 0x%02x -- wrong build, "
                  "not patching (%s)",
                  s.name, s.vaddr, cur, s.expect, s.what);
    }

    if (want != orig) {
      mprotect(reinterpret_cast<void*>(page_start), page, orig);
    }

    // Read the byte back, now that the page's protection is the way it was
    // found: a patch that is not visible in the mapping is not a patch, and
    // this is also the proof that the page really was writable.
    //
    // Only the sites that were written (or were already written) are read
    // back.  A refused site -- a vaddr in no segment, or a byte of a
    // different build -- is NOT read: its address is not known to be mapped,
    // and reading it would be a wild read.  See the note above.
    if (result == SiteResult::kApplied || result == SiteResult::kAlready) {
      const uint8_t* back = reinterpret_cast<const uint8_t*>(view.base + s.vaddr);
      if (*back == s.replace) {
        live++;
      } else {
        failed++;
        error_print("%-14s vaddr 0x%x reads 0x%02x after patching, expected 0x%02x", s.name,
                    s.vaddr, *back, s.replace);
      }
    }
  }

  info_print("patch summary: %d applied, %d already present, %d failed, %d/%d verified live",
             applied, already, failed, live, applied + already);
}

void LogBridgeDiagnostics(void* base) {
  size_t count = 0;
  const BridgeDiagnostic* diags = BridgeDiagnostics(&count);
  if (diags == nullptr || count == 0) return;

  ModuleView view;
  view.base = reinterpret_cast<uintptr_t>(base);
  if (dl_iterate_phdr(FindModule, &view) == 0 || !view.found || view.phdr == nullptr) return;

  for (size_t i = 0; i < count; i++) {
    uint32_t value = 0;
    if (!ReadGlobal(view, diags[i].vaddr, &value)) {
      warn_print("%s: vaddr 0x%x is not a readable global -- skipped", diags[i].name,
                 diags[i].vaddr);
      continue;
    }
    if (value == diags[i].expect_pre_init) {
      info_print("%-14s = 0x%x (expected before initialize: 0x%x)", diags[i].name, value,
                 diags[i].expect_pre_init);
    } else {
      warn_print("%-14s = 0x%x, expected 0x%x before initialize -- the bridge already "
                 "initialised its pools BEFORE the patch was applied, so the patched byte "
                 "never governed the pool size",
                 diags[i].name, value, diags[i].expect_pre_init);
    }
  }
}

}  // namespace libnb
