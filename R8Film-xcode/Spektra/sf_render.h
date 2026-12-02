/*
    R8Film — spektrafilm rendering front end.
    Adapted from darktable's src/iop/spektrafilm.c (GPLv3).

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.
*/
#pragma once

#include <stdint.h>
#include "spektra_sim.h"

#ifdef __cplusplus
extern "C" {
#endif

/* The user-facing look: the subset of darktable's dt_iop_spektrafilm_params_t
   R8Film exposes, with the same meaning and defaults. */
typedef struct sf_look_t
{
  /* sim-level (changing these rebuilds the simulation) */
  float exposure_ev;          /* film exposure, 0 */
  float print_exposure_ev;    /* print exposure compensation, 0 */
  int print_auto_exposure;    /* 0 */
  float print_contrast;       /* print gamma, 1 */
  float filter_m, filter_y;   /* enlarger filtration shifts (CC), 0 */
  float couplers_amount;      /* DIR couplers, 1 */
  int scan_film;              /* skip print: scan the film itself (positive stocks), 0 */
  float push_pull_stops;      /* 0 */
  float grain_granularity;    /* scale on the stock's rms granularity, 1 */
  int gamut_compress;         /* 1 */
  float output_luminance_boost; /* 1 */
  float output_scale;         /* 1 */
  int scan_black_correction, scan_white_correction; /* 0 / 0 (on for positive scans) */
  float scan_black_level, scan_white_level;          /* 0.01 / 0.98 */

  /* spatial (cheap to change) */
  int halation_on;            /* 1 */
  float scatter_amount;       /* 1 */
  float scatter_scale;        /* 1 */
  float halation_amount;      /* 1 */
  float halation_scale;       /* 1 */
  float boost_ev;             /* highlight boost, 0 */
  float boost_range;          /* 0.3 */
  float protect_ev;           /* 4 */
  int diffusion_on;           /* 0 */
  int diffusion_family;       /* 0 = black pro-mist */
  float diffusion_strength;   /* 0.5 */
  float diffusion_scale;      /* 1 */
  float diffusion_warmth;     /* 0 */
  int grain_on;               /* 1 */
  float grain_amount;         /* 1 */
  float grain_blur;           /* 1 */
  float grain_blur_base;      /* 0.89 */
  float grain_dye_cloud;      /* 1 */
  float grain_usm_sigma;      /* 0.7 */
  float grain_usm_amount;     /* 1.5 */
  float film_format_mm;       /* frame long edge, 36 */
  float scan_blur;            /* 0 */
  float scan_usm_sigma;       /* 0.7 */
  float scan_usm_amount;      /* 0.7 */
  float glare_percent;        /* 0 */
} sf_look_t;

void sf_look_defaults(sf_look_t *look);

/* Builds a simulation for film (+ paper unless look->scan_film) in linear
   Rec.2020 (D65) in and out. Returns NULL and sets *errmsg (free()) on failure. */
sf_sim_t *sf_look_build_sim(const sf_pack_t *pack,
                            const sf_profile_t *film,
                            const sf_profile_t *paper,
                            const sf_look_t *look,
                            char **errmsg);

/* Whole-frame CPU render, darktable's process() for roi_in == roi_out.
   rgba_in / rgba_out: w*h*4 floats, linear Rec.2020; may alias.
   long_edge_px is the long edge of the full-resolution frame this buffer
   represents (sets micrometres per pixel through film_format_mm);
   preview_scale <= 1 shrinks the fixed pixel radii for downscaled previews.
   Returns 0 on success. */
int sf_render_cpu(const sf_sim_t *sim,
                  const sf_look_t *look,
                  const float *rgba_in,
                  float *rgba_out,
                  int w,
                  int h,
                  float long_edge_px,
                  float preview_scale,
                  uint32_t salt);

/* Constants and helpers shared with the Metal path. */
#define SF_R_HALATION_FIRST_SIGMA_UM 65.0f
#define SF_R_SCATTER_CORE_CLAMP_UM 2.2f
#define SF_R_SCATTER_TAIL_CLAMP_UM 9.7f
#define SF_R_GLARE_ROUGHNESS 0.7f
#define SF_R_GLARE_BLUR_PX 0.5f
#define SF_R_GRAIN_BLUR_MIN 0.05f
#define SF_R_GRAIN_DYE_BLUR_UM 2.0f
#define SF_R_PUSH_PULL_GAMMA_PER_STOP 1.15f
#define SF_R_LUT_STEPS 33

#ifdef __cplusplus
}
#endif

#ifdef __cplusplus
extern "C" {
#endif
/* Packs the small matrices of a GPU export into the 93-float block the kernels
   read (layout: SF_M_* in SpektraShaderTypes.h), as _sf_cl_tables_ensure() does. */
void sf_gpu_pack_mats(const sf_sim_gpu_t *g, float out[93]);
/* Taps for the _4c Gaussian kernels (_sf_gauss_kernel4 / _sf_dye_kernel4 in
   darktable's spektrafilm.c). kw4 takes 4 * (2 * SF_GAUSS_MAX_RADIUS + 1) floats.
   sf_dye_kernel4 returns -1 when no channel is blurred. */
int sf_gauss_kernel4(const float sigma[3], float *kw4);
int sf_dye_kernel4(const float sigma[3], float *kw4);
#ifdef __cplusplus
}
#endif
