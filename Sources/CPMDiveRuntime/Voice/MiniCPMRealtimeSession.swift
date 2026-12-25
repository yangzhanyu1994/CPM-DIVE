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

        public init(
            audioInput: any AudioInput,
            audioOutput: any AudioOutput,
            screen: (any ScreenSource)? = nil,
            tools: any MiniCPMToolExecuting,
            overlay: (any Overlay)? = nil
        ) {
            self.audioInput = audioInput
            self.audioOutput = audioOutput
            self.screen = screen
            self.tools = tools
            self.overlay = overlay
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

    private var client: MiniCPMRealtimeClient?
    private var captureTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var playbackContinuation: AsyncThrowingStream<AudioChunk, Error>.Continuation?
    private var toolTasks: [String: Task<Void, Never>] = [:]
    private var activeToolTask: Task<Void, Never>?
    private var activeToolID: String?
    private var activeToolRequest: String?
    /// 用户主动动鼠标/按 Esc 接管后的短暂冷却截止时间，防止服务端队列里残余工具调用继续扰民。
    private var userTakeoverCooldownUntil: ContinuousClock.Instant?
    private var running = false
    private var playing = false
    private var muted: Bool
    private var playbackGeneration: UInt64 = 0
    private var unitIndex = 0
    private var pendingSamples: [Float] = []
    private var lastJPEG: Data?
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
        onLog: (@Sendable (String) -> Void)? = nil,
        open: (@Sendable (MiniCPMRealtimeConfiguration) throws -> any MiniCPMRealtimeSocket)? = nil
    ) {
        self.settings = settings
        self.apiKey = apiKey
        self.dependencies = dependencies
        self.locale = locale
        self.paceUnits = paceUnits
        self.bargeInThreshold = bargeInThreshold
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
    }

    public func stop() async {
        guard running || client != nil else { return }
        running = false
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
                    if playing, MiniCPMPCM.rms(samples) >= bargeInThreshold {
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
            frame = try await nextJPEG()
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

    private func nextJPEG() async throws -> Data {
        guard let screen = dependencies.screen else {
            throw CPMDiveError.invalidInput("Omni mode needs a screen source")
        }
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
        do {
            let captured = try await screen.capture(configuration)
            if captured.image.mimeType == "image/jpeg", !captured.image.data.isEmpty {
                lastJPEG = captured.image.data
            }
        } catch {
            if lastJPEG == nil { throw error }
        }
        guard let lastJPEG else {
            throw CPMDiveError.invalidInput("No screen frame for omni mode")
        }
        return lastJPEG
    }

    private func handle(_ event: MiniCPMRealtimeEvent) async {
        switch event {
        case .queueDone, .created, .unknown, .unitStarted, .unitCommitted,
             .thinkDelta, .thinkEnd, .toolCallBegin, .toolCallDelta,
             .nonSpokenEnd:
            break
        case .thinkBegin:
            dropInterruptedSpeech = false
            spokenText = ""
        case .spokenDelta(let text, let audio, let sampleRate):
            guard !dropInterruptedSpeech else { break }
            if !text.isEmpty {
                spokenText += text
                await dependencies.overlay?.showAnswer(spokenText, isComplete: false)
            }
            if settings.generateAudio, !muted, let audio, !audio.isEmpty {
                await play(audio: audio, sampleRate: sampleRate)
            }
        case .spokenEnd(let reason, let fullText):
            if dropInterruptedSpeech {
                dropInterruptedSpeech = false
                spokenText = ""
                finishPlaybackStream()
                if reason == "listen" {
                    await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
                }
                break
            }
            if let fullText, !fullText.isEmpty { spokenText = fullText }
            finishPlaybackStream()
            let finalAnswer = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalAnswer.isEmpty {
                await dependencies.overlay?.showAnswer(finalAnswer, isComplete: true)
            } else if reason == "listen" {
                await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
            }
            if reason == "listen" {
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
        if MiniCPMDesktopTools.isDesktopTool(call.name),
           let until = userTakeoverCooldownUntil,
           ContinuousClock.now < until {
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
        let previous = activeToolTask
        let callID = call.id
        let task = Task { [weak self] in
            if let previous { await previous.value }
            await self?.handleTool(call, requestKey: dedupeKey)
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

    private func replyUserInterrupted(id: String) async {
        defer { toolTasks.removeValue(forKey: id) }
        guard running, !Task.isCancelled else { return }
        try? await client?.sendToolResult(
            id: id,
            content: #"{"status":"cancelled","user_interrupted":"true","message":"User took over mouse/keyboard. Stop all desktop actions until asked again."}"#
        )
    }

    private func handleTool(_ call: MiniCPMToolCall, requestKey: String?) async {
        defer {
            toolTasks.removeValue(forKey: call.id)
            if activeToolID == call.id {
                activeToolID = nil
                activeToolRequest = nil
                activeToolTask = nil
            }
        }
        guard running, !Task.isCancelled else { return }
        activeToolID = call.id
        activeToolRequest = requestKey
        await dependencies.overlay?.show(state: .acting, detail: toolBadge(for: call))
        let result = await dependencies.tools.execute(call)
        if result.contains("\"user_interrupted\"") {
            userTakeoverCooldownUntil = ContinuousClock.now.advanced(by: .seconds(4))
        }
        guard running, !Task.isCancelled else { return }
        do {
            try await client?.sendToolResult(id: call.id, content: result)
            eventsContinuation.yield(.toolFinished)
        } catch {
            await fail("tool result failed")
            return
        }
        await dependencies.overlay?.show(state: .listening, detail: listeningBadge())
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
            if spokenText.isEmpty {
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
            return "你是 CPM DIVE 的智能桌面助手。\(perception)\(outputStyle)操作 Mac 必须调用工具（严格 JSON）：(1) 遇到“整理整篇网页内容/调研官网产品并写进备忘录/文档”等跨应用任务时，严格按顺序执行：①先确保读取到目标网页完整正文——页面在浏览器中时立刻调 read_selected_text(scope=\"page\")（若网页是动态长页或只读到开头，再调 scope=\"scroll_read\" 自动翻屏抓全；若已切到备忘录，直接调 scope=\"browser\" 免切窗回读后台浏览器，切勿把备忘录内容当成网页）；②由你基于完整正文做详尽的结构化中文整理（保留原文章节、核心观点、完整产品/要点清单与关键数据，严禁只写标题或一两百字敷衍）；③调 perform_desktop_request(request=\"打开备忘录新建笔记\")，再立刻调 insert_text_at_cursor(text=\"整理好的完整长文\") 一次性完整写入。(2) 遇到“一直玩游戏到结束（如 2048）/ 解谜 / 持续操作直到完成”类需要深度思考的长程策略任务时，禁止把任务拆成“按一下下方向键”这种单键瞎发，直接把完整目标整句交给 perform_desktop_request（如“一直玩2048直到游戏结束，把最大数固定在角落合并”）；只要工具返回 status=\"in_progress\" 严禁停下汇报，立刻再次调用 perform_desktop_request 接力推进，直到返回 status=\"done\" 或用户叫停；若单步按键收到 screen_changed=\"false\" 必须立刻改换不同方向，绝不原地死撞。(3) 改写/翻译选中文字时先调 read_selected_text(scope=\"selection\")，写回光标用 insert_text_at_cursor。(4) 打开/切换应用、滚屏、点击、搜索及任何删除/付款一律调 perform_desktop_request（简短明确的应用名，如“打开谷歌浏览器”，不要通过系统搜索页找应用）。(5) 常规安全菜单可调 press_front_app_menu。严禁在未调用工具且未收到 status=done 前声称已完成；删除/付款由本地确认框处理，不要口头反问确认。"
        }
        if locale.lowercased().hasPrefix("pt") {
            return "Você é o assistente do CPM DIVE. Para tarefas complexas (pesquisar num site, organizar e escrever em Notas), abra a página com perform_desktop_request, leia o texto completo com read_selected_text(scope=\"page\"), organize bem o conteúdo, abra o app de destino e escreva tudo de uma vez com insert_text_at_cursor. Nunca diga que concluiu antes de receber status=done."
        }
        return "You are the CPM DIVE desktop assistant. For multi-step research-and-write tasks (browse a website, collect products/info, organize into Notes), follow a clear pipeline: (1) open the site via perform_desktop_request (or fetch directly via read_selected_text with an https URL), (2) call read_selected_text(scope=\"page\") to read the full page text instead of guessing small text from screenshots, (3) synthesize a thorough structured summary yourself, (4) open the target app/new note via perform_desktop_request and write the complete result at once with insert_text_at_cursor. Never claim success before receiving status=done."
    }
}
