import Foundation
import CPMDiveCore
import CPMDivePlatform

/// 旧界面定位失效的具体原因（仅含结构化枚举，不含屏幕原文）。
public enum ScreenBindingInvalidation: String, Equatable, Hashable, Codable, Sendable {
    case appSwitched
    case windowTitleChanged
    case windowMovedOrResized
    case pageNavigated
    case modalDialogChanged
    case scaleChanged
    case targetMovedOutOfBounds
    case focusChanged
    case generationStale
}

/// 每次观察记录的界面身份锚点：将后续动作绑定到具体序号、应用、窗口、页面、焦点、缩放与目标范围。
public struct ScreenBindingAnchor: Equatable, Hashable, Sendable {
    public var generation: UInt64
    public var app: AppRef
    public var windowTitle: String?
    public var windowFrameInPoints: Rect?
    public var pageFingerprint: UInt64?
    public var focusedElement: ElementID?
    public var targetBounds: Rect?
    public var scale: Double
    public var hasModalDialog: Bool

    public init(
        generation: UInt64,
        app: AppRef,
        windowTitle: String? = nil,
        windowFrameInPoints: Rect? = nil,
        pageFingerprint: UInt64? = nil,
        focusedElement: ElementID? = nil,
        targetBounds: Rect? = nil,
        scale: Double = 1.0,
        hasModalDialog: Bool = false
    ) {
        self.generation = generation
        self.app = app
        self.windowTitle = windowTitle
        self.windowFrameInPoints = windowFrameInPoints
        self.pageFingerprint = pageFingerprint
        self.focusedElement = focusedElement
        self.targetBounds = targetBounds
        self.scale = scale > 0 && scale.isFinite ? scale : 1.0
        self.hasModalDialog = hasModalDialog
    }

    public static func isDialogElement(_ element: ScreenElement) -> Bool {
        element.rawRole == "AXDialog"
            || element.rawRole == "AXSheet"
            || element.subrole == "AXDialog"
            || element.subrole == "AXSheet"
            || element.subrole == "AXSystemDialog"
    }

    public static func from(
        observation: ObservationUpdate,
        targetBounds: Rect? = nil,
        scale: Double = 1.0
    ) -> ScreenBindingAnchor {
        let snapshot = observation.snapshot
        let hasDialog = snapshot.elements.contains(where: isDialogElement)
        return ScreenBindingAnchor(
            generation: observation.generation ?? 0,
            app: snapshot.app,
            windowTitle: snapshot.windowTitle,
            windowFrameInPoints: observation.imageFrameInPoints,
            pageFingerprint: snapshot.pageFingerprint,
            focusedElement: snapshot.focusedElement,
            targetBounds: targetBounds,
            scale: scale,
            hasModalDialog: hasDialog
        )
    }

    /// 核对旧锚点在当前界面是否仍有效：页面跳转、切窗、弹窗、移动或缩放变化均立即作废旧定位。
    public func invalidationReason(
        against current: ScreenBindingAnchor,
        requireSameFocus: Bool = false,
        frameTolerance: Double = 2.0
    ) -> ScreenBindingInvalidation? {
        if current.generation > 0 && generation > 0 && current.generation < generation {
            return .generationStale
        }
        if app.pid != current.app.pid {
            return .appSwitched
        }
        if let oldBundle = app.bundleID, let newBundle = current.app.bundleID, oldBundle != newBundle {
            return .appSwitched
        }
        if (windowTitle ?? "") != (current.windowTitle ?? "") {
            return .windowTitleChanged
        }
        if let oldPage = pageFingerprint, let newPage = current.pageFingerprint, oldPage != newPage {
            return .pageNavigated
        }
        if hasModalDialog != current.hasModalDialog {
            return .modalDialogChanged
        }
        if abs(scale - current.scale) > 0.01 {
            return .scaleChanged
        }
        if let oldFrame = windowFrameInPoints, let newFrame = current.windowFrameInPoints {
            let movedOrResized = abs(oldFrame.origin.x - newFrame.origin.x) > frameTolerance
                || abs(oldFrame.origin.y - newFrame.origin.y) > frameTolerance
                || abs(oldFrame.size.width - newFrame.size.width) > frameTolerance
                || abs(oldFrame.size.height - newFrame.size.height) > frameTolerance
            if movedOrResized {
                return .windowMovedOrResized
            }
        }
        if requireSameFocus && focusedElement != current.focusedElement {
            return .focusChanged
        }
        return nil
    }
}

/// 控件定位结果：优先按 AX 角色、名称与所在行/弹窗上下文定位，区分同名按钮并防止按钮重排误点。
public enum ControlLocateResult: Equatable, Sendable {
    case matched(ScreenElement)
    case ambiguous(candidates: [ElementID], reason: String)
    case notFound(reason: String)
}

