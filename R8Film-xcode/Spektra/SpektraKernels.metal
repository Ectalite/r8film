/*
    R8Film — Metal port of darktable's data/kernels/spektrafilm.cl
    (Copyright (C) 2026 darktable developers), GPLv3.

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    Film modeling powered by spektrafilm (https://github.com/andreavolpato/spektrafilm),
    GPLv3, (c) Andrea Volpato.

    A kernel-for-kernel translation: same arithmetic, same fma nesting, same
    tables (sf_sim_gpu_export()). Scalar kernel arguments travel in the structs
    of SpektraShaderTypes.h; float4 work buffers are plain device buffers. The
    library is compiled with fast math off (MTLMathMode.safe), so '/' and
    sqrt() round correctly and fp32_div / sqrt_refined reduce to them, as in
    common.h's precise branch.
*/
#include <metal_stdlib>
using namespace metal;

#include "SpektraShaderTypes.h"

/* ---- OpenCL C dialect shim for grain.h --------------------------------- */
static inline float fp32_div(const float a, const float b) { return a / b; }
static inline float sqrt_refined(const float x) { return sqrt(x); }
/* common.h's cbrt_refined: a cbrt seed and Newton steps with a compensated
   residual. Metal has no cbrt(), so the seed is pow(|x|, 1/3) (a few ulp off)
   and takes one more refinement than OpenCL's to land at the same rounding. */
static inline float cbrt_refined(const float x)
{
  if(x == 0.0f || isinf(x) || isnan(x)) return x;
  float y = copysign(pow(fabs(x), 1.0f / 3.0f), x);
  for(int it = 0; it < 2; it++)
  {
    const float y2 = y * y;
    const float y2_err = fma(y, y, -y2);
    const float residual = fma(-y, y2_err, fma(-y, y2, x));
    y = y + residual / (3.0f * y2);
  }
  return y;
}
#define as_float(x) as_type<float>(x)
#define as_uint(x) as_type<uint>(x)
/* grain.h selects its OpenCL branch on these; Metal shares that dialect */
#define __OPENCL_VERSION__ 120
#define GRAIN_CL 1
#include "grain.h"
#undef __OPENCL_VERSION__

#define SF_NLE 256
#define SF_LOG_EPS 1e-10f
#define DT_ONE_THIRD 0x1.555556p-2f
#define GID_GUARD(W, H) if((int)gid.x >= (W) || (int)gid.y >= (H)) return; \
  const int x = (int)gid.x, y = (int)gid.y

/* common.h's dt_mitchell_weight (B = C = 1/3), fma-pinned like the host */
static inline float dt_mitchell_weight(const float t)
{
  const float B = 1.0f / 3.0f, C = 1.0f / 3.0f;
  const float x = fabs(t);
  if(x < 1.0f)
    return (1.0f / 6.0f)
           * fma((12.0f - 9.0f * B - 6.0f * C) * x * x, x,
                 fma((-18.0f + 12.0f * B + 6.0f * C) * x, x, (6.0f - 2.0f * B)));
  else if(x < 2.0f)
    return (1.0f / 6.0f)
           * fma((-B - 6.0f * C) * x * x, x,
                 fma((6.0f * B + 30.0f * C) * x, x,
                     fma((-12.0f * B - 48.0f * C), x, (8.0f * B + 24.0f * C))));
  return 0.0f;
}

static inline float3 sf_mat3(constant const float *m, float3 v)
{
  return float3(fma(m[0], v.x, fma(m[1], v.y, m[2] * v.z)),
                fma(m[3], v.x, fma(m[4], v.y, m[5] * v.z)),
                fma(m[6], v.x, fma(m[7], v.y, m[8] * v.z)));
}

/* ---- [su] Mitchell-Netravali cubic on the tc_n x tc_n x 3 spectral LUT -- */

static inline int sf_reflect(int idx, int L)
{
  if(idx < 0) return -idx;
  if(idx >= L) return 2 * (L - 1) - idx;
  return idx;
}

static inline void sf_base_frac(float coord, int L, thread int *base, thread float *frac)
{
  coord = grain_clampf(coord, 0.0f, (float)(L - 1));
  if(coord >= (float)(L - 1))
  {
    *base = L - 2;
    *frac = 1.0f;
    return;
  }
  *base = (int)floor(coord);
  *frac = coord - *base;
}

static float3 sf_cubic2d(device const float *lut, int L, float x, float y)
{
  int xb, yb;
  float xf, yf;
  sf_base_frac(x, L, &xb, &xf);
  sf_base_frac(y, L, &yb, &yf);
  float wx[4], wy[4];
  for(int i = 0; i < 4; i++)
  {
    wx[i] = dt_mitchell_weight(xf + 1.0f - i);
    wy[i] = dt_mitchell_weight(yf + 1.0f - i);
  }
  float3 acc = float3(0.0f);
  float wsum = 0.0f;
  for(int i = 0; i < 4; i++)
  {
    const int xi = sf_reflect(xb - 1 + i, L);
    for(int j = 0; j < 4; j++)
    {
      const int yj = sf_reflect(yb - 1 + j, L);
      const float w = wx[i] * wy[j];
      wsum += w;
      const uint o = ((uint)xi * L + yj) * 3;
      acc = float3(fma(w, lut[o], acc.x), fma(w, lut[o + 1], acc.y), fma(w, lut[o + 2], acc.z));
    }
  }
  return (wsum != 0.0f) ? float3(fp32_div(acc.x, wsum), fp32_div(acc.y, wsum), fp32_div(acc.z, wsum))
                        : acc;
}

/* ---- [dc] density curve interpolation over the uniform le grid ---------- */

static inline float sf_curve(device const float *curves, float x, float le0, float inv_le_step, int c)
{
  const float t = (x - le0) * inv_le_step;
  if(t <= 0.0f) return curves[c];
  if(t >= (float)(SF_NLE - 1)) return curves[(SF_NLE - 1) * 3 + c];
  const int i = (int)t;
  const float f = t - i;
  return fma(f, curves[(i + 1) * 3 + c] - curves[i * 3 + c], curves[i * 3 + c]);
}

/* ---- [fi] monotone-PCHIP 3D LUT ---------------------------------------- */

