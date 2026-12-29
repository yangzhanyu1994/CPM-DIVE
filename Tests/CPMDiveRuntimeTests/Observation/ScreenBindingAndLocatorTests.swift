import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
@testable import CPMDiveRuntime

@Suite("ScreenBindingAndLocator")
struct ScreenBindingAndLocatorTests {
    private let browser = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 801)
    private let finder = AppRef(bundleID: "com.apple.finder", name: "Finder", pid: 802)

    private func el(
        _ id: String,
        role: ElementRole,
        title: String? = nil,
        label: String? = nil,
        value: String? = nil,
        parent: String? = nil,
        frame: Rect? = nil,
        subrole: String? = nil,
        app: AppRef? = nil
    ) -> ScreenElement {
        ScreenElement(
            id: ElementID(rawValue: id),
            role: role,
            rawRole: subrole == "AXDialog" ? "AXDialog" : role == .button ? "AXButton" : role == .row ? "AXRow" : "AXStaticText",
            subrole: subrole,
            title: title,
            label: label,
            value: value,
            frame: frame,
            isEnabled: true,
            isFocused: false,
            isSelected: false,
            actions: role == .button ? ["AXPress"] : [],
            parent: parent.map { ElementID(rawValue: $0) },
            depth: parent == nil ? 0 : 1,
            app: app ?? browser
        )
    }

    @Test func bindingAnchorInvalidatesOnPageNavWindowSwitchDialogMoveAndScaleChange() {
        let snap1 = AccessibilitySnapshot(
            app: browser,
            windowTitle: "X7 支持页",
            elements: [el("e1", role: .button, title: "下载", frame: Rect(origin: Point(x: 200, y: 300), size: Size(width: 80, height: 32)))],
            capturedAt: Date(),
            truncated: false,
            focusedElement: ElementID(rawValue: "e1"),
            pageFingerprint: 1111
        )
        let obs1 = ObservationUpdate(
            snapshot: snap1,
            generation: 5,
            imageFrameInPoints: Rect(origin: Point(x: 100, y: 100), size: Size(width: 1200, height: 800))
        )
        let anchor1 = obs1.bindingAnchor(scale: 2.0)

        // 相同界面保持有效。
        #expect(anchor1.invalidationReason(against: anchor1) == nil)

        // 1. 切换应用/窗口 -> appSwitched。
        let finderAnchor = ScreenBindingAnchor(generation: 6, app: finder, windowTitle: "桌面", windowFrameInPoints: anchor1.windowFrameInPoints, scale: 2.0)
        #expect(anchor1.invalidationReason(against: finderAnchor) == .appSwitched)

        // 2. 页面跳转 -> pageNavigated。
        var navAnchor = anchor1
        navAnchor.generation = 6
        navAnchor.pageFingerprint = 2222
        #expect(anchor1.invalidationReason(against: navAnchor) == .pageNavigated)

        // 3. 弹出对话框 -> modalDialogChanged。
        var dialogAnchor = anchor1
        dialogAnchor.generation = 6
        dialogAnchor.hasModalDialog = true
        #expect(anchor1.invalidationReason(against: dialogAnchor) == .modalDialogChanged)

        // 4. 窗口移动 -> windowMovedOrResized。
        var movedAnchor = anchor1
        movedAnchor.generation = 6
        movedAnchor.windowFrameInPoints = Rect(origin: Point(x: 260, y: 140), size: Size(width: 1200, height: 800))
        #expect(anchor1.invalidationReason(against: movedAnchor) == .windowMovedOrResized)

        // 5. 缩放变化（移到外接非 Retina 屏）-> scaleChanged。
        var scaledAnchor = anchor1
        scaledAnchor.generation = 6
        scaledAnchor.scale = 1.0
        #expect(anchor1.invalidationReason(against: scaledAnchor) == .scaleChanged)
    }

    @Test func controlLocatorDisambiguatesDuplicateButtonsByRowOrDialogAndRejectsRearrangedButton() {
        // 两个同名“下载”按钮：分别位于“中文版 v2.1”行与“English v2.1”行。
        let rowZH = el("row1", role: .row, frame: Rect(origin: Point(x: 100, y: 200), size: Size(width: 600, height: 44)))
        let textZH = el("t1", role: .staticText, title: "X7 中文版 v2.1", parent: "row1")
        let btnZH = el("b1", role: .button, title: "下载", parent: "row1", frame: Rect(origin: Point(x: 600, y: 206), size: Size(width: 80, height: 32)))

        let rowEN = el("row2", role: .row, frame: Rect(origin: Point(x: 100, y: 260), size: Size(width: 600, height: 44)))
        let textEN = el("t2", role: .staticText, title: "X7 English v2.1", parent: "row2")
        let btnEN = el("b2", role: .button, title: "下载", parent: "row2", frame: Rect(origin: Point(x: 600, y: 266), size: Size(width: 80, height: 32)))

        let dialog = el("dlg1", role: .window, title: "另存为", subrole: "AXDialog")
        let btnDialog = el("b3", role: .button, title: "下载", parent: "dlg1", frame: Rect(origin: Point(x: 420, y: 380), size: Size(width: 80, height: 32)))

        let snap = AccessibilitySnapshot(
            app: browser,
            windowTitle: "支持页",
            elements: [rowZH, textZH, btnZH, rowEN, textEN, btnEN, dialog, btnDialog],
            capturedAt: Date(),
            truncated: false
        )

        // 不带上下文时同名按钮返回 ambiguous，绝不盲点。
        if case let .ambiguous(ids, _) = ControlLocator.locate(role: .button, name: "下载", in: snap) {
            #expect(ids.count == 3)
        } else {
            Issue.record("Expected ambiguous for duplicate Download buttons without context")
        }

        // 按所在行上下文区分，精准命中中文版按钮 b1。
        let zhMatch = ControlLocator.locate(role: .button, name: "下载", contextHint: "中文版", in: snap)
        #expect(zhMatch == .matched(btnZH))

        // 按弹窗区分，精准命中对话框里的按钮 b3。
        let dlgMatch = ControlLocator.locate(role: .button, name: "下载", inDialog: true, in: snap)
        #expect(dlgMatch == .matched(btnDialog))

        // 按钮重排：原 b1 位置 (600, 206) 换成了 English 行按钮，旧位置绝不复用。
        let rearrangedSnap = AccessibilitySnapshot(
            app: browser,
            windowTitle: "支持页",
            elements: [
                rowEN, textEN,
                el("b1_new", role: .button, title: "下载", parent: "row2", frame: Rect(origin: Point(x: 600, y: 206), size: Size(width: 80, height: 32))),
            ],
            capturedAt: Date(),
            truncated: false
        )
        let afterRearrange = ControlLocator.locate(
            role: .button,
            name: "下载",
            in: rearrangedSnap,
            previousMatch: (element: btnZH, snapshot: snap)
        )
        if case .notFound = afterRearrange {
            // expected: 原中文版行已不在，不能误点顶上来的英文版按钮
        } else {
            Issue.record("Expected notFound when another row shifted into old button frame, got \(afterRearrange)")
        }
    }

    @Test func visionPointMapperHandlesSecondDisplayScaleAndHitTestRecheck() throws {
        // 第二块副屏位于主屏左侧：负原点 (-1440, 120)，窗口 800x600 点，Retina 2x 截图 1600x1200 像素。
        let secondDisplayWindow = Rect(origin: Point(x: -1440, y: 120), size: Size(width: 800, height: 600))
        let mapped = try #require(VisionPointMapper.mapPixelToGlobalPoint(
            pixelX: 800,
            pixelY: 300,
            imagePixelWidth: 1600,
            imagePixelHeight: 1200,
            windowFrameInPoints: secondDisplayWindow,
            displayScale: 2.0
        ))
        #expect(mapped == Point(x: -1040, y: 270))

        let targetBtn = el("e10", role: .button, title: "下载中文版", frame: Rect(origin: Point(x: -1080, y: 254), size: Size(width: 80, height: 32)))
        let binding = ScreenBindingAnchor(
            generation: 10,
            app: browser,
            windowTitle: "支持页",
            windowFrameInPoints: secondDisplayWindow,
            pageFingerprint: 3333,
            scale: 2.0
        )

        // 1. 一切一致且命中检查通过 -> 允许点击换算后的第二屏点坐标。
        let ok = VisionPointMapper.verifyBeforeClick(
            plannedBinding: binding,
            currentBinding: binding,
            mappedPoint: mapped,
            hitTestElement: targetBtn,
            expectedElement: targetBtn
        )
        #expect(ok == .allowed(mapped))

        // 2. 窗口发生移动 -> 拒绝复用旧坐标。
        var moved = binding
        moved.generation = 11
        moved.windowFrameInPoints = Rect(origin: Point(x: -1200, y: 120), size: Size(width: 800, height: 600))
        if case let .invalidated(reason, _) = VisionPointMapper.verifyBeforeClick(
            plannedBinding: binding, currentBinding: moved, mappedPoint: mapped, hitTestElement: targetBtn, expectedElement: targetBtn
        ) {
            #expect(reason == .windowMovedOrResized)
        } else {
            Issue.record("Expected invalidated on window move")
        }

        // 3. 按钮重排：该坐标命中检查变成另一个按钮 -> 返回 uncertain 停止说明，绝不盲点。
        let wrongBtn = el("e11", role: .button, title: "删除", frame: targetBtn.frame)
        if case let .uncertain(msg) = VisionPointMapper.verifyBeforeClick(
            plannedBinding: binding, currentBinding: binding, mappedPoint: mapped, hitTestElement: wrongBtn, expectedElement: targetBtn
        ) {
            #expect(msg.contains("不一致") || msg.contains("changed") || msg.contains("mudou"))
        } else {
            Issue.record("Expected uncertain when hit-test button title differs")
        }

        // 4. 命中检查为空（身份不确定）-> 返回 uncertain 停止说明。
        if case .uncertain = VisionPointMapper.verifyBeforeClick(
            plannedBinding: binding, currentBinding: binding, mappedPoint: mapped, hitTestElement: nil, expectedElement: targetBtn
        ) {
            // expected
        } else {
            Issue.record("Expected uncertain when hitTestElement is nil")
        }
    }
}
