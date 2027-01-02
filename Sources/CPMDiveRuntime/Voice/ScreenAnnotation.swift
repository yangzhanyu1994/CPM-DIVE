import Foundation
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders

/// 屏幕视觉标注的框选样式：高亮方框或醒目椭圆红圈。
public enum ScreenAnnotationStyle: String, Hashable, Codable, Sendable {
    case box
    case circle
}

/// 屏幕 OCR 识别出的单条文字及其像素级全局屏幕逻辑矩形（原点左上）。
public struct ScreenTextObservation: Hashable, Codable, Sendable {
    public var id: String
    public var text: String
    public var frame: Rect

    public init(id: String, text: String, frame: Rect) {
        self.id = id
        self.text = text
        self.frame = frame
    }
}

/// 归一化屏幕边界框（0...1000 坐标系，原点在目标显示器左上角；x1/x2 水平，y1/y2 垂直）。
public struct NormalizedScreenBox: Hashable, Codable, Sendable {
    public var x1: Double
    public var y1: Double
    public var x2: Double
    public var y2: Double

    public init?(x1: Double, y1: Double, x2: Double, y2: Double) {
        guard x1.isFinite, y1.isFinite, x2.isFinite, y2.isFinite else { return nil }
        let loX = max(0, min(1000, min(x1, x2)))
        let hiX = max(0, min(1000, max(x1, x2)))
        let loY = max(0, min(1000, min(y1, y2)))
        let hiY = max(0, min(1000, max(y1, y2)))
        guard hiX - loX >= 4, hiY - loY >= 4 else { return nil }
        self.x1 = loX
        self.y1 = loY
        self.x2 = hiX
        self.y2 = hiY
    }

    /// 换算到全局屏幕逻辑坐标（左上原点），并保证最小可读尺寸。
    public func toScreenRect(in displayFrame: Rect) -> Rect {
        let rawX = displayFrame.minX + (x1 / 1000.0) * displayFrame.size.width
        let rawY = displayFrame.minY + (y1 / 1000.0) * displayFrame.size.height
        let rawW = ((x2 - x1) / 1000.0) * displayFrame.size.width
        let rawH = ((y2 - y1) / 1000.0) * displayFrame.size.height
        let width = max(28, min(displayFrame.size.width, rawW))
        let height = max(24, min(displayFrame.size.height, rawH))
        let clampedX = max(displayFrame.minX, min(displayFrame.maxX - width, rawX))
        let clampedY = max(displayFrame.minY, min(displayFrame.maxY - height, rawY))
        return Rect(x: clampedX, y: clampedY, width: width, height: height)
    }
}

/// 一条已定位完成的屏幕高亮标注指引（纯视觉展示，不拦截鼠键）。
public struct ScreenAnnotation: Hashable, Codable, Sendable, Identifiable {
    public var id: UUID
    /// 全局屏幕逻辑坐标（左上原点，与 `ScreenElement.frame` 一致）。
    public var rect: Rect
    /// 面向用户的简短指引文案，如「填这里」「点这里提交」。
    public var label: String
    public var style: ScreenAnnotationStyle
    /// 多点指引时的序号徽章（如 `"1"`、`"2"`）。
    public var badge: String?
    /// 命中的定位来源（`"ax"` / `"ocr"` / `"ax+model"` / `"ocr+model"` / `"vision"` / `"fallback_box"`）。
    public var source: String

    public init(
        id: UUID = UUID(),
        rect: Rect,
        label: String,
        style: ScreenAnnotationStyle = .box,
        badge: String? = nil,
        source: String = "ax"
    ) {
        self.id = id
        self.rect = rect
        self.label = label
        self.style = style
        self.badge = badge
        self.source = source
    }
}

/// MiniCPM-o 5.5 发起的屏幕标注工具请求（支持显示 1–5 个标注、清除或结束分步教学）。
public struct ScreenAnnotationRequest: Hashable, Codable, Sendable {
    public enum Action: String, Hashable, Codable, Sendable {
        case show
        case clear
        case finish
    }

    public struct Item: Hashable, Codable, Sendable {
        public var target: String
        public var label: String
        public var style: ScreenAnnotationStyle
        public var normalizedBox: NormalizedScreenBox?

