#if canImport(UIKit) || os(Android) || os(Linux)
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import SwiftMultiplatformRuntime
import SwiftMultiplatform
import TileCore

/// A task with the frames of the composition that `scope` belongs to. Started through a task of its own, as a picture
/// found in memory is shown while composing, where a scope launches nothing.
@MainActor
func frameTask(_ scope: TaskScope?, _ operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
    Task { @MainActor in
        guard !Task.isCancelled else { return }
        guard let scope else { return await operation() }
        let job = scope.launch(operation)
        await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }
}

/// Plays the frames of an animated image. The frame on screen is read inside `onDraw`, so the next one only redraws.
/// One frame is made ready ahead of time, away from the main thread, and none but the visible one is kept.
final class AnimatedImagePainter: Painter, @unchecked Sendable {
    private let image: AnimatedTileImage
    private let filterQuality: FilterQuality
    private let current: MutableState<Painter>
    private var playback: Task<Void, Never>?

    init(_ image: AnimatedTileImage, first: ImageBitmap, filterQuality: FilterQuality) {
        self.image = image
        self.filterQuality = filterQuality
        current = mutableStateOf(BitmapPainter(first, filterQuality: filterQuality) as Painter)
        super.init()
    }

    override var intrinsicSize: CGSize { current.untrackedValue.intrinsicSize }     // the same for every frame
    override func onDraw(_ scope: DrawScope) { current.value.draw(scope, size: scope.size) }

    @MainActor func play(in scope: TaskScope? = nil) {
        guard playback == nil, image.frames.count > 1 else { return }
        playback = frameTask(scope) { [weak self, frames = image.frames, loops = image.loopCount, filterQuality] in
            var index = 0, played = 0, due = ContinuousClock.now
            while !Task.isCancelled {
                due += .seconds(frames[index].duration)
                if index == frames.count - 1 {
                    played += 1
                    if loops > 0, played >= loops { return }
                }
                index = (index + 1) % frames.count
                let next = await frames[index].image.prepareSwiftMultiplatformBitmap()
                try? await Task.sleep(until: due, clock: .continuous)
                _ = await withFrameNanos()          // no frames come while the app is hidden, so it waits here
                guard !Task.isCancelled, let self else { return }
                if ContinuousClock.now - due > .seconds(1) { due = .now }       // after a pause it goes on, and does not catch up
                if let next { self.current.value = BitmapPainter(next, filterQuality: filterQuality) }
            }
        }
    }

    func stop() {
        playback?.cancel()
        playback = nil
    }
}
#endif
