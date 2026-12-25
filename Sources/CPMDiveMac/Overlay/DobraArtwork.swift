import SwiftUI
import CPMDiveRuntime

extension Color {
    init(dobra rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16 & 255) / 255,
                  green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    /// `rgb` over `other`, `amount` of it from 0 to 1.
    init(dobra rgb: Int, mixedInto other: Int, _ amount: Double) {
        func channel(_ shift: Int) -> Double {
            let from = Double(other >> shift & 255), to = Double(rgb >> shift & 255)
            return (from + (to - from) * amount) / 255
        }
        self.init(.sRGB, red: channel(16), green: channel(8), blue: channel(0))
    }

    static let reflection = Color(dobra: 0x65f3ff)
    static let action = Color(dobra: 0xa9edff)
}

let prism = LinearGradient(
    colors: [.white, Color(dobra: 0x9eeaff), Color(dobra: 0x3abfff), Color(dobra: 0x1162ff),
             Color(dobra: 0x1925c4), Color(dobra: 0xa185ff), .white],
    startPoint: .topLeading, endPoint: .bottomTrailing
)

struct PointerTrailView: View {
    let start: CGPoint
    let control: CGPoint
    let end: CGPoint
    let progress: CGFloat
    let opacity: Double

    var body: some View {
        Canvas { context, _ in
            guard progress > 0.02, opacity > 0.01 else { return }
            let tailStart = max(0, progress - 0.72)
            let steps = 28
            var path = Path()
            for i in 0...steps {
                let u = tailStart + (progress - tailStart) * (CGFloat(i) / CGFloat(steps))
                let pt = quadPoint(t: u)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            let headPt = quadPoint(t: progress)
            let tailPt = quadPoint(t: tailStart)
            let glowGradient = Gradient(colors: [
                Color(dobra: 0x38bdf8).opacity(0),
                Color(dobra: 0x2563eb).opacity(0.60 * opacity),
                Color(dobra: 0x22d3ee).opacity(0.95 * opacity),
            ])
            let coreGradient = Gradient(colors: [
                Color(dobra: 0x3b82f6).opacity(0),
                Color(dobra: 0x60a5fa).opacity(0.85 * opacity),
                Color.white.opacity(opacity),
            ])
            context.stroke(
                path,
                with: .linearGradient(glowGradient, startPoint: tailPt, endPoint: headPt),
                style: StrokeStyle(lineWidth: 14, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                path,
                with: .linearGradient(coreGradient, startPoint: tailPt, endPoint: headPt),
                style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func quadPoint(t: CGFloat) -> CGPoint {
        let mt = 1 - t
        let x = mt * mt * start.x + 2 * mt * t * control.x + t * t * end.x
        let y = mt * mt * start.y + 2 * mt * t * control.y + t * t * end.y
        return CGPoint(x: x, y: y)
    }
}

struct DobraPointer: View {
    var badge: String?
    var pulseToken: UInt64 = 0
    var reduced: Bool = false

    @State private var ripple = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 点击落点扩散光圈（与光标尖端对齐在 (14, 14)）
            Circle()
                .stroke(Color(dobra: 0x3b82f6).opacity(ripple ? 0 : 0.85), lineWidth: ripple ? 1.5 : 3)
                .frame(width: 28, height: 28)
                .scaleEffect(ripple ? 2.1 : 0.35)
                .animation(reduced ? nil : .easeOut(duration: 0.45), value: ripple)

            // 高辨识度模拟鼠标箭头（白描边 + 深色内芯，尖端位于 (14, 14)）
            PointerArrowShape()
                .fill(Color.black.opacity(0.94))
                .overlay(PointerArrowShape().stroke(Color.white, lineWidth: 2.4))
                .frame(width: 26, height: 30)
                .offset(x: 13, y: 13)
                .shadow(color: .black.opacity(0.45), radius: 4, x: 0, y: 1.5)

            if let badge, !badge.isEmpty {
                Text(badge)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(Color(dobra: 0x1d4ed8).opacity(0.92))
                            .overlay(Capsule().stroke(Color.white.opacity(0.55), lineWidth: 0.8))
                    )
                    .shadow(color: .black.opacity(0.28), radius: 3, x: 0, y: 1)
                    .offset(x: 30, y: 26)
            }
        }
        .frame(width: 170, height: 64, alignment: .topLeading)
        .onAppear { triggerRipple() }
        .onChange(of: pulseToken) { _, _ in triggerRipple() }
    }

    private func triggerRipple() {
        guard !reduced else { return }
        ripple = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            ripple = true
        }
    }
}

private struct PointerArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        return Path { p in
            p.move(to: CGPoint(x: 0, y: 0))
            p.addLine(to: CGPoint(x: 0, y: h * 0.86))
            p.addLine(to: CGPoint(x: w * 0.28, y: h * 0.65))
            p.addLine(to: CGPoint(x: w * 0.48, y: h))
            p.addLine(to: CGPoint(x: w * 0.64, y: h * 0.92))
            p.addLine(to: CGPoint(x: w * 0.44, y: h * 0.58))
            p.addLine(to: CGPoint(x: w * 0.80, y: h * 0.56))
            p.closeSubpath()
        }
    }
}

