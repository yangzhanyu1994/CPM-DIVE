import AppKit
import QuartzCore
import SwiftUI

/// Suspend only the decorative panel. Never change which windows the AX guards consider safe.
/// Multiple readers and the step guide may overlap, so each operation owns a separate lease.
final class CometPause: Sendable {
    @MainActor init() { SessionComet.pause() }
    deinit { Task { @MainActor in SessionComet.resume() } }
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
        // Keep the actual destination precise. Only wander while thinking.
        guard let thinkingSince else { return target }
        let t = max(0, now - max(thinkingSince, began + duration + 0.2))
        let phase = t * 2 * Double.pi / 2.8
        // At a display seam with maxX == 0, subtracting the target from 0.nextDown can
        // round back to the full distance. Leave half a point inside the exclusive edge.
        let rx = max(0, min(44, target.x - screen.minX, screen.maxX.nextDown - target.x - 0.5))
        let ry = max(0, min(13, target.y - screen.minY, screen.maxY.nextDown - target.y - 0.5))
        return CGPoint(x: target.x + rx * CGFloat(sin(phase)), y: target.y + ry * CGFloat(sin(2 * phase)))
    }
}

/// A single non-activating, click-through window, reused across every target in a task.
@MainActor
final class SessionComet {
    private static let active = NSHashTable<SessionComet>.weakObjects()
    private static var pauses = 0
    private let panel = OverlayPanel()
    private let drawing = CometDrawing(frame: CGRect(origin: .zero, size: CometDrawing.canvas))
    private var loop: Task<Void, Never>?
    private var path: CometPath?
    private var thinkingSince: Double?
    private var reduced = false
    private var parked = false
    var isRunning: Bool { path != nil }
    private var tip: CGPoint?
    private var samples: [(time: Double, point: CGPoint)] = []

    deinit {
        loop?.cancel()
        Task { @MainActor [panel] in panel.dismiss() }
    }

    fileprivate static func pause() {
        pauses += 1
        guard pauses == 1 else { return }
        for comet in active.allObjects {
            comet.panel.orderOut(nil)
            comet.samples.removeAll(keepingCapacity: true)
        }
    }

    fileprivate static func resume() {
        pauses -= 1
        guard pauses == 0 else { return }
        for comet in active.allObjects { comet.drawFrame() }
    }

    func setThinking(_ thinking: Bool) {
        if thinking {
            if thinkingSince == nil { thinkingSince = CACurrentMediaTime() }
        } else if thinkingSince != nil {
            thinkingSince = nil
            if !parked, let path, let tip, CACurrentMediaTime() >= path.began + path.duration {
                self.path = CometPath(start: tip, target: path.target, began: CACurrentMediaTime(), screen: path.screen)
            }
        }
    }

    func pulse() {
        guard !reduced, path != nil else { return }
        drawing.pulseStart = CACurrentMediaTime()
    }

    func move(to end: CGPoint, from fallback: CGPoint, screen: CGRect, badge: String?,
              reduced: Bool, parked: Bool = false, milliseconds: Int? = nil) {
        // A success notification for the same destination must not restart the guide's flight.
        if milliseconds == nil, !self.parked, path?.target == end, self.reduced == reduced,
           drawing.badge == badge { return }
        drawing.pulseStart = nil
        self.parked = parked
        Self.active.add(self)
        let previous = tip ?? fallback
        let start = screen.contains(previous) ? previous : end
        if !screen.contains(previous) { samples.removeAll(keepingCapacity: true) }
        path = CometPath(start: start, target: end, began: CACurrentMediaTime(), screen: screen)
        path?.guidedDuration = milliseconds.map { Double(max(0, $0)) / 1000 }
        self.reduced = reduced
        drawing.badge = badge
        if reduced {
            loop?.cancel()
            loop = nil
            samples.removeAll(keepingCapacity: true)
            panel.dismiss()
            drawFrame()
            return
        }
        drawFrame()
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.drawFrame()
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        path = nil
        tip = nil
        thinkingSince = nil
        samples.removeAll(keepingCapacity: true)
        Self.active.remove(self)
        if panel.contentView != nil { panel.dismiss() }
    }

