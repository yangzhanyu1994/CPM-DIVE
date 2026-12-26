import AppKit
import os
import QuartzCore
import SwiftUI

/// 仅暂停装饰性动态光标窗口，绝不改动 AX 安全门对窗口的判定规则。
/// 支持多个并发读取器与步骤引导重叠持有；采用原子释放标记保证严格配对、永不下溢。
final class CometPause: Sendable {
    private let released = OSAllocatedUnfairLock(initialState: false)

    @MainActor init() {
        SessionComet.pause()
    }

    /// 显式同步归还租约（幂等），避免依赖 `deinit` 异步排程造成恢复延迟或与下一次暂停交错。
    @MainActor func release() {
        let shouldResume = released.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
        }
        if shouldResume {
            SessionComet.resume()
        }
    }

    deinit {
        let shouldResume = released.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
        }
        if shouldResume {
            Task { @MainActor in SessionComet.resume() }
        }
    }
}

struct CometPath {
    let start: CGPoint
    let target: CGPoint
    let began: Double
    let screen: CGRect

    var guidedDuration: Double?

    var duration: Double {
        if let guidedDuration { return guidedDuration }
        let distance = hypot(target.x - start.x, target.y - start.y)
        return distance < 1 ? 0 : min(0.56, 0.19 + Double(distance) / 3000)
    }

    func tip(at now: Double, thinkingSince: Double?) -> CGPoint {
        let elapsed = max(0, now - began)
        if elapsed < duration {
            let u = CGFloat(elapsed / duration)
            let t = u * u * (3 - 2 * u)
            let dx = target.x - start.x, dy = target.y - start.y
            let bend = 4 * t * (1 - t) * min(0.10, 55 / max(1, hypot(dx, dy)))
            let x = start.x + dx * t - dy * bend
            let y = start.y + dy * t + dx * bend
            return CGPoint(x: min(screen.maxX.nextDown, max(screen.minX, x)),
                           y: min(screen.maxY.nextDown, max(screen.minY, y)))
        }
        // 到达目标后精准稳停于屏幕边界内的真实操作点，不再原地画八字晃动或制造假拖尾。
        let clampedX = min(screen.maxX.nextDown, max(screen.minX, target.x))
        let clampedY = min(screen.maxY.nextDown, max(screen.minY, target.y))
        return CGPoint(x: clampedX, y: clampedY)
    }
}

/// 全局唯一非激活、穿透点击的 AI 动态光标窗口：在同一任务内连续复用，
/// 统一承接指向、点击、滚动、阅读、输入、思考与正常完成平滑飞回顶部，杜绝双光标或窗口残留。
@MainActor
final class SessionComet {
    enum ActivityMode: Equatable {
        case pointing
        case reading
        case typing
        case returningHome
    }

