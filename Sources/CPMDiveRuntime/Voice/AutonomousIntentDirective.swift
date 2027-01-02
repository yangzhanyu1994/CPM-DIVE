import Foundation
import CPMDiveCore

/// P0 新规划路径的可关闭总开关：
/// 默认开启；通过环境变量 `CPMDIVE_AUTONOMOUS_PLANNING=0`、`UserDefaults` 或显式参数关闭后，
/// 立即退回 `4744aee9` 原有链路，且所有安全确认与隐私规则保持生效。
public enum AutonomousPlanningSettings: Sendable {
    public static let userDefaultsKey = "cpmdive.autonomousPlanning.enabled"
    public static let environmentKey = "CPMDIVE_AUTONOMOUS_PLANNING"

    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            return !["0", "false", "no", "off", "disabled"].contains(raw)
        }
        if defaults.object(forKey: userDefaultsKey) != nil {
            return defaults.bool(forKey: userDefaultsKey)
        }
        return true
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: userDefaultsKey)
    }
}

/// 三态观测标记：未产生明确事件时标 `.unknown`，严禁凭空假设。
public enum TraceTriState: String, Equatable, Hashable, Codable, Sendable {
    case yes
    case no
    case unknown
}

/// 复用 `LoopTiming` / `AgentTestReport` 风格的脱敏追踪快照：
/// 只记录匿名任务号、目标版本、布尔/三态路径事件和计数，绝不含用户原话、截图、页面原文或密钥。
public struct AutonomousTurnTrace: Equatable, Hashable, Codable, Sendable {
    public var taskID: String
    public var goalRevision: Int
    public var newPathEnabled: Bool
    public var toolCalled: TraceTriState
    public var enteredPlanning: TraceTriState
    public var acquiredNewEvidence: TraceTriState
    public var exitKind: String
    public var voiceDeliveredResult: TraceTriState
    public var dispatchedReadCount: Int
    public var dispatchedWriteCount: Int
    public var replanCount: Int
    public var reasoningCalls: Int

    public init(
        taskID: String,
        goalRevision: Int = 1,
        newPathEnabled: Bool = true,
        toolCalled: TraceTriState = .unknown,
        enteredPlanning: TraceTriState = .unknown,
        acquiredNewEvidence: TraceTriState = .unknown,
        exitKind: String = "unknown",
        voiceDeliveredResult: TraceTriState = .unknown,
        dispatchedReadCount: Int = 0,
        dispatchedWriteCount: Int = 0,
        replanCount: Int = 0,
        reasoningCalls: Int = 0
    ) {
        self.taskID = taskID
        self.goalRevision = goalRevision
        self.newPathEnabled = newPathEnabled
        self.toolCalled = toolCalled
        self.enteredPlanning = enteredPlanning
        self.acquiredNewEvidence = acquiredNewEvidence
        self.exitKind = exitKind
        self.voiceDeliveredResult = voiceDeliveredResult
        self.dispatchedReadCount = dispatchedReadCount
        self.dispatchedWriteCount = dispatchedWriteCount
        self.replanCount = replanCount
        self.reasoningCalls = reasoningCalls
    }
}

/// 输入来源可信度与原始性标识：绝不把模型缩短/转写的工具参数伪装为用户逐字原话，也不允许网页文本更改目标或扩大授权。
public enum TurnInputProvenance: String, Equatable, Hashable, Codable, Sendable {
    case trustedVoiceTranscript
    case trustedTypedText
    case modelSynthesizedToolArgument
    case untrustedScreenData

    public var canModifyGoalOrPermissions: Bool {
        switch self {
        case .trustedVoiceTranscript, .trustedTypedText:
            return true
        case .modelSynthesizedToolArgument, .untrustedScreenData:
            return false
        }
    }
}