    private func drawFrame() {
        guard Self.pauses == 0, let path else { return }
        if reduced {
            tip = path.target
            let rect = CGRect(x: path.target.x - 14, y: path.target.y - 50, width: 170, height: 64)
            if panel.contentView == nil {
                panel.display(DobraPointer(badge: drawing.badge, reduced: true), in: rect)
            } else if !panel.isVisible { panel.orderFrontRegardless() }
            return
        }
        let now = CACurrentMediaTime()
        let point = path.tip(at: now, thinkingSince: parked ? path.began : thinkingSince)
        tip = point
        samples.append((now, point))
        samples.removeAll { now - $0.time > 0.32 }
        let center = CometDrawing.center
        drawing.points = samples.map { CGPoint(x: center.x + $0.point.x - point.x, y: center.y + $0.point.y - point.y) }
        drawing.phase = CGFloat(now.truncatingRemainder(dividingBy: 1.6) * 2 * .pi / 1.6)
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

/// Local AppKit coordinates, y upwards. The tip stays at the center of this fixed-size canvas.
@MainActor
private final class CometDrawing: NSView {
    static let canvas = CGSize(width: 420, height: 420)
    static let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
    var points: [CGPoint] = []
    var phase: CGFloat = 0
    var pulseStart: Double?
    var badge: String?

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        let c = Self.center
        for i in points.indices.dropFirst() {
            let a = points[i - 1], b = points[i]
            guard a != b else { continue }
            let u = CGFloat(i) / CGFloat(max(1, points.count - 1))
            let fade = max(0, min(1, (196 - hypot(b.x - c.x, b.y - c.y)) / 64))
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
        // A moving light indicates activity without implying that another click was made.
        for step in 0...12 {
            let u = CGFloat(step) / 12
            let angle = phase - (1 - u) * 1.2
            let spark = CGPoint(x: c.x + 17 * cos(angle), y: c.y + 17 * sin(angle))
            let radius: CGFloat = 0.4 + 2 * u
            NSColor.systemCyan.withAlphaComponent(u).setFill()
            NSBezierPath(ovalIn: CGRect(x: spark.x - radius, y: spark.y - radius, width: 2 * radius, height: 2 * radius)).fill()
        }
        if let pulseStart {
            let u = CGFloat((CACurrentMediaTime() - pulseStart) / 0.34)
            if u < 1 {
                let radius = 6 + 22 * u
                let ring = NSBezierPath(ovalIn: CGRect(x: c.x - radius, y: c.y - radius,
                                                       width: 2 * radius, height: 2 * radius))
                NSColor.systemCyan.withAlphaComponent(1 - u).setStroke()
                ring.lineWidth = 2
                ring.stroke()
            }
        }
        let arrow = NSBezierPath()
        arrow.move(to: c)
        for (x, y) in [(5, -25), (10, -16), (17, -26), (22, -22), (15, -13), (25, -12)] {
            arrow.line(to: CGPoint(x: c.x + CGFloat(x), y: c.y + CGFloat(y)))
        }
        arrow.close()
        NSColor(calibratedRed: 0.18, green: 0.36, blue: 1, alpha: 1).setFill()
        arrow.fill()
        NSColor.white.setStroke()
        arrow.lineJoinStyle = .round
        arrow.lineWidth = 1.8
        arrow.stroke()
        if let badge, !badge.isEmpty {
            let text = badge as NSString
            let style: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.white]
            let box = CGRect(x: c.x + 25, y: c.y - 39, width: min(168, text.size(withAttributes: style).width + 16), height: 20)
            NSColor.systemBlue.withAlphaComponent(0.92).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            text.draw(in: box.insetBy(dx: 8, dy: 3), withAttributes: style)
        }
    }
}
