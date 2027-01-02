import AppKit
import SwiftUI
import CPMDiveCore
import CPMDiveRuntime

/// 屏幕视觉标注悬浮层（完全鼠标穿透、不抢焦点、压在全屏应用之上）。
/// 升级为手绘感“一笔画”红圈/高亮框 + 带指向箭头的指引气泡，支持单点/多点展示、
/// 点击框内自动消掉该框并触发分步教学回调，以及 12 秒自动淡出 / 切应用清除 / Esc 清除。
@MainActor
public final class ScreenAnnotationOverlay {
    private final class MonitorHandles: @unchecked Sendable {
        var appSwitchObserver: NSObjectProtocol?
        var globalMouseMonitor: Any?
        var globalKeyMonitor: Any?
        var localKeyMonitor: Any?

        @MainActor func removeAll() {
            if let appSwitchObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(appSwitchObserver)
                self.appSwitchObserver = nil
            }
            if let globalMouseMonitor {
                NSEvent.removeMonitor(globalMouseMonitor)
                self.globalMouseMonitor = nil
            }
            if let globalKeyMonitor {
                NSEvent.removeMonitor(globalKeyMonitor)
                self.globalKeyMonitor = nil
            }
            if let localKeyMonitor {
                NSEvent.removeMonitor(localKeyMonitor)
                self.localKeyMonitor = nil
            }
        }
    }

    private var panels: [OverlayPanel] = []
    private var activeAnnotations: [ScreenAnnotation] = []
    private var expiryTask: Task<Void, Never>?
    private let handles = MonitorHandles()
    private let reduceMotion: @MainActor () -> Bool

    /// 当用户按指引点击某个标注框时触发，传递被点击的标注和剩余未点数量（用于分步教学自动推进）。
    public var onAnnotationClicked: (@MainActor (ScreenAnnotation, Int) -> Void)?
    /// 当屏幕上仍有标注时发生前台应用切换（如用户点了 Dock 上的系统设置图标），回调原标注列表供教学状态机续步。
    public var onAppSwitchedWhileShowing: (@MainActor ([ScreenAnnotation]) -> Void)?
    /// 当屏幕活跃标注数量变化时触发（供协同浮条显隐「清标注」按钮）。
    public var onActiveCountChanged: (@MainActor (Int) -> Void)?

    public var isShowing: Bool { !activeAnnotations.isEmpty }
    public var activeCount: Int { activeAnnotations.count }

    public init(reduceMotion: @escaping @MainActor () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }) {
        self.reduceMotion = reduceMotion
    }

    deinit {
        expiryTask?.cancel()
        Task { @MainActor [handles, panels] in
            handles.removeAll()
            for panel in panels { panel.dismiss() }
        }
    }

    /// 在屏幕上渲染一组视觉标注（替换旧标注），默认 14 秒自动淡出。
    public func show(_ annotations: [ScreenAnnotation], duration: Duration = .seconds(14)) {
        clear()
        guard !annotations.isEmpty else { return }
        activeAnnotations = annotations
        onActiveCountChanged?(annotations.count)
        renderCurrent()
        installDismissMonitors()

        expiryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            self?.clear()
        }
    }

    /// 立即清除所有屏幕标注并释放事件监听。
    public func clear() {
        expiryTask?.cancel()
        expiryTask = nil
        removeDismissMonitors()
        let hadItems = !activeAnnotations.isEmpty
        activeAnnotations = []
        for panel in panels {
            panel.dismiss()
        }
        panels.removeAll()
        if hadItems {
            onActiveCountChanged?(0)
        }
    }

    // MARK: - 多屏坐标换算与渲染

    private func renderCurrent() {
        for panel in panels { panel.dismiss() }
        panels.removeAll()
        guard !activeAnnotations.isEmpty,
              let primaryTop = NSScreen.screens.first?.frame.maxY else { return }

        let reduced = reduceMotion()
        for screen in NSScreen.screens {
            let screenFrame = screen.frame
            let localItems: [LocalAnnotationItem] = activeAnnotations.compactMap { item in
                guard let appKitRect = DobraLayout.convert(item.rect, primaryTop: primaryTop) else { return nil }
                guard screenFrame.intersects(appKitRect.insetBy(dx: -8, dy: -8)) else { return nil }
                let localX = appKitRect.minX - screenFrame.minX
                let localY = screenFrame.maxY - appKitRect.maxY
                let localRect = CGRect(x: localX, y: localY, width: appKitRect.width, height: appKitRect.height)
                return LocalAnnotationItem(annotation: item, localRect: localRect)
            }
            guard !localItems.isEmpty else { continue }
            let panel = OverlayPanel(interactive: false)
            let canvas = ScreenAnnotationCanvasView(
                items: localItems,
                canvasSize: screenFrame.size,
                reduced: reduced
            )
            panel.display(canvas, in: screenFrame)
            panels.append(panel)
        }
    }

    // MARK: - 自动退场监听（切应用 / 按 Esc / 点击目标框内自动消掉该框并通知分步教学）

    private func installDismissMonitors() {
        handles.removeAll()

        handles.appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.activeAnnotations.isEmpty else { return }
                let previous = self.activeAnnotations
                self.clear()
                self.onAppSwitchedWhileShowing?(previous)
            }
        }

        handles.globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return } // Esc
            Task { @MainActor in self?.clear() }
        }
        handles.localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in self?.clear() }
            }
            return event
        }
        handles.globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let appKitPoint = NSEvent.mouseLocation
            Task { @MainActor in
                self?.handleUserClick(atAppKitPoint: appKitPoint)
            }
        }
    }

    private func removeDismissMonitors() {
        handles.removeAll()
    }

    private func handleUserClick(atAppKitPoint point: CGPoint) {
        guard !activeAnnotations.isEmpty,
              let primaryTop = NSScreen.screens.first?.frame.maxY else { return }
        let topLeftPoint = Point(x: Double(point.x), y: Double(primaryTop - point.y))
        let outcome = Self.partitionAnnotations(afterClickAt: topLeftPoint, in: activeAnnotations)
        guard !outcome.clicked.isEmpty else { return }

        if outcome.remaining.isEmpty {
            clear()
        } else {
            activeAnnotations = outcome.remaining
            onActiveCountChanged?(outcome.remaining.count)
            renderCurrent()
        }
        if let firstClicked = outcome.clicked.first {
            onAnnotationClicked?(firstClicked, outcome.remaining.count)
        }
    }

    /// 纯函数分离点击命中的标注与剩余标注（28pt 容差，兼容 Dock 放大与菜单栏图标边缘点击）。
    static func partitionAnnotations(
        afterClickAt point: Point,
        in annotations: [ScreenAnnotation]
    ) -> (clicked: [ScreenAnnotation], remaining: [ScreenAnnotation]) {
        let tolerance = 28.0
        var clicked: [ScreenAnnotation] = []
        var remaining: [ScreenAnnotation] = []
        for item in annotations {
            let r = item.rect
            let hit = point.x >= r.minX - tolerance && point.x <= r.maxX + tolerance
                && point.y >= r.minY - tolerance && point.y <= r.maxY + tolerance
            if hit {
                clicked.append(item)
            } else {
                remaining.append(item)
            }
        }
        return (clicked, remaining)
    }

    static func remainingAnnotations(afterClickAt point: Point, in annotations: [ScreenAnnotation]) -> [ScreenAnnotation] {
        partitionAnnotations(afterClickAt: point, in: annotations).remaining
    }
}

