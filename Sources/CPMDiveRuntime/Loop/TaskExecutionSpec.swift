import Foundation
import CPMDiveCore

/// 任务持续模式：严格区分一次性/多步任务、直到条件满足的持续操作、与明确要求玩到结束的游戏任务。
public enum TaskContinuationMode: String, Equatable, Hashable, Codable, Sendable {
    /// 普通单次或有限步任务（如修改图片宽度为 2048 像素、整理备忘录）。
    case standard
    /// 持续推进直到非游戏停止条件满足（如“向下滚动，直到看到退货政策”）。
    case untilCondition
    /// 仅当明确要求玩游戏到结束时采用游戏结束信号（如“帮我一直玩 2048 直到游戏结束”）。
    case playGameUntilEnd
}

/// 停止条件类型：将完成判定与持续循环彻底解耦。
public enum TaskStopCondition: Equatable, Hashable, Codable, Sendable {
    /// 常规目标完成并通过完成核验。
    case goalCompleted
    /// 目标文字/元素在当前界面可见时才允许停止（例如“直到看到退货政策”）。
    case targetVisible(target: String)
    /// 必须回读界面确认目标值已生效（例如“将图片宽度改为 2048 像素”）。
    case valueReadback(expectedValue: String)
    /// 仅限明确要求玩游戏到结束：界面出现真实游戏结束信号。
    case gameOver
}

/// 允许的操作类别。
public enum TaskAllowedOperations: String, Equatable, Hashable, Codable, Sendable {
    case readOnly
    case interactive
    case readAndWrite
}

/// 任务执行预算：统一传递步数、精确单轮时限（保留亚秒级测试配置）与实时续跑切片时长。
public struct TaskExecutionBudget: Equatable, Hashable, Sendable {
    public var maxStepsPerTurn: Int
    public var turnTimeLimit: Duration
    public var realtimeWatchdogSeconds: Int

    public init(maxStepsPerTurn: Int, turnTimeLimit: Duration, realtimeWatchdogSeconds: Int) {
        self.maxStepsPerTurn = max(1, maxStepsPerTurn)
        self.turnTimeLimit = turnTimeLimit
        self.realtimeWatchdogSeconds = max(1, realtimeWatchdogSeconds)
    }

    public init(maxStepsPerTurn: Int, turnTimeLimitSeconds: Int, realtimeWatchdogSeconds: Int) {
        self.init(
            maxStepsPerTurn: maxStepsPerTurn,
            turnTimeLimit: .seconds(max(1, turnTimeLimitSeconds)),
            realtimeWatchdogSeconds: realtimeWatchdogSeconds
        )
    }

    public var turnTimeLimitSeconds: Int {
        max(0, Int(turnTimeLimit.components.seconds))
    }
}

/// 请求来源分类：单次入口与实时入口共用同一来源识别。
public enum TaskRequestSource: String, Equatable, Hashable, Codable, Sendable {
    case unspecified
    case selection
    case notes
    case webpage
    case localFile
}

/// 请求目标分类。
public enum TaskRequestDestination: String, Equatable, Hashable, Codable, Sendable {
    case none
    case notes
    case file
}

/// 单次入口与实时入口共用的来源、目标与写入意图校验结果。
public struct TaskIntentClassification: Equatable, Hashable, Codable, Sendable {
    public var source: TaskRequestSource
    public var destination: TaskRequestDestination
    public var isWriteIntent: Bool
    public var isForbiddenForDedicatedPipeline: Bool

    public init(
        source: TaskRequestSource,
        destination: TaskRequestDestination,
        isWriteIntent: Bool,
        isForbiddenForDedicatedPipeline: Bool = false
    ) {
        self.source = source
        self.destination = destination
        self.isWriteIntent = isWriteIntent
        self.isForbiddenForDedicatedPipeline = isForbiddenForDedicatedPipeline
    }

    /// 是否应命中“网页/选区写入备忘录”专用管道（严格要求写入意图且目标为备忘录，排除只读备忘录与敏感/否定语句）。
    public var matchesNotesWritePipeline: Bool {
        guard !isForbiddenForDedicatedPipeline, isWriteIntent, destination == .notes else {
            return false
        }
        return source == .webpage || source == .selection
    }

