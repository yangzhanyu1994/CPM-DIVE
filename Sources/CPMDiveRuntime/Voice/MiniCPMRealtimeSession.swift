import Foundation
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders

/// Events published by a foreground MiniCPM-o 5.5 session. Never carries secrets or raw media.
public enum MiniCPMRealtimeSessionEvent: Hashable, Sendable {
    case connected(sessionID: String)
    case listening
    case speaking
    case interrupted
    case toolFinished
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

        public init(
            audioInput: any AudioInput,
            audioOutput: any AudioOutput,
            screen: (any ScreenSource)? = nil,
            tools: any MiniCPMToolExecuting,
            overlay: (any Overlay)? = nil,
            frontAppID: (@Sendable () async -> String?)? = nil,
            frameMaxAge: Duration = .seconds(3)
        ) {
            self.audioInput = audioInput
            self.audioOutput = audioOutput
            self.screen = screen
            self.tools = tools
            self.overlay = overlay
            self.frontAppID = frontAppID
            self.frameMaxAge = frameMaxAge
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
    /// 当前语音轮次内刚刚返回 `status=done` 的变更类工具去重记录，防止模型收到 done 后串行复读同一任务；
    /// 一旦用户重新开口说话（`observeMicrophoneActivity`）或超过冷却窗口即自动清空。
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
    private var playbackGeneration: UInt64 = 0
    private var unitIndex = 0
    private var pendingSamples: [Float] = []
    /// 缓存的最近一张截屏及其采集时间与前台应用身份，避免截图失败时无限复用过期或旧窗口画面。
    private var lastJPEG: (data: Data, capturedAt: ContinuousClock.Instant, appID: String?)?
    /// 当最近截图失败且缓存画面已过期或窗口已切换时为 true，暂停依赖视觉的桌面动作直到重新抓到新帧。
    private var visualStale = false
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
        bargeInThreshold: Float = 0.08,
        idleTimeout: Duration? = nil,
        idleCheckInterval: Duration = .seconds(1),
        speechActivityThreshold: Float = 0.025,
        initiallyPausedByTakeover: Bool = false,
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
        let prompt = Self.systemPrompt(locale: locale, mode: settings.mode, muted: muted)
        let configuration = MiniCPMRealtimeConfiguration(
            endpoint: settings.endpoint,
            mode: settings.mode,
            apiKey: apiKey,
            systemPrompt: prompt,
            tools: MiniCPMDesktopTools.declarations,
            generateAudio: settings.generateAudio && !muted,
            maxSliceNums: settings.maxSliceNums
        )
        let client = MiniCPMRealtimeClient(configuration: configuration, open: open)
        self.client = client
        let stream = try await client.connect()
        running = true
        let sid = await client.sessionID ?? ""
        eventsContinuation.yield(.connected(sessionID: sid))
        onLog?("minicpm connected session=\(sid) mode=\(settings.mode.rawValue)")
        await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
        eventsContinuation.yield(.listening)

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
                    // 用户再次开口发新指令，解除上一轮的已完成工具防复读记录。
                    completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: true)
                }
            } else {
                voiceActivityChunks = 0
                voiceActivitySamples = 0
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

    public func stop() async {
        guard running || client != nil else { return }
        running = false
        idleWatchdogTask?.cancel()
        idleWatchdogTask = nil
        captureTask?.cancel()
        captureTask = nil
        eventTask?.cancel()
        eventTask = nil
        for task in toolTasks.values { task.cancel() }
        toolTasks.removeAll()
        activeToolTask?.cancel()
        activeToolTask = nil
        activeToolID = nil
        activeToolRequest = nil
        completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: false)
        actionGeneration &+= 1
        pausedByUserTakeover = false
        lastJPEG = nil
        visualStale = false
        await interruptPlayback()
        await dependencies.audioInput.stop()
        await client?.close()
        client = nil
        await dependencies.overlay?.hide()
        eventsContinuation.yield(.closed)
    }

    /// Stops local playback immediately so the assistant never talks over the person.
    public func interruptPlayback() async {
        playbackGeneration &+= 1
        playing = false
        playbackContinuation?.finish()
        playbackContinuation = nil
        playbackTask?.cancel()
        playbackTask = nil
        await dependencies.audioOutput.stop()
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
        completedToolRequestsInVoiceTurn.removeAll(keepingCapacity: false)
        var cancelledCount = 0
        for (id, task) in pending where id != exceptCallID {
            task.cancel()
            cancelledCount += 1
        }
        onLog?("minicpm user takeover gen=\(actionGeneration) cancelled=\(cancelledCount)")
        if running, exceptCallID == nil {
            await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
        }
    }

    /// 用户发出新的明确控制指令后解除接管暂停，恢复桌面操作派发。
    public func resumeDesktopControl() {
        guard pausedByUserTakeover else { return }
        pausedByUserTakeover = false
        onLog?("minicpm desktop control resumed gen=\(actionGeneration)")
    }

    /// 供测试与诊断读取当前是否处于人工接管暂停态或画面过期态。
    public var isDesktopPausedByTakeover: Bool { pausedByUserTakeover }
    public var isVisualFrameStale: Bool { visualStale }

    /// Ends the current playback stream cleanly once the server finishes speaking, letting queued
    /// audio drain naturally before `playbackEnded` clears `playing`.
    private func finishPlaybackStream() {
        playbackContinuation?.finish()
        playbackContinuation = nil
    }

    public var isPlaying: Bool { playing }

    public var localTTSAllowed: Bool {
        MiniCPMSpeechPolicy.localTTSAllowed(generateAudio: settings.generateAudio)
    }

    private func captureLoop() async {
        let format = AudioFormat(sampleRate: 16_000, channelCount: 1, encoding: .pcmInt16)
        // 静音模式下无需回声消除，直接关闭 voiceProcessing 以免触发蓝牙/外置声卡通道反复重配。
        var useVoiceProcessing = settings.generateAudio && !muted
        var didFallbackPlainMic = false
        while running && !Task.isCancelled {
            let config = AudioInputConfiguration(format: format, voiceProcessing: useVoiceProcessing)
            do {
                let stream = try await dependencies.audioInput.start(config)
                var nextSendAt = ContinuousClock.now
                let maxBufferedSamples = MiniCPMPCM.samplesPerUnit * 2
                for try await chunk in stream {
                    if Task.isCancelled || !running { break }
                    let samples = MiniCPMPCM.samples16k(from: chunk)
                    let chunkRMS = MiniCPMPCM.rms(samples)
                    observeMicrophoneActivity(chunkRMS: chunkRMS, sampleCount: samples.count)
                    if playing, chunkRMS >= bargeInThreshold {
                        bargeInChunks += 1
                        bargeInSamples += samples.count
                        if bargeInChunks >= bargeInMinimumChunks, bargeInSamples >= bargeInMinimumSamples {
                            bargeInChunks = 0
                            bargeInSamples = 0
                            await interruptPlayback()
                            dropInterruptedSpeech = true
                            spokenText = ""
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
        if settings.mode == .omni {
            // 若处于截图失败/过期状态，不再积压旧音频，防止恢复抓帧后把断帧期间的旧语音事后重放。
            if visualStale {
                pendingSamples.removeAll(keepingCapacity: true)
            }
            guard let freshFrame = try await nextJPEG() else {
                pendingSamples.removeAll(keepingCapacity: true)
                return
            }
            frame = freshFrame
        }
        let padded: [Float]
        if samples.count == MiniCPMPCM.samplesPerUnit {
            padded = samples
        } else {
            padded = samples + Array(repeating: 0, count: MiniCPMPCM.samplesPerUnit - samples.count)
        }
        try await client.append(
            inputID: MiniCPMRealtimeProtocol.unitID(unitIndex),
            audio: padded,
            jpegFrame: frame
        )
        unitIndex += 1
    }

    private func nextJPEG() async throws -> Data? {
        guard let screen = dependencies.screen else {
            throw CPMDiveError.invalidInput("Omni mode needs a screen source")
        }
        let hasFrontIdentityProvider = (dependencies.frontAppID != nil)
        let currentAppID = await dependencies.frontAppID?()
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
        let now = ContinuousClock.now
        do {
            let captured = try await screen.capture(configuration)
            guard running, !Task.isCancelled else { return nil }
            if captured.image.mimeType == "image/jpeg", !captured.image.data.isEmpty {
                lastJPEG = (data: captured.image.data, capturedAt: now, appID: currentAppID)
                visualStale = false
                return captured.image.data
            }
        } catch {
            guard running, !Task.isCancelled else { return nil }
            // 截图失败时仅允许在 TTL 内且前台窗口身份明确一致时短暂复用；若身份读取失败（nil）则 fail-closed 立即失效。
            if let cached = lastJPEG {
                let fresh = (now - cached.capturedAt) <= dependencies.frameMaxAge
                let sameApp: Bool
                if hasFrontIdentityProvider {
                    sameApp = (currentAppID != nil && cached.appID != nil && currentAppID == cached.appID)
                } else {
                    sameApp = true
                }
                if fresh, sameApp {
                    return cached.data
                }
                lastJPEG = nil
                visualStale = true
                onLog?("minicpm screen cache invalidated fresh=\(fresh) sameApp=\(sameApp)")
                return nil
            }
            visualStale = true
            return nil
        }
        guard running, !Task.isCancelled else { return nil }
        if let cached = lastJPEG {
            let fresh = (now - cached.capturedAt) <= dependencies.frameMaxAge
            let sameApp: Bool
            if hasFrontIdentityProvider {
                sameApp = (currentAppID != nil && cached.appID != nil && currentAppID == cached.appID)
            } else {
                sameApp = true
            }
            if fresh, sameApp {
                return cached.data
            }
        }
        lastJPEG = nil
        visualStale = true
        return nil
    }

    private func handle(_ event: MiniCPMRealtimeEvent) async {
        switch event {
        case .queueDone, .created, .unknown, .unitStarted, .unitCommitted,
             .thinkDelta, .thinkEnd, .toolCallBegin, .toolCallDelta,
             .nonSpokenEnd:
            break
        case .thinkBegin:
            // 单纯服务端思考事件不代表用户发言，不刷新空闲自动挂断计时器。
            dropInterruptedSpeech = false
            spokenText = ""
        case .spokenDelta(let text, let audio, let sampleRate):
            guard !dropInterruptedSpeech else { break }
            if !text.isEmpty {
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

    /// Runs desktop tools off the WebSocket event loop while serializing desktop turns so duplicate
    /// calls never interrupt an in-flight turn.
    private func startTool(_ call: MiniCPMToolCall) {
        guard !call.id.isEmpty, !handledTools.contains(call.id) else { return }
        handledTools.insert(call.id)
        let isMutating = MiniCPMDesktopTools.isMutatingOrInputCall(call)
        if isMutating, pausedByUserTakeover {
            let callID = call.id
            toolTasks[callID] = Task { [weak self] in
                await self?.replyUserInterrupted(id: callID)
            }
            return
        }
        let dedupeKey = MiniCPMDesktopTools.deduplicationKey(for: call)
        if activeToolTask != nil {
            let sameRequest = (dedupeKey != nil && dedupeKey == activeToolRequest)
            let bothDesktop = MiniCPMDesktopTools.isDesktopTool(call.name)
                && (activeToolRequest?.hasPrefix("\(MiniCPMDesktopTools.performDesktopRequest)\u{0}") == true)
            if sameRequest || bothDesktop {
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
        let previous = activeToolTask
        let callID = call.id
        let capturedGeneration = actionGeneration
        let task = Task { [weak self] in
            if let previous { await previous.value }
            await self?.handleTool(call, requestKey: dedupeKey, expectedGeneration: capturedGeneration)
        }
        activeToolTask = task
        activeToolID = callID
        activeToolRequest = dedupeKey
        toolTasks[callID] = task
    }

    private func replyToolInProgress(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await client?.sendToolResult(
            id: id,
            content: #"{"status":"in_progress","message":"previous request is still running"}"#
        )
    }

    private func replyAlreadyCompleted(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await client?.sendToolResult(
            id: id,
            content: #"{"status":"already_completed","message":"This exact request was just completed. Do NOT call it again; briefly tell the user it is done and wait for their next voice command."}"#
        )
    }

    private func replyUserInterrupted(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await client?.sendToolResult(
            id: id,
            content: #"{"status":"cancelled","user_interrupted":"true","message":"User took over mouse/keyboard. Stop all desktop actions until the user gives a new explicit command."}"#
        )
    }

    private func replyVisualStale(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await client?.sendToolResult(
            id: id,
            content: #"{"status":"blocked","visual_stale":"true","message":"Screen capture failed or frontmost window changed; cached frame expired. Wait for a fresh frame before acting."}"#
        )
    }

    private func handleTool(_ call: MiniCPMToolCall, requestKey: String?, expectedGeneration: UInt64) async {
        defer {
            toolTasks.removeValue(forKey: call.id)
            if activeToolID == call.id {
                activeToolID = nil
                activeToolRequest = nil
                activeToolTask = nil
            }
        }
        guard running, !Task.isCancelled else { return }
        let isMutating = MiniCPMDesktopTools.isMutatingOrInputCall(call)
        // 执行前再次核对任务代次与接管状态，确保排队期间发生接管时绝不执行任何写入/菜单/滚动/桌面动作。
        if isMutating, (pausedByUserTakeover || expectedGeneration != actionGeneration) {
            await replyUserInterrupted(id: call.id)
            return
        }
        // 全模态模式下若截图连续失败导致画面过期或同应用切窗，暂停依赖视觉的动作直到获取新画面。
        if isMutating, settings.mode == .omni, visualStale {
            await replyVisualStale(id: call.id)
            return
        }
        await dependencies.overlay?.show(state: .acting, detail: toolBadge(for: call))
        // 关键修补（第三轮 P1·02）：await 浮层返回后、真正派发执行器前再次复检运行状态、取消标志、任务代次、接管与画面状态！
        guard running, !Task.isCancelled else { return }
        if isMutating, (pausedByUserTakeover || expectedGeneration != actionGeneration) {
            await replyUserInterrupted(id: call.id)
            return
        }
        if isMutating, settings.mode == .omni, visualStale {
            await replyVisualStale(id: call.id)
            return
        }
        let result = await dependencies.tools.execute(call)
        guard running, !Task.isCancelled else { return }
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
            try await client?.sendToolResult(id: call.id, content: result)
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
        if locale.lowercased().hasPrefix("zh") {
            return settings.mode == .omni ? "MiniCPM-o 5.5 · 实时听看中" : "MiniCPM-o 5.5 · 实时聆听中"
        }
        return settings.mode == .omni ? "MiniCPM-o 5.5 · Live Omni" : "MiniCPM-o 5.5 · Live Audio"
    }

    private func toolBadge(for call: MiniCPMToolCall) -> String {
        let zh = locale.lowercased().hasPrefix("zh")
        switch call.name {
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
            let (stream, continuation) = AsyncThrowingStream<AudioChunk, Error>.makeStream()
            playbackContinuation = continuation
            playing = true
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

    static func systemPrompt(locale: String, mode: MiniCPMRealtimeMode, muted: Bool = false) -> String {
        let chinese = locale.lowercased().hasPrefix("zh")
        if chinese {
            let outputStyle = muted ? "当前为纯文字静默模式，请用简洁清晰的文字直接回答。" : "你可以说话回复。"
            let perception = mode == .omni ? "你可以听、看屏幕。" : "你可以听用户的指令。"
            return "你是 CPM DIVE 桌面助手。\(perception)\(outputStyle)规则：(1) 所有桌面任务（包括整理官网/网页内容写进备忘录、玩游戏到结束、打开应用、点击、滚屏、删除/付款）直接把用户完整原话传给 perform_desktop_request，不要拆成多个零碎工具。(2) 若返回 status=in_progress，不要汇报，立即再次调用 perform_desktop_request 继续；若返回 status=blocked，如实告诉用户卡点。(3) 仅需读取选中文字或当前网页时调 read_selected_text；直接写回光标用 insert_text_at_cursor；安全菜单用 press_front_app_menu。(4) 未收到 status=done 前绝不声称完成；收到 status=done 或 already_completed 后直接简短口头汇报并停止，绝不重复调用同一工具；删除/付款由本地确认框处理，无需口头反问。"
        }
        if locale.lowercased().hasPrefix("pt") {
            return "Você é o assistente do CPM DIVE. Para tarefas complexas (pesquisar num site, organizar e escrever em Notas), abra a página com perform_desktop_request, leia o texto completo com read_selected_text(scope=\"page\"), organize bem o conteúdo, abra o app de destino e escreva tudo de uma vez com insert_text_at_cursor. Nunca diga que concluiu antes de receber status=done."
        }
        return "You are the CPM DIVE desktop assistant. For multi-step research-and-write tasks (browse a website, collect products/info, organize into Notes), follow a clear pipeline: (1) open the site via perform_desktop_request (or fetch directly via read_selected_text with an https URL), (2) call read_selected_text(scope=\"page\") to read the full page text instead of guessing small text from screenshots, (3) synthesize a thorough structured summary yourself, (4) open the target app/new note via perform_desktop_request and write the complete result at once with insert_text_at_cursor. Never claim success before receiving status=done."
    }
}