        public init(
            target: String,
            label: String,
            style: ScreenAnnotationStyle = .box,
            normalizedBox: NormalizedScreenBox? = nil
        ) {
            self.target = target
            self.label = label
            self.style = style
            self.normalizedBox = normalizedBox
        }
    }

    public var action: Action
    public var items: [Item]
    /// 分步教学总目标（非空时客户端启用自动续步监听，用户点完后自动推新画面给模型继续第 N+1 步）。
    public var goal: String?
    /// 当前分步教学步骤序号（从 1 开始）。
    public var step: Int?

    public init(action: Action, items: [Item] = [], goal: String? = nil, step: Int? = nil) {
        self.action = action
        self.items = items
        self.goal = goal
        self.step = step
    }
}

/// 三锚点屏幕标注定位器：
/// 1. AX 控件树精确匹配（零延迟，像素级准确，含“所有需填写字段”表单批量识别与近字容错）；
/// 2. 本机 Vision OCR 全屏文字精准定位（~100ms，覆盖系统设置深层行、桌面图标、菜单、自绘 UI）；
/// 3. 外部文本/视觉模型协同（优先从 AX/OCR 编号锚点选出精确矩形，纯图形目标用显式 left/top/right/bottom 或 Gemini box_2d 坐标）；
/// 4. 兜底使用实时模型传入的归一化框。
public enum ScreenAnnotationLocator: Sendable {
    public static let maxAnnotations = 5

    public struct ResolutionResult: Sendable {
        public var annotations: [ScreenAnnotation]
        public var usedModel: Bool
        public var axCandidateCount: Int
        public var ocrObservationCount: Int

        public init(
            annotations: [ScreenAnnotation],
            usedModel: Bool = false,
            axCandidateCount: Int = 0,
            ocrObservationCount: Int = 0
        ) {
            self.annotations = annotations
            self.usedModel = usedModel
            self.axCandidateCount = axCandidateCount
            self.ocrObservationCount = ocrObservationCount
        }
    }