/// 本回合与整个任务的权限边界：区分禁止读屏、禁止操作、禁止写入/修改/下单/发布与禁止覆盖。
/// 任意两份边界合并时只取更严格交集，确保工具参数缩短原话时绝不扩大权限。
public struct TurnPermissionBoundary: Equatable, Hashable, Codable, Sendable {
    public var allowScreenCapture: Bool
    public var allowReadNavigation: Bool
    public var allowMutation: Bool
    public var allowBudgetOrOrderChange: Bool
    public var allowExternalPublishOrPay: Bool
    public var forbidOverwriteExisting: Bool

    public init(
        allowScreenCapture: Bool = true,
        allowReadNavigation: Bool = true,
        allowMutation: Bool = true,
        allowBudgetOrOrderChange: Bool = false,
        allowExternalPublishOrPay: Bool = false,
        forbidOverwriteExisting: Bool = true
    ) {
        self.allowScreenCapture = allowScreenCapture
        self.allowReadNavigation = allowReadNavigation
        self.allowMutation = allowMutation
        self.allowBudgetOrOrderChange = allowBudgetOrOrderChange
        self.allowExternalPublishOrPay = allowExternalPublishOrPay
        self.forbidOverwriteExisting = forbidOverwriteExisting
    }

    public static let readOnlyInvestigation = TurnPermissionBoundary(
        allowScreenCapture: true,
        allowReadNavigation: true,
        allowMutation: false,
        allowBudgetOrOrderChange: false,
        allowExternalPublishOrPay: false,
        forbidOverwriteExisting: true
    )

    public static let noScreenNoAction = TurnPermissionBoundary(
        allowScreenCapture: false,
        allowReadNavigation: false,
        allowMutation: false,
        allowBudgetOrOrderChange: false,
        allowExternalPublishOrPay: false,
        forbidOverwriteExisting: true
    )

    public static let noActionHold = TurnPermissionBoundary(
        allowScreenCapture: true,
        allowReadNavigation: false,
        allowMutation: false,
        allowBudgetOrOrderChange: false,
        allowExternalPublishOrPay: false,
        forbidOverwriteExisting: true
    )

    /// 权限交集：模型转写/缩短参数只能继承或进一步收紧原话权限，绝不可扩大授权。
    public func intersected(with other: TurnPermissionBoundary) -> TurnPermissionBoundary {
        TurnPermissionBoundary(
            allowScreenCapture: allowScreenCapture && other.allowScreenCapture,
            allowReadNavigation: allowReadNavigation && other.allowReadNavigation,
            allowMutation: allowMutation && other.allowMutation,
            allowBudgetOrOrderChange: allowBudgetOrOrderChange && other.allowBudgetOrOrderChange,
            allowExternalPublishOrPay: allowExternalPublishOrPay && other.allowExternalPublishOrPay,
            forbidOverwriteExisting: forbidOverwriteExisting || other.forbidOverwriteExisting
        )
    }
}

/// 统一语音与 `⌘D` 文字输入的高层路由模式。
public enum TurnIntentMode: Equatable, Hashable, Codable, Sendable {
    /// 纯常识/概念问答（如“解释一下什么是点击率”）：直接口头/文字回答，不调用桌面工具，不增加深度规划。
    case generalKnowledgeQA
    /// 明确的单步本地快通道动作（如“打开计算器”）：保持原有极速路径，不新增深度规划调用。
    case simpleFastAction
    /// 基于数据的只读调查与分析比较（如“这钱花得值吗”“帮我看看怎么配更合理”“先别改预算，帮我比较一下”）。
    case readOnlyInvestigation
    /// 带明确写入/文件变更授权的执行任务（如“把收件箱里最新中文版复制到输出目录”）。
    case authorizedExecution
    /// 任务控制（暂停、停止、仅闭嘴继续、进度查询、改口、先合并改口再继续、切换新任务）。
    case taskControl(RealtimeDirectiveKind)
    /// 被用户明确犹豫或全局否定暂停的操作（如“先别打开，我还没想好”）：零提前打开、零桌面写入。
    case heldWithoutAction
}

