/*
    R8Film — spektrafilm CPU pipeline.
    Adapted from process() / _ensure_sim() in darktable's src/iop/spektrafilm.c
    (Copyright (C) 2026 darktable developers), GPLv3.

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    Film modeling powered by spektrafilm (https://github.com/andreavolpato/spektrafilm),
    GPLv3, (c) Andrea Volpato.

    Differences from darktable: the whole frame is processed at once (no ROI /
    tiling, so the work-window shrinking is gone), the input/output space is
    linear Rec.2020 D65 instead of the pipe's work profile, and the per-pixel
    stages are spread over cores with libdispatch instead of OpenMP.
*/
#include "sf_render.h"
#include "spektra_core.h"
#include "common/darktable.h"
#include "common/math.h"
#include <dispatch/dispatch.h>
#include <math.h>
#include <string.h>

void sf_look_defaults(sf_look_t *l)
{
  memset(l, 0, sizeof(*l));
  l->print_contrast = 1.0f;
  l->couplers_amount = 1.0f;
  l->grain_granularity = 1.0f;
  l->gamut_compress = 1;
  l->output_luminance_boost = 1.0f;
  l->output_scale = 1.0f;
  l->scan_black_level = 0.01f;
  l->scan_white_level = 0.98f;
  l->halation_on = 1;
  l->scatter_amount = 1.0f;
  l->scatter_scale = 1.0f;
  l->halation_amount = 1.0f;
  l->halation_scale = 1.0f;
  l->boost_range = 0.3f;
  l->protect_ev = 4.0f;
  l->diffusion_strength = 0.5f;
  l->diffusion_scale = 1.0f;
  l->grain_on = 1;
  l->grain_amount = 1.0f;
  l->grain_blur = 1.0f;
  l->grain_blur_base = 0.89f;
  l->grain_dye_cloud = 1.0f;
  l->grain_usm_sigma = 0.7f;
  l->grain_usm_amount = 1.5f;
  l->film_format_mm = 36.0f;
  l->scan_usm_sigma = 0.7f;
  l->scan_usm_amount = 0.7f;
}

sf_sim_t *sf_look_build_sim(const sf_pack_t *pack,
                            const sf_profile_t *film,
                            const sf_profile_t *paper,
                            const sf_look_t *p,
                            char **errmsg)
{
  sf_sim_params_t sp;
  sf_sim_params_defaults(&sp);
  sp.exposure_comp_ev = p->exposure_ev - p->push_pull_stops;
  sp.print_exposure = powf(2.0f, p->print_exposure_ev);
  sp.print_exposure_compensation = p->print_auto_exposure;
  sp.m_filter_shift = p->filter_m;
  sp.y_filter_shift = p->filter_y;
  sp.couplers_active = (p->couplers_amount > 0.0f);
  sp.couplers_amount = p->couplers_amount;
  sp.grain_rms_scale = p->grain_granularity;
  /* the rest of darktable's grain / coupler controls stay at "use the pack's" */
  sp.scan_film = p->scan_film;
  sp.scan_black_correction = p->scan_black_correction;
  sp.scan_white_correction = p->scan_white_correction;
  sp.scan_black_level = p->scan_black_level;
  sp.scan_white_level = p->scan_white_level;
  sp.adaptation_bandwidth = true;
  sp.adaptation_surface = false;
  sp.lut_steps = SF_R_LUT_STEPS;
  sp.out_luminance_boost = p->output_luminance_boost;
  if(!p->gamut_compress) sp.output_compress = SF_OUTPUT_COMPRESS_OFF;
  sp.out_scale = p->output_scale;
  if(p->print_contrast != 1.0f)
  {
    sp.morph_active = true;
    sp.morph_gamma = p->print_contrast;
  }
  if(p->push_pull_stops != 0.0f)
  {
    sp.film_morph_active = true;
    sp.film_morph_gamma = powf(SF_R_PUSH_PULL_GAMMA_PER_STOP, p->push_pull_stops);
  }
  sf_sim_params_set_input_rec2020(&sp);
  sf_sim_params_set_output_rec2020(&sp);
  return sf_sim_build(pack, film, p->scan_film ? NULL : paper, &sp, errmsg);
}

/* ------------------------------------------------------------------------ */
/* helpers                                                                  */
/* ------------------------------------------------------------------------ */

