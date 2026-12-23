#if canImport(UIKit) || os(Android)
import Foundation
import MetalComposeRuntime
import MetalCompose
import TileCore
import TileComposeCore

/// Coil 3's `AsyncImagePainter`: a `Painter` whose draw output is driven by an
/// `AsyncImageController`. The active painter lives in `currentPainter` and is
/// read inside `onDraw`, so load-state transitions invalidate only the draw
/// phase — the caller's composition is never restarted for an image load.
public final class AsyncImagePainter: Painter, RememberObserver, @unchecked Sendable {
    public let controller: AsyncImageController
    public let currentPainter: MutableState<Painter?>
    /// The observed load state (same `MutableState` as the controller's).
    public var state: MutableState<AsyncImageLoadState> { controller.state }

    private let placeholder: Painter?
    private let errorPainter: Painter?
    private let fallback: Painter?
    private let filterQuality: FilterQuality
    private let crossfadeMillis: Int
    private var crossfadeTask: Task<Void, Never>?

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

    /// Binds the painter to `request` (idempotent per composition pass) and
    /// installs the state observer that converts results into painters.
    public func bind(
        request: ImageRequest,
        imageLoader: (any ImageLoader)? = nil,
        equalityDelegate: (any AsyncImageModelEqualityDelegate)? = nil,
        onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil
    ) {
        controller.onState = { [weak self] newState in
            onState?(newState)
            self?.handle(newState)
        }
        controller.update(
            request: request,
            imageLoader: imageLoader,
            equalityDelegate: equalityDelegate
        )
        // Replay the current state so a synchronous memory-cache hit installed
        // during `update` paints on frame 0.
        handle(controller.state.untrackedValue)
    }

    /// Converts a controller state into a drawable painter. Synchronous when
    /// already on the main thread (frame-0 cache hits), otherwise hops there.
    private func handle(_ newState: AsyncImageLoadState) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { apply(newState) }
        } else {
            Task { @MainActor in apply(newState) }
        }
    }

    @MainActor
    private func apply(_ newState: AsyncImageLoadState) {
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
            let fromCache = result.dataSource == .memoryCache
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                // Cache hits convert synchronously so frame-0 rendering has no
                // async gap; fetched images decode + upload off the main thread.
                let bitmap = fromCache
                    ? result.image.toMetalComposeBitmap()
                    : await result.image.prepareMetalComposeBitmap()
                guard let bitmap else {
                    self.currentPainter.value = self.fallback
                    return
                }
                let target = BitmapPainter(bitmap, filterQuality: self.filterQuality)
                if self.crossfadeMillis > 0, !fromCache,
                   let previous = self.currentPainter.untrackedValue, !(previous is CrossfadePainter) {
                    self.startCrossfade(from: previous, to: target)
                } else {
                    self.cancelCrossfade()
                    self.currentPainter.value = target
                }
            }
            _ = task
        }
    }

    /// Animates `progress` 0 → 1 with `withFrameNanos()`, so the crossfade
    /// invalidates only the draw phase.
    private func startCrossfade(from: Painter, to: Painter) {
        cancelCrossfade()
        let progress = mutableStateOf(CGFloat(0))
        currentPainter.value = CrossfadePainter(start: from, end: to, progress: progress)
        let durationNanos = Int64(crossfadeMillis) * 1_000_000
        guard durationNanos > 0 else { return }
        let task = Task { @MainActor [weak self] in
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

    private func cancelCrossfade() {
        crossfadeTask?.cancel()
        crossfadeTask = nil
    }

    // MARK: Painter

    public override var intrinsicSize: CGSize {
        currentPainter.untrackedValue?.intrinsicSize ?? Painter.unspecifiedSize
    }

    public override func onDraw(_ scope: DrawScope) {
        // Draw-phase read: mutating `currentPainter` invalidates only the draw.
        if let painter = currentPainter.value {
            painter.draw(scope, size: scope.size)
        }
    }

    // MARK: RememberObserver

    public func onRemembered() {
        controller.onRemembered()
    }

    public func onForgotten() {
        cancelCrossfade()
        controller.onForgotten()
    }

    public func onAbandoned() {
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
    let painter = remember(file: file, line: line, column: column) {
        AsyncImagePainter(
            placeholder: placeholder,
            error: error,
            fallback: fallback,
            filterQuality: filterQuality,
            crossfadeMillis: crossfadeMillis
        )
    }
    painter.bind(
        request: request,
        imageLoader: imageLoader,
        equalityDelegate: equalityDelegate,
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