    /// 统一编排多轨定位策略并返回去重后的屏幕标注列表（最多 5 条）。
    public static func resolve(
        items: [ScreenAnnotationRequest.Item],
        snapshot: AccessibilitySnapshot?,
        extraElements: [ScreenElement] = [],
        displayFrame: Rect,
        captureFrame: (@Sendable () async -> ScreenFrame?)? = nil,
        recognizeText: (@Sendable (ScreenFrame) async -> [ScreenTextObservation])? = nil,
        generator: (any GeneratorProvider)? = nil
    ) async -> ResolutionResult {
        let bounded = Array(items.prefix(maxAnnotations))
        guard !bounded.isEmpty else { return ResolutionResult(annotations: []) }

        let candidates = filterCandidates(in: snapshot, extraElements: extraElements, displayFrame: displayFrame)
        var resolved: [Int: ScreenAnnotation] = [:]
        var unresolvedIndices: [Int] = []

        // 特例：单条泛指「哪里需要填内容 / 所有输入框」时直接批量提取可见输入控件。
        if bounded.count == 1, isBroadFormFieldQuery(bounded[0].target), !candidates.isEmpty {
            let fields = formInputFields(from: candidates)
            if !fields.isEmpty {
                let single = bounded[0]
                let annotations = fields.prefix(maxAnnotations).enumerated().map { idx, element in
                    let label = formFieldLabel(for: element, fallback: single.label)
                    return ScreenAnnotation(
                        rect: element.frame!,
                        label: label,
                        style: single.style,
                        badge: fields.count > 1 ? "\(idx + 1)" : nil,
                        source: "ax"
                    )
                }
                return ResolutionResult(
                    annotations: annotations,
                    usedModel: false,
                    axCandidateCount: candidates.count,
                    ocrObservationCount: 0
                )
            }
        }

        // 轨道 1：AX 控件树确定性高精度匹配（遍历全部可见候选，不截断前 80）。
        var usedElementIDs: Set<ElementID> = []
        for (index, item) in bounded.enumerated() {
            if let match = bestAXMatch(for: item, in: candidates, excluding: usedElementIDs),
               let frame = match.frame {
                usedElementIDs.insert(match.id)
                resolved[index] = ScreenAnnotation(
                    rect: frame,
                    label: cleanedLabel(item.label, fallback: item.target),
                    style: item.style,
                    source: "ax"
                )
            } else {
                unresolvedIndices.append(index)
            }
        }

        // 轨道 2：若有未命中项，抓取一帧高清屏幕并运行本机 Vision OCR，直接精准锁定文字坐标
        // （彻底解决系统设置深层行、桌面文件图标、自绘 UI 等 AX 读不到的场景）。
        var cachedFrame: ScreenFrame?
        var ocrItems: [ScreenTextObservation] = []
        if !unresolvedIndices.isEmpty, let captureFrame {
            cachedFrame = await captureFrame()
            if let frame = cachedFrame, let recognizeText {
                ocrItems = await recognizeText(frame)
                var usedOCRIDs: Set<String> = []
                var stillUnresolved: [Int] = []
                for index in unresolvedIndices {
                    let item = bounded[index]
                    if let hit = bestOCRMatch(for: item, in: ocrItems, excluding: usedOCRIDs) {
                        usedOCRIDs.insert(hit.id)
                        resolved[index] = ScreenAnnotation(
                            rect: paddedOCRRect(hit.frame, in: frame.frameInPoints),
                            label: cleanedLabel(item.label, fallback: item.target),
                            style: item.style,
                            source: "ocr"
                        )
                    } else {
                        stillUnresolved.append(index)
                    }
                }
                unresolvedIndices = stillUnresolved
            }
        }

        // 轨道 3：若仍有未命中项（例如纯视觉图标、无文字区域或需要语义理解），调用外部视觉/文本模型，
        // 同时提供 AX 锚点 + OCR 锚点 + 高清截屏，并强制显式 left/top/right/bottom 字段杜绝 X/Y 颠倒。
        var usedModel = false
        if !unresolvedIndices.isEmpty, let generator {
            let pending = unresolvedIndices.map { bounded[$0] }
            if cachedFrame == nil, generator.capabilities.contains(.imageInput), let captureFrame {
                cachedFrame = await captureFrame()
                if let frame = cachedFrame, ocrItems.isEmpty, let recognizeText {
                    ocrItems = await recognizeText(frame)
                }
            }
            let effectiveDisplay = cachedFrame?.frameInPoints ?? displayFrame
            let modelHits = await locateWithGenerator(
                items: pending,
                candidates: candidates,
                ocrItems: ocrItems,
                frame: cachedFrame,
                displayFrame: effectiveDisplay,
                generator: generator
            )
            if !modelHits.isEmpty {
                usedModel = true
                for (offset, originalIndex) in unresolvedIndices.enumerated() where offset < modelHits.count {
                    if let hit = modelHits[offset] {
                        resolved[originalIndex] = hit
                    }
                }
                if bounded.count == 1, modelHits.count > 1 {
                    let compacted = modelHits.compactMap { $0 }.prefix(maxAnnotations)
                    if !compacted.isEmpty {
                        return ResolutionResult(
                            annotations: applyBadges(Array(compacted)),
                            usedModel: true,
                            axCandidateCount: candidates.count,
                            ocrObservationCount: ocrItems.count
                        )
                    }
                }
            }
        }

        // 轨道 4：兜底使用实时模型随工具调用传入的归一化坐标框。
        let fallbackDisplay = cachedFrame?.frameInPoints ?? displayFrame
        for (index, item) in bounded.enumerated() where resolved[index] == nil {
            if let box = item.normalizedBox {
                resolved[index] = ScreenAnnotation(
                    rect: box.toScreenRect(in: fallbackDisplay),
                    label: cleanedLabel(item.label, fallback: item.target),
                    style: item.style,
                    source: "fallback_box"
                )
            }
        }

        let ordered = bounded.indices.compactMap { resolved[$0] }
        return ResolutionResult(
            annotations: applyBadges(deduplicate(ordered)),
            usedModel: usedModel,
            axCandidateCount: candidates.count,
            ocrObservationCount: ocrItems.count
        )
    }

    // MARK: - AX 控件筛选与打分

    static func filterCandidates(
        in snapshot: AccessibilitySnapshot?,
        extraElements: [ScreenElement] = [],
        displayFrame: Rect
    ) -> [ScreenElement] {
        let all = (snapshot?.elements ?? []) + extraElements
        guard !all.isEmpty else { return [] }
        let maxArea = max(1, displayFrame.size.width * displayFrame.size.height) * 0.72
        return all.filter { element in
            guard let frame = element.frame,
                  frame.size.width >= 10, frame.size.height >= 10,
                  frame.size.width * frame.size.height <= maxArea,
                  element.role != .window, element.rawRole != "AXWindow",
                  element.role != .scrollArea, element.role != .menuBar
            else { return false }
            return true
        }
    }

