import Foundation

/// D3.1 主动反馈事件类别：区分应静默的普通操作、可合并的阶段进展、必须暂停一次提问的冲突、以及同版本只报一次的终态。
public enum ProactiveFeedbackKind: String, Hashable, Codable, Sendable {
    /// 普通滚动、切窗或广告动画：仅轻量更新 UI，绝不注入语音或发声。
    case routineUI = "routine_ui"
    /// 阶段完成（如“已找到中文版本，正在核对文件”）：有新事实才推，说话时延后并合并旧进度。
    case stageCompleted = "stage_completed"
    /// 发现文件冲突/高危阻碍（如桌面已有同名文件）：先暂停保存，只提问一次，未答复不覆盖。
    case fileConflict = "file_conflict"
    /// 结果已核实或失败终态：同一版本只报一次；失败须指明缺少哪项证据。
    case verifiedTerminal = "verified_terminal"
    /// 画面不可信/失联提示：允许暂停或切换纯音频会话。
    case visualDegraded = "visual_degraded"
}

/// D3.1 脱敏主动反馈事实：只携带匿名任务号、目标版本、序号与脱敏事实摘要，绝不携带原始口述/屏幕正文/密钥。
public struct ProactiveFeedbackEvent: Hashable, Codable, Sendable {
    public var taskID: String
    public var revision: Int
    public var seq: Int
    public var kind: ProactiveFeedbackKind
    public var factSummary: String
    public var missingEvidence: String?
    public var boundTarget: String?
    public var boundAction: String?

    public var eventID: String {
        "\(taskID):r\(revision):s\(seq)"
    }

    public init(
        taskID: String,
        revision: Int,
        seq: Int,
        kind: ProactiveFeedbackKind,
        factSummary: String,
        missingEvidence: String? = nil,
        boundTarget: String? = nil,
        boundAction: String? = nil
    ) {
        self.taskID = taskID
        self.revision = revision
        self.seq = seq
        self.kind = kind
        self.factSummary = factSummary
        self.missingEvidence = missingEvidence
        self.boundTarget = boundTarget
        self.boundAction = boundAction
    }
}

/// 服务端消费状态：无唯一可关联回执时必须明确保留 `.unknown`，绝不靠后续单元或播报伪造 `.consumed`。
public enum ProactiveConsumptionStatus: String, Hashable, Codable, Sendable {
    case unknown
    case consumed
    case rejected
}

/// D3.1 四个独立交付状态：回执只表明服务端处理，绝不能证明用户听见或同意；中途打断单列。
public struct ProactiveFeedbackDeliveryState: Hashable, Codable, Sendable {
    public var eventID: String
    public var taskID: String
    public var revision: Int
    public var seq: Int
    public var kind: ProactiveFeedbackKind
    public var boundTarget: String?
    public var boundAction: String?
    /// 1. 客户端已通过 `input.standalone_event` 成功发出。
    public var sent: Bool
    /// 2. 服务端消费回执状态（`.unknown` / `.consumed` / `.rejected`；绝不代表用户听见或同意）。
    public var consumptionStatus: ProactiveConsumptionStatus
    /// 兼容快捷布尔读取：仅当存在唯一关联的已消费回执时为 `true`。
    public var serverConsumed: Bool { consumptionStatus == .consumed }
    /// 3. 本地已开始播放该事件的内容。
    public var spoken: Bool
    /// 3b. 该事件播报中途是否被打断（单列区分）。
    public var spokenInterrupted: Bool
    /// 4. 用户针对该当前目标与动作做出了明确确认。
    public var userConfirmed: Bool

    public init(event: ProactiveFeedbackEvent) {
        self.eventID = event.eventID
        self.taskID = event.taskID
        self.revision = event.revision
        self.seq = event.seq
        self.kind = event.kind
        self.boundTarget = event.boundTarget
        self.boundAction = event.boundAction
        self.sent = false
        self.consumptionStatus = .unknown
        self.spoken = false
        self.spokenInterrupted = false
        self.userConfirmed = false
    }
}

