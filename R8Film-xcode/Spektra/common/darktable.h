/* Minimal darktable stand-in for the vendored spektra engine (R8Film glue, GPLv3). */
#pragma once
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include "../glib.h"

#ifndef MIN
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#endif
#ifndef MAX
#define MAX(a, b) ((a) > (b) ? (a) : (b))
#endif
#ifndef CLAMP
#define CLAMP(x, lo, hi) ((x) < (lo) ? (lo) : ((x) > (hi) ? (hi) : (x)))
#endif

/* OpenMP is not available on iOS: the engine's parallel loops run serially. The
   per-pixel stages are parallelised from the caller instead (sf_render.c). */
#define DT_OMP_FOR(...)
#define DT_OMP_SIMD(...)
#define DT_OMP_DECLARE_SIMD(...)

#define _(s) (s)
#define DT_DEBUG_PIPE 0
#define DT_DEBUG_DEV 0
#define dt_print(...) ((void)0)

static inline float *dt_alloc_align_float(size_t n)
{
  void *p = NULL;
  if(posix_memalign(&p, 64, n * sizeof(float) ? n * sizeof(float) : 64)) return NULL;
  return (float *)p;
}
#define dt_free_align(p) free((void *)(p))