static inline float sf_hermite(float y0, float y1, float m0, float m1, float t)
{
  const float t2 = t * t, t3 = t2 * t;
  const float h00 = fma(2.0f, t3, fma(-3.0f, t2, 1.0f));
  const float h10 = fma(-2.0f, t2, t3) + t;
  const float h01 = fma(-2.0f, t3, 3.0f * t2);
  const float h11 = t3 - t2;
  return fma(h00, y0, fma(h10, m0, fma(h01, y1, h11 * m1)));
}

static inline float sf_lerp(float v0, float v1, float t)
{
  return fma(t, v1 - v0, v0);
}

static float3 sf_pchip3d(device const float *lut, device const float *sx, device const float *sy,
                         device const float *sz, device const float *cmin, device const float *cmax,
                         const int n, float r, float g, float b)
{
  const int m = n - 1;
  int i, j, k;
  float tr, tg, tb;
  sf_base_frac(r, n, &i, &tr);
  sf_base_frac(g, n, &j, &tg);
  sf_base_frac(b, n, &k, &tb);
  float out[3];
#define AT(arr, ii, jj, kk, c) arr[((((uint)(ii)) * n + (jj)) * n + (kk)) * 3 + (c)]
  for(int c = 0; c < 3; c++)
  {
    const float v000 = sf_hermite(AT(lut, i, j, k, c), AT(lut, i + 1, j, k, c),
                                  AT(sx, i, j, k, c), AT(sx, i + 1, j, k, c), tr);
    const float v010 = sf_hermite(AT(lut, i, j + 1, k, c), AT(lut, i + 1, j + 1, k, c),
                                  AT(sx, i, j + 1, k, c), AT(sx, i + 1, j + 1, k, c), tr);
    const float v001 = sf_hermite(AT(lut, i, j, k + 1, c), AT(lut, i + 1, j, k + 1, c),
                                  AT(sx, i, j, k + 1, c), AT(sx, i + 1, j, k + 1, c), tr);
    const float v011 = sf_hermite(AT(lut, i, j + 1, k + 1, c), AT(lut, i + 1, j + 1, k + 1, c),
                                  AT(sx, i, j + 1, k + 1, c), AT(sx, i + 1, j + 1, k + 1, c), tr);
    const float sy00 = sf_lerp(AT(sy, i, j, k, c), AT(sy, i + 1, j, k, c), tr);
    const float sy10 = sf_lerp(AT(sy, i, j + 1, k, c), AT(sy, i + 1, j + 1, k, c), tr);
    const float sy01 = sf_lerp(AT(sy, i, j, k + 1, c), AT(sy, i + 1, j, k + 1, c), tr);
    const float sy11 = sf_lerp(AT(sy, i, j + 1, k + 1, c), AT(sy, i + 1, j + 1, k + 1, c), tr);
    const float vz0 = sf_hermite(v000, v010, sy00, sy10, tg);
    const float vz1 = sf_hermite(v001, v011, sy01, sy11, tg);
    const float sz0 = sf_lerp(sf_lerp(AT(sz, i, j, k, c), AT(sz, i + 1, j, k, c), tr),
                              sf_lerp(AT(sz, i, j + 1, k, c), AT(sz, i + 1, j + 1, k, c), tr), tg);
    const float sz1 = sf_lerp(sf_lerp(AT(sz, i, j, k + 1, c), AT(sz, i + 1, j, k + 1, c), tr),
                              sf_lerp(AT(sz, i, j + 1, k + 1, c), AT(sz, i + 1, j + 1, k + 1, c), tr), tg);
    float v = sf_hermite(vz0, vz1, sz0, sz1, tb);
    const uint ci = ((((uint)i) * m + j) * m + k) * 3 + c;
    v = grain_clampf(v, cmin[ci], cmax[ci]);
    out[c] = v;
  }
#undef AT
  return float3(out[0], out[1], out[2]);
}

static inline float sf_log10f(float x) { return grain_log2f(x) * 0.3010299956639812f; }
static inline float sf_pow10f(float x) { return grain_exp2f(x * 3.321928094887362f); }

/* ---- [gc] Reinhard knee + OkLCh output gamut compression ---------------- */

static inline float sf_knee(float d, float threshold, float limit, float power)
{
  if(d <= threshold) return d;
  const float scale = limit - threshold;
  const float x = (d - threshold) / scale;
  const float y = x / pow(1.0f + pow(x, power), 1.0f / power);
  return fma(scale, y, threshold);
}

static inline float3 sf_xyz_to_oklab(constant const float *mats, float3 xyz)
{
  float3 lms = sf_mat3(mats + SF_M_OK1, xyz);
  lms = float3(cbrt_refined(lms.x), cbrt_refined(lms.y), cbrt_refined(lms.z));
  return sf_mat3(mats + SF_M_OK2, lms);
}

static inline float3 sf_oklab_to_xyz(constant const float *mats, float3 lab)
{
  float3 lms = sf_mat3(mats + SF_M_OK2I, lab);
  lms = lms * lms * lms;
  return sf_mat3(mats + SF_M_OK1I, lms);
}

static float sf_cmax_lookup(device const float *table, const int nl, const int nh, float L, float h)
{
  const float L_lo_v = 0.02f, L_hi_v = 1.0f;
  L = grain_clampf(L, L_lo_v, L_hi_v);
  const float h_step = 2.0f * M_PI_F / nh;
  const float h_idx = (h + M_PI_F) / h_step;
  const float h_floor = floor(h_idx);
  int h_lo = ((int)h_floor) % nh;
  if(h_lo < 0) h_lo += nh;
  const int h_hi = (h_lo + 1) % nh;
  const float h_frac = h_idx - h_floor;
  const float L_idx = (L - L_lo_v) / (L_hi_v - L_lo_v) * (float)(nl - 1);
  int L_lo = (int)floor(L_idx);
  L_lo = clamp(L_lo, 0, nl - 2);
  const float L_frac = L_idx - L_lo;
  const float v00 = table[(uint)L_lo * nh + h_lo];
  const float v01 = table[(uint)L_lo * nh + h_hi];
  const float v10 = table[(uint)(L_lo + 1) * nh + h_lo];
  const float v11 = table[(uint)(L_lo + 1) * nh + h_hi];
  const float l0 = 1.0f - L_frac, hh0 = 1.0f - h_frac;
  return fma(v00 * l0, hh0, fma(v01 * l0, h_frac, fma(v10 * L_frac, hh0, (v11 * L_frac) * h_frac)));
}

/* ======================================================================== */
/* per-pixel stage kernels                                                  */
/* ======================================================================== */

