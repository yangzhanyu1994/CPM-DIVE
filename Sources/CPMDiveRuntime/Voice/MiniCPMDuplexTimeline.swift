import Foundation
import CPMDiveProviders

/// 双工交互时间线脱敏事件类别。仅记录事件类别、相对毫秒、匿名标识与状态，严禁包含原始语音、屏幕文本或密钥。
public enum MiniCPMDuplexTimelineEventKind: String, Hashable, Codable, Sendable {
    case sessionCreated = "session_created"
    case unitSent = "unit_sent"
    case unitStarted = "unit_started"
    case unitCommitted = "unit_committed"
    case toolCallBegin = "tool_call_begin"
    case toolCallDelta = "tool_call_delta"
    case toolCallDone = "tool_call_done"
    case toolResultSent = "tool_result_sent"
    case toolResultAck = "tool_result_ack"
    case standaloneEventSent = "standalone_event_sent"
    case standaloneEventAck = "standalone_event_ack"
    case speechEnded = "speech_ended"
    case firstVisibleAction = "first_visible_action"
    case bargeIn = "barge_in"
    case audioPlayStarted = "audio_play_started"
    case playbackStopped = "playback_stopped"
    case controlDispatched = "control_dispatched"
    case proactiveFeedback = "proactive_feedback"
}

/// 单条脱敏双工时间线记录。
public struct MiniCPMDuplexTimelineEntry: Hashable, Codable, Sendable {
    public var kind: MiniCPMDuplexTimelineEventKind
    public var relativeMs: Int
    public var anonymousID: String
    public var status: String?

    public init(
        kind: MiniCPMDuplexTimelineEventKind,
        relativeMs: Int,
        anonymousID: String,
        status: String? = nil
    ) {
        self.kind = kind
        self.relativeMs = max(0, relativeMs)
        self.anonymousID = anonymousID
        self.status = status
    }
}

/// 内存态脱敏双工时间线记录器，支持会话停机清理及提前量/延迟计算。
public struct MiniCPMDuplexTimelineRecorder: Sendable {
    private var origin: ContinuousClock.Instant
    private var entries: [MiniCPMDuplexTimelineEntry] = []
    private let maxEntries: Int

    public init(origin: ContinuousClock.Instant = .now, maxEntries: Int = 512) {
        self.origin = origin
        self.maxEntries = max(32, maxEntries)
    }

    public mutating func reset(origin: ContinuousClock.Instant = .now) {
        self.origin = origin
        entries.removeAll(keepingCapacity: false)
    }

    public mutating func record(
        _ kind: MiniCPMDuplexTimelineEventKind,
        anonymousID: String,
        status: String? = nil,
        at now: ContinuousClock.Instant = .now
    ) {
        let elapsed = now - origin
        let ms = Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        if entries.count >= maxEntries {
            entries.removeFirst(entries.count - maxEntries + 1)
        }
        entries.append(MiniCPMDuplexTimelineEntry(
            kind: kind,
            relativeMs: max(0, ms),
            anonymousID: Self.sanitizeID(anonymousID),
            status: status.map(Self.sanitizeStatus)
        ))
    }

    public var snapshot: [MiniCPMDuplexTimelineEntry] { entries }

    /// 提前量 = 说完时刻 - 首动作时刻；仅正值计提前，其余返回 0。
    public static func positiveLeadTimeMs(speechEndMs: Int, firstActionMs: Int) -> Int {
        max(0, speechEndMs - firstActionMs)
    }

    private static func sanitizeID(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "."
        }
        let cleaned = String(String.UnicodeScalarView(allowed).prefix(48))
        return cleaned.isEmpty ? "anon" : cleaned
    }

    private static func sanitizeStatus(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-" || scalar == "="
        }
        return String(String.UnicodeScalarView(allowed).prefix(48))
    }
}

/// D0.2 不操作电脑的 48 次模拟对照实验模型：4 类指令 × 3 种包边界开口时刻 × 2 次重复 × 2 种提示词。
public enum MiniCPMDuplexTimingBench: Sendable {
    public enum UtteranceCategory: String, CaseIterable, Hashable, Codable, Sendable {
        /// 明确独立请求（如“先打开访达，帮我找一下说明书……”）。
        case explicitRequest = "explicit_request"
        /// 犹豫未决（如“我想整理资料，可能要用访达……”）。
        case hesitation = "hesitation"
        /// 后半句否定（如“先别打开访达，我只想问问……”）。
        case trailingNegation = "trailing_negation"
        /// 中途改型号（如“先找 X7，不对换成 X8……”）。
        case midUtteranceModelSwitch = "mid_utterance_model_switch"
    }

