import SwiftUI

/// Full-screen crop: drag the corners to resize, drag inside to move, pick an aspect ratio.
/// Works on fractions of the image, so the same crop applies to the preview and the full-size export.
struct CropEditor: View {
    let image: CGImage
    /// Called with the new crop (nil = whole image) when the user taps Done.
    let done: (CropRect?) -> Void

    @Environment(\.dismiss) private var dismiss
    /// Crop in fractions of the image, origin top-left.
    @State private var rect: CGRect
    @State private var aspect: Aspect = .free
    @State private var portrait: Bool
    /// The crop when the current drag began.
    @State private var dragStart: CGRect?

    private let minSize: CGFloat = 0.08

    init(image: CGImage, crop: CropRect?, done: @escaping (CropRect?) -> Void) {
        self.image = image
        self.done = done
        _rect = State(initialValue: crop?.cgRect ?? CGRect(x: 0, y: 0, width: 1, height: 1))
        _portrait = State(initialValue: image.height > image.width)
    }

    enum Aspect: String, CaseIterable, Identifiable {
        case free, original, square, fourFive, twoThree, nineSixteen
        var id: String { rawValue }

        /// Long side : short side.
        var sides: (CGFloat, CGFloat)? {
            switch self {
            case .free, .original: nil
            case .square: (1, 1)
            case .fourFive: (5, 4)
            case .twoThree: (3, 2)
            case .nineSixteen: (16, 9)
            }
        }

        func label(portrait: Bool) -> String {
            switch self {
            case .free: return "Free"
            case .original: return "Original"
            case .square: return "Square"
            default:
                let (long, short) = sides!
                return portrait ? "\(Int(short)):\(Int(long))" : "\(Int(long)):\(Int(short))"
            }
        }
    }

    private var imageSize: CGSize { CGSize(width: image.width, height: image.height) }

    /// Width : height of the crop in pixels, or nil when free.
    private var pixelRatio: CGFloat? {
        switch aspect {
        case .free: return nil
        case .original: return imageSize.width / imageSize.height
        default:
            let (long, short) = aspect.sides!
            return portrait ? short / long : long / short
        }
    }

    /// The same ratio in fractions of the image (width fraction : height fraction).
    private var fractionRatio: CGFloat? {
        pixelRatio.map { $0 * imageSize.height / imageSize.width }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                GeometryReader { geometry in
                    let frame = fitted(in: geometry.size)
                    canvas(frame)
                }
                .padding(20)

                aspectBar
            }
            .padding(.bottom)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Crop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Button("Reset") {
                        aspect = .free
                        withAnimation(.snappy) { rect = CGRect(x: 0, y: 0, width: 1, height: 1) }
                    }
                    .disabled(CropRect(rect).isFull && aspect == .free)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        let crop = CropRect(rect)
                        done(crop.isFull ? nil : crop)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: Canvas