    static func isBroadFormFieldQuery(_ text: String) -> Bool {
        let lower = normalize(text)
        let broadHints = [
            "需要填", "要填", "填写的地方", "填写区域", "所有输入", "哪些地方", "哪里填",
            "必填", "表单", "输入框们", "fields to fill", "all inputs", "where to fill", "form fields",
        ]
        return broadHints.contains { lower.contains($0) }
    }

    static func formInputFields(from candidates: [ScreenElement]) -> [ScreenElement] {
        let inputRoles: Set<ElementRole> = [.textField, .textArea, .comboBox, .popUpButton]
        let fields = candidates.filter { element in
            guard inputRoles.contains(element.role), element.isEnabled else { return false }
            guard let frame = element.frame, frame.size.width >= 40, frame.size.height >= 16 else { return false }
            return element.rawRole != "AXSecureTextField" && element.subrole != "AXSecureTextField"
        }
        return fields.sorted { lhs, rhs in
            let lf = lhs.frame ?? Rect(x: 0, y: 0, width: 0, height: 0)
            let rf = rhs.frame ?? Rect(x: 0, y: 0, width: 0, height: 0)
            if abs(lf.minY - rf.minY) > 18 { return lf.minY < rf.minY }
            return lf.minX < rf.minX
        }
    }