/// CPM DIVE 品牌棱镜三柱深潜徽标（与壁纸三色玻璃柱同源），用于首页左上角、欢迎页、语音唤醒面板与灵动岛。
struct DobraRibbon: View {
    var showTip = true

    var body: some View {
        ZStack {
            // 1. 左柱：电光冰蓝液态玻璃柱
            glassPillar(
                width: 88, height: 216, xOffset: -112, yOffset: -44,
                topColor: Color(dobra: 0x7ce0ff),
                midColor: Color(dobra: 0x2563eb),
                deepColor: Color(dobra: 0x11256e),
                rimColor: Color(dobra: 0xb8eaff)
            )
            // 2. 右柱：霓虹洋红紫液态玻璃柱
            glassPillar(
                width: 88, height: 216, xOffset: 112, yOffset: -44,
                topColor: Color(dobra: 0xf5b2ff),
                midColor: Color(dobra: 0xb03ce8),
                deepColor: Color(dobra: 0x3d126b),
                rimColor: Color(dobra: 0xf8d1ff)
            )
            // 3. 中主柱：皇家靛紫深潜柱（更饱满、向下突出）
            glassPillar(
                width: 104, height: 280, xOffset: 0, yOffset: 20,
                topColor: Color(dobra: 0xb4a4ff),
                midColor: Color(dobra: 0x623cea),
                deepColor: Color(dobra: 0x17144d),
                rimColor: Color(dobra: 0xe2dcff)
            )
            // 4. 底部纯白潜航菱形光尖（呼应 DIVE）
            Path { p in
                p.move(to: CGPoint(x: 200, y: 344))
                p.addLine(to: CGPoint(x: 170, y: 298))
                p.addLine(to: CGPoint(x: 200, y: 313))
                p.addLine(to: CGPoint(x: 230, y: 298))
                p.closeSubpath()
            }
            .fill(.white.opacity(0.98))
            .shadow(color: .white.opacity(0.9), radius: 12)
            .opacity(showTip ? 1 : 0)
        }
        .frame(width: 400, height: 400)
        .scaleEffect(0.08)
        .frame(width: 32, height: 32)
    }

