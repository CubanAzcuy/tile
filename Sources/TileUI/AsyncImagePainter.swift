#if canImport(UIKit) || os(Android) || os(Linux)
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import SwiftMultiplatformRuntime
import SwiftMultiplatform
import TileCore

/// Coil 3's `AsyncImagePainter`: a `Painter` whose draw output is driven by an
/// `AsyncImageController`. The active painter lives in `currentPainter` and is
/// read inside `onDraw`, so load-state transitions invalidate only the draw
/// phase — the caller's composition is never restarted for an image load.
public final class AsyncImagePainter: Painter, RememberObserver, @unchecked Sendable {
    public let controller: AsyncImageController
    public let currentPainter: MutableState<Painter?>
    /// The observed load state (same `MutableState` as the controller's).
    public var state: MutableState<AsyncImageLoadState> { controller.state }

    private var placeholder: Painter?
    private var errorPainter: Painter?
    private var fallback: Painter?
    private var filterQuality: FilterQuality
    private var crossfadeMillis: Int
    private var crossfadeTask: Task<Void, Never>?
    private var conversion: Task<Void, Never>?
    private var animation: AnimatedImagePainter?
    private var drawAlpha: CGFloat = 1
    private var drawFilter: ColorFilter?
    /// The controller's revision that is on screen. Used on the main thread.
    private var shownRevision = -1

    public init(
        placeholder: Painter? = nil,
        error: Painter? = nil,
        fallback: Painter? = nil,
        filterQuality: FilterQuality = .low,
        crossfadeMillis: Int = 0
    ) {
        self.controller = AsyncImageController()
        self.currentPainter = mutableStateOf(Painter?.none)
        self.placeholder = placeholder
        self.errorPainter = error
        self.fallback = fallback
        self.filterQuality = filterQuality
        self.crossfadeMillis = crossfadeMillis
        super.init()
    }

    /// The scope of the composition that remembers this painter: what it starts there gets that composition's frames.
    private var scope: TaskScope?

    /// The arguments of this pass. They count from the next state on, as in Coil.
    fileprivate func set(placeholder: Painter?, error: Painter?, fallback: Painter?, filterQuality: FilterQuality, crossfadeMillis: Int, scope: TaskScope) {
        self.placeholder = placeholder
        errorPainter = error
        self.fallback = fallback
        self.filterQuality = filterQuality
        self.crossfadeMillis = crossfadeMillis
        self.scope = scope
    }

    /// Binds the painter to `request` (idempotent per composition pass) and
    /// installs the state observer that converts results into painters.
    public func bind(
        request: ImageRequest,
        imageLoader: (any ImageLoader)? = nil,
        equalityDelegate: (any AsyncImageModelEqualityDelegate)? = nil,
        previewHandler: (any AsyncImagePreviewHandler)? = nil,
        onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil
    ) {
        controller.onState = { [weak self] newState in
            onState?(newState)
            self?.showState()
        }
        controller.update(
            request: request,
            imageLoader: imageLoader,
            equalityDelegate: equalityDelegate,
            previewHandler: previewHandler
        )
        // A first composition shows the placeholder, or a picture found in memory, in its first frame.
        showState()
    }

