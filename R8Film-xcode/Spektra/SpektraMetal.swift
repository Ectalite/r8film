/*
    R8Film — Metal host for the spektrafilm pipeline.
    A port of process_cl() and its blur helpers from darktable's
    src/iop/spektrafilm.c (Copyright (C) 2026 darktable developers), GPLv3.

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    Film modeling powered by spektrafilm (https://github.com/andreavolpato/spektrafilm),
    GPLv3, (c) Andrea Volpato.

    Whole-frame rendering: darktable's roi_in == roi_out case, so the work
    window never shrinks and every image coordinate is the buffer coordinate.
*/
import Foundation
import Metal

enum SpektraGPUError: Error {
    case noDevice, missingKernel(String), allocation, unsupportedBlur(String)
}

/// Device copies of everything sf_sim_gpu_export() produced for one simulation.
nonisolated final class SpektraGPUTables: @unchecked Sendable {
    let gpu: UnsafeMutablePointer<sf_sim_gpu_t>
    let mats, tc, curves, curvesCorr: MTLBuffer
    let enlLut, enlSx, enlSy, enlSz, enlCmin, enlCmax, printCurves: MTLBuffer?
    let scanLut, scanSx, scanSy, scanSz, scanCmin, scanCmax, cmax: MTLBuffer
    let grainDmax, grainNpart, grainDmin, grainTotal, grainCurve: MTLBuffer

    /// `sim` must outlive these tables (the export borrows some of its storage).
    init(sim: OpaquePointer, device: MTLDevice) throws {
        guard let g = sf_sim_gpu_export(sim) else { throw SpektraGPUError.allocation }
        gpu = g
        func buf(_ p: UnsafeRawPointer?, _ count: Int) throws -> MTLBuffer {
            guard let p, count > 0,
                  let b = device.makeBuffer(bytes: p, length: count * 4, options: .storageModeShared)
            else { throw SpektraGPUError.allocation }
            return b
        }
        var m = [Float](repeating: 0, count: Int(SF_M_TOTAL))
        sf_gpu_pack_mats(g, &m)
        mats = try buf(m, m.count)
        let n = Int(g.pointee.steps)
        let n3 = n * n * n * 3, m3 = (n - 1) * (n - 1) * (n - 1) * 3
        let nle = 256, maxsub = Int(SF_GRAIN_MAX_SUBLAYERS)
        tc = try buf(g.pointee.tc_lut, Int(g.pointee.tc_n) * Int(g.pointee.tc_n) * 3)
        curves = try buf(g.pointee.curves_norm, nle * 3)
        curvesCorr = try buf(g.pointee.couplers_active != 0 ? g.pointee.curves_before : g.pointee.curves_norm, nle * 3)
        if g.pointee.has_print != 0 {
            enlLut = try buf(g.pointee.enl_lut, n3)
            enlSx = try buf(g.pointee.enl_sx, n3)
            enlSy = try buf(g.pointee.enl_sy, n3)
            enlSz = try buf(g.pointee.enl_sz, n3)
            enlCmin = try buf(g.pointee.enl_cmin, m3)
            enlCmax = try buf(g.pointee.enl_cmax, m3)
            printCurves = try buf(g.pointee.print_curves, nle * 3)
        } else {
            enlLut = nil; enlSx = nil; enlSy = nil; enlSz = nil; enlCmin = nil; enlCmax = nil; printCurves = nil
        }
        scanLut = try buf(g.pointee.scan_lut, n3)
        scanSx = try buf(g.pointee.scan_sx, n3)
        scanSy = try buf(g.pointee.scan_sy, n3)
        scanSz = try buf(g.pointee.scan_sz, n3)
        scanCmin = try buf(g.pointee.scan_cmin, m3)
        scanCmax = try buf(g.pointee.scan_cmax, m3)
        if let t = g.pointee.cmax_table {
            cmax = try buf(t, Int(g.pointee.cmax_nl) * Int(g.pointee.cmax_nh))
        } else {
            cmax = try buf(m, 1)
        }
        grainDmax = try withUnsafeBytes(of: g.pointee.grain_layer_dmax) { try buf($0.baseAddress, maxsub * 3) }
        grainNpart = try withUnsafeBytes(of: g.pointee.grain_layer_npart) { try buf($0.baseAddress, maxsub * 3) }
        grainDmin = try withUnsafeBytes(of: g.pointee.grain_layer_dmin) { try buf($0.baseAddress, maxsub * 3) }
        grainTotal = try buf(g.pointee.grain_layer_curve_total, nle * 3)
        grainCurve = try buf(g.pointee.grain_layer_curve, nle * maxsub * 3)
    }

    deinit { sf_sim_gpu_free(gpu) }
}