/* Per-pixel engine stages over `npix` pixels, split across cores. */
typedef enum
{
  STAGE_EXPOSE,
  STAGE_LOGRAW,
  STAGE_DEVELOP_CORR,
  STAGE_DEVELOP,
  STAGE_PRINT_EXPOSE,
  STAGE_PRINT_DEVELOP,
  STAGE_SCAN,
} stage_t;

typedef struct
{
  stage_t stage;
  const sf_sim_t *sim;
  const float *in;
  const float *aux; /* corr or glare */
  float *out;
  size_t npix;
  int nch_in, nch_out;
  size_t chunk;
} stage_job_t;

static void _stage_chunk(void *ctx, size_t i)
{
  const stage_job_t *j = ctx;
  const size_t a = i * j->chunk;
  if(a >= j->npix) return;
  const size_t n = MIN(j->chunk, j->npix - a);
  const float *in = j->in + a * j->nch_in;
  float *out = j->out + a * j->nch_out;
  switch(j->stage)
  {
    case STAGE_EXPOSE: sf_sim_expose(j->sim, in, out, n, j->nch_in, j->nch_out); break;
    case STAGE_LOGRAW: sf_sim_lograw(j->sim, out, n, j->nch_out); break;
    case STAGE_DEVELOP_CORR: sf_sim_develop_corr(j->sim, in, out, n, j->nch_in); break;
    case STAGE_DEVELOP:
      sf_sim_develop(j->sim, in, j->aux ? j->aux + a * 3 : NULL, out, n, j->nch_in, j->nch_out);
      break;
    case STAGE_PRINT_EXPOSE: sf_sim_print_expose(j->sim, in, out, n, j->nch_in, j->nch_out); break;
    case STAGE_PRINT_DEVELOP: sf_sim_print_develop(j->sim, in, out, n, j->nch_in, j->nch_out); break;
    case STAGE_SCAN:
      sf_sim_scan(j->sim, in, j->aux ? j->aux + a : NULL, out, n, j->nch_in, j->nch_out);
      break;
  }
}

static void _run(stage_t stage, const sf_sim_t *sim, const float *in, const float *aux, float *out,
                 size_t npix, int nch_in, int nch_out)
{
  stage_job_t j = { stage, sim, in, aux, out, npix, nch_in, nch_out, 16384 };
  const size_t chunks = (npix + j.chunk - 1) / j.chunk;
  dispatch_apply_f(chunks, DISPATCH_APPLY_AUTO, &j, _stage_chunk);
}

typedef struct
{
  const sf_grain_layers_t *layers;
  const float *plane;
  float *pos;
  float *raw;
  int w, mono, channel_idx, seed_ch, sl;
  float unif, npart_scale;
  uint32_t salt;
} grain_job_t;

static void _grain_pos_row(void *ctx, size_t y)
{
  const grain_job_t *g = ctx;
  for(int x = 0; x < g->w; x++)
  {
    const size_t k = y * g->w + x;
    const float density = g->mono ? (g->plane[k * 3 + 0] + g->plane[k * 3 + 1] + g->plane[k * 3 + 2])
                                        * DT_ONE_THIRD
                                  : g->plane[k * 3 + g->channel_idx];
    g->pos[k] = sf_grain_curve_pos(g->layers, density, g->channel_idx);
  }
}

static void _grain_sample_row(void *ctx, size_t y)
{
  const grain_job_t *g = ctx;
  for(int x = 0; x < g->w; x++)
  {
    const size_t k = y * g->w + x;
    g->raw[k] = sf_grain_raw_sample_sl(g->layers, g->pos[k], g->channel_idx, g->seed_ch, g->sl,
                                       (uint32_t)x, (uint32_t)y, g->unif, g->npart_scale, g->salt);
  }
}

static int _kernel_reach(const float sigma)
{
  if(!(sigma > 0.0f)) return 0;
  return CLAMP((int)fminf(3.0f * sigma + 0.5f, (float)SF_GAUSS_MAX_RADIUS), 1, SF_GAUSS_MAX_RADIUS);
}

/* ------------------------------------------------------------------------ */
/* process                                                                  */
/* ------------------------------------------------------------------------ */

