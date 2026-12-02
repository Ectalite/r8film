/* Parts of darktable's src/common/math.h used by the spektra engine (GPLv3). */
#pragma once
#include <math.h>
#define DT_ONE_THIRD 0x1.555556p-2f // the float nearest to 1/3, as in data/kernels/common.h

/* Mitchell-Netravali (B = C = 1/3) cubic weight, fma-pinned like the kernel twin. */
static inline float dt_mitchell_weight(const float t)
{
  const float B = 1.0f / 3.0f, C = 1.0f / 3.0f;
  const float x = fabsf(t);
  if(x < 1.0f)
    return (1.0f / 6.0f)
           * fmaf((12.0f - 9.0f * B - 6.0f * C) * x * x, x,
                  fmaf((-18.0f + 12.0f * B + 6.0f * C) * x, x, (6.0f - 2.0f * B)));
  else if(x < 2.0f)
    return (1.0f / 6.0f)
           * fmaf((-B - 6.0f * C) * x * x, x,
                  fmaf((6.0f * B + 30.0f * C) * x, x,
                       fmaf((-12.0f * B - 48.0f * C), x, (8.0f * B + 24.0f * C))));
  return 0.0f;
}