static inline float3 sf_boost(const float3 p, const float raw_x0, const float xmax,
                              const float inv_max, const float a, const float a_log2e,
                              const float scale, const float ext, const float slope)
{
  float v[3] = { p.x, p.y, p.z };
  for(int c = 0; c < 3; c++)
  {
    const float xv = v[c];
    if(xv <= raw_x0) continue;
    if(xv <= xmax)
    {
      const float dx = (xv - raw_x0) * inv_max;
      const float t = a * dx;
      v[c] = fma(scale, (grain_exp2f(a_log2e * dx) - t) - 1.0f, xv);
    }
    else
      v[c] = fma(slope, xv - xmax, xv + ext);
  }
  return float3(v[0], v[1], v[2]);
}

/* stage 1: input image -> linear film raw exposure. `in` is RGBA float. */
kernel void spektrafilm_expose(device const float4 *in [[buffer(0)]],
                               device float4 *plane [[buffer(1)]],
                               constant float *mats [[buffer(2)]],
                               device const float *tc_lut [[buffer(3)]],
                               constant SFExposeArgs &A [[buffer(4)]],
                               uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const float4 px = in[(uint)y * A.w + x];
  float3 xyz = sf_mat3(mats + SF_M_IN, float3(px.x, px.y, px.z));
  const float b = xyz.x + xyz.y + xyz.z;
  const float inv = fp32_div(1.0f, fmax(b, 1e-10f));
  const float xx = xyz.x * inv, yy = xyz.y * inv;
  const float tcx = grain_clampf((1.0f - xx) * (1.0f - xx), 0.0f, 1.0f);
  const float tcy = grain_clampf(fp32_div(yy, fmax(1.0f - xx, 1e-10f)), 0.0f, 1.0f);
  const float scale = (float)(A.tc_n - 1);
  float3 raw = sf_cubic2d(tc_lut, A.tc_n, tcx * scale, tcy * scale);
  const float bb = isfinite(b) ? b : 0.0f;
  raw = (raw * bb) * A.ev_scale;
  raw = fmax(raw, float3(0.0f));
  if(A.boost_on)
    raw = sf_boost(raw, A.raw_x0, A.xmax, A.inv_max, A.a, A.a_log2e, A.scale_b, A.ext, A.slope);
  plane[(uint)y * A.w + x] = float4(raw.x, raw.y, raw.z, px.w);
}

/* stage 3a: linear raw -> log exposure, in place. f0 = raw_scale */
kernel void spektrafilm_lograw(device float4 *plane [[buffer(0)]],
                               constant SFGridArgs &A [[buffer(1)]],
                               uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  float4 p = plane[k];
  const float raw_scale = A.f0;
  p.x = sf_log10f(fmax(p.x * raw_scale, 0.0f) + SF_LOG_EPS);
  p.y = sf_log10f(fmax(p.y * raw_scale, 0.0f) + SF_LOG_EPS);
  p.z = sf_log10f(fmax(p.z * raw_scale, 0.0f) + SF_LOG_EPS);
  plane[k] = p;
}

/* stage 3b: DIR coupler correction field */
kernel void spektrafilm_develop_corr(device const float4 *lograw [[buffer(0)]],
                                     device float4 *corr [[buffer(1)]],
                                     device const float *curves_norm [[buffer(2)]],
                                     constant float *mats [[buffer(3)]],
                                     constant SFDevelopCorrArgs &A [[buffer(4)]],
                                     uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 lg = lograw[k];
  const float dmx[3] = { A.dmax0, A.dmax1, A.dmax2 };
  const float lgv[3] = { lg.x, lg.y, lg.z };
  float silver[3];
  for(int c = 0; c < 3; c++)
  {
    const float d = sf_curve(curves_norm, lgv[c], A.le0, A.inv_le_step, c);
    silver[c] = A.positive ? dmx[c] - d : d;
    if(A.donor_lm)
    {
      const float K = mats[SF_M_LM_DONOR + c], Dref = mats[SF_M_LM_DONOR + 3 + c];
      silver[c] = fp32_div(silver[c] * (K + Dref), K + silver[c]);
    }
  }
  constant const float *M = mats + SF_M_COUPLERS;
  float out[3];
  for(int m = 0; m < 3; m++)
    out[m] = fma(silver[0], M[0 * 3 + m], fma(silver[1], M[1 * 3 + m], silver[2] * M[2 * 3 + m]));
  corr[k] = float4(out[0], out[1], out[2], 0.0f);
}

/* stage 3c: develop to CMY film density */
kernel void spektrafilm_develop(device const float4 *lograw [[buffer(0)]],
                                device const float4 *corr [[buffer(1)]],
                                device float4 *cmy [[buffer(2)]],
                                device const float *curves [[buffer(3)]],
                                constant float *mats [[buffer(4)]],
                                constant SFDevelopArgs &A [[buffer(5)]],
                                uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const uint ks = (uint)(y + A.sy) * A.sw + (x + A.sx);
  const float4 lg = lograw[ks];
  float4 cr = A.use_corr ? corr[ks] : float4(0.0f);
  float crv[3] = { cr.x, cr.y, cr.z };
  if(A.use_corr && A.recv_lm)
    for(int c = 0; c < 3; c++)
    {
      const float Kr = mats[SF_M_LM_RECV + c], cref = mats[SF_M_LM_RECV + 3 + c];
      crv[c] = fp32_div(crv[c] * (Kr + cref), Kr + crv[c]);
    }
  const float lgv[3] = { lg.x - crv[0], lg.y - crv[1], lg.z - crv[2] };
  float out[3];
  for(int c = 0; c < 3; c++) out[c] = sf_curve(curves, lgv[c], A.le0, A.inv_le_step, c);
  cmy[k] = float4(out[0], out[1], out[2], lg.w);
}

static float sf_cl_grain_curve_inverse(device const float *arr, int n, int stride, float target)
{
  const int increasing = arr[(n - 1) * stride] >= arr[0];
  int lo = 0, hi = n - 1;
  while(hi - lo > 1)
  {
    const int mid = (lo + hi) / 2;
    const float v = arr[mid * stride];
    if((increasing && v <= target) || (!increasing && v >= target)) lo = mid;
    else hi = mid;
  }
  const float v0 = arr[lo * stride], v1 = arr[hi * stride];
  const float denom = v1 - v0;
  float frac = (fabs(denom) > 1e-9f) ? fp32_div(target - v0, denom) : 0.0f;
  frac = clamp(frac, 0.0f, 1.0f);
  return (float)lo + frac;
}