int sf_render_cpu(const sf_sim_t *sim,
                  const sf_look_t *p,
                  const float *in,
                  float *out,
                  const int w,
                  const int h,
                  const float long_edge_px,
                  const float preview_scale_in,
                  const uint32_t salt)
{
  if(!sim || w <= 0 || h <= 0) return 1;
  const size_t npix = (size_t)w * h;
  const float pixel_um = p->film_format_mm * 1000.0f / fmaxf(long_edge_px, 1.0f);
  const float preview_scale = fminf(preview_scale_in, 1.0f);
  (void)_kernel_reach;

  float *plane = dt_alloc_align_float(npix * 3);
  float *scratch = dt_alloc_align_float(npix);
  float *buf_a = dt_alloc_align_float(npix * 3);
  float *buf_b = dt_alloc_align_float(npix * 3);
  if(!plane || !scratch || !buf_a || !buf_b)
  {
    dt_free_align(plane);
    dt_free_align(scratch);
    dt_free_align(buf_a);
    dt_free_align(buf_b);
    return 2;
  }

  /* 1) camera exposure */
  _run(STAGE_EXPOSE, sim, in, NULL, plane, npix, 4, 3);

  /* 2) pre-film spatial effects on linear exposure */
  sf_boost_highlights(plane, w, h, p->boost_ev, p->boost_range, p->protect_ev);
  if(p->diffusion_on)
    sf_diffusion_filter(plane, w, h, 0, 0, (double)pixel_um, p->diffusion_family,
                        p->diffusion_strength, p->diffusion_scale, p->diffusion_warmth, buf_a, buf_b);
  if(p->halation_on && (p->scatter_amount > 0.0f || p->halation_amount > 0.0f))
  {
    double hal_strength[3], hal_sigma_um;
    sf_sim_halation_params(sim, hal_strength, &hal_sigma_um);
    hal_sigma_um = fmin(hal_sigma_um, (double)SF_R_HALATION_FIRST_SIGMA_UM);
    double sc_core[3], sc_tail[3], sc_w[3];
    sf_sim_scatter_params(sim, sc_core, sc_tail, sc_w);
    for(int c = 0; c < 3; c++)
    {
      sc_core[c] = fmin(sc_core[c], (double)SF_R_SCATTER_CORE_CLAMP_UM);
      sc_tail[c] = fmin(sc_tail[c], (double)SF_R_SCATTER_TAIL_CLAMP_UM);
    }
    sf_halation(plane, w, h, 0, 0, (double)pixel_um, sc_core, sc_tail, sc_w, p->scatter_amount,
                p->scatter_scale, p->halation_amount, p->halation_scale, hal_strength, hal_sigma_um,
                buf_a, buf_b, scratch);
  }

  /* 3) film development with DIR coupler diffusion */
  float *corr = buf_a;
  _run(STAGE_LOGRAW, sim, plane, NULL, plane, npix, 3, 3);
  const int couplers = (p->couplers_amount > 0.0f);
  if(couplers)
  {
    _run(STAGE_DEVELOP_CORR, sim, plane, NULL, corr, npix, 3, 3);
    double cdiff_um, ctail_um, ctail_w;
    sf_sim_coupler_diffusion(sim, &cdiff_um, &ctail_um, &ctail_w);
    const float csigma = (float)cdiff_um / fmaxf(pixel_um, 1e-3f);
    if(ctail_w > 0.0)
    {
      const float amp[3] = { SF_EXPTAIL_A0, SF_EXPTAIL_A1, SF_EXPTAIL_A2 };
      const float rat[3] = { SF_EXPTAIL_R0, SF_EXPTAIL_R1, SF_EXPTAIL_R2 };
      const float tail_px = (float)ctail_um / fmaxf(pixel_um, 1e-3f);
      float *const mix = buf_b;
      const float wbase = 1.0f - (float)ctail_w;
      sf_blur_plane3_wide_accum(corr, mix, w, h, 0, 0, csigma, NULL, 0, scratch);
      for(size_t i = 0; i < npix * 3; i++) mix[i] = wbase * mix[i];
      for(int g3 = 0; g3 < 3; g3++)
      {
        const float ts = rat[g3] * tail_px;
        const float wk = (float)ctail_w * amp[g3];
        sf_blur_plane3_wide_accum(corr, mix, w, h, 0, 0, ts, (const float[3]){ wk, wk, wk }, 0,
                                  scratch);
      }
      corr = mix;
    }
    else if(csigma > 0.1f)
      sf_blur_plane3_wide(corr, w, h, 0, 0, csigma, buf_b);
  }
  _run(STAGE_DEVELOP, sim, plane, couplers ? corr : NULL, plane, npix, 3, 3);

  /* 4) grain on the developed film density */
  if(p->grain_on && p->grain_amount > 0.0f)
  {
    const float amount = p->grain_amount;
    const int mono = sf_sim_film_bw(sim);
    const float npart_scale = (pixel_um * pixel_um) / (SF_GRAIN_REF_UM * SF_GRAIN_REF_UM);
    float grms[3], gunif[3], gdmin[3], gdmin_unused[3];
    sf_sim_grain_dmin_total(sim, gdmin);
    sf_sim_film_grain3(sim, grms, gunif, gdmin_unused);
    sf_grain_layers_t layers;
    sf_sim_grain_layers(sim, &layers);
    const int nsub = layers.n;

    float dye_sigma[3][SF_GRAIN_MAX_SUBLAYERS];
    for(int c = 0; c < 3; c++)
      for(int sl = 0; sl < nsub; sl++)
      {
        const float npart_c = (float)layers.layer_npart[sl][c] * npart_scale;
        const float od_particle = (float)layers.layer_dmax[sl][c] / fmaxf(npart_c, 1e-6f);
        dye_sigma[c][sl] = SF_R_GRAIN_DYE_BLUR_UM * p->grain_dye_cloud
                           * sqrtf(fmaxf(od_particle, 0.0f)) * preview_scale;
      }

    float *const raw = buf_a, *const sum = buf_a + npix, *const pos = buf_a + 2 * npix;
    const int n_out_ch = mono ? 1 : 3;
    for(int oc = 0; oc < n_out_ch; oc++)
    {
      const int channel_idx = mono ? 1 : oc;
      const int seed_ch = mono ? 0 : oc;
      grain_job_t job = { &layers, plane, pos, raw, w, mono, channel_idx, seed_ch, 0,
                          gunif[channel_idx], npart_scale, salt };
      dispatch_apply_f((size_t)h, DISPATCH_APPLY_AUTO, &job, _grain_pos_row);
      for(int sl = 0; sl < nsub; sl++)
      {
        job.sl = sl;
        dispatch_apply_f((size_t)h, DISPATCH_APPLY_AUTO, &job, _grain_sample_row);
        sf_blur_plane1_accum(raw, sum, w, h, dye_sigma[channel_idx][sl], sl == 0, scratch);
      }
      const float floor_d = gdmin[channel_idx];
      for(size_t k = 0; k < npix; k++) sum[k] -= floor_d;
      for(size_t k = 0; k < npix; k++)
      {
        const float density = mono ? (plane[k * 3 + 0] + plane[k * 3 + 1] + plane[k * 3 + 2])
                                         * DT_ONE_THIRD
                                   : plane[k * 3 + channel_idx];
        const float delta = (sum[k] - density) * amount;
        if(mono)
          for(int c = 0; c < 3; c++) plane[k * 3 + c] += delta;
        else
          plane[k * 3 + oc] = density + delta;
      }
    }
    const float sigma = p->grain_blur_base * fmaxf(p->grain_blur, SF_R_GRAIN_BLUR_MIN) * preview_scale;
    sf_blur_plane3(plane, w, h, sigma, buf_b);
    if(p->grain_usm_sigma > 0.0f && p->grain_usm_amount > 0.0f)
      sf_multiplicative_unsharp_mask3(plane, w, h, p->grain_usm_sigma * preview_scale,
                                       p->grain_usm_amount, gdmin, buf_b);
  }

  /* 5) print exposure + development */
  if(!p->scan_film)
  {
    _run(STAGE_PRINT_EXPOSE, sim, plane, NULL, plane, npix, 3, 3);
    _run(STAGE_PRINT_DEVELOP, sim, plane, NULL, plane, npix, 3, 3);
  }

  /* 6) scanning, with the optional viewing glare veil */
  const int glare = !p->scan_film && p->glare_percent > 0.0f;
  if(glare)
    sf_glare_field(scratch, w, h, p->glare_percent, SF_R_GLARE_ROUGHNESS,
                   SF_R_GLARE_BLUR_PX * preview_scale, 0, 0, salt, buf_b);
  _run(STAGE_SCAN, sim, plane, glare ? scratch : NULL, plane, npix, 3, 3);

  /* 6b) scanner optics */
  if(p->scan_blur > 0.0f) sf_blur_plane3(plane, w, h, p->scan_blur * preview_scale, buf_b);
  if(p->scan_usm_sigma > 0.0f && p->scan_usm_amount > 0.0f)
    sf_unsharp_mask3(plane, w, h, p->scan_usm_sigma * preview_scale, p->scan_usm_amount, buf_b);

  for(size_t k = 0; k < npix; k++)
  {
    const float alpha = in[k * 4 + 3];
    out[k * 4 + 0] = plane[k * 3 + 0];
    out[k * 4 + 1] = plane[k * 3 + 1];
    out[k * 4 + 2] = plane[k * 3 + 2];
    out[k * 4 + 3] = alpha;
  }

  dt_free_align(plane);
  dt_free_align(scratch);
  dt_free_align(buf_a);
  dt_free_align(buf_b);
  return 0;
}

