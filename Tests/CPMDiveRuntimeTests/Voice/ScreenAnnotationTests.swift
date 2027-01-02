import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
@testable import CPMDiveRuntime

private struct StubAnnotationGenerator: GeneratorProvider {
    let id = ProviderID(rawValue: "stub-vision")
    let kind: ProviderKind = .generator
    let displayName = "Stub Vision"
    let capabilities: Set<Capability>
    let reply: String

    func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
        let reply = self.reply
        return AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(reply))
            continuation.yield(.finished(GenerationUsage(model: "stub", total: .zero)))
            continuation.finish()
        }
    }
}

@Suite("Screen annotation tool and dual-track locator")
struct ScreenAnnotationTests {
    private static let display = Rect(x: 0, y: 0, width: 1440, height: 900)
    private static let app = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 99)

    private static func sampleSnapshot() -> AccessibilitySnapshot {
        let elements: [ScreenElement] = [
            ScreenElement(
                id: ElementID(rawValue: "w0"),
                role: .window,
                rawRole: "AXWindow",
                title: "报销申请",
                frame: Rect(x: 0, y: 24, width: 1440, height: 876),
                app: app
            ),
            ScreenElement(
                id: ElementID(rawValue: "e1"),
                role: .textField,
                rawRole: "AXTextField",
                title: "发票抬头",
                placeholder: "请输入公司名称",
                frame: Rect(x: 240, y: 180, width: 320, height: 34),
                app: app
            ),
            ScreenElement(
                id: ElementID(rawValue: "e2"),
                role: .textField,
                rawRole: "AXTextField",
                title: "纳税人识别号",
                placeholder: "请输入税号",
                frame: Rect(x: 240, y: 240, width: 320, height: 34),
                app: app
            ),
            ScreenElement(
                id: ElementID(rawValue: "e3"),
                role: .textField,
                rawRole: "AXSecureTextField",
                title: "支付密码",
                frame: Rect(x: 240, y: 300, width: 320, height: 34),
                app: app
            ),
            ScreenElement(
                id: ElementID(rawValue: "e4"),
                role: .button,
                rawRole: "AXButton",
                title: "提交申请",
                frame: Rect(x: 460, y: 380, width: 100, height: 36),
                app: app
            ),
        ]
        return AccessibilitySnapshot(
            app: app,
            windowTitle: "报销申请",
            elements: elements,
            capturedAt: Date(),
            truncated: false,
            focusedElement: nil
        )
    }

    @Test func parsesBothArrayAndFlatArgumentsAndClearAction() throws {
        let clear = try #require(MiniCPMDesktopTools.parseScreenAnnotation(from: #"{"action":"clear"}"#))
        #expect(clear.action == .clear && clear.items.isEmpty)

        let flat = try #require(MiniCPMDesktopTools.parseScreenAnnotation(
            from: #"{"target":"提交按钮","label":"点这里提交","style":"circle","box":[400,500,550,560]}"#
        ))
        #expect(flat.action == .show)
        #expect(flat.items.count == 1)
        #expect(flat.items[0].style == .circle)
        #expect(flat.items[0].label == "点这里提交")
        #expect(flat.items[0].normalizedBox?.x1 == 400)

        let multi = try #require(MiniCPMDesktopTools.parseScreenAnnotation(
            from: #"{"action":"show","goal":"调整显示器亮度","step":1,"items":[{"target":"发票抬头","label":"填这里","style":"box"},{"target":"提交申请","label":"点这里","style":"circle"}]}"#
        ))
        #expect(multi.items.count == 2)
        #expect(multi.goal == "调整显示器亮度")
        #expect(multi.step == 1)
        #expect(multi.items[0].style == .box)
        #expect(multi.items[1].style == .circle)

        let finished = try #require(MiniCPMDesktopTools.parseScreenAnnotation(from: #"{"action":"finish"}"#))
        #expect(finished.action == .finish)
    }

    @Test func locatesExactAXControlsWithoutCallingExternalModel() async {
        let items = [
            ScreenAnnotationRequest.Item(target: "发票抬头", label: "填这里", style: .box),
            ScreenAnnotationRequest.Item(target: "提交申请", label: "点这里提交", style: .circle),
        ]
        let result = await ScreenAnnotationLocator.resolve(
            items: items,
            snapshot: Self.sampleSnapshot(),
            displayFrame: Self.display
        )

        #expect(!result.usedModel)
        #expect(result.annotations.count == 2)
        #expect(result.annotations[0].rect == Rect(x: 240, y: 180, width: 320, height: 34))
        #expect(result.annotations[0].label == "填这里")
        #expect(result.annotations[0].badge == "1")
        #expect(result.annotations[0].source == "ax")
        #expect(result.annotations[1].rect == Rect(x: 460, y: 380, width: 100, height: 36))
        #expect(result.annotations[1].style == .circle)
        #expect(result.annotations[1].badge == "2")
    }

    @Test func batchExtractsVisibleFormFieldsExcludingSecureFields() async {
        let items = [
            ScreenAnnotationRequest.Item(target: "这里哪些地方需要填内容", label: "填这里", style: .box),
        ]
        let result = await ScreenAnnotationLocator.resolve(
            items: items,
            snapshot: Self.sampleSnapshot(),
            displayFrame: Self.display
        )

        // 应标出 2 个普通输入框，自动排除 AXSecureTextField（支付密码）。
        #expect(result.annotations.count == 2)
        #expect(result.annotations[0].rect.minY == 180)
        #expect(result.annotations[0].label == "填：发票抬头")
        #expect(result.annotations[1].rect.minY == 240)
        #expect(result.annotations[1].label == "填：纳税人识别号")
    }

    @Test func fallsBackToVisionModelAndRealtimeNormalizedBoxWhenAXIsEmpty() async {
        let emptySnapshot = AccessibilitySnapshot(
            app: Self.app, windowTitle: nil, elements: [], capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let visionModel = StubAnnotationGenerator(
            capabilities: [.textInput, .imageInput, .textGeneration],
            reply: #"[{"box":[100,200,300,260],"label":"点这里搜索","style":"circle"}]"#
        )
        let visionResult = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "网易云音乐搜索框", label: "搜索", style: .circle)],
            snapshot: emptySnapshot,
            displayFrame: Self.display,
            generator: visionModel
        )
        #expect(visionResult.usedModel)
        #expect(visionResult.annotations.count == 1)
        #expect(visionResult.annotations[0].source == "vision")
        #expect(visionResult.annotations[0].rect == Rect(x: 144, y: 180, width: 288, height: 54))

        // 无外部模型时，直接用实时模型随调用附带的归一化坐标框兜底。
        let fallbackBox = NormalizedScreenBox(x1: 500, y1: 500, x2: 600, y2: 550)
        let fallbackResult = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "自绘按钮", label: "点这里", style: .circle, normalizedBox: fallbackBox)],
            snapshot: emptySnapshot,
            displayFrame: Self.display
        )
        #expect(!fallbackResult.usedModel)
        #expect(fallbackResult.annotations.count == 1)
        #expect(fallbackResult.annotations[0].source == "fallback_box")
        #expect(fallbackResult.annotations[0].rect == Rect(x: 720, y: 450, width: 144, height: 45))
    }

    @Test func toolExecutorDispatchesAnnotateScreenAndRejectsInvalidArgs() async {
        final class Box: @unchecked Sendable { var last: ScreenAnnotationRequest? }
        let recorded = Box()
        let executor = MiniCPMDesktopToolExecutor(
            atomic: .init(annotateScreen: { request in
                recorded.last = request
                return MiniCPMDesktopTools.encodeJSON(["status": "done", "count": request.items.count])
            }),
            runRequest: { _ in #"{"status":"done"}"# }
        )

        let ok = await executor.execute(MiniCPMToolCall(
            id: "a1",
            name: MiniCPMDesktopTools.annotateScreen,
            argumentsJSON: #"{"action":"show","items":[{"target":"提交","label":"点这里","style":"circle"}]}"#
        ))
        #expect(ok.contains("\"status\":\"done\""))
        #expect(recorded.last?.items.first?.target == "提交")

        let bad = await executor.execute(MiniCPMToolCall(
            id: "a2",
            name: MiniCPMDesktopTools.annotateScreen,
            argumentsJSON: #"{}"#
        ))
        #expect(bad.contains("\"status\":\"error\""))
    }

    @Test func locatesNativeSettingsAndDesktopItemsViaOCRWithChineseSynonyms() async {
        let emptySnapshot = AccessibilitySnapshot(
            app: Self.app, windowTitle: "系统设置", elements: [], capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let dummyFrame = ScreenFrame(
            id: 1,
            display: DisplayID(rawValue: 1),
            capturedAt: Date(),
            frameInPoints: Self.display,
            scale: 2,
            image: ImagePayload(data: Data([0xFF, 0xD8]), mimeType: "image/jpeg", pixelWidth: 1440, pixelHeight: 900)
        )
        let ocrItems = [
            ScreenTextObservation(id: "ocr0", text: "教我一下如何调整显示器亮度并把存储空间圈出来", frame: Rect(x: 316, y: 145, width: 731, height: 26)),
            ScreenTextObservation(id: "ocr1", text: "关于本机", frame: Rect(x: 420, y: 180, width: 80, height: 22)),
            ScreenTextObservation(id: "ocr2", text: "储存空间", frame: Rect(x: 420, y: 240, width: 80, height: 22)),
            ScreenTextObservation(id: "ocr3", text: "智能", frame: Rect(x: 1260, y: 140, width: 42, height: 18)),
        ]

        // 口语“存储空间”精准匹配系统设置里的“储存空间”，且零外部模型调用。
        let storageResult = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "存储空间", label: "储存空间", style: .circle)],
            snapshot: emptySnapshot,
            displayFrame: Self.display,
            captureFrame: { dummyFrame },
            recognizeText: { _ in ocrItems }
        )
        #expect(!storageResult.usedModel)
        #expect(storageResult.annotations.count == 1)
        #expect(storageResult.annotations[0].source == "ocr")
        #expect(storageResult.annotations[0].rect.contains(Point(x: 460, y: 251)))

        // 桌面文件/文件夹“智能”同样直接由 OCR 像素级命中。
        let desktopResult = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "智能文件夹", label: "在这里", style: .circle)],
            snapshot: emptySnapshot,
            displayFrame: Self.display,
            captureFrame: { dummyFrame },
            recognizeText: { _ in ocrItems }
        )
        #expect(desktopResult.annotations.count == 1)
        #expect(desktopResult.annotations[0].source == "ocr")
        #expect(desktopResult.annotations[0].rect.contains(Point(x: 1280, y: 149)))
    }

    @Test func parsesOCRAnchorIDExplicitRectObjectAndTransposedGeminiBox2D() {
        let ocr = ScreenTextObservation(id: "ocr7", text: "储存空间", frame: Rect(x: 500, y: 300, width: 88, height: 24))
        let requested = [ScreenAnnotationRequest.Item(target: "磁盘剩余", label: "看这里", style: .circle)]

        let fromOCRID = ScreenAnnotationLocator.parseModelAnnotations(
            #"[{"id":"ocr7","label":"储存空间","style":"circle"}]"#,
            requested: requested,
            byAXID: [:],
            byOCRID: ["ocr7": ocr],
            displayFrame: Self.display
        ).compactMap { $0 }
        #expect(fromOCRID.count == 1)
        #expect(fromOCRID[0].source == "ocr+model")
        #expect(fromOCRID[0].rect.contains(Point(x: 544, y: 312)))

        // 显式命名字段 left/top/right/bottom：绝不颠倒 X/Y。
        let fromExplicit = ScreenAnnotationLocator.parseModelAnnotations(
            #"[{"rect":{"left":200,"top":100,"right":400,"bottom":200},"label":"区域","style":"box"}]"#,
            requested: requested,
            byAXID: [:],
            displayFrame: Self.display
        ).compactMap { $0 }
        #expect(fromExplicit.count == 1)
        #expect(fromExplicit[0].rect == Rect(x: 288, y: 90, width: 288, height: 90))

        // Gemini 原生 box_2d = [ymin, xmin, ymax, xmax]：正确转置为 X=[200,400], Y=[100,200]。
        let fromGemini = ScreenAnnotationLocator.parseModelAnnotations(
            #"[{"box_2d":[100,200,200,400],"label":"区域","style":"circle"}]"#,
            requested: requested,
            byAXID: [:],
            displayFrame: Self.display
        ).compactMap { $0 }
        #expect(fromGemini.count == 1)
        #expect(fromGemini[0].rect == Rect(x: 288, y: 90, width: 288, height: 90))
    }

    @Test func locatesControlCenterAndDockIconsExactlyViaExtraSystemElements() async {
        let ccApp = AppRef(bundleID: "com.apple.controlcenter", name: "控制中心", pid: 50)
        let dockApp = AppRef(bundleID: "com.apple.dock", name: "Dock", pid: 51)
        let systemElements = [
            ScreenElement(
                id: ElementID(rawValue: "sys1"),
                role: .button,
                rawRole: "AXMenuBarItem",
                label: "控制中心",
                frame: Rect(x: 1348, y: 0, width: 28, height: 24),
                app: ccApp
            ),
            ScreenElement(
                id: ElementID(rawValue: "sys2"),
                role: .slider,
                rawRole: "AXSlider",
                label: "显示器",
                frame: Rect(x: 1120, y: 210, width: 260, height: 24),
                app: ccApp
            ),
            ScreenElement(
                id: ElementID(rawValue: "sys3"),
                role: .button,
                rawRole: "AXDockItem",
                title: "系统设置",
                frame: Rect(x: 700, y: 842, width: 48, height: 48),
                app: dockApp
            ),
        ]

        let ccResult = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "控制中心", label: "点这里打开控制中心", style: .circle)],
            snapshot: nil,
            extraElements: systemElements,
            displayFrame: Self.display
        )
        #expect(!ccResult.usedModel)
        #expect(ccResult.annotations.count == 1)
        #expect(ccResult.annotations[0].source == "ax")
        #expect(ccResult.annotations[0].rect == Rect(x: 1348, y: 0, width: 28, height: 24))

        let brightnessResult = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "亮度滑块", label: "拖动调亮度", style: .box)],
            snapshot: nil,
            extraElements: systemElements,
            displayFrame: Self.display
        )
        #expect(brightnessResult.annotations.count == 1)
        #expect(brightnessResult.annotations[0].source == "ax")
        #expect(brightnessResult.annotations[0].rect == Rect(x: 1120, y: 210, width: 260, height: 24))

        // 聊天侧边栏里的同名按钮（非 slider 角色）绝不可被“亮度滑块”误命中。
        let sidebarChatItem = ScreenElement(
            id: ElementID(rawValue: "c1"),
            role: .button,
            rawRole: "AXButton",
            title: "调整显示器亮度",
            frame: Rect(x: 8, y: 409, width: 240, height: 32),
            app: Self.app
        )
        let noFalsePositive = await ScreenAnnotationLocator.resolve(
            items: [ScreenAnnotationRequest.Item(target: "亮度滑块", label: "调亮度", style: .box)],
            snapshot: AccessibilitySnapshot(app: Self.app, windowTitle: "Chat", elements: [sidebarChatItem], capturedAt: Date(), truncated: false, focusedElement: nil),
            displayFrame: Self.display
        )
        #expect(noFalsePositive.annotations.isEmpty)
    }
}
