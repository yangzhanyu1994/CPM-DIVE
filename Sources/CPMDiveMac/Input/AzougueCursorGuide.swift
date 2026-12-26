import AppKit
import Foundation
import CPMDiveCore
import CPMDivePlatform

/// 驱动可见 AI 光标前往即将操作的屏幕目标。
///
/// 优先复用 `NotchOverlay` 持有的唯一 `SessionComet`（覆盖点击、拖拽、滚动与输入全部阶段，绝不弹出双箭头），
/// 仅在无 `NotchOverlay` 的独立回退场景下使用 `AzougueCursor`。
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
        if pause == nil, overlay?.guidePointer(to: point, milliseconds: milliseconds, mode: .pointing) == true {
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
        // 多等一帧，确保真实鼠标事件发出前光标已经绘制到落点。
        if milliseconds > 0 { try? await Task.sleep(for: duration + .milliseconds(16)) }
    }

    public func click() async {
        guard position != nil else { return }
        if usingComet { overlay?.pulsePointer() } else { cursor.click() }
    }

    public func beginTyping(near point: Point?) async {
        let resolvedPoint: Point? = point ?? position.map { Point(x: Double($0.x), y: Double($0.y)) }
        guard let resolvedPoint else { return }
        // 优先直接把同一支 `SessionComet` 切为输入态闪烁竖条，杜绝在输入时弹出第二支 `AzougueCursor`！
        if pause == nil, overlay?.showTypingIntent(at: resolvedPoint) == true {
            usingComet = true
            position = CGPoint(x: resolvedPoint.x, y: resolvedPoint.y)
            return
        }
        let target = CGPoint(x: resolvedPoint.x, y: resolvedPoint.y)
        if pause == nil {
            usingComet = false
            pause = CometPause()
            cursor.show(at: target)
            position = target
        }
        cursor.typing()
    }

    public func finish() async {
        if !usingComet {
            cursor.hide()
        }
        usingComet = false
        position = nil
        pause?.release()
        pause = nil
    }

    /// 真实鼠标在左上角、y 向下的全局坐标系中的位置（与 `AzougueCursor` 一致）。
    private static func realCursorLocation() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: mouse.x, y: top - mouse.y)
    }
}
