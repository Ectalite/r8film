import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

/// A decoded image ready for interactive previews.
nonisolated struct PreviewBase: @unchecked Sendable {
    /// As developed by Core Image (8-bit sRGB): shown as the original, input of LUT looks.
    let display: CGImage
    /// Scene-linear half-float linear Rec.2020 (RAW files without Core Image's tone boost):
    /// input of the film stocks. Same as `display` for JPEG/HEIF sources.
    let linear: CGImage
    /// Long edge, in pixels, of the full-resolution image this preview stands for.
    let fullLongEdge: CGFloat
}

/// Develops RAW files / JPEGs / HEIFs and applies a film simulation: a physically simulated
/// film stock (spektrafilm, on the GPU) or a 3D LUT, plus optional grain and vignette.
actor FilmProcessor {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private var lutCache: [String: FilmLUT] = [:]

    // MARK: Preview

    /// Decodes an image file once into small bitmaps used for interactive previews.
    /// RAW files are developed at reduced resolution, so the preview matches the export.
    func previewBase(fileURL: URL, isRAW: Bool, maxSide: CGFloat = 1600) throws -> PreviewBase {
        let (image, fullLongEdge) = try decode(fileURL: fileURL, isRAW: isRAW, maxSide: maxSide, sceneLinear: false)
        let display = try bitmap(downscale(image, maxSide: maxSide))
        var linear = display
        if isRAW {
            let (raw, _) = try decode(fileURL: fileURL, isRAW: true, maxSide: maxSide, sceneLinear: true)
            linear = try linearBitmap(downscale(raw, maxSide: maxSide))
        }
        return PreviewBase(display: display, linear: linear, fullLongEdge: fullLongEdge)
    }

    /// The JPEG a RAW file carries, ready in a fraction of a second (developing the RAW takes
    /// seconds). Static and nonisolated so it never waits behind the actor's queue.
    nonisolated static func embeddedPreview(of fileURL: URL, maxSide: CGFloat = 1600) -> PreviewBase? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,   // never develop the RAW here
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? CGFloat ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? CGFloat ?? 0
        return PreviewBase(display: image, linear: image,
                           fullLongEdge: max(width, height, CGFloat(max(image.width, image.height))))
    }

    /// Same as above for in-memory JPEG/HEIF data (e.g. the camera's display-size JPEG).
    func previewBase(data: Data, maxSide: CGFloat = 1600) throws -> PreviewBase {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw AppError.renderFailed
        }
        let display = try bitmap(downscale(image, maxSide: maxSide))
        return PreviewBase(display: display, linear: display,
                           fullLongEdge: max(image.extent.width, image.extent.height))
    }

    /// Renders the look onto a preview base. Cheap enough to run on every slider release.
    func preview(base: PreviewBase, settings: FilmSettings) throws -> CGImage {
        let whole = CIImage(cgImage: settings.look?.stock != nil ? base.linear : base.display)
        let input = crop(whole, to: settings.crop)
        let output = try apply(settings, to: input, fullLongEdge: base.fullLongEdge,
                               cropFraction: Self.cropFraction(settings.crop, of: whole.extent))
        return try bitmap(output)
    }

    // MARK: Export

    /// Full-resolution export as HEIF or JPEG (`ExportOptions.format`), with the original's metadata. RAW files go through Core Image's RAW pipeline
    /// (scene-linear for film stocks).
    /// Size, quality and colour space come from the Settings tab (`ExportOptions`).
    func render(fileURL: URL, isRAW: Bool, settings: FilmSettings,
                export: ExportOptions = .current) throws -> (data: Data, format: ExportOptions.Format) {
        let isStock = settings.look?.stock != nil
        var (base, fullLongEdge) = try decode(fileURL: fileURL, isRAW: isRAW, maxSide: nil, sceneLinear: isStock)
        let cropFraction = Self.cropFraction(settings.crop, of: base.extent)
        base = crop(base, to: settings.crop)   // the export size applies to the cropped frame
        if let maxSide = export.size.maxLongEdge {
            // grain and halation keep their physical size: fullLongEdge still describes the whole frame
            base = downscale(base, maxSide: maxSide)
        }
        if isStock {
            // The GPU film pipeline keeps ~6 float copies of the frame: shrink it if memory is short.
            let pixels = base.extent.width * base.extent.height
            let limit = CGFloat(SpektraEngine.shared.maxRenderPixels())
            if pixels > limit {
                let side = max(base.extent.width, base.extent.height) * (limit / pixels).squareRoot()
                base = downscale(base, maxSide: side.rounded(.down))
            }
        }
        let output = try apply(settings, to: base, fullLongEdge: fullLongEdge, cropFraction: cropFraction)
        let options: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: export.quality
        ]
        let space = export.colorSpace.cgColorSpace
        if export.format == .heic,
           let data = context.heifRepresentation(of: output, format: .RGBA8, colorSpace: space, options: options) {
            return (Self.copyingMetadata(from: fileURL, into: data), .heic)
        }
        // JPEG chosen, or no HEVC encoder on this device
        guard let data = context.jpegRepresentation(of: output, colorSpace: space, options: options) else {
            throw AppError.renderFailed
        }
        return (Self.copyingMetadata(from: fileURL, into: data), .jpeg)
    }

    /// Writes the original's metadata (EXIF, TIFF, GPS, XMP: camera, lens, exposure, capture date,
    /// location) into the exported HEIF or JPEG without re-encoding it. The film pipeline builds new pixels,
    /// so Core Image keeps the source's metadata only for some looks.
    /// Orientation becomes "up" (the pixels are already turned) and the size matches the export.
    nonisolated static func copyingMetadata(from fileURL: URL, into image: Data) -> Data {
        guard let original = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(original, 0, nil),
              let mutable = CGImageMetadataCreateMutableCopy(metadata),
              let exported = CGImageSourceCreateWithData(image as CFData, nil),
              let type = CGImageSourceGetType(exported),
              let size = CGImageSourceCopyPropertiesAtIndex(exported, 0, nil) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int,
              let height = size[kCGImagePropertyPixelHeight] as? Int else { return image }

        func set(_ dictionary: CFString, _ key: CFString, _ value: Any) {
            CGImageMetadataSetValueMatchingImageProperty(mutable, dictionary, key, value as CFTypeRef)
        }
        set(kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation, 1)
        set(kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelXDimension, width)
        set(kCGImagePropertyExifDictionary, kCGImagePropertyExifPixelYDimension, height)
        // The export carries its own colour profile.
        CGImageMetadataRemoveTagWithPath(mutable, nil, "exif:ColorSpace" as CFString)

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else {
            return image
        }
        let options: [CFString: Any] = [kCGImageDestinationMetadata: mutable,
                                        kCGImageDestinationMergeMetadata: true]
        guard CGImageDestinationCopyImageSource(destination, exported, options as CFDictionary, nil) else {
            return image
        }
        return output as Data
    }

    // MARK: Pipeline

    /// Returns the developed image and the long edge of the full-resolution frame.
    /// `sceneLinear` turns off Core Image's RAW tone boost, leaving the tone curve to the film.
    private func decode(fileURL: URL, isRAW: Bool, maxSide: CGFloat?, sceneLinear: Bool) throws -> (CIImage, CGFloat) {
        if isRAW {
            guard let raw = CIRAWFilter(imageURL: fileURL) else { throw AppError.unsupportedRAW }
            let size = raw.nativeSize
            let longSide = max(size.width, size.height)
            if let maxSide, longSide > maxSide { raw.scaleFactor = Float(maxSide / longSide) }
            if sceneLinear {
                // No tone boost (the film makes the curve), and keep the highlights above
                // diffuse white (~1.4 stops on an R8) instead of clipping them at 1.
                raw.boostAmount = 0
                raw.extendedDynamicRangeAmount = 1
            }
            guard let output = raw.outputImage else { throw AppError.unsupportedRAW }
            return (output, max(longSide, max(output.extent.width, output.extent.height)))
        }
        guard let image = CIImage(contentsOf: fileURL, options: [.applyOrientationProperty: true]) else {
            throw AppError.renderFailed
        }
        return (image, max(image.extent.width, image.extent.height))
    }

    private func apply(_ settings: FilmSettings, to input: CIImage, fullLongEdge: CGFloat,
                       cropFraction: CGFloat = 1) throws -> CIImage {
        var image = input
        switch settings.look {
        case .stock(let stock):
            let film = try SpektraEngine.shared.render(input, stock: stock, params: settings.spektraParams,
                                                       fullLongEdge: fullLongEdge, cropFraction: cropFraction,
                                                       context: context)
            image = blend(from: input, to: film, intensity: settings.intensity)
        case .some(let look):
            image = applyLUT(try lut(for: look), to: image, intensity: settings.intensity)
            if settings.grain > 0.001 { image = grain(image, amount: settings.grain) }
        case nil:
            if settings.grain > 0.001 { image = grain(image, amount: settings.grain) }
        }
        if settings.vignette > 0.001 { image = vignette(image, amount: settings.vignette) }
        return image.cropped(to: input.extent)
    }

    private func blend(from image: CIImage, to graded: CIImage, intensity: Float) -> CIImage {
        guard intensity < 0.999 else { return graded }
        let mix = CIFilter.dissolveTransition()
        mix.inputImage = image
        mix.targetImage = graded
        mix.time = intensity
        return mix.outputImage ?? graded
    }

    private func lut(for look: FilmLook) throws -> FilmLUT {
        if let hit = lutCache[look.id] { return hit }
        let parsed: FilmLUT
        switch look {
        case .preset(let preset): parsed = preset.makeLUT()
        case .lut(let entry): parsed = try CubeParser.parse(url: entry.url)
        case .stock: throw AppError.renderFailed
        }
        if lutCache.count >= 12 { lutCache.removeAll() }
        lutCache[look.id] = parsed
        return parsed
    }

    /// The cube is interpreted in gamma-encoded sRGB (what film-sim LUT packs are built for);
    /// Core Image converts from its linear working space and back.
    private func applyLUT(_ lut: FilmLUT, to image: CIImage, intensity: Float) -> CIImage {
        let cube = CIFilter.colorCubeWithColorSpace()
        cube.inputImage = image
        cube.cubeDimension = Float(lut.dimension)
        cube.cubeData = lut.data
        cube.colorSpace = srgb
        guard let graded = cube.outputImage else { return image }
        return blend(from: image, to: graded, intensity: intensity)
    }

    private func vignette(_ image: CIImage, amount: Float) -> CIImage {
        let extent = image.extent
        let filter = CIFilter.vignetteEffect()
        filter.inputImage = image
        filter.center = CGPoint(x: extent.midX, y: extent.midY)
        filter.radius = Float(hypot(extent.width, extent.height) / 2 * 0.75)
        filter.intensity = amount
        filter.falloff = 0.6
        return filter.outputImage ?? image
    }

    /// Monochrome, zero-mean noise added in gamma space so it reads evenly from shadows to highlights.
    /// The grain size scales with the image so preview and export look alike.
    private func grain(_ image: CIImage, amount: Float) -> CIImage {
        let extent = image.extent
        guard let random = CIFilter.randomGenerator().outputImage else { return image }
        let size = max(1, max(extent.width, extent.height) / 1600) * 1.2
        let noise = random
            .transformed(by: CGAffineTransform(scaleX: size, y: size))
            .cropped(to: extent)

        let strength = CGFloat(amount) * 0.22
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = noise
        matrix.rVector = CIVector(x: strength, y: 0, z: 0, w: 0)
        matrix.gVector = CIVector(x: strength, y: 0, z: 0, w: 0)
        matrix.bVector = CIVector(x: strength, y: 0, z: 0, w: 0)
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        matrix.biasVector = CIVector(x: -strength / 2, y: -strength / 2, z: -strength / 2, w: 0)
        guard let grain = matrix.outputImage else { return image }

        let add = CIFilter.additionCompositing()
        add.inputImage = grain
        add.backgroundImage = image.applyingFilter("CILinearToSRGBToneCurve")
        guard let mixed = add.outputImage else { return image }
        return mixed.applyingFilter("CISRGBToneCurveToLinear")
    }

    /// Long edge of the crop as a fraction of the whole frame's long edge.
    private static func cropFraction(_ crop: CropRect?, of extent: CGRect) -> CGFloat {
        guard let crop, !crop.isFull, extent.width > 0, extent.height > 0 else { return 1 }
        return max(crop.width * extent.width, crop.height * extent.height) / max(extent.width, extent.height)
    }

    /// Keeps the part of the image inside `crop`, moved back to the origin. Grain and halation still
    /// use the full frame's size (`fullLongEdge`), so they look the same on film whatever the crop.
    private func crop(_ image: CIImage, to crop: CropRect?) -> CIImage {
        guard let crop, !crop.isFull else { return image }
        let extent = image.extent
        // Core Image's origin is bottom-left
        var rect = crop.pixels(width: extent.width, height: extent.height)
        rect.origin.y = extent.height - rect.maxY
        rect = rect.offsetBy(dx: extent.minX, dy: extent.minY)
        return image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    private func downscale(_ image: CIImage, maxSide: CGFloat) -> CIImage {
        let scale = maxSide / max(image.extent.width, image.extent.height)
        guard scale < 1 else { return image }
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image
        filter.scale = Float(scale)
        filter.aspectRatio = 1
        return filter.outputImage ?? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    /// Half-float linear Rec.2020: keeps the scene-linear highlights above 1.
    private func linearBitmap(_ image: CIImage) throws -> CGImage {
        let extent = image.extent.integral
        guard let cg = context.createCGImage(image, from: extent, format: .RGBAh,
                                             colorSpace: SpektraEngine.colorSpace) else {
            throw AppError.renderFailed
        }
        return cg
    }

    private func bitmap(_ image: CIImage) throws -> CGImage {
        let extent = image.extent.integral
        guard let cg = context.createCGImage(image, from: extent, format: .RGBA8, colorSpace: srgb) else {
            throw AppError.renderFailed
        }
        return cg
    }
}
