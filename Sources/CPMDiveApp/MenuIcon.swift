import AppKit
import CPMDiveCore

/// 顶部菜单栏单色模板图标：棱镜三柱深潜阵（呼应 CPM DIVE 壁纸三色玻璃柱），随运行状态叠加简洁状态标。
enum MenuIcon {
    static func image(for state: AgentState) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: rect.width / 24, y: rect.height / 24)
            context.setFillColor(NSColor.black.cgColor)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            // 三根错落成 V 阵的圆角棱镜柱：左高、中主柱向下深潜、右高
            let idle = (state == .idle)
            let leftX: CGFloat = idle ? 4.4 : 1.6
            let midX: CGFloat = idle ? 10.2 : 5.7
            let rightX: CGFloat = idle ? 16.0 : 9.8
            let barW: CGFloat = idle ? 3.6 : 2.6

            let bars: [(CGFloat, CGFloat, CGFloat)] = [
                (leftX, 3.2, 11.8),
                (midX, 6.0, 15.0),
                (rightX, 3.2, 11.8),
            ]
            for (x, y, h) in bars {
                let barRect = CGRect(x: x, y: y, width: barW, height: h)
                let path = CGPath(roundedRect: barRect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil)
                context.addPath(path)
                context.fillPath()
            }

            // 右侧状态标
            context.setLineWidth(2.1)
            func line(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat) {
                context.move(to: CGPoint(x: x, y: y))
                context.addLine(to: CGPoint(x: x + dx, y: y + dy))
            }
            switch state {
            case .idle:
                break
            case .listening:
                line(15.6, 8.2, 0, 7.6)
                line(19.0, 5.2, 0, 13.6)
                line(22.4, 8.2, 0, 7.6)
            case .thinking:
                context.setLineWidth(2.7)
                for x: CGFloat in [15.4, 19.0, 22.6] { line(x, 12, 0.1, 0) }
            case .acting:
                line(15.6, 15.2, 6.0, -6.0)
                line(15.6, 9.2, 6.0, 0)
                line(21.6, 9.2, 0, 6.0)
            case .awaitingConfirmation:
                line(15.4, 12.2, 2.7, 2.7)
                line(18.1, 14.9, 4.7, -5.7)
            case .interrupted:
                context.setLineWidth(2.7)
                line(16.6, 7, 0, 10)
                line(21.4, 7, 0, 10)
            case .error:
                line(19.0, 6.5, 0, 6.5)
                line(19.0, 16.5, 0.1, 0)
            }
            context.strokePath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "CPM DIVE · \(state.dobraTitle)"
        return image
    }
}
