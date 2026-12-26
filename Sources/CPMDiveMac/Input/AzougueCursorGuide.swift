import AppKit
import Foundation
import CPMDiveCore
import CPMDivePlatform

/// Shows the Azougue cursor going to the point where the real mouse is about to click.
///
/// Reuse the session overlay for foreground movement, with Azougue as the standalone fallback.
/// Only the input driver moves the real pointer. finish() releases step-local graphics and the
/// session overlay parks around system-wide hit tests.
@MainActor
public final class AzougueCursorGuide: PointerGuide {
    private let cursor = AzougueCursor()
    private var position: CGPoint?
    private var pause: CometPause?
    private var reducedMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private weak var overlay: NotchOverlay?
    private var usingComet = false

    public init(overlay: NotchOverlay? = nil) { self.overlay = overlay }

    public func travel(to point: Point) async {
        let target = CGPoint(x: point.x, y: point.y)
        let start = position ?? Self.realCursorLocation()
        let duration = PointerTravel.duration(distance: Double(hypot(target.x - start.x, target.y - start.y)))
        let milliseconds = reducedMotion ? 0 : Int(duration / .milliseconds(1))
        if pause == nil, overlay?.guidePointer(to: point, milliseconds: milliseconds) == true {
            usingComet = true
        } else {
            usingComet = false
            if pause == nil {
                pause = CometPause()
                cursor.show(at: start)
            }
            cursor.move(to: target, milliseconds: milliseconds)
        }
        position = target
        // One frame past the animation, so the cursor has been drawn at the point when the click goes out.
        if milliseconds > 0 { try? await Task.sleep(for: duration + .milliseconds(16)) }
    }

    public func click() async {
        guard position != nil else { return }
        if usingComet { overlay?.pulsePointer() } else { cursor.click() }
    }

    public func beginTyping(near point: Point?) async {
        guard let target = position ?? point.map({ CGPoint(x: $0.x, y: $0.y) }) else { return }
        if pause == nil {
            usingComet = false
            pause = CometPause()
            cursor.show(at: target)
            position = target
        }
        cursor.typing()
    }

    public func finish() async {
        guard position != nil else { return }
        if !usingComet { cursor.hide() }
        usingComet = false
        position = nil
        pause = nil
    }

    /// The real cursor in the top-left, y-down coordinates `AzougueCursor` uses.
    private static func realCursorLocation() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: mouse.x, y: top - mouse.y)
    }
}