    private static func formFieldLabel(for element: ScreenElement, fallback: String) -> String {
        let hint = [element.label, element.title, element.placeholder]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.count <= 14 }
        if let hint {
            return "填：\(hint)"
        }
        return fallback.isEmpty ? "填这里" : fallback
    }

    static func bestAXMatch(
        for item: ScreenAnnotationRequest.Item,
        in candidates: [ScreenElement],
        excluding used: Set<ElementID>
    ) -> ScreenElement? {
        let query = normalize(item.target)
        guard !query.isEmpty else { return nil }
        let tokens = tokenize(query)
        let wantsInput = isInputIntent(query)
        let wantsButton = isButtonIntent(query)
        let wantsSlider = isSliderIntent(query)

        var bestElement: ScreenElement?
        var bestScore = 0.0

        for element in candidates where !used.contains(element.id) {
            // 强角色防误圈护栏：明确找滑块（亮度/音量滑块）或输入框时，绝不把聊天侧边栏/静态文本当目标秒中。
            if wantsSlider && element.role != .slider { continue }
            if wantsInput && !(element.role == .textField || element.role == .textArea || element.role == .comboBox) {
                continue
            }
            let texts = [element.title, element.label, element.placeholder, element.help, element.value]
                .compactMap { $0.map(normalize) }
                .filter { !$0.isEmpty }
            // 避免把聊天记录/网页文章里的长段静态文本当成可操作的按钮/菜单项误圈。
            if element.role == .staticText,
               let frame = element.frame,
               frame.size.width > 420 || texts.contains(where: { $0.count > 22 }) {
                continue
            }
            let scoreBase = textMatchScore(query: query, tokens: tokens, texts: texts)
            var score = scoreBase

            let isInputRole = element.role == .textField || element.role == .textArea || element.role == .comboBox
            let isButtonRole = element.role == .button || element.role == .link || element.role == .tab || element.role == .menuItem
            if wantsInput && isInputRole {
                score += score > 0 ? 22 : (query.contains("搜索") || query.contains("search") ? (element.subrole == "AXSearchField" ? 65 : 28) : 18)
            }
            if wantsButton && isButtonRole && score > 0 {
                score += 18
            }
            if wantsSlider && element.role == .slider {
                // 控制中心/系统设置的亮度滑块常标为“显示器”或“亮度”。
                let sliderHintMatch = texts.contains { $0.contains("亮度") || $0.contains("显示器") || $0.contains("brightness") || $0.contains("display") }
                let volumeHintMatch = texts.contains { $0.contains("音量") || $0.contains("声音") || $0.contains("volume") || $0.contains("sound") }
                if (query.contains("亮度") || query.contains("brightness")) && sliderHintMatch {
                    score = max(score, 85)
                } else if (query.contains("音量") || query.contains("声音") || query.contains("volume")) && volumeHintMatch {
                    score = max(score, 85)
                } else if score > 0 {
                    score += 28
                }
            }
            if element.role.isControl && score > 0 {
                score += 6
            }

            if score > bestScore {
                bestScore = score
                bestElement = element
            }
        }

        return bestScore >= 46 ? bestElement : nil
    }

    // MARK: - Vision OCR 文字精准匹配

    static func bestOCRMatch(
        for item: ScreenAnnotationRequest.Item,
        in observations: [ScreenTextObservation],
        excluding used: Set<String>
    ) -> ScreenTextObservation? {
        let query = normalize(item.target)
        guard !query.isEmpty else { return nil }
        // 明确要找滑块或控制中心纯图形图标时，不走文字 OCR 直出（防把旁边的文字/聊天记录误当图标或滑块）。
        if isSliderIntent(query) || query == "控制中心" { return nil }
        let tokens = tokenize(query)

        var best: ScreenTextObservation?
        var bestScore = 0.0

        for obs in observations where !used.contains(obs.id) {
            let text = normalize(obs.text)
            guard !text.isEmpty else { continue }
            // 过滤聊天记录/网页长句子（宽 > 340pt 或超过 18 字），防止把对话里的原话误圈成目标控件。
            guard obs.frame.size.width <= 340, text.count <= 18 else { continue }
            let score = textMatchScore(query: query, tokens: tokens, texts: [text])
            if score > bestScore {
                bestScore = score
                best = obs
            }
        }
        return bestScore >= 52 ? best : nil
    }

    private static func paddedOCRRect(_ rect: Rect, in displayFrame: Rect) -> Rect {
        let padX = max(8.0, min(18.0, rect.size.height * 0.45))
        let padY = max(5.0, min(12.0, rect.size.height * 0.3))
        let x = max(displayFrame.minX, rect.minX - padX)
        let y = max(displayFrame.minY, rect.minY - padY)
        let w = min(displayFrame.maxX - x, rect.size.width + padX * 2)
        let h = min(displayFrame.maxY - y, rect.size.height + padY * 2)
        return Rect(x: x, y: y, width: max(28, w), height: max(24, h))
    }

    private static func textMatchScore(query: String, tokens: [String], texts: [String]) -> Double {
        let joined = texts.joined(separator: " ")
        guard !joined.isEmpty else { return 0 }
        let coreQuery = stripGenericTargetSuffix(query)
        let effectiveQueries = coreQuery != query ? [query, coreQuery] : [query]
        for candidate in effectiveQueries where texts.contains(candidate) {
            return 100
        }
        var score = 0.0
        for candidate in effectiveQueries {
            if joined.contains(candidate) {
                score = max(score, 80)
            } else if candidate.count >= 2 && texts.contains(where: { $0.count >= 2 && candidate.contains($0) }) {
                let longest = texts.filter { $0.count >= 2 && candidate.contains($0) }.map(\.count).max() ?? 0
                let coverage = Double(longest) / Double(max(1, candidate.count))
                score = max(score, 36 + coverage * 36)
            }
        }
        if !tokens.isEmpty {
            let hitCount = tokens.filter { joined.contains($0) }.count
            if hitCount > 0 {
                score += (Double(hitCount) / Double(tokens.count)) * 55
            }
        }
        // 中文连续 2-gram 相似度，解决“查看储存空间” vs “储存空间”这类带动词前缀的自然语言。
        if score < 55, coreQuery.count >= 3 {
            let bigrams = chineseBigrams(coreQuery)
            if !bigrams.isEmpty {
                let matched = bigrams.filter { joined.contains($0) }.count
                let ratio = Double(matched) / Double(bigrams.count)
                if ratio >= 0.5 {
                    score = max(score, 45 + ratio * 35)
                }
            }
        }
        return score
    }

    /// 剥离口语尾部通用控件词（如“智能文件夹”→“智能”、“储存空间选项”→“储存空间”），保留核心实体名。
    private static func stripGenericTargetSuffix(_ query: String) -> String {
        let suffixes = ["文件夹", "输入框", "按钮", "图标", "选项", "菜单", "区域", "位置", "文件", "栏", "框", " button", " icon", " folder", " field", " menu"]
        var result = query
        for suffix in suffixes where result.hasSuffix(suffix) {
            let candidate = String(result.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.count >= 2 {
                result = candidate
                break
            }
        }
        return result
    }

    private static func chineseBigrams(_ text: String) -> [String] {
        let chars = Array(text).filter { !$0.isWhitespace && !$0.isPunctuation }
        guard chars.count >= 2 else { return [] }
        var result: [String] = []
        for i in 0..<(chars.count - 1) {
            result.append(String([chars[i], chars[i + 1]]))
        }
        return result
    }

    // MARK: - 外部模型协同定位（AX + OCR 锚点 + 截屏 + 显式命名坐标）

    private static func locateWithGenerator(
        items: [ScreenAnnotationRequest.Item],
        candidates: [ScreenElement],
        ocrItems: [ScreenTextObservation],
        frame: ScreenFrame?,
        displayFrame: Rect,
        generator: any GeneratorProvider
    ) async -> [ScreenAnnotation?] {
        let byAXID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id.rawValue, $0) })
        let byOCRID = Dictionary(uniqueKeysWithValues: ocrItems.map { ($0.id, $0) })

        // 优先保留有可读名称的 AX 控件，避免匿名容器占满配额。
        let prioritizedAX = candidates.sorted { lhs, rhs in
            let lNamed = hasReadableName(lhs)
            let rNamed = hasReadableName(rhs)
            if lNamed != rNamed { return lNamed }
            return lhs.role.isControl && !rhs.role.isControl
        }
        let axLines = prioritizedAX.prefix(110).compactMap { element -> String? in
            guard let rect = element.frame else { return nil }
            let name = [element.title, element.label, element.placeholder, element.value]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            guard !name.isEmpty || element.role.isControl else { return nil }
            return "\(element.id.rawValue) [\(element.role.rawValue)] \"\(String(name.prefix(32)))\" \(formatNormalizedRect(rect, in: displayFrame))"
        }.joined(separator: "\n")

        let ocrLines = ocrItems.prefix(110).map { obs in
            "\(obs.id) [text] \"\(String(obs.text.prefix(36)))\" \(formatNormalizedRect(obs.frame, in: displayFrame))"
        }.joined(separator: "\n")

        let queryLines = items.enumerated().map { idx, item in
            "\(idx + 1). target=\"\(item.target)\" label=\"\(item.label)\" style=\"\(item.style.rawValue)\""
        }.joined(separator: "\n")

        let prompt = """
        Locate the requested UI targets on this macOS screen to draw visual callout annotations.
        Return ONLY a compact JSON array (no markdown fences, no explanation):
        [{"id":"<AX e*/sys* or OCR ocr* id>","rect":{"left":0,"top":0,"right":1000,"bottom":1000},"label":"<short label>","style":"box|circle"}]
        Rules:
        1. CRITICAL ANTI-HALLUCINATION RULE: If the requested target is NOT currently visible on screen (for example a menu, popover, or settings pane is not open yet), return an EMPTY array []! NEVER pick an unrelated text or random area on screen.
        2. STRONGLY prefer returning exact "id" from the AX (e*/sys*) or OCR (ocr*) anchor list below whenever the target matches a visible label, icon, menu bar item, Dock icon, row, button, or slider.
        3. Only if the target IS clearly visible in the screenshot AND has NO matching AX/OCR anchor (e.g. an unlabeled graphic icon), omit "id" and fill "rect" with explicit keys:
           - "left" & "right": horizontal X coordinate in 0..1000 (0 = left edge, 1000 = right edge)
           - "top" & "bottom": vertical Y coordinate in 0..1000 (0 = top edge, 1000 = bottom edge)
           NEVER swap X and Y.
        4. Up to 5 items total. Keep "label" concise (2-12 chars, e.g. 填这里, 点这里, 储存空间).

        Requested targets:
        \(queryLines)

        Visible OCR text anchors (exact screen positions):
        \(ocrLines.isEmpty ? "(none)" : ocrLines)

        Visible AX control anchors (front window + macOS menu bar / Control Center / Dock):
        \(axLines.isEmpty ? "(none)" : axLines)
        """

        var parts: [ContentPart] = [.text(prompt)]
        if let frame, generator.capabilities.contains(.imageInput) {
            parts.append(.image(frame.image))
        }
        let request = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: [.text("You output only valid compact JSON arrays for macOS screen callout localization. Always prefer exact AX/OCR anchor IDs when available.")]),
                ChatMessage(role: .user, content: parts),
            ],
            maxOutputTokens: 600,
            temperature: 0,
            thinking: .off
        )

        var output = ""
        do {
            for try await event in generator.generate(request) {
                if case let .textDelta(delta) = event {
                    output += delta
                }
            }
        } catch {
            return []
        }

        return parseModelAnnotations(
            output,
            requested: items,
            byAXID: byAXID,
            byOCRID: byOCRID,
            displayFrame: displayFrame
        )
    }

    static func parseModelAnnotations(
        _ raw: String,
        requested: [ScreenAnnotationRequest.Item],
        byAXID: [String: ScreenElement],
        byOCRID: [String: ScreenTextObservation] = [:],
        displayFrame: Rect
    ) -> [ScreenAnnotation?] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "["),
              let end = trimmed.lastIndex(of: "]"),
              start <= end,
              let data = String(trimmed[start...end]).data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        var results: [ScreenAnnotation?] = []
        for (idx, dict) in array.prefix(maxAnnotations).enumerated() {
            let fallbackItem = idx < requested.count ? requested[idx] : requested.first
            let style = ScreenAnnotationStyle(rawValue: (dict["style"] as? String ?? "").lowercased())
                ?? fallbackItem?.style ?? .box
            let label = cleanedLabel(dict["label"] as? String ?? "", fallback: fallbackItem?.label ?? "")

            if let id = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                if let element = byAXID[id], let rect = element.frame {
                    results.append(ScreenAnnotation(rect: rect, label: label, style: style, source: "ax+model"))
                    continue
                }
                if let ocr = byOCRID[id] {
                    results.append(ScreenAnnotation(
                        rect: paddedOCRRect(ocr.frame, in: displayFrame),
                        label: label,
                        style: style,
                        source: "ocr+model"
                    ))
                    continue
                }
            }

            // 显式命名对象优先（彻底防 X/Y 颠倒）；其次正确转置 Gemini 原生 box_2d [ymin, xmin, ymax, xmax]；最后兼容 box 数组。
            if let box = parseExplicitRectObject(dict["rect"] ?? dict) {
                results.append(ScreenAnnotation(
                    rect: box.toScreenRect(in: displayFrame),
                    label: label,
                    style: style,
                    source: "vision"
                ))
            } else if let box = parseGeminiBox2D(dict["box_2d"]) {
                results.append(ScreenAnnotation(
                    rect: box.toScreenRect(in: displayFrame),
                    label: label,
                    style: style,
                    source: "vision"
                ))
            } else if let box = parseBoxArray(dict["box"]) {
                results.append(ScreenAnnotation(
                    rect: box.toScreenRect(in: displayFrame),
                    label: label,
                    style: style,
                    source: "vision"
                ))
            } else {
                results.append(nil)
            }
        }
        return results
    }

    // MARK: - 坐标解析与工具辅助

    /// 解析显式命名坐标对象：`{"left":..., "top":..., "right":..., "bottom":...}` 或 `{"x":..., "y":..., "width":..., "height":...}`。
    public static func parseExplicitRectObject(_ value: Any?) -> NormalizedScreenBox? {
        guard let dict = value as? [String: Any] else { return nil }
        if let left = doubleValue(dict["left"] ?? dict["x1"] ?? dict["xmin"] ?? dict["x_min"]),
           let top = doubleValue(dict["top"] ?? dict["y1"] ?? dict["ymin"] ?? dict["y_min"]),
           let right = doubleValue(dict["right"] ?? dict["x2"] ?? dict["xmax"] ?? dict["x_max"]),
           let bottom = doubleValue(dict["bottom"] ?? dict["y2"] ?? dict["ymax"] ?? dict["y_max"]) {
            return NormalizedScreenBox(x1: left, y1: top, x2: right, y2: bottom)
        }
        if let x = doubleValue(dict["x"]),
           let y = doubleValue(dict["y"]),
           let width = doubleValue(dict["width"] ?? dict["w"]),
           let height = doubleValue(dict["height"] ?? dict["h"]) {
            return NormalizedScreenBox(x1: x, y1: y, x2: x + width, y2: y + height)
        }
        return nil
    }

    /// 解析 Gemini 原生 `box_2d: [ymin, xmin, ymax, xmax]`（先 Y 后 X），正确转置为 `(x1, y1, x2, y2)`。
    public static func parseGeminiBox2D(_ value: Any?) -> NormalizedScreenBox? {
        guard let array = value as? [Any], array.count == 4 else { return nil }
        let nums = array.compactMap(doubleValue)
        guard nums.count == 4 else { return nil }
        return NormalizedScreenBox(x1: nums[1], y1: nums[0], x2: nums[3], y2: nums[2])
    }

    public static func parseBoxArray(_ value: Any?) -> NormalizedScreenBox? {
        guard let array = value as? [Any], array.count == 4 else { return nil }
        let nums = array.compactMap(doubleValue)
        guard nums.count == 4 else { return nil }
        return NormalizedScreenBox(x1: nums[0], y1: nums[1], x2: nums[2], y2: nums[3])
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func formatNormalizedRect(_ rect: Rect, in displayFrame: Rect) -> String {
        let l = Int(((rect.minX - displayFrame.minX) / max(1, displayFrame.size.width) * 1000).rounded())
        let t = Int(((rect.minY - displayFrame.minY) / max(1, displayFrame.size.height) * 1000).rounded())
        let r = Int(((rect.maxX - displayFrame.minX) / max(1, displayFrame.size.width) * 1000).rounded())
        let b = Int(((rect.maxY - displayFrame.minY) / max(1, displayFrame.size.height) * 1000).rounded())
        return "left=\(l),top=\(t),right=\(r),bottom=\(b)"
    }

    private static func hasReadableName(_ element: ScreenElement) -> Bool {
        [element.title, element.label, element.placeholder]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { !$0.isEmpty }
    }

    private static func applyBadges(_ items: [ScreenAnnotation]) -> [ScreenAnnotation] {
        guard items.count > 1 else { return items }
        return items.enumerated().map { idx, item in
            var copy = item
            if copy.badge == nil { copy.badge = "\(idx + 1)" }
            return copy
        }
    }

    private static func deduplicate(_ items: [ScreenAnnotation]) -> [ScreenAnnotation] {
        var unique: [ScreenAnnotation] = []
        for item in items {
            let duplicate = unique.contains { existing in
                abs(existing.rect.minX - item.rect.minX) < 10
                    && abs(existing.rect.minY - item.rect.minY) < 10
                    && abs(existing.rect.size.width - item.rect.size.width) < 14
                    && abs(existing.rect.size.height - item.rect.size.height) < 14
            }
            if !duplicate { unique.append(item) }
        }
        return Array(unique.prefix(maxAnnotations))
    }

    private static func cleanedLabel(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? fallback.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        return String(candidate.prefix(24))
    }

    /// 规范化中英文目标文本，统一常见简体/macOS 用词差异（绝不把“亮度滑块”误改写成普通词“显示器”）。
    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "　", with: " ")
            .replacingOccurrences(of: "存储", with: "储存")
            .replacingOccurrences(of: "登陆", with: "登录")
            .replacingOccurrences(of: "帐号", with: "账号")
            .replacingOccurrences(of: "帐户", with: "账户")
            .replacingOccurrences(of: "设定", with: "设置")
            .replacingOccurrences(of: "control center", with: "控制中心")
            .replacingOccurrences(of: "system settings", with: "系统设置")
    }

    private static func isSliderIntent(_ query: String) -> Bool {
        ["滑块", "亮度", "音量", "进度条", "slider", "brightness", "volume"].contains { query.contains($0) }
    }

    private static func tokenize(_ value: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let raw = value.components(separatedBy: separators).filter { $0.count >= 2 }
        let stopWords: Set<String> = ["按钮", "输入框", "位置", "地方", "一下", "这里", "那里", "圈出来", "圈一下", "帮我", "看一下", "button", "field", "input", "the"]
        let filtered = raw.filter { !stopWords.contains($0) }
        return filtered.isEmpty ? raw : filtered
    }

    private static func isInputIntent(_ query: String) -> Bool {
        ["输入", "填", "搜索", "框", "邮箱", "手机", "姓名", "地址", "备注", "input", "field", "search", "type", "fill"]
            .contains { query.contains($0) }
    }

    private static func isButtonIntent(_ query: String) -> Bool {
        ["按钮", "点击", "提交", "确定", "保存", "发送", "登录", "导出", "新建", "关闭", "button", "submit", "save", "send", "export"]
            .contains { query.contains($0) }
    }
}
