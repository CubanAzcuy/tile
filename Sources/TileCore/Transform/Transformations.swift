#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

// Built-in pure-Swift RGBA8 transformations. All of them are deterministic,
// `Sendable` value types working on premultiplied RGBA8 pixels, so they
// behave identically on every platform.

/// Scales the bitmap to the requested dimensions with bilinear resampling.
/// Pass `nil` for an axis to keep the source's aspect ratio.
public struct ResizeTransformation: Transformation, Sendable {
    public let width: Int?
    public let height: Int?
    public let scale: Scale

    public init(width: Int?, height: Int? = nil, scale: Scale = .fit) {
        self.width = width
        self.height = height
        self.scale = scale
    }

    public var cacheKey: String {
        "resize(w=\(width.map(String.init) ?? "auto"),h=\(height.map(String.init) ?? "auto"),scale=\(scale.rawValue))"
    }

    public func transform(_ image: BitmapImage, size: ImageSize) async throws -> BitmapImage {
        let target = ImageSize(
            width: width.map { Dimension.pixels($0) } ?? .undefined,
            height: height.map { Dimension.pixels($0) } ?? .undefined
        )
        // With both sides given `scale` says how the shape meets the box: the result is not stretched.
        let shaped = BitmapResampler.resolvedSize(for: target, sourceWidth: image.width, sourceHeight: image.height,
                                                  scale: scale, precision: .inexact) ?? target
        let (result, _) = BitmapResampler.resample(image, targetSize: shaped, scale: scale, precision: .exact)
        return result
    }
}

/// Center-crops to a square and applies an anti-aliased circular alpha mask.
public struct CircleCropTransformation: Transformation, Sendable {
    public init() {}

    public var cacheKey: String { "circleCrop" }

    public func transform(_ image: BitmapImage, size: ImageSize) async throws -> BitmapImage {
        guard image.format.bytesPerPixel == 4 else { return image }
        let side = min(image.width, image.height)
        let square = crop(
            image,
            x: (image.width - side) / 2,
            y: (image.height - side) / 2,
            width: side,
            height: side
        )

        let center = Double(side) / 2
        let radius = Double(side) / 2
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let bytesPerRow = square.bytesPerRow
        square.pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let source = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<side {
                let dy = Double(y) + 0.5 - center
                for x in 0..<side {
                    let dx = Double(x) + 0.5 - center
                    let distance = (dx * dx + dy * dy).squareRoot()
                    // Linear 1px anti-aliasing ramp across the circle edge.
                    let coverage = max(0.0, min(255.0, ((radius - distance) * 255).rounded()))
                    guard coverage > 0 else { continue }
                    let sourceIndex = y * bytesPerRow + x * 4
                    let destination = (y * side + x) * 4
                    if coverage >= 255 {
                        pixels[destination] = source[sourceIndex]
                        pixels[destination + 1] = source[sourceIndex + 1]
                        pixels[destination + 2] = source[sourceIndex + 2]
                        pixels[destination + 3] = source[sourceIndex + 3]
                    } else {
                        let mask = UInt8(coverage)
                        for channel in 0..<4 {
                            pixels[destination + channel] = BitmapFactory.multiply(source[sourceIndex + channel], mask)
                        }
                    }
                }
            }
        }
        return BitmapImage(
            width: side,
            height: side,
            format: square.format,
            colorSpace: square.colorSpace,
            density: square.density,
            hasAlpha: true,
            pixels: Data(pixels)
        )
    }
}

/// Applies an anti-aliased rounded-rectangle alpha mask with per-corner
/// radii (in pixels).
public struct RoundedCornersTransformation: Transformation, Sendable {
    public let topLeftRadius: CGFloat
    public let topRightRadius: CGFloat
    public let bottomRightRadius: CGFloat
    public let bottomLeftRadius: CGFloat

    public init(topLeft: CGFloat, topRight: CGFloat, bottomRight: CGFloat, bottomLeft: CGFloat) {
        self.topLeftRadius = max(0, topLeft)
        self.topRightRadius = max(0, topRight)
        self.bottomRightRadius = max(0, bottomRight)
        self.bottomLeftRadius = max(0, bottomLeft)
    }

    public init(radius: CGFloat) {
        self.init(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius)
    }

    public var cacheKey: String {
        "roundedCorners(tl=\(topLeftRadius),tr=\(topRightRadius),br=\(bottomRightRadius),bl=\(bottomLeftRadius))"
    }