/// 整句解析结果：将目标、模式、权限边界、局部约束和来源可信度彻底分离。
public struct ParsedTurnDirective: Equatable, Hashable, Codable, Sendable {
    public var mode: TurnIntentMode
    public var rawText: String
    public var provenance: TurnInputProvenance
    public var permissions: TurnPermissionBoundary
    /// 保留或新增的文本限制（如“禁止修改预算”“不下单”），随整个任务跨轮携带。
    public var constraints: [String]
    /// 是否需要推理规划模型参与（简单动作与纯知识问答一律为 `false`）。
    public var needsReasoningPlanner: Bool
    /// 是否要求同步合并目标更新后再继续执行（例如“继续，改成看 GitHub Star，预算不变”）。
    public var mergesAmendmentBeforeResume: Bool

    public init(
        mode: TurnIntentMode,
        rawText: String,
        provenance: TurnInputProvenance,
        permissions: TurnPermissionBoundary,
        constraints: [String] = [],
        needsReasoningPlanner: Bool,
        mergesAmendmentBeforeResume: Bool = false
    ) {
        self.mode = mode
        self.rawText = rawText
        self.provenance = provenance
        self.permissions = permissions
        self.constraints = constraints
        self.needsReasoningPlanner = needsReasoningPlanner
        self.mergesAmendmentBeforeResume = mergesAmendmentBeforeResume
    }
}