static float sf_cl_grain_curve_sample(device const float *arr, int n, int stride, float pos)
{
  int i0 = (int)pos;
  if(i0 < 0) i0 = 0;
  if(i0 > n - 2) i0 = (n - 2 < 0) ? 0 : n - 2;
  const float frac = pos - (float)i0;
  return fma(arr[(i0 + 1) * stride], frac, arr[i0 * stride] * (1.0f - frac));
}

static inline float sf_cl_grain_sample(const float density, const int gx, const int gy,
                                       const int channel_idx, const int seed_ch, const int sl_idx,
                                       const int nle, const int max_sub, const float unif_ch,
                                       const float npart_scale, const uint salt,
                                       device const float *layer_dmax,
                                       device const float *layer_npart,
                                       device const float *layer_dmin,
                                       device const float *layer_curve_total,
                                       device const float *layer_curve)
{
  const int lstride = max_sub * 3;
  const int idx = sl_idx * 3 + channel_idx;
  const float pos = sf_cl_grain_curve_inverse(layer_curve_total + channel_idx, nle, 3, density);
  const float raw = sf_cl_grain_curve_sample(layer_curve + idx, nle, lstride, pos);
  const float d_abs = raw + layer_dmin[idx];
  const uint seed = grain_pixel_seed((uint)gx, (uint)gy, (uint)(seed_ch + sl_idx * 10), salt);
  return grain_layer_particle(d_abs, layer_dmax[idx], layer_npart[idx] * npart_scale, unif_ch, seed);
}

kernel void spektrafilm_grain_gen_raw_sl(device const float4 *dens [[buffer(0)]],
                                         device float4 *raw_out [[buffer(1)]],
                                         device const float *layer_dmax [[buffer(2)]],
                                         device const float *layer_npart [[buffer(3)]],
                                         device const float *layer_dmin [[buffer(4)]],
                                         device const float *layer_curve_total [[buffer(5)]],
                                         device const float *layer_curve [[buffer(6)]],
                                         constant SFGrainGenArgs &A [[buffer(7)]],
                                         uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 d4 = dens[k];
  const int gx = x + A.roi_x, gy = y + A.roi_y;
  float4 r = float4(0.f);
  if(A.mono)
    r.x = sf_cl_grain_sample((d4.x + d4.y + d4.z) * DT_ONE_THIRD, gx, gy, 1, 0, A.sl_idx, A.nle,
                             A.max_sub, A.unif1, A.npart_scale, A.salt, layer_dmax, layer_npart,
                             layer_dmin, layer_curve_total, layer_curve);
  else
  {
    r.x = sf_cl_grain_sample(d4.x, gx, gy, 0, 0, A.sl_idx, A.nle, A.max_sub, A.unif0, A.npart_scale,
                             A.salt, layer_dmax, layer_npart, layer_dmin, layer_curve_total, layer_curve);
    r.y = sf_cl_grain_sample(d4.y, gx, gy, 1, 1, A.sl_idx, A.nle, A.max_sub, A.unif1, A.npart_scale,
                             A.salt, layer_dmax, layer_npart, layer_dmin, layer_curve_total, layer_curve);
    r.z = sf_cl_grain_sample(d4.z, gx, gy, 2, 2, A.sl_idx, A.nle, A.max_sub, A.unif2, A.npart_scale,
                             A.salt, layer_dmax, layer_npart, layer_dmin, layer_curve_total, layer_curve);
  }
  raw_out[k] = r;
}

kernel void spektrafilm_grain_accumulate(device float4 *acc [[buffer(0)]],
                                         device const float4 *src [[buffer(1)]],
                                         constant SFGridArgs &A [[buffer(2)]],
                                         uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  if(A.reset) acc[k] = src[k];
  else acc[k] += src[k];
}

/* flag = mono, f0..f2 = dmin, f3 = amount */
kernel void spektrafilm_grain_finalize(device float4 *grain [[buffer(0)]],
                                       device const float4 *dens [[buffer(1)]],
                                       constant SFGridArgs &A [[buffer(2)]],
                                       uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 d4 = dens[k];
  const float4 a = grain[k];
  const float amount = A.f3;
  if(A.flag)
  {
    const float density = (d4.x + d4.y + d4.z) * DT_ONE_THIRD;
    const float g = a.x - A.f1;
    const float delta = (g - density) * amount;
    grain[k] = float4(delta, delta, delta, 0.f);
  }
  else
  {
    const float gx = a.x - A.f0, gy = a.y - A.f1, gz = a.z - A.f2;
    grain[k] = float4((gx - d4.x) * amount, (gy - d4.y) * amount, (gz - d4.z) * amount, 0.f);
  }
}

kernel void spektrafilm_grain_add(device float4 *dens_buf [[buffer(0)]],
                                  device const float4 *grain_buf [[buffer(1)]],
                                  constant SFGridArgs &A [[buffer(2)]],
                                  uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 d = dens_buf[k];
  const float4 g = grain_buf[k];
  dens_buf[k] = float4(d.x + g.x, d.y + g.y, d.z + g.z, d.w);
}

/* f0..f2 = dmin, f3 = amount */
kernel void spektrafilm_grain_usm(device float4 *cmy [[buffer(0)]],
                                  device const float4 *blurred [[buffer(1)]],
                                  constant SFGridArgs &A [[buffer(2)]],
                                  uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 dmin = float4(A.f0, A.f1, A.f2, 0.0f);
  const float amount = A.f3;
  const float4 D = fmax(cmy[k] + dmin, float4(0.0f));
  const float4 blur = blurred[k] + dmin;
  const float eps = 1e-6f;
  const float ratmax = 4.0f, ratmin = 1.0f / ratmax;
  float4 out;
  out.x = fma(D.x, pow(fmax(fmin(D.x / fmax(blur.x, eps), ratmax), ratmin), amount), -dmin.x);
  out.y = fma(D.y, pow(fmax(fmin(D.y / fmax(blur.y, eps), ratmax), ratmin), amount), -dmin.y);
  out.z = fma(D.z, pow(fmax(fmin(D.z / fmax(blur.z, eps), ratmax), ratmin), amount), -dmin.z);
  out.w = 0.0f;
  cmy[k] = out;
}

