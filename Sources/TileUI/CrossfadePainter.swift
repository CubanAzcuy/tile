#if canImport(UIKit) || os(Android) || os(Linux)
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import SwiftMultiplatformRuntime
import SwiftMultiplatform

/// Compose's `Crossfade` as a painter: draws `start` fading out and `end`
/// fading in according to `progress` (0 = start fully visible, 1 = end).
/// The painter reads `progress.value` inside `onDraw`, so animating the
/// progress invalidates only the draw phase — never the layout or recomposition
/// of the caller.
public final class CrossfadePainter: Painter, @unchecked Sendable {
    public let start: Painter?
    public let end: Painter?
    /// The crossfade amount in `0...1`, driven by the animating owner.
    public let progress: MutableState<CGFloat>

    public init(start: Painter? = nil, end: Painter? = nil, progress: MutableState<CGFloat>? = nil) {
        self.start = start
        self.end = end
        self.progress = progress ?? mutableStateOf(CGFloat(0))
        super.init()
    }

    /// The larger of the two painters' intrinsic sizes (Compose's Crossfade
    /// measures as the union of both children).
    public override var intrinsicSize: CGSize {
        var width = CGFloat.nan
        var height = CGFloat.nan
        for painter in [start, end].compactMap({ $0 }) {
            let s = painter.intrinsicSize
            if !s.width.isNaN, !s.height.isNaN {
                width = width.isNaN ? s.width : max(width, s.width)
                height = height.isNaN ? s.height : max(height, s.height)
            }
        }
        if width.isNaN || height.isNaN { return Painter.unspecifiedSize }
        return CGSize(width: width, height: height)
    }

    /// Each keeps its own shape, fitted and centred in the room (Coil): neither is stretched to the other's.
    private func draw(_ painter: Painter, _ scope: DrawScope, alpha: CGFloat) {
        let own = painter.intrinsicSize, room = scope.size
        guard own.width > 0, own.height > 0 else { painter.draw(scope, size: room, alpha: alpha); return }
        let factor = min(room.width / own.width, room.height / own.height)
        let size = CGSize(width: own.width * factor, height: own.height * factor)
        scope.translate(left: (room.width - size.width) / 2, top: (room.height - size.height) / 2) {
            painter.draw(scope, size: size, alpha: alpha)
        }
    }

    public override func onDraw(_ scope: DrawScope) {
        let value = min(max(progress.value, 0), 1)
        if let start {
            // Keep the start visible whenever the end is not fully opaque
            // (including when there is no end painter to crossfade into).
            if let end {
                if value < 1 { draw(start, scope, alpha: 1 - value) }
            } else {
                draw(start, scope, alpha: 1)
            }
        }
        if let end, value > 0 {
            draw(end, scope, alpha: value)
        }
    }
}
#endif