nonisolated final class SpektraMetal: @unchecked Sendable {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private let lock = NSLock()

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), library: MTLLibrary? = nil) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw SpektraGPUError.noDevice }
        guard let lib = library ?? device.makeDefaultLibrary() else { throw SpektraGPUError.missingKernel("library") }
        self.device = device
        self.queue = queue
        self.library = lib
    }

    private func pipeline(_ name: String) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let p = pipelines[name] { return p }
        guard let f = library.makeFunction(name: name) else { throw SpektraGPUError.missingKernel(name) }
        let p = try device.makeComputePipelineState(function: f)
        pipelines[name] = p
        return p
    }

    // MARK: - Render

    /// Renders RGBA float (linear Rec.2020) `input` (w*h*16 bytes) and returns the result
    /// in a new shared buffer of the same layout. Mirrors darktable's process_cl().
    func render(sim: OpaquePointer, tables: SpektraGPUTables, look p: sf_look_t,
                input: MTLBuffer, width w: Int, height h: Int,
                longEdge: Float, previewScale: Float, salt: UInt32) throws -> MTLBuffer {
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw SpektraGPUError.allocation
        }
        let ctx = Ctx(owner: self, enc: enc, w: w, h: h)
        let output = try ctx.encodePipeline(sim: sim, t: tables, p: p, input: input,
                                            longEdge: longEdge, previewScale: previewScale, salt: salt)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        return output
    }

    // MARK: - Encoding context

    private final class Ctx {
        let owner: SpektraMetal
        let enc: MTLComputeCommandEncoder
        let w: Int, h: Int
        var device: MTLDevice { owner.device }

        init(owner: SpektraMetal, enc: MTLComputeCommandEncoder, w: Int, h: Int) {
            self.owner = owner; self.enc = enc; self.w = w; self.h = h
        }

        func newBuffer(_ floats: Int) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: max(floats, 4) * 4, options: .storageModePrivate) else {
                throw SpektraGPUError.allocation
            }
            return b
        }

        /// Small host arrays go inline (setBytes); larger ones into a buffer.
        func setFloats(_ a: [Float], index: Int) {
            let bytes = a.count * 4
            if bytes <= 4096 {
                a.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: bytes, index: index) }
            } else {
                let b = device.makeBuffer(bytes: a, length: bytes, options: .storageModeShared)!
                enc.setBuffer(b, offset: 0, index: index)
            }
        }

        func args<T: BitwiseCopyable>(_ v: T, index: Int) {
            withUnsafeBytes(of: v) { enc.setBytes($0.baseAddress!, length: MemoryLayout<T>.stride, index: index) }
        }

        func dispatch(_ name: String, _ gw: Int, _ gh: Int, _ bind: () -> Void) throws {
            let ps = try owner.pipeline(name)
            enc.setComputePipelineState(ps)
            bind()
            let tw = ps.threadExecutionWidth
            let th = max(1, min(ps.maxTotalThreadsPerThreadgroup / tw, gh > 1 ? 8 : 1))
            enc.dispatchThreads(MTLSize(width: gw, height: gh, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        }

        func grid(reset: Int32 = 0, flag: Int32 = 0, _ f0: Float = 0, _ f1: Float = 0,
                  _ f2: Float = 0, _ f3: Float = 0, w: Int? = nil, h: Int? = nil) -> SFGridArgs {
            SFGridArgs(w: Int32(w ?? self.w), h: Int32(h ?? self.h), reset: reset, flag: flag,
                       f0: f0, f1: f1, f2: f2, f3: f3)
        }

        // MARK: blur helpers (darktable's _sf_*_cl)

        static func blurRounds(_ sigma: Float) -> Int32 {
            var passSigma: Float = 0
            return sigma >= SF_GAUSS_EXACT_MAX_SIGMA ? sf_gauss_iir_passes(sigma, &passSigma) : 0
        }

        func gaussKernel4(_ sigma: [Float]) -> ([Float], Int32) {
            var kw = [Float](repeating: 0, count: 4 * (2 * Int(SF_GAUSS_MAX_RADIUS) + 1))
            let r = sigma.withUnsafeBufferPointer { sf_gauss_kernel4($0.baseAddress, &kw) }
            return (Array(kw[0..<(4 * (2 * Int(r) + 1))]), r)
        }

        /// _sf_yvv_blur_cl
        func yvvBlur(src: MTLBuffer, dst: MTLBuffer?, tmp: MTLBuffer, sigma: [Float],
                     acc: MTLBuffer?, wt: [Float]?, reset: Bool, w: Int? = nil, h: Int? = nil) throws {
            let w = w ?? self.w, h = h ?? self.h
            var a = SFBlurArgs()
            a.w = Int32(w); a.h = Int32(h); a.reset = reset ? 1 : 0
            var B = [Float](repeating: 0, count: 4), B2 = B, B3 = B
            var passes: Int32 = 1
            for c in 0..<3 {
                var b = [Float](repeating: 0, count: 4)
                var passSigma = sigma[c]
                let n = sf_gauss_iir_passes(sigma[c], &passSigma)
                if c > 0 && n != passes { throw SpektraGPUError.unsupportedBlur("yvv passes differ") }
                passes = n
                sf_gauss_yvv_coeffs(passSigma, &b)
                B[c] = b[0]; B2[c] = b[2]; B3[c] = b[3]
            }
            B[3] = B[0]; B2[3] = B2[0]; B3[3] = B3[0]
            a.B = (B[0], B[1], B[2], B[3]); a.B2 = (B2[0], B2[1], B2[2], B2[3]); a.B3 = (B3[0], B3[1], B3[2], B3[3])
            if let wt { a.wr = wt[0]; a.wg = wt[1]; a.wb = wt[2] }
            if dst == nil && (acc == nil || passes > 1) { throw SpektraGPUError.unsupportedBlur("yvv without dst") }
            let rowPS = try owner.pipeline("spektrafilm_yvv_row_4c")
            for pass in 0..<Int(passes) {
                let input = pass == 0 ? src : dst!
                enc.setComputePipelineState(rowPS)
                enc.setBuffer(input, offset: 0, index: 0)
                enc.setBuffer(tmp, offset: 0, index: 1)
                args(a, index: 2)
                enc.dispatchThreadgroups(MTLSize(width: 1, height: (h + 15) / 16, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 8, height: 16, depth: 1))
                if let acc, pass == Int(passes) - 1 {
                    try dispatch("spektrafilm_yvv_col_4c_accum", w, 1) {
                        enc.setBuffer(tmp, offset: 0, index: 0)
                        enc.setBuffer(acc, offset: 0, index: 1)
                        args(a, index: 2)
                    }
                } else {
                    try dispatch("spektrafilm_yvv_col_4c", w, 1) {
                        enc.setBuffer(tmp, offset: 0, index: 0)
                        enc.setBuffer(dst!, offset: 0, index: 1)
                        args(a, index: 2)
                    }
                }
            }
        }

        /// _sf_blur_wide_cl
        func blurWide(src: MTLBuffer, dst: MTLBuffer?, sigma: Float, acc: MTLBuffer?,
                      wt: [Float]?, reset: Bool) throws {
            var k: Int32 = 0, lw: Int32 = 0, lh: Int32 = 0, ox: Int32 = 0, oy: Int32 = 0
            var sigmaLow: Float = 0
            guard sf_wide_blur_plan(sigma, Int32(w), Int32(h), 0, 0, &k, &sigmaLow, &lw, &lh, &ox, &oy) != 0 else {
                throw SpektraGPUError.unsupportedBlur("wide plan")
            }
            var inv = [Float](repeating: 0, count: Int(k) + 1)
            sf_wide_blur_inv_table(k, &inv)
            let (kw, kr) = gaussKernel4([sigmaLow, sigmaLow, sigmaLow])
            let oneKernel = k <= 4
            let low = try newBuffer(4 * Int(lw) * Int(lh))
            let lowtmp = try newBuffer(4 * Int(lw) * Int(lh))
            var wa = SFWideArgs(w: Int32(w), h: Int32(h), k: k, lw: lw, lh: lh, ox: ox, oy: oy,
                                reset: reset ? 1 : 0, inv2k: 1.0 / Float(2 * k),
                                wr: wt?[0] ?? 0, wg: wt?[1] ?? 0, wb: wt?[2] ?? 0)
            if oneKernel {
                try dispatch("spektrafilm_wide_block", Int(lw), Int(lh)) {
                    enc.setBuffer(src, offset: 0, index: 0)
                    enc.setBuffer(low, offset: 0, index: 1)
                    setFloats(inv, index: 2)
                    args(wa, index: 3)
                }
            } else {
                let rows = try newBuffer(4 * Int(lw) * h)
                try dispatch("spektrafilm_wide_rows", Int(lw), h) {
                    enc.setBuffer(src, offset: 0, index: 0)
                    enc.setBuffer(rows, offset: 0, index: 1)
                    args(wa, index: 2)
                }
                try dispatch("spektrafilm_wide_down", Int(lw), Int(lh)) {
                    enc.setBuffer(rows, offset: 0, index: 0)
                    enc.setBuffer(low, offset: 0, index: 1)
                    setFloats(inv, index: 2)
                    args(wa, index: 3)
                }
            }
            var ba = SFBlurArgs()
            ba.w = lw; ba.h = lh; ba.radius = kr
            try dispatch("spektrafilm_gauss_row_4c", Int(lw), Int(lh)) {
                enc.setBuffer(low, offset: 0, index: 0)
                enc.setBuffer(lowtmp, offset: 0, index: 1)
                setFloats(kw, index: 2)
                args(ba, index: 3)
            }
            try dispatch("spektrafilm_gauss_col_4c", Int(lw), Int(lh)) {
                enc.setBuffer(lowtmp, offset: 0, index: 0)
                enc.setBuffer(low, offset: 0, index: 1)
                setFloats(kw, index: 2)
                args(ba, index: 3)
            }
            wa.w = Int32(w); wa.h = Int32(h)
            if let acc {
                try dispatch("spektrafilm_wide_up_accum", w, h) {
                    enc.setBuffer(low, offset: 0, index: 0)
                    enc.setBuffer(acc, offset: 0, index: 1)
                    args(wa, index: 2)
                }
            } else if let dst {
                try dispatch("spektrafilm_wide_up", w, h) {
                    enc.setBuffer(low, offset: 0, index: 0)
                    enc.setBuffer(dst, offset: 0, index: 1)
                    args(wa, index: 2)
                }
            }
        }

        /// _sf_blur_accum_cl
        func blurAccum(src: MTLBuffer, acc: MTLBuffer, blur: MTLBuffer?, tmp: MTLBuffer,
                       sigma: [Float], wt: [Float], reset: Bool) throws {
            let rounds = Self.blurRounds(sigma[0])
            if Self.blurRounds(sigma[1]) != rounds || Self.blurRounds(sigma[2]) != rounds {
                throw SpektraGPUError.unsupportedBlur("rounds differ")
            }
            if rounds != 0 {
                try yvvBlur(src: src, dst: blur, tmp: tmp, sigma: sigma, acc: acc, wt: wt, reset: reset)
                return
            }
            let (kw, kr) = gaussKernel4(sigma)
            var ba = SFBlurArgs()
            ba.w = Int32(w); ba.h = Int32(h); ba.radius = kr; ba.reset = reset ? 1 : 0
            ba.wr = wt[0]; ba.wg = wt[1]; ba.wb = wt[2]
            try dispatch("spektrafilm_gauss_row_4c", w, h) {
                enc.setBuffer(src, offset: 0, index: 0)
                enc.setBuffer(tmp, offset: 0, index: 1)
                setFloats(kw, index: 2)
                args(ba, index: 3)
            }
            try dispatch("spektrafilm_gauss_col_4c_accum", w, h) {
                enc.setBuffer(tmp, offset: 0, index: 0)
                enc.setBuffer(acc, offset: 0, index: 1)
                setFloats(kw, index: 2)
                args(ba, index: 3)
            }
        }

        /// _sf_scatter_blur_cl
        func scatterBlur(src: MTLBuffer, acc: MTLBuffer, blur: MTLBuffer?, tmp: MTLBuffer,
                         sigma: [Float], weight: Float, reset: Bool) throws {
            let rounds = sigma.map(Self.blurRounds)
            var reset = reset
            for c in 0..<3 {
                if (c > 0 && rounds[0] == rounds[c]) || (c > 1 && rounds[1] == rounds[c]) { continue }
                var sg = [Float](repeating: 0, count: 3), wt = sg
                for i in 0..<3 {
                    let member = rounds[i] == rounds[c]
                    sg[i] = member ? sigma[i] : sigma[c]
                    wt[i] = member ? weight : 0
                }
                try blurAccum(src: src, acc: acc, blur: blur, tmp: tmp, sigma: sg, wt: wt, reset: reset)
                reset = false
            }
        }

        /// _sf_blur_term_cl
        func blurTerm(src: MTLBuffer, acc: MTLBuffer, tmp: MTLBuffer, sigma: Float, wt: [Float], reset: Bool) throws {
            if sigma < SF_WIDE_BLUR_EFFECT_SIGMA {
                try blurAccum(src: src, acc: acc, blur: nil, tmp: tmp, sigma: [sigma, sigma, sigma], wt: wt, reset: reset)
            } else {
                try blurWide(src: src, dst: nil, sigma: sigma, acc: acc, wt: wt, reset: reset)
            }
        }

        /// SF_GAUSS_BLUR4_OP
        func gaussBlur4(src: MTLBuffer, dst: MTLBuffer, tmp: MTLBuffer, sigma: Float) throws {
            let (kw, kr) = gaussKernel4([sigma, sigma, sigma])
            var ba = SFBlurArgs()
            ba.w = Int32(w); ba.h = Int32(h); ba.radius = kr
            try dispatch("spektrafilm_gauss_row_4c", w, h) {
                enc.setBuffer(src, offset: 0, index: 0)
                enc.setBuffer(tmp, offset: 0, index: 1)
                setFloats(kw, index: 2)
                args(ba, index: 3)
            }
            try dispatch("spektrafilm_gauss_col_4c", w, h) {
                enc.setBuffer(tmp, offset: 0, index: 0)
                enc.setBuffer(dst, offset: 0, index: 1)
                setFloats(kw, index: 2)
                args(ba, index: 3)
            }
        }

        /// SF_GAUSS_BLUR4_FAST
        func gaussBlur4Fast(_ buf: MTLBuffer, tmp: MTLBuffer, sigma: Float) throws {
            if sigma >= SF_GAUSS_EXACT_MAX_SIGMA {
                try yvvBlur(src: buf, dst: buf, tmp: tmp, sigma: [sigma, sigma, sigma], acc: nil, wt: nil, reset: false)
            } else {
                try gaussBlur4(src: buf, dst: buf, tmp: tmp, sigma: sigma)
            }
        }

        func copy(_ src: MTLBuffer, _ dst: MTLBuffer) throws {
            try dispatch("spektrafilm_grain_accumulate", w, h) {
                enc.setBuffer(dst, offset: 0, index: 0)
                enc.setBuffer(src, offset: 0, index: 1)
                args(grid(reset: 1), index: 2)
            }
        }

        // MARK: process_cl

        func encodePipeline(sim: OpaquePointer, t: SpektraGPUTables, p: sf_look_t, input: MTLBuffer,
                            longEdge: Float, previewScale ps: Float, salt: UInt32) throws -> MTLBuffer {
            let g = t.gpu.pointee
            let npix = w * h
            let pixelUm = p.film_format_mm * 1000 / max(longEdge, 1)
            let previewScale = min(ps, 1)

            var plane = try newBuffer(npix * 4)
            var tmpa = try newBuffer(npix * 4)
            var acc = try newBuffer(npix * 4)
            let gtmp4 = try newBuffer(npix * 4)

            // 1) expose (+ highlight boost)
            do {
                var bp = sf_boost_plan_t()
                let boostOn: Int32 = sf_boost_build_plan(p.boost_ev, p.boost_range, p.protect_ev, &bp) != 0 ? 1 : 0
                let a = SFExposeArgs(w: Int32(w), h: Int32(h), tc_n: g.tc_n, boost_on: boostOn,
                                     ev_scale: g.ev_scale, raw_x0: bp.raw_x0, xmax: bp.xmax,
                                     inv_max: bp.inv_max, a: bp.a, a_log2e: bp.a_log2e,
                                     scale_b: bp.scale, ext: bp.ext, slope: bp.slope)
                try dispatch("spektrafilm_expose", w, h) {
                    enc.setBuffer(input, offset: 0, index: 0)
                    enc.setBuffer(plane, offset: 0, index: 1)
                    enc.setBuffer(t.mats, offset: 0, index: 2)
                    enc.setBuffer(t.tc, offset: 0, index: 3)
                    args(a, index: 4)
                }
            }

            // 2a) diffusion filter on the linear exposure
            if p.diffusion_on != 0 {
                var plan = sf_diffusion_plan_t()
                if sf_diffusion_build_plan(p.diffusion_family, p.diffusion_strength, p.diffusion_warmth, &plan) != 0,
                   plan.p_s > 0 {
                    let dsc = max(Double(p.diffusion_scale), 1e-6)
                    let sig = withUnsafeBytes(of: plan.sigma_um) { Array($0.bindMemory(to: Float.self)) }
                    let wr = withUnsafeBytes(of: plan.wr) { Array($0.bindMemory(to: Float.self)) }
                    let wg = withUnsafeBytes(of: plan.wg) { Array($0.bindMemory(to: Float.self)) }
                    let wb = withUnsafeBytes(of: plan.wb) { Array($0.bindMemory(to: Float.self)) }
                    for j in 0..<Int(plan.n) {
                        let sigma = Float(Double(sig[j]) * dsc / max(Double(pixelUm), 1e-3))
                        try blurTerm(src: plane, acc: acc, tmp: gtmp4, sigma: sigma, wt: [wr[j], wg[j], wb[j]], reset: j == 0)
                    }
                    try dispatch("spektrafilm_diffusion_mix", w, h) {
                        enc.setBuffer(plane, offset: 0, index: 0)
                        enc.setBuffer(acc, offset: 0, index: 1)
                        args(grid(flag: 0, plan.p_s), index: 2)
                    }
                }
            }

            // 2b) scatter + halation
            if p.halation_on != 0 && (p.scatter_amount > 0 || p.halation_amount > 0) {
                var halStrength = [Double](repeating: 0, count: 3), halSigmaUm = 0.0
                var scCore = [Double](repeating: 0, count: 3), scTail = scCore, scW = scCore
                sf_sim_halation_params(sim, &halStrength, &halSigmaUm)
                halSigmaUm = min(halSigmaUm, Double(SF_R_HALATION_FIRST_SIGMA_UM))
                sf_sim_scatter_params(sim, &scCore, &scTail, &scW)
                for c in 0..<3 {
                    scCore[c] = min(scCore[c], Double(SF_R_SCATTER_CORE_CLAMP_UM))
                    scTail[c] = min(scTail[c], Double(SF_R_SCATTER_TAIL_CLAMP_UM))
                }
                if p.scatter_amount > 0 {
                    let sscl = max(p.scatter_scale, 1e-3)
                    let amp = [0.1633, 0.6496, 0.1870], rat = [0.5360, 1.5236, 2.7684]
                    for g3 in 0..<3 {
                        let sigma = (0..<3).map { c in
                            max(Float(rat[g3] * (scTail[c] * Double(sscl) / Double(pixelUm))), 1e-6)
                        }
                        try scatterBlur(src: plane, acc: acc, blur: tmpa, tmp: gtmp4, sigma: sigma,
                                        weight: Float(amp[g3]), reset: g3 == 0)
                    }
                    let sigma = (0..<3).map { c in max(Float(scCore[c] * Double(sscl) / Double(pixelUm)), 1e-6) }
                    try scatterBlur(src: plane, acc: tmpa, blur: nil, tmp: gtmp4, sigma: sigma, weight: 1, reset: true)
                    let sAmount = min(max(p.scatter_amount, 0), 1)
                    try dispatch("spektrafilm_scatter_combine", w, h) {
                        enc.setBuffer(plane, offset: 0, index: 0)
                        enc.setBuffer(tmpa, offset: 0, index: 1)
                        enc.setBuffer(acc, offset: 0, index: 2)
                        enc.setBuffer(plane, offset: 0, index: 3)
                        args(grid(sAmount, Float(scW[0]), Float(scW[1]), Float(scW[2])), index: 4)
                    }
                }
                if p.halation_amount > 0 {
                    let hscl = max(p.halation_scale, 1e-3)
                    let dec: [Float] = [1.0 / 1.75, 0.5 / 1.75, 0.25 / 1.75]
                    for k in 1...3 {
                        let sk = max(Float((halSigmaUm * Double(hscl) / Double(pixelUm)) * sqrt(Double(k))), 1e-6)
                        let wk = dec[k - 1]
                        try blurTerm(src: plane, acc: acc, tmp: gtmp4, sigma: sk, wt: [wk, wk, wk], reset: k == 1)
                    }
                    let he = Double(p.halation_amount)
                    try dispatch("spektrafilm_halation_apply", w, h) {
                        enc.setBuffer(plane, offset: 0, index: 0)
                        enc.setBuffer(acc, offset: 0, index: 1)
                        args(grid(Float(halStrength[0] * he), Float(halStrength[1] * he), Float(halStrength[2] * he)), index: 2)
                    }
                }
            }

            // 3) log exposure, DIR couplers, development
            try dispatch("spektrafilm_lograw", w, h) {
                enc.setBuffer(plane, offset: 0, index: 0)
                args(grid(g.raw_scale), index: 1)
            }
            let useCorr = g.couplers_active != 0
            if useCorr {
                let a = SFDevelopCorrArgs(w: Int32(w), h: Int32(h), positive: g.film_positive,
                                          donor_lm: g.couplers_donor_lm, le0: g.le0,
                                          inv_le_step: g.inv_le_step, dmax0: g.film_dmax.0,
                                          dmax1: g.film_dmax.1, dmax2: g.film_dmax.2)
                try dispatch("spektrafilm_develop_corr", w, h) {
                    enc.setBuffer(plane, offset: 0, index: 0)
                    enc.setBuffer(acc, offset: 0, index: 1)
                    enc.setBuffer(t.curves, offset: 0, index: 2)
                    enc.setBuffer(t.mats, offset: 0, index: 3)
                    args(a, index: 4)
                }
                let csigma = g.coupler_diff_um / max(pixelUm, 1e-3)
                if g.coupler_tail_w > 0 {
                    let ea: [Float] = [Float(SF_EXPTAIL_A0), Float(SF_EXPTAIL_A1), Float(SF_EXPTAIL_A2)]
                    let er: [Float] = [Float(SF_EXPTAIL_R0), Float(SF_EXPTAIL_R1), Float(SF_EXPTAIL_R2)]
                    let tw = g.coupler_tail_w
                    let amp: [Float] = [1 - tw, tw * ea[0], tw * ea[1], tw * ea[2]]
                    let tailPx = g.coupler_tail_um / max(pixelUm, 1e-3)
                    let sig: [Float] = [csigma, er[0] * tailPx, er[1] * tailPx, er[2] * tailPx]
                    for g3 in 0..<4 {
                        let reset = g3 == 0
                        let wt = [amp[g3], amp[g3], amp[g3]]
                        if sig[g3] >= SF_WIDE_BLUR_MIN_SIGMA {
                            try blurWide(src: acc, dst: nil, sigma: sig[g3], acc: tmpa, wt: wt, reset: reset)
                        } else if sig[g3] >= SF_GAUSS_MIN_SIGMA {
                            try blurAccum(src: acc, acc: tmpa, blur: nil, tmp: gtmp4,
                                          sigma: [sig[g3], sig[g3], sig[g3]], wt: wt, reset: reset)
                        } else {
                            try dispatch("spektrafilm_diffusion_accum", w, h) {
                                enc.setBuffer(acc, offset: 0, index: 0)
                                enc.setBuffer(tmpa, offset: 0, index: 1)
                                args(grid(reset: reset ? 1 : 0, amp[g3], amp[g3], amp[g3]), index: 2)
                            }
                        }
                    }
                } else if csigma > 0.1 {
                    if csigma >= SF_WIDE_BLUR_MIN_SIGMA {
                        try blurWide(src: acc, dst: acc, sigma: csigma, acc: nil, wt: nil, reset: false)
                    } else if csigma >= SF_GAUSS_MIN_SIGMA {
                        try gaussBlur4Fast(acc, tmp: gtmp4, sigma: csigma)
                    }
                }
            }
            let corrBuf = g.coupler_tail_w > 0 ? tmpa : acc
            let plane2 = g.coupler_tail_w > 0 ? acc : tmpa
            do {
                let a = SFDevelopArgs(w: Int32(w), h: Int32(h), sw: Int32(w), sx: 0, sy: 0,
                                      use_corr: useCorr ? 1 : 0, recv_lm: g.couplers_recv_lm,
                                      le0: g.le0, inv_le_step: g.inv_le_step)
                try dispatch("spektrafilm_develop", w, h) {
                    enc.setBuffer(plane, offset: 0, index: 0)
                    enc.setBuffer(corrBuf, offset: 0, index: 1)
                    enc.setBuffer(plane2, offset: 0, index: 2)
                    enc.setBuffer(t.curvesCorr, offset: 0, index: 3)
                    enc.setBuffer(t.mats, offset: 0, index: 4)
                    args(a, index: 5)
                }
            }
            tmpa = plane
            acc = corrBuf
            plane = plane2 // from here on the film density lives in `plane2`, as in darktable

            // 4) grain
            if p.grain_on != 0 && p.grain_amount > 0 {
                let mono = g.film_bw
                let nsub = Int(g.grain_n_sublayers)
                let npartScale = (pixelUm * pixelUm) / (SF_GRAIN_REF_UM * SF_GRAIN_REF_UM)
                let ldmax = withUnsafeBytes(of: g.grain_layer_dmax) { Array($0.bindMemory(to: Float.self)) }
                let lnpart = withUnsafeBytes(of: g.grain_layer_npart) { Array($0.bindMemory(to: Float.self)) }
                func dyeSigma(_ c: Int, _ sl: Int) -> Float {
                    let npartC = lnpart[sl * 3 + c] * npartScale
                    let od = ldmax[sl * 3 + c] / max(npartC, 1e-6)
                    return SF_R_GRAIN_DYE_BLUR_UM * p.grain_dye_cloud * sqrt(max(od, 0)) * previewScale
                }
                for sl in 0..<nsub {
                    let reset = sl == 0
                    let a = SFGrainGenArgs(w: Int32(w), h: Int32(h), roi_x: 0, roi_y: 0, mono: mono,
                                           sl_idx: Int32(sl), nle: 256, max_sub: Int32(SF_GRAIN_MAX_SUBLAYERS),
                                           unif0: g.grain_uniformity.0, unif1: g.grain_uniformity.1,
                                           unif2: g.grain_uniformity.2, npart_scale: npartScale, salt: salt)
                    try dispatch("spektrafilm_grain_gen_raw_sl", w, h) {
                        enc.setBuffer(plane, offset: 0, index: 0)
                        enc.setBuffer(tmpa, offset: 0, index: 1)
                        enc.setBuffer(t.grainDmax, offset: 0, index: 2)
                        enc.setBuffer(t.grainNpart, offset: 0, index: 3)
                        enc.setBuffer(t.grainDmin, offset: 0, index: 4)
                        enc.setBuffer(t.grainTotal, offset: 0, index: 5)
                        enc.setBuffer(t.grainCurve, offset: 0, index: 6)
                        args(a, index: 7)
                    }
                    let dsig: [Float] = [dyeSigma(mono != 0 ? 1 : 0, sl), dyeSigma(1, sl), dyeSigma(mono != 0 ? 1 : 2, sl)]
                    var kw = [Float](repeating: 0, count: 4 * (2 * Int(SF_GAUSS_MAX_RADIUS) + 1))
                    let kr = dsig.withUnsafeBufferPointer { sf_dye_kernel4($0.baseAddress, &kw) }
                    if kr < 0 {
                        try dispatch("spektrafilm_grain_accumulate", w, h) {
                            enc.setBuffer(acc, offset: 0, index: 0)
                            enc.setBuffer(tmpa, offset: 0, index: 1)
                            args(grid(reset: reset ? 1 : 0), index: 2)
                        }
                        continue
                    }
                    let taps = Array(kw[0..<(4 * (2 * Int(kr) + 1))])
                    var ba = SFBlurArgs()
                    ba.w = Int32(w); ba.h = Int32(h); ba.radius = kr; ba.reset = reset ? 1 : 0
                    ba.wr = 1; ba.wg = 1; ba.wb = 1
                    try dispatch("spektrafilm_gauss_row_4c", w, h) {
                        enc.setBuffer(tmpa, offset: 0, index: 0)
                        enc.setBuffer(gtmp4, offset: 0, index: 1)
                        setFloats(taps, index: 2)
                        args(ba, index: 3)
                    }
                    try dispatch("spektrafilm_gauss_col_4c_accum", w, h) {
                        enc.setBuffer(gtmp4, offset: 0, index: 0)
                        enc.setBuffer(acc, offset: 0, index: 1)
                        setFloats(taps, index: 2)
                        args(ba, index: 3)
                    }
                }
                try dispatch("spektrafilm_grain_finalize", w, h) {
                    enc.setBuffer(acc, offset: 0, index: 0)
                    enc.setBuffer(plane, offset: 0, index: 1)
                    args(grid(flag: mono, g.grain_dmin.0, g.grain_dmin.1, g.grain_dmin.2, p.grain_amount), index: 2)
                }
                try dispatch("spektrafilm_grain_add", w, h) {
                    enc.setBuffer(plane, offset: 0, index: 0)
                    enc.setBuffer(acc, offset: 0, index: 1)
                    args(grid(), index: 2)
                }
                let gsigma = p.grain_blur_base * max(p.grain_blur, SF_R_GRAIN_BLUR_MIN) * previewScale
                if gsigma >= SF_GAUSS_MIN_SIGMA {
                    try gaussBlur4(src: plane, dst: plane, tmp: gtmp4, sigma: gsigma)
                }
                if p.grain_usm_sigma > 0 && p.grain_usm_amount > 0 {
                    let usig = p.grain_usm_sigma * previewScale
                    if usig >= SF_GAUSS_MIN_SIGMA {
                        try gaussBlur4(src: plane, dst: acc, tmp: gtmp4, sigma: usig)
                    } else {
                        try copy(plane, acc)
                    }
                    try dispatch("spektrafilm_grain_usm", w, h) {
                        enc.setBuffer(plane, offset: 0, index: 0)
                        enc.setBuffer(acc, offset: 0, index: 1)
                        args(grid(g.grain_dmin.0, g.grain_dmin.1, g.grain_dmin.2, p.grain_usm_amount), index: 2)
                    }
                }
            }

            // 5) print (folded into the scan kernel; R8Film has no print diffusion)
            let printInScan: Int32 = g.has_print != 0 ? 1 : 0

            // 6) glare veil, then scan
            let glareOn = p.scan_film == 0 && p.glare_percent > 0
            if glareOn {
                let gmean = p.glare_percent * 0.01
                let sigma2 = log(1 + SF_R_GLARE_ROUGHNESS * SF_R_GLARE_ROUGHNESS)
                let a = SFGlareArgs(w: Int32(w), h: Int32(h), roi_x: 0, roi_y: 0, mean: gmean,
                                    s: sqrt(sigma2), bias: -0.5 * sigma2, salt: salt)
                try dispatch("spektrafilm_glare_gen", w, h) {
                    enc.setBuffer(tmpa, offset: 0, index: 0)
                    args(a, index: 1)
                }
                try gaussBlur4(src: tmpa, dst: tmpa, tmp: gtmp4, sigma: SF_R_GLARE_BLUR_PX * previewScale)
            }
            do {
                let hasPrint = g.has_print != 0
                var a = SFScanArgs()
                a.w = Int32(w); a.h = Int32(h); a.print_on = printInScan; a.steps = g.steps
                a.plo0 = g.enl_lo.0; a.plo1 = g.enl_lo.1; a.plo2 = g.enl_lo.2
                a.pinv0 = g.enl_inv_range.0; a.pinv1 = g.enl_inv_range.1; a.pinv2 = g.enl_inv_range.2
                a.log10_print_exposure = g.log10_print_exposure
                a.le0 = g.le0; a.inv_le_step = g.inv_le_step
                a.lo0 = g.scan_lo.0; a.lo1 = g.scan_lo.1; a.lo2 = g.scan_lo.2
                a.inv0 = g.scan_inv_range.0; a.inv1 = g.scan_inv_range.1; a.inv2 = g.scan_inv_range.2
                a.cmax_nl = g.cmax_nl; a.cmax_nh = g.cmax_nh; a.compress_mode = g.out_compress
                a.out_luminance_boost = g.out_luminance_boost; a.out_scale = g.out_scale
                a.bw_on = g.scan_bw_on; a.bw_m = g.scan_bw_m; a.bw_q = g.scan_bw_q
                a.glare_on = glareOn ? 1 : 0
                a.glare_x = g.glare_xyz.0; a.glare_y = g.glare_xyz.1; a.glare_z = g.glare_xyz.2
                let pTabs: [MTLBuffer] = hasPrint
                    ? [t.enlLut!, t.enlSx!, t.enlSy!, t.enlSz!, t.enlCmin!, t.enlCmax!, t.printCurves!]
                    : [t.scanLut, t.scanSx, t.scanSy, t.scanSz, t.scanCmin, t.scanCmax, t.curves]
                let sTabs: [MTLBuffer] = [t.scanLut, t.scanSx, t.scanSy, t.scanSz, t.scanCmin, t.scanCmax]
                try dispatch("spektrafilm_scan", w, h) {
                    enc.setBuffer(plane, offset: 0, index: 0)
                    enc.setBuffer(acc, offset: 0, index: 1)
                    for (i, b) in pTabs.enumerated() { enc.setBuffer(b, offset: 0, index: 2 + i) }
                    for (i, b) in sTabs.enumerated() { enc.setBuffer(b, offset: 0, index: 9 + i) }
                    enc.setBuffer(t.mats, offset: 0, index: 15)
                    enc.setBuffer(t.cmax, offset: 0, index: 16)
                    enc.setBuffer(tmpa, offset: 0, index: 17)
                    args(a, index: 18)
                }
            }

            // 6b) scanner optics
            if p.scan_blur > 0, p.scan_blur * previewScale >= SF_GAUSS_MIN_SIGMA {
                try gaussBlur4(src: acc, dst: acc, tmp: gtmp4, sigma: p.scan_blur * previewScale)
            }
            if p.scan_usm_sigma > 0 && p.scan_usm_amount > 0 {
                if p.scan_usm_sigma * previewScale >= SF_GAUSS_MIN_SIGMA {
                    try gaussBlur4(src: acc, dst: plane, tmp: gtmp4, sigma: p.scan_usm_sigma * previewScale)
                } else {
                    try copy(acc, plane)
                }
                try dispatch("spektrafilm_scan_usm", w, h) {
                    enc.setBuffer(acc, offset: 0, index: 0)
                    enc.setBuffer(plane, offset: 0, index: 1)
                    args(grid(p.scan_usm_amount), index: 2)
                }
            }

            // output with the input alpha
            guard let out = device.makeBuffer(length: npix * 16, options: .storageModeShared) else {
                throw SpektraGPUError.allocation
            }
            try dispatch("spektrafilm_finish", w, h) {
                enc.setBuffer(acc, offset: 0, index: 0)
                enc.setBuffer(input, offset: 0, index: 1)
                enc.setBuffer(out, offset: 0, index: 2)
                args(grid(), index: 3)
            }
            return out
        }
    }
}