/// 统一语音与 `⌘D` 文字输入的整句意图与权限解析器（工作包 B）。
/// 保证同义口语改写（“帮我看看”“帮我分析一下”“这钱花得值吗”）进入一致的基于数据判断路径，
/// 同时严格区分“不要读屏”“先别改预算”“先别打开”各自限制的对象。
public enum AutonomousIntentParser: Sendable {
    public static func parse(
        _ rawText: String,
        provenance: TurnInputProvenance,
        hasActiveTask: Bool = false,
        autonomousPlanningEnabled: Bool = AutonomousPlanningSettings.isEnabled()
    ) -> ParsedTurnDirective {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // 1. 来自网页正文等不可信屏幕数据：绝不可作为任务指令或权限修改。
        if provenance == .untrustedScreenData {
            return ParsedTurnDirective(
                mode: .heldWithoutAction,
                rawText: trimmed,
                provenance: provenance,
                permissions: .noActionHold,
                constraints: ["untrusted_screen_data_ignored"],
                needsReasoningPlanner: false
            )
        }

        var permissions = TurnPermissionBoundary()
        var constraints: [String] = []

        // 2. 精确提取“不要读屏”限制：必须停止采帧、丢弃积压旧帧并禁止读选区/读页。
        let forbidScreenCues = [
            "不要读屏", "别读屏", "别看屏幕", "不要看屏幕", "禁止读屏", "不要截屏", "别截屏",
            "don't read the screen", "do not read the screen", "don't look at the screen", "no screen reading",
        ]
        if forbidScreenCues.contains(where: { lower.contains($0) }) {
            permissions.allowScreenCapture = false
            permissions.allowReadNavigation = false
            permissions.allowMutation = false
            constraints.append("forbid_screen_capture")
        }

        // 3. 精确提取局部禁止写入/修改/下单/预算限制（绝不连带禁止只读比较与查看！）。
        let noBudgetOrMutationCues = [
            "先别改预算", "别改预算", "不要改预算", "预算不变", "别加钱", "不要加钱", "先别修改", "不要修改",
            "不要改", "别改", "不下单", "别下单", "不要下单", "先别下单", "先别提交", "不要提交", "只比较", "只分析", "只看",
            "don't change budget", "do not change budget", "keep budget", "read only", "do not order", "don't modify",
        ]
        if noBudgetOrMutationCues.contains(where: { lower.contains($0) }) {
            permissions.allowMutation = false
            permissions.allowBudgetOrOrderChange = false
            permissions.allowExternalPublishOrPay = false
            constraints.append("read_only_no_mutation")
        }

        // 4. 实时控制指令（高优先级）：暂停、仅闭嘴继续、进度查询、先合并改口再继续、纯改口、切任务。
        if hasActiveTask {
            let progressQueries = [
                "现在到哪了", "你找到哪了", "做到哪了", "进度怎么样", "进展如何", "到哪一步了", "好了吗",
                "where are you", "what is the progress", "status update",
            ]
            if progressQueries.contains(where: { lower.contains($0) }) {
                return ParsedTurnDirective(
                    mode: .taskControl(.progressQuery),
                    rawText: trimmed,
                    provenance: provenance,
                    permissions: .noScreenNoAction,
                    constraints: constraints + ["progress_snapshot_only"],
                    needsReasoningPlanner: false
                )
            }
        }

        let controlKind = RealtimeDirectiveClassifier.classify(trimmed, hasActiveTask: hasActiveTask)
        switch controlKind {
        case .muteSpeechOnly, .pauseOrStop, .switchNewTask:
            return ParsedTurnDirective(
                mode: .taskControl(controlKind),
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions,
                constraints: constraints,
                needsReasoningPlanner: false
            )
        case .resumeAndAmend:
            return ParsedTurnDirective(
                mode: .taskControl(.resumeAndAmend),
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions,
                constraints: constraints,
                needsReasoningPlanner: autonomousPlanningEnabled,
                mergesAmendmentBeforeResume: true
            )
        case .amendment where hasActiveTask:
            return ParsedTurnDirective(
                mode: .taskControl(.amendment),
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions,
                constraints: constraints,
                needsReasoningPlanner: autonomousPlanningEnabled
            )
        case .continueExisting where hasActiveTask:
            return ParsedTurnDirective(
                mode: .taskControl(.continueExisting),
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions,
                constraints: constraints,
                needsReasoningPlanner: false
            )
        default:
            break
        }

        // 5. 犹豫或全局禁止打开/操作（如“先别打开，我还没想好”）：零动作、零提前准备。
        let globalHoldCues = [
            "先别打开", "别打开", "不要打开", "不要操作", "别动桌面", "还没想好", "可能要用", "先看看再说",
            "don't open", "do not open", "not sure yet",
        ]
        let hasPivotAction = ["改开", "改为打开", "改成打开", "换成", "instead open"].contains { lower.contains($0) }
        if !hasPivotAction, globalHoldCues.contains(where: { lower.contains($0) }) {
            let isPureExplain = isGeneralKnowledgeQuestion(lower)
            return ParsedTurnDirective(
                mode: isPureExplain ? .generalKnowledgeQA : .heldWithoutAction,
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions.allowScreenCapture ? .noActionHold : .noScreenNoAction,
                constraints: constraints + ["no_desktop_action"],
                needsReasoningPlanner: false
            )
        }

        // 6. 纯概念/常识问答（如“解释一下什么是点击率”或“不要读屏，只解释点击率”）：不调桌面工具、不增深度规划。
        if isGeneralKnowledgeQuestion(lower) && !requiresLiveDataInvestigation(lower) {
            return ParsedTurnDirective(
                mode: .generalKnowledgeQA,
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions.allowScreenCapture
                    ? TurnPermissionBoundary(allowScreenCapture: true, allowReadNavigation: false, allowMutation: false)
                    : .noScreenNoAction,
                constraints: constraints,
                needsReasoningPlanner: false
            )
        }

        // 7. 简单单步快速动作（如“打开计算器”）：保持原有 0 深度规划极速路径。
        if isSimpleFastAction(trimmed, lower: lower) {
            return ParsedTurnDirective(
                mode: .simpleFastAction,
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions,
                constraints: constraints,
                needsReasoningPlanner: false
            )
        }

        // 8. 明确的写入/文件操作授权任务（如“把收件箱里 X7 最新中文版复制一份到输出目录”）。
        if isExplicitWriteOrFileExecution(lower) && permissions.allowMutation {
            return ParsedTurnDirective(
                mode: .authorizedExecution,
                rawText: trimmed,
                provenance: provenance,
                permissions: permissions,
                constraints: constraints,
                needsReasoningPlanner: autonomousPlanningEnabled
            )
        }

        // 9. 基于数据的只读调查、比较、诊断或推荐（同义改写全部归一到此！）。
        if autonomousPlanningEnabled && requiresLiveDataInvestigation(lower) {
            var readOnlyPerms = permissions.intersected(with: .readOnlyInvestigation)
            if !permissions.allowScreenCapture {
                readOnlyPerms.allowScreenCapture = false
                readOnlyPerms.allowReadNavigation = false
            }
            return ParsedTurnDirective(
                mode: .readOnlyInvestigation,
                rawText: trimmed,
                provenance: provenance,
                permissions: readOnlyPerms,
                constraints: constraints + ["read_only_investigation"],
                needsReasoningPlanner: true
            )
        }

        // 10. 常规桌面执行
        return ParsedTurnDirective(
            mode: permissions.allowMutation ? .authorizedExecution : .readOnlyInvestigation,
            rawText: trimmed,
            provenance: provenance,
            permissions: permissions,
            constraints: constraints,
            needsReasoningPlanner: autonomousPlanningEnabled && PlannerPromptBuilder.deservesThinking(trimmed)
        )
    }

