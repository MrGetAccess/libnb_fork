/*
 * Logging helpers for libnb.
 *
 * The whole point of this shim is to run inside the zygote and inside every
 * app that the zygote forks, so every message goes to logcat with a stable
 * tag and is written to be greppable:
 *
 *     adb logcat -s libnb libnb_houdini
 */

#ifndef LIBNB_LOG_H_
#define LIBNB_LOG_H_

#include <android/log.h>

#define LOG_TAG "libnb"

#ifdef LOG_DEBUG
#define debug_print(...) __android_log_print(ANDROID_LOG_DEBUG, LOG_TAG, __VA_ARGS__)
#else
#define debug_print(...) \
  do {                    \
  } while (0)
#endif

#define info_print(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define warn_print(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define error_print(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

#endif  // LIBNB_LOG_H_
