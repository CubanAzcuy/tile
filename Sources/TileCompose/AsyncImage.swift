#if canImport(UIKit) || os(Android)
import Foundation
import MetalComposeRuntime
import MetalCompose
import TileCore
import TileComposeCore

/// Coil 3's `AsyncImage` for MetalCompose: loads `request` through the local or
/// singleton `ImageLoader` and paints the result. Placeholder/error/fallback
/// painters and the crossfade are handled inside the painter's draw phase, so
/// load progress never recomposes the caller.
///
/// When the request has no explicit size (the default `FixedSizeResolver(.original)`)
/// and `contentScale != .none`, a remembered `ConstraintsSizeResolver` is wired
/// through `modifier.onSizeChanged`, so the image decodes at the laid-out size.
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
    var m = modifier
    var effectiveRequest = request
    if contentScale != .none, let fixed = request.sizeResolver as? FixedSizeResolver,
       fixed == FixedSizeResolver(size: .original) {
        // No explicit size: decode at the laid-out size by feeding a remembered
        // `ConstraintsSizeResolver` from layout measurement.
        let resolver = remember(file: file, line: line, column: column) { ConstraintsSizeResolver() }
        effectiveRequest = request.size(resolver)
        m = m.onSizeChanged(file: file, line: line, column: column) { size in
            resolver.setConstraints(
                width: Int(size.width.rounded()),
                height: Int(size.height.rounded())
            )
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

#endif