    private final class DisplayLinkProxy: NSObject {
        weak var owner: SessionComet?
        init(owner: SessionComet) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            Task { @MainActor [weak owner] in
                owner?.drawFrame()
            }
        }
    }

    private static let active = NSHashTable<SessionComet>.weakObjects()
    private static var pauses = 0
    /// 暴露给单测核查并发暂停计数与动画任务释放。
    static var pauseCountForTesting: Int { pauses }
    private let panel = OverlayPanel()
    private let drawing = CometDrawing(frame: CGRect(origin: .zero, size: CometDrawing.canvas))
    private var displayLink: CADisplayLink?
    private var fallbackLoop: Task<Void, Never>?
    private var path: CometPath?
    private var thinkingSince: Double?
    private var reduced = false
    private var parked = false
    private var mode: ActivityMode = .pointing
    var isRunning: Bool { path != nil }
    var isReturningHome: Bool { mode == .returningHome && path != nil }
    var isThinking: Bool { thinkingSince != nil && mode == .pointing }
    var hasActiveAnimationTimer: Bool { displayLink != nil || fallbackLoop != nil }
    var currentMode: ActivityMode { mode }
    private var tip: CGPoint?
    private var samples: [(time: Double, point: CGPoint)] = []

    isolated deinit {
        displayLink?.invalidate()
        fallbackLoop?.cancel()
        panel.dismiss()
    }

    fileprivate static func pause() {
        pauses += 1
        guard pauses == 1 else { return }
        for comet in active.allObjects {
            comet.stopAnimationDriver()
            comet.panel.orderOut(nil)
            comet.samples.removeAll(keepingCapacity: true)
        }
    }

    fileprivate static func resume() {
        guard pauses > 0 else { return }
        pauses -= 1
        guard pauses == 0 else { return }
        for comet in active.allObjects {
            comet.drawFrame()
            if !comet.reduced, comet.path != nil {
                comet.startAnimationDriver()
            }
        }
    }

    func setThinking(_ thinking: Bool) {
        guard mode != .returningHome else { return }
        if thinking {
            // 从阅读/输入态进入思考态时切回指针态，确保思考期画八字与呼吸动效持续生效。
            if mode != .pointing {
                mode = .pointing
                drawing.mode = .pointing
            }
            if thinkingSince == nil { thinkingSince = CACurrentMediaTime() }
        } else if thinkingSince != nil {
            thinkingSince = nil
            if !parked, let path, let tip, CACurrentMediaTime() >= path.began + path.duration {
                self.path = CometPath(start: tip, target: path.target, began: CACurrentMediaTime(), screen: path.screen)
            }
        }
    }

    func pulse() {
        guard !reduced, path != nil, mode != .returningHome else { return }
        drawing.pulseStart = CACurrentMediaTime()
    }

    func move(to end: CGPoint, from fallback: CGPoint, screen: CGRect, badge: String?,
              reduced: Bool, parked: Bool = false, mode: ActivityMode = .pointing,
              milliseconds: Int? = nil) {
        // 相同目的地与模式的重复成功通知不再重启整段飞行动画。
        if milliseconds == nil, !self.parked, self.mode == mode, path?.target == end,
           self.reduced == reduced, drawing.badge == badge { return }
        drawing.pulseStart = nil
        drawing.fadeAlpha = 1
        self.parked = parked
        self.mode = mode
        drawing.mode = mode
        Self.active.add(self)
        let previous = tip ?? fallback
        let start = screen.contains(previous) ? previous : end
        if !screen.contains(previous) { samples.removeAll(keepingCapacity: true) }
        path = CometPath(start: start, target: end, began: CACurrentMediaTime(), screen: screen)
        path?.guidedDuration = milliseconds.map { Double(max(0, $0)) / 1000 }
        self.reduced = reduced
        drawing.badge = badge
        if reduced {
            stopAnimationDriver()
            samples.removeAll(keepingCapacity: true)
            panel.dismiss()
            drawFrame()
            return
        }
        drawFrame()
        startAnimationDriver()
    }

    /// 正常完成任务时沿轻快平滑弧线飞回顶部状态条并自然淡出，到达后自动彻底释放窗口与刷新定时器。
    func returnHomeAndStop(to home: CGPoint, screen: CGRect, badge: String?) {
        guard !reduced, let currentTip = tip, path != nil else {
            stop()
            return
        }
        let distance = hypot(home.x - currentTip.x, home.y - currentTip.y)
        guard distance >= 12, screen.contains(currentTip) else {
            stop()
            return
        }
        Self.active.add(self)
        parked = false
        thinkingSince = nil
        mode = .returningHome
        drawing.mode = .returningHome
        drawing.pulseStart = nil
        drawing.badge = badge
        var homePath = CometPath(start: currentTip, target: home, began: CACurrentMediaTime(), screen: screen)
        homePath.guidedDuration = min(0.26, max(0.14, Double(distance) / 4200))
        path = homePath
        drawFrame()
        startAnimationDriver()
    }

    /// 切换应用后，清除已属于旧窗口的目标坐标并轻柔停靠到当前状态条附近，等待新窗口给出可信目标。
    func parkAtStatusBar(home: CGPoint, screen: CGRect, badge: String?, reduced: Bool) {
        guard path != nil, mode != .returningHome else { return }
        move(to: home, from: tip ?? home, screen: screen, badge: badge,
             reduced: reduced, parked: true, mode: .pointing, milliseconds: 180)
    }

    func stop() {
        stopAnimationDriver()
        path = nil
        tip = nil
        thinkingSince = nil
        parked = false
        mode = .pointing
        drawing.mode = .pointing
        drawing.fadeAlpha = 1
        drawing.pulseStart = nil
        samples.removeAll(keepingCapacity: true)
        Self.active.remove(self)
        if panel.contentView != nil { panel.dismiss() }
    }

    /// 优先使用 `CADisplayLink` 与所在屏幕实际刷新率（60Hz / 120Hz ProMotion）同步绘制；
    /// 仅在尚未挂屏时回退轻量定时循环，暂停或停止时立即释放，空闲时零定时任务。
    private func startAnimationDriver() {
        guard Self.pauses == 0, !reduced, path != nil else { return }
        if displayLink != nil || fallbackLoop != nil { return }
        if drawing.window != nil {
            let proxy = DisplayLinkProxy(owner: self)
            let link = drawing.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            return
        }
        fallbackLoop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                if self.drawing.window != nil, self.displayLink == nil {
                    self.fallbackLoop = nil
                    self.startAnimationDriver()
                    return
                }
                self.drawFrame()
            }
        }
    }

    private func stopAnimationDriver() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackLoop?.cancel()
        fallbackLoop = nil
    }

    private func drawFrame() {
        guard Self.pauses == 0, let path else { return }
        if reduced {
            tip = path.target
            let rect = CGRect(x: path.target.x - 14, y: path.target.y - 50, width: 170, height: 64)
            if panel.contentView == nil {
                panel.display(DobraPointer(badge: drawing.badge, reduced: true), in: rect)
            } else {
                if panel.frame != rect { panel.setFrame(rect, display: true) }
                if !panel.isVisible { panel.orderFrontRegardless() }
            }
            return
        }
        let now = CACurrentMediaTime()
        if mode == .returningHome {
            let elapsed = max(0, now - path.began)
            if elapsed >= path.duration {
                stop()
                return
            }
            let progress = path.duration > 0 ? min(1, elapsed / path.duration) : 1
            drawing.fadeAlpha = CGFloat(max(0, 1 - progress * 0.88))
        } else {
            drawing.fadeAlpha = 1
        }
        let point = path.tip(at: now, thinkingSince: nil)
        let isFlying = (now - path.began) < path.duration
        tip = point
        samples.append((now, point))
        samples.removeAll { now - $0.time > 0.32 }
        let center = CometDrawing.center
        drawing.points = samples.map { CGPoint(x: center.x + $0.point.x - point.x, y: center.y + $0.point.y - point.y) }
        drawing.phase = CGFloat(now.truncatingRemainder(dividingBy: 1.6) * 2 * .pi / 1.6)
        drawing.caretBlink = CGFloat(0.45 + 0.55 * abs(sin(now * .pi * 1.8)))
        drawing.isThinking = (mode == .pointing) && !isFlying && (thinkingSince != nil)
        // 靠右边缘时把模型徽章翻到左侧，输入态时上移避开正在输入的行内文字，防止遮字或裁切。
        drawing.placeBadgeLeft = (path.screen.maxX - point.x) < 200
        drawing.placeBadgeAbove = (mode == .typing) || ((point.y - path.screen.minY) < 60)
        let origin = CGPoint(x: point.x - center.x, y: point.y - center.y)
        if panel.contentView !== drawing {
            panel.display(drawing, in: CGRect(origin: origin, size: CometDrawing.canvas))
        } else {
            if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        drawing.needsDisplay = true
    }
}