static inline float3 sf_print_loge(const float4 in, device const float *lut, device const float *sx,
                                   device const float *sy, device const float *sz,
                                   device const float *cmn, device const float *cmx,
                                   const int steps, const float lo0, const float lo1, const float lo2,
                                   const float inv0, const float inv1, const float inv2,
                                   const float log10_print_exposure)
{
  const float scale = (float)(steps - 1);
  const float r = (in.x - lo0) * inv0 * scale;
  const float g = (in.y - lo1) * inv1 * scale;
  const float b = (in.z - lo2) * inv2 * scale;
  float3 l1 = sf_pchip3d(lut, sx, sy, sz, cmn, cmx, steps, r, g, b);
  float3 out;
  out.x = fmax(l1.x + log10_print_exposure, -30.0f);
  out.y = fmax(l1.y + log10_print_exposure, -30.0f);
  out.z = fmax(l1.z + log10_print_exposure, -30.0f);
  return out;
}

static inline float3 sf_print_density(const float3 loge, device const float *print_curves,
                                      const float le0, const float inv_le_step)
{
  return float3(sf_curve(print_curves, loge.x, le0, inv_le_step, 0),
                sf_curve(print_curves, loge.y, le0, inv_le_step, 1),
                sf_curve(print_curves, loge.z, le0, inv_le_step, 2));
}

kernel void spektrafilm_print_expose(device const float4 *cmy [[buffer(0)]],
                                     device float4 *loge [[buffer(1)]],
                                     device const float *lut [[buffer(2)]],
                                     device const float *sx [[buffer(3)]],
                                     device const float *sy [[buffer(4)]],
                                     device const float *sz [[buffer(5)]],
                                     device const float *cmn [[buffer(6)]],
                                     device const float *cmx [[buffer(7)]],
                                     constant SFPrintArgs &A [[buffer(8)]],
                                     uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 in = cmy[k];
  float3 out = sf_print_loge(in, lut, sx, sy, sz, cmn, cmx, A.steps, A.lo0, A.lo1, A.lo2, A.inv0,
                             A.inv1, A.inv2, A.log10_print_exposure);
  if(A.linear) out = float3(sf_pow10f(out.x), sf_pow10f(out.y), sf_pow10f(out.z));
  loge[k] = float4(out.x, out.y, out.z, in.w);
}

kernel void spektrafilm_print_develop(device const float4 *loge [[buffer(0)]],
                                      device float4 *cmy [[buffer(1)]],
                                      device const float *print_curves [[buffer(2)]],
                                      constant SFPrintArgs &A [[buffer(3)]],
                                      uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 in = loge[(uint)(y + A.sy) * A.sw + (x + A.sx)];
  const float3 out = sf_print_density(float3(in.x, in.y, in.z), print_curves, A.le0, A.inv_le_step);
  cmy[k] = float4(out.x, out.y, out.z, in.w);
}

/* stage 6: scan. Buffers 2..8 are the print tables (enlarger when print_on),
   9..14 the scan tables. */
kernel void spektrafilm_scan(device const float4 *cmy [[buffer(0)]],
                             device float4 *rgb_out [[buffer(1)]],
                             device const float *plut [[buffer(2)]],
                             device const float *psx [[buffer(3)]],
                             device const float *psy [[buffer(4)]],
                             device const float *psz [[buffer(5)]],
                             device const float *pcmn [[buffer(6)]],
                             device const float *pcmx [[buffer(7)]],
                             device const float *print_curves [[buffer(8)]],
                             device const float *lut [[buffer(9)]],
                             device const float *sx [[buffer(10)]],
                             device const float *sy [[buffer(11)]],
                             device const float *sz [[buffer(12)]],
                             device const float *cmn [[buffer(13)]],
                             device const float *cmx [[buffer(14)]],
                             constant float *mats [[buffer(15)]],
                             device const float *cmax_table [[buffer(16)]],
                             device const float4 *glare [[buffer(17)]],
                             constant SFScanArgs &A [[buffer(18)]],
                             uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  float4 c4 = cmy[k];
  if(A.print_on)
  {
    const float3 loge = sf_print_loge(c4, plut, psx, psy, psz, pcmn, pcmx, A.steps, A.plo0, A.plo1,
                                      A.plo2, A.pinv0, A.pinv1, A.pinv2, A.log10_print_exposure);
    const float3 pd = sf_print_density(loge, print_curves, A.le0, A.inv_le_step);
    c4 = float4(pd.x, pd.y, pd.z, c4.w);
  }
  const float scale = (float)(A.steps - 1);
  const float r = (c4.x - A.lo0) * A.inv0 * scale;
  const float g = (c4.y - A.lo1) * A.inv1 * scale;
  const float b = (c4.z - A.lo2) * A.inv2 * scale;
  float3 lx = sf_pchip3d(lut, sx, sy, sz, cmn, cmx, A.steps, r, g, b);
  float3 xyz = float3(sf_pow10f(lx.x), sf_pow10f(lx.y), sf_pow10f(lx.z));
  if(A.out_luminance_boost != 1.0f) xyz *= A.out_luminance_boost;
  if(A.bw_on)
  {
    const float yc = grain_clampf(fma(A.bw_m, xyz.y, A.bw_q), 0.0f, 1.0f);
    xyz *= yc / (xyz.y + 1e-10f);
  }
  if(A.glare_on)
  {
    const float gv = glare[k].x;
    xyz = float3(fma(gv, A.glare_x, xyz.x), fma(gv, A.glare_y, xyz.y), fma(gv, A.glare_z, xyz.z));
  }
  float3 rgb = sf_mat3(mats + SF_M_OUT, xyz);

  if(A.compress_mode == 1)
  {
    float3 lab = sf_xyz_to_oklab(mats, sf_mat3(mats + SF_M_RGB2XYZ, rgb));
    float L = sf_knee(lab.x, 0.7f, 1.0f, 2.2f);
    /* hypot(): Metal has none; sqrt of an fma'd sum of squares */
    const float C = sqrt(fma(lab.y, lab.y, lab.z * lab.z));
    const float hh = atan2(lab.z, lab.y);
    const float C_max = fmax(sf_cmax_lookup(cmax_table, A.cmax_nl, A.cmax_nh, L, hh), 1e-9f);
    const float d = sf_knee(C / C_max, 0.0f, 1.0f, 6.0f);
    const float C_new = d * C_max;
    float3 lab_new = float3(L, C_new * cos(hh), C_new * sin(hh));
    rgb = sf_mat3(mats + SF_M_XYZ2RGB, sf_oklab_to_xyz(mats, lab_new));
  }
  else if(A.compress_mode == 2)
  {
    const float ach = fmax(rgb.x, fmax(rgb.y, rgb.z));
    if(ach > 1e-12f)
    {
      float v[3] = { rgb.x, rgb.y, rgb.z };
      for(int c = 0; c < 3; c++)
      {
        const float d = (ach - v[c]) / ach;
        const float dc = sf_knee(d, 0.0f, 1.0f, 6.0f);
        v[c] = ach * (1.0f - dc);
      }
      rgb = float3(v[0], v[1], v[2]);
    }
  }
  if(A.out_scale != 1.0f) rgb *= A.out_scale;
  rgb_out[k] = float4(rgb.x, rgb.y, rgb.z, 0.0f);
}