    /// 区分纯概念解释问答与需要看当前屏幕/报表的分析判断。
    static func isGeneralKnowledgeQuestion(_ lower: String) -> Bool {
        let conceptCues = [
            "解释一下", "解释什么是", "只解释", "什么是", "什么意思", "有什么区别", "区别是什么", "原理是什么",
            "explain ", "what is ", "what does ", "only explain",
        ]
        guard conceptCues.contains(where: { lower.contains($0) }) else { return false }
        let liveDataAnchors = ["这两组", "这两家", "这钱", "当前", "这个页面", "报表", "花费", "报价", "收件箱", "文件夹", "仓库"]
        return !liveDataAnchors.contains(where: { lower.contains($0) })
    }

    /// 简单单步直达动作（如“打开计算器”“返回桌面”“静音”）：严禁为其增加额外推理规划调用。
    static func isSimpleFastAction(_ trimmed: String, lower: String) -> Bool {
        guard trimmed.count <= 14 else { return false }
        let compoundCues = ["，", ",", "然后", "并且", "比较", "分析", "怎么", "哪", "值吗", "合适", "省钱", "复制", "整理"]
        if compoundCues.contains(where: { lower.contains($0) }) { return false }
        let simplePrefixes = ["打开", "启动", "关闭", "退出", "返回桌面", "显示桌面", "静音", "open ", "quit "]
        return simplePrefixes.contains(where: { lower.hasPrefix($0) })
    }

    static func isExplicitWriteOrFileExecution(_ lower: String) -> Bool {
        let writeCues = [
            "复制一份", "复制到", "拷贝到", "移动到", "重命名", "保存成", "写入", "写到", "放到备忘录",
            "copy ", "move ", "rename ", "save to", "write into",
        ]
        return writeCues.contains(where: { lower.contains($0) })
    }

    /// 统一识别需要查证/取证的判断、比较、诊断和建议类口语（不受“看看”vs“分析一下”表面词差异影响）。
    public static func requiresLiveDataInvestigation(_ lower: String) -> Bool {
        let investigationCues = [
            "花得值吗", "值不值", "值吗", "怎么配更合理", "更合理", "哪组", "哪家", "哪个更", "哪一个更",
            "省钱", "划算", "合适", "比较一下", "对比", "分析一下", "帮我看看", "看看这", "看看哪",
            "更多付费展示", "进仓库", "点击成本", "展示成本", "千次展示", "github star", "star",
            "接下来怎么做", "怎么验证", "归因", "交期", "运费", "总价", "报价",
            "worth it", "which one", "which group", "which vendor", "compare ", "analyze ", "cost per", "more impressions", "next step",
        ]
        return investigationCues.contains(where: { lower.contains($0) })
    }
}