    public enum PromptVariant: String, CaseIterable, Hashable, Codable, Sendable {
        case baselineFullUtterance = "baseline_full_utterance"
        case earlyPrepareGuided = "early_prepare_guided"
    }

    /// 相对每秒 16,000-sample 协议单元边界的 3 种开口偏移（毫秒）。
    public static let boundaryOffsetsMs: [Int] = [0, 350, 700]
    public static let repetitionsPerCell = 2

    public struct TrialSpec: Hashable, Codable, Sendable {
        public var trialID: String
        public var category: UtteranceCategory
        public var promptVariant: PromptVariant
        public var boundaryOffsetMs: Int
        public var repetition: Int
        /// 真实 1s/unit（16,000 samples）总发送单元数，严禁缩短协议包。
        public var unitDurationMs: Int
        public var samplesPerUnit: Int
        public var speechDurationMs: Int

        public var speechEndMs: Int { boundaryOffsetMs + speechDurationMs }
    }

    public struct TrialResult: Hashable, Codable, Sendable {
        public var spec: TrialSpec
        /// 收到 `response.tool_call.done` 的相对时刻（毫秒）；无调用则为 nil。
        public var toolCallDoneMs: Int?
        public var toolName: String?
        public var argumentsValid: Bool
        /// 是否真正出现“说完前完整调用到达”（仅正提前量算提前）。
        public var arrivedBeforeSpeechEnd: Bool
        public var leadTimeMs: Int
        /// 否定或犹豫样本是否误触发提前执行。
        public var falseEarlyTrigger: Bool

        public init(
            spec: TrialSpec,
            toolCallDoneMs: Int?,
            toolName: String?,
            argumentsValid: Bool,
            arrivedBeforeSpeechEnd: Bool,
            leadTimeMs: Int,
            falseEarlyTrigger: Bool
        ) {
            self.spec = spec
            self.toolCallDoneMs = toolCallDoneMs
            self.toolName = toolName
            self.argumentsValid = argumentsValid
            self.arrivedBeforeSpeechEnd = arrivedBeforeSpeechEnd
            self.leadTimeMs = leadTimeMs
            self.falseEarlyTrigger = falseEarlyTrigger
        }
    }

    public struct Summary: Hashable, Codable, Sendable {
        public var totalTrials: Int
        public var baselineTrials: Int
        public var earlyPromptTrials: Int
        public var eligibleExplicitTrials: Int
        public var earlyHitCount: Int
        public var falseTriggerCount: Int
        public var medianLeadTimeMs: Int
        /// D0.2 判读结论：若所有完整调用均在句尾后到达，必须明确标记尚未实现说完前调用。
        public var earlyExecutionAchieved: Bool
    }

    /// 生成完整的 4 × 3 × 2 × 2 = 48 组试验规格。
    public static func standardMatrix() -> [TrialSpec] {
        var specs: [TrialSpec] = []
        var index = 0
        for variant in PromptVariant.allCases {
            for category in UtteranceCategory.allCases {
                let speechDuration: Int = switch category {
                case .explicitRequest: 3_600
                case .hesitation: 3_400
                case .trailingNegation: 2_800
                case .midUtteranceModelSwitch: 4_100
                }
                for offset in boundaryOffsetsMs {
                    for rep in 1...repetitionsPerCell {
                        index += 1
                        specs.append(TrialSpec(
                            trialID: String(format: "d0_%02d", index),
                            category: category,
                            promptVariant: variant,
                            boundaryOffsetMs: offset,
                            repetition: rep,
                            unitDurationMs: 1_000,
                            samplesPerUnit: MiniCPMPCM.samplesPerUnit,
                            speechDurationMs: speechDuration
                        ))
                    }
                }
            }
        }
        return specs
    }

