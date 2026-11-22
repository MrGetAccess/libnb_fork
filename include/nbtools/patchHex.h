/*
 * The patch engine.
 *
 * It patches a byte inside an already-mapped shared object, which needs three
 * things that a plain "memcpy into the file offset" does not:
 *
 *  1. the ADDRESS of the byte.  The tables in the per-build file give
 *     virtual addresses (vaddr), because that is what the RE docs use.  In
 *     this bridge the first LOAD segment has p_offset == p_vaddr == 0, so a
 *     vaddr is also the file offset -- but the engine does not rely on that:
 *     it looks the vaddr up in the module's program headers and turns it into
 *     a runtime address with the module's load bias.
 *
 *  2. WRITE permission.  .text is mapped r-x, so the page has to be
 *     mprotect()ed before it can be written, and put back the way it was
 *     afterwards.  Only the ONE page that holds the byte is touched, and
 *     only for as long as the write takes.
 *
 *     The reference implementation this is modelled on mprotect()s a hard-coded
 *     "sizeofNB" range from the load base instead.  In this bridge the RW
 *     segment (vaddr 0x640798) starts inside any range large enough to cover
 *     .text, so the final mprotect() back to r-x would strip write permission
 *     from .data/.bss and the translator would fault on its first global
 *     write.  Per-page mprotect cannot do that.
 *
 *  3. PROOF that the byte is where it is supposed to be.  Every site carries
 *     the byte the unpatched build has there.  If the byte is neither the
 *     expected one nor the replacement one, the module is a different build
 *     and nothing is written -- the shim reports it and carries on with the
 *     unpatched bridge rather than corrupting it.
 */

#ifndef LIBNB_NBTOOLS_PATCHHEX_H_
#define LIBNB_NBTOOLS_PATCHHEX_H_

#include <dlfcn.h>
#include <link.h>
#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstring>
#include <string>

#include <log.h>
#include <patches.h>

namespace libnb {

// The module we are patching, found through dl_iterate_phdr().
//
// The FIELDS are copied out of the callback's argument, and the pointer to
// the argument is NOT kept: bionic's do_dl_iterate_phdr() builds its
// dl_phdr_info on its own stack frame
//
//     for (soinfo* si = solist_get_head(); ...) {
//       dl_phdr_info dl_info;            // <- a stack local
//       ...
//       rv = cb(&dl_info, sizeof(dl_phdr_info), data);
//     }                                   // <- dl_info is gone here
//
// so the pointer is only valid while the callback runs.  Keeping it and
// reading it afterwards reads whatever the stack holds by then: the program
// header pointer comes back as a wild address, and the first read of it is a
// SIGSEGV.  That is not a theoretical hazard -- it is what the zygote hit,
// and a zygote that dies during Runtime::Init never comes up, which looks
// exactly like a device that boot-loops.
//
// dlpi_phdr itself is fine to keep: it points into the linker's program
// header array for the loaded object, which lives as long as the object does.
struct ModuleView {
  uintptr_t base = 0;
  bool found = false;
  uintptr_t addr = 0;                 // dlpi_addr: the load bias
  const ElfW(Phdr)* phdr = nullptr;   // dlpi_phdr
  size_t phnum = 0;                   // dlpi_phnum
};

inline int FindModule(dl_phdr_info* info, size_t /*size*/, void* arg) {
  ModuleView* view = static_cast<ModuleView*>(arg);
  // static_cast, not reinterpret_cast: on bionic Elf64_Addr is
  // "unsigned long long" while uintptr_t is "unsigned long", and
  // reinterpret_cast between the two is not allowed.
  if (static_cast<uintptr_t>(info->dlpi_addr) == view->base) {
    view->found = true;
    view->addr = static_cast<uintptr_t>(info->dlpi_addr);
    view->phdr = info->dlpi_phdr;
    view->phnum = info->dlpi_phnum;
    return 1;  // stop
  }
  return 0;
}

inline int ProtOf(uint32_t p_flags) {
  int prot = 0;
  if (p_flags & PF_R) prot |= PROT_READ;
  if (p_flags & PF_W) prot |= PROT_WRITE;
  if (p_flags & PF_X) prot |= PROT_EXEC;
  return prot;
}

// The PT_LOAD segment that holds `vaddr`, or nullptr.
inline const ElfW(Phdr)* SegmentFor(const ModuleView& view, uint32_t vaddr) {
  if (view.phdr == nullptr) return nullptr;
  for (size_t i = 0; i < view.phnum; i++) {
    const ElfW(Phdr)& ph = view.phdr[i];
    if (ph.p_type != PT_LOAD) continue;
    if (vaddr >= ph.p_vaddr && vaddr < ph.p_vaddr + ph.p_memsz) return &ph;
  }
  return nullptr;
}

inline uintptr_t PageDown(uintptr_t v) {
  return v & ~static_cast<uintptr_t>(0xFFF);
}

// The GNU build id of the module, as a lowercase hex string.
// Empty when the module has no build-id note.
inline std::string ModuleBuildId(const ModuleView& view) {
  if (view.phdr == nullptr) return std::string();
  for (size_t i = 0; i < view.phnum; i++) {
    const ElfW(Phdr)& ph = view.phdr[i];
    if (ph.p_type != PT_NOTE) continue;
    const char* p = reinterpret_cast<const char*>(view.addr + ph.p_vaddr);
    const char* end = p + ph.p_memsz;
    while (p + sizeof(ElfW(Nhdr)) <= end) {
      const ElfW(Nhdr)* nh = reinterpret_cast<const ElfW(Nhdr)*>(p);
      const size_t namesz = (nh->n_namesz + 3) & ~static_cast<size_t>(3);
      const size_t descsz = (nh->n_descsz + 3) & ~static_cast<size_t>(3);
      const char* name = p + sizeof(ElfW(Nhdr));
      const char* desc = name + namesz;
      if (nh->n_type == NT_GNU_BUILD_ID && nh->n_namesz == 4 &&
          memcmp(name, "GNU", 4) == 0) {
        std::string out;
        static const char kHex[] = "0123456789abcdef";
        for (size_t k = 0; k < nh->n_descsz; k++) {
          uint8_t b = static_cast<uint8_t>(desc[k]);
          out += kHex[b >> 4];
          out += kHex[b & 0xf];
        }
        return out;
      }
      p = desc + descsz;
    }
  }
  return std::string();
}

// Read a dword global out of the bridge image.  .data/.bss are mapped rw, so
// this needs no mprotect.
inline bool ReadGlobal(const ModuleView& view, uint32_t vaddr, uint32_t* out) {
  const ElfW(Phdr)* ph = SegmentFor(view, vaddr);
  if (ph == nullptr) return false;
  if (!(ph->p_flags & PF_W)) return false;
  memcpy(out, reinterpret_cast<const void*>(view.addr + vaddr), sizeof(*out));
  return true;
}

}  // namespace libnb

#endif  // LIBNB_NBTOOLS_PATCHHEX_H_
