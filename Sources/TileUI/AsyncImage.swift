#if canImport(UIKit) || os(Android) || os(Linux)
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import SwiftMultiplatformRuntime
import SwiftMultiplatform
import TileCore

/// Coil 3's `AsyncImage` for SwiftMultiplatform: loads `request` through the local or
/// singleton `ImageLoader` and paints the result. Placeholder/error/fallback
/// painters and the crossfade are handled inside the painter's draw phase, so
/// load progress never recomposes the caller.
///
/// When the request has no explicit size (the default `FixedSizeResolver(.original)`)
/// and `contentScale != .none`, a remembered `ConstraintsSizeResolver` is wired
/// through the layout, so the image decodes at the pixels it is shown with.
public func AsyncImage(
    request: ImageRequest,
    contentDescription: String?,
    imageLoader: (any ImageLoader)? = nil,
    modifier: Modifier = .empty,
    placeholder: Painter? = nil,
    error: Painter? = nil,
    fallback: Painter? = nil,
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    alignment: Alignment = .center,
    contentScale: ContentScale = .fit,
    alpha: CGFloat = 1,
    colorFilter: ColorFilter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) {
    // Skipped while nothing it was given changes (Coil's `AsyncImage` is skippable): a parent recomposes on every step of a
    // focus or scroll change. A callback can't be compared, so with one it runs every time.
    Restartable(AsyncImageInputs(request: request), contentDescription as Any, imageLoader as Any, modifier, placeholder as Any,
                error as Any, fallback as Any, onState as Any, alignment, contentScale, alpha, colorFilter as Any, filterQuality,
                crossfadeMillis, file: file, line: line, column: column) {
    var m = modifier
    var effectiveRequest = request
    if contentScale != .none, !request.scaleIsSet { effectiveRequest.scale = contentScale.requestScale }
    if contentScale != .none, let fixed = request.sizeResolver as? FixedSizeResolver,
       fixed == FixedSizeResolver(size: .original) {
        // No explicit size: decode at the laid-out size by feeding a remembered
        // `ConstraintsSizeResolver` from layout measurement.
        let resolver = remember(file: file, line: line, column: column) { ConstraintsSizeResolver() }
        effectiveRequest = effectiveRequest.size(resolver)
        let density = LocalDensity.current.density
        m = m.layout(file: file, line: line, column: column) { measurable, constraints in
            resolver.setConstraints(constraints, density: density)
            let p = measurable.measure(constraints)
            return SwiftMultiplatform.layout(p.width, p.height) { _ in p.place(x: 0, y: 0) }
        }
    }
    let painter = rememberAsyncImagePainter(
        request: effectiveRequest,
        imageLoader: imageLoader,
        placeholder: placeholder,
        error: error,
        fallback: fallback,
        filterQuality: filterQuality,
        crossfadeMillis: crossfadeMillis,
        onState: onState,
        file: file,
        line: line,
        column: column
    )
    Image(
        painter: painter,
        contentDescription: contentDescription,
        modifier: m,
        alignment: alignment,
        contentScale: contentScale,
        alpha: alpha,
        colorFilter: colorFilter,
        file: file,
        line: line,
        column: column
    )
    }
}

/// A request as `AsyncImage` compares it: as its painter does when it asks whether to load again.
private struct AsyncImageInputs: Equatable {
    let request: ImageRequest
    static func == (a: Self, b: Self) -> Bool {
        DefaultModelEqualityDelegate().equals(a.request, b.request) && a.request.scaleIsSet == b.request.scaleIsSet
    }
}

/// URL convenience overload.
public func AsyncImage(
    url: URL,
    contentDescription: String?,
    imageLoader: (any ImageLoader)? = nil,
    modifier: Modifier = .empty,
    placeholder: Painter? = nil,
    error: Painter? = nil,
    fallback: Painter? = nil,
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    alignment: Alignment = .center,
    contentScale: ContentScale = .fit,
    alpha: CGFloat = 1,
    colorFilter: ColorFilter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) {
    AsyncImage(
        request: ImageRequest(url: url),
        contentDescription: contentDescription,
        imageLoader: imageLoader,
        modifier: modifier,
        placeholder: placeholder,
        error: error,
        fallback: fallback,
        onState: onState,
        alignment: alignment,
        contentScale: contentScale,
        alpha: alpha,
        colorFilter: colorFilter,
        filterQuality: filterQuality,
        crossfadeMillis: crossfadeMillis,
        file: file,
        line: line,
        column: column
    )
}

/// URL-string convenience overload.
public func AsyncImage(
    urlString: String,
    contentDescription: String?,
    imageLoader: (any ImageLoader)? = nil,
    modifier: Modifier = .empty,
    placeholder: Painter? = nil,
    error: Painter? = nil,
    fallback: Painter? = nil,
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    alignment: Alignment = .center,
    contentScale: ContentScale = .fit,
    alpha: CGFloat = 1,
    colorFilter: ColorFilter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) {
    AsyncImage(
        request: ImageRequest(urlString: urlString),
        contentDescription: contentDescription,
        imageLoader: imageLoader,
        modifier: modifier,
        placeholder: placeholder,
        error: error,
        fallback: fallback,
        onState: onState,
        alignment: alignment,
        contentScale: contentScale,
        alpha: alpha,
        colorFilter: colorFilter,
        filterQuality: filterQuality,
        crossfadeMillis: crossfadeMillis,
        file: file,
        line: line,
        column: column
    )
}


extension ConstraintsSizeResolver {
    /// Coil's `ConstraintsSizeResolver.measure`: the room there is, in pixels. A side without a limit follows the picture.
    func setConstraints(_ c: Constraints, density: CGFloat) {
        func pixels(_ limit: CGFloat) -> Int? { limit.isFinite && limit < 100_000 ? Int((limit * density).rounded()) : nil }
        let w = pixels(c.maxWidth), h = pixels(c.maxHeight)
        if w == 0 || h == 0 { return }      // nothing to see yet
        setConstraints(width: w, height: h)
    }
}

extension ContentScale {
    /// Coil's `ContentScale.toScale()`: only what stays inside its box may be decoded to fit inside it.
    var requestScale: TileCore.Scale { self == .fit || self == .inside ? .fit : .fill }
}
#endif