/// 局部 AppKit 坐标系（y 向上），光标尖端始终锚定在固定画布中心。
@MainActor
private final class CometDrawing: NSView {
    static let canvas = CGSize(width: 420, height: 420)
    static let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
    var points: [CGPoint] = []
    var phase: CGFloat = 0
    var caretBlink: CGFloat = 1
    var fadeAlpha: CGFloat = 1
    var pulseStart: Double?
    var badge: String?
    var mode: SessionComet.ActivityMode = .pointing
    var isThinking = false
    var placeBadgeLeft = false
    var placeBadgeAbove = false

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        let alphaScale = max(0, min(1, fadeAlpha))
        guard alphaScale > 0.01 else { return }
        let c = Self.center

        // 蓝紫色发光拖尾（最近 320ms 轨迹）。
        for i in points.indices.dropFirst() {
            let a = points[i - 1], b = points[i]
            guard a != b else { continue }
            let u = CGFloat(i) / CGFloat(max(1, points.count - 1))
            let fade = max(0, min(1, (196 - hypot(b.x - c.x, b.y - c.y)) / 64)) * alphaScale
            let ink = NSColor(calibratedRed: 0.42 - 0.31 * u, green: 0.28 + 0.59 * u, blue: 1, alpha: 1)
            let line = NSBezierPath()
            line.move(to: a)
            line.line(to: b)
            line.lineCapStyle = .round
            line.lineWidth = 11 * u
            ink.withAlphaComponent(0.22 * fade * u).setStroke()
            line.stroke()
            line.lineWidth = 3.5 * u
            ink.withAlphaComponent(fade * u).setStroke()
            line.stroke()
        }