    private func glassPillar(
        width: CGFloat, height: CGFloat, xOffset: CGFloat, yOffset: CGFloat,
        topColor: Color, midColor: Color, deepColor: Color, rimColor: Color
    ) -> some View {
        Capsule()
            .fill(
                LinearGradient(
                    stops: [
                        .init(color: topColor, location: 0.0),
                        .init(color: midColor.opacity(0.96), location: 0.52),
                        .init(color: deepColor.opacity(0.98), location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(
                Capsule()
                    .fill(
                        RadialGradient(
                            colors: [.white.opacity(0.84), topColor.opacity(0.24), .clear],
                            center: UnitPoint(x: 0.38, y: 0.18),
                            startRadius: 2,
                            endRadius: width * 0.85
                        )
                    )
            )
            .overlay(alignment: .topLeading) {
                Capsule()
                    .fill(.white.opacity(0.32))
                    .frame(width: width * 0.14, height: height - width * 0.55)
                    .offset(x: width * 0.14, y: width * 0.22)
            }
            .overlay(
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [rimColor.opacity(0.92), midColor.opacity(0.55), rimColor.opacity(0.82)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: max(6, width * 0.07)
                    )
            )
            .shadow(color: midColor.opacity(0.42), radius: width * 0.3, x: 0, y: height * 0.05)
            .frame(width: width, height: height)
            .offset(x: xOffset, y: yOffset)
    }
}

/// Smooth union of the menu edge and the drop. A pinched neck can produce two disjoint lobes.
struct GlassDrop: View {
    let time: Double
    var theme: PillTheme = .dark
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var systemOpaque
    @Environment(\.pillReduceTransparencyOverride) private var opaqueOverride

    private var opaque: Bool { opaqueOverride ?? systemOpaque }

    var body: some View {
        Canvas { context, size in
            let y = -23 + 75 * DobraMotion.ease(time / 0.47)
                + 12 * DobraMotion.spring(time - 0.34, response: 0.46, damping: 0.81)
            let radius = 18 + 10 * DobraMotion.ease(time / 0.325)
            let neck = 35 * (1 - DobraMotion.ease((time - 0.285) / 0.145))
            let release = min(1, max(0, (time - 0.31) / 0.18))
            let path = Self.outline(center: CGPoint(x: size.width / 2, y: y), radius: radius, neck: neck)
            let top = CGPoint(x: 0, y: max(0, y - radius))
            // Where the glass really ends: near the notch it is wider than the drop and reaches lower.
            let bottom = max(1, path.boundingRect.maxY)
            let base = CGPoint(x: 0, y: bottom)
            let glow = Self.glow(bottom: bottom)
            func lit(_ light: Int, over body: Int, _ opacity: Double, _ bodyOpacity: Double) -> Color {
                Color(dobra: light, mixedInto: body, glow).opacity(bodyOpacity + (opacity - bodyOpacity) * glow)
            }
            let darkAppearance = theme == .dark || (theme == .liquidGlass && colorScheme == .dark)
            if darkAppearance {
                let glassAlpha = theme == .liquidGlass && !opaque ? 0.65 : 1.0
                context.opacity = glassAlpha
                context.fill(path, with: .linearGradient(Gradient(stops: [
                    .init(color: Color(dobra: 0x06070c), location: 0),
                    .init(color: Color(dobra: 0x12265e).opacity(0.9), location: 0.4),
                    .init(color: Color(dobra: 0x2559b1).opacity(0.68), location: 0.72),
                    .init(color: lit(0x84eeff, over: 0x2559b1, 0.88, 0.68), location: 0.91),
                    .init(color: lit(0xffffff, over: 0x2559b1, 1, 0.68), location: 1)
                ]), startPoint: top, endPoint: base))
                context.opacity = release * glassAlpha
                context.fill(path, with: .linearGradient(Gradient(colors: [Color(dobra: 0x233866),
                    Color(dobra: 0x070e25), Color(dobra: 0x171d43)]), startPoint: top, endPoint: base))
                context.opacity = 1
                context.stroke(path, with: .linearGradient(Gradient(colors: [.clear, .action,
                    Color(dobra: 0x85acff), lit(0xffffff, over: 0x85acff, 1, 0.6)]), startPoint: .zero, endPoint: base), lineWidth: 1.35)
                context.opacity = 0.54 * (1 - release) * glow
                context.fill(path, with: .radialGradient(Gradient(colors: [.white, .white.opacity(0)]),
                             center: CGPoint(x: size.width / 2 - 15, y: y - 5), startRadius: 0, endRadius: 17))
            } else {
                let alpha = theme == .liquidGlass && !opaque ? 0.68 : 0.94
                context.opacity = opaque ? 1.0 : alpha
                context.fill(path, with: .linearGradient(Gradient(stops: [
                    .init(color: Color(dobra: 0xf7f9fc), location: 0),
                    .init(color: Color(dobra: 0xc7eaff), location: 0.55),
                    .init(color: Color(dobra: 0x8ac6ff), location: 0.88),
                    .init(color: lit(0xffffff, over: 0x8ac6ff, 1, 1), location: 1)
                ]), startPoint: top, endPoint: base))
                context.opacity = 1
                context.stroke(path, with: .linearGradient(Gradient(colors: [
                    .white.opacity(0.92), Color(dobra: 0x162a4d).opacity(0.28), .white.opacity(0.8)
                ]), startPoint: .zero, endPoint: base), lineWidth: 1.35)
                context.opacity = 0.6 * (1 - release) * glow
                context.fill(path, with: .radialGradient(Gradient(colors: [.white, .white.opacity(0)]),
                             center: CGPoint(x: size.width / 2 - 15, y: y - 5), startRadius: 0, endRadius: 17))
            }
        }
        .frame(width: 180, height: 116)
    }

    /// How much of the white light at the base is left: all of it on a whole drop, none on the last sliver of glass
    /// going into the notch, which otherwise was all light (22/12/2026: a white flash in the last 100 ms).
    nonisolated static func glow(bottom: CGFloat) -> Double { DobraMotion.ease((bottom - 16) / 32) }

    nonisolated static func outline(center: CGPoint, radius: CGFloat, neck: CGFloat) -> Path {
        var path = Path()
        var edge = [CGPoint]()
        func closeLobe() {
            guard !edge.isEmpty else { return }
            path.addLines(edge)
            for point in edge.reversed() {
                path.addLine(to: CGPoint(x: 2 * center.x - point.x, y: point.y))
            }
            path.closeSubpath()
            edge.removeAll(keepingCapacity: true)
        }
        for y in stride(from: 0.0, to: 112, by: 0.32) {
            let r = radius + (y < neck ? pow(sqrt(neck) - sqrt(y), 2) : 0)
            let squared = r * r - (y - center.y) * (y - center.y)
            if squared > 0 {
                edge.append(CGPoint(x: center.x - sqrt(squared), y: y))
            } else {
                closeLobe()
            }
        }
        closeLobe()
        return path
    }
}
