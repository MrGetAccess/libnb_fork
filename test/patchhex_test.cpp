/*
 * A regression test for the bug that made the zygote die.
 *
 * bionic's do_dl_iterate_phdr() hands the callback a pointer to a
 * dl_phdr_info that lives on ITS OWN stack frame:
 *
 *     for (soinfo* si = solist_get_head(); ...) {
 *       dl_phdr_info dl_info;      // <- stack local
 *       ...
 *       rv = cb(&dl_info, sizeof(dl_phdr_info), data);
 *     }                             // <- dl_info is gone after this
 *
 * The first version of the patch engine kept that pointer and read it after
 * dl_iterate_phdr() had returned.  The program-header pointer came back as
 * garbage, the first read of it was a SIGSEGV, and the zygote died inside
 * Runtime::Init -- which does not look like a crash in a shim, it looks like
 * a device that boot-loops.
 *
 * So the test is about LIFETIME, not about arithmetic: the fields the
 * callback copies out have to be readable AFTER the call, and the copy has to
 * agree with what the callback saw while it was still valid.
 *
 * It runs on the host: glibc's dl_iterate_phdr() has the same shape (the
 * dl_phdr_info it passes is a stack local of the caller), so the same trap
 * is caught here.
 *
 * Build: see CMakeLists.txt (target libnb_tests).
 */
#include <dlfcn.h>
#include <link.h>
#include <stdio.h>
#include <string.h>

#include "nbtools/patchHex.h"

namespace {

int g_failures = 0;

void check(bool ok, const char* what) {
  printf("%-5s %s\n", ok ? "ok" : "FAIL", what);
  if (!ok) g_failures++;
}

// The base address of the module that contains `addr`.
uintptr_t BaseOf(void* addr) {
  Dl_info info;
  memset(&info, 0, sizeof(info));
  if (dladdr(addr, &info) == 0 || info.dli_fbase == nullptr) return 0;
  return reinterpret_cast<uintptr_t>(info.dli_fbase);
}

}  // namespace

int main() {
  // The module to look for: a SHARED library.
  //
  // Not the executable: for the main program dladdr() gives the mapping base
  // while dl_iterate_phdr() reports the load bias, and for a PIE those differ
  // (the bias is 0).  For a shared library the first LOAD segment starts at
  // vaddr 0, so the bias IS the mapping base and the two agree -- which is
  // the case libnb actually has to handle (the translator).
  void* handle = dlopen("libm.so.6", RTLD_NOW | RTLD_GLOBAL);
  void* symbol = handle != nullptr ? dlsym(handle, "cos") : nullptr;
  if (symbol == nullptr) {
    handle = dlopen("libc.so.6", RTLD_NOW | RTLD_GLOBAL);
    symbol = handle != nullptr ? dlsym(handle, "printf") : nullptr;
  }
  check(symbol != nullptr, "a shared library and a symbol in it could be found");
  if (symbol == nullptr) return 1;
  const uintptr_t base = BaseOf(symbol);
  check(base != 0, "dladdr found the base of that library");
  if (base == 0) return 1;

  struct Ctx {
    uintptr_t base;
    uintptr_t addr;
    const ElfW(Phdr)* phdr;
    size_t phnum;
    // What the observer callback saw WHILE it was valid.
    uintptr_t seen_addr;
    const ElfW(Phdr)* seen_phdr;
    size_t seen_phnum;
  } ctx = {base, 0, nullptr, 0, 0, nullptr, 0};

  // A callback that copies the fields, like libnb's FindModule does.
  struct Local {
    static int cb(dl_phdr_info* info, size_t /*size*/, void* arg) {
      Ctx* c = static_cast<Ctx*>(arg);
      if (static_cast<uintptr_t>(info->dlpi_addr) == c->base) {
        c->addr = static_cast<uintptr_t>(info->dlpi_addr);
        c->phdr = info->dlpi_phdr;
        c->phnum = info->dlpi_phnum;
        return 1;
      }
      return 0;
    }
  };

  // The callback sees the same values that the copied ones must hold.
  struct Observer {
    static int cb(dl_phdr_info* info, size_t /*size*/, void* arg) {
      Ctx* c = static_cast<Ctx*>(arg);
      if (static_cast<uintptr_t>(info->dlpi_addr) == c->base) {
        c->seen_addr = static_cast<uintptr_t>(info->dlpi_addr);
        c->seen_phdr = info->dlpi_phdr;
        c->seen_phnum = info->dlpi_phnum;
        return 1;
      }
      return 0;
    }
  };

  dl_iterate_phdr(Observer::cb, &ctx);
  check(ctx.seen_phnum > 0, "the callback saw a program header count");
  check(ctx.seen_phdr != nullptr, "the callback saw a program header pointer");

  // Now the real thing: libnb's FindModule, which copies.
  libnb::ModuleView view;
  view.base = base;
  dl_iterate_phdr(libnb::FindModule, &view);

  check(view.found, "FindModule found the module");
  check(view.phnum == ctx.seen_phnum, "the copied phnum matches what the callback saw");
  check(view.phdr == ctx.seen_phdr, "the copied phdr pointer matches what the callback saw");
  check(view.addr == ctx.seen_addr, "the copied load bias matches what the callback saw");

  // THE POINT OF THE TEST: the copied fields are read AFTER
  // dl_iterate_phdr() returned.  If anything kept the callback's pointer
  // instead of copying, these reads are the ones that fault.
  if (view.found && view.phdr != nullptr && view.phnum > 0) {
    bool first_is_load = false;
    for (size_t i = 0; i < view.phnum; i++) {
      if (view.phdr[i].p_type == PT_LOAD) {
        first_is_load = true;
        break;
      }
    }
    check(first_is_load, "the copied program headers are readable after the call");
  } else {
    check(false, "the copied program headers are readable after the call");
  }

  // And the helper that reads them has to work on the copy.
  libnb::ModuleView view2;
  view2.base = base;
  dl_iterate_phdr(libnb::FindModule, &view2);
  const std::string id = libnb::ModuleBuildId(view2);
  check(!id.empty(), "the GNU build id could be read from the copied headers");
  if (!id.empty()) printf("     build id %s\n", id.c_str());

  if (handle != nullptr) dlclose(handle);
  printf("%s\n", g_failures == 0 ? "PASS" : "FAIL");
  return g_failures == 0 ? 0 : 1;
}
