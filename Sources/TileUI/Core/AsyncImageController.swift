#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import TileCore
import SwiftMultiplatformRuntime

/// The observed state of an `AsyncImageController` load.
public enum AsyncImageLoadState: Sendable {
    case empty
    case loading(placeholder: (any TileImage)?)
    case success(SuccessResult)
    case error(ErrorResult)
}

/// Composable counterpart of a load request: remembers the load state in a
/// `MutableState`, follows the `RememberObserver` lifecycle (launch on
/// remember, cancel on forget), and resolves memory-cache hits synchronously
/// so a warm cache never flashes `.loading` (Coil 3's `AsyncImageController`).
public final class AsyncImageController: RememberObserver, @unchecked Sendable {
    /// The observable load state, written on the main thread.
    public let state: MutableState<AsyncImageLoadState>

    /// Called on the main thread after each state transition.
    public var onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)?

    /// Counts the changes of `state`. Used on the main thread.
    private(set) var revision = 0

    private let lock = PlatformLock()
    private var request: ImageRequest?
    private var imageLoader: (any ImageLoader)?
    private var equalityDelegate: (any AsyncImageModelEqualityDelegate)?
    private var previewHandler: (any AsyncImagePreviewHandler)?
    private var task: Task<Void, Never>?
    private var generation = 0
    /// Whether the current request already produced a terminal state.
    private var isResolved = false
    private var isRemembered = false

    public init() {
        self.state = mutableStateOf(AsyncImageLoadState.empty)
    }

    // MARK: Updates from composition

    /// Installs (or replaces) the request. An equivalent request is ignored;
    /// otherwise the in-flight load is cancelled and the synchronous
    /// memory-cache fast path runs before any task is launched.
    public func update(
        request newRequest: ImageRequest,
        imageLoader newLoader: (any ImageLoader)? = nil,
        equalityDelegate newDelegate: (any AsyncImageModelEqualityDelegate)? = nil,
        previewHandler newPreview: (any AsyncImagePreviewHandler)? = nil
    ) {
        lock.lock()
        let effectiveDelegate = newDelegate ?? equalityDelegate ?? DefaultModelEqualityDelegate()
        if let current = request, effectiveDelegate.equals(current, newRequest) {
            lock.unlock()
            return
        }
        cancelLocked()
        let loader = newLoader ?? imageLoader ?? SingletonImageLoader.get()
        request = newRequest
        imageLoader = loader
        equalityDelegate = effectiveDelegate
        previewHandler = newPreview
        isResolved = false
        let alreadyRemembered = isRemembered
        lock.unlock()

        // The size may come later, from layout. A picture in memory is then shown in that same frame.
        (newRequest.sizeResolver as? ConstraintsSizeResolver)?.onSize = { [weak self] in self?.sizeKnown($0) }

        // Synchronous fast path: no `.loading` flash for warm-cache hits.
        if let hit = cached(newRequest, in: loader) {
            lock.withLock { isResolved = true }
            setState(.success(hit))
            return
        }
        if alreadyRemembered {
            setState(.loading(placeholder: nil))
            launch()
        }
    }

    /// `RememberObserver`: launches the load for the current request.
    public func onRemembered() {
        lock.lock()
        isRemembered = true
        guard let loader = imageLoader, let current = request, !isResolved, task == nil else {
            lock.unlock()
            return
        }
        lock.unlock()

        if let hit = cached(current, in: loader) {
            lock.withLock { isResolved = true }
            setState(.success(hit))
            return
        }
        setState(.loading(placeholder: nil))
        launch()
    }

    /// `RememberObserver`: the composition forgot this controller.
    public func onForgotten() {
        lock.withLock {
            isRemembered = false
            cancelLocked()
        }
    }

    /// `RememberObserver`: the pass that created this controller was abandoned.
    public func onAbandoned() {
        lock.withLock { cancelLocked() }
    }

    /// Cancels the active load and runs the current request again.
    public func restart() {
        lock.lock()
        cancelLocked()
        guard let loader = imageLoader, let current = request else {
            lock.unlock()
            return
        }
        isResolved = false
        lock.unlock()

        if let hit = cached(current, in: loader) {
            lock.withLock { isResolved = true }
            setState(.success(hit))
            return
        }
        setState(.loading(placeholder: nil))
        launch()
    }

    // MARK: Internals

    /// The synchronous lookup, with the size layout gave, if it did already.
    private func cached(_ request: ImageRequest, in loader: any ImageLoader) -> SuccessResult? {
        guard let size = (request.sizeResolver as? ConstraintsSizeResolver)?.currentSize else {
            return loader.memoryCacheHit(for: request)
        }
        return loader.memoryCacheHit(for: request, size: size)
    }

    /// Layout found out the size of the picture, while its load waits for that.
    private func sizeKnown(_ size: ImageSize) {
        guard Thread.isMainThread else { return }       // the load itself goes on with the size
        let waiting: (loader: any ImageLoader, request: ImageRequest)? = lock.withLock {
            guard !isResolved, let imageLoader, let request else { return nil }
            return (imageLoader, request)
        }
        guard let waiting, let hit = waiting.loader.memoryCacheHit(for: waiting.request, size: size) else { return }
        lock.withLock {
            cancelLocked()
            isResolved = true
        }
        setState(.success(hit))
    }

    /// Must be called with `lock` held.
    private func cancelLocked() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func launch() {
        lock.lock()
        generation += 1
        let gen = generation
        guard let loader = imageLoader, let current = request else {
            lock.unlock()
            return
        }
        let preview = previewHandler
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.run(
                generation: gen,
                imageLoader: loader,
                request: current,
                previewHandler: preview
            )
        }
        self.task = task
        lock.unlock()
    }

    private func run(
        generation gen: Int,
        imageLoader loader: any ImageLoader,
        request current: ImageRequest,
        previewHandler preview: (any AsyncImagePreviewHandler)?
    ) async {
        let result: AsyncImageLoadState
        if let preview {
            result = await preview.handle(imageLoader: loader, request: current)
        } else {
            switch await loader.execute(current) {
            case .success(let success): result = .success(success)
            case .failure(let failure): result = .error(failure)
            }
        }

        await publish(result, generation: gen)
    }

    /// Asks whether the result is still wanted, and shows it, in one step on the main thread, where requests change.
    @MainActor
    private func publish(_ result: AsyncImageLoadState, generation gen: Int) {
        let stale = lock.withLock {
            if generation != gen { return true }
            task = nil
            isResolved = true
            return false
        }
        if !stale { setState(result) }
    }

    private func setState(_ newValue: AsyncImageLoadState) {
        revision &+= 1
        state.value = newValue
        guard let onState else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { onState(newValue) }
        } else {
            Task { @MainActor in onState(newValue) }
        }
    }
}

/// Composable factory for an `AsyncImageController` bound to `request`.
public func rememberAsyncImageController(
    request: ImageRequest,
    imageLoader: (any ImageLoader)? = nil,
    equalityDelegate: any AsyncImageModelEqualityDelegate = DefaultModelEqualityDelegate(),
    onState: (@MainActor @Sendable (AsyncImageLoadState) -> Void)? = nil,
    file: StaticString = #fileID,
    line: UInt = #line,
    column: UInt = #column
) -> AsyncImageController {
    let controller = remember(file: file, line: line, column: column) { AsyncImageController() }
    let previewHandler = LocalAsyncImagePreviewHandler.current
    let loader = imageLoader ?? LocalImageLoader.current
    controller.onState = onState
    controller.update(
        request: request,
        imageLoader: loader,
        equalityDelegate: equalityDelegate,
        previewHandler: previewHandler
    )
    return controller
}