    public func transform(_ image: BitmapImage, size: ImageSize) async throws -> BitmapImage {
        guard image.format.bytesPerPixel == 4, image.width > 1, image.height > 1 else { return image }
        let maxWidth = Double(image.width) / 2
        let maxHeight = Double(image.height) / 2
        let topLeft = min(topLeftRadius, min(maxWidth, maxHeight))
        let topRight = min(topRightRadius, min(maxWidth, maxHeight))
        let bottomRight = min(bottomRightRadius, min(maxWidth, maxHeight))
        let bottomLeft = min(bottomLeftRadius, min(maxWidth, maxHeight))

        let halfWidth = Double(image.width) / 2
        let halfHeight = Double(image.height) / 2
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let bytesPerRow = image.bytesPerRow
        image.pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let source = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let py = Double(y) + 0.5 - halfHeight
                for x in 0..<width {
                    let px = Double(x) + 0.5 - halfWidth
                    // Signed distance to the rounded rectangle (positive outside).
                    let radius: Double
                    switch (px < 0, py < 0) {
                    case (true, true): radius = topLeft
                    case (false, true): radius = topRight
                    case (false, false): radius = bottomRight
                    case (true, false): radius = bottomLeft
                    }
                    let qx = abs(px) - (halfWidth - radius)
                    let qy = abs(py) - (halfHeight - radius)
                    let outside = (max(qx, 0) * max(qx, 0) + max(qy, 0) * max(qy, 0)).squareRoot()
                    let distance = outside + min(max(qx, qy), 0) - radius
                    // Linear 1px anti-aliasing ramp across the boundary.
                    let coverage = max(0.0, min(255.0, (-distance * 255).rounded()))
                    guard coverage > 0 else { continue }
                    let sourceIndex = y * bytesPerRow + x * 4
                    let destination = (y * width + x) * 4
                    if coverage >= 255 {
                        pixels[destination] = source[sourceIndex]
                        pixels[destination + 1] = source[sourceIndex + 1]
                        pixels[destination + 2] = source[sourceIndex + 2]
                        pixels[destination + 3] = source[sourceIndex + 3]
                    } else {
                        let mask = UInt8(coverage)
                        for channel in 0..<4 {
                            pixels[destination + channel] = BitmapFactory.multiply(source[sourceIndex + channel], mask)
                        }
                    }
                }
            }
        }
        return BitmapImage(
            width: width,
            height: height,
            format: image.format,
            colorSpace: image.colorSpace,
            density: image.density,
            hasAlpha: true,
            pixels: Data(pixels)
        )
    }
}

/// Separable two-pass (horizontal + vertical) box blur. Runs in premultiplied
/// space, so alpha is blurred consistently with color.
public struct BoxBlurTransformation: Transformation, Sendable {
    public let radius: Int

    public init(radius: Int) {
        self.radius = max(0, radius)
    }

    public var cacheKey: String { "boxBlur(r=\(radius))" }

    public func transform(_ image: BitmapImage, size: ImageSize) async throws -> BitmapImage {
        guard radius > 0, image.format.bytesPerPixel == 4 else { return image }
        let width = image.width
        let height = image.height

        // Compact the (possibly padded) source into a contiguous buffer.
        var source = [UInt8](repeating: 0, count: width * height * 4)
        let bytesPerRow = image.bytesPerRow
        image.pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let bytes = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: image.pixels.count)
            for y in 0..<height {
                let rowStart = y * bytesPerRow
                let sourceStart = y * width * 4
                source.replaceSubrange(
                    sourceStart..<(sourceStart + width * 4),
                    with: bytes[rowStart..<(rowStart + width * 4)]
                )
            }
        }

        var horizontal = [UInt8](repeating: 0, count: width * height * 4)
        blurAxis(from: &source, to: &horizontal, width: width, height: height, horizontal: true)
        var output = [UInt8](repeating: 0, count: width * height * 4)
        blurAxis(from: &horizontal, to: &output, width: width, height: height, horizontal: false)

        return BitmapImage(
            width: width,
            height: height,
            format: image.format,
            colorSpace: image.colorSpace,
            density: image.density,
            hasAlpha: image.hasAlpha,
            pixels: Data(output)
        )
    }

    private func blurAxis(
        from input: inout [UInt8],
        to output: inout [UInt8],
        width: Int,
        height: Int,
        horizontal: Bool
    ) {
        let window = 2 * radius + 1
        let length = horizontal ? width : height
        let stride = horizontal ? 4 : width * 4
        let lineStride = horizontal ? width * 4 : 4

        for line in 0..<(horizontal ? height : width) {
            let lineStart = line * lineStride
            for channel in 0..<4 {
                var sum = 0
                for offset in -radius...radius {
                    let clamped = max(0, min(length - 1, offset))
                    sum += Int(input[lineStart + clamped * stride + channel])
                }
                output[lineStart + channel] = UInt8(max(0, min(255, sum / window)))
                for position in 1..<length {
                    let outgoing = max(0, min(length - 1, position - 1 - radius))
                    sum -= Int(input[lineStart + outgoing * stride + channel])
                    let incoming = max(0, min(length - 1, position + radius))
                    sum += Int(input[lineStart + incoming * stride + channel])
                    output[lineStart + position * stride + channel] = UInt8(max(0, min(255, sum / window)))
                }
            }
        }
    }
}

// MARK: - Shared helpers

/// Copies an axis-aligned sub-rectangle of `image` into a new bitmap.
func crop(_ image: BitmapImage, x: Int, y: Int, width: Int, height: Int) -> BitmapImage {
    guard image.format.bytesPerPixel == 4,
          width > 0, height > 0,
          x >= 0, y >= 0,
          x + width <= image.width, y + height <= image.height else {
        return image
    }
    var pixels = Data(count: width * height * 4)
    let bytesPerRow = image.bytesPerRow
    pixels.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
        image.pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            guard let sourceBase = source.baseAddress, let destinationBase = destination.baseAddress else { return }
            for row in 0..<height {
                memcpy(
                    destinationBase + row * width * 4,
                    sourceBase + (y + row) * bytesPerRow + x * 4,
                    width * 4
                )
            }
        }
    }
    return BitmapImage(
        width: width,
        height: height,
        format: image.format,
        colorSpace: image.colorSpace,
        density: image.density,
        hasAlpha: image.hasAlpha,
        pixels: pixels
    )
}