/* Output: scanned RGB with the input's alpha (spektrafilm_crop_out, whole frame) */
kernel void spektrafilm_finish(device const float4 *rgb [[buffer(0)]],
                               device const float4 *in [[buffer(1)]],
                               device float4 *out [[buffer(2)]],
                               constant SFGridArgs &A [[buffer(3)]],
                               uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float4 v = rgb[k];
  out[k] = float4(v.x, v.y, v.z, in[k].w);
}

/* f0 = amount */
kernel void spektrafilm_scan_usm(device float4 *rgb [[buffer(0)]],
                                 device const float4 *blurred [[buffer(1)]],
                                 constant SFGridArgs &A [[buffer(2)]],
                                 uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float amount = A.f0;
  const float4 D = rgb[k], blur = blurred[k];
  rgb[k] = float4(fma(amount, D.x - blur.x, D.x), fma(amount, D.y - blur.y, D.y),
                  fma(amount, D.z - blur.z, D.z), D.w);
}

kernel void spektrafilm_glare_gen(device float4 *field [[buffer(0)]],
                                  constant SFGlareArgs &A [[buffer(1)]],
                                  uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint seed = grain_pixel_seed((uint)(x + A.roi_x), (uint)(y + A.roi_y), 0x5eedu, A.salt);
  const float g = A.mean * exp(fma(A.s, grain_normal(seed), A.bias));
  field[(uint)y * A.w + x] = float4(g, g, g, 0.0f);
}

/* ======================================================================== */
/* spatial-effect kernels                                                   */
/* ======================================================================== */

#define YVV_CHUNK 64
#define YVV_TILE_PITCH (YVV_CHUNK + 1)
#define YVV_TG_W 8
#define YVV_TG_H 16

/* Rows: threadgroups of YVV_TG_W x YVV_TG_H threads cover YVV_TG_H rows;
   dispatch threadgroups (1, ceil(h / YVV_TG_H)). */