    /// 统一解析请求的来源、目标和写入意图，修复单字“录”“记”把“备忘录/笔记”误判为写入的问题。
    public static func analyze(_ request: String) -> TaskIntentClassification {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard trimmed.count >= 4 else {
            return TaskIntentClassification(source: .unspecified, destination: .none, isWriteIntent: false)
        }

        let forbidden = [
            "不要", "别", "不用", "勿", "删除", "删掉", "移除", "清空", "废纸篓", "回收站",
            "付款", "支付", "下单", "购买", "转账", "密码",
            "delete", "remove", "pay", "buy", "password",
        ]
        let isForbidden = forbidden.contains { lower.contains($0) }

        let mentionsNotes = ["备忘录", "笔记", "notes"].contains { lower.contains($0) }
        let mentionsSelection = [
            "选中文本", "选中的文本", "选中的文字", "选中文字", "选中的内容", "选中内容", "所选文本", "所选内容", "划选",
            "selected text", "selection",
        ].contains { lower.contains($0) }

        // 明确区分写入短语，绝不用单字“录”“记”匹配（否则“备忘录/笔记”自身就会触发写入意图）。
        let explicitNotesWritePhrases = [
            "写进备忘录", "写到备忘录", "写入备忘录", "放到备忘录", "放进备忘录", "存入备忘录", "存到备忘录", "存进备忘录",
            "保存到备忘录", "保存进备忘录", "记到备忘录", "记进备忘录", "记录到备忘录", "记录进备忘录", "整理到备忘录", "整理进备忘录",
            "总结到备忘录", "总结进备忘录", "汇总到备忘录", "汇总进备忘录", "粘贴到备忘录", "贴到备忘录",
            "写进笔记", "写到笔记", "写入笔记", "放到笔记", "放进笔记", "存入笔记", "存到笔记", "存进笔记",
            "保存到笔记", "保存进笔记", "记到笔记", "记进笔记", "记录到笔记", "整理到笔记", "总结到笔记", "汇总到笔记",
            "into notes", "to notes", "in notes", "save to notes", "write into notes", "write to notes", "put in notes", "put into notes",
        ]
        let genericWriteVerbs = [
            "写进", "写到", "写入", "放到", "放进", "存入", "存到", "存进", "保存到", "保存进",
            "记到", "记进", "记录到", "记录进", "整理到", "整理进", "总结到", "总结进", "汇总到", "汇总进", "粘贴到", "贴到",
            "save to", "save into", "write to", "write into", "put in", "put into", "append to",
        ]
        let notesAsReadSource = [
            "备忘录里", "备忘录中", "备忘录的", "笔记里", "笔记中", "笔记的", "from notes", "my notes",
        ].contains { lower.contains($0) }

        let hasExplicitNotesWrite = explicitNotesWritePhrases.contains { lower.contains($0) }
        let hasGenericWrite = genericWriteVerbs.contains { lower.contains($0) }
        // 若用户说“总结备忘录里的内容”且没有任何写入目标短语，则严格属于只读备忘录。
        let writesToNotes = mentionsNotes && (hasExplicitNotesWrite || (hasGenericWrite && !notesAsReadSource))

        let hasWebOrOrganizeSource = [
            "网页", "官网", "页面", "文章", "正文", "产品", "网站", "主页", "商城", "http://", "https://",
            "整理", "总结", "汇总", "梳理", "提炼", "归纳", "清单", "都有什么", "信息", "资料", "内容",
            "webpage", "website", "article", "products", "summarize", "organize", "compile",
        ].contains { lower.contains($0) }

        let source: TaskRequestSource
        if mentionsSelection {
            source = .selection
        } else if mentionsNotes && notesAsReadSource && !writesToNotes {
            source = .notes
        } else if hasWebOrOrganizeSource {
            source = .webpage
        } else if ["桌面", "下载", "文件夹", "本地", "图片", "文档", "pdf", "desktop", "downloads", "finder"].contains(where: { lower.contains($0) }) {
            source = .localFile
        } else {
            source = .unspecified
        }

        let destination: TaskRequestDestination
        if writesToNotes {
            destination = .notes
        } else if ["保存到", "另存为", "改存到", "导出", "下载到", "复制到", "拷贝到", "拷到", "移动到", "移到", "移至", "save to", "export", "copy to", "move to"].contains(where: { lower.contains($0) }) {
            destination = .file
        } else {
            destination = .none
        }

        let hasGeneralEditVerb = [
            "改为", "改成", "修改", "设为", "设置成", "替换", "填入", "输入", "重命名", "改名", "新建", "创建", "导出", "下载", "另存为", "复制", "拷贝", "拷一份", "移动",
            "change to", "set to", "resize", "rename", "export", "download", "create ", "copy ", "move ",
        ].contains { lower.contains($0) }

        let isWriteIntent = writesToNotes || hasGenericWrite || hasGeneralEditVerb
        return TaskIntentClassification(
            source: source,
            destination: destination,
            isWriteIntent: isWriteIntent,
            isForbiddenForDedicatedPipeline: isForbidden
        )
    }
}