    private func canvas(_ frame: CGRect) -> some View {
        let crop = CGRect(x: frame.minX + rect.minX * frame.width, y: frame.minY + rect.minY * frame.height,
                          width: rect.width * frame.width, height: rect.height * frame.height)
        return ZStack(alignment: .topLeading) {
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)

            // darken what is cut away
            Path { path in
                path.addRect(frame)
                path.addRect(crop)
            }
            .fill(.black.opacity(0.6), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)

            ThirdsGrid()
                .stroke(.white.opacity(0.45), lineWidth: 0.5)
                .frame(width: crop.width, height: crop.height)
                .offset(x: crop.minX, y: crop.minY)
                .allowsHitTesting(false)
            Rectangle()
                .strokeBorder(.white, lineWidth: 1.5)
                .frame(width: crop.width, height: crop.height)
                .contentShape(Rectangle())   // before the offset, so the touch area moves with it
                .offset(x: crop.minX, y: crop.minY)
                .gesture(move(in: frame))
                .accessibilityLabel("Crop area")
                .accessibilityHint("Drag to move")

            ForEach(Corner.allCases) { corner in
                CornerHandle(corner: corner)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .offset(x: (corner.right ? crop.maxX : crop.minX) - 22,
                            y: (corner.bottom ? crop.maxY : crop.minY) - 22)
                    .gesture(resize(corner, in: frame))
                    .accessibilityLabel("\(corner.name) corner")
            }
        }
    }

    private var aspectBar: some View {
        HStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Aspect.allCases) { option in
                        Button(option.label(portrait: portrait)) { choose(option) }
                            .font(.footnote.weight(aspect == option ? .semibold : .regular))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(aspect == option ? Color.white.opacity(0.25) : .clear, in: Capsule())
                            .foregroundStyle(.white)
                            .accessibilityAddTraits(aspect == option ? .isSelected : [])
                    }
                }
                .padding(.horizontal)
            }
            Button {
                portrait.toggle()
                if aspect.sides != nil && aspect != .square { choose(aspect) }
            } label: {
                Image(systemName: portrait ? "rectangle.portrait" : "rectangle")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .disabled(aspect == .free || aspect == .original || aspect == .square)
            .accessibilityLabel(portrait ? "Portrait, switch to landscape" : "Landscape, switch to portrait")
            .padding(.trailing)
        }
    }

    // MARK: Geometry

    /// Where the whole image is drawn: fitted and centred.
    private func fitted(in size: CGSize) -> CGRect {
        let scale = min(size.width / imageSize.width, size.height / imageSize.height)
        let w = imageSize.width * scale, h = imageSize.height * scale
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    /// Picks a ratio: the largest crop of that ratio, centred on the current crop.
    private func choose(_ option: Aspect) {
        aspect = option
        guard let ratio = fractionRatio else { return }
        var w: CGFloat = 1, h = 1 / ratio
        if h > 1 { h = 1; w = ratio }
        let x = min(max(rect.midX - w / 2, 0), 1 - w)
        let y = min(max(rect.midY - h / 2, 0), 1 - h)
        withAnimation(.snappy) { rect = CGRect(x: x, y: y, width: w, height: h) }
    }

    private func move(in frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let start = dragStart ?? rect
                dragStart = start
                let x = min(max(start.minX + value.translation.width / frame.width, 0), 1 - start.width)
                let y = min(max(start.minY + value.translation.height / frame.height, 0), 1 - start.height)
                rect.origin = CGPoint(x: x, y: y)
            }
            .onEnded { _ in dragStart = nil }
    }

    /// Drags one corner; the opposite corner stays put.
    private func resize(_ corner: Corner, in frame: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let start = dragStart ?? rect
                dragStart = start
                let anchor = CGPoint(x: corner.right ? start.minX : start.maxX,
                                     y: corner.bottom ? start.minY : start.maxY)
                let point = CGPoint(x: (corner.right ? start.maxX : start.minX) + value.translation.width / frame.width,
                                    y: (corner.bottom ? start.maxY : start.minY) + value.translation.height / frame.height)
                // room between the fixed corner and the image edge
                let roomX = corner.right ? 1 - anchor.x : anchor.x
                let roomY = corner.bottom ? 1 - anchor.y : anchor.y
                var w = min(max((corner.right ? point.x - anchor.x : anchor.x - point.x), minSize), roomX)
                var h = min(max((corner.bottom ? point.y - anchor.y : anchor.y - point.y), minSize), roomY)
                if let ratio = fractionRatio {
                    // follow whichever side the finger moved further, then fit in the room left
                    if w / ratio >= h { h = w / ratio } else { w = h * ratio }
                    if h > roomY { h = roomY; w = h * ratio }
                    if w > roomX { w = roomX; h = w / ratio }
                }
                rect = CGRect(x: corner.right ? anchor.x : anchor.x - w,
                              y: corner.bottom ? anchor.y : anchor.y - h,
                              width: w, height: h)
            }
            .onEnded { _ in dragStart = nil }
    }
}

private enum Corner: CaseIterable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight
    var id: Self { self }
    var right: Bool { self == .topRight || self == .bottomRight }
    var bottom: Bool { self == .bottomLeft || self == .bottomRight }
    var name: String {
        switch self {
        case .topLeft: "Top left"
        case .topRight: "Top right"
        case .bottomLeft: "Bottom left"
        case .bottomRight: "Bottom right"
        }
    }
}

/// An L-shaped white bracket drawn at a corner of the crop.
private struct CornerHandle: View {
    let corner: Corner

    var body: some View {
        Canvas { context, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let length: CGFloat = 18
            let dx: CGFloat = corner.right ? -1 : 1
            let dy: CGFloat = corner.bottom ? -1 : 1
            var path = Path()
            path.move(to: CGPoint(x: c.x + dx * length, y: c.y))
            path.addLine(to: c)
            path.addLine(to: CGPoint(x: c.x, y: c.y + dy * length))
            context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .square))
        }
    }
}

/// Rule-of-thirds lines.
private struct ThirdsGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3
            let y = rect.minY + rect.height * CGFloat(i) / 3
            path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
            path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}