/// D3.1 区分“分段暂停（可凭原 task_id 受控继续）”与“仍在执行（不触发盲目重试）”。
public enum MiniCPMResumeEligibility: String, Hashable, Codable, Sendable {
    /// 仍在后台执行，等待本地事件推进展，严禁盲目重试。
    case inProgressDoNotRetry = "in_progress"
    /// 达到切片预算分段暂停，可凭原 `task_id` 受控继续。
    case pausedSegmentResumable = "paused_segment"
    /// 已暂停接管，须先由用户明确恢复再重读屏幕。
    case pausedByTakeover = "paused_takeover"
    /// 已终结，不得重试或复活。
    case terminal = "terminal"

    public var allowsModelResumeWithTaskID: Bool {
        self == .pausedSegmentResumable
    }
}

/// 将专用流程状态回调安全转换为脱敏主动反馈事件，过滤个人路径与长正文。
public enum ProactiveFeedbackSanitizer: Sendable {
    public static func fromDedicatedStatus(
        taskID: String,
        revision: Int,
        seq: Int,
        rawStatus: String
    ) -> ProactiveFeedbackEvent {
        let lower = rawStatus.lowercased()
        let kind: ProactiveFeedbackKind
        let fact: String
        if lower.contains("滚") || lower.contains("切") || lower.contains("scroll") || lower.contains("switch") {
            kind = .routineUI
            fact = "ui_navigation_step"
        } else if lower.contains("冲突") || lower.contains("同名") || lower.contains("conflict") || lower.contains("overwrite") {
            kind = .fileConflict
            fact = "file_conflict_detected"
        } else if lower.contains("完成") || lower.contains("写入") || lower.contains("done") || lower.contains("saved") {
            kind = .stageCompleted
            fact = "stage_verified_progress"
        } else {
            kind = .stageCompleted
            fact = "stage_progress_updated"
        }
        return ProactiveFeedbackEvent(
            taskID: taskID,
            revision: revision,
            seq: seq,
            kind: kind,
            factSummary: fact
        )
    }
}

/// D3.1 主动反馈协调器：按 `(taskID, revision, seq)` 去重与防乱序、跟踪四态、执行静默/延后合并/单次提问与旧确认作废。
public struct ProactiveFeedbackCoordinator: Sendable {
    public enum EnqueueDecision: Equatable, Sendable {
        case sendNow(ProactiveFeedbackEvent)
        case deferredWhileUserSpeaking(eventID: String)
        case suppressedDisabled
        case suppressedRoutineUI
        case suppressedMutedRoutineSpeech
        case droppedDuplicateOrOutOfOrder
        case droppedStaleRevision
        case droppedDuplicateConflictPrompt
        case droppedDuplicateTerminalReport
    }

    public struct Metrics: Hashable, Codable, Sendable {
        public var sentCount: Int = 0
        public var serverConsumedCount: Int = 0
        public var spokenCount: Int = 0
        public var userConfirmedCount: Int = 0
        public var duplicateDroppedCount: Int = 0
        public var mergedStageCount: Int = 0
    }

    private var statesByEventID: [String: ProactiveFeedbackDeliveryState] = [:]
    private var latestRevisionByTask: [String: Int] = [:]
    private var highestSeqByTaskRevision: [String: Int] = [:]
    private var promptedConflicts: Set<String> = []
    private var reportedTerminals: Set<String> = []
    /// 用户说话期间被延后的阶段进展（同任务只保留最新一条，旧进度自动合并覆盖）。
    private var deferredStageByTask: [String: ProactiveFeedbackEvent] = [:]
    /// 等待播报归属的最近已发事件 ID 队列。
    private var awaitingSpeechEventIDs: [String] = []
    public private(set) var metrics = Metrics()

    public init() {}

    public mutating func reset() {
        statesByEventID.removeAll(keepingCapacity: false)
        latestRevisionByTask.removeAll(keepingCapacity: false)
        highestSeqByTaskRevision.removeAll(keepingCapacity: false)
        promptedConflicts.removeAll(keepingCapacity: false)
        reportedTerminals.removeAll(keepingCapacity: false)
        deferredStageByTask.removeAll(keepingCapacity: false)
        awaitingSpeechEventIDs.removeAll(keepingCapacity: false)
        metrics = Metrics()
    }