/// 优先按 AX 树定位控件（支持同名按钮按所在行或弹窗区分，以及按钮重排后按上下文重新绑定）。
public enum ControlLocator: Sendable {
    public static func locate(
        role: ElementRole,
        name: String,
        contextHint: String? = nil,
        inDialog: Bool? = nil,
        in snapshot: AccessibilitySnapshot,
        previousMatch: (element: ScreenElement, snapshot: AccessibilitySnapshot)? = nil
    ) -> ControlLocateResult {
        let normalizedName = normalize(name)
        let candidates = snapshot.elements.filter { element in
            guard element.role == role else { return false }
            let labels = [element.title, element.label, element.placeholder, element.value].compactMap(normalize)
            return labels.contains(normalizedName)
        }
        guard !candidates.isEmpty else {
            return .notFound(reason: appText("Controle não encontrado.", "Control not found.", chinese: "当前界面未找到对应控件，已停止操作。"))
        }

        var filtered = candidates
        if let inDialog {
            let byDialog = filtered.filter { isElementInDialog($0, in: snapshot) == inDialog }
            if !byDialog.isEmpty { filtered = byDialog }
        }

        // 若有上下文提示（如所在行标题或弹窗文案），用容器子树文本精确区分同名按钮。
        if let contextHint, !normalize(contextHint).isEmpty {
            let hint = normalize(contextHint)
            let contextMatches = filtered.filter { containerText(for: $0, in: snapshot).contains(hint) }
            if contextMatches.count == 1 {
                return .matched(contextMatches[0])
            }
            if contextMatches.count > 1 {
                return .ambiguous(
                    candidates: contextMatches.map(\.id),
                    reason: appText("Vários botões iguais no mesmo contexto.", "Multiple matching buttons in the same context.", chinese: "同上下文中存在多个同名控件，无法唯一确定，已停止操作。")
                )
            }
            return .notFound(reason: appText("Contexto do controle mudou.", "Control context changed.", chinese: "目标所在行或弹窗上下文已变化，未找到匹配控件。"))
        }

        // 若提供了先前定位的控件，利用 TargetIdentity 核对是否仍属同一项（防按钮重排误点）。
        if let previousMatch {
            let sameItems = filtered.filter { candidate in
                TargetIdentity.isSameItem(previousMatch.element, on: previousMatch.snapshot, candidate, on: snapshot)
            }
            if sameItems.count == 1 {
                return .matched(sameItems[0])
            }
            if sameItems.isEmpty {
                return .notFound(reason: appText("O botão mudou de posição ou pertence a outro item.", "Button rearranged or now belongs to another item.", chinese: "按钮位置或所属条目已变化，旧定位已作废。"))
            }
            return .ambiguous(
                candidates: sameItems.map(\.id),
                reason: appText("Múltiplos alvos possíveis após mudança.", "Multiple candidates after layout change.", chinese: "界面重排后存在多个同名候选，已停止并需重新确认。")
            )
        }

        if filtered.count == 1 {
            return .matched(filtered[0])
        }
        return .ambiguous(
            candidates: filtered.map(\.id),
            reason: appText("Há botões com o mesmo nome; especifique a linha ou janela.", "Duplicate button names found; disambiguate by row or dialog.", chinese: "界面存在多个同名按钮，请按所在行或弹窗上下文区分后再操作。")
        )
    }

    private static func isElementInDialog(_ element: ScreenElement, in snapshot: AccessibilitySnapshot) -> Bool {
        let byID = Dictionary(uniqueKeysWithValues: snapshot.elements.map { ($0.id, $0) })
        var cursor: ElementID? = element.parent
        var hops = 0
        while let id = cursor, hops < 32, let parent = byID[id] {
            if ScreenBindingAnchor.isDialogElement(parent) {
                return true
            }
            cursor = parent.parent
            hops += 1
        }
        return false
    }

    private static func containerText(for element: ScreenElement, in snapshot: AccessibilitySnapshot) -> String {
        let byID = Dictionary(uniqueKeysWithValues: snapshot.elements.map { ($0.id, $0) })
        var containerID: ElementID? = element.parent
        var cursor: ElementID? = element.parent
        var hops = 0
        while let id = cursor, hops < 32, let parent = byID[id] {
            let isDialog = ScreenBindingAnchor.isDialogElement(parent)
            if parent.role == .row || parent.role == .group || isDialog {
                containerID = parent.id
                if parent.role == .row || isDialog { break }
            }
            cursor = parent.parent
            hops += 1
        }
        guard let containerID else { return "" }
        // 收集该行/弹窗容器下所有同属元素的可见文本。
        var texts: [String] = []
        if let container = byID[containerID] {
            texts.append(contentsOf: [container.title, container.label, container.value].compactMap(normalize))
        }
        for el in snapshot.elements where el.id != element.id && isDescendant(el, of: containerID, byID: byID) {
            texts.append(contentsOf: [el.title, el.label, el.value].compactMap(normalize))
        }
        return texts.joined(separator: " ")
    }

    private static func isDescendant(_ element: ScreenElement, of ancestor: ElementID, byID: [ElementID: ScreenElement]) -> Bool {
        var cursor = element.parent
        var hops = 0
        while let id = cursor, hops < 32 {
            if id == ancestor { return true }
            cursor = byID[id]?.parent
            hops += 1
        }
        return false
    }