/// 统一任务执行规格：由单次入口和实时入口共同解析与传递，将持续判断、预算、停止条件、允许操作和续跑提示解耦。
public struct TaskExecutionSpec: Equatable, Hashable, Sendable {
    public var goal: String
    public var continuationMode: TaskContinuationMode
    public var allowedOperations: TaskAllowedOperations
    public var stopCondition: TaskStopCondition
    public var budget: TaskExecutionBudget
    public var intent: TaskIntentClassification
    /// 结构化文件任务目标（非 nil 时强制进入动作前基线与动作后独立文件系统核验）。
    public var fileTaskSpec: FileTaskSpec?

    public init(
        goal: String,
        continuationMode: TaskContinuationMode,
        allowedOperations: TaskAllowedOperations,
        stopCondition: TaskStopCondition,
        budget: TaskExecutionBudget,
        intent: TaskIntentClassification,
        fileTaskSpec: FileTaskSpec? = nil
    ) {
        self.goal = goal
        self.continuationMode = continuationMode
        self.allowedOperations = allowedOperations
        self.stopCondition = stopCondition
        self.budget = budget
        self.intent = intent
        self.fileTaskSpec = fileTaskSpec
    }

    /// 是否允许在画面持续变化时重复执行同类按键/滚动操作（适用于持续查找与游戏，不适用于普通一次性操作）。
    public var allowsContinuousRepetition: Bool {
        continuationMode == .untilCondition || continuationMode == .playGameUntilEnd
    }

    /// 是否必须进入完成验收门。
    public var requiresCompletionVerification: Bool {
        if fileTaskSpec != nil { return true }
        if stopCondition != .goalCompleted { return true }
        if continuationMode != .standard { return true }
        if intent.isWriteIntent { return true }
        return false
    }