    /// Converts the controller's state into a drawable painter. Synchronous when
    /// already on the main thread (frame-0 cache hits), otherwise hops there.
    private func showState() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { apply() }
        } else {
            Task { @MainActor in apply() }
        }
    }

    /// Each state is shown once: composing again must not convert the picture, fade it or start its animation again.
    @MainActor
    private func apply() {
        guard shownRevision != controller.revision else { return }
        shownRevision = controller.revision
        let newState = controller.state.untrackedValue
        cancelResult()          // a result of the request before this one must not appear any more
        switch newState {
        case .empty:
            cancelCrossfade()
            currentPainter.value = placeholder ?? fallback
        case .loading:
            cancelCrossfade()
            currentPainter.value = placeholder
        case .error:
            cancelCrossfade()
            currentPainter.value = errorPainter ?? fallback
        case .success(let result):
            // Cache hits convert synchronously so frame-0 rendering has no async gap; fetched images convert and upload
            // off the main thread.
            if result.dataSource == .memoryCache {
                let bitmap = result.image.keptSwiftMultiplatformBitmap()
                #if os(Android)
                // Kept in memory, but Android may have dropped it from the graphics memory: sending it back while a frame is drawn is late.
                if let bitmap { Task.detached(priority: .userInitiated) { await bitmap.prepareToDraw() } }
                #endif
                show(result.image, bitmap, fade: false)
            } else {
                conversion = Task { @MainActor [weak self] in
                    let bitmap = await result.image.prepareKeptSwiftMultiplatformBitmap()
                    if !Task.isCancelled { self?.show(result.image, bitmap, fade: true) }
                }
            }
        }
    }

    @MainActor
    private func show(_ image: any TileImage, _ bitmap: ImageBitmap?, fade: Bool) {
        guard let bitmap else { currentPainter.value = fallback; return }
        let target: Painter
        if let animated = image as? AnimatedTileImage, animated.frames.count > 1 {
            let player = AnimatedImagePainter(animated, first: bitmap, filterQuality: filterQuality)
            animation = player
            player.play(in: scope)
            target = player
        } else {
            target = BitmapPainter(bitmap, filterQuality: filterQuality)
        }
        if fade, crossfadeMillis > 0, !(currentPainter.untrackedValue is CrossfadePainter) {
            startCrossfade(from: currentPainter.untrackedValue, to: target)     // from nothing, without a placeholder
        } else {
            cancelCrossfade()
            currentPainter.value = target
        }
    }

    /// Animates `progress` 0 → 1 with `withFrameNanos()`, so the crossfade
    /// invalidates only the draw phase.
    @MainActor private func startCrossfade(from: Painter?, to: Painter) {
        cancelCrossfade()
        let progress = mutableStateOf(CGFloat(0))
        currentPainter.value = CrossfadePainter(start: from, end: to, progress: progress)
        let durationNanos = Int64(crossfadeMillis) * 1_000_000
        guard durationNanos > 0 else { return }
        let task = frameTask(scope) { [weak self] in
            let startNanos = await withFrameNanos()
            while !Task.isCancelled {
                let now = await withFrameNanos()
                if Task.isCancelled { return }
                let elapsed = Double(now - startNanos)
                if elapsed >= Double(durationNanos) { progress.value = 1; break }
                progress.value = CGFloat(elapsed / Double(durationNanos))
            }
            if !Task.isCancelled {
                self?.currentPainter.value = to
            }
        }
        crossfadeTask = task
    }

    /// Stops the picture that is being made ready, and the one that is playing.
    private func cancelResult() {
        conversion?.cancel()
        conversion = nil
        animation?.stop()
        animation = nil
    }

    private func cancelCrossfade() {
        crossfadeTask?.cancel()
        crossfadeTask = nil
    }

    // MARK: Painter

    public override var intrinsicSize: CGSize {
        // Read while measuring: an image without a size of its own is measured again when the picture is there.
        currentPainter.value?.intrinsicSize ?? Painter.unspecifiedSize
    }

    // Handed to the picture's painter, which can apply both without a layer.
    public override func applyAlpha(_ alpha: CGFloat) -> Bool { drawAlpha = alpha; return true }
    public override func applyColorFilter(_ colorFilter: ColorFilter?) -> Bool { drawFilter = colorFilter; return true }

    public override func onDraw(_ scope: DrawScope) {
        // Draw-phase read: mutating `currentPainter` invalidates only the draw.
        if let painter = currentPainter.value {
            painter.draw(scope, size: scope.size, alpha: drawAlpha, colorFilter: drawFilter)
        }
    }

    // MARK: RememberObserver

    public func onRemembered() {
        controller.onRemembered()
    }

    public func onForgotten() {
        shownRevision = -1          // remembered again, it shows its state again
        cancelResult()
        cancelCrossfade()
        controller.onForgotten()
    }

    public func onAbandoned() {
        cancelResult()
        cancelCrossfade()
        controller.onAbandoned()
    }
}

/// Coil 3's `rememberAsyncImagePainter`: remembers an `AsyncImagePainter` and
/// binds it to `request` on every composition pass (an unchanged request is
/// ignored by the controller's equality delegate).
public func rememberAsyncImagePainter(
    request: ImageRequest,
    imageLoader: (any ImageLoader)? = nil,
    placeholder: Painter? = nil,
    error: Painter? = nil,
    fallback: Painter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    equalityDelegate: any AsyncImageModelEqualityDelegate = DefaultModelEqualityDelegate(),
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) -> AsyncImagePainter {
    let loader = imageLoader ?? LocalImageLoader.current
    let previewHandler = LocalAsyncImagePreviewHandler.current
    let painter = remember(file: file, line: line, column: column) {
        AsyncImagePainter(
            placeholder: placeholder,
            error: error,
            fallback: fallback,
            filterQuality: filterQuality,
            crossfadeMillis: crossfadeMillis
        )
    }
    // The frame clock comes with the scope: without it pictures would go on moving while the app is hidden.
    painter.set(placeholder: placeholder, error: error, fallback: fallback, filterQuality: filterQuality,
                crossfadeMillis: crossfadeMillis, scope: rememberCoroutineScope(file: file, line: line, column: column &+ 1))
    painter.bind(
        request: request,
        imageLoader: loader,
        equalityDelegate: equalityDelegate,
        previewHandler: previewHandler,
        onState: onState
    )
    return painter
}

/// URL convenience overloads.
public func rememberAsyncImagePainter(
    url: URL,
    imageLoader: (any ImageLoader)? = nil,
    placeholder: Painter? = nil,
    error: Painter? = nil,
    fallback: Painter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    equalityDelegate: any AsyncImageModelEqualityDelegate = DefaultModelEqualityDelegate(),
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) -> AsyncImagePainter {
    rememberAsyncImagePainter(
        request: ImageRequest(url: url),
        imageLoader: imageLoader,
        placeholder: placeholder,
        error: error,
        fallback: fallback,
        filterQuality: filterQuality,
        crossfadeMillis: crossfadeMillis,
        equalityDelegate: equalityDelegate,
        onState: onState,
        file: file,
        line: line,
        column: column
    )
}

public func rememberAsyncImagePainter(
    urlString: String,
    imageLoader: (any ImageLoader)? = nil,
    placeholder: Painter? = nil,
    error: Painter? = nil,
    fallback: Painter? = nil,
    filterQuality: FilterQuality = .low,
    crossfadeMillis: Int = 0,
    equalityDelegate: any AsyncImageModelEqualityDelegate = DefaultModelEqualityDelegate(),
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) -> AsyncImagePainter {
    rememberAsyncImagePainter(
        request: ImageRequest(urlString: urlString),
        imageLoader: imageLoader,
        placeholder: placeholder,
        error: error,
        fallback: fallback,
        filterQuality: filterQuality,
        crossfadeMillis: crossfadeMillis,
        equalityDelegate: equalityDelegate,
        onState: onState,
        file: file,
        line: line,
        column: column
    )
}
#endif
