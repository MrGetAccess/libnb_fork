# The patch-engine regression test -- a HOST build.
#
# It is deliberately separate from the top-level CMakeLists.txt: that one
# cross-compiles for Android (CMAKE_SYSTEM_NAME Android), and this test has
# to run on the machine, with no NDK and no device.
#
#   cmake -S test -B /tmp/libnb-test
#   cmake --build /tmp/libnb-test
#   ctest --test-dir /tmp/libnb-test --output-on-failure
#
# What it guards: bionic's dl_iterate_phdr() hands the callback a
# dl_phdr_info that lives on the LINKER's stack frame, so keeping that
# pointer and reading it after the call returns reads clobbered stack.  The
# first version of the patch engine did exactly that and the zygote died
# inside Runtime::Init -- a boot loop, not a crash in a shim.

cmake_minimum_required(VERSION 3.22)
# C as well as C++: the probe module the engine test patches is a C file, so
# that its exported symbols have the plain names dlsym() looks for.
project(libnb_patchhex_test C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

add_executable(patchhex_test patchhex_test.cpp)

target_include_directories(patchhex_test PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    # The host stand-in for <android/log.h>; nothing that ships includes it.
    ${CMAKE_CURRENT_SOURCE_DIR}
)

target_compile_options(patchhex_test PRIVATE -Wall -Wextra)

find_library(ANDROID_LOG_LIB log)
if(ANDROID_LOG_LIB)
    # A host liblog, if the machine has one; otherwise the stub above is used.
    target_link_libraries(patchhex_test PRIVATE ${ANDROID_LOG_LIB})
endif()

target_link_libraries(patchhex_test PRIVATE dl)

enable_testing()
add_test(NAME patchhex_test COMMAND patchhex_test)

# --- the engine, on a real loaded module -------------------------------------

# A shared object with three known bytes in it, for the engine to patch.
add_library(probe_target SHARED probe_target.c)
set_target_properties(probe_target PROPERTIES
    LIBRARY_OUTPUT_DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}
)

# The engine itself, plus the build's patch table (the table names addresses
# inside the Intel blob, so the test supplies its own).
file(GLOB BRIDGE_PATCH_TABLE ${CMAKE_CURRENT_SOURCE_DIR}/../src/houdini_*_patches.cpp)
if(BRIDGE_PATCH_TABLE)
    add_executable(patch_engine_test
        patch_engine_test.cpp
        ${CMAKE_CURRENT_SOURCE_DIR}/../src/patch_engine.cpp
        ${BRIDGE_PATCH_TABLE}
    )
    target_include_directories(patch_engine_test PRIVATE
        ${CMAKE_CURRENT_SOURCE_DIR}/../include
        ${CMAKE_CURRENT_SOURCE_DIR}
    )
    target_compile_options(patch_engine_test PRIVATE -Wall -Wextra)
    target_link_libraries(patch_engine_test PRIVATE dl)
    add_test(NAME patch_engine_test
             COMMAND patch_engine_test ${CMAKE_CURRENT_BINARY_DIR}/libprobe_target.so)
endif()