    /// 是否为专用流程内部的纯导航/开局子步骤（仅限此类子步骤可局部豁免外层完成验收）。
    public static func isDedicatedNavigationSubstep(_ requestText: String) -> Bool {
        let lower = requestText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return false }
        let markers = ["仅打开", "不要玩", "navigation only", "navigation and start only", "do not play"]
        return markers.contains { lower.contains($0) }
    }

    /// 按任务目标与基础配置解析统一的 `TaskExecutionSpec`。
    public static func resolve(
        for requestText: String,
        baseMaxSteps: Int = 12,
        baseTurnTimeLimit: Duration = .seconds(90)
    ) -> TaskExecutionSpec {
        let trimmed = requestText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        var intent = TaskIntentClassification.analyze(trimmed)
        let fileTaskSpec = FileTaskSpec.parse(from: trimmed)
        if fileTaskSpec != nil {
            intent.isWriteIntent = true
            if intent.destination == .none {
                intent.destination = .file
            }
        }

        // 内部“仅打开/开局但不玩”的导航子回合绝不进入持续游戏或放宽预算。
        if isDedicatedNavigationSubstep(trimmed) {
            return TaskExecutionSpec(
                goal: trimmed,
                continuationMode: .standard,
                allowedOperations: .interactive,
                stopCondition: .goalCompleted,
                budget: TaskExecutionBudget(
                    maxStepsPerTurn: baseMaxSteps,
                    turnTimeLimit: baseTurnTimeLimit,
                    realtimeWatchdogSeconds: 35
                ),
                intent: intent
            )
        }

        // 1. 仅当明确要求“玩游戏到结束 / 玩一局某游戏”时，才启用 `.playGameUntilEnd` + `.gameOver`。
        if isExplicitPlayGameUntilEnd(lower) {
            let maxSteps = baseMaxSteps >= 12 ? max(baseMaxSteps, 80) : baseMaxSteps
            let timeLimit = baseTurnTimeLimit >= .seconds(60) ? max(baseTurnTimeLimit, .seconds(180)) : baseTurnTimeLimit
            return TaskExecutionSpec(
                goal: trimmed,
                continuationMode: .playGameUntilEnd,
                allowedOperations: .interactive,
                stopCondition: .gameOver,
                budget: TaskExecutionBudget(
                    maxStepsPerTurn: maxSteps,
                    turnTimeLimit: timeLimit,
                    realtimeWatchdogSeconds: 28
                ),
                intent: intent
            )
        }

        // 2. 非游戏“直到看到/找到/出现 X”类持续操作：允许持续滚动/翻页，但绝不采用游戏结束信号。
        if let visibleTarget = extractUntilVisibleTarget(from: trimmed) {
            let maxSteps = baseMaxSteps >= 12 ? max(baseMaxSteps, 32) : baseMaxSteps
            let timeLimit = baseTurnTimeLimit >= .seconds(60) ? max(baseTurnTimeLimit, .seconds(120)) : baseTurnTimeLimit
            let allowed: TaskAllowedOperations = intent.isWriteIntent ? .readAndWrite : .readOnly
            return TaskExecutionSpec(
                goal: trimmed,
                continuationMode: .untilCondition,
                allowedOperations: allowed,
                stopCondition: .targetVisible(target: visibleTarget),
                budget: TaskExecutionBudget(
                    maxStepsPerTurn: maxSteps,
                    turnTimeLimit: timeLimit,
                    realtimeWatchdogSeconds: 30
                ),
                intent: intent
            )
        }

        // 3. 数值/尺寸/宽度等属性修改请求（例如“将图片宽度改为 2048 像素”）：必须回读核对数值，绝不误判为 2048 游戏。
        if let expectedValue = extractExpectedNumericReadback(from: trimmed) {
            return TaskExecutionSpec(
                goal: trimmed,
                continuationMode: .standard,
                allowedOperations: .readAndWrite,
                stopCondition: .valueReadback(expectedValue: expectedValue),
                budget: TaskExecutionBudget(
                    maxStepsPerTurn: baseMaxSteps,
                    turnTimeLimit: baseTurnTimeLimit,
                    realtimeWatchdogSeconds: 35
                ),
                intent: intent
            )
        }

        // 4. 其余常规任务：按读写意图区分允许操作；电子表格多单元格填写与框线设置放宽单轮步数避免半截截断。
        let allowed: TaskAllowedOperations
        if intent.isWriteIntent {
            allowed = .readAndWrite
        } else if isReadOnlyQuery(lower) {
            allowed = .readOnly
        } else {
            allowed = .interactive
        }
        let isSpreadsheetEdit = isSpreadsheetEditRequest(lower, isWriteIntent: intent.isWriteIntent)
        let effectiveMaxSteps = (isSpreadsheetEdit && baseMaxSteps >= 12) ? max(baseMaxSteps, 28) : baseMaxSteps
        return TaskExecutionSpec(
            goal: trimmed,
            continuationMode: .standard,
            allowedOperations: allowed,
            stopCondition: .goalCompleted,
            budget: TaskExecutionBudget(
                maxStepsPerTurn: effectiveMaxSteps,
                turnTimeLimit: baseTurnTimeLimit,
                realtimeWatchdogSeconds: 35
            ),
            intent: intent,
            fileTaskSpec: fileTaskSpec
        )
    }

    /// 依据当前停止条件生成续跑提示，避免非游戏任务收到“until Game Over”误导。
    public func resumePrompt(taskID: String, completedSummary: String) -> String {
        switch stopCondition {
        case .gameOver:
            return "Completed a batch of steps; the continuous game is NOT finished yet. Continue by passing task_id=\"\(taskID)\" from the current screen until Game Over."
        case let .targetVisible(target):
            return "Task paused for realtime keepalive with task_id=\"\(taskID)\". Target \"\(target)\" is NOT visible yet. Already completed: [\(completedSummary)]. Pass task_id=\"\(taskID)\" to keep searching from the current screen until \"\(target)\" is visible or report a blocker."
        case let .valueReadback(expectedValue):
            return "Task paused for realtime keepalive with task_id=\"\(taskID)\". Already completed: [\(completedSummary)]. Pass task_id=\"\(taskID)\" to finish and read back value \"\(expectedValue)\" before reporting done."
        case .goalCompleted:
            return "Task paused for realtime keepalive with task_id=\"\(taskID)\". Already completed: [\(completedSummary)]. Pass task_id=\"\(taskID)\" to resume ONLY remaining steps; do NOT recreate documents or paste again."
        }
    }

    /// 严格判断是否为明确要求“玩游戏直到结束”的请求：
    /// 单独出现“2048”或“直到”绝不足以触发游戏结束逻辑，必须具备明确的玩游戏语义。
    private static func isExplicitPlayGameUntilEnd(_ lower: String) -> Bool {
        // 先排除明显的尺寸/像素/分辨率修改语境（如“将图片宽度改为 2048 像素”）。
        let nonGameMeasurement = ["像素", "宽度", "高度", "尺寸", "分辨率", "大小", "图片", "照片", "px", "width", "height", "resize", "pixel"]
        let explicitPlayVerbs = [
            "玩游戏", "帮我玩", "自动玩", "继续玩", "玩一局", "玩到", "玩完", "打完", "通关", "游戏结束",
            "玩2048", "玩 2048", "玩切水果", "玩 切水果", "一局2048", "一局 2048", "一局切水果",
            "play until", "keep playing", "until game over", "auto play", "autoplay", "play a round", "play 2048",
        ]
        if explicitPlayVerbs.contains(where: { lower.contains($0) }) {
            return true
        }
        // 组合语义：同时有“玩/play”与持续/局数/游戏词，且非尺寸测量修改。
        let hasPlayVerb = lower.contains("玩") || lower.contains("play")
        let hasGameOrEndCue = ["游戏", "一局", "结束", "直到", "一直", "持续", "2048", "切水果", "game", "until", "end", "over"]
            .contains { lower.contains($0) }
        if hasPlayVerb && hasGameOrEndCue && !nonGameMeasurement.contains(where: { lower.contains($0) }) {
            return true
        }
        return false
    }

    /// 提取“直到看到 / 直到出现 / 直到找到 / until ... is visible”后的目标短语。
    private static func extractUntilVisibleTarget(from text: String) -> String? {
        let patterns = [
            #"(?:直到|直至)\s*(?:看到|见到|找到|出现|显示|露出)\s*([^，。！？,.!?\n]{1,32})"#,
            #"(?:until|till)\s+(?:you\s+)?(?:see|find|seeing|finding)\s+([^,.!?\n]{1,40})"#,
        ]
        let ns = text as NSString
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges > 1 else {
                continue
            }
            let raw = ns.substring(with: match.range(at: 1))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            if !raw.isEmpty {
                return raw
            }
        }
        return nil
    }

    /// 提取修改宽度/高度/尺寸/亮度/音量等数值类请求中的目标数值（例如“将图片宽度改为 2048 像素” -> `"2048"`，“把屏幕亮度调到 90%” -> `"90"`）。
    private static func extractExpectedNumericReadback(from text: String) -> String? {
        let lower = text.lowercased()
        let editCues = ["改为", "改成", "修改为", "修改成", "设为", "设置成", "调整为", "调整成", "调整到", "调到", "调为", "调成", "缩至", "缩放到", "set to", "change to", "resize to", "to "]
        let attrCues = ["宽度", "高度", "尺寸", "像素", "分辨率", "字号", "大小", "比例", "亮度", "音量", "声音", "透明度", "缩放", "%", "width", "height", "size", "px", "pixel", "brightness", "volume", "opacity"]
        guard editCues.contains(where: { lower.contains($0) }),
              attrCues.contains(where: { lower.contains($0) }) else {
            return nil
        }
        let ns = text as NSString
        guard let regex = try? NSRegularExpression(pattern: #"(?:改为|改成|修改为|修改成|设为|设置成|调整为|调整成|调整到|调到|调为|调成|缩至|缩放到|to)\s*(\d+(?:\.\d+)?)"#, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else {
            return nil
        }
        let value = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func isReadOnlyQuery(_ lower: String) -> Bool {
        let readSignals = [
            "总结", "概括", "告诉我", "查看", "看看", "读一下", "读出", "有什么", "是多少", "几", "哪里",
            "summarize", "read ", "tell me", "what is", "show me",
        ]
        return readSignals.contains { lower.contains($0) }
    }

    /// 识别电子表格多单元格填表/制表/加框线请求，单轮步数预算适当放宽，避免敲 6 个格就触发 12 步上限。
    private static func isSpreadsheetEditRequest(_ lower: String, isWriteIntent: Bool) -> Bool {
        let spreadsheetCues = ["表格", "excel", "wps", "numbers", "单元格", "框线", "边框", "spreadsheet", "worksheet"]
        guard spreadsheetCues.contains(where: { lower.contains($0) }) else { return false }
        let editCues = ["做", "建", "填", "写", "输入", "加上", "添加", "设置", "框线", "边框", "表头", "列", "行", "fill", "border", "create", "edit"]
        return isWriteIntent || editCues.contains(where: { lower.contains($0) })
    }
}

/// 跳过完成验证的显式作用域：限制豁免范围，仅允许专用流程内部的纯导航前置子步骤使用。
public enum CompletionVerificationBypassScope: Equatable, Hashable, Sendable {
    case none
    case dedicatedPipelineNavigationSubstep
}
