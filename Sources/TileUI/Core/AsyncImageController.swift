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

        // Synchronous fast path: no `.loading` flash for warm-cache hits.
        if let hit = loader.memoryCacheHit(for: newRequest) {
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

        if let hit = loader.memoryCacheHit(for: current) {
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

        if let hit = loader.memoryCacheHit(for: current) {
            lock.withLock { isResolved = true }
            setState(.success(hit))
            return
        }
        setState(.loading(placeholder: nil))
        launch()
    }

    // MARK: Internals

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

        let stale = lock.withLock {
            if generation != gen { return true }
            task = nil
            return false
        }
        if !stale {
            lock.withLock { isResolved = true }
            setState(result)
        }
    }

    private func setState(_ newValue: AsyncImageLoadState) {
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
    controller.onState = onState
    controller.update(
        request: request,
        imageLoader: imageLoader,
        equalityDelegate: equalityDelegate,
        previewHandler: previewHandler
    )
    return controller
}
