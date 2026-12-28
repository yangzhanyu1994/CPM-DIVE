import Foundation
import CPMDiveCore

/// Which decision and planner providers the run used.
public enum AgentTestProviderMode: String, Hashable, Codable, Sendable {
    /// The user's saved configuration (FastPath only when no key is configured).
    case configured
    /// `VERSAILLES_AGENT_TEST_PROVIDER` script; no network.
    case scripted
}

/// Source of provider configuration when running in configured mode.
public enum AgentTestProviderConfigSource: String, Hashable, Codable, Sendable {
    /// Real saved configuration from the machine (onboarding completed).
    case userConfig
    /// Minimal in-memory test configuration built via `ProviderFactory` (`--agent-test-keys`, no onboarding).
    case testConfig
}

/// Final classification of one agent test run.
public enum AgentTestOutcome: String, Hashable, Codable, Sendable {
    /// The turn finished with every action successful.
    case succeeded
    /// The flow asked for a confirmation; the test mode never approves, so the run stopped there.
    case awaitingConfirmation
    /// The safety gate blocked a step.
    case blocked
    /// The run hit the paid HTTP call ceiling and stopped before leaving the machine.
    case paidCallLimit
    /// The run hit the timeout ceiling and was interrupted.
    case timedOut
    /// The session or its setup reported an error.
    case error
    /// The turn ended without success and without a more specific reason.
    case failed
}

/// 单步脱敏统计记录：仅保留允许导出的字段，不包含原始命令、屏幕内容或截图。
public struct AgentTestBaselineStepRecord: Hashable, Codable, Sendable {
    public var stepIndex: Int
    public var taskID: String
    public var goalRevision: Int
    public var actionVerb: String
    public var origin: ActionOrigin
    public var outcome: String
    public var failureCategory: String?
    public var durationMs: Int
    public var retryIndex: Int

    public init(
        stepIndex: Int,
        taskID: String,
        goalRevision: Int,
        actionVerb: String,
        origin: ActionOrigin,
        outcome: String,
        failureCategory: String? = nil,
        durationMs: Int,
        retryIndex: Int = 0
    ) {
        self.stepIndex = stepIndex
        self.taskID = taskID
        self.goalRevision = goalRevision
        self.actionVerb = actionVerb
        self.origin = origin
        self.outcome = outcome
        self.failureCategory = failureCategory
        self.durationMs = durationMs
        self.retryIndex = retryIndex
    }
}

/// 单次运行的脱敏基线统计指标（仅在开启基线统计时写入报告）。
public struct AgentTestBaselineMetrics: Hashable, Codable, Sendable {
    public var taskID: String
    public var goalRevision: Int
    public var executionMode: AgentTestExecutionMode
    public var actualRoute: String?
    public var failureCategory: String?
    public var stageDurationsMs: [String: Int]
    public var plannerCalls: Int
    public var verificationCalls: Int
    public var retryCount: Int
    public var steps: [AgentTestBaselineStepRecord]

    public init(
        taskID: String,
        goalRevision: Int,
        executionMode: AgentTestExecutionMode,
        actualRoute: String?,
        failureCategory: String?,
        stageDurationsMs: [String: Int],
        plannerCalls: Int,
        verificationCalls: Int,
        retryCount: Int,
        steps: [AgentTestBaselineStepRecord]
    ) {
        self.taskID = taskID
        self.goalRevision = goalRevision
        self.executionMode = executionMode
        self.actualRoute = actualRoute
        self.failureCategory = failureCategory
        self.stageDurationsMs = stageDurationsMs
        self.plannerCalls = plannerCalls
        self.verificationCalls = verificationCalls
        self.retryCount = retryCount
        self.steps = steps
    }
}

/// 严格白名单脱敏导出载荷：只包含允许字段，绝不导出原始命令 (`command`)、截图 (`captures`) 或回答正文 (`answer`)。
public struct AgentTestBaselineExport: Hashable, Codable, Sendable {
    public var schemaVersion: Int
    public var taskID: String
    public var goalRevision: Int
    public var executionMode: AgentTestExecutionMode
    public var actualRoute: String?
    public var outcome: AgentTestOutcome
    public var failureCategory: String?
    public var durationMs: Int
    public var stageDurationsMs: [String: Int]
    public var plannerCalls: Int
    public var verificationCalls: Int
    public var retryCount: Int
    public var steps: [AgentTestBaselineStepRecord]