kernel void spektrafilm_yvv_row_4c(device const float4 *src [[buffer(0)]],
                                   device float4 *dst [[buffer(1)]],
                                   constant SFBlurArgs &A [[buffer(2)]],
                                   uint2 tid [[thread_position_in_threadgroup]],
                                   uint2 tgid [[threadgroup_position_in_grid]])
{
  threadgroup float4 tile[YVV_TG_H * YVV_TILE_PITCH];
  const int w = A.w, h = A.h;
  const int tw = YVV_TG_W;
  const int lx = (int)tid.x, ly = (int)tid.y;
  const int row = (int)tgid.y * YVV_TG_H + ly;
  const bool valid = row < h;
  const float4 B = float4(A.B[0], A.B[1], A.B[2], A.B[3]);
  const float4 B2 = float4(A.B2[0], A.B2[1], A.B2[2], A.B2[3]);
  const float4 B3 = float4(A.B3[0], A.B3[1], A.B3[2], A.B3[3]);
  device const float4 *s = src + (uint)min(row, h - 1) * w;
  device float4 *d = dst + (uint)min(row, h - 1) * w;
  threadgroup float4 *t = tile + ly * YVV_TILE_PITCH;
  const int last = ((w - 1) / YVV_CHUNK) * YVV_CHUNK;

  float4 w1 = s[0], w2 = w1, w3 = w1;
  for(int c0 = 0; c0 < w; c0 += YVV_CHUNK)
  {
    const int n = min(YVV_CHUNK, w - c0);
    for(int j = lx; valid && j < n; j += tw) t[j] = s[c0 + j];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(valid && lx == 0)
    {
      for(int j = 0; j < n; j++)
      {
        const float4 v = w1 + fma(B, t[j] - w1, fma(B2, w2 - w1, B3 * (w3 - w1)));
        t[j] = v; w3 = w2; w2 = w1; w1 = v;
      }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for(int j = lx; valid && j < n; j += tw) d[c0 + j] = t[j];
    threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
  }

  /* w1 holds d[w - 1] (only item 0 runs the recursion) */
  float4 v1 = w1, v2 = v1, v3 = v1;
  for(int c0 = last; c0 >= 0; c0 -= YVV_CHUNK)
  {
    const int n = min(YVV_CHUNK, w - c0);
    for(int j = lx; valid && j < n; j += tw) t[j] = d[c0 + j];
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if(valid && lx == 0)
    {
      for(int j = n - 1; j >= 0; j--)
      {
        const float4 v = v1 + fma(B, t[j] - v1, fma(B2, v2 - v1, B3 * (v3 - v1)));
        t[j] = v; v3 = v2; v2 = v1; v1 = v;
      }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for(int j = lx; valid && j < n; j += tw) d[c0 + j] = t[j];
    threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
  }
}

/* Columns: one thread per column, grid (w, 1). */
kernel void spektrafilm_yvv_col_4c(device const float4 *src [[buffer(0)]],
                                   device float4 *dst [[buffer(1)]],
                                   constant SFBlurArgs &A [[buffer(2)]],
                                   uint gidx [[thread_position_in_grid]])
{
  const int col = (int)gidx, w = A.w, h = A.h;
  if(col >= w) return;
  const float4 B = float4(A.B[0], A.B[1], A.B[2], A.B[3]);
  const float4 B2 = float4(A.B2[0], A.B2[1], A.B2[2], A.B2[3]);
  const float4 B3 = float4(A.B3[0], A.B3[1], A.B3[2], A.B3[3]);
  float4 w1 = src[col], w2 = w1, w3 = w1;
  for(int i = 0; i < h; i++)
  {
    const uint k = (uint)i * w + col;
    const float4 v = w1 + fma(B, src[k] - w1, fma(B2, w2 - w1, B3 * (w3 - w1)));
    dst[k] = v; w3 = w2; w2 = w1; w1 = v;
  }
  float4 v1 = dst[(uint)(h - 1) * w + col], v2 = v1, v3 = v1;
  for(int i = h - 1; i >= 0; i--)
  {
    const uint k = (uint)i * w + col;
    const float4 v = v1 + fma(B, dst[k] - v1, fma(B2, v2 - v1, B3 * (v3 - v1)));
    dst[k] = v; v3 = v2; v2 = v1; v1 = v;
  }
}

kernel void spektrafilm_yvv_col_4c_accum(device float4 *buf [[buffer(0)]],
                                         device float4 *acc [[buffer(1)]],
                                         constant SFBlurArgs &A [[buffer(2)]],
                                         uint gidx [[thread_position_in_grid]])
{
  const int col = (int)gidx, w = A.w, h = A.h;
  if(col >= w) return;
  const float4 B = float4(A.B[0], A.B[1], A.B[2], A.B[3]);
  const float4 B2 = float4(A.B2[0], A.B2[1], A.B2[2], A.B2[3]);
  const float4 B3 = float4(A.B3[0], A.B3[1], A.B3[2], A.B3[3]);
  float4 w1 = buf[col], w2 = w1, w3 = w1;
  for(int i = 0; i < h; i++)
  {
    const uint k = (uint)i * w + col;
    const float4 v = w1 + fma(B, buf[k] - w1, fma(B2, w2 - w1, B3 * (w3 - w1)));
    buf[k] = v; w3 = w2; w2 = w1; w1 = v;
  }
  float4 v1 = buf[(uint)(h - 1) * w + col], v2 = v1, v3 = v1;
  for(int i = h - 1; i >= 0; i--)
  {
    const uint k = (uint)i * w + col;
    const float4 v = v1 + fma(B, buf[k] - v1, fma(B2, v2 - v1, B3 * (v3 - v1)));
    const float4 a = A.reset ? float4(0.f) : acc[k];
    acc[k] = float4(fma(A.wr, v.x, a.x), fma(A.wg, v.y, a.y), fma(A.wb, v.z, a.z), v.w);
    v3 = v2; v2 = v1; v1 = v;
  }
}

kernel void spektrafilm_wide_rows(device const float4 *in [[buffer(0)]],
                                  device float4 *rows [[buffer(1)]],
                                  constant SFWideArgs &A [[buffer(2)]],
                                  uint2 gid [[thread_position_in_grid]])
{
  const int X = (int)gid.x, y = (int)gid.y;
  if(X >= A.lw || y >= A.h) return;
  const int x0 = max(X * A.k - A.ox, 0), x1 = min((X + 1) * A.k - A.ox, A.w);
  float4 rs = float4(0.0f);
  for(int x = x0; x < x1; x++) rs += in[(uint)y * A.w + x];
  rows[(uint)y * A.lw + X] = rs;
}

kernel void spektrafilm_wide_down(device const float4 *rows [[buffer(0)]],
                                  device float4 *low [[buffer(1)]],
                                  device const float *inv [[buffer(2)]],
                                  constant SFWideArgs &A [[buffer(3)]],
                                  uint2 gid [[thread_position_in_grid]])
{
  const int X = (int)gid.x, Y = (int)gid.y;
  if(X >= A.lw || Y >= A.lh) return;
  const int x0 = max(X * A.k - A.ox, 0), x1 = min((X + 1) * A.k - A.ox, A.w);
  const int y0 = max(Y * A.k - A.oy, 0), y1 = min((Y + 1) * A.k - A.oy, A.h);
  const float ix = inv[x1 - x0];
  float4 lo = float4(0.0f);
  for(int y = y0; y < y1; y++) lo = fma(rows[(uint)y * A.lw + X], float4(ix), lo);
  low[(uint)Y * A.lw + X] = lo * inv[y1 - y0];
}

kernel void spektrafilm_wide_block(device const float4 *in [[buffer(0)]],
                                   device float4 *low [[buffer(1)]],
                                   device const float *inv [[buffer(2)]],
                                   constant SFWideArgs &A [[buffer(3)]],
                                   uint2 gid [[thread_position_in_grid]])
{
  const int X = (int)gid.x, Y = (int)gid.y;
  if(X >= A.lw || Y >= A.lh) return;
  const int x0 = max(X * A.k - A.ox, 0), x1 = min((X + 1) * A.k - A.ox, A.w);
  const int y0 = max(Y * A.k - A.oy, 0), y1 = min((Y + 1) * A.k - A.oy, A.h);
  const float ix = inv[x1 - x0];
  float4 lo = float4(0.0f);
  for(int y = y0; y < y1; y++)
  {
    float4 rs = float4(0.0f);
    for(int x = x0; x < x1; x++) rs += in[(uint)y * A.w + x];
    lo = fma(rs, float4(ix), lo);
  }
  low[(uint)Y * A.lw + X] = lo * inv[y1 - y0];
}

static inline float4 sf_wide_up(device const float4 *low, const int x, const int y, const int k,
                                const int lw, const int lh, const int ox, const int oy,
                                const float inv2k)
{
  const float v = (float)(2 * (y + oy) + 1 - k) * inv2k;
  int j0 = (int)floor(v), j1;
  float fy;
  if(j0 < 0) { j0 = j1 = 0; fy = 0.0f; }
  else if(j0 >= lh - 1) { j0 = j1 = lh - 1; fy = 0.0f; }
  else { j1 = j0 + 1; fy = v - (float)j0; }
  const float u = (float)(2 * (x + ox) + 1 - k) * inv2k;
  int i0 = (int)floor(u), i1;
  float fx;
  if(i0 < 0) { i0 = i1 = 0; fx = 0.0f; }
  else if(i0 >= lw - 1) { i0 = i1 = lw - 1; fx = 0.0f; }
  else { i1 = i0 + 1; fx = u - (float)i0; }
  const float4 p00 = low[(uint)j0 * lw + i0], p01 = low[(uint)j0 * lw + i1];
  const float4 p10 = low[(uint)j1 * lw + i0], p11 = low[(uint)j1 * lw + i1];
  const float4 top = fma(float4(fx), p01 - p00, p00);
  const float4 bot = fma(float4(fx), p11 - p10, p10);
  return fma(float4(fy), bot - top, top);
}

kernel void spektrafilm_wide_up(device const float4 *low [[buffer(0)]],
                                device float4 *out [[buffer(1)]],
                                constant SFWideArgs &A [[buffer(2)]],
                                uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  out[(uint)y * A.w + x] = sf_wide_up(low, x, y, A.k, A.lw, A.lh, A.ox, A.oy, A.inv2k);
}

kernel void spektrafilm_wide_up_accum(device const float4 *low [[buffer(0)]],
                                      device float4 *acc [[buffer(1)]],
                                      constant SFWideArgs &A [[buffer(2)]],
                                      uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const float4 b = sf_wide_up(low, x, y, A.k, A.lw, A.lh, A.ox, A.oy, A.inv2k);
  const uint i = (uint)y * A.w + x;
  const float4 a = A.reset ? float4(0.f) : acc[i];
  acc[i] = float4(fma(A.wr, b.x, a.x), fma(A.wg, b.y, a.y), fma(A.wb, b.z, a.z), b.w);
}

kernel void spektrafilm_gauss_row_4c(device const float4 *src [[buffer(0)]],
                                     device float4 *dst [[buffer(1)]],
                                     device const float4 *weights [[buffer(2)]],
                                     constant SFBlurArgs &A [[buffer(3)]],
                                     uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const int w = A.w, radius = A.radius;
  float4 acc = float4(0.0f);
  for(int k = -radius; k <= radius; k++)
  {
    int xx = x + k;
    xx = xx < 0 ? 0 : (xx >= w ? w - 1 : xx);
    acc = fma(weights[k + radius], src[(uint)y * w + xx], acc);
  }
  dst[(uint)y * w + x] = acc;
}

kernel void spektrafilm_gauss_col_4c(device const float4 *src [[buffer(0)]],
                                     device float4 *dst [[buffer(1)]],
                                     device const float4 *weights [[buffer(2)]],
                                     constant SFBlurArgs &A [[buffer(3)]],
                                     uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const int w = A.w, h = A.h, radius = A.radius;
  float4 acc = float4(0.0f);
  for(int k = -radius; k <= radius; k++)
  {
    int yy = y + k;
    yy = yy < 0 ? 0 : (yy >= h ? h - 1 : yy);
    acc = fma(weights[k + radius], src[(uint)yy * w + x], acc);
  }
  dst[(uint)y * w + x] = acc;
}

kernel void spektrafilm_gauss_col_4c_accum(device const float4 *src [[buffer(0)]],
                                           device float4 *acc [[buffer(1)]],
                                           device const float4 *weights [[buffer(2)]],
                                           constant SFBlurArgs &A [[buffer(3)]],
                                           uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const int w = A.w, h = A.h, radius = A.radius;
  float4 b = float4(0.0f);
  for(int k = -radius; k <= radius; k++)
  {
    int yy = y + k;
    yy = yy < 0 ? 0 : (yy >= h ? h - 1 : yy);
    b = fma(weights[k + radius], src[(uint)yy * w + x], b);
  }
  const uint i = (uint)y * w + x;
  const float4 a = A.reset ? float4(0.f) : acc[i];
  acc[i] = float4(fma(A.wr, b.x, a.x), fma(A.wg, b.y, a.y), fma(A.wb, b.z, a.z), b.w);
}

/* f0 = s_amount, f1..f3 = ws_r, ws_g, ws_b */
kernel void spektrafilm_scatter_combine(device const float4 *raw [[buffer(0)]],
                                        device const float4 *core [[buffer(1)]],
                                        device const float4 *tail [[buffer(2)]],
                                        device float4 *out [[buffer(3)]],
                                        constant SFGridArgs &A [[buffer(4)]],
                                        uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float s_amount = A.f0, ws_r = A.f1, ws_g = A.f2, ws_b = A.f3;
  float4 r = raw[k], c = core[k], t = tail[k], o;
  o.x = fma(s_amount, fma(ws_r, t.x, (1.f - ws_r) * c.x) - r.x, r.x);
  o.y = fma(s_amount, fma(ws_g, t.y, (1.f - ws_g) * c.y) - r.y, r.y);
  o.z = fma(s_amount, fma(ws_b, t.z, (1.f - ws_b) * c.z) - r.z, r.z);
  o.w = r.w;
  out[k] = o;
}

/* f0..f2 = a_r, a_g, a_b */
kernel void spektrafilm_halation_apply(device float4 *raw [[buffer(0)]],
                                       device const float4 *blur [[buffer(1)]],
                                       constant SFGridArgs &A [[buffer(2)]],
                                       uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  float4 r = raw[k], b = blur[k];
  r.x = fp32_div(fma(A.f0, b.x, r.x), 1.f + A.f0);
  r.y = fp32_div(fma(A.f1, b.y, r.y), 1.f + A.f1);
  r.z = fp32_div(fma(A.f2, b.z, r.z), 1.f + A.f2);
  raw[k] = r;
}

/* f0..f2 = wr, wg, wb */
kernel void spektrafilm_diffusion_accum(device const float4 *blurred [[buffer(0)]],
                                        device float4 *acc [[buffer(1)]],
                                        constant SFGridArgs &A [[buffer(2)]],
                                        uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  float4 b = blurred[k];
  float4 a = A.reset ? float4(0.f) : acc[k];
  acc[k] = float4(fma(A.f0, b.x, a.x), fma(A.f1, b.y, a.y), fma(A.f2, b.z, a.z), b.w);
}

/* f0 = p_s, flag = to_log */
kernel void spektrafilm_diffusion_mix(device float4 *plane [[buffer(0)]],
                                      device const float4 *acc [[buffer(1)]],
                                      constant SFGridArgs &A [[buffer(2)]],
                                      uint2 gid [[thread_position_in_grid]])
{
  GID_GUARD(A.w, A.h);
  const uint k = (uint)y * A.w + x;
  const float p_s = A.f0;
  float4 e = plane[k], s = acc[k];
  float4 m = float4(fma(p_s, s.x, (1.f - p_s) * e.x), fma(p_s, s.y, (1.f - p_s) * e.y),
                    fma(p_s, s.z, (1.f - p_s) * e.z), e.w);
  if(A.flag)
    m = float4(sf_log10f(fmax(m.x, 0.0f) + SF_LOG_EPS), sf_log10f(fmax(m.y, 0.0f) + SF_LOG_EPS),
               sf_log10f(fmax(m.z, 0.0f) + SF_LOG_EPS), m.w);
  plane[k] = m;
}
