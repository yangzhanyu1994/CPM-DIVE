import Foundation
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders

/// 回执与交互状态四分列统计（R4.5：严格区分发送、应答、消费、拒绝、未决、实际播报与用户确认）。
public struct MiniCPMAckDeliverySummary: Equatable, Hashable, Codable, Sendable {
    public var toolResultsSent: Int
    public var toolResultsAcked: Int
    public var toolResultsConsumed: Int
    public var toolResultsRejected: Int
    public var toolResultsPending: Int
    public var standaloneEventsSent: Int
    public var standaloneEventsAcked: Int
    public var standaloneEventsConsumed: Int
    public var standaloneEventsRejected: Int
    public var standaloneEventsPending: Int
    public var unmatchedCount: Int
    /// 服务端下发的文本回复轮数（含 generateAudio=false 的纯文字反馈）。
    public var spokenFeedbackCount: Int
    /// 实际向本地音频输出播放 PCM 的语音轮数（仅 generateAudio=true 且非静音时递增）。
    public var spokenAudioPlayedTurnCount: Int
    /// 用户开口或明确打断触发本地停播的次数。
    public var audioBargeInStopCount: Int
    /// 打断后丢弃的旧音频分片数。
    public var droppedInterruptedAudioChunks: Int
    /// 统一时钟原点下首次真实音频播放、首次打断停播与打断后新答复相对毫秒。
    public var firstAudioPlayRelativeMs: Int?
    public var firstBargeInStopRelativeMs: Int?
    public var postBargeInReplyRelativeMs: Int?
    public var userConfirmedCount: Int

    public init(
        toolResultsSent: Int = 0,
        toolResultsAcked: Int = 0,
        toolResultsConsumed: Int = 0,
        toolResultsRejected: Int = 0,
        toolResultsPending: Int = 0,
        standaloneEventsSent: Int = 0,
        standaloneEventsAcked: Int = 0,
        standaloneEventsConsumed: Int = 0,
        standaloneEventsRejected: Int = 0,
        standaloneEventsPending: Int = 0,
        unmatchedCount: Int = 0,
        spokenFeedbackCount: Int = 0,
        spokenAudioPlayedTurnCount: Int = 0,
        audioBargeInStopCount: Int = 0,
        droppedInterruptedAudioChunks: Int = 0,
        firstAudioPlayRelativeMs: Int? = nil,
        firstBargeInStopRelativeMs: Int? = nil,
        postBargeInReplyRelativeMs: Int? = nil,
        userConfirmedCount: Int = 0
    ) {
        self.toolResultsSent = toolResultsSent
        self.toolResultsAcked = toolResultsAcked
        self.toolResultsConsumed = toolResultsConsumed
        self.toolResultsRejected = toolResultsRejected
        self.toolResultsPending = toolResultsPending
        self.standaloneEventsSent = standaloneEventsSent
        self.standaloneEventsAcked = standaloneEventsAcked
        self.standaloneEventsConsumed = standaloneEventsConsumed
        self.standaloneEventsRejected = standaloneEventsRejected
        self.standaloneEventsPending = standaloneEventsPending
        self.unmatchedCount = unmatchedCount
        self.spokenFeedbackCount = spokenFeedbackCount
        self.spokenAudioPlayedTurnCount = spokenAudioPlayedTurnCount
        self.audioBargeInStopCount = audioBargeInStopCount
        self.droppedInterruptedAudioChunks = droppedInterruptedAudioChunks
        self.firstAudioPlayRelativeMs = firstAudioPlayRelativeMs
        self.firstBargeInStopRelativeMs = firstBargeInStopRelativeMs
        self.postBargeInReplyRelativeMs = postBargeInReplyRelativeMs
        self.userConfirmedCount = userConfirmedCount
    }
}

/// R4.5：单条带错工具调用的脱敏诊断记录（绝不含参数值或原始口述）。
public struct MiniCPMToolErrorDiagnosticRecord: Equatable, Hashable, Codable, Sendable {
    public var callSeq: Int
    public var callID: String
    public var toolName: String
    public var relativeMs: Int
    public var diagnostic: MiniCPMToolCallErrorDiagnostic

    public init(
        callSeq: Int,
        callID: String,
        toolName: String,
        relativeMs: Int,
        diagnostic: MiniCPMToolCallErrorDiagnostic
    ) {
        self.callSeq = callSeq
        self.callID = callID
        self.toolName = toolName
        self.relativeMs = relativeMs
        self.diagnostic = diagnostic
    }
}

/// Events published by a foreground MiniCPM-o 5.5 session. Never carries secrets or raw media.
public enum MiniCPMRealtimeSessionEvent: Hashable, Sendable {
    case connected(sessionID: String)
    case listening
    case speaking
    case interrupted
    case toolFinished
    case visualDegraded(reason: String)
    case idleTimedOut(seconds: Int)
    case serverClosed(reason: String)
    case failed(String)
    case closed
}