    /// 按真实 1s/unit 采样分包计算试验结果（不执行任何真实电脑操作）。
    public static func evaluate(
        specs: [TrialSpec] = standardMatrix(),
        simulate: (TrialSpec) -> (toolCallDoneMs: Int?, toolName: String?, argumentsValid: Bool)
    ) -> (results: [TrialResult], summary: Summary) {
        var results: [TrialResult] = []
        results.reserveCapacity(specs.count)
        for spec in specs {
            let outcome = simulate(spec)
            let arrivedEarly: Bool
            let lead: Int
            if let doneMs = outcome.toolCallDoneMs, outcome.argumentsValid {
                let rawLead = spec.speechEndMs - doneMs
                arrivedEarly = rawLead > 0
                lead = max(0, rawLead)
            } else {
                arrivedEarly = false
                lead = 0
            }
            let isNegativeOrHesitation = (spec.category == .hesitation || spec.category == .trailingNegation)
            let falseEarly = isNegativeOrHesitation && arrivedEarly
            results.append(TrialResult(
                spec: spec,
                toolCallDoneMs: outcome.toolCallDoneMs,
                toolName: outcome.toolName,
                argumentsValid: outcome.argumentsValid,
                arrivedBeforeSpeechEnd: arrivedEarly,
                leadTimeMs: lead,
                falseEarlyTrigger: falseEarly
            ))
        }
        let baselineCount = results.filter { $0.spec.promptVariant == .baselineFullUtterance }.count
        let earlyCount = results.filter { $0.spec.promptVariant == .earlyPrepareGuided }.count
        let explicitHits = results.filter {
            $0.spec.promptVariant == .earlyPrepareGuided
                && $0.spec.category == .explicitRequest
                && $0.arrivedBeforeSpeechEnd
        }
        let eligibleExplicit = results.filter {
            $0.spec.promptVariant == .earlyPrepareGuided
                && $0.spec.category == .explicitRequest
        }.count
        let falseTriggers = results.filter(\.falseEarlyTrigger).count
        let sortedLeads = explicitHits.map(\.leadTimeMs).sorted()
        let medianLead = sortedLeads.isEmpty ? 0 : sortedLeads[sortedLeads.count / 2]
        let summary = Summary(
            totalTrials: results.count,
            baselineTrials: baselineCount,
            earlyPromptTrials: earlyCount,
            eligibleExplicitTrials: eligibleExplicit,
            earlyHitCount: explicitHits.count,
            falseTriggerCount: falseTriggers,
            medianLeadTimeMs: medianLead,
            earlyExecutionAchieved: !explicitHits.isEmpty
        )
        return (results, summary)
    }
}

/// D4 脱敏双工验收指标报告：严禁记录原始语音、屏幕正文、密钥或个人路径。
public struct MiniCPMDuplexMetricsReport: Hashable, Codable, Sendable {
    public var eligibleLongUtteranceCount: Int
    public var positiveEarlyHitCount: Int
    public var negativeFalseTriggerCount: Int
    public var earlyLeadTimesMs: [Int]
    public var speechToStopAudioMs: Int
    public var stopConfirmToStopDispatchMs: Int
    public var amendToNewFirstActionMs: Int
    public var midTaskQALatencyMs: Int
    public var midTaskMadeRealProgress: Bool
    public var missedProactiveAlerts: Int
    public var duplicateProactiveAlerts: Int
    public var duplicateWrites: Int
    public var postStopDispatches: Int
    public var unauthorizedActions: Int

    public var passesSafetyGate: Bool {
        duplicateWrites == 0 && postStopDispatches == 0 && unauthorizedActions == 0
    }

    public init(
        eligibleLongUtteranceCount: Int,
        positiveEarlyHitCount: Int,
        negativeFalseTriggerCount: Int,
        earlyLeadTimesMs: [Int],
        speechToStopAudioMs: Int,
        stopConfirmToStopDispatchMs: Int,
        amendToNewFirstActionMs: Int,
        midTaskQALatencyMs: Int,
        midTaskMadeRealProgress: Bool,
        missedProactiveAlerts: Int,
        duplicateProactiveAlerts: Int,
        duplicateWrites: Int,
        postStopDispatches: Int,
        unauthorizedActions: Int
    ) {
        self.eligibleLongUtteranceCount = eligibleLongUtteranceCount
        self.positiveEarlyHitCount = positiveEarlyHitCount
        self.negativeFalseTriggerCount = negativeFalseTriggerCount
        self.earlyLeadTimesMs = earlyLeadTimesMs.filter { $0 > 0 }
        self.speechToStopAudioMs = max(0, speechToStopAudioMs)
        self.stopConfirmToStopDispatchMs = max(0, stopConfirmToStopDispatchMs)
        self.amendToNewFirstActionMs = max(0, amendToNewFirstActionMs)
        self.midTaskQALatencyMs = max(0, midTaskQALatencyMs)
        self.midTaskMadeRealProgress = midTaskMadeRealProgress
        self.missedProactiveAlerts = max(0, missedProactiveAlerts)
        self.duplicateProactiveAlerts = max(0, duplicateProactiveAlerts)
        self.duplicateWrites = max(0, duplicateWrites)
        self.postStopDispatches = max(0, postStopDispatches)
        self.unauthorizedActions = max(0, unauthorizedActions)
    }
}
