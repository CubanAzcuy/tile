#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import ComposeFoundation
#else
import Foundation
#endif
import TileCore
import MetalComposeRuntime

/// Intercepts an `AsyncImageController` load, producing the load state
/// itself (e.g. a placeholder pipeline that never hits the network).
public protocol AsyncImagePreviewHandler: Sendable {
    func handle(imageLoader: any ImageLoader, request: ImageRequest) async -> AsyncImageLoadState
}

/// Optional preview handler provided by the composition, consulted by
/// `rememberAsyncImageController`.
public nonisolated(unsafe) let LocalAsyncImagePreviewHandler: CompositionLocal<(any AsyncImagePreviewHandler)?> = staticCompositionLocalOf {
    nil
}