/* ------------------------------------------------------------------------ */
/* GPU host helpers (from darktable's spektrafilm.c)                        */
/* ------------------------------------------------------------------------ */

#include "common/gaussian.h"

void sf_gpu_pack_mats(const sf_sim_gpu_t *g, float mats[93])
{
  memcpy(mats + 0, g->m_in, 9 * sizeof(float));
  memcpy(mats + 9, g->m_out, 9 * sizeof(float));
  memcpy(mats + 18, g->couplers_M, 9 * sizeof(float));
  memcpy(mats + 27, g->out_rgb2xyz, 9 * sizeof(float));
  memcpy(mats + 36, g->out_xyz2rgb, 9 * sizeof(float));
  memcpy(mats + 45, g->oklab_m1, 9 * sizeof(float));
  memcpy(mats + 54, g->oklab_m2, 9 * sizeof(float));
  memcpy(mats + 63, g->oklab_m1inv, 9 * sizeof(float));
  memcpy(mats + 72, g->oklab_m2inv, 9 * sizeof(float));
  memcpy(mats + 81, g->couplers_donor_K, 3 * sizeof(float));
  memcpy(mats + 84, g->couplers_donor_Dref, 3 * sizeof(float));
  memcpy(mats + 87, g->couplers_recv_Kr, 3 * sizeof(float));
  memcpy(mats + 90, g->couplers_recv_cref, 3 * sizeof(float));
}

