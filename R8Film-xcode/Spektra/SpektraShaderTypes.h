/*
    R8Film — argument blocks shared by SpektraKernels.metal and the Swift host
    (SpektraMetal.swift). GPLv3, like the rest of the spektra port.

    Plain scalars only, so the C layout Swift sees and the Metal layout agree.
*/
#pragma once

#ifdef __METAL_VERSION__
typedef uint sf_u32;
#else
#include <stdint.h>
typedef uint32_t sf_u32;
#endif

/* offsets (in floats) into the packed matrix/constant buffer, as in spektrafilm.cl */
#define SF_M_IN 0
#define SF_M_OUT 9
#define SF_M_COUPLERS 18
#define SF_M_RGB2XYZ 27
#define SF_M_XYZ2RGB 36
#define SF_M_OK1 45
#define SF_M_OK2 54
#define SF_M_OK1I 63
#define SF_M_OK2I 72
#define SF_M_LM_DONOR 81
#define SF_M_LM_RECV 87
#define SF_M_TOTAL 93

/* w x h plus a few generic slots, for the simple kernels */
typedef struct SFGridArgs
{
  int w, h;
  int reset, flag;
  float f0, f1, f2, f3;
} SFGridArgs;

typedef struct SFExposeArgs
{
  int w, h, tc_n, boost_on;
  float ev_scale;
  float raw_x0, xmax, inv_max, a, a_log2e, scale_b, ext, slope;
} SFExposeArgs;

typedef struct SFDevelopCorrArgs
{
  int w, h, positive, donor_lm;
  float le0, inv_le_step, dmax0, dmax1, dmax2;
} SFDevelopCorrArgs;

typedef struct SFDevelopArgs
{
  int w, h, sw, sx, sy, use_corr, recv_lm;
  float le0, inv_le_step;
} SFDevelopArgs;

typedef struct SFGrainGenArgs
{
  int w, h, roi_x, roi_y, mono, sl_idx, nle, max_sub;
  float unif0, unif1, unif2, npart_scale;
  sf_u32 salt;
} SFGrainGenArgs;

typedef struct SFPrintArgs
{
  int w, h, steps, linear;
  int sw, sx, sy;
  float lo0, lo1, lo2, inv0, inv1, inv2, log10_print_exposure;
  float le0, inv_le_step;
} SFPrintArgs;

typedef struct SFScanArgs
{
  int w, h, print_on, steps;
  float plo0, plo1, plo2, pinv0, pinv1, pinv2, log10_print_exposure;
  float le0, inv_le_step;
  float lo0, lo1, lo2, inv0, inv1, inv2;
  int cmax_nl, cmax_nh, compress_mode;
  float out_luminance_boost, out_scale;
  int bw_on;
  float bw_m, bw_q;
  int glare_on;
  float glare_x, glare_y, glare_z;
} SFScanArgs;

typedef struct SFGlareArgs
{
  int w, h, roi_x, roi_y;
  float mean, s, bias;
  sf_u32 salt;
} SFGlareArgs;

typedef struct SFBlurArgs
{
  int w, h, radius, reset;
  float wr, wg, wb, pad;
  /* Young-van Vliet coefficients, one per channel (alpha takes channel 0's) */
  float B[4], B2[4], B3[4];
} SFBlurArgs;

typedef struct SFWideArgs
{
  int w, h, k, lw, lh, ox, oy, reset;
  float inv2k, wr, wg, wb;
} SFWideArgs;