        // 活动光环：输入态展示闪烁插入点竖条，阅读态展示柔和水平扫读光弧，其余态展示环绕微光点。
        switch mode {
        case .typing:
            let bar = CGRect(x: c.x - 1.5, y: c.y - 11, width: 3, height: 22)
            NSColor(calibratedRed: 0.30, green: 0.56, blue: 1, alpha: 0.32 * caretBlink * alphaScale).setFill()
            NSBezierPath(roundedRect: bar.insetBy(dx: -3, dy: -2), xRadius: 4, yRadius: 4).fill()
            NSColor.systemCyan.withAlphaComponent(0.95 * caretBlink * alphaScale).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        case .reading:
            // The actual AX text node supplies the location. Pulse in place until it changes.
            let scanLine = NSBezierPath()
            scanLine.move(to: CGPoint(x: c.x - 28, y: c.y - 2))
            scanLine.line(to: CGPoint(x: c.x + 28, y: c.y - 2))
            scanLine.lineCapStyle = .round
            scanLine.lineWidth = 3
            NSColor(calibratedRed: 0.35, green: 0.52, blue: 1, alpha: 0.28 * alphaScale).setStroke()
            scanLine.stroke()
            let dot = CGPoint(x: c.x, y: c.y - 2)
            NSColor.systemCyan.withAlphaComponent((0.65 + 0.3 * sin(phase)) * alphaScale).setFill()
            NSBezierPath(ovalIn: CGRect(x: dot.x - 3.5, y: dot.y - 3.5, width: 7, height: 7)).fill()
        case .pointing, .returningHome:
            // 仅在思考等待且静止时于尖端展示克制的呼吸微光，不做旋转转圈或原地晃动；移动轨迹完全忠实于真实操作。
            if isThinking, mode == .pointing {
                let breathe = CGFloat(0.5 + 0.5 * sin(phase))
                let haloRadius = 6.5 + 3.0 * breathe
                let halo = CGRect(x: c.x - haloRadius, y: c.y - haloRadius,
                                  width: haloRadius * 2, height: haloRadius * 2)
                NSColor(calibratedRed: 0.32, green: 0.56, blue: 1, alpha: (0.14 + 0.16 * breathe) * alphaScale).setFill()
                NSBezierPath(ovalIn: halo).fill()
                NSColor.systemCyan.withAlphaComponent((0.35 + 0.35 * breathe) * alphaScale).setStroke()
                let ring = NSBezierPath(ovalIn: halo)
                ring.lineWidth = 1.25
                ring.stroke()
            }
        }

        if let pulseStart {
            let u = CGFloat((CACurrentMediaTime() - pulseStart) / 0.34)
            if u < 1 {
                let radius = 6 + 22 * u
                let ring = NSBezierPath(ovalIn: CGRect(x: c.x - radius, y: c.y - radius,
                                                       width: 2 * radius, height: 2 * radius))
                NSColor.systemCyan.withAlphaComponent((1 - u) * alphaScale).setStroke()
                ring.lineWidth = 2
                ring.stroke()
            }
        }

        // 输入态将箭头略微向右下错开，避免遮挡插入点文字；其余态保持尖端精准锚定中心。
        let arrowOffset = (mode == .typing) ? CGPoint(x: 8, y: -10) : .zero
        let tipBase = CGPoint(x: c.x + arrowOffset.x, y: c.y + arrowOffset.y)
        let arrow = NSBezierPath()
        arrow.move(to: tipBase)
        for (x, y) in [(5, -25), (10, -16), (17, -26), (22, -22), (15, -13), (25, -12)] {
            arrow.line(to: CGPoint(x: tipBase.x + CGFloat(x), y: tipBase.y + CGFloat(y)))
        }
        arrow.close()
        NSColor(calibratedRed: 0.18, green: 0.36, blue: 1, alpha: alphaScale).setFill()
        arrow.fill()
        NSColor.white.withAlphaComponent(alphaScale).setStroke()
        arrow.lineJoinStyle = .round
        arrow.lineWidth = 1.8
        arrow.stroke()

        if let badge, !badge.isEmpty, mode != .returningHome {
            let text = badge as NSString
            let style: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 11),
                .foregroundColor: NSColor.white.withAlphaComponent(alphaScale),
            ]
            let boxWidth = min(168, text.size(withAttributes: style).width + 16)
            let boxX = placeBadgeLeft ? (c.x - boxWidth - 18) : (c.x + 25)
            let boxY = placeBadgeAbove ? (c.y + 18) : (c.y - 39)
            let box = CGRect(x: boxX, y: boxY, width: boxWidth, height: 20)
            NSColor.systemBlue.withAlphaComponent(0.92 * alphaScale).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            text.draw(in: box.insetBy(dx: 8, dy: 3), withAttributes: style)
        }
    }
}