// MARK: - SwiftUI 手绘感一笔画渲染画布

private struct LocalAnnotationItem: Identifiable {
    let annotation: ScreenAnnotation
    let localRect: CGRect
    var id: UUID { annotation.id }
}

/// 模拟真人手绘顺时针画圈的微有机闭合椭圆（带约 16° 自然收笔重叠，配合 `.trim` 实现“一笔画”动效）。
private struct HandDrawnCircleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let cx = rect.midX
        let cy = rect.midY
        let rx = max(8, rect.width * 0.5)
        let ry = max(8, rect.height * 0.5)
        let steps = 48
        let startAngle = -Double.pi * 0.62
        let sweep = Double.pi * 2.09 // 轻微收笔过冲，更像真人手绘红圈
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let angle = startAngle + sweep * t
            // 极轻微的半径有机起伏（<2.5%），自然不歪斜。
            let wobble = 1.0 + 0.022 * sin(angle * 2.0 + 0.6) - 0.014 * cos(angle * 3.0)
            let x = cx + CGFloat(cos(angle) * wobble) * rx
            let y = cy + CGFloat(sin(angle) * wobble) * ry
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }
}

/// 标注气泡指向目标框的小三角箭头。
private struct CalloutPointerTriangle: Shape {
    let pointingDown: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if pointingDown {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}

private struct ScreenAnnotationCanvasView: View {
    let items: [LocalAnnotationItem]
    let canvasSize: CGSize
    let reduced: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(items) { item in
                ScreenAnnotationCalloutView(
                    item: item,
                    canvasSize: canvasSize,
                    reduced: reduced
                )
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
        .allowsHitTesting(false)
    }
}

private struct ScreenAnnotationCalloutView: View {
    let item: LocalAnnotationItem
    let canvasSize: CGSize
    let reduced: Bool

