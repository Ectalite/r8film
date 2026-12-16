import SwiftUI

/// An image fitted to its frame that can be pinched (up to 8×) and double-tapped to zoom,
/// and dragged around while zoomed. At 1× one-finger drags are left to the views around it
/// (e.g. swiping between photos).
struct ZoomableImage: View {
    let image: CGImage
    /// True while zoomed in, so the parent can turn off its own drag gestures.
    @Binding var isZoomed: Bool

    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    /// Values when the current pinch or drag began.
    @State private var startScale: CGFloat = 1
    @State private var startOffset: CGSize = .zero
    @State private var pinching = false

    private let maxScale: CGFloat = 8
    private let doubleTapScale: CGFloat = 3

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(pinch(in: size))
            .simultaneousGesture(pan(in: size), including: scale > 1 ? .all : .subviews)
            .onTapGesture(count: 2, coordinateSpace: .local) { location in
                withAnimation(.spring(duration: 0.3)) {
                    if scale > 1 {
                        scale = 1
                        offset = .zero
                    } else {
                        // keep the tapped point where it is
                        let point = CGSize(width: location.x - size.width / 2, height: location.y - size.height / 2)
                        scale = doubleTapScale
                        offset = clamped(CGSize(width: -point.width * (scale - 1), height: -point.height * (scale - 1)),
                                         scale: scale, in: size)
                    }
                }
                startScale = scale
                startOffset = offset
            }
        }
        .clipped()
        .onChange(of: scale > 1.001) { _, zoomed in isZoomed = zoomed }
        .accessibilityAction(named: "Zoom in") { withAnimation { scale = doubleTapScale; startScale = scale } }
        .accessibilityAction(named: "Zoom out") {
            withAnimation { scale = 1; offset = .zero }
            startScale = 1
            startOffset = .zero
        }
    }

    /// Pinch, zooming around the point between the fingers.
    private func pinch(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if !pinching {
                    pinching = true
                    startScale = scale
                    startOffset = offset
                }
                let newScale = min(max(startScale * value.magnification, 0.8), maxScale)
                let anchor = CGSize(width: value.startLocation.x - size.width / 2,
                                    height: value.startLocation.y - size.height / 2)
                // the content point under the fingers stays under them
                let ratio = newScale / startScale
                scale = newScale
                offset = CGSize(width: anchor.width - (anchor.width - startOffset.width) * ratio,
                                height: anchor.height - (anchor.height - startOffset.height) * ratio)
            }
            .onEnded { _ in
                pinching = false
                withAnimation(.spring(duration: 0.25)) {
                    if scale <= 1 {
                        scale = 1
                        offset = .zero
                    } else {
                        offset = clamped(offset, scale: scale, in: size)
                    }
                }
                startScale = scale
                startOffset = offset
            }
    }

    /// One-finger drag while zoomed.
    private func pan(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard !pinching else { return }
                offset = clamped(CGSize(width: startOffset.width + value.translation.width,
                                        height: startOffset.height + value.translation.height),
                                 scale: scale, in: size)
            }
            .onEnded { _ in startOffset = offset }
    }

    /// Keeps the zoomed image covering the frame (no empty space beyond its edges).
    private func clamped(_ offset: CGSize, scale: CGFloat, in size: CGSize) -> CGSize {
        let fitted = fittedSize(in: size)
        let maxX = max(0, (fitted.width * scale - size.width) / 2)
        let maxY = max(0, (fitted.height * scale - size.height) / 2)
        return CGSize(width: min(max(offset.width, -maxX), maxX), height: min(max(offset.height, -maxY), maxY))
    }

    private func fittedSize(in size: CGSize) -> CGSize {
        let aspect = CGFloat(image.width) / CGFloat(max(image.height, 1))
        return size.width / size.height > aspect
            ? CGSize(width: size.height * aspect, height: size.height)
            : CGSize(width: size.width, height: size.width / aspect)
    }
}