    /// 当目标改口/版本升级时调用：使旧版本的未确认与旧确认自动失效，并清理旧版本延后队列。
    public mutating func invalidatePriorRevisions(taskID: String, activeRevision: Int) {
        let existing = latestRevisionByTask[taskID] ?? 0
        if activeRevision > existing {
            latestRevisionByTask[taskID] = activeRevision
        }
        if let deferred = deferredStageByTask[taskID], deferred.revision < activeRevision {
            deferredStageByTask.removeValue(forKey: taskID)
        }
        for (id, var state) in statesByEventID where state.taskID == taskID && state.revision < activeRevision {
            state.userConfirmed = false
            statesByEventID[id] = state
        }
    }

    public mutating func submit(
        _ event: ProactiveFeedbackEvent,
        proactiveEnabled: Bool,
        userSpeaking: Bool,
        routineSpeechSuppressed: Bool
    ) -> EnqueueDecision {
        // 1. 普通滚动/切窗永不发声。
        if event.kind == .routineUI {
            return .suppressedRoutineUI
        }

        // 2. 独立开关关闭时不主动注入（确认卡由本地 UI 保持可见）。
        if !proactiveEnabled {
            return .suppressedDisabled
        }

        // 3. 拒绝旧版本事件（防改口后迟到事件污染当前对话）。
        if let latestRev = latestRevisionByTask[event.taskID], event.revision < latestRev {
            metrics.duplicateDroppedCount += 1
            return .droppedStaleRevision
        }
        latestRevisionByTask[event.taskID] = max(latestRevisionByTask[event.taskID] ?? 0, event.revision)

        // 4. 按 (taskID, revision, seq) 去重并拒绝乱序旧序号。
        let taskRevKey = "\(event.taskID)#\(event.revision)"
        if statesByEventID[event.eventID] != nil {
            metrics.duplicateDroppedCount += 1
            return .droppedDuplicateOrOutOfOrder
        }
        if let highest = highestSeqByTaskRevision[taskRevKey], event.seq <= highest {
            metrics.duplicateDroppedCount += 1
            return .droppedDuplicateOrOutOfOrder
        }

        // 5. “别说了，继续做”后抑制普通阶段进度语音，但绝不抑制文件冲突与终态。
        if routineSpeechSuppressed && event.kind == .stageCompleted {
            highestSeqByTaskRevision[taskRevKey] = event.seq
            return .suppressedMutedRoutineSpeech
        }

        // 6. 文件冲突：同一 (taskID, revision, target) 只提问一次。
        if event.kind == .fileConflict {
            let conflictKey = "\(taskRevKey)#\(event.boundTarget ?? "default")"
            if promptedConflicts.contains(conflictKey) {
                metrics.duplicateDroppedCount += 1
                return .droppedDuplicateConflictPrompt
            }
            promptedConflicts.insert(conflictKey)
        }

        // 7. 终态结果：同一 (taskID, revision) 只报一次。
        if event.kind == .verifiedTerminal {
            if reportedTerminals.contains(taskRevKey) {
                metrics.duplicateDroppedCount += 1
                return .droppedDuplicateTerminalReport
            }
            reportedTerminals.insert(taskRevKey)
        }

        highestSeqByTaskRevision[taskRevKey] = event.seq

        // 8. 用户说话时：延后阶段完成提示并合并旧进度，避免打断用户或堆叠过时进度。
        if userSpeaking && event.kind == .stageCompleted {
            if deferredStageByTask[event.taskID] != nil {
                metrics.mergedStageCount += 1
            }
            deferredStageByTask[event.taskID] = event
            return .deferredWhileUserSpeaking(eventID: event.eventID)
        }

        // 立即准备发送并初始化四态记录。
        var state = ProactiveFeedbackDeliveryState(event: event)
        state.sent = true
        statesByEventID[event.eventID] = state
        awaitingSpeechEventIDs.append(event.eventID)
        metrics.sentCount += 1
        return .sendNow(event)
    }