    public init(
        schemaVersion: Int = 1,
        taskID: String,
        goalRevision: Int,
        executionMode: AgentTestExecutionMode,
        actualRoute: String?,
        outcome: AgentTestOutcome,
        failureCategory: String?,
        durationMs: Int,
        stageDurationsMs: [String: Int],
        plannerCalls: Int,
        verificationCalls: Int,
        retryCount: Int,
        steps: [AgentTestBaselineStepRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.taskID = taskID
        self.goalRevision = goalRevision
        self.executionMode = executionMode
        self.actualRoute = actualRoute
        self.outcome = outcome
        self.failureCategory = failureCategory
        self.durationMs = durationMs
        self.stageDurationsMs = stageDurationsMs
        self.plannerCalls = plannerCalls
        self.verificationCalls = verificationCalls
        self.retryCount = retryCount
        self.steps = steps
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// `result.json` of one agent test run. Every free-text field is redacted before it is stored.
public struct AgentTestReport: Hashable, Codable, Sendable {
    public struct StateEntry: Hashable, Codable, Sendable {
        public var state: AgentState
        public var atMs: Int
    }

    public struct StageEntry: Hashable, Codable, Sendable {
        public var stage: LoopTimingStage
        public var detail: String?
        /// Milliseconds since the start of the turn, as measured by the coordinator.
        public var atMs: Int
    }

    public struct ActionEntry: Hashable, Codable, Sendable {
        /// The journal's sanitized canonical line (typed text and secure values are masked).
        public var line: String
        public var origin: ActionOrigin
        public var risk: RiskLevel?
        /// `success`, `failed`, `skipped` or `cancelled`.
        public var outcome: String
        public var reason: String?
        public var durationMs: Int
    }

    public struct ConfirmationEntry: Hashable, Codable, Sendable {
        public var summary: String
        public var risk: RiskLevel
        public var atMs: Int
        /// Always `false`: the test mode never approves a confirmation.
        public var approved: Bool
    }

    public struct Captures: Hashable, Codable, Sendable {
        public var before: String?
        public var after: String?

        public init(before: String? = nil, after: String? = nil) {
            self.before = before
            self.after = after
        }
    }

    public var schemaVersion: Int
    public var command: String
    public var provider: AgentTestProviderMode
    public var outcome: AgentTestOutcome
    public var error: String?
    public var startedAt: Date
    public var durationMs: Int
    public var states: [StateEntry]
    public var stages: [StageEntry]
    public var actions: [ActionEntry]
    public var confirmation: ConfirmationEntry?
    public var interruptions: [String]
    public var captures: Captures
    public var paidCalls: Int
    public var providerConfigSource: AgentTestProviderConfigSource?
    /// Present only when a recording took the microphone's place.
    public var audio: AgentTestAudioReport?
    /// What the pill answered, when the request was a question. Already without secrets (`AnswerText`); it stays in
    /// this local file and never goes to the log.
    public var answer: String?
    /// 测试执行模式（仅在开启基线统计或非默认模式时记录，关闭统计且默认模式下保持 nil）。
    public var executionMode: AgentTestExecutionMode?
    /// 基线统计记录（关闭统计时为 nil，确保关闭后报告结构与原版完全一致）。
    public var baselineMetrics: AgentTestBaselineMetrics?

    public init(schemaVersion: Int, command: String, provider: AgentTestProviderMode,
                outcome: AgentTestOutcome, error: String?, startedAt: Date, durationMs: Int,
                states: [StateEntry], stages: [StageEntry], actions: [ActionEntry],
                confirmation: ConfirmationEntry?, interruptions: [String], captures: Captures,
                paidCalls: Int = 0,
                providerConfigSource: AgentTestProviderConfigSource? = nil,
                executionMode: AgentTestExecutionMode? = nil,
                baselineMetrics: AgentTestBaselineMetrics? = nil) {
        self.schemaVersion = schemaVersion
        self.command = command
        self.provider = provider
        self.outcome = outcome
        self.error = error
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.states = states
        self.stages = stages
        self.actions = actions
        self.confirmation = confirmation
        self.interruptions = interruptions
        self.captures = captures
        self.paidCalls = paidCalls
        self.providerConfigSource = providerConfigSource
        self.executionMode = executionMode
        self.baselineMetrics = baselineMetrics
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        command = try container.decode(String.self, forKey: .command)
        provider = try container.decode(AgentTestProviderMode.self, forKey: .provider)
        outcome = try container.decode(AgentTestOutcome.self, forKey: .outcome)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        durationMs = try container.decode(Int.self, forKey: .durationMs)
        states = try container.decode([StateEntry].self, forKey: .states)
        stages = try container.decode([StageEntry].self, forKey: .stages)
        actions = try container.decode([ActionEntry].self, forKey: .actions)
        confirmation = try container.decodeIfPresent(ConfirmationEntry.self, forKey: .confirmation)
        interruptions = try container.decode([String].self, forKey: .interruptions)
        captures = try container.decode(Captures.self, forKey: .captures)
        paidCalls = try container.decodeIfPresent(Int.self, forKey: .paidCalls) ?? 0
        providerConfigSource = try container.decodeIfPresent(AgentTestProviderConfigSource.self,
                                                             forKey: .providerConfigSource)
        audio = try container.decodeIfPresent(AgentTestAudioReport.self, forKey: .audio)
        answer = try container.decodeIfPresent(String.self, forKey: .answer)
        executionMode = try container.decodeIfPresent(AgentTestExecutionMode.self, forKey: .executionMode)
        baselineMetrics = try container.decodeIfPresent(AgentTestBaselineMetrics.self, forKey: .baselineMetrics)
    }

    /// Pretty, key-sorted JSON with ISO-8601 dates.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    /// 导出严格白名单的脱敏基线统计：仅保留允许字段，不包含原始命令、回答文本或截图路径。
    public func baselineExport(taskID: String? = nil, goalRevision: Int = 1) -> AgentTestBaselineExport {
        if let metrics = baselineMetrics {
            return AgentTestBaselineExport(
                taskID: taskID ?? metrics.taskID,
                goalRevision: metrics.goalRevision,
                executionMode: executionMode ?? metrics.executionMode,
                actualRoute: metrics.actualRoute,
                outcome: outcome,
                failureCategory: metrics.failureCategory,
                durationMs: durationMs,
                stageDurationsMs: metrics.stageDurationsMs,
                plannerCalls: metrics.plannerCalls,
                verificationCalls: metrics.verificationCalls,
                retryCount: metrics.retryCount,
                steps: metrics.steps
            )
        }
        let resolvedTaskID = taskID ?? "task-\(String(UUID().uuidString.prefix(8)).lowercased())"
        let computed = AgentTestBaselineMetricsBuilder.build(
            taskID: resolvedTaskID,
            goalRevision: goalRevision,
            executionMode: executionMode ?? .standard,
            outcome: outcome,
            stages: stages,
            actions: actions,
            paidCalls: paidCalls
        )
        return AgentTestBaselineExport(
            taskID: computed.taskID,
            goalRevision: computed.goalRevision,
            executionMode: computed.executionMode,
            actualRoute: computed.actualRoute,
            outcome: outcome,
            failureCategory: computed.failureCategory,
            durationMs: durationMs,
            stageDurationsMs: computed.stageDurationsMs,
            plannerCalls: computed.plannerCalls,
            verificationCalls: computed.verificationCalls,
            retryCount: computed.retryCount,
            steps: computed.steps
        )
    }

    public func encodedBaselineExport(taskID: String? = nil, goalRevision: Int = 1) throws -> Data {
        try baselineExport(taskID: taskID, goalRevision: goalRevision).encoded()
    }

    /// Masks credentials and personal data in a captured log.
    public static func redactLog(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { AgentTestRedaction.clean(String($0)) }
            .joined(separator: "\n")
    }
}

extension JSONDecoder {
    /// Decoder matching `AgentTestReport.encoded()`.
    public static var agentTest: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

enum AgentTestRedaction {
    private static let privacy = PrivacyRedactor()

    static func clean(_ text: String) -> String {
        privacy.redactText(Redactor.redact(text)).text
    }
}

/// 从阶段时序与动作日志汇总严格脱敏的基线统计数据。
enum AgentTestBaselineMetricsBuilder {
    static func build(
        taskID: String,
        goalRevision: Int,
        executionMode: AgentTestExecutionMode,
        outcome: AgentTestOutcome,
        stages: [AgentTestReport.StageEntry],
        actions: [AgentTestReport.ActionEntry],
        paidCalls: Int
    ) -> AgentTestBaselineMetrics {
        let actualRoute = stages.first(where: { $0.stage == .routeDecided })?.detail
        let verificationCalls = stages.filter { $0.stage == .verificationStarted }.count
        let plannerRounds = stages.filter { $0.stage == .firstPlannerLine }.count
        let plannerCalls = max(plannerRounds, max(0, paidCalls - verificationCalls))

        // 计算各阶段耗时：相邻阶段增量及验收起止区间累计。
        var stageDurationsMs: [String: Int] = [:]
        var previousAtMs = 0
        var activeVerificationStart: Int?
        var verificationTotalMs = 0
        var verificationRepairRetries = 0
        for entry in stages {
            let delta = max(0, entry.atMs - previousAtMs)
            stageDurationsMs[entry.stage.rawValue, default: 0] += delta
            previousAtMs = max(previousAtMs, entry.atMs)
            if entry.stage == .verificationStarted {
                activeVerificationStart = entry.atMs
            } else if entry.stage == .verificationFinished {
                if let start = activeVerificationStart {
                    verificationTotalMs += max(0, entry.atMs - start)
                    activeVerificationStart = nil
                }
                if entry.detail == "incomplete" {
                    verificationRepairRetries += 1
                }
            }
        }
        if verificationCalls > 0 {
            stageDurationsMs["verificationTotal"] = verificationTotalMs
        }

        // 每步匿名统计：只取动作动词、来源、结果与失败类别，不导出原始文本。
        var seenVerbCounts: [String: Int] = [:]
        var actionRetries = 0
        let steps: [AgentTestBaselineStepRecord] = actions.enumerated().map { index, action in
            let verb = actionVerb(from: action.line)
            let prevCount = seenVerbCounts[verb, default: 0]
            let isRetry = prevCount > 0 && action.outcome != "success"
            if isRetry { actionRetries += 1 }
            seenVerbCounts[verb] = prevCount + 1
            return AgentTestBaselineStepRecord(
                stepIndex: index + 1,
                taskID: taskID,
                goalRevision: goalRevision,
                actionVerb: verb,
                origin: action.origin,
                outcome: action.outcome,
                failureCategory: stepFailureCategory(for: action),
                durationMs: action.durationMs,
                retryIndex: prevCount
            )
        }

        let failureCategory = runFailureCategory(outcome: outcome, stages: stages, actions: actions)
        let retryCount = verificationRepairRetries + actionRetries + max(0, plannerRounds - 1)
        return AgentTestBaselineMetrics(
            taskID: taskID,
            goalRevision: goalRevision,
            executionMode: executionMode,
            actualRoute: actualRoute,
            failureCategory: failureCategory,
            stageDurationsMs: stageDurationsMs,
            plannerCalls: plannerCalls,
            verificationCalls: verificationCalls,
            retryCount: retryCount,
            steps: steps
        )
    }

    private static func actionVerb(from sanitizedLine: String) -> String {
        let first = sanitizedLine.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "unknown"
        return first.isEmpty ? "unknown" : first
    }

    private static func stepFailureCategory(for action: AgentTestReport.ActionEntry) -> String? {
        switch action.outcome {
        case "success":
            return nil
        case "cancelled":
            return "cancelled"
        case "skipped":
            let reason = (action.reason ?? "").lowercased()
            if reason.contains("confirm") { return "confirmation_declined" }
            return "safety_blocked"
        default:
            return "action_failed"
        }
    }

    private static func runFailureCategory(
        outcome: AgentTestOutcome,
        stages: [AgentTestReport.StageEntry],
        actions: [AgentTestReport.ActionEntry]
    ) -> String? {
        switch outcome {
        case .succeeded:
            return nil
        case .awaitingConfirmation:
            return "confirmation_required"
        case .blocked:
            return "safety_blocked"
        case .paidCallLimit:
            return "paid_call_limit"
        case .timedOut:
            return "timeout"
        case .error:
            return "runtime_error"
        case .failed:
            if let finish = stages.last(where: { $0.stage == .turnFinished })?.detail {
                switch finish {
                case "unverified": return "verification_unverified"
                case "blocked", "declined": return "verification_blocked"
                case "incomplete": return "verification_incomplete"
                case "limit": return "step_limit_reached"
                case "cancelled", "stopped": return "cancelled"
                default: break
                }
            }
            if actions.contains(where: { $0.outcome == "failed" }) {
                return "action_failed"
            }
            return "failed"
        }
    }
}

/// Collects one run's events and builds its report. Events after `finish` are ignored.
public actor AgentTestRecorder {
    private let command: String
    private let provider: AgentTestProviderMode
    private let startedAt: Date
    private let executionMode: AgentTestExecutionMode
    private let collectBaselineStats: Bool
    private let anonymousTaskID: String
    private let goalRevision: Int
    private var states: [AgentTestReport.StateEntry] = []
    private var stages: [AgentTestReport.StageEntry] = []
    private var confirmation: AgentTestReport.ConfirmationEntry?
    private var interruptions: [String] = []
    private var errors: [String] = []
    private var finished: AgentTestReport?

    public init(command: String, provider: AgentTestProviderMode, startedAt: Date,
                executionMode: AgentTestExecutionMode = .standard,
                collectBaselineStats: Bool = false,
                anonymousTaskID: String? = nil,
                goalRevision: Int = 1) {
        self.command = command
        self.provider = provider
        self.startedAt = startedAt
        self.executionMode = executionMode
        self.collectBaselineStats = collectBaselineStats
        self.anonymousTaskID = anonymousTaskID ?? "task-\(String(UUID().uuidString.prefix(8)).lowercased())"
        self.goalRevision = max(1, goalRevision)
    }

    public var confirmationRequested: Bool { confirmation != nil }

    public func record(_ event: AgentEvent, at date: Date) {
        guard finished == nil else { return }
        let atMs = milliseconds(from: startedAt, to: date)
        switch event {
        case let .stateChanged(state):
            states.append(.init(state: state, atMs: atMs))
        case let .confirmationRequested(request):
            guard confirmation == nil else { return }
            confirmation = .init(summary: AgentTestRedaction.clean(request.summary), risk: request.risk,
                                 atMs: atMs, approved: false)
        case let .interrupted(source):
            interruptions.append(source.rawValue)
        case let .failure(error):
            errors.append(AgentTestRedaction.clean(String(describing: error)))
        case .transcript, .stepProposed, .stepFinished, .assistantSpeech:
            // Steps come from the journal's sanitized lines; speech and transcripts can echo input.
            break
        }
    }

    public func record(_ timing: LoopTimingEvent) {
        guard finished == nil else { return }
        stages.append(.init(stage: timing.stage, detail: timing.detail.map(AgentTestRedaction.clean),
                            atMs: Self.milliseconds(timing.elapsedSinceTurnStart)))
    }

    /// Records a failure outside the session, such as missing permissions or an unreadable script.
    public func recordError(_ message: String) {
        guard finished == nil else { return }
        errors.append(AgentTestRedaction.clean(message))
    }

    public func finish(succeeded: Bool, timedOut: Bool, journal: [JournalEntry],
                       captures: AgentTestReport.Captures, finishedAt: Date,
                       paidCalls: Int = 0, paidCallLimitExceeded: Bool = false,
                       providerConfigSource: AgentTestProviderConfigSource? = nil) -> AgentTestReport {
        if let finished { return finished }
        let outcome: AgentTestOutcome
        if confirmation != nil {
            outcome = .awaitingConfirmation
        } else if paidCallLimitExceeded {
            outcome = .paidCallLimit
        } else if timedOut {
            outcome = .timedOut
        } else if stages.contains(where: { $0.stage == .gateEvaluated && $0.detail == "block" }) {
            outcome = .blocked
        } else if !errors.isEmpty {
            outcome = .error
        } else {
            outcome = succeeded ? .succeeded : .failed
        }
        let actionEntries = journal.map(Self.action)
        let metrics: AgentTestBaselineMetrics? = collectBaselineStats
            ? AgentTestBaselineMetricsBuilder.build(
                taskID: anonymousTaskID,
                goalRevision: goalRevision,
                executionMode: executionMode,
                outcome: outcome,
                stages: stages,
                actions: actionEntries,
                paidCalls: paidCalls
            )
            : nil
        let recordedMode: AgentTestExecutionMode? = (collectBaselineStats || executionMode != .standard)
            ? executionMode
            : nil
        let report = AgentTestReport(
            schemaVersion: 1,
            command: AgentTestRedaction.clean(command),
            provider: provider,
            outcome: outcome,
            error: errors.isEmpty ? nil : errors.joined(separator: "; "),
            startedAt: startedAt,
            durationMs: milliseconds(from: startedAt, to: finishedAt),
            states: states,
            stages: stages,
            actions: actionEntries,
            confirmation: confirmation,
            interruptions: interruptions,
            captures: captures,
            paidCalls: paidCalls,
            providerConfigSource: providerConfigSource,
            executionMode: recordedMode,
            baselineMetrics: metrics)
        finished = report
        return report
    }

    private static func action(_ entry: JournalEntry) -> AgentTestReport.ActionEntry {
        let outcome: String
        let reason: String?
        switch entry.outcome {
        case .success: (outcome, reason) = ("success", nil)
        case let .failed(why): (outcome, reason) = ("failed", why)
        case let .skipped(why): (outcome, reason) = ("skipped", why)
        case .cancelled: (outcome, reason) = ("cancelled", nil)
        }
        return .init(line: AgentTestRedaction.clean(entry.redactedLine ?? "<unrecorded>"), origin: entry.origin,
                     risk: entry.risk, outcome: outcome, reason: reason.map(AgentTestRedaction.clean),
                     durationMs: milliseconds(entry.duration))
    }

    private func milliseconds(from start: Date, to end: Date) -> Int {
        max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}
