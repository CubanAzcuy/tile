#if canImport(UIKit) || os(Android) || os(Linux)
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import SwiftMultiplatformRuntime
import SwiftMultiplatform
import TileCore

/// The scope handed to `SubcomposeAsyncImage`'s content slots (Coil 3's
/// `SubcomposeAsyncImageScope`).
public struct SubcomposeAsyncImageScope {
    public let painter: AsyncImagePainter
    public let state: AsyncImageLoadState
    public let contentDescription: String?
    public let alignment: Alignment
    public let contentScale: ContentScale
    public let alpha: CGFloat
    public let colorFilter: ColorFilter?
}

/// Coil 3's `SubcomposeAsyncImage` for SwiftMultiplatform: like `AsyncImage`, but the
/// loading/success/error content is composed during measure, so placeholder
/// layouts can be arbitrarily complex (or size the image from other content).
public func SubcomposeAsyncImage(
    request: ImageRequest,
    contentDescription: String?,
    imageLoader: (any ImageLoader)? = nil,
    modifier: Modifier = .empty,
    loading: ((SubcomposeAsyncImageScope) -> Void)? = nil,
    success: ((SubcomposeAsyncImageScope, SuccessResult) -> Void)? = nil,
    error: ((SubcomposeAsyncImageScope, ErrorResult) -> Void)? = nil,
    alignment: Alignment = .center,
    contentScale: ContentScale = .fit,
    alpha: CGFloat = 1,
    colorFilter: ColorFilter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) {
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
        placeholder: nil,
        error: nil,
        fallback: nil,
        filterQuality: filterQuality,
        crossfadeMillis: crossfadeMillis,
        onState: onState,
        file: file,
        line: line,
        column: column
    )
    // The state is read while measuring, so a state transition re-measures only this layout.
    SubcomposeLayout(m, file: file, line: line, column: column) { measureScope, constraints in
        // Read here: the size `m` just gave may have found the picture in memory.
        let state = painter.state.value
        let scope = SubcomposeAsyncImageScope(
            painter: painter,
            state: state,
            contentDescription: contentDescription,
            alignment: alignment,
            contentScale: contentScale,
            alpha: alpha,
            colorFilter: colorFilter
        )
        let measurables: [Measurable]
        switch state {
        case .empty, .loading:
            measurables = measureScope.subcompose(SubcomposeSlot.loading) {
                Box(contentAlignment: alignment, propagateMinConstraints: true) { loading?(scope) }
            }
        case .success(let result):
            measurables = measureScope.subcompose(SubcomposeSlot.success) {
                Box(contentAlignment: alignment, propagateMinConstraints: true) {
                    if let success { success(scope, result) } else { SubcomposeAsyncImageContent(scope: scope) }
                }
            }
        case .error(let result):
            measurables = measureScope.subcompose(SubcomposeSlot.error) {
                Box(contentAlignment: alignment, propagateMinConstraints: true) {
                    if let error { error(scope, result) } else { SubcomposeAsyncImageContent(scope: scope) }
                }
            }
        }
        let placeables = measurables.map { $0.measure(constraints) }
        let w = constraints.constrainWidth(placeables.map(\.width).max() ?? 0)
        let h = constraints.constrainHeight(placeables.map(\.height).max() ?? 0)
        return measureScope.layout(w, h) { _ in
            for placeable in placeables {
                placeable.placeRelative(x: 0, y: 0)
            }
        }
    }
}

private enum SubcomposeSlot: Hashable {
    case loading, success, error
}

/// Coil 3's `SubcomposeAsyncImageContent`: renders the scope's painter (or an
/// override) with the scope's defaults for any parameter not supplied.
public func SubcomposeAsyncImageContent(
    scope: SubcomposeAsyncImageScope,
    modifier: Modifier = .empty,
    painter: Painter? = nil,
    contentDescription: String? = nil,
    alignment: Alignment? = nil,
    contentScale: ContentScale? = nil,
    alpha: CGFloat? = nil,
    colorFilter: ColorFilter? = nil,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) {
    Image(
        painter: painter ?? scope.painter,
        contentDescription: contentDescription ?? scope.contentDescription,
        modifier: modifier,
        alignment: alignment ?? scope.alignment,
        contentScale: contentScale ?? scope.contentScale,
        alpha: alpha ?? scope.alpha,
        colorFilter: colorFilter ?? scope.colorFilter,
        file: file,
        line: line,
        column: column
    )
}
#endif