    /// 用户说完停顿后，取出已合并的最新延后阶段进展进行发送。
    public mutating func drainDeferredEvents(
        proactiveEnabled: Bool,
        routineSpeechSuppressed: Bool
    ) -> [ProactiveFeedbackEvent] {
        guard proactiveEnabled, !routineSpeechSuppressed else {
            deferredStageByTask.removeAll(keepingCapacity: true)
            return []
        }
        let pending = deferredStageByTask.values.sorted { lhs, rhs in
            if lhs.taskID != rhs.taskID { return lhs.taskID < rhs.taskID }
            return lhs.seq < rhs.seq
        }
        deferredStageByTask.removeAll(keepingCapacity: true)
        var ready: [ProactiveFeedbackEvent] = []
        for event in pending {
            if let latestRev = latestRevisionByTask[event.taskID], event.revision < latestRev {
                continue
            }
            var state = ProactiveFeedbackDeliveryState(event: event)
            state.sent = true
            statesByEventID[event.eventID] = state
            awaitingSpeechEventIDs.append(event.eventID)
            metrics.sentCount += 1
            ready.append(event)
        }
        return ready
    }

    /// 标记服务端 `standalone_event` 消费回执（状态 2；仅可唯一关联当前会话事件 ID 时生效，绝不改变 `spoken` 或 `userConfirmed`）。
    @discardableResult
    public mutating func markServerConsumed(eventID: String, consumed: Bool) -> Bool {
        guard var state = statesByEventID[eventID] else { return false }
        if consumed {
            if state.consumptionStatus != .consumed {
                state.consumptionStatus = .consumed
                statesByEventID[eventID] = state
                metrics.serverConsumedCount += 1
            }
        } else {
            state.consumptionStatus = .rejected
            statesByEventID[eventID] = state
        }
        return true
    }

    /// 标记最近正在播报的主动事件在中途被打断（单列状态，不混淆为完整播报或用户同意）。
    public mutating func markLatestSpokenInterrupted() {
        guard let latestID = statesByEventID.values
            .filter({ $0.spoken && !$0.spokenInterrupted })
            .sorted(by: { $0.seq < $1.seq })
            .last?.eventID,
            var state = statesByEventID[latestID]
        else { return }
        state.spokenInterrupted = true
        statesByEventID[latestID] = state
    }

    /// 标记模型已开始实际播报最近一条已发主动事件（状态 3；绝不改变 `userConfirmed`）。
    public mutating func markNextEventSpoken() {
        guard !awaitingSpeechEventIDs.isEmpty else { return }
        let id = awaitingSpeechEventIDs.removeFirst()
        guard var state = statesByEventID[id] else { return }
        if !state.spoken {
            state.spoken = true
            statesByEventID[id] = state
            metrics.spokenCount += 1
        }
    }

    /// 登记用户对特定事件、版本、目标与动作的明确确认（状态 4）。旧版本或目标/动作不匹配一律拒绝。
    @discardableResult
    public mutating func recordUserConfirmation(
        eventID: String,
        activeRevision: Int,
        target: String,
        action: String
    ) -> Bool {
        guard var state = statesByEventID[eventID] else { return false }
        guard state.revision == activeRevision else { return false }
        if let latestRev = latestRevisionByTask[state.taskID], state.revision < latestRev {
            return false
        }
        guard state.boundTarget == target, state.boundAction == action else { return false }
        if !state.userConfirmed {
            state.userConfirmed = true
            statesByEventID[eventID] = state
            metrics.userConfirmedCount += 1
        }
        return true
    }

    /// 核验是否具备针对当前 `(taskID, revision, target, action)` 的有效用户确认。
    /// 仅有 `sent`、`serverConsumed` 或 `spoken` 均返回 `false`。
    public func hasValidUserConfirmation(
        taskID: String,
        revision: Int,
        target: String,
        action: String
    ) -> Bool {
        if let latestRev = latestRevisionByTask[taskID], revision < latestRev {
            return false
        }
        return statesByEventID.values.contains { state in
            state.taskID == taskID
                && state.revision == revision
                && state.boundTarget == target
                && state.boundAction == action
                && state.userConfirmed
        }
    }

    public func deliveryState(for eventID: String) -> ProactiveFeedbackDeliveryState? {
        statesByEventID[eventID]
    }
}