    @State private var strokeProgress: CGFloat = 0
    @State private var labelVisible = false
    @State private var pulsing = false

    private static let accentColor = Color(red: 1.0, green: 0.25, blue: 0.22)
    private static let glowColor = Color(red: 1.0, green: 0.44, blue: 0.18)

    var body: some View {
        let rect = item.localRect
        let expanded = item.annotation.style == .circle
            ? rect.insetBy(dx: -14, dy: -11)
            : rect.insetBy(dx: -6, dy: -6)
        let placeBelow = expanded.minY < 54
        let labelX = min(max(expanded.midX, 96), max(96, canvasSize.width - 96))
        let labelY = placeBelow
            ? min(canvasSize.height - 28, expanded.maxY + 26)
            : max(26, expanded.minY - 26)

        ZStack(alignment: .topLeading) {
            // 1. 一笔画手绘红圈或顺时针描边高亮框（鼠标完全穿透）
            Group {
                if item.annotation.style == .circle {
                    ZStack {
                        Ellipse()
                            .fill(Self.accentColor.opacity(labelVisible ? 0.08 : 0))
                        HandDrawnCircleShape()
                            .trim(from: 0, to: strokeProgress)
                            .stroke(
                                Self.accentColor,
                                style: StrokeStyle(lineWidth: 3.8, lineCap: .round, lineJoin: .round)
                            )
                        HandDrawnCircleShape()
                            .trim(from: 0, to: strokeProgress)
                            .stroke(
                                Color.white.opacity(0.65),
                                style: StrokeStyle(lineWidth: 1.0, lineCap: .round)
                            )
                            .padding(2)
                    }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Self.accentColor.opacity(labelVisible ? 0.08 : 0))
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .trim(from: 0, to: strokeProgress)
                            .stroke(
                                Self.accentColor,
                                style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round)
                            )
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .trim(from: 0, to: strokeProgress)
                            .stroke(Color.white.opacity(0.65), lineWidth: 1.0)
                            .padding(2)
                    }
                }
            }
            .shadow(color: Self.glowColor.opacity(pulsing ? 0.78 : 0.48), radius: pulsing ? 11 : 5)
            .frame(width: max(28, expanded.width), height: max(26, expanded.height))
            .scaleEffect(pulsing ? 1.018 : 1.0)
            .position(x: expanded.midX, y: expanded.midY)

            // 2. 带指向小箭头的标注指引气泡
            if !item.annotation.label.isEmpty || item.annotation.badge != nil {
                VStack(spacing: -1) {
                    if placeBelow {
                        CalloutPointerTriangle(pointingDown: false)
                            .fill(Self.accentColor)
                            .frame(width: 12, height: 6)
                    }
                    HStack(spacing: 6) {
                        if let badge = item.annotation.badge {
                            Text(badge)
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(Self.accentColor)
                                .frame(width: 18, height: 18)
                                .background(Color.white, in: Circle())
                        }
                        if !item.annotation.label.isEmpty {
                            Text(item.annotation.label)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(Self.accentColor)
                            .overlay(Capsule().stroke(Color.white.opacity(0.88), lineWidth: 1.2))
                    )
                    if !placeBelow {
                        CalloutPointerTriangle(pointingDown: true)
                            .fill(Self.accentColor)
                            .frame(width: 12, height: 6)
                    }
                }
                .shadow(color: .black.opacity(0.32), radius: 7, y: 2)
                .scaleEffect(labelVisible ? 1 : 0.86)
                .opacity(labelVisible ? 1 : 0)
                .position(x: labelX, y: labelY)
            }
        }
        .task {
            if reduced {
                strokeProgress = 1
                labelVisible = true
                return
            }
            withAnimation(.easeOut(duration: 0.36)) {
                strokeProgress = 1
            }
            try? await Task.sleep(for: .milliseconds(140))
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                labelVisible = true
            }
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}