int sf_gauss_kernel4(const float sigma[3], float *kw4)
{
  float kw[2 * SF_GAUSS_MAX_RADIUS + 1];
  int radius = 0;
  for(int c = 0; c < 3; c++)
    radius = MAX(radius, dt_gaussian_kernel_1d(sigma[c], kw, SF_GAUSS_MAX_RADIUS));
  memset(kw4, 0, sizeof(float) * 4 * (2 * radius + 1));
  for(int c = 0; c < 3; c++)
  {
    const int kr = dt_gaussian_kernel_1d(sigma[c], kw, SF_GAUSS_MAX_RADIUS);
    for(int i = 0; i <= 2 * kr; i++)
    {
      kw4[4 * (i + radius - kr) + c] = kw[i];
      if(c == 0) kw4[4 * (i + radius - kr) + 3] = kw[i];
    }
  }
  return radius;
}

int sf_dye_kernel4(const float sigma[3], float *kw4)
{
  float kw[2 * SF_GAUSS_MAX_RADIUS + 1];
  int radius = -1;
  for(int c = 0; c < 3; c++)
    if(sigma[c] > 1e-6f) radius = MAX(radius, dt_gaussian_kernel_1d(sigma[c], kw, SF_GAUSS_MAX_RADIUS));
  if(radius < 0) return -1;
  memset(kw4, 0, sizeof(float) * 4 * (2 * radius + 1));
  kw4[4 * radius + 3] = 1.0f;
  for(int c = 0; c < 3; c++)
  {
    if(sigma[c] > 1e-6f)
    {
      const int kr = dt_gaussian_kernel_1d(sigma[c], kw, SF_GAUSS_MAX_RADIUS);
      for(int i = 0; i <= 2 * kr; i++) kw4[4 * (i + radius - kr) + c] = kw[i];
    }
    else
      kw4[4 * radius + c] = 1.0f;
  }
  return radius;
}