    private static func normalize(_ text: String?) -> String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// 看图定位点击前重验结果：任一身份不确定均停止并给出清晰中文说明，绝不盲点或复用旧坐标。
public enum VisionClickVerification: Equatable, Sendable {
    case allowed(Point)
    case invalidated(reason: ScreenBindingInvalidation, message: String)
    case uncertain(message: String)
}

/// AX 缺失时的看图坐标换算与点击前重新命中检查（支持 Retina 缩放、第二屏幕负坐标原点与窗口移动失效）。
public enum VisionPointMapper: Sendable {
    /// 将当前窗口截图中的像素坐标换算为全局屏幕点坐标（支持多屏原点偏移与显示器缩放）。
    public static func mapPixelToGlobalPoint(
        pixelX: Double,
        pixelY: Double,
        imagePixelWidth: Int,
        imagePixelHeight: Int,
        windowFrameInPoints: Rect,
        displayScale: Double
    ) -> Point? {
        guard pixelX.isFinite, pixelY.isFinite,
              imagePixelWidth > 0, imagePixelHeight > 0,
              displayScale.isFinite, displayScale > 0,
              windowFrameInPoints.size.width > 0, windowFrameInPoints.size.height > 0,
              pixelX >= 0, pixelY >= 0,
              pixelX <= Double(imagePixelWidth), pixelY <= Double(imagePixelHeight) else {
            return nil
        }
        // 按图像实际像素宽高与窗口点尺寸的比例换算，同时兼容 Retina scale 与缩略图采样尺寸。
        let scaleX = Double(imagePixelWidth) / windowFrameInPoints.size.width
        let scaleY = Double(imagePixelHeight) / windowFrameInPoints.size.height
        guard scaleX > 0, scaleY > 0 else { return nil }
        let globalX = windowFrameInPoints.origin.x + (pixelX / scaleX)
        let globalY = windowFrameInPoints.origin.y + (pixelY / scaleY)
        guard globalX.isFinite, globalY.isFinite else { return nil }
        return Point(x: globalX, y: globalY)
    }

    /// 点击前核验：窗口未移动/未切窗/未弹窗/未缩放变化 + 坐标仍在当前窗口内 + 重新命中检查身份一致。
    public static func verifyBeforeClick(
        plannedBinding: ScreenBindingAnchor,
        currentBinding: ScreenBindingAnchor,
        mappedPoint: Point,
        hitTestElement: ScreenElement?,
        expectedElement: ScreenElement? = nil
    ) -> VisionClickVerification {
        if let invalid = plannedBinding.invalidationReason(against: currentBinding) {
            return .invalidated(
                reason: invalid,
                message: appText(
                    "A janela ou tela mudou (\(invalid.rawValue)); clique cancelado para não usar coordenadas antigas.",
                    "Window or screen changed (\(invalid.rawValue)); aborted without reusing stale coordinates.",
                    chinese: "当前窗口或页面状态已变化（\(invalid.rawValue)），旧坐标已作废，已停止点击并需重新定位。"
                )
            )
        }
        if let currentFrame = currentBinding.windowFrameInPoints, !currentFrame.contains(mappedPoint) {
            return .invalidated(
                reason: .targetMovedOutOfBounds,
                message: appText(
                    "O ponto ficou fora da janela atual.",
                    "Mapped click point falls outside the current window.",
                    chinese: "换算后的点击坐标已超出当前窗口范围，已停止点击。"
                )
            )
        }
        guard let hit = hitTestElement else {
            return .uncertain(
                message: appText(
                    "Não foi possível confirmar o controle sob o ponto de clique.",
                    "Could not verify the control under the click point.",
                    chinese: "点击前命中检查未能确认目标控件身份，已停止操作。"
                )
            )
        }
        // 命中元素必须属于当前绑定应用，绝不跨窗误点。
        if let hitApp = hit.app {
            if hitApp.pid != currentBinding.app.pid {
                return .uncertain(
                    message: appText(
                        "Outro aplicativo está sob o ponto de clique.",
                        "Another application is under the click point.",
                        chinese: "命中检查发现光标下已切换为其他应用，已停止点击。"
                    )
                )
            }
        }
        // 绝不盲点密码框。
        if hit.subrole == "AXSecureTextField" || hit.rawRole == "AXSecureTextField" {
            return .uncertain(
                message: appText(
                    "Campo de senha detectado sob o ponto.",
                    "Password field detected under click point.",
                    chinese: "命中检查发现目标为密码输入框，已停止点击。"
                )
            )
        }
        // 若已知预期元素身份，必须通过 ElementIdentity 校验（防按钮重排后点错按钮）。
        if let expectedElement, let mismatch = ElementIdentity.mismatch(approved: expectedElement, live: hit) {
            return .uncertain(
                message: appText(
                    "O elemento sob o ponto mudou (\(mismatch)).",
                    "Element under click point changed (\(mismatch)).",
                    chinese: "点击前重新命中检查发现目标控件属性不一致（\(mismatch)），已停止操作。"
                )
            )
        }
        return .allowed(mappedPoint)
    }
}
