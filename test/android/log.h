/*
 * A host stand-in for Android's <android/log.h>, so the patch-engine test can
 * be built and run on the workstation.
 *
 * It is ONLY for the host test: nothing that goes into the image includes it.
 * The real header comes from system/logging/liblog/include.
 */
#ifndef LIBNB_TEST_ANDROID_LOG_H_
#define LIBNB_TEST_ANDROID_LOG_H_

#include <stdarg.h>
#include <stdio.h>

#define ANDROID_LOG_DEBUG 3
#define ANDROID_LOG_INFO 4
#define ANDROID_LOG_WARN 5
#define ANDROID_LOG_ERROR 6

static inline int __android_log_print(int prio, const char* tag, const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  printf("[%d/%s] ", prio, tag);
  vprintf(fmt, ap);
  printf("\n");
  va_end(ap);
  return 0;
}

#endif  // LIBNB_TEST_ANDROID_LOG_H_