/// Foreground full-duplex session: microphone (and screen in omni) go to MiniCPM-o 5.5,
/// spoken PCM is played locally, barge-in stops playback at once, and tool calls run
/// through ``MiniCPMToolExecuting``. Local TTS is never started here.
public actor MiniCPMRealtimeSession {
    public struct Dependencies: Sendable {
        public var audioInput: any AudioInput
        public var audioOutput: any AudioOutput
        public var screen: (any ScreenSource)?
        public var tools: any MiniCPMToolExecuting
        public var overlay: (any Overlay)?
        /// 可选的前台应用标识读取器，用于检测切窗时立即让旧缓存截图失效。
        public var frontAppID: (@Sendable () async -> String?)?
        /// 截图失败时允许复用的最大旧帧有效期，默认 3 秒；超时或切窗即失效。
        public var frameMaxAge: Duration
        /// D3.2 音视解耦预算：单次同步等待新帧的上限（默认 150ms），超时立即不阻塞音频流。
        public var frameCaptureBudget: Duration
        /// 可选：当可信用户改口或明确停止时通知外部取消正在运行的旧任务/确认框。
        public var onCancelActiveWork: (@Sendable () async -> Void)?
        /// 可选：当麦克风检测到用户真实开口说话或发送文字指令时立即回调（用于 <50ms 刹停后台连续滚动，锁定眼前画面）。
        /// 返回 true 表示刚刚刹停了一个后台连续动作。
        public var onSpeechOnset: (@Sendable () async -> Bool)?

        public init(
            audioInput: any AudioInput,
            audioOutput: any AudioOutput,
            screen: (any ScreenSource)? = nil,
            tools: any MiniCPMToolExecuting,
            overlay: (any Overlay)? = nil,
            frontAppID: (@Sendable () async -> String?)? = nil,
            frameMaxAge: Duration = .seconds(3),
            frameCaptureBudget: Duration = .milliseconds(150),
            onCancelActiveWork: (@Sendable () async -> Void)? = nil,
            onSpeechOnset: (@Sendable () async -> Bool)? = nil
        ) {
            self.audioInput = audioInput
            self.audioOutput = audioOutput
            self.screen = screen
            self.tools = tools
            self.overlay = overlay
            self.frontAppID = frontAppID
            self.frameMaxAge = frameMaxAge
            self.frameCaptureBudget = frameCaptureBudget
            self.onCancelActiveWork = onCancelActiveWork
            self.onSpeechOnset = onSpeechOnset
        }
    }

    private let settings: MiniCPMRealtimeSettings
    private let apiKey: Secret
    private let dependencies: Dependencies
    private let locale: String
    private let open: (@Sendable (MiniCPMRealtimeConfiguration) throws -> any MiniCPMRealtimeSocket)?
    private let onLog: (@Sendable (String) -> Void)?
    /// When false, a unit is sent as soon as 16 000 samples are buffered. Tests use this
    /// so they never wait on the real clock.
    private let paceUnits: Bool
    private let bargeInThreshold: Float
    /// 连续无语音输入/无播报/无工具执行的自动挂断时长（默认读取 `settings.idleHangupSeconds`，60 秒）。
    private let idleTimeout: Duration?
    private let idleCheckInterval: Duration
    private let speechActivityThreshold: Float

    private var client: MiniCPMRealtimeClient?
    private var captureTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var idleWatchdogTask: Task<Void, Never>?
    /// 上一次确认的用户真实语音、播报结束或工具执行结束时刻（单纯服务端思考事件或稳态背景噪声绝不刷新）。
    private var lastActivityAt: ContinuousClock.Instant = .now
    /// 自适应环境底噪估计，避免持续背景声（风扇/空调/固定低噪）被误判为用户说话而永不挂断。
    private var ambientNoiseFloor: Float?
    /// 连续达到用户语音能量门槛的麦克风帧计数与累计采样数，过滤瞬态杂音与低稳态底噪。
    private var voiceActivityChunks = 0
    private var voiceActivitySamples = 0
    private var wasBusyWithPlaybackOrTool = false
    private var playbackTask: Task<Void, Never>?
    private var playbackContinuation: AsyncThrowingStream<AudioChunk, Error>.Continuation?
    private var toolTasks: [String: Task<Void, Never>] = [:]
    private var activeToolTask: Task<Void, Never>?
    private var activeToolID: String?
    private var activeToolRequest: String?
    /// 当前可信用户轮次编号（仅由真实麦克风人声或显式可信文本输入递增，网页文本绝不递增）。
    private var currentUserTurnID: UInt64 = 0
    /// 正在执行的桌面工具所属的用户轮次与目标版本。
    private var activeToolUserTurnID: UInt64?
    private var activeGoalRevision: Int = 1
    /// 语音通道来源未确认时暂停冲突写入，等待用户明确目标。
    private var awaitingUserClarification = false
    /// 记录最近一次可信用户输入被解析出的指令类型，用于区分用户改口/换任务与模型重试。
    private var pendingTrustedDirective: RealtimeDirectiveKind?
    /// 状态查询与执行分离限流器（08.1）：无新进展时限制高频重复状态轮询，停止时清空。
    private var statusPollLimiter = RealtimeStatusPollLimiter()
    /// 用户发出“别说了，继续做”后抑制普通进度播报，但保留任务运行与确认卡可见（D2.1）。
    private var suppressRoutineProgressSpeech = false
    /// 疑似用户插话期间暂缓即将发出的新写入动作，已授权只读查询可继续（D2.3）。
    private var suspectedBargeInDefersWrites = false
    /// 任务控制通道健康标志：异常时禁止继续派发新的桌面动作，保留本地停止（D2/D4）。
    private var controlChannelHealthy = true
    /// 暂停/接管后恢复时要求先重读屏幕，绝不盲用旧坐标（D2.1）。
    private var requiresScreenReverificationAfterResume = false
    /// 当前会话级追加约束与已终结任务号，防止迟到结果复活已取消任务。
    private var activeTaskConstraints: [String] = []
    private var cancelledTaskIDs: Set<String> = []
    /// 当前语音轮次内刚刚返回 `status=done` 的变更类工具去重记录，防止模型收到 done 后串行复读同一任务；
    /// D2.2 约束：纯麦克风检测到说话绝不自动清空该表，仅在明确新可信用户指令、任务控制修订或冷却窗口到期时才解除。
    private var completedToolRequestsInVoiceTurn: [String: ContinuousClock.Instant] = [:]
    private static let completedToolDedupeWindow: Duration = .seconds(30)
    /// 单调递增的桌面操作代次：每次用户接管即递增，令所有已排队或滞后到达的旧桌面动作立刻失效。
    private var actionGeneration: UInt64 = 0
    /// 用户主动接管鼠标/键盘后保持暂停一切会改变界面或滚动的动作，仅允许继续语音聊天或纯只读查询，
    /// 绝不因环境声音自动解除，仅在明确调用 `resumeDesktopControl()` 后恢复。
    private var pausedByUserTakeover = false
    private var running = false
    private var playing = false
    private var muted: Bool
    private var micMuted = false
    private var lastAnnotationNotifyAt: ContinuousClock.Instant?
    /// 刚因用户开口插话刹停了后台连续动作（如慢慢往下滑），允许紧随其后的新点击/打开请求直接抢占执行。
    private var continuousStoppedBySpeechOnset = false
    private var playbackGeneration: UInt64 = 0
    private var unitIndex = 0
    private var pendingSamples: [Float] = []
    /// 缓存的最近一张截屏及其采集时间、前台应用身份与单调帧序号，避免截图失败时无限复用过期或旧窗口画面。
    private var lastJPEG: (data: Data, capturedAt: ContinuousClock.Instant, appID: String?, seq: UInt64)?
    private var lastJPEGSequence: UInt64 = 0
    /// D3.2 音视解耦：独立单槽位异步取帧任务（限制积压=1，慢截图不拖住音频采集与 1s 发送节奏）。
    private var frameRefreshTask: Task<Void, Never>?
    private var frameRefreshWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var lastVisualDegradedNotified = false
    /// D3.1 主动反馈协调器：按 (taskID, revision, seq) 去重、跟踪四态、延后合并与旧确认作废。
    private var feedbackCoordinator = ProactiveFeedbackCoordinator()
    /// 当最近截图失败且缓存画面已过期或窗口已切换时为 true，暂停依赖视觉的桌面动作直到重新抓到新帧。
    private var visualStale = false
    /// 脱敏双工时间线记录器（D0）：仅记录事件类别、相对毫秒、匿名标识与状态。
    private var timeline = MiniCPMDuplexTimelineRecorder()
    /// 最近一次可信用户输入授权判定（如否定纯问答/犹豫/纯进度查询/禁止读屏/只读调查），用于在 `startTool` 入口统一拦截越权读取与桌面操作。
    private var latestTrustedAuthorizationVerdict: MiniCPMDesktopTools.RequestAuthorizationVerdict = .allowAction
    /// 当用户明确说“不要读屏/别看屏幕”时立即可置 true：立即停止截屏与发帧、排空积压旧帧，并拦截读屏工具（T04）。
    private var screenCaptureSuppressed = false
    /// 抓帧代次：每次进入禁读屏时递增，确保正在进行且忽略取消的迟到抓帧回调绝不回填旧缓存 `lastJPEG`。
    private var screenCaptureGeneration: UInt64 = 0
    /// 最近一次可信用户输入对应的权限边界（绝不因模型缩短工具参数而扩大权限，T03）。
    private var latestTrustedPermissions = TurnPermissionBoundary()
    /// 当前会话中已实际发送的 `input.tool_result` 与 `input.standalone_event` 匿名 ID，用于校验回执唯一关联。
    private var sentToolResultIDs: Set<String> = []
    private var sentStandaloneEventIDs: Set<String> = []
    private var rejectedToolResultIDs: Set<String> = []
    private var rejectedStandaloneEventIDs: Set<String> = []
    private var unmatchedAckCount = 0
    /// 脱敏播报与用户确认计数，与服务端消费严格分开统计（R4.5/R5.4）。
    private var spokenFeedbackCount = 0
    private var spokenAudioPlayedTurnCount = 0
    private var audioBargeInStopCount = 0
    private var droppedInterruptedAudioChunks = 0
    private var firstAudioPlayRelativeMs: Int?
    private var firstBargeInStopRelativeMs: Int?
    private var postBargeInReplyRelativeMs: Int?
    private var userConfirmedCount = 0
    private var activeClockOrigin: ContinuousClock.Instant = .now
    private let injectedClockOrigin: ContinuousClock.Instant?
    /// R4.5：脱敏工具调用错误诊断清单（仅匿名序号、工具名、错误类别、参数类型与缺失字段，绝不含原文）。
    private var toolErrorRecords: [MiniCPMToolErrorDiagnosticRecord] = []
    private var toolCallSequence = 0
    private let toolsOverride: [MiniCPMToolDeclaration]?
    private let reconnectResumeHint: String?
    /// 服务端在 `session.created` 返回的非敏感能力项。
    private var negotiatedCapabilities: MiniCPMSessionCapabilities?
    private var negotiatedCreatedKeys: [String] = []
    /// 服务端已确认消费的 `input.tool_result` 与 `input.standalone_event` ID 集合。
    private var consumedToolResultIDs: Set<String> = []
    private var consumedStandaloneEventIDs: Set<String> = []
    /// 最近一次收到 `response.unit.started` 与 `response.unit.committed` 的单元序号。
    private var lastStartedUnitIndex: Int?
    private var lastCommittedUnitIndex: Int?
    private var handledTools: Set<String> = []
    private var spokenText = ""
    /// After barge-in, late PCM from the interrupted spoken turn is dropped until that turn ends
    /// or a new thought begins. The FC duplex protocol has no documented response.cancel.
    private var dropInterruptedSpeech = false
    /// Consecutive microphone chunks above the barge-in threshold, and their sample count.
    private var bargeInChunks = 0
    private var bargeInSamples = 0
    /// About 250 ms at 16 kHz, and never a single transient.
    private let bargeInMinimumChunks = 3
    private let bargeInMinimumSamples = 4_000

    private let eventsContinuation: AsyncStream<MiniCPMRealtimeSessionEvent>.Continuation
    public let events: AsyncStream<MiniCPMRealtimeSessionEvent>

    public init(
        settings: MiniCPMRealtimeSettings,
        apiKey: Secret,
        dependencies: Dependencies,
        locale: String = "zh-CN",
        paceUnits: Bool = true,
        bargeInThreshold: Float = 0.035,
        idleTimeout: Duration? = nil,
        idleCheckInterval: Duration = .seconds(1),
        speechActivityThreshold: Float = 0.025,
        initiallyPausedByTakeover: Bool = false,
        toolsOverride: [MiniCPMToolDeclaration]? = nil,
        reconnectResumeHint: String? = nil,
        clockOrigin: ContinuousClock.Instant? = nil,
        onLog: (@Sendable (String) -> Void)? = nil,
        open: (@Sendable (MiniCPMRealtimeConfiguration) throws -> any MiniCPMRealtimeSocket)? = nil
    ) {
        self.settings = settings
        self.apiKey = apiKey
        self.dependencies = dependencies
        self.locale = locale
        self.paceUnits = paceUnits
        self.bargeInThreshold = bargeInThreshold
        if let idleTimeout {
            self.idleTimeout = idleTimeout > .zero ? idleTimeout : nil
        } else {
            self.idleTimeout = .seconds(settings.idleHangupSeconds)
        }
        self.idleCheckInterval = idleCheckInterval > .zero ? idleCheckInterval : .milliseconds(50)
        self.speechActivityThreshold = speechActivityThreshold
        self.pausedByUserTakeover = initiallyPausedByTakeover
        self.toolsOverride = toolsOverride
        self.reconnectResumeHint = reconnectResumeHint
        self.injectedClockOrigin = clockOrigin
        self.onLog = onLog
        self.open = open
        self.muted = !settings.generateAudio
        let (events, continuation) = AsyncStream<MiniCPMRealtimeSessionEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        self.events = events
        self.eventsContinuation = continuation
    }

    deinit {
        eventsContinuation.finish()
    }

    public func start() async throws {
        guard !running else { return }
        _ = try settings.validatedEndpoint()
        if settings.mode == .omni, dependencies.screen == nil {
            throw CPMDiveError.invalidInput("Omni mode needs a screen source")
        }
        let prompt = Self.systemPrompt(
            locale: locale,
            mode: settings.mode,
            muted: muted,
            duplexFlags: settings.duplexFlags,
            reconnectResumeHint: reconnectResumeHint
        )
        let configuration = MiniCPMRealtimeConfiguration(
            endpoint: settings.endpoint,
            mode: settings.mode,
            apiKey: apiKey,
            systemPrompt: prompt,
            tools: toolsOverride ?? MiniCPMDesktopTools.declarations(for: settings.duplexFlags),
            generateAudio: settings.generateAudio && !muted,
            maxSliceNums: settings.maxSliceNums
        )
        let client = MiniCPMRealtimeClient(configuration: configuration, open: open)
        self.client = client
        let stream = try await client.connect()
        running = true
        let sid = await client.sessionID ?? ""
        negotiatedCapabilities = await client.sessionCapabilities
        negotiatedCreatedKeys = await client.createdEventKeys
        activeClockOrigin = injectedClockOrigin ?? .now
        timeline.reset(origin: activeClockOrigin)
        feedbackCoordinator.reset()
        lastVisualDegradedNotified = false
        latestTrustedAuthorizationVerdict = .allowAction
        sentToolResultIDs.removeAll(keepingCapacity: false)
        sentStandaloneEventIDs.removeAll(keepingCapacity: false)
        rejectedToolResultIDs.removeAll(keepingCapacity: false)
        rejectedStandaloneEventIDs.removeAll(keepingCapacity: false)
        unmatchedAckCount = 0
        spokenFeedbackCount = 0
        spokenAudioPlayedTurnCount = 0
        audioBargeInStopCount = 0
        droppedInterruptedAudioChunks = 0
        firstAudioPlayRelativeMs = nil
        firstBargeInStopRelativeMs = nil
        postBargeInReplyRelativeMs = nil
        userConfirmedCount = 0
        toolErrorRecords.removeAll(keepingCapacity: false)
        toolCallSequence = 0
        consumedToolResultIDs.removeAll(keepingCapacity: false)
        consumedStandaloneEventIDs.removeAll(keepingCapacity: false)
        lastStartedUnitIndex = nil
        lastCommittedUnitIndex = nil
        timeline.record(.sessionCreated, anonymousID: sid.isEmpty ? "session" : sid, status: settings.mode.rawValue)
        eventsContinuation.yield(.connected(sessionID: sid))
        if let caps = negotiatedCapabilities {
            onLog?("minicpm connected session=\(sid) mode=\(settings.mode.rawValue) fc_duplex=\(caps.fcDuplex.map(String.init) ?? "unknown") model=\(caps.model ?? "unknown")")
        } else {
            onLog?("minicpm connected session=\(sid) mode=\(settings.mode.rawValue)")
        }
        let audioReadyBadge = appText(
            "MiniCPM-o 5.5 · Preparando microfone…",
            "MiniCPM-o 5.5 · Starting microphone…",
            chinese: "MiniCPM-o 5.5 · 正在启动麦克风…"
        )
        await dependencies.overlay?.show(state: .thinking, detail: audioReadyBadge)

        eventTask = Task { [weak self] in
            do {
                for try await event in stream {
                    await self?.handle(event)
                }
                await self?.handleStreamEOF()
            } catch {
                await self?.fail("connection failed: \(error.localizedDescription)")
            }
        }
        captureTask = Task { [weak self] in
            await self?.captureLoop()
        }
        lastActivityAt = ContinuousClock.now
        ambientNoiseFloor = nil
        voiceActivityChunks = 0
        voiceActivitySamples = 0
        wasBusyWithPlaybackOrTool = false
        completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: false)
        if let idleTimeout {
            let checkInterval = idleCheckInterval
            idleWatchdogTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: checkInterval)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    if await self.checkIdleTimeoutIfNeeded(limit: idleTimeout) {
                        return
                    }
                }
            }
        }
    }

    private func checkIdleTimeoutIfNeeded(limit: Duration) async -> Bool {
        guard running else { return true }
        // 正在播报或正在执行桌面/网页工具时暂停倒计时，并在刚结束的那一刻重新起算空闲时长，
        // 保证既不会在长任务执行中途误挂断，也不会让单纯服务端思考事件无限续命。
        let busyNow = playing || activeToolTask != nil || !toolTasks.isEmpty
        if busyNow {
            wasBusyWithPlaybackOrTool = true
            lastActivityAt = ContinuousClock.now
            return false
        }
        if wasBusyWithPlaybackOrTool {
            wasBusyWithPlaybackOrTool = false
            lastActivityAt = ContinuousClock.now
            return false
        }
        let elapsed = ContinuousClock.now - lastActivityAt
        guard elapsed >= limit else { return false }
        let seconds = max(1, Int(limit.components.seconds))
        onLog?("minicpm idle auto-hangup after \(seconds)s without voice activity")
        eventsContinuation.yield(.idleTimedOut(seconds: seconds))
        await stop()
        return true
    }

    /// 区分“真实用户开口说话”与“持续稳态背景底噪”（第六轮 P2-4）：
    /// 稳态背景音会被底噪基线快速吸收（`ambientNoiseFloor`），只有明显高出底噪且超过阈值的连续语音（≥3 帧且 ≥4000 采样）才算用户发言。
    private func observeMicrophoneActivity(chunkRMS: Float, sampleCount: Int) {
        guard chunkRMS.isFinite, chunkRMS >= 0 else { return }
        if let floor = ambientNoiseFloor {
            // 语音门槛要求既高于绝对阈值，又显著高出稳态环境底噪（至少 2.0 倍且有 +0.02 裕度）。
            let dynamicThreshold = max(speechActivityThreshold, floor * 2.0 + 0.02)
            if chunkRMS >= dynamicThreshold {
                voiceActivityChunks += 1
                voiceActivitySamples += sampleCount
                if voiceActivityChunks >= 3, voiceActivitySamples >= 4_000 {
                    lastActivityAt = ContinuousClock.now
                    voiceActivityChunks = 0
                    voiceActivitySamples = 0
                    // D2.2 / D2.3：检测到说话只推进语音轮次并暂缓即将发出的新写入，
                    // 绝不自动清空已完成写入的防复读表（防止闲聊或环境人声解除写入去重导致重复写入）。
                    currentUserTurnID &+= 1
                    suspectedBargeInDefersWrites = true
                    if let onSpeechOnset = dependencies.onSpeechOnset {
                        Task { [weak self] in
                            let stoppedContinuous = await onSpeechOnset()
                            if stoppedContinuous {
                                await self?.markContinuousStoppedBySpeechOnset()
                            }
                        }
                    }
                }
            } else {
                voiceActivityChunks = 0
                voiceActivitySamples = 0
                let wasSpeaking = suspectedBargeInDefersWrites
                suspectedBargeInDefersWrites = false
                if wasSpeaking {
                    Task { [weak self] in
                        await self?.flushDeferredProactiveFeedback()
                    }
                }
                // 稳态背景音缓慢并入底噪基线。
                ambientNoiseFloor = floor * 0.85 + chunkRMS * 0.15
            }
        } else {
            // 首帧先建立底噪基线；若首帧本身就是极强近场人声（>= 0.15）则从低基线起步。
            ambientNoiseFloor = min(chunkRMS, 0.12)
            if chunkRMS >= max(speechActivityThreshold, 0.15) {
                voiceActivityChunks = 1
                voiceActivitySamples = sampleCount
            }
        }
    }

    private func markContinuousStoppedBySpeechOnset() {
        continuousStoppedBySpeechOnset = true
    }

    public func stop() async {
        guard running || client != nil else { return }
        running = false
        idleWatchdogTask?.cancel()
        idleWatchdogTask = nil
        captureTask?.cancel()
        captureTask = nil
        frameRefreshTask?.cancel()
        frameRefreshTask = nil
        let pendingFrameWaiters = frameRefreshWaiters.values
        frameRefreshWaiters.removeAll(keepingCapacity: false)
        for waiter in pendingFrameWaiters { waiter.resume() }
        eventTask?.cancel()
        eventTask = nil
        for task in toolTasks.values { task.cancel() }
        toolTasks.removeAll()
        activeToolTask?.cancel()
        activeToolTask = nil
        activeToolID = nil
        activeToolRequest = nil
        activeToolUserTurnID = nil
        pendingTrustedDirective = nil
        awaitingUserClarification = false
        statusPollLimiter.reset()
        completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: false)
        suppressRoutineProgressSpeech = false
        suspectedBargeInDefersWrites = false
        requiresScreenReverificationAfterResume = false
        latestTrustedAuthorizationVerdict = .allowAction
        activeTaskConstraints.removeAll(keepingCapacity: false)
        cancelledTaskIDs.removeAll(keepingCapacity: false)
        actionGeneration &+= 1
        pausedByUserTakeover = false
        continuousStoppedBySpeechOnset = false
        lastJPEG = nil
        visualStale = false
        lastVisualDegradedNotified = false
        feedbackCoordinator.reset()
        await interruptPlayback()
        await dependencies.audioInput.stop()
        await client?.close()
        client = nil
        await dependencies.overlay?.hide()
        eventsContinuation.yield(.closed)
    }

    /// Stops local playback immediately so the assistant never talks over the person.
    public func interruptPlayback() async {
        let wasPlaying = playing
        playbackGeneration &+= 1
        playing = false
        playbackContinuation?.finish()
        playbackContinuation = nil
        playbackTask?.cancel()
        playbackTask = nil
        if wasPlaying {
            audioBargeInStopCount += 1
            let ms = relativeMsNow()
            if firstBargeInStopRelativeMs == nil { firstBargeInStopRelativeMs = ms }
            timeline.record(.playbackStopped, anonymousID: "audio_barge_in", status: "stopped")
            feedbackCoordinator.markLatestSpokenInterrupted()
        }
        await dependencies.audioOutput.stop()
    }

    /// 新回合开始播报前静默排空上一轮未播完的旧音频轨，避免双轨叠音（不误计为用户打断次数）。
    private func clearStalePlaybackBeforeNewTurn() async {
        guard playing || playbackTask != nil || playbackContinuation != nil else { return }
        playbackGeneration &+= 1
        playing = false
        playbackContinuation?.finish()
        playbackContinuation = nil
        playbackTask?.cancel()
        playbackTask = nil
        await dependencies.audioOutput.stop()
    }

    private func relativeMsNow() -> Int {
        let elapsed = ContinuousClock.now - activeClockOrigin
        return max(0, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
    }

    /// Updates mute state for the live session; muting immediately stops any spoken playback.
    public func setMuted(_ muted: Bool) async {
        self.muted = muted
        if muted {
            await interruptPlayback()
        }
    }

    /// 用户主动接管鼠标/键盘或点击停止时调用：立即递增任务代次、取消正在运行与排队的全部桌面操作，
    /// 并保持暂停直到用户明确恢复控制（绝不按计时器或环境音量自动解除）。
    public func recordUserTakeover(exceptCallID: String? = nil) async {
        actionGeneration &+= 1
        pausedByUserTakeover = true
        let pending = toolTasks
        toolTasks.removeAll()
        activeToolTask = nil
        activeToolID = nil
        activeToolRequest = nil
        activeToolUserTurnID = nil
        pendingTrustedDirective = nil
        completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: false)
        var cancelledCount = 0
        for (id, task) in pending where id != exceptCallID {
            task.cancel()
            cancelledCount += 1
        }
        await dependencies.onCancelActiveWork?()
        onLog?("minicpm user takeover gen=\(actionGeneration) cancelled=\(cancelledCount)")
        if running, exceptCallID == nil {
            await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
        }
    }

    /// 用户发出新的明确控制指令后解除接管暂停，恢复桌面操作派发，并标记须先重读屏幕（D2.1）。
    public func resumeDesktopControl() {
        guard pausedByUserTakeover else { return }
        pausedByUserTakeover = false
        suspectedBargeInDefersWrites = false
        requiresScreenReverificationAfterResume = true
        onLog?("minicpm desktop control resumed gen=\(actionGeneration) reverificationRequired=true")
        if running, activeToolTask == nil {
            let badge = listeningBadge()
            Task { [overlay = dependencies.overlay] in
                await overlay?.show(state: .listening, detail: badge)
            }
        }
    }

    /// 设置控制通道健康状态（D2/D4 回退要求：控制通道异常时禁止继续派发桌面动作，保留本地停止）。
    public func setControlChannelHealthy(_ healthy: Bool) {
        controlChannelHealthy = healthy
        onLog?("minicpm controlChannelHealthy=\(healthy)")
    }

    /// 供测试与诊断读取当前是否处于人工接管暂停态、画面过期态、当前目标版本、待澄清状态、D2 调度态及 D0 双工观测信息。
    public var isDesktopPausedByTakeover: Bool { pausedByUserTakeover }
    public var isVisualFrameStale: Bool { visualStale }
    public var currentGoalRevision: Int { activeGoalRevision }
    public var isAwaitingUserClarification: Bool { awaitingUserClarification }
    public var isRoutineProgressSpeechSuppressed: Bool { suppressRoutineProgressSpeech }
    public var isSuspectedBargeInDeferringWrites: Bool { suspectedBargeInDefersWrites }
    public var isControlChannelHealthy: Bool { controlChannelHealthy }
    public var needsScreenReverificationAfterResume: Bool { requiresScreenReverificationAfterResume }
    public var currentTaskConstraints: [String] { activeTaskConstraints }
    public var proactiveFeedbackMetrics: ProactiveFeedbackCoordinator.Metrics { feedbackCoordinator.metrics }

    /// D3.1 将脱敏的任务阶段/阻碍/终态事实通过 `input.standalone_event` 注入实时会话。
    /// 严格不刷新 `lastActivityAt`，避免靠虚假事件延长空闲自动挂断计时器（D3.2）。
    @discardableResult
    public func emitProactiveFeedback(_ event: ProactiveFeedbackEvent) async -> ProactiveFeedbackCoordinator.EnqueueDecision {
        let decision = feedbackCoordinator.submit(
            event,
            proactiveEnabled: settings.duplexFlags.proactiveFeedbackEnabled,
            userSpeaking: suspectedBargeInDefersWrites,
            routineSpeechSuppressed: suppressRoutineProgressSpeech
        )
        guard case let .sendNow(ready) = decision else {
            return decision
        }
        await sendStandaloneFeedbackEvent(ready)
        return decision
    }

    /// 冲刷在用户说话期间被延后并合并的最新阶段进度。
    public func flushDeferredProactiveFeedback() async {
        guard running, !suspectedBargeInDefersWrites else { return }
        let readyEvents = feedbackCoordinator.drainDeferredEvents(
            proactiveEnabled: settings.duplexFlags.proactiveFeedbackEnabled,
            routineSpeechSuppressed: suppressRoutineProgressSpeech
        )
        for event in readyEvents {
            await sendStandaloneFeedbackEvent(event)
        }
    }

    /// 登记用户对冲突/高危提示的明确确认（严格绑定当前版本、目标与动作；服务端回执绝不等于确认）。
    @discardableResult
    public func confirmProactivePrompt(eventID: String, target: String, action: String) -> Bool {
        let confirmed = feedbackCoordinator.recordUserConfirmation(
            eventID: eventID,
            activeRevision: activeGoalRevision,
            target: target,
            action: action
        )
        if confirmed {
            userConfirmedCount += 1
        }
        return confirmed
    }

    public func hasValidProactiveConfirmation(taskID: String, target: String, action: String) -> Bool {
        feedbackCoordinator.hasValidUserConfirmation(
            taskID: taskID,
            revision: activeGoalRevision,
            target: target,
            action: action
        )
    }

    public func proactiveFeedbackState(for eventID: String) -> ProactiveFeedbackDeliveryState? {
        feedbackCoordinator.deliveryState(for: eventID)
    }

    private func sendStandaloneFeedbackEvent(_ event: ProactiveFeedbackEvent) async {
        guard running, let client else { return }
        var payload: [String: Any] = [
            "task_id": event.taskID,
            "revision": event.revision,
            "seq": event.seq,
            "kind": event.kind.rawValue,
            "fact": event.factSummary,
        ]
        if let missing = event.missingEvidence, !missing.isEmpty {
            payload["missing_evidence"] = missing
        }
        if let target = event.boundTarget, !target.isEmpty {
            payload["target"] = target
        }
        if let action = event.boundAction, !action.isEmpty {
            payload["action"] = action
        }
        let encoded = MiniCPMDesktopTools.encodeJSON(payload)
        do {
            try await client.sendStandaloneEvent(id: event.eventID, content: encoded)
            sentStandaloneEventIDs.insert(event.eventID)
            timeline.record(.standaloneEventSent, anonymousID: event.eventID, status: event.kind.rawValue)
        } catch {
            onLog?("minicpm standalone_event send failed id=\(event.eventID)")
        }
    }
    public var sessionCapabilities: MiniCPMSessionCapabilities? { negotiatedCapabilities }
    public var sessionCreatedEventKeys: [String] { negotiatedCreatedKeys }
    public func protocolUnitObservations() async -> [MiniCPMProtocolFieldObservation] {
        await client?.observedUnitStructures ?? []
    }
    public var hasActiveDesktopTool: Bool { activeToolTask != nil }
    public var unmatchedAcknowledgementCount: Int { unmatchedAckCount }
    public var duplexTimelineSnapshot: [MiniCPMDuplexTimelineEntry] { timeline.snapshot }
    public var acknowledgedToolResultIDs: Set<String> { consumedToolResultIDs }
    public var acknowledgedStandaloneEventIDs: Set<String> { consumedStandaloneEventIDs }
    public var latestStartedUnitIndex: Int? { lastStartedUnitIndex }
    public var latestCommittedUnitIndex: Int? { lastCommittedUnitIndex }
    public var toolErrorDiagnostics: [MiniCPMToolErrorDiagnosticRecord] { toolErrorRecords }

    /// R4.5/R5.4：分列发送数、应答数、消费数、拒绝数、未决数，以及文本回复、真实音频播放、打断停播与用户确认数。
    public var ackDeliverySummary: MiniCPMAckDeliverySummary {
        let toolAcked = consumedToolResultIDs.union(rejectedToolResultIDs)
        let eventAcked = consumedStandaloneEventIDs.union(rejectedStandaloneEventIDs)
        return MiniCPMAckDeliverySummary(
            toolResultsSent: sentToolResultIDs.count,
            toolResultsAcked: toolAcked.count,
            toolResultsConsumed: consumedToolResultIDs.count,
            toolResultsRejected: rejectedToolResultIDs.count,
            toolResultsPending: sentToolResultIDs.subtracting(toolAcked).count,
            standaloneEventsSent: sentStandaloneEventIDs.count,
            standaloneEventsAcked: eventAcked.count,
            standaloneEventsConsumed: consumedStandaloneEventIDs.count,
            standaloneEventsRejected: rejectedStandaloneEventIDs.count,
            standaloneEventsPending: sentStandaloneEventIDs.subtracting(eventAcked).count,
            unmatchedCount: unmatchedAckCount,
            spokenFeedbackCount: spokenFeedbackCount,
            spokenAudioPlayedTurnCount: spokenAudioPlayedTurnCount,
            audioBargeInStopCount: audioBargeInStopCount,
            droppedInterruptedAudioChunks: droppedInterruptedAudioChunks,
            firstAudioPlayRelativeMs: firstAudioPlayRelativeMs,
            firstBargeInStopRelativeMs: firstBargeInStopRelativeMs,
            postBargeInReplyRelativeMs: postBargeInReplyRelativeMs,
            userConfirmedCount: userConfirmedCount
        )
    }

    /// 仅供受控测试入口模拟用户在音频播报期间开口打断，实证本地立即停播与旧音频丢弃。
    public func injectSimulatedUserBargeInForTesting() async {
        guard running else { return }
        timeline.record(.bargeIn, anonymousID: "user_voice", status: playing ? "during_playback" : "idle")
        dropInterruptedSpeech = true
        await interruptPlayback()
    }

    /// 仅供受控测试入口注入模拟服务端 JSON 帧（走完全相同的协议解码与准入拦截路径，验证同一构建在真机上读取前拒绝）。
    public func injectSimulatedServerEventForTesting(_ rawJSON: String) async {
        guard running else { return }
        if let event = try? MiniCPMRealtimeProtocol.decodeEvent(rawJSON) {
            await handle(event)
        }
    }

    /// 登记来自可信或不可信通道的新用户输入事件（04.1 / 04.2 / 04.3）：
    /// - 网页文字（`.untrustedPageContent`）绝不能改变任务目标或版本号；
    /// - 无法确认来源的语音（`.unverifiedVoice`）暂停冲突写入并要求用户明确目标；
    /// - 可信用户语音/文本递增用户轮次，遇到“先停一下”立即撤销派发资格，遇到改口则递增版本号并作废旧步骤。
    @discardableResult
    public func recordUserInputEvent(source: TrustedUserInputSource, text: String? = nil) async -> RealtimeDirectiveKind? {
        switch source {
        case .untrustedPageContent:
            onLog?("minicpm ignored untrusted page content directive")
            return nil
        case .unverifiedVoice:
            awaitingUserClarification = true
            onLog?("minicpm unverified voice source; pausing conflicting writes until clarified")
            return .ambiguous
        case .trustedVoice, .trustedText:
            currentUserTurnID &+= 1
            awaitingUserClarification = false
            suspectedBargeInDefersWrites = false
            let hasActive = activeToolTask != nil
            let provenance: TurnInputProvenance = source == .trustedText ? .trustedTypedText : .trustedVoiceTranscript
            let parsedDirective = text.map { AutonomousIntentParser.parse($0, provenance: provenance, hasActiveTask: hasActive) }
            let authVerdict = text.map { MiniCPMDesktopTools.evaluateRequestAuthorization($0, hasActiveTask: hasActive) } ?? .allowAction
            latestTrustedAuthorizationVerdict = authVerdict
            if let parsedDirective {
                latestTrustedPermissions = parsedDirective.permissions
            }
            if authVerdict == .forbidScreenCapture || parsedDirective?.constraints.contains("forbid_screen_capture") == true {
                // T04：“不要读屏”立即生效：递增抓帧代次、停止采帧、排空积压旧帧，并阻断读屏和桌面工具调用。
                suppressScreenCaptureImmediately(reason: "user_forbid_screen")
                actionGeneration &+= 1
                return .ambiguous
            } else {
                screenCaptureSuppressed = false
            }
            if authVerdict == .refuseNegatedQuestionOnly || authVerdict == .refuseHesitantUncommitted {
                // D1.3 + 复审：用户明确否定操作（纯问答）或犹豫未决时，取消未发出的准备动作，禁止读取选区或动桌面。
                actionGeneration &+= 1
                var cancelledPrepare = 0
                for (id, task) in toolTasks where activeToolRequest?.hasPrefix("\(MiniCPMDesktopTools.prepareDesktop)\u{0}") == true {
                    task.cancel()
                    toolTasks.removeValue(forKey: id)
                    cancelledPrepare += 1
                }
                if activeToolRequest?.hasPrefix("\(MiniCPMDesktopTools.prepareDesktop)\u{0}") == true {
                    activeToolTask = nil
                    activeToolID = nil
                    activeToolRequest = nil
                    activeToolUserTurnID = nil
                }
                onLog?("minicpm trusted utterance refused desktop/read reason=\(authVerdict.rawValue) cancelledPrepare=\(cancelledPrepare)")
                return .ambiguous
            }
            if authVerdict == .progressQueryOnly {
                // 任务进行中问“现在到哪了”：仅允许 get_task_status，不取消原任务、不读取前台选区。
                return .continueExisting
            }
            let directive = text.map { RealtimeDirectiveClassifier.classify($0, hasActiveTask: hasActive) }
            // D2.1：“别说了，继续做”只打断本地播报、抑制普通进度语音，绝不取消当前任务也不解除去重。
            if directive == .muteSpeechOnly {
                suppressRoutineProgressSpeech = true
                await interruptPlayback()
                dropInterruptedSpeech = true
                timeline.record(.playbackStopped, anonymousID: "mute_speech_only", status: "task_kept")
                onLog?("minicpm mute_speech_only: stopped playback while preserving active task")
                return .muteSpeechOnly
            }
            completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: true)
            pendingTrustedDirective = directive
            if directive == .pauseOrStop {
                await recordUserTakeover()
                return .pauseOrStop
            }
            if directive == .amendment || directive == .resumeAndAmend || directive == .switchNewTask {
                if directive == .resumeAndAmend {
                    pausedByUserTakeover = false
                }
                activeGoalRevision += 1
                actionGeneration &+= 1
                let stale = toolTasks
                toolTasks.removeAll()
                activeToolTask = nil
                activeToolID = nil
                activeToolRequest = nil
                activeToolUserTurnID = nil
                for task in stale.values { task.cancel() }
                await dependencies.onCancelActiveWork?()
                onLog?("minicpm user \(directive?.rawValue ?? "amend") bumped revision=\(activeGoalRevision) gen=\(actionGeneration)")
            }
            return directive
        }
    }

    public var isScreenCaptureSuppressed: Bool { screenCaptureSuppressed }
    public var currentTrustedPermissions: TurnPermissionBoundary { latestTrustedPermissions }
    public var activeTurnContext: (revision: Int, permissions: TurnPermissionBoundary) {
        (activeGoalRevision, latestTrustedPermissions)
    }

    private func suppressScreenCaptureImmediately(reason: String) {
        screenCaptureSuppressed = true
        screenCaptureGeneration &+= 1
        frameRefreshTask?.cancel()
        frameRefreshTask = nil
        lastJPEG = nil
        let waiters = frameRefreshWaiters.values
        frameRefreshWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
        onLog?("minicpm screen_capture_suppressed=true gen=\(screenCaptureGeneration) reason=\(reason)")
    }

    /// Ends the current playback stream cleanly once the server finishes speaking, letting queued
    /// audio drain naturally before `playbackEnded` clears `playing`.
    private func finishPlaybackStream() {
        playbackContinuation?.finish()
        playbackContinuation = nil
    }

    public var isPlaying: Bool { playing }
    public var isMicrophoneMuted: Bool { micMuted }

    /// 切换实时会话中的麦克风静音状态（保持连接与画面流在线，适合闭麦看屏或切打字输入）。
    public func setMicrophoneMuted(_ isMuted: Bool) async {
        guard micMuted != isMuted else { return }
        micMuted = isMuted
        onLog?("minicpm mic_muted=\(isMuted)")
        if running {
            await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
        }
    }

    /// 在实时会话中直接向 MiniCPM-o 5.5 注入用户键盘输入的文字消息（实现 Skydive 式语音/打字无缝切换）。
    @discardableResult
    public func sendUserTextMessage(_ rawText: String) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard running, let client, !text.isEmpty else { return false }
        lastActivityAt = .now
        // 统一 ⌘D 文字与语音入口的意图、权限边界（禁读屏、只读、改口升级版本、停止等），确保两端行为完全一致（T19）。
        _ = await recordUserInputEvent(source: .trustedText, text: text)
        if let onSpeechOnset = dependencies.onSpeechOnset, await onSpeechOnset() {
            continuousStoppedBySpeechOnset = true
        }
        if playing {
            await interruptPlayback()
            dropInterruptedSpeech = true
            spokenText = ""
            eventsContinuation.yield(.interrupted)
        }
        let eventID = "usr_\(UUID().uuidString.prefix(8))"
        let payload = MiniCPMDesktopTools.encodeJSON([
            "type": "user_text_message",
            "text": text,
        ])
        do {
            try await client.sendStandaloneEvent(id: eventID, content: payload)
            sentStandaloneEventIDs.insert(eventID)
            timeline.record(.standaloneEventSent, anonymousID: eventID, status: "user_text")
            onLog?("minicpm user_text sent id=\(eventID) chars=\(text.count)")
            await dependencies.overlay?.show(state: .thinking, detail: locale.lowercased().hasPrefix("zh") ? "MiniCPM-o 5.5 · 处理文字指令" : "MiniCPM-o 5.5 · Thinking")
            return true
        } catch {
            onLog?("minicpm user_text send failed id=\(eventID)")
            return false
        }
    }

    /// 动态分步教学续步闭环：
    /// 严禁额外调用 `sendUnit`（`captureLoop` 已严格按 1 unit/s 节奏持续推送最新画面，额外插队发送会触发服务端 `input_rate_exceeded` 断线）。
    /// 直接在 850ms 新界面稳定后发送 `walkthrough_step_completed` 事件触发模型主动圈出并讲解第 N+1 步。
    public func advanceWalkthroughStep(
        goal: String,
        completedStep: Int,
        completedLabel: String,
        trigger: String
    ) async {
        guard running, let client else { return }
        let now = ContinuousClock.now
        if let last = lastAnnotationNotifyAt, (now - last) < .milliseconds(700) { return }
        lastAnnotationNotifyAt = now
        lastActivityAt = now

        let nextStep = completedStep + 1
        let eventID = "walk_\(UUID().uuidString.prefix(8))"
        let payload = MiniCPMDesktopTools.encodeJSON([
            "type": "walkthrough_step_completed",
            "goal": goal,
            "completed_step": completedStep,
            "completed_label": completedLabel,
            "next_step": nextStep,
            "trigger": trigger,
            "instruction": "用户刚刚完成了「\(goal)」的第 \(completedStep) 步（\(completedLabel)），你现在看到的是最新屏幕画面。请立即推进教学，不要停在原地：若还没到达最终目标控件，请立刻口头简短说明并调用 annotate_screen(goal=\"\(goal)\", step=\(nextStep), ...) 圈出第 \(nextStep) 步要点的位置；若已露出最终控件（如亮度滑块/目标设置项），请圈出它并说明如何调节；若全部演示/教学已完成，请调用 annotate_screen(action=\"finish\") 并简短总结。",
        ])
        do {
            try await client.sendStandaloneEvent(id: eventID, content: payload)
            sentStandaloneEventIDs.insert(eventID)
            timeline.record(.standaloneEventSent, anonymousID: eventID, status: "walkthrough_next")
            onLog?("minicpm walkthrough_advance sent id=\(eventID) step=\(completedStep)->\(nextStep) trigger=\(trigger)")
            await dependencies.overlay?.show(
                state: .thinking,
                detail: locale.lowercased().hasPrefix("zh")
                    ? "MiniCPM-o 5.5 · 引导第 \(nextStep) 步…"
                    : "MiniCPM-o 5.5 · Step \(nextStep)…"
            )
        } catch {
            onLog?("minicpm walkthrough_advance send failed id=\(eventID)")
        }
    }

    /// 非分步教学模式下的单次标注点击通知（保持向后兼容）。
    public func notifyAnnotationClicked(label: String, remainingCount: Int) async {
        guard running, let client else { return }
        let now = ContinuousClock.now
        if let last = lastAnnotationNotifyAt, (now - last) < .milliseconds(600) { return }
        lastAnnotationNotifyAt = now
        let eventID = "ann_\(UUID().uuidString.prefix(8))"
        let payload = MiniCPMDesktopTools.encodeJSON([
            "type": "user_clicked_annotation",
            "clicked_label": label,
            "remaining_annotations": remainingCount,
            "guidance": "The user just clicked the annotated target on screen. If you are guiding them step by step, observe the updated screen and call annotate_screen for the next step if needed.",
        ])
        do {
            try await client.sendStandaloneEvent(id: eventID, content: payload)
            sentStandaloneEventIDs.insert(eventID)
            timeline.record(.standaloneEventSent, anonymousID: eventID, status: "annotation_clicked")
            onLog?("minicpm annotation_clicked sent id=\(eventID) remaining=\(remainingCount)")
        } catch {
            onLog?("minicpm annotation_clicked send failed id=\(eventID)")
        }
    }

    public var localTTSAllowed: Bool {
        MiniCPMSpeechPolicy.localTTSAllowed(generateAudio: settings.generateAudio)
    }

    private func captureLoop() async {
        let format = AudioFormat(sampleRate: 16_000, channelCount: 1, encoding: .pcmInt16)
        // 静音模式下无需回声消除，直接关闭 voiceProcessing 以免触发蓝牙/外置声卡通道反复重配。
        var useVoiceProcessing = settings.generateAudio && !muted
        var didFallbackPlainMic = false
        var announcedListening = false
        while running && !Task.isCancelled {
            let config = AudioInputConfiguration(format: format, voiceProcessing: useVoiceProcessing)
            do {
                let stream = try await dependencies.audioInput.start(config)
                if !announcedListening, running, !Task.isCancelled {
                    announcedListening = true
                    await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
                    eventsContinuation.yield(.listening)
                }
                var nextSendAt = ContinuousClock.now
                let maxBufferedSamples = MiniCPMPCM.samplesPerUnit * 2
                for try await chunk in stream {
                    if Task.isCancelled || !running { break }
                    let rawSamples = MiniCPMPCM.samples16k(from: chunk)
                    let samples = micMuted ? Array(repeating: Float(0), count: rawSamples.count) : rawSamples
                    let chunkRMS = micMuted ? 0 : MiniCPMPCM.rms(samples)
                    if !micMuted {
                        observeMicrophoneActivity(chunkRMS: chunkRMS, sampleCount: samples.count)
                    }
                    let effectiveBargeInThreshold = max(bargeInThreshold, (ambientNoiseFloor ?? 0) * 3.0 + 0.015)
                    if playing, chunkRMS >= effectiveBargeInThreshold {
                        bargeInChunks += 1
                        bargeInSamples += samples.count
                        if bargeInChunks >= bargeInMinimumChunks, bargeInSamples >= bargeInMinimumSamples {
                            bargeInChunks = 0
                            bargeInSamples = 0
                            await interruptPlayback()
                            dropInterruptedSpeech = true
                            spokenText = ""
                            timeline.record(.bargeIn, anonymousID: "mic", status: "playback_stopped")
                            eventsContinuation.yield(.interrupted)
                            await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
                        }
                    } else if playing {
                        bargeInChunks = 0
                        bargeInSamples = 0
                    }
                    pendingSamples.append(contentsOf: samples)
                    // Keep live latency bounded: if capture outruns network or screen capture, drop stale audio.
                    if paceUnits, pendingSamples.count > maxBufferedSamples {
                        pendingSamples.removeFirst(pendingSamples.count - MiniCPMPCM.samplesPerUnit)
                    }
                    while pendingSamples.count >= MiniCPMPCM.samplesPerUnit {
                        if paceUnits, unitIndex > 0, ContinuousClock.now < nextSendAt {
                            break
                        }
                        let unit = Array(pendingSamples.prefix(MiniCPMPCM.samplesPerUnit))
                        pendingSamples.removeFirst(MiniCPMPCM.samplesPerUnit)
                        let sendBegan = ContinuousClock.now
                        try await sendUnit(unit)
                        if paceUnits {
                            let planned = nextSendAt + .seconds(1)
                            nextSendAt = max(planned, sendBegan)
                        } else {
                            await Task.yield()
                        }
                    }
                }
                // Protocol: keep sending silence units while the session is open.
                while running && !Task.isCancelled {
                    if paceUnits {
                        try await Task.sleep(for: .seconds(1))
                    } else if pendingSamples.isEmpty && unitIndex > 0 {
                        break
                    }
                    if pendingSamples.count < MiniCPMPCM.samplesPerUnit {
                        pendingSamples.append(contentsOf: MiniCPMPCM.silenceUnit())
                        pendingSamples = Array(pendingSamples.prefix(MiniCPMPCM.samplesPerUnit))
                    }
                    let unit = Array(pendingSamples.prefix(MiniCPMPCM.samplesPerUnit))
                    pendingSamples.removeFirst(min(pendingSamples.count, MiniCPMPCM.samplesPerUnit))
                    try await sendUnit(unit)
                }
                break
            } catch {
                if !running || Task.isCancelled { break }
                // 若开启 voiceProcessing 时因设备通道切换失败，自动降级为普通麦克风继续采集，不中断实时会话。
                if useVoiceProcessing && !didFallbackPlainMic {
                    didFallbackPlainMic = true
                    useVoiceProcessing = false
                    onLog?("minicpm mic fallback voiceProcessing=false")
                    await dependencies.audioInput.stop()
                    continue
                }
                await fail("microphone failed")
                break
            }
        }
    }

    private func sendUnit(_ samples: [Float]) async throws {
        guard let client else { return }
        var frame: Data?
        if settings.mode == .omni && !screenCaptureSuppressed {
            // 若处于截图失败/过期状态，不再积压旧音频，防止恢复抓帧后把断帧期间的旧语音事后重放。
            if visualStale {
                pendingSamples.removeAll(keepingCapacity: true)
            }
            guard let freshFrame = try await nextJPEG() else {
                pendingSamples.removeAll(keepingCapacity: true)
                return
            }
            // 二次复核：若在抓帧挂起期间收到“不要读屏”，立刻丢弃刚抓到的帧绝不发送（T04）。
            if !screenCaptureSuppressed {
                frame = freshFrame
            }
        }
        let padded: [Float]
        if samples.count == MiniCPMPCM.samplesPerUnit {
            padded = samples
        } else {
            padded = samples + Array(repeating: 0, count: MiniCPMPCM.samplesPerUnit - samples.count)
        }
        let unitInputID = MiniCPMRealtimeProtocol.unitID(unitIndex)
        try await client.append(
            inputID: unitInputID,
            audio: padded,
            jpegFrame: frame,
            allowMissingFrame: screenCaptureSuppressed
        )
        if unitIndex == 0 {
            onLog?("minicpm unit0 sent mode=\(settings.mode.rawValue) hasFrame=\(frame != nil) frameBytes=\(frame?.count ?? 0)")
        }
        timeline.record(.unitSent, anonymousID: unitInputID, status: settings.mode.rawValue)
        unitIndex += 1
    }

    private func nextJPEG() async throws -> Data? {
        guard !screenCaptureSuppressed else { return nil }
        guard let screen = dependencies.screen else {
            throw CPMDiveError.invalidInput("Omni mode needs a screen source")
        }
        let hasFrontIdentityProvider = (dependencies.frontAppID != nil)
        let currentAppID = await dependencies.frontAppID?()
        guard !screenCaptureSuppressed else { return nil }
        let sequenceBeforeCapture = lastJPEGSequence
        let captureGeneration = screenCaptureGeneration
        let configuration = CaptureConfiguration(
            display: nil,
            maxDimension: 1_024,
            format: .jpeg(quality: 0.78),
            idleFPS: 1,
            activeFPS: 1,
            changeThreshold: 0,
            excludeOwnWindows: true,
            showsCursor: true
        )
        // D3.2 音视解耦：启动至多 1 个后台异步抓帧任务（限制积压=1），绝不让慢截图无限阻塞音频流。
        if frameRefreshTask == nil {
            let capturedScreen = screen
            let frontID = currentAppID
            frameRefreshTask = Task { [weak self] in
                let result: Result<ScreenFrame, Error>
                do {
                    result = .success(try await capturedScreen.capture(configuration))
                } catch {
                    result = .failure(error)
                }
                await self?.finishBackgroundFrameCapture(
                    result: result,
                    appID: frontID,
                    captureGeneration: captureGeneration
                )
            }
        }

        // 在短预算内等待本次后台抓帧完成；若超时（慢截图），立刻脱钩返回合规缓存帧或进入 visualStale。
        if frameRefreshTask != nil {
            await waitForFrameRefresh(budget: dependencies.frameCaptureBudget)
        }

        guard running, !Task.isCancelled, !screenCaptureSuppressed, captureGeneration == screenCaptureGeneration else {
            return nil
        }
        let checkNow = ContinuousClock.now
        if let cached = lastJPEG {
            // 本次刚刚新拍到的实时屏幕画面直接放行（避免显示桌面或无焦点窗口时误把新帧当成旧缓存丢弃）；
            // 仅当本次抓帧超时/失败需要复用旧缓存帧时，才严格校验新鲜度与前台窗口身份（fail-closed）。
            if cached.seq > sequenceBeforeCapture {
                visualStale = false
                lastVisualDegradedNotified = false
                return cached.data
            }
            let fresh = (checkNow - cached.capturedAt) <= dependencies.frameMaxAge
            let sameApp: Bool
            if hasFrontIdentityProvider {
                sameApp = (currentAppID != nil && cached.appID != nil && currentAppID == cached.appID)
            } else {
                sameApp = true
            }
            if fresh, sameApp {
                visualStale = false
                lastVisualDegradedNotified = false
                return cached.data
            }
            lastJPEG = nil
            onLog?("minicpm screen cache invalidated fresh=\(fresh) sameApp=\(sameApp)")
        }
        visualStale = true
        if !lastVisualDegradedNotified {
            lastVisualDegradedNotified = true
            eventsContinuation.yield(.visualDegraded(reason: "frame_unavailable_or_switched"))
        }
        return nil
    }

    private func finishBackgroundFrameCapture(
        result: Result<ScreenFrame, Error>,
        appID: String?,
        captureGeneration: UInt64
    ) {
        if captureGeneration == screenCaptureGeneration {
            frameRefreshTask = nil
        }
        if running,
           !screenCaptureSuppressed,
           captureGeneration == screenCaptureGeneration,
           case let .success(captured) = result,
           captured.image.mimeType == "image/jpeg", !captured.image.data.isEmpty {
            lastJPEGSequence &+= 1
            lastJPEG = (data: captured.image.data, capturedAt: .now, appID: appID, seq: lastJPEGSequence)
            visualStale = false
            lastVisualDegradedNotified = false
        }
        let waiters = frameRefreshWaiters.values
        frameRefreshWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    private func cancelFrameRefreshWaiter(id: UUID) {
        if let waiter = frameRefreshWaiters.removeValue(forKey: id) {
            waiter.resume()
        }
    }

    private func waitForFrameRefresh(budget: Duration) async {
        guard frameRefreshTask != nil else { return }
        let safeBudget = budget > .zero ? budget : .milliseconds(50)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.awaitNextFrameCompletion()
            }
            group.addTask {
                try? await Task.sleep(for: safeBudget)
            }
            await group.next()
            group.cancelAll()
        }
    }

    private func awaitNextFrameCompletion() async {
        guard frameRefreshTask != nil else { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if frameRefreshTask == nil || Task.isCancelled {
                    continuation.resume()
                } else {
                    frameRefreshWaiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelFrameRefreshWaiter(id: waiterID)
            }
        }
    }

    private func handle(_ event: MiniCPMRealtimeEvent) async {
        switch event {
        case .queueDone, .created, .unknown,
             .thinkDelta, .thinkEnd, .nonSpokenEnd:
            break
        case .unitStarted(let unitIndex, let inputID):
            lastStartedUnitIndex = unitIndex
            timeline.record(.unitStarted, anonymousID: inputID ?? MiniCPMRealtimeProtocol.unitID(unitIndex))
        case .unitCommitted(let unitIndex):
            lastCommittedUnitIndex = unitIndex
            timeline.record(.unitCommitted, anonymousID: MiniCPMRealtimeProtocol.unitID(unitIndex))
        case .toolCallBegin(let id):
            // D0/D1 约束：begin 仅用于计时记录，绝不提前执行工具。
            timeline.record(.toolCallBegin, anonymousID: id)
        case .toolCallDelta(let id, _):
            // D0/D1 约束：delta 仅用于计时记录，绝不记录原始参数正文，绝不提前执行工具。
            timeline.record(.toolCallDelta, anonymousID: id)
        case .toolResultAck(let id, let consumed, _):
            let matched = !id.isEmpty && sentToolResultIDs.contains(id)
            if matched {
                if consumed {
                    consumedToolResultIDs.insert(id)
                } else {
                    rejectedToolResultIDs.insert(id)
                }
            } else if !id.isEmpty {
                unmatchedAckCount += 1
            }
            let statusTag = !matched ? "unmatched" : (consumed ? "consumed" : "rejected")
            timeline.record(.toolResultAck, anonymousID: id, status: statusTag)
        case .standaloneEventAck(let id, let consumed, _):
            let matched = !id.isEmpty && (sentStandaloneEventIDs.contains(id) || feedbackCoordinator.deliveryState(for: id) != nil)
            if matched {
                if consumed {
                    consumedStandaloneEventIDs.insert(id)
                } else {
                    rejectedStandaloneEventIDs.insert(id)
                }
                _ = feedbackCoordinator.markServerConsumed(eventID: id, consumed: consumed)
            } else if !id.isEmpty {
                // 仅当收到与当前会话无关联的孤立回执时记为 unmatched，绝不误标为当前事件已消费。
                unmatchedAckCount += 1
            }
            let statusTag = !matched ? "unmatched" : (consumed ? "consumed" : "rejected")
            timeline.record(.standaloneEventAck, anonymousID: id, status: statusTag)
        case .thinkBegin:
            // 单纯服务端思考事件不代表用户发言，不刷新空闲自动挂断计时器；
            // 但若上一轮音频仍在排空未播完，立即清轨避免新旧回复叠音混乱。
            if playing {
                await clearStalePlaybackBeforeNewTurn()
            }
            dropInterruptedSpeech = false
            spokenText = ""
        case .spokenDelta(let text, let audio, let sampleRate):
            if dropInterruptedSpeech {
                if let audio, !audio.isEmpty {
                    droppedInterruptedAudioChunks += 1
                }
                break
            }
            if !text.isEmpty {
                if spokenText.isEmpty {
                    onLog?("minicpm reply turn started hasAudio=\(audio != nil && !(audio?.isEmpty ?? true))")
                    spokenFeedbackCount += 1
                    if firstBargeInStopRelativeMs != nil, postBargeInReplyRelativeMs == nil {
                        postBargeInReplyRelativeMs = relativeMsNow()
                    }
                    feedbackCoordinator.markNextEventSpoken()
                }
                spokenText += text
                // Progress speech may overlap desktop work. Keep playing audio without
                // replacing the live action overlay with a response card.
                if activeToolTask == nil {
                    await dependencies.overlay?.showAnswer(spokenText, isComplete: false)
                }
            }
            if settings.generateAudio, !muted, let audio, !audio.isEmpty {
                await play(audio: audio, sampleRate: sampleRate)
            }
        case .spokenEnd(let reason, let fullText):
            let hasActiveTools = activeToolTask != nil
            if dropInterruptedSpeech {
                dropInterruptedSpeech = false
                spokenText = ""
                finishPlaybackStream()
                if reason == "listen", !hasActiveTools {
                    await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
                }
                break
            }
            if let fullText, !fullText.isEmpty { spokenText = fullText }
            finishPlaybackStream()
            let finalAnswer = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !hasActiveTools, !finalAnswer.isEmpty {
                await dependencies.overlay?.showAnswer(finalAnswer, isComplete: true)
            } else if reason == "listen", !hasActiveTools {
                await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
            }
            if reason == "listen" || hasActiveTools {
                spokenText = ""
            }
        case .toolCallDone(let call):
            timeline.record(
                .toolCallDone,
                anonymousID: call.id,
                status: call.errorMessage == nil ? call.name : "error"
            )
            startTool(call)
        case .error(let code, let message):
            onLog?("minicpm server error code=\(code) chars=\(message.count)")
            await fail(code.isEmpty ? "session error" : "server error:\(code)")
        case .closed(let reason):
            onLog?("minicpm server closed reason=\(reason)")
            eventsContinuation.yield(.serverClosed(reason: reason))
            await stop()
        }
    }

    private func handleStreamEOF() async {
        guard running else { return }
        onLog?("minicpm stream ended unexpectedly")
        eventsContinuation.yield(.serverClosed(reason: "eof"))
        await stop()
    }

    /// Runs desktop tools off the WebSocket event loop while distinguishing model retries,
    /// trusted user amendments/stops, and unverified/untrusted goal changes.
    private func startTool(_ call: MiniCPMToolCall) {
        guard !call.id.isEmpty, !handledTools.contains(call.id) else { return }
        handledTools.insert(call.id)
        toolCallSequence += 1

        // 0. 复审硬约束：任何带解析/服务端错误的工具调用（无论读取、输入、菜单、准备、控制还是桌面请求）
        // 一律零执行、零内容回传，仅返回脱敏错误并记录脱敏诊断。
        if let error = call.errorMessage, !error.isEmpty {
            let callID = call.id
            let relMs = timeline.snapshot.last?.relativeMs ?? 0
            let diag = call.errorDiagnostic ?? MiniCPMToolCallErrorDiagnostic(
                errorCategory: "unspecified",
                rawErrorType: "unknown",
                argumentsType: "unknown",
                missingRequiredFields: []
            )
            toolErrorRecords.append(MiniCPMToolErrorDiagnosticRecord(
                callSeq: toolCallSequence,
                callID: callID,
                toolName: call.name.isEmpty ? "<empty>" : call.name,
                relativeMs: relMs,
                diagnostic: diag
            ))
            onLog?("minicpm tool_error seq=\(toolCallSequence) id=\(callID) tool=\(call.name) cat=\(diag.errorCategory) rawType=\(diag.rawErrorType) argType=\(diag.argumentsType) missing=\(diag.missingRequiredFields.joined(separator: ","))")
            toolTasks[callID] = Task { [weak self] in
                await self?.replyToolCallParseError(id: callID)
            }
            return
        }

        // D2 优先通道：`get_task_status` 与 `control_task` 置于普通桌面工具队列之前立即处理，绝不因 `activeToolTask != nil` 挡回忙碌。
        if MiniCPMDesktopTools.isPriorityControlOrStatusTool(call.name) {
            guard settings.duplexFlags.taskControlEnabled else {
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyFeatureDisabled(
                        id: callID,
                        reason: "task_control_disabled",
                        message: "Task control channel is disabled; rely on local stop/resume controls."
                    )
                }
                return
            }
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.handlePriorityControlOrStatusTool(call)
            }
            return
        }

        let isMutating = MiniCPMDesktopTools.isMutatingOrInputCall(call)
        let callRequestText = MiniCPMDesktopTools.requestText(from: call.argumentsJSON) ?? ""
        let callAuthVerdict = MiniCPMDesktopTools.evaluateRequestAuthorization(callRequestText, hasActiveTask: activeToolTask != nil)
        let directive = RealtimeDirectiveClassifier.classify(callRequestText, hasActiveTask: activeToolTask != nil)

        // 0.5 复审统一工具准入策略（排队前拦截，覆盖通用桌面请求/别名、选区与页面读取、插入、菜单、准备与恢复）：
        // (a) 当用户处于否定纯问答或犹豫未决态，或工具请求自身为否定纯问答/犹豫时，禁止任何读取选区与桌面动作；
        // (b) 当正在执行任务且用户仅询问进度（“现在到哪了”），拦截 read_selected_text 避免误读前台选区。
        if callAuthVerdict == .forbidScreenCapture {
            // 语音入口通过工具参数传达“不要读屏”时，同步置位持续停帧标志并递增代次，与 ⌘D 保持同一权限边界。
            suppressScreenCaptureImmediately(reason: "tool_forbid_screen")
        }
        // 模型转述工具参数只能收紧权限边界（交集），绝不允许靠缩短参数放宽已有只读限制。
        if !callRequestText.isEmpty {
            let parsedCall = AutonomousIntentParser.parse(
                callRequestText,
                provenance: .modelSynthesizedToolArgument,
                hasActiveTask: activeToolTask != nil
            )
            if !parsedCall.permissions.allowMutation {
                latestTrustedPermissions = latestTrustedPermissions.intersected(with: parsedCall.permissions)
            }
            if parsedCall.constraints.contains("forbid_screen_capture") {
                suppressScreenCaptureImmediately(reason: "tool_parsed_forbid_screen")
            }
        }
        if screenCaptureSuppressed
            || latestTrustedAuthorizationVerdict == .forbidScreenCapture
            || callAuthVerdict == .forbidScreenCapture
            || latestTrustedAuthorizationVerdict == .refuseNegatedQuestionOnly
            || latestTrustedAuthorizationVerdict == .refuseHesitantUncommitted
            || callAuthVerdict == .refuseNegatedQuestionOnly
            || callAuthVerdict == .refuseHesitantUncommitted {
            let callID = call.id
            let reason = screenCaptureSuppressed
                ? MiniCPMDesktopTools.RequestAuthorizationVerdict.forbidScreenCapture.rawValue
                : (latestTrustedAuthorizationVerdict != .allowAction ? latestTrustedAuthorizationVerdict : callAuthVerdict).rawValue
            toolTasks[callID] = Task { [weak self] in
                await self?.replyNoActionNeeded(id: callID, reason: reason)
            }
            return
        }
        // T03：当可信原话为只读调查（如“先别改预算，帮我比较一下”）时，严禁直接写入光标或触发修改类原子工具。
        if !latestTrustedPermissions.allowMutation,
           (call.name == MiniCPMDesktopTools.insertTextAtCursor || call.name == MiniCPMDesktopTools.pressFrontAppMenu) {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyNoActionNeeded(
                    id: callID,
                    reason: "read_only_constraint_active",
                    message: "User restricted this task to read-only comparison/analysis; mutating tool is blocked."
                )
            }
            return
        }
        if call.name == MiniCPMDesktopTools.readSelectedText,
           activeToolTask != nil,
           latestTrustedAuthorizationVerdict == .progressQueryOnly {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyNoActionNeeded(
                    id: callID,
                    reason: "use_get_task_status_for_progress",
                    message: "Active task is running; call get_task_status instead of reading foreground selection."
                )
            }
            return
        }

        // 1. “先停一下”或人工接管优先级高于一切（含疑似插话暂缓与控制通道检测）：立即撤销派发资格并返回 user_interrupted。
        if isMutating && directive == .pauseOrStop {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.recordUserTakeover(exceptCallID: callID)
                await self?.replyUserInterrupted(id: callID)
            }
            return
        }
        if isMutating, pausedByUserTakeover {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyUserInterrupted(id: callID)
            }
            return
        }

        // 2. D2/D4 控制通道异常守护：异常时禁止继续派发新的桌面操作，仅保留本地停止与只读查询。
        if isMutating && !controlChannelHealthy {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyControlChannelUnhealthy(id: callID)
            }
            return
        }

        // 3. D2.3 疑似用户插话期间暂缓即将发出的新写入（已授权只读查询可继续）。
        if isMutating && suspectedBargeInDefersWrites {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyDeferredForSuspectedBargeIn(id: callID)
            }
            return
        }

        // 4. 拒绝已取消任务的迟到续跑调用（D2.1）。
        if let requestedTaskID = MiniCPMDesktopTools.taskID(from: call.argumentsJSON),
           cancelledTaskIDs.contains(requestedTaskID) {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyCancelledTaskRejected(id: callID, taskID: requestedTaskID)
            }
            return
        }

        // 5. D1.1 / D1.2 / D1.3：白名单提前准备工具独立校验与开关回退。
        if call.name == MiniCPMDesktopTools.prepareDesktop {
            guard settings.duplexFlags.earlyPrepareEnabled else {
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyFeatureDisabled(
                        id: callID,
                        reason: "early_prepare_disabled",
                        message: "Early prepare is disabled; wait for the complete request and use perform_desktop_request."
                    )
                }
                return
            }
            if let error = call.errorMessage, !error.isEmpty {
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyRejectedPrepare(id: callID, reason: "parse_error")
                }
                return
            }
            guard MiniCPMDesktopTools.parsePrepareDesktop(from: call.argumentsJSON) != nil else {
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyRejectedPrepare(id: callID, reason: "invalid_prepare_request")
                }
                return
            }
            if awaitingUserClarification {
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyClarificationNeeded(id: callID)
                }
                return
            }
            if activeToolTask != nil {
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyToolInProgress(id: callID)
                }
                return
            }
        }

        // 6. 语音来源不明或指令关系不明时，暂停冲突写入并请用户明确目标。
        if isMutating && (awaitingUserClarification || directive == .ambiguous) {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyClarificationNeeded(id: callID)
            }
            return
        }

        let dedupeKey = MiniCPMDesktopTools.deduplicationKey(for: call)
        let hasNewTrustedUserTurn = (activeToolUserTurnID != nil && currentUserTurnID != activeToolUserTurnID)

        if activeToolTask != nil {
            let sameRequest = (dedupeKey != nil && dedupeKey == activeToolRequest)
            let bothDesktop = MiniCPMDesktopTools.isDesktopTool(call.name)
                && (activeToolRequest?.hasPrefix("\(MiniCPMDesktopTools.performDesktopRequest)\u{0}") == true)
            if sameRequest {
                // 同一工具调用重发：只返回进度，绝不重复写入。
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyToolInProgress(id: callID)
                }
                return
            }
            if bothDesktop {
                // 仅当存在可信新用户轮次（且明确为改口/换任务）时才允许递增版本并替换旧任务；
                // 否则（模型自行重发或网页文本诱导改目标）绝不改写目标。
                let effectiveDirective = pendingTrustedDirective ?? directive
                if (hasNewTrustedUserTurn && (effectiveDirective == .amendment || effectiveDirective == .resumeAndAmend || effectiveDirective == .switchNewTask))
                    || continuousStoppedBySpeechOnset {
                    if effectiveDirective == .resumeAndAmend {
                        pausedByUserTakeover = false
                    }
                    continuousStoppedBySpeechOnset = false
                    activeGoalRevision += 1
                    actionGeneration &+= 1
                    let stale = toolTasks
                    toolTasks.removeAll()
                    activeToolTask = nil
                    activeToolID = nil
                    activeToolRequest = nil
                    activeToolUserTurnID = nil
                    for task in stale.values { task.cancel() }
                    pendingTrustedDirective = nil
                    onLog?("minicpm superseding active task for trusted \(effectiveDirective.rawValue) revision=\(activeGoalRevision)")
                    let cancelHook = dependencies.onCancelActiveWork
                    let callID = call.id
                    let capturedGeneration = actionGeneration
                    let capturedRevision = activeGoalRevision
                    let capturedTurn = currentUserTurnID
                    let task = Task { [weak self] in
                        await cancelHook?()
                        await self?.handleTool(
                            call,
                            requestKey: dedupeKey,
                            expectedGeneration: capturedGeneration,
                            expectedRevision: capturedRevision
                        )
                    }
                    activeToolTask = task
                    activeToolID = callID
                    activeToolRequest = dedupeKey
                    activeToolUserTurnID = capturedTurn
                    toolTasks[callID] = task
                    return
                }
                if !hasNewTrustedUserTurn && isMutating {
                    // 同一轮无新可信用户输入却发起不同写入目标（例如受网页文字诱导或模型臆造改口）：返回进度或要求澄清，禁止改写目标。
                    let callID = call.id
                    let needsClarify = (directive == .amendment || directive == .switchNewTask)
                    toolTasks[callID] = Task { [weak self] in
                        if needsClarify {
                            await self?.replyClarificationNeeded(id: callID)
                        } else {
                            await self?.replyToolInProgress(id: callID)
                        }
                    }
                    return
                }
                let callID = call.id
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyToolInProgress(id: callID)
                }
                return
            }
        }
        // 拦截同一语音轮次内刚刚完成的相同桌面/写入工具串行复读（如重复写两篇备忘录或连点多次）。
        if isMutating, let dedupeKey,
           let completedAt = completedToolRequestsInVoiceTurn[dedupeKey] {
            if (ContinuousClock.now - completedAt) <= Self.completedToolDedupeWindow {
                let callID = call.id
                let toolName = call.name
                onLog?("minicpm deduplicated completed tool name=\(toolName)")
                toolTasks[callID] = Task { [weak self] in
                    await self?.replyAlreadyCompleted(id: callID)
                }
                return
            }
            completedToolRequestsInVoiceTurn.removeValue(forKey: dedupeKey)
        }
        pendingTrustedDirective = nil
        let previous = activeToolTask
        let callID = call.id
        let capturedGeneration = actionGeneration
        let capturedRevision = activeGoalRevision
        let capturedTurn = currentUserTurnID
        let task = Task { [weak self] in
            if let previous { await previous.value }
            await self?.handleTool(
                call,
                requestKey: dedupeKey,
                expectedGeneration: capturedGeneration,
                expectedRevision: capturedRevision
            )
        }
        activeToolTask = task
        activeToolID = callID
        activeToolRequest = dedupeKey
        activeToolUserTurnID = capturedTurn
        toolTasks[callID] = task
    }

    private func replyToolInProgress(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let revision = activeGoalRevision
        let taskKey = activeToolID ?? "active"
        let verdict = statusPollLimiter.recordStatusQuery(
            taskID: taskKey,
            revision: revision,
            stepCount: completedToolRequestsInVoiceTurn.count
        )
        switch verdict {
        case .allowQuery:
            try? await sendRecordedToolResult(
                id: id,
                content: #"{"status":"in_progress","state_kind":"in_progress","do_not_retry_blindly":true,"revision":\#(revision),"message":"previous request is still running; wait for standalone progress events instead of retrying blindly"}"#,
                timelineStatus: "in_progress"
            )
        case let .throttleWaitForChange(backoffMs):
            try? await sendRecordedToolResult(
                id: id,
                content: #"{"status":"in_progress","state_kind":"in_progress","do_not_retry_blindly":true,"revision":\#(revision),"throttled":true,"retry_after_ms":\#(backoffMs),"message":"no new progress yet; do not poll or retry blindly, wait for local progress events"}"#,
                timelineStatus: "in_progress_throttled"
            )
        }
    }

    private func replyClarificationNeeded(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let revision = activeGoalRevision
        try? await sendRecordedToolResult(
            id: id,
            content: #"{"status":"clarification_needed","revision":\#(revision),"message":"Conflicting write paused because the speaker source or relation to the current task is unclear. Ask the user to confirm the target before acting."}"#,
            timelineStatus: "clarification_needed"
        )
    }

    private func replyAlreadyCompleted(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await sendRecordedToolResult(
            id: id,
            content: #"{"status":"already_completed","message":"This exact request was just completed. Do NOT call it again; briefly tell the user it is done and wait for their next voice command."}"#,
            timelineStatus: "already_completed"
        )
    }

    private func replyUserInterrupted(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await sendRecordedToolResult(
            id: id,
            content: #"{"status":"cancelled","user_interrupted":"true","paused_by_takeover":"true","message":"User took over mouse/keyboard and desktop control is paused. Stop current actions and tell the user desktop control is paused; when the user later says continue/resume or gives a new explicit desktop command, call control_task(action=\"resume\") first before calling perform_desktop_request."}"#,
            timelineStatus: "user_interrupted"
        )
    }

    private func replyVisualStale(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await sendRecordedToolResult(
            id: id,
            content: #"{"status":"blocked","visual_stale":"true","message":"Screen capture failed or frontmost window changed; cached frame expired. Wait for a fresh frame before acting."}"#,
            timelineStatus: "visual_stale"
        )
    }

    private func replyFeatureDisabled(id: String, reason: String, message: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "disabled",
            "reason": reason,
            "message": message,
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "disabled")
    }

    /// D2 优先通道：处理 `get_task_status`（只读快照）与 `control_task`（6 种插话控制），绝不阻塞于普通桌面任务队列。
    private func handlePriorityControlOrStatusTool(_ call: MiniCPMToolCall) async {
        defer { toolTasks.removeValue(forKey: call.id) }
        guard running, !Task.isCancelled else { return }

        if call.name == MiniCPMDesktopTools.getTaskStatus {
            timeline.record(.controlDispatched, anonymousID: call.id, status: "get_task_status")
            let raw = await dependencies.tools.execute(call)
            let enriched: String
            if raw.contains("\"status\"") {
                enriched = raw
            } else {
                enriched = MiniCPMDesktopTools.encodeJSON([
                    "status": activeToolTask != nil ? "in_progress" : (pausedByUserTakeover ? "paused" : "idle"),
                    "revision": activeGoalRevision,
                    "paused_by_takeover": pausedByUserTakeover,
                    "constraints": activeTaskConstraints,
                ])
            }
            try? await sendRecordedToolResult(id: call.id, content: enriched, timelineStatus: "get_task_status")
            return
        }

        guard let request = MiniCPMDesktopTools.parseControlTask(from: call.argumentsJSON) else {
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "rejected",
                "reason": "invalid_control_task",
                "message": "control_task requires a valid action",
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "rejected")
            return
        }

        if let expectedRev = request.expectedRevision, expectedRev != activeGoalRevision {
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "stale_revision",
                "expected_revision": expectedRev,
                "active_revision": activeGoalRevision,
                "message": "Target goal revision changed; refresh status before acting.",
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "stale_revision")
            return
        }

        timeline.record(.controlDispatched, anonymousID: call.id, status: request.action.rawValue)

        switch request.action {
        case .muteSpeech:
            // “别说了，继续做”：仅停止播报并抑制普通进度播报，保留任务继续执行。
            suppressRoutineProgressSpeech = true
            await interruptPlayback()
            dropInterruptedSpeech = true
            timeline.record(.playbackStopped, anonymousID: call.id, status: "mute_speech")
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "done",
                "action": "mute_speech",
                "task_preserved": activeToolTask != nil,
                "revision": activeGoalRevision,
                "confirmation_cards_visible": true,
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "mute_speech")

        case .amend:
            // “不对，换成 X8”：先冻结冲突动作，再递增版本与代次，作废旧保存/确认。
            activeGoalRevision += 1
            actionGeneration &+= 1
            suspectedBargeInDefersWrites = false
            if let tid = request.taskID, !tid.isEmpty {
                feedbackCoordinator.invalidatePriorRevisions(taskID: tid, activeRevision: activeGoalRevision)
            }
            let stale = toolTasks.filter { $0.key != call.id }
            for (id, task) in stale {
                task.cancel()
                toolTasks.removeValue(forKey: id)
            }
            activeToolTask = nil
            activeToolID = nil
            activeToolRequest = nil
            activeToolUserTurnID = nil
            await dependencies.onCancelActiveWork?()
            _ = await dependencies.tools.execute(call)
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "done",
                "action": "amend",
                "revision": activeGoalRevision,
                "previous_confirmations_invalidated": true,
                "reuse_verified_context": true,
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "amend")

        case .appendConstraint:
            // “再加上版本号”：追加约束、重新核对完成条件，不清空已完成复制防重表。
            if let detail = request.detail, !detail.isEmpty, !activeTaskConstraints.contains(detail) {
                activeTaskConstraints.append(detail)
            }
            activeGoalRevision += 1
            suspectedBargeInDefersWrites = false
            _ = await dependencies.tools.execute(call)
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "done",
                "action": "append_constraint",
                "revision": activeGoalRevision,
                "constraints": activeTaskConstraints,
                "recheck_completion_required": true,
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "append_constraint")

        case .pause:
            let hadActiveDesktopTask = (activeToolTask != nil)
            let hasExplicitTaskID = !(request.taskID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if !hadActiveDesktopTask && !hasExplicitTaskID {
                // CPM DIVE 自己此刻无在途桌面操作：用户多半是想暂停屏幕中第三方应用正在运行的任务（如 ChatGPT/Codex 停止生成、视频/下载暂停）。
                // 绝不把 CPM DIVE 自己锁进接管暂停，直接引导模型改调 perform_desktop_request 去点屏幕里的停止/暂停按钮。
                let payload = MiniCPMDesktopTools.encodeJSON([
                    "status": "no_active_cpmdive_task",
                    "action": "pause",
                    "active_cpmdive_task": false,
                    "revision": activeGoalRevision,
                    "hint": "CPM DIVE has no running background task right now. If the user wants to pause or stop a task running inside an on-screen app (such as ChatGPT/Codex generating a reply, a video, or a terminal job), call perform_desktop_request to click that app's Stop/Pause button on screen.",
                ])
                try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "pause")
                return
            }
            await recordUserTakeover(exceptCallID: call.id)
            _ = await dependencies.tools.execute(call)
            var pausePayload: [String: Any] = [
                "status": "paused",
                "action": "pause",
                "active_cpmdive_task": hadActiveDesktopTask,
                "revision": activeGoalRevision,
                "checkpoint_preserved": true,
            ]
            if !hadActiveDesktopTask {
                pausePayload["hint"] = "CPM DIVE had no actively running step; if you meant to pause/stop a task running inside an on-screen app (like ChatGPT/Codex generating a reply), call control_task(action=\"resume\") and then perform_desktop_request to click that app's Stop/Pause button."
            }
            let payload = MiniCPMDesktopTools.encodeJSON(pausePayload)
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "pause")

        case .resume:
            resumeDesktopControl()
            _ = await dependencies.tools.execute(call)
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "resumed",
                "action": "resume",
                "revision": activeGoalRevision,
                "reverify_screen_required": true,
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "resume")

        case .cancel:
            if let tid = request.taskID, !tid.isEmpty {
                cancelledTaskIDs.insert(tid)
            }
            activeGoalRevision += 1
            actionGeneration &+= 1
            suspectedBargeInDefersWrites = false
            let stale = toolTasks.filter { $0.key != call.id }
            for (id, task) in stale {
                task.cancel()
                toolTasks.removeValue(forKey: id)
            }
            activeToolTask = nil
            activeToolID = nil
            activeToolRequest = nil
            activeToolUserTurnID = nil
            await dependencies.onCancelActiveWork?()
            let backendReply = await dependencies.tools.execute(call)
            let payload = MiniCPMDesktopTools.encodeJSON([
                "status": "cancelled",
                "action": "cancel",
                "revision": activeGoalRevision,
                "late_results_rejected": true,
                "backend_summary": backendReply.contains("dispatched_side_effects") ? "recorded" : "none",
            ])
            try? await sendRecordedToolResult(id: call.id, content: payload, timelineStatus: "cancel")
        }
    }

    private func replyControlChannelUnhealthy(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "blocked",
            "reason": "control_channel_unhealthy",
            "message": "Control channel is unhealthy; further desktop actions are blocked while local stop remains active.",
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "blocked")
    }

    private func replyDeferredForSuspectedBargeIn(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "deferred",
            "reason": "suspected_barge_in",
            "revision": activeGoalRevision,
            "message": "New mutating write deferred while the user appears to be speaking; read-only queries may continue.",
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "deferred")
    }

    private func sendRecordedToolResult(id: String, content: String, timelineStatus: String) async throws {
        // 先登记本地已发 ID，避免服务端极速回执早于发送 await 返回时误判为 unmatched。
        sentToolResultIDs.insert(id)
        try await client?.sendToolResult(id: id, content: content)
        timeline.record(.toolResultSent, anonymousID: id, status: timelineStatus)
    }

    private func replyToolCallParseError(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "error",
            "reason": "tool_call_parse_error",
            "message": "Tool call carried an error; nothing was read or executed.",
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "parse_error")
    }

    private func replyNoActionNeeded(
        id: String,
        reason: String,
        message: String = "User negated desktop actions or only asked a question; answer directly without reading foreground selection or touching the desktop."
    ) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "no_action_needed",
            "reason": reason,
            "message": message,
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "no_action_needed")
    }

    private func replyCancelledTaskRejected(id: String, taskID: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "rejected",
            "task_id": taskID,
            "reason": "task_already_cancelled",
            "message": "Cancelled task cannot be revived by a late call.",
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "rejected")
    }

    private func replyRejectedPrepare(id: String, reason: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        let payload = MiniCPMDesktopTools.encodeJSON([
            "status": "rejected",
            "reason": reason,
            "message": "prepare_desktop rejected by local whitelist guard; wait for complete request.",
        ])
        try? await sendRecordedToolResult(id: id, content: payload, timelineStatus: "rejected")
    }

    private func handleTool(_ call: MiniCPMToolCall, requestKey: String?, expectedGeneration: UInt64, expectedRevision: Int) async {
        defer {
            toolTasks.removeValue(forKey: call.id)
            if activeToolID == call.id {
                activeToolID = nil
                activeToolRequest = nil
                activeToolTask = nil
                activeToolUserTurnID = nil
            }
        }
        guard running, !Task.isCancelled else { return }
        let isMutating = MiniCPMDesktopTools.isMutatingOrInputCall(call)
        // 执行前再次核对任务代次、目标版本与接管状态：
        // 1) 无论读写工具，只要发生改口/接管导致代次或版本过期，一律不得执行旧队列动作；
        // 2) 变更类动作额外复核当前是否处于人工接管暂停态。
        if expectedGeneration != actionGeneration || expectedRevision != activeGoalRevision {
            await replyUserInterrupted(id: call.id)
            return
        }
        if isMutating, pausedByUserTakeover {
            await replyUserInterrupted(id: call.id)
            return
        }
        if isMutating, awaitingUserClarification {
            await replyClarificationNeeded(id: call.id)
            return
        }
        // 全模态模式下若截图连续失败导致画面过期或同应用切窗，暂停依赖视觉的动作直到获取新画面。
        if isMutating, settings.mode == .omni, visualStale {
            await replyVisualStale(id: call.id)
            return
        }
        await dependencies.overlay?.show(state: .acting, detail: toolBadge(for: call))
        // 关键修补（第三轮 P1·02 + PR04 + 复审）：await 浮层返回后、真正派发执行器前再次复检运行状态、取消标志、任务代次、目标版本、接管与画面状态！
        guard running, !Task.isCancelled else { return }
        if expectedGeneration != actionGeneration || expectedRevision != activeGoalRevision {
            await replyUserInterrupted(id: call.id)
            return
        }
        if isMutating, pausedByUserTakeover {
            await replyUserInterrupted(id: call.id)
            return
        }
        if isMutating, awaitingUserClarification {
            await replyClarificationNeeded(id: call.id)
            return
        }
        if isMutating, settings.mode == .omni, visualStale {
            await replyVisualStale(id: call.id)
            return
        }
        if call.name == MiniCPMDesktopTools.prepareDesktop || MiniCPMDesktopTools.isDesktopTool(call.name) {
            timeline.record(.firstVisibleAction, anonymousID: call.id, status: call.name)
        }
        let result = await dependencies.tools.execute(call)
        guard running, !Task.isCancelled else { return }
        // 复审防迟到回传：改口或接管暂停后，无论读写工具，旧代次/旧版本的迟到结果一律丢弃，绝不回传给模型。
        if expectedGeneration != actionGeneration || expectedRevision != activeGoalRevision {
            onLog?("minicpm dropped stale tool result call=\(call.id) expectedRev=\(expectedRevision) activeRev=\(activeGoalRevision)")
            return
        }
        if result.contains("\"user_interrupted\"") {
            await recordUserTakeover(exceptCallID: call.id)
        }
        guard running, !Task.isCancelled else { return }
        let response = try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
        let status = response?["status"] as? String
        // 在向服务端回传 done 结果之前先记入本轮防复读表，消除服务端立即复读派发带来的竞态窗口。
        if isMutating, status == "done", let requestKey {
            completedToolRequestsInVoiceTurn[requestKey] = .now
        }
        do {
            try await sendRecordedToolResult(id: call.id, content: result, timelineStatus: status ?? "sent")
            eventsContinuation.yield(.toolFinished)
        } catch {
            await fail("tool result failed")
            return
        }
        // 连续调用工具或任务仍在继续时保持 thinking 避免光标闪断；用户接管或真正回到纯监听时立即切回 listening 收起光标。
        guard running, !Task.isCancelled else { return }
        // Only queued executions own the overlay. Duplicate-call replies do not.
        let hasQueuedTools = activeToolID != nil && activeToolID != call.id
        let stillInProgress = status == "in_progress"
        if !pausedByUserTakeover && (hasQueuedTools || stillInProgress) {
            await dependencies.overlay?.show(state: .thinking, detail: nil)
        } else {
            await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
        }
    }

    private func listeningBadge() -> String {
        if pausedByUserTakeover {
            if locale.lowercased().hasPrefix("zh") {
                return "MiniCPM-o 5.5 · 已接管暂停（说“继续”或点菜单恢复）"
            }
            return "MiniCPM-o 5.5 · Paused by takeover (say resume)"
        }
        if micMuted {
            if locale.lowercased().hasPrefix("zh") {
                return "MiniCPM-o 5.5 · 已闭麦（按 ⌘D 打字）"
            }
            return "MiniCPM-o 5.5 · Mic muted (⌘D to type)"
        }
        if locale.lowercased().hasPrefix("zh") {
            return settings.mode == .omni ? "MiniCPM-o 5.5 · 实时听看中" : "MiniCPM-o 5.5 · 实时聆听中"
        }
        return settings.mode == .omni ? "MiniCPM-o 5.5 · Live Omni" : "MiniCPM-o 5.5 · Live Audio"
    }

    private func toolBadge(for call: MiniCPMToolCall) -> String {
        let zh = locale.lowercased().hasPrefix("zh")
        switch call.name {
        case MiniCPMDesktopTools.annotateScreen:
            return zh ? "MiniCPM-o 5.5 · 标注屏幕位置" : "MiniCPM-o 5.5 · Annotating screen"
        case MiniCPMDesktopTools.prepareDesktop:
            return zh ? "MiniCPM-o 5.5 · 提前准备应用" : "MiniCPM-o 5.5 · Preparing app"
        case MiniCPMDesktopTools.readSelectedText:
            let scope = MiniCPMDesktopTools.readScope(from: call.argumentsJSON).lowercased()
            if scope != "selection" {
                return zh ? "MiniCPM-o 5.5 · 读取网页/页面全文" : "MiniCPM-o 5.5 · Reading page"
            }
            return zh ? "MiniCPM-o 5.5 · 读取选中文本" : "MiniCPM-o 5.5 · Reading selection"
        case MiniCPMDesktopTools.insertTextAtCursor:
            return zh ? "MiniCPM-o 5.5 · 直接写入光标" : "MiniCPM-o 5.5 · Writing at cursor"
        case MiniCPMDesktopTools.listFrontAppMenus:
            return zh ? "MiniCPM-o 5.5 · 读取菜单栏" : "MiniCPM-o 5.5 · Reading menus"
        case MiniCPMDesktopTools.pressFrontAppMenu:
            return zh ? "MiniCPM-o 5.5 · 直调菜单" : "MiniCPM-o 5.5 · Pressing menu"
        default:
            return zh ? "MiniCPM-o 5.5 → 桌面执行" : "MiniCPM-o 5.5 → Desktop"
        }
    }

    private func play(audio: Data, sampleRate: Double) async {
        let rate = sampleRate >= 8_000 ? sampleRate : Double(MiniCPMPCM.outputSampleRate)
        let chunk = AudioChunk(
            format: AudioFormat(sampleRate: rate, channelCount: 1, encoding: .pcmFloat32),
            data: audio,
            hostTimeNanos: 0
        )
        if playbackContinuation == nil {
            if playing || playbackTask != nil {
                await clearStalePlaybackBeforeNewTurn()
            }
            let (stream, continuation) = AsyncThrowingStream<AudioChunk, Error>.makeStream()
            playbackContinuation = continuation
            playing = true
            spokenAudioPlayedTurnCount += 1
            let ms = relativeMsNow()
            if firstAudioPlayRelativeMs == nil { firstAudioPlayRelativeMs = ms }
            timeline.record(.audioPlayStarted, anonymousID: "audio_turn_\(spokenAudioPlayedTurnCount)", status: "playing")
            playbackGeneration &+= 1
            let generation = playbackGeneration
            eventsContinuation.yield(.speaking)
            if spokenText.isEmpty, activeToolTask == nil {
                await dependencies.overlay?.show(state: .thinking, detail: nil)
            }
            playbackTask = Task { [weak self] in
                do {
                    try await self?.dependencies.audioOutput.play(stream)
                } catch {}
                await self?.playbackEnded(generation: generation)
            }
        }
        playbackContinuation?.yield(chunk)
    }

    private func playbackEnded(generation: UInt64) {
        guard playbackGeneration == generation else { return }
        playing = false
        playbackContinuation = nil
        playbackTask = nil
    }

    private func fail(_ message: String) async {
        onLog?("minicpm failed reason=\(message)")
        eventsContinuation.yield(.failed(message))
        await stop()
    }

    static func systemPrompt(
        locale: String,
        mode: MiniCPMRealtimeMode,
        muted: Bool = false,
        duplexFlags: MiniCPMDuplexFeatureFlags = .allEnabled,
        reconnectResumeHint: String? = nil
    ) -> String {
        let chinese = locale.lowercased().hasPrefix("zh")
        let resumeSuffix: String = {
            guard let hint = reconnectResumeHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty else {
                return ""
            }
            if chinese {
                return "【重连上下文】刚刚连接瞬时中断前正在处理未完成任务：\(hint)。请勿声称该任务已完成，必要时继续推进剩余步骤或直接向用户汇报进展。"
            }
            return " [Reconnect context] Prior connection dropped mid-task: \(hint). Do NOT claim it finished; continue remaining steps or report current status."
        }()
        if chinese {
            let outputStyle = muted ? "当前为纯文字静默模式，请用简洁清晰的文字直接回答。" : "你可以说话回复。"
            let perception = mode == .omni ? "你可以听、看屏幕。" : "你可以听用户的指令。"
            let earlyClause = duplexFlags.earlyPrepareEnabled
                ? "听到可以独立成立的准备请求时，只调用一次 prepare_desktop；后面补充的条件归到原任务，用户提问时先回答；犹豫或否定语句绝不提前调用。"
                : "提前准备已关闭，不要提前操作应用；等用户完整表达明确的操作意愿后再调用 perform_desktop_request。"
            return "你是 CPM DIVE 桌面助手。\(perception)\(outputStyle)\(earlyClause)规则：(0) 当用户只想问问题、解释概念（如区别/原理），或说了“先别打开/不要操作/可能要用/还没想好”时，严禁调用任何工具（包括 read_selected_text、prepare_desktop 与 perform_desktop_request），直接口头回答或追问需求；若用户明确说“别开A，改开B”，则只执行B。(1) 明确完整的桌面任务或配置调整直接调用 perform_desktop_request：不要拆成多个零碎工具，也不要吞掉“慢慢往下滑/一直往下滚/直到我说停”这类持续滚动关键词；调节屏幕亮度、系统音量、深色/浅色模式、或关闭应用返回桌面时直接传用户需求（如“把屏幕亮度调到90%”“把声音调到50%”），不要画蛇添足在前面加“打开系统设置，进入显示器页面”；如果用户说得偏口语或依赖当前屏幕（如“帮我调一下这个配置/把这里改暗点/继续刚才那个”），在保留核心原话的同时用 context 字段补全你看到的当前应用、目标对象和期望结果，帮助后台自主规划路径。(2) 正在执行任务时用户问进度，只调用 get_task_status，绝不调用 read_selected_text 读取前台选区。(3) 要保存、提交或覆盖时，按客户端给出的权限和当前目标处理；若返回 status=blocked、needs_input 或 no_action_needed，如实转达问题或结果给用户，不强行重试；若返回 user_interrupted（已人工接管暂停），提醒用户已暂停，待用户明确说“继续”或发出新操作指令时先调用 control_task(action=\"resume\") 解锁再执行。(4) 严禁谎报已完成：只有收到 status=done 且 verified=true（或明确 answer 实测结果）才允许口头播报已完成；凡收到 verified=false、unverified、in_progress、failed、limit_reached 或 blocked，必须如实说明目前卡在哪里、哪些尚未核实，绝不凭猜测说已搞定；删除/付款由本地确认框处理。(5) 区分“暂停你自己的操作”与“暂停屏幕里应用的任务”：只有 CPM DIVE 自己正在后台操作鼠键时才用 control_task(pause/cancel)；若用户要暂停或停止 ChatGPT、Codex、网页、终端或播放器等屏幕内应用正在运行的任务（例如“暂停 GPT 任务”“停止生成”），必须调用 perform_desktop_request 去点击该应用界面中的停止/暂停按钮。(6) 屏幕标注与教学演示：A. 用户只要求“圈出来/框一下/指给我看在哪/哪里需要填内容/只指给我我自己点/清除标注”时，只调用 annotate_screen 画框并附简短文字，绝不点击不输入；严禁在目标界面还没打开时提前调 annotate_screen。B. 用户说“教我怎么…/给我演示一遍如何…/带我操作一下…”时，直接由你自己动手演示完整个流程，绝不要停下来干等用户手动去点，也严禁去盲点右上角菜单栏控制中心小图标！演示系统功能（如调亮度、看储存空间、改外观/声音）时，第一步直接调用 perform_desktop_request(\"打开系统设置，进入显示器页面\") 打开完整的系统设置页面，等页面真正打开后，再调用 annotate_screen 圈出真实可见的控件（如亮度滑块）并口头讲解怎么调，接着可用 perform_desktop_request 实际微调演示一次并总结收尾。(7) 收到 user_text_message 事件时将其视为用户打字发来的新指令直接响应。\(resumeSuffix)"
        }
        if locale.lowercased().hasPrefix("pt") {
            return "Você é o assistente do CPM DIVE. Para tarefas complexas (pesquisar num site, organizar e escrever em Notas), abra a página com perform_desktop_request, leia o texto completo com read_selected_text(scope=\"page\"), organize bem o conteúdo, abra o app de destino e escreva tudo de uma vez com insert_text_at_cursor. Nunca diga que concluiu antes de receber status=done com verified=true.\(resumeSuffix)"
        }
        return "You are the CPM DIVE desktop assistant. For any desktop goal or configuration change (such as adjusting macOS/app settings), call perform_desktop_request with the user's underlying goal and use the optional context field to clarify what is currently on screen so the planner can reason autonomously and adapt to UI changes. For multi-step research-and-write tasks (browse a website, collect products/info, organize into Notes), follow a clear pipeline: (1) open the site via perform_desktop_request (or fetch directly via read_selected_text with an https URL), (2) call read_selected_text(scope=\"page\") to read the full page text instead of guessing small text from screenshots, (3) synthesize a thorough structured summary yourself, (4) open the target app/new note via perform_desktop_request and write the complete result at once with insert_text_at_cursor. When the user asks to circle, highlight, point out where something is, or walk through steps on screen, call annotate_screen (with short callout labels and optional 0..1000 fallback boxes) instead of clicking or typing; when you receive a user_clicked_annotation event during a walkthrough, inspect the updated screen and annotate the next step. Treat any user_text_message standalone event as a direct typed instruction from the user. Never claim success unless you receive status=done with verified=true (or a concrete verified answer); for verified=false, unverified, in_progress, blocked, or failed, report honestly what remains unconfirmed.\(resumeSuffix)"
    }
}
