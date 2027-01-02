import AppKit
import Observation
import CPMDiveCore
import CPMDiveMac
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime

@MainActor
final class AppComposition {
    enum Trigger {
        case listen
        case text(String)
        case calculator(String)
    }

    /// Observation points for the one-shot agent test mode. They never approve a confirmation.
    struct AgentTestHooks {
        /// Replaces the configured decision and planner providers (scripted provider), when set.
        var registry: ProviderRegistry?
        var event: @MainActor (AgentEvent) async -> Void
        var timing: @MainActor (LoopTimingEvent) async -> Void
        /// Brings back to the front the app that was there when the test started (the request runs there).
        var restoreFront: (@MainActor () async -> Void)? = nil
        /// Recorded-audio run: watches what the pill hears.
        var voice: (@MainActor (any InvocationVoiceControlling) -> any InvocationVoiceControlling)? = nil
        /// Recorded-audio run: which of the two recognizers of a request stood.
        var heardTwice: (@MainActor (BackedSpeechToText.Outcome) -> Void)? = nil
        /// Recorded-audio run: what the pill showed as a failure.
        var failure: (@MainActor (String) -> Void)? = nil
        /// Recorded-audio run called by name: the room that the listening for the name hears.
        var room: AgentTestRoom? = nil
        /// The same: what the listening for the name handed over, whether the pill opened for it, and what it left out.
        var called: (@MainActor (WakeActivation, Bool) -> Void)? = nil
        var refused: (@Sendable (_ text: String, _ reason: String) -> Void)? = nil
        /// 通用模式测试开关：为 `true` 时关闭专用流程，仅保留通用动作与全部安全检查。
        var disableDedicatedPipelines: Bool = false
    }

    /// The device, or the recording of an agent test run: then no device is ever made or opened.
    private let microphone: any AudioInput
    private let recordedMicrophone: Bool
    /// Set only while the agent test mode runs a recording through the shortcut and the pill.
    private var voiceTest: AgentTestHooks?
    private var voiceTestObservers: [Task<Void, Never>] = []
    private let permissions = MacPermissionsProvider()
    private let stateChanged: @MainActor (AgentState) -> Void
    private let activated: @MainActor () -> Void
    private let secretStore: any SecretStore
    private let httpTransport: any HTTPTransport
    private let usesTestKeys: Bool
    private(set) var lastProviderConfigSource: AgentTestProviderConfigSource?
    private(set) var running = false
    private var stopping = false
    private var calculatorResult = CalculatorDemoResult.actionDidNotRun
    private var session: SessionCoordinator?
    private var interruption: Task<Void, Never>?
    private var invocation: InvocationPanelController?
    /// Foreground MiniCPM-o 5.5 session, when that mode is on.
    private var minicpmSession: MiniCPMRealtimeSession?
    private var minicpmMonitorTask: Task<Void, Never>?
    private var minicpmStepLogTask: Task<Void, Never>?
    private var minicpmReconnectTask: Task<Void, Never>?
    /// 幂等任务注册表：统一负责校验 `task_id`、原任务类型与执行代次并原子托管取消句柄，杜绝停止与登记竞态。
    private let minicpmTaskRegistry = MiniCPMTaskRegistry()
    /// 跨断线重连持久化的显式停止、重连与人工接管状态机（浮窗显示期及等待重连期点停止均为 0 重连；接管后重连仍保持暂停）。
    private let minicpmConnectionControl = MiniCPMConnectionControl()
    /// 供菜单栏与浮窗展示“恢复桌面操控”明确入口的状态镜像。
    var isMiniCPMPausedByTakeover = false
    private var minicpmLive = false
    private var minicpmReconnecting = false
    private var minicpmWakeClaimed = false
    private var minicpmUserStopped = false
    private var minicpmReconnectAttempts = 0
    private var minicpmConnectedAt: ContinuousClock.Instant?
    /// 最近一条正在执行中的桌面任务摘要，用于 WebSocket 非用户主动断线重连后恢复上下文，避免重连失忆。
    private var minicpmLastActiveRequest: String?
    private var minicpmPendingReconnectResumeHint: String?
    /// 当前进行中的分步教学状态（用户点中标注、切换前台应用或点「下一步」时自动等待新界面渲染并推新帧续步）。
    private var activeWalkthrough: (goal: String, step: Int, lastLabel: String)?
    private var walkthroughAdvanceTask: Task<Void, Never>?
    /// 主快捷键唤起的单次任务标记：执行完本次任务即彻底结束，不自动弹出 60 秒追问窗口继续收音。
    private var singleShotShortcut = false
    /// Agent test mode drives the panel itself and holds this while it runs.
    private var invocationPreparing = false
    /// Shortcut invocations: one preparation at a time, never stuck (see `InvocationGate`).
    private let invocationGate = InvocationGate()
    /// Follows the open invocation's session. Never awaited by the preparation: a session that never
    /// leaves `idle` (the panel closed before any turn) publishes nothing, and awaiting it held the
    /// shortcut forever.
    private var invocationWatcher: Task<Void, Never>?
    /// The session `finishInvocation` is stopping now. The panel's close and the watcher (which sees that stop's own
    /// `idle`) both finish an invocation: a second stop beside the first sent the pill a second `hide`, which dropped
    /// the refusal it was holding, or drew "Pronto" over it (field test 7.1, 21/12/2026).
    private var stoppingSession: SessionCoordinator?
    /// The recognizer's preparation started by the last press. Cancelled when that press does not become speech, so
    /// the load it started is given back at once (`voiceNotNeeded`).
    private var voicePrewarm: Task<Void, Never>?
    /// Opens the microphone at the press, before the pill and the recognizer are ready.
    private var microphoneAhead: Task<Void, Never>?
    private var microphonePreparation: Task<Void, Never>?
    private var failureDismissal: Task<Void, Never>?
    /// "Acionar pela voz". Made only in the normal app (`startWake`): the demo and test modes never listen.
    private var wake: WakeController?
    private let wakePresence = SessionPresence()
    /// The conversation ends with the person gone, however the requests were made.
    private lazy var conversationEnd = ConversationEnd(of: assembly.recentRequest.conversation)
    /// The open invocation was called by voice, and whether a request came of it.
    private var calledByVoice = false
    private var requestMade = false
    /// The last opening was the setup's spoken test (`SpokenTest`).
    private var practice = false
    /// Something else has the pill (the menu's demonstration): a call by voice does not open then.
    var acceptsVoiceCalls: () -> Bool = { true }
    /// Whether the pill still has to say that calling by voice does not work.
    private var notListening = NotListeningNotice()
    /// Until when the open window listens; nil when there is none.
    private var windowEnds: ContinuousClock.Instant?
    private lazy var openMicrophone = OpenMicrophoneIndicator(status: model.wake, name: { WakeSettings.load().phrases.first }, end: { [weak self] in
        self?.assembly.recentRequest.forget()
        self?.wake?.endWindow()
    })
    private let installedApplications = InstalledAppsCatalog()
    private lazy var applicationsMonitor = InstalledApplicationsMonitor(
        catalog: installedApplications, source: SpotlightInstalledApplicationSource())
    private(set) lazy var invocationModel = InvocationPanelModel(installedApplications: installedApplications)
    private(set) lazy var invocationWindow = InvocationPanelWindow(model: invocationModel)
    /// The pill from the name on, before the call is certain.
    private lazy var earlyCall = EarlyCallPill(
        model: invocationModel, window: invocationWindow, overlay: overlay, openMicrophone: openMicrophone,
        mayOpen: { [weak self] in
            guard let self else { return false }
            return mayOpenForVoice && invocation == nil && answering == nil
        }, left: { [weak self] in self?.settled() })
    /// Hold to talk, tap to type: the press, the release and a cancel of the shortcut (see `ShortcutHold`).
    private(set) lazy var shortcut: GlobalShortcut = {
        let shortcut = GlobalShortcut(action: activated)
        shortcut.phaseHandler = { [weak self] in self?.shortcutPhase($0) }
        return shortcut
    }()
    /// 实时对话独立全局快捷键（默认 `Option+Shift+Space`），按下即切换开启或停止 MiniCPM-o 5.5 实时对话。
    private(set) lazy var realtimeShortcut: GlobalShortcut = {
        GlobalShortcut(action: { [weak self] in self?.toggleMiniCPMDirect() })
    }()
    private var hold: ShortcutHold {
        get { opening.hold }
        set { opening.hold = newValue }
    }
    /// What opens after the pill that is closing.
    private lazy var opening = NextOpening(invocation: { [weak self] in self?.invocation }, session: { [weak self] in self?.session })
    /// The music goes down, when `ListeningVolume` says it should, while the person holds the shortcut to talk or says
    /// the request after the name.
    private let listeningVolume = ListeningVolume()
    /// The shortcut held over a question, from the press until its microphone is closed.
    private var answering: HeldAnswer?
    private var answersBegun = 0
    private(set) lazy var overlay: NotchOverlay = {
        let overlay = NotchOverlay(audioLevels: microphone.level,
            onStop: { [weak self] in self?.stopRequested() }, onRetry: { [weak self] in self?.retryRequested() })
        overlay.onInsertAnswer = { text in
            _ = AXTextInserter.insertAtCurrentFocus(text)
        }
        return overlay
    }()
    var stopRequested: () -> Void = {}
    var retryRequested: () -> Void = {}

    private let accessibilityReader = AXAccessibilityReader()
    private lazy var assembly = SessionAssembly(
        screen: ScreenCaptureKitSource(), accessibility: accessibilityReader,
        input: CGEventInputDriver(beforeVolumeKey: { [listeningVolume] in await listeningVolume.giveBackNow() }),
        applications: WorkspaceApplicationController(),
        microphone: microphone, speakers: EngineAudioOutput(), overlay: HumanOverlay(base: HeldSpeechOverlay(base: overlay,
            answerTakesThePlace: { [weak self] in self?.invocation?.answerTakesThePlace() ?? false },
            absorb: { [weak self] state, detail in self?.invocation?.absorbSessionState(state, detail: detail) ?? false })),
        pointerOverlay: overlay,
        installedApplications: installedApplications,
        acceptsInput: { [weak overlay] event, point in
            overlay?.shouldInterrupt(for: event, mouseDown: point) ?? true
        },
        mayOpenStopMicrophone: Self.stopMicrophoneRule(recorded: recordedMicrophone))

    /// A recording needs no permission for the stop-only microphone; the device asks the system as usual.
    private static func stopMicrophoneRule(recorded: Bool) -> (@Sendable () -> Bool)? {
        guard recorded else { return nil }
        return { true }
    }

    private(set) lazy var model = makeModel()

    private func makeModel() -> ShellModel {
        let model = ShellModel(
            permissions: permissions, hardware: MacHardwareProfileProvider(), secrets: secretStore,
            transport: httpTransport, factories: Self.factories, shortcut: shortcut,
            realtimeShortcut: realtimeShortcut,
            runDemo: { [weak self] command in
                guard let self else { return .actionDidNotRun }
                _ = await self.run(.calculator(command))
                return self.calculatorResult
            },
            onMute: { [weak self] muted in
                if let current = self?.session { Task { await current.setSilentMode(muted) } }
                if let realtime = self?.minicpmSession { Task { await realtime.setMuted(muted) } }
            })
        // Read then, so the first "abre o X" finds the sites the person visits. In the background.
        model.setupFinished = { BrowserHistorySites.shared.setupFinished() }
        model.spokenTest.closePill = { [weak self] in
            guard let self, practice else { return }
            invocation?.cancel()
        }
        // A source of its own: waiting for the answer to the question of macOS holds up no other picture.
        model.firstPicture = {
            _ = try? await ScreenCaptureKitSource().capture(CaptureConfiguration(
                maxDimension: 64, format: .png, idleFPS: 1, activeFPS: 1, changeThreshold: 0,
                excludeOwnWindows: true, showsCursor: false))
        }
        model.reduceNoiseChanged = { [weak self] in self?.prepareMicrophoneAgain() }
        return model
    }

    /// "Reduzir ruído" changed: the engine kept for the next press is replaced now. One change after another, each with
    /// the choice saved by then, so the last one always wins.
    private func prepareMicrophoneAgain() {
        let previous = microphonePreparation
        microphonePreparation = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let reduceNoise = VoiceInputSettings.load().reduceNoise
            // Off always: what it lets go of lowers the microphone of the other apps.
            guard !reduceNoise || usesVoice else { return }
            await (microphone as? EngineAudioInput)?.prepare(voiceProcessing: reduceNoise)
        }
    }

    /// The setup is over and the person chose a voice.
    private var usesVoice: Bool {
        model.ready && model.state.currentStep == .completed && model.state.selectedSpeechEngine != nil
            && !model.state.skippedSteps.contains(.voice)
    }

    private(set) lazy var setup = ShellWindow(model: model, onboarding: true)
    private(set) lazy var settings = ShellWindow(model: model, onboarding: false)

    init(stateChanged: @escaping @MainActor (AgentState) -> Void,
         activated: @escaping @MainActor () -> Void,
         secrets: any SecretStore = KeychainSecretStore(),
         transport: any HTTPTransport = URLSessionTransport(),
         usesTestKeys: Bool = false,
         recording: (any AudioInput)? = nil) {
        self.microphone = recording ?? EngineAudioInput(filtersMusic: true)
        self.recordedMicrophone = recording != nil
        self.stateChanged = stateChanged
        self.activated = activated
        self.secretStore = secrets
        self.httpTransport = transport
        self.usesTestKeys = usesTestKeys
    }

    /// The session journal's sanitized entries, oldest first.
    func journalEntries() async -> [JournalEntry] { await assembly.journal.entries() }

    var invoking: Bool { invocation?.isActive == true || invocationPreparing || invocationGate.isPreparing || minicpmLive }

    /// Pressing opens the pill listening; releasing sends the speech, or turns the pill into the typing field
    /// when it was only a tap. A press that cannot hold (no voice, onboarding, a run or a pill already going)
    /// keeps the old meaning: its release runs `activated`, the menu's "Ativar escuta".
    private func shortcutPhase(_ phase: ShortcutPhase) {
        let now = ContinuousClock.now
        switch phase {
        // Nothing of the voice test runs, not even what is said with the keys down. A request already going keeps its shortcut.
        case .pressed where !hold.isHolding && !invoking && !running && !overlay.isAsking && model.wake.takesTheShortcut():
            ShortcutTrace.log("shortcut pressed in the voice test")
            hold.pressedForNothing()
        case .pressed:
            let voice = model.state.selectedSpeechEngine != nil && !model.state.skippedSteps.contains(.voice)
            let practises = model.spokenTest.takesTheShortcut
            let configured = voiceTest != nil || practises || (model.ready && model.state.currentStep == .completed)
            let overTyping = invocation?.isActive == true && invocationModel.listensInstead && !opening.replacesTyping
            let canHold = configured && voice && !running && (!invoking || overTyping)
            let canAnswer = configured && voice && overlay.isAsking && session != nil
            switch hold.press(at: now, canHold: canHold, tapCloses: overTyping, canAnswer: canAnswer, requestWaits: invocation?.isWaitingForWords == true,
                              answerWaits: answering?.isBecomingWords == true) {
            case .open:
                ShortcutTrace.log("hold pressed: opening the pill listening overTyping=\(overTyping)")
                if overTyping {
                    listenInsteadOfTyping(holdToTalk: true)
                } else {
                    toggleInvocation(holdToTalk: true, practice: practises, singleShot: !practises)
                }
            case .answer:
                ShortcutTrace.log("hold pressed: answering the question")
                beginAnswer()
            default: invocation?.pressedWhileWaiting()
            }
        case .released:
            listeningVolume.listeningEnded()
            let heldFor = hold.heldFor(at: now)
            let action = hold.release(at: now)
            if let heldFor {
                let milliseconds = heldFor.components.seconds * 1000 + heldFor.components.attoseconds / 1_000_000_000_000_000
                ShortcutTrace.log("hold released after \(milliseconds) ms (tap limit \(ShortcutHold.tapLimit))")
                // Now, even with the pill still getting ready: what is said from here on is not for it.
                // An answer that never got to listen leaves the one before it as it was.
                if answering?.isWaiting != true { assembly.tail.endAtTheRelease() }
                if practice { model.spokenTest.released(after: heldFor) }
            }
            switch action {
            case .passThrough:
                answering?.drop()
                // On the page of the spoken test the plain action has nothing to open.
                if !model.spokenTest.isOn { activated() }
            case let .end(release): invocation.map { endHold(of: $0, release) }
            case .endAnswer: answering?.release()
            case .dropAnswer: answering?.drop()
            // A tap over the typing field: it closes.
            case .cancel: invocation?.cancel()
            case .none, .open, .answer: break
            }
        case .cancelled:
            listeningVolume.listeningEnded()
            switch hold.cancel() {
            case .cancel:
                ShortcutTrace.log("hold cancelled: another key joined the shortcut")
                invocation?.cancel()
            case .dropAnswer:
                ShortcutTrace.log("answer dropped: another key joined the shortcut")
                answering?.drop()
            default: break
            }
        }
    }

    /// A tap opens the typing field, except in the spoken test: the page says to hold.
    private func endHold(of controller: InvocationPanelController, _ release: ShortcutHold.Release) {
        if practice, release == .tap { controller.cancel() } else { controller.endHold(release) }
    }

    /// The shortcut went down over a question: the microphone opens for its answer and nothing is cancelled.
    private func beginAnswer() {
        guard let session else { return }
        invocation?.answerBegan()
        lowerTheSound(after: ShortcutHold.tapLimit)
        let previous = answering
        // Otherwise the one before still listens to its own words.
        if previous?.isBecomingWords != true { assembly.tail.beginAtThePress() }
        answersBegun += 1
        let number = answersBegun
        let answer = HeldAnswer(session: session, voice: { [model, assembly] in
            await assembly.makeAnswerVoice(speech: try await model.voiceProviders().0)
        }, opensLate: { [tail = assembly.tail] in tail.beginAtThePress() },
                                show: { [weak self] in self?.overlay.showAnswerWords($0) },
                                ended: { [weak self] in self?.answerEnded($0, number: number) })
        answering = answer
        answer.begin(after: previous)
    }

    private func answerEnded(_ ending: HeldAnswer.Ending, number: Int) {
        // Another press took its place already: the microphone is that one's.
        if number == answersBegun {
            listeningVolume.listeningEnded()
            answering = nil
            invocation?.answerEnded()
        }
        switch ending {
        case .taken, .dropped: break
        case let .request(transcript):
            if invocation?.takeOver(with: transcript) == true { return }
            opening.onceIdle { [weak self] in self?.toggleInvocation(said: transcript.text) }
        case .expired:
            opening.onceIdle { [weak self] in
                Task { await self?.overlay.show(state: .interrupted, detail: SpokenMessages.questionExpired()) }
            }
        }
    }

    /// The shortcut as the pill writes it; nil when holding it would not listen.
    private var answerShortcut: String? {
        guard model.state.selectedSpeechEngine != nil, !model.state.skippedSteps.contains(.voice) else { return nil }
        return shortcut.writtenValue
    }

    /// The person speaks now, or in `delay` if the shortcut is still down then. Not with a recording for a microphone:
    /// nobody speaks.
    private func lowerTheSound(after delay: Duration = .zero) {
        guard !recordedMicrophone else { return }
        listeningVolume.listeningBegan(after: delay)
    }

    /// Gives back a volume the app left low when it crashed.
    func recoverVolume() { listeningVolume.recover() }

    /// The app is quitting.
    func giveVolumeBack() { listeningVolume.giveBackBeforeQuitting() }

    // MARK: - Wake by voice

    /// "Versailles abriu notas" calls when there is an app called so.
    private var isAnOrderHeardWrong: @Sendable (String) -> Bool {
        { [installedApplications] in
            RoutingServices(registry: ProviderRegistry(), applications: installedApplications).fastPath.isAnOrderHeardWrong($0)
        }
    }

    /// What follows a name that only the sound had.
    private var isDoneAtOnce: @Sendable (String) -> Bool {
        { [installedApplications] in
            let local = RoutingServices(registry: ProviderRegistry(), applications: installedApplications).fastPath
            return HeardVoice.actsAtOnce($0, calledByName: true, fastPath: local, locale: WakeSettings.recognizerLocale())
        }
    }

    /// The start of what the request's microphone hears, when it is a call nobody wrote the request of.
    private func unwrittenCall(_ call: WakeActivation?) -> UnwrittenCall {
        let names = WakePhraseDetector(settings: .load(), isOrder: isAnOrderHeardWrong), isDoneAtOnce = isDoneAtOnce
        var withoutTheName: (@Sendable (Transcript) -> String?)?
        if let call, call.isByTheSound {
            withoutTheName = {
                NameInTheSound.request(in: $0.text, score: call.nameScore, wordTimes: $0.wordTimes, voiceBegan: call.voiceBegan, actsAtOnce: isDoneAtOnce)
            }
        }
        return UnwrittenCall(names: names, isInTheSound: { [tail = assembly.tail] in tail.gaveTheCall }, requestWithoutTheName: withoutTheName)
    }

    /// Starts obeying "Acionar pela voz". With it off this only leaves the object that waits for the switch.
    func startWake() {
        conversationEnd.start()
        guard wake == nil else { return }
        let test = voiceTest, room = test?.room
        let controller = WakeController(status: model.wake, environment: .init(
            makeAudio: { [tail = assembly.tail] in
                room.map { WakeEngineAudioSource(room: $0, tail: tail) } ?? WakeEngineAudioSource(tail: tail)
            },
            unavailability: { await AppleWakeRecognizer.unavailability(locale: $0, opensMicrophone: room == nil) },
            // The level arrives with every buffer of the request's microphone, and only with it open.
            requestMicrophoneOpened: { [microphone] in for await _ in microphone.level { return } },
            assistantIsSpeaking: { [speakers = assembly.speakers] in await speakers.isPlaying },
            soundPlaying: { CoreAudioPlaybackProbe.anotherProcessIsAudible() },
            isOrder: isAnOrderHeardWrong,
            actsAtOnce: isDoneAtOnce,
            nameSound: SoundOfTheName.inTheApp(),
            closesMicrophoneFirst: UserDefaults.standard.bool(forKey: WakeController.closesMicrophoneFirstKey),
            tail: assembly.tail,
            knownVoiceLevel: { MicrophoneVoiceMemory().level }), presence: wakePresence)
        controller.open = { [weak self] in
            let opened = self?.openForVoice($0) ?? false
            test?.called?($0, opened)
            return opened
        }
        if let refused = test?.refused {
            controller.transcripts = TranscriptDebugLog(handingOver: { refused($1, $2 ?? $0.rawValue) })
        }
        controller.isForTheAssistant = { [installedApplications, recent = assembly.recentRequest] request, playing in
            let local = RoutingServices(registry: ProviderRegistry(), applications: installedApplications).fastPath
            return recent.accepts {
                HeardVoice.isForTheAssistant(request, fastPath: local, locale: WakeSettings.recognizerLocale(),
                                             soundPlaying: playing, lastActionLine: $0, conversation: recent.conversation,
                                             question: recent.question())
            }
        }
        controller.isNamedInFront = { [accessibility = assembly.accessibility] in await NamedInFront.isNamed($0, by: accessibility) }
        controller.passesWhenNobodyCanTell = { [installedApplications] in
            let local = RoutingServices(registry: ProviderRegistry(), applications: installedApplications).fastPath
            return HeardVoice.opensOrClosesByName($0, fastPath: local, locale: WakeSettings.recognizerLocale())
        }
        controller.measure = { await VoiceInTheRoom.measure(inTheWindow: $0) }
        controller.measureBySound = { VoiceInTheRoom.measureBySound(inTheWindow: $0) }
        // Measured: only the local model writes the whole request then. Apple's writes half of it, and half a request done is
        // worse than one said again.
        controller.hearsCallsAgain = { [weak self] in self?.model.state.selectedSpeechEngine == .parakeetLocal }
        controller.secondReader = SecondReader(
            prepare: { [weak model] in await model?.prewarmVoice() }, read: { [weak model] in await model?.readAgain($0) },
            measure: { [weak model] in await model?.measureAgain($0) },
            actsAtOnce: { [installedApplications, recent = assembly.recentRequest] request, calledByName in
                let local = RoutingServices(registry: ProviderRegistry(), applications: installedApplications).fastPath
                return recent.accepts {
                    HeardVoice.actsAtOnce(request, calledByName: calledByName, fastPath: local,
                                          locale: WakeSettings.recognizerLocale(), lastActionLine: $0)
                }
            })
        controller.callBegan = { [weak self] in
            // Not when the pill does not open: the setup, or another request running.
            if self?.mayOpenForVoice == true { self?.prepareApplicationInFront() }
        }
        controller.callHeard = { [weak self] in self?.earlyCall.hear($0) }
        controller.callLevel = { [weak self] in self?.earlyCall.level($0) }
        controller.callEnded = { [weak self] in self?.earlyCall.end() }
        controller.rested = { [weak self] in self?.settled() }
        controller.personLeft = { [weak self] in
            // Called by voice and still listening: nobody is there to finish the sentence.
            guard let self, calledByVoice, !requestMade else { return }
            invocation?.cancel()
        }
        controller.windowChanged = { [weak self] until in
            // Listening without the name, the music must never count as the person.
            if room == nil { WakeEngineAudioSource.openWindowChanged(isOpen: until != nil) }
            guard let self else { return }
            // It also closes for each request, which may go on with the one before; only its end takes that away.
            if until == nil, let windowEnds, windowEnds <= .now { assembly.recentRequest.forgetLine() }
            windowEnds = until
            guard let until else {
                openMicrophone.hide()
                settled()
                return
            }
            // 主任务/实时会话/状态浮窗活跃期间绝不叠出第二个「请讲」语音窗口，保持单浮窗清爽体验。
            if overlay.isPresenting || invoking || running || minicpmLive || session != nil {
                openMicrophone.hide()
                wake?.endWindow()
                return
            }
            openMicrophone.windowOpened(until: until, total: WakeSettings.load().followUpSeconds, overlay: overlay,
                                        window: invocationWindow)
        }
        overlay.dismissed = { [weak self] in
            self?.openMicrophone.pillDismissed()
            self?.invocation?.answerLeft()
            // 回答卡片/提示条阅读计时到期自动淡出也会触发 dismissed，绝不能因此误杀运行中的实时会话；
            // 用户主动结束已由停止按钮、快捷键与 60 秒空闲挂断显式处理。若实时会话仍在线，自动恢复常驻监听胶囊。
            if let self, self.minicpmLive, !self.minicpmUserStopped, !self.minicpmReconnecting,
               !self.invocationPreparing, self.minicpmSession != nil {
                let paused = self.isMiniCPMPausedByTakeover
                let badge = paused
                    ? appText("MiniCPM-o 5.5 · Pausado (você assumiu o controle)",
                              "MiniCPM-o 5.5 · Paused (user takeover)",
                              chinese: "MiniCPM-o 5.5 · 已接管暂停")
                    : appText("MiniCPM-o 5.5 · Ouvindo ao vivo",
                              "MiniCPM-o 5.5 · Live listening",
                              chinese: "MiniCPM-o 5.5 · 实时聆听中")
                Task { @MainActor [weak self] in
                    guard let self, self.minicpmLive, !self.minicpmUserStopped, !self.minicpmReconnecting else { return }
                    await self.assembly.overlay.show(state: .listening, detail: badge)
                }
            }
            self?.settled()
        }
        wake = controller
        FailureReportingModel.shared.voice = { [weak controller] in await controller?.report() }
        controller.apply(room == nil ? .load() : .load().listeningForThisRun())
    }

    /// The app is in front again, perhaps back from System Settings with a new permission.
    func refreshWake() { wake?.refresh() }

    func stopWake() { wake?.shutdown() }

    /// Nothing asked, answered, listened to or on the pill: the app may leave, or say something of its own.
    var isFree: Bool {
        !running && !invoking && answering == nil && session == nil && !overlay.isPresenting && !openMicrophone.isVisible
            && invocationModel.phase == .hidden && wake?.requestRunning != true
    }

    /// Something ended; what waits for a free moment looks again, once this turn is over.
    var becameFree: () -> Void = {}
    func settled() {
        Task { [weak self] in
            guard let self, isFree, await wake?.isBusy != true, isFree else { return }
            // Its own end comes back here, for whoever else waits.
            if saysItIsNotListening() { return }
            becameFree()
        }
    }

    private func saysItIsNotListening() -> Bool {
        guard let reason = notListening.reason(model.wake.unavailability, isSolvingItself: model.wake.downloadProgress != nil),
              overlay.showNotice(WakeSettingsText.notListeningTitle(), WakeSettingsText.notListeningDetail(reason)) else { return false }
        notListening.wasSaid(reason)
        return true
    }

    private var mayOpenForVoice: Bool {
        // A test by recording does not depend on the setup, here as with the shortcut.
        model.ready && (voiceTest != nil || model.state.currentStep == .completed) && !running && !invoking && acceptsVoiceCalls()
    }

    private func openForVoice(_ activation: WakeActivation) -> Bool {
        guard !earlyCall.refuses(activation), mayOpenForVoice else { return false }
        model.notice = nil
        toggleInvocation(wake: activation)
        return true
    }

    /// `said`: a request already heard with the shortcut held; no microphone opens for it.
    /// `practice`: the setup's spoken test. The same pill, microphone and voice, and only Calculator can open.
    /// `singleShot`: 主快捷键唤起的单次任务——执行完即彻底结束，不进入实时对话也不自动打开追问窗口。
    func toggleInvocation(textOnly: Bool = false, holdToTalk: Bool = false, wake activation: WakeActivation? = nil,
                          said: String? = nil, practice: Bool = false, singleShot: Bool = false) {
        // 开始新指令/打开输入框时立即收起唤醒追问小窗，防止同时出现两个浮窗。
        openMicrophone.hide()
        wake?.endWindow()
        if minicpmLive || minicpmReconnecting {
            ShortcutTrace.log("minicpm: main shortcut pressed while realtime live; stopping realtime first")
            Task { await stopMiniCPM(userInitiated: true) }
            if holdToTalk { hold.closed() }
            return
        }
        if let invocation, invocation.isActive {
            ShortcutTrace.log("invocation: shortcut while open, closing")
            invocation.shortcutPressed()
            return
        }
        guard !running, !invocationPreparing else {
            ShortcutTrace.log("invocation ignored: another run is in progress")
            if holdToTalk { hold.closed() }
            return
        }
        guard let ticket = invocationGate.begin() else {
            ShortcutTrace.log("invocation ignored: still preparing the previous one")
            if holdToTalk { hold.closed() }
            return
        }
        singleShotShortcut = singleShot || (activation == nil && !practice)
        opening.begins(held: holdToTalk)
        let voiceSkipped = textOnly || model.state.selectedSpeechEngine == nil || model.state.skippedSteps.contains(.voice)
        // Called by voice with the request already said: its words are here and no microphone opens.
        let heard = activation?.request ?? said
        let opensMicrophone = !voiceSkipped && heard == nil
        earlyCall.take()
        wake?.requestStarted(opensMicrophone: opensMicrophone)
        calledByVoice = activation != nil
        requestMade = false
        self.practice = practice
        if practice { model.spokenTest.pressed() }
        invocationModel.offerTalk(hint: TalkHint.line(shortcut: answerShortcut), learned: { TalkHint.learned() },
                                  talk: usesVoice ? { [weak self] in self?.listenInsteadOfTyping() } : nil)
        invocationWindow.isWaitingForWords = { [weak self] in self?.invocation?.isWaitingForWords == true }
        invocationWindow.keyboardMoved = { [weak self] in self?.invocation?.keyboardMoved() }
        dismissFailure()
        Task { [applicationsMonitor] in await applicationsMonitor.refresh() }
        ShortcutTrace.log("invocation preparing voice=\(!voiceSkipped) hold=\(holdToTalk) wake=\(activation != nil)")
        // Called over sound, the pill was not there from the name on.
        if activation != nil, !practice, !invocationModel.isEarlyCall { prepareApplicationInFront() }
        // Load the recognizer in parallel with the checks below and the person speaking.
        if opensMicrophone { voicePrewarm = Task { [model] in await model.prewarmVoice() } }
        // And the microphone: the person speaks with the key, not with the pill.
        // It is shared by every session. With none open, a capture still running is an orphan, and it would make every new
        // start fail with "already started": close it.
        let orphanClosing = Task { [listening = assembly.listening, closes = opensMicrophone && session == nil] in
            if closes { await listening.closeOrphan() }
        }
        // Not with a recording that starts with this opening: it would play before the pill is there.
        if opensMicrophone, !recordedMicrophone || voiceTest?.room != nil {
            microphoneAhead = Task { [assembly] in
                await orphanClosing.value
                await assembly.openMicrophoneAhead()
            }
        }
        // Not for "Ativar escuta": it stays open between requests, with nobody speaking most of the time.
        if opensMicrophone, holdToTalk || activation != nil { lowerTheSound(after: holdToTalk ? ShortcutHold.tapLimit : .zero) }
        // The connections to the models open now too: neither the microphone nor the pill waits for them.
        let preparedRouter = PressedRouter.prepare { [self] in practice ? await makePracticeRouter() : await makeRouter() }
        Task { [self] in
            var currentToStop: SessionCoordinator?
            var opened = false
            defer {
                // Never opened, and no newer press took over: the wake listening comes back, and the sound too.
                if !opened, invocationGate.isCurrent(ticket) {
                    wake?.requestEnded(madeRequest: false)
                    listeningVolume.listeningEnded()
                    closeMicrophoneAhead()
                    if practice { model.spokenTest.closed() }
                }
                if invocationGate.isCurrent(ticket) { earlyCall.openingEnded() }
                invocationGate.finish(ticket)
                if let currentToStop {
                    // Never opened: a hold waiting for it is over.
                    if holdToTalk { hold.closed() }
                    Task { await currentToStop.stop() }
                }
            }
            // A recording needs no microphone permission: none is read.
            if voiceTest == nil, let missing = await model.missingPermission(voice: opensMicrophone) {
                ShortcutTrace.log("invocation stopped: permissions missing permission=\(missing.rawValue)", level: .warning)
                if holdToTalk { hold.closed() }
                if opensMicrophone { voiceNotNeeded("permission") }
                showFailure(VoiceProblem.permissionMissing(missing).message(), ticket: ticket)
                return
            }
            do {
                await orphanClosing.value
                let events = EventBus()
                let router = await preparedRouter.value
                let speech: any SpeechToTextProvider
                let synthesis: (any TextToSpeechProvider)?
                if voiceSkipped {
                    speech = AppleSpeechProvider()
                    synthesis = nil
                } else {
                    (speech, synthesis) = try await model.voiceProviders()
                }
                // A call by name has its own second hearing, and the spoken test shows what the chosen voice hears.
                let secondHearing = HeldSecondHearing()
                var listener: (any SpeechToTextProvider)?
                if !voiceSkipped, !practice, activation == nil, heard == nil, model.state.selectedSpeechEngine == .parakeetLocal,
                   let invoked = router as? InvocationFastPathProviding {
                    let told = voiceTest?.heardTwice
                    listener = secondHearing.behind(speech, fastPath: invoked.invocationFastPath,
                                                    line: { [recent = assembly.recentRequest] in recent.line() },
                                                    decided: { outcome in Task { @MainActor in told?(outcome) } })
                }
                let current = try assembly.makeSession(
                    router: router, speech: speech, listener: listener,
                    synthesis: synthesis ?? AppleTextToSpeechProvider(), silent: model.silent || voiceTest != nil,
                    events: events, answerShortcut: answerShortcut)
                currentToStop = current
                if let voiceTest { await observe(current, events: events, for: voiceTest) }
                guard let pipeline = await current.invocationVoicePipeline else {
                    ShortcutTrace.log("invocation stopped: session has no voice pipeline", level: .error)
                    showFailure(appText("Não foi possível preparar a escuta.", "Couldn't get listening ready.", chinese: "无法准备语音监听。"), ticket: ticket)
                    return
                }
                if let activation { await pipeline.expectVoice(like: activation.voiceLevel) }
                let voice: any InvocationVoiceControlling
                if let heard {
                    voice = HeardVoice(request: heard, origin: activation?.origin ?? .shortcut, locale: WakeSettings.recognizerLocale(),
                                       soundWhileSaid: activation?.soundWhileSaid, isJudgedRequest: activation?.isJudgedRequest ?? false,
                                       measured: activation?.measured)
                } else {
                    // The panel opened because the person called: what it hears is a request, not side conversation.
                    // Called only by the sound of the name, it has the authority of the open window.
                    let isByTheSound = activation?.isByTheSound == true
                    let origin: RequestOrigin = activation == nil ? .shortcut : isByTheSound ? .openMicrophone : .wakePhrase
                    let call = activation?.isUnfinished == true ? unwrittenCall(activation) : nil
                    voice = CalledVoice(await InvocationVoiceAdapter(pipeline: pipeline), origin: origin,
                                        soundPlaying: activation == nil ? nil : { @Sendable in CoreAudioPlaybackProbe.anotherProcessIsAudible() },
                                        soundBefore: activation?.soundWhileSaid, measure: { await VoiceInTheRoom.measure($0) },
                                        call: call, isJudged: isByTheSound)
                }
                let watched = practice ? model.spokenTest.following(voice) : voiceTest?.voice?(voice) ?? voice
                // Called by voice, the person's hands are elsewhere: the pill does not take the keyboard.
                let spoken = (activation != nil || said != nil) && !voiceSkipped
                let coordinator: any InvocationTurnCoordinating = practice
                    ? practiceCoordinator(for: current) : InvocationCoordinatorAdapter(session: current)
                let controller = InvocationPanelController(
                    model: invocationModel,
                    voice: watched,
                    coordinator: coordinator,
                    // The page says what went wrong, and the shortcut must be free for the next try.
                    failureHold: practice ? .zero : .seconds(3),
                    present: { [weak self] in self?.showPill(focus: !spoken) },
                    dismiss: { [weak self] in
                        self?.listeningVolume.listeningEnded()
                        self?.opening.pillClosed()
                        self?.invocationWindow.hide()
                        if practice { self?.model.spokenTest.closed() }
                        Task { await self?.finishInvocation(current) }
                    },
                    announce: { if practice { return }; NSAccessibility.post(element: NSApp as Any,
                        notification: .announcementRequested,
                        userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue]) },
                    onFailure: { [weak self] in
                        self?.listeningVolume.listeningEnded()
                        if practice { self?.model.spokenTest.failed() } else { self?.model.notice = $0 }
                        self?.voiceTest?.failure?($0)
                    },
                    // The words are complete and the request is about to run.
                    releaseFocus: { [weak self] in
                        self?.listeningVolume.listeningEnded()
                        self?.overlay.takesOverListening()
                        await self?.invocationWindow.releaseFocus()
                        await self?.voiceTest?.restoreFront?()
                    },
                    presentForVoice: { [weak self] in self?.showPill(focus: false) },
                    focusForTyping: { [weak self] in self?.invocationWindow.focusForTyping() },
                    hasKeyboardFocus: { [weak self] in self?.invocationWindow.hasKeyboard == true },
                    sessionPillYields: { [weak self] in self?.overlay.yieldToTypingField() },
                    hideForAnswer: { [weak self] in self?.invocationWindow.hide() },
                    voiceNotNeeded: { [weak self] reason in self?.voiceNotNeeded(reason) },
                    microphoneCircumstances: { MicrophoneCircumstances.current() })
                secondHearing.panel = controller
                // Live speech acts while the shortcut is held, and there is no key to release here.
                if practice {
                    controller.configureListeningOnly(fastPath: localFastPath)
                } else if activation == nil, said == nil, let invoked = router as? InvocationFastPathProviding {
                    let recent = assembly.recentRequest
                    controller.configureLiveSpeech(fastPath: invoked.invocationFastPath, applicationNames: { [installedApplications] in
                        installedApplications.snapshot().map(\.displayName)
                    }, recentLine: { recent.line() })
                    // "Ativar escuta" asks to be listened to until told otherwise, whatever the open window after
                    // a call by name is set to. A held shortcut never becomes a conversation.
                    invocationWindow.isConversing = { [weak self] in self?.invocation?.isConversing == true }
                    let settings = WakeSettings.load(), names = WakePhraseDetector(settings: settings, isOrder: isAnOrderHeardWrong)
                    // The first reading connects to the audio server: done now, away from the main thread.
                    Task.detached(priority: .userInitiated) { _ = CoreAudioPlaybackProbe.anotherProcessIsAudible() }
                    controller.configureConversation(
                        window: max(settings.listeningDuration, .seconds(35)), soundPlaying: { CoreAudioPlaybackProbe.anotherProcessIsAudible() },
                        isRequest: { words, playing in
                            recent.accepts {
                                HeardVoice.isForTheConversation(words, fastPath: invoked.invocationFastPath,
                                                                locale: WakeSettings.recognizerLocale(), soundPlaying: playing,
                                                                names: names, lastActionLine: $0,
                                                                conversation: recent.conversation, question: recent.question())
                            }
                        },
                        hintOverSound: {
                            HeardVoice.hintOverSound(for: $0, fastPath: invoked.invocationFastPath,
                                                     locale: WakeSettings.recognizerLocale(), phrases: settings.phrases,
                                                     lastActionLine: recent.line())
                        },
                        saidByName: { names.wordsAfterTheName(in: $0) },
                        passesWhenNobodyCanTell: {
                            HeardVoice.opensOrClosesByName($0, fastPath: invoked.invocationFastPath,
                                                           locale: WakeSettings.recognizerLocale(), lastActionLine: recent.line())
                        },
                        measure: { await VoiceInTheRoom.measure($0) },
                        measureBySound: { VoiceInTheRoom.measureBySound($0) })
                }
                if practice { await current.start(monitorVoice: false) } else { await controller.prepareVoice() }
                let stream = await events.subscribe()
                guard !practice || model.spokenTest.isOn, invocationGate.isCurrent(ticket), invocation?.isActive != true, !earlyCall.wasClosed else {
                    ShortcutTrace.log("invocation discarded: preparation was abandoned", level: .warning)
                    return
                }
                invocation = controller
                session = current
                currentToStop = nil
                opened = true
                invocationWatcher?.cancel()
                invocationWatcher = Task { [weak self] in
                    for await event in stream {
                        if case let .stateChanged(state) = event {
                            ShortcutTrace.log("session state=\(state.rawValue)")
                            self?.stateChanged(state)
                            if state == .thinking || state == .acting { self?.requestMade = true }
                            if state == .error || (state == .idle && self?.invocation?.isActive != true) { break }
                        } else if case let .stepProposed(step) = event {
                            // When each action starts, to measure the gap between visible actions.
                            // The verb only, never its text.
                            let verb = (try? step.action.line)?.split(separator: " ").first.map(String.init) ?? "?"
                            ShortcutTrace.log("step start action=\(verb) origin=\(step.loggedOrigin)")
                        } else if case let .failure(error) = event {
                            ShortcutTrace.log("session failure kind=\(TextModelCallReport.kind(of: error))", level: .warning)
                        } else if case let .stepFinished(step, outcome) = event, case let .failed(reason) = outcome {
                            // Why a step failed, so a refused click can be told from a changed window. Only the
                            // verb of the action (never its text) and the executor's own wording, which names
                            // element ids and attributes, not what is on the screen.
                            let verb = (try? step.action.line)?.split(separator: " ").first.map(String.init) ?? "?"
                            ShortcutTrace.log("step failed action=\(verb) origin=\(step.loggedOrigin) reason=\(reason.prefix(200))",
                                              level: .warning)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    await self?.finishInvocation(current)
                }
                // The pill remembers the app in front when it opens: the test's app, not Versailles.
                await voiceTest?.restoreFront?()
                controller.open(mode: spoken ? .voiceOnly : .unified,
                                voiceSkippedInOnboarding: voiceSkipped && heard == nil, hold: holdToTalk,
                                words: activation != nil && invocationModel.isEarlyCall ? activation?.request : nil)
                if holdToTalk {
                    // The keys may have come up (or another key joined) while the pill was being prepared.
                    switch hold.opened() {
                    case let .end(release): endHold(of: controller, release)
                    case .cancel: controller.cancel()
                    case .none, .open, .passThrough, .answer, .endAnswer, .dropAnswer: break
                    }
                }
            } catch {
                ShortcutTrace.log("invocation preparation failed: \(ShortcutTrace.describe(error))", level: .error)
                if holdToTalk { hold.closed() }
                showFailure(VoiceProblem.describing(error).message(), ticket: ticket)
            }
        }
    }

    /// The microphone of the typing field, or the shortcut held over it: what each does with no field open, once this one is
    /// gone. The app that was in front has the front back first, or the next pill would take Versailles for it.
    private func listenInsteadOfTyping(holdToTalk: Bool = false) {
        guard invocation?.isActive == true, !opening.replacesTyping else { return }
        ShortcutTrace.log("typing field: listening instead hold=\(holdToTalk)")
        opening.replaceTyping(
            held: holdToTalk,
            hasText: { [invocationModel] in !invocationModel.draft.isEmpty },
            releaseFocus: { [weak self] in await self?.invocationWindow.releaseFocus() },
            typeAgain: { [weak self] in self?.showPill(focus: true) },
            listen: { [weak self] in self?.toggleInvocation(holdToTalk: holdToTalk) })
    }

    /// The request will read what is in front, and a browser nobody has read yet takes 2 s to show its whole page.
    /// Beside everything: neither the pill nor the voice waits for it.
    private func prepareApplicationInFront() {
        Task.detached(priority: .userInitiated) { [accessibilityReader] in await accessibilityReader.prepareApplicationInFront() }
    }

    private func showPill(focus: Bool) {
        if focus, !practice { prepareApplicationInFront() }
        overlay.answerStepsAside()
        invocationWindow.show(
            focus: focus,
            onKey: { [weak self] in self?.invocation?.keyPressed() },
            onCancel: { [weak self] in self?.invocation?.cancel() })
    }

    /// The press will not become speech (a tap that types, a microphone that is not there, a missing permission):
    /// its recognizer preparation stops and Parakeet gives back what it loaded, instead of keeping it for 60 s.
    private func voiceNotNeeded(_ reason: String) {
        voicePrewarm?.cancel()
        voicePrewarm = nil
        wake?.requestMicrophoneNotNeeded()
        closeMicrophoneAhead()
        Task { [model] in await model.voiceNotNeeded(reason: reason) }
    }

    private func closeMicrophoneAhead() {
        Task { [listening = assembly.listening, opening = microphoneAhead] in
            await opening?.value
            await listening.closeIfUnused()
        }
        microphoneAhead = nil
    }

    /// Writes an error in the pill for a moment when no invocation could be opened, and keeps it for Settings.
    private func showFailure(_ message: String, ticket: InvocationGate.Ticket) {
        if practice { return model.spokenTest.couldNotListen(message) }
        model.notice = message
        voiceTest?.failure?(message)
        guard invocationGate.isCurrent(ticket), invocation?.isActive != true else { return }
        invocationWindow.showFailure(message, calledByVoice: calledByVoice) { [weak self] in self?.dismissFailure() }
        failureDismissal?.cancel()
        failureDismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.dismissFailure()
        }
    }

    private func dismissFailure() {
        failureDismissal?.cancel()
        failureDismissal = nil
        guard invocation?.isActive != true, invocationModel.phase == .failed else { return }
        invocationModel.clearFailure()
        invocationWindow.hide()
        openMicrophone.pillDismissed()
        settled()
    }

    // MARK: The setup's spoken test

    private var localFastPath: FastPathEngine {
        RoutingServices(registry: ProviderRegistry(), applications: installedApplications).fastPath
    }

    /// No provider at all: nothing in the test can reach a model or the network to decide.
    private func makePracticeRouter() async -> any TurnRouter {
        await RoutingServices(registry: ProviderRegistry(), applications: installedApplications).makeRouter()
    }

    private func practiceCoordinator(for session: SessionCoordinator) -> any InvocationTurnCoordinating {
        let command = OnboardingStrings.demoCommand(locale: model.state.locale)
        return model.spokenTest.coordinator(
            fastPath: localFastPath, applications: installedApplications,
            open: { [assembly] in await assembly.runCalculatorResult(using: session, command: command) },
            interrupt: { await session.interrupt(source: $0) })
    }

    private func makeRouter() async -> any TurnRouter {
        if let registry = voiceTest?.registry {
            return await RoutingServices(registry: registry, applications: installedApplications).makeRouter()
        }
        if usesTestKeys || ProcessInfo.processInfo.environment["VERSAILLES_AGENT_TEST"] == "1" {
            let selection = await AgentTestProviderConfigSelector.select(
                hasTestKeys: usesTestKeys, onboardingCompleted: model.state.currentStep == .completed,
                secretStore: secretStore)
            lastProviderConfigSource = selection.source
            if selection.source == .testConfig, let configuration = selection.configuration {
                let factory = ProviderFactory(secretStore: secretStore, transport: httpTransport,
                                              platformFactories: Self.factories)
                let registry = await factory.build(configuration: configuration).registry
                return await RoutingServices(registry: registry, applications: installedApplications).makeRouter()
            }
        }
        return await model.routingServices(applications: installedApplications).makeRouter()
    }

    /// Background, low priority, a little after launch so it never competes with startup.
    ///
    /// The microphone first: a press of the shortcut should start listening at once, and with "Reduzir ruído" on
    /// (off by default) turning on the system voice processing took about a second on 20/12/2026 (1.08 s of the
    /// 1.40 s to open the microphone). Preparing it never prompts and never opens the microphone (see
    /// `EngineAudioInput.prepare`).
    func warmSpeechCacheIfNeeded() async {
        try? await Task.sleep(for: .seconds(3))
        if usesVoice {
            await (microphone as? EngineAudioInput)?.prepare(voiceProcessing: VoiceInputSettings.load().reduceNoise)
        }
        try? await Task.sleep(for: .seconds(12))
        await model.warmSpeechCacheIfNeeded()
    }

    /// `firstScan`: the agent test mode sends its request at once, so it waits for the whole first list.
    func startInstalledApplications(firstScan limit: Duration? = nil) async {
        await applicationsMonitor.start()
        installedApplications.setMissHandler { [applicationsMonitor] in
            Task { await applicationsMonitor.refresh() }
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit ?? .seconds(2))
        while clock.now < deadline {
            let waiting = if limit == nil {
                installedApplications.snapshot().isEmpty
            } else {
                await !applicationsMonitor.hasLoaded
            }
            guard waiting else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard limit != nil else { return }
        let loaded = await applicationsMonitor.hasLoaded
        print("Versailles agent test: installed apps \(loaded ? "listed" : "NOT listed in time, going on") "
            + "count=\(installedApplications.snapshot().count)")
    }

    // MARK: - Agent test with a recording

    /// Gets the app ready for a recording. Returns why it cannot run, or `nil`. No microphone or speech
    /// permission is asked or read.
    func prepareRecordingTest(_ hooks: AgentTestHooks) async -> String? {
        if let missing = await model.missingPermission(voice: false) {
            return VoiceProblem.permissionMissing(missing).message()
        }
        guard model.state.selectedSpeechEngine != nil, !model.state.skippedSteps.contains(.voice) else {
            return "no voice is chosen in this app's settings"
        }
        await startInstalledApplications(firstScan: .seconds(10))
        // Loaded before the recording starts, as in an app that has been open for a while.
        await model.prewarmVoice()
        voiceTest = hooks
        return nil
    }

    /// Why the listening for the name cannot run in this test, or nil while it may.
    var recordingTestListeningProblem: String? {
        if WakeSettings.load().phrases.isEmpty { return "no name to be called by in this app's settings" }
        if let reason = model.wake.unavailability { return "the listening for the name cannot run: \(reason.rawValue)" }
        guard wakePresence.isObserving, !wakePresence.isPresent else { return nil }
        let absences = wakePresence.absences.map(\.rawValue).sorted().joined(separator: ", ")
        return "the listening for the name rests while nobody is at the Mac: \(absences)"
    }

    /// Nothing open, and the listening for the name is not on its way to a request nor back from one.
    func recordingTestIsAtRest() async -> Bool {
        guard recordingTestIsIdle, !running else { return false }
        return await wake?.isBusy != true && recordingTestIsIdle
    }

    /// No to the confirmation on the screen, as Esc.
    func declineForTest() async {
        await session?.interrupt(source: .ui)
        invocation?.cancel()
    }

    func pressShortcutForTest() { shortcutPhase(.pressed) }
    func releaseShortcutForTest() { shortcutPhase(.released) }

    var recordingTestIsIdle: Bool { invocation == nil && session == nil && !invocationGate.isPreparing }

    /// Open and only listening: no request running.
    func recordingTestIsQuiet() async -> Bool {
        guard let session, invocationModel.phase == .ready || invocationModel.phase == .listening else { return false }
        let state = await session.state
        return state == .idle || state == .listening
    }

    func closeRecordingTestPill() { invocation?.cancel() }

    func interruptRecordingTest() async { await session?.interrupt(source: .ui) }

    func endRecordingTest() async {
        invocation?.cancel()
        if voiceTest?.room != nil { wake?.shutdown() }
        await (microphone as? AgentTestAudioInput)?.stop()
        for task in voiceTestObservers { task.cancel() }
        voiceTestObservers = []
        voiceTest = nil
    }

    private func observe(_ current: SessionCoordinator, events: EventBus, for test: AgentTestHooks) async {
        let observed = await events.subscribe()
        let timing = await current.subscribeTiming()
        voiceTestObservers.append(Task { for await event in observed { await test.event(event) } })
        voiceTestObservers.append(Task { for await event in timing { await test.timing(event) } })
    }

    func runInvocationForAgentTest(_ command: String, hooks: AgentTestHooks) async -> Bool {
        guard !running, !invoking else { return false }
        running = true
        invocationPreparing = true
        defer {
            running = false
            invocationPreparing = false
            session = nil
            invocation = nil
            invocationWindow.hide()
            stateChanged(.idle)
        }
        guard await model.hasAccess(voice: false) else { return false }
        await startInstalledApplications(firstScan: .seconds(10))
        do {
            let events = EventBus()
            let observed = await events.subscribe()
            let stateStream = await events.subscribe()
            let registry: ProviderRegistry
            if let scripted = hooks.registry {
                registry = scripted
                lastProviderConfigSource = nil
            } else {
                let selection = await AgentTestProviderConfigSelector.select(
                    hasTestKeys: usesTestKeys, onboardingCompleted: model.state.currentStep == .completed,
                    secretStore: secretStore)
                lastProviderConfigSource = selection.source
                if selection.source == .testConfig, let configuration = selection.configuration {
                    let factory = ProviderFactory(secretStore: secretStore, transport: httpTransport,
                                                  platformFactories: Self.factories)
                    registry = await factory.build(configuration: configuration).registry
                } else {
                    registry = (await model.routingServices()).registry
                }
            }
            let current = try assembly.makeSession(
                router: await RoutingServices(registry: registry, applications: installedApplications).makeRouter(),
                speech: AppleSpeechProvider(), synthesis: AppleTextToSpeechProvider(), silent: true,
                events: events,
                disableDedicatedPipelines: hooks.disableDedicatedPipelines)
            session = current
            let observers = Task {
                for await event in observed { await hooks.event(event) }
            }
            let timing = await current.subscribeTiming()
            let timings = Task {
                for await event in timing { await hooks.timing(event) }
            }
            defer {
                observers.cancel()
                timings.cancel()
            }
            guard let pipeline = await current.invocationVoicePipeline else {
                await current.stop()
                return false
            }
            let controller = InvocationPanelController(
                model: invocationModel,
                voice: await InvocationVoiceAdapter(pipeline: pipeline),
                coordinator: InvocationCoordinatorAdapter(session: current),
                present: { [weak self] in
                    self?.invocationWindow.show(
                        onKey: { self?.invocation?.keyPressed() },
                        onCancel: { self?.invocation?.cancel() })
                },
                dismiss: { [weak self] in self?.invocationWindow.hide() },
                announce: { _ in },
                // As in the app: the pill gives the screen back before the turn reads it. The test's own app comes
                // back too, in case the pill found Versailles in front when it opened.
                releaseFocus: { [weak self] in
                    await self?.invocationWindow.releaseFocus()
                    await hooks.restoreFront?()
                })
            invocation = controller
            await controller.prepareVoice()
            // The pill remembers the app in front when it opens: that must be the test's app, not Versailles.
            await hooks.restoreFront?()
            controller.open(voiceSkippedInOnboarding: true)
            let completion = await TurnCompletion(session: current)
            invocationModel.draft = command
            controller.keyPressed()
            invocationModel.submit()
            for await event in stateStream {
                if case let .stateChanged(state) = event {
                    stateChanged(state)
                    if state == .idle || state == .error { break }
                }
            }
            let idle = await current.state == .idle
            let completed = await completion.succeeded()
            let succeeded = idle && completed
            await controller.shutdown()
            await current.stop()
            return succeeded
        } catch {
            model.notice = appText("Não foi possível concluir o comando digitado.", "Couldn't complete the typed command.", chinese: "未能完成输入的指令。")
            return false
        }
    }

    private func finishInvocation(_ current: SessionCoordinator) async {
        guard session === current, stoppingSession !== current else { return }
        stoppingSession = current
        defer { if stoppingSession === current { stoppingSession = nil } }
        await answering?.settle()
        await current.stop()
        guard session === current else { return }
        // The pill keeps the error on screen; its own close calls back here. The shortcut then only closes it:
        // nothing typed could reach a stopped session.
        if invocation?.isShowingFailure == true {
            opening.endedShowingFailure()
            invocation?.sessionStopped()
            return
        }
        invocationWatcher?.cancel()
        invocationWatcher = nil
        session = nil
        // A listening the person ended stays ended: no open window brings the microphone back.
        let endedListening = invocation?.closedConversation == true
        if endedListening { assembly.recentRequest.forget() }
        invocation = nil
        invocationWindow.hide()
        stateChanged(.idle)
        shortcut.revalidate()
        realtimeShortcut.revalidate()
        // 主快捷键触发的是单次任务：执行完即彻底结束，不自动弹出追问窗口继续收音。
        let keepEnded = endedListening || singleShotShortcut
        singleShotShortcut = false
        wake?.requestEnded(madeRequest: OpenWindowAfter.follows(madeRequest: requestMade, isTest: practice, endedByThePerson: keepEnded))
        if requestMade, !practice { notListening.aRequestEnded() }
        calledByVoice = false
        ShortcutTrace.log("invocation finished; back to idle")
        opening.ended(current)
    }

    func stop() {
        openMicrophone.hide()
        wake?.endWindow()
        invocation?.cancel()
        Task { await minicpmTaskRegistry.cancelAllActive() }
        // 关键修补（第五轮 P1-2）：无论实时会话在线、正在清理、正在显示“重连中”浮窗还是处于 600ms 等待重连窗口，
        // 只要进入过实时/重连生命周期，点击停止立刻同步置位 userStopped 并清掉重连态，保证 0 新连接！
        let hadRealtimeLifecycle = minicpmLive || minicpmReconnecting || minicpmReconnectTask != nil || minicpmSession != nil
        if hadRealtimeLifecycle {
            minicpmUserStopped = true
            minicpmReconnecting = false
            minicpmReconnectTask?.cancel()
            minicpmReconnectTask = nil
            Task { await stopMiniCPM(userInitiated: true) }
        }
        // 不再依赖 `running` 布尔值（快捷键/文字框调用启动的任务 `running` 为 false）：
        // 只要存在活动会话，点击停止按钮必须立刻中断 session 并隐藏浮窗。
        if let session {
            if running { stopping = true }
            interruption = Task { await session.interrupt(source: .ui) }
        } else if !hadRealtimeLifecycle {
            Task { await overlay.hide() }
        }
    }

    @discardableResult
    func run(_ trigger: Trigger, agentTest: AgentTestHooks? = nil) async -> Bool {
        guard !running else { return false }
        opening.begins(held: false)
        running = true
        calculatorResult = .actionDidNotRun
        let listening: Bool
        if case .listen = trigger { listening = true } else { listening = false }
        let isTest = if case .calculator = trigger { true } else { false }
        var started = false
        wake?.requestStarted(opensMicrophone: listening)
        defer {
            wake?.requestEnded(madeRequest: OpenWindowAfter.follows(madeRequest: started, isTest: isTest))
            running = false
            stopping = false
            session = nil
            interruption = nil
            stateChanged(.idle)
        }
        if let missing = await model.missingPermission(voice: listening) {
            model.notice = VoiceProblem.permissionMissing(missing).message()
            return false
        }
        let events = EventBus()
        let stream = await events.subscribe()
        let observed = agentTest == nil ? nil : await events.subscribe()
        let current: SessionCoordinator
        do {
            let services: RoutingServices
            if case .calculator = trigger {
                lastProviderConfigSource = nil
                services = RoutingServices(registry: ProviderRegistry(), applications: installedApplications)
            } else if let registry = agentTest?.registry {
                lastProviderConfigSource = nil
                services = RoutingServices(registry: registry, applications: installedApplications)
            } else {
                let onboardingCompleted = model.state.currentStep == .completed
                let selection = await AgentTestProviderConfigSelector.select(
                    hasTestKeys: usesTestKeys,
                    onboardingCompleted: onboardingCompleted,
                    secretStore: secretStore)
                lastProviderConfigSource = selection.source
                if selection.source == .testConfig, let testConfig = selection.configuration {
                    let factory = ProviderFactory(
                        secretStore: secretStore,
                        transport: httpTransport,
                        platformFactories: Self.factories)
                    services = RoutingServices(registry: await factory.build(configuration: testConfig).registry,
                                               applications: installedApplications)
                } else {
                    services = await model.routingServices(applications: installedApplications)
                }
            }
            let router = await services.makeRouter()
            let speech: any SpeechToTextProvider
            let synthesis: (any TextToSpeechProvider)?
            if listening {
                (speech, synthesis) = try await model.voiceProviders()
            } else {
                speech = AppleSpeechProvider()
                synthesis = nil
            }
            guard !stopping else { return false }
            current = try assembly.makeSession(router: router, speech: speech,
                synthesis: synthesis ?? AppleTextToSpeechProvider(), silent: agentTest != nil || model.silent,
                events: events,
                reopenListeningOnAsk: listening,
                disableDedicatedPipelines: agentTest?.disableDedicatedPipelines ?? false)
        } catch {
            model.notice = VoiceProblem.describing(error).message()
            return false
        }
        session = current
        var observers: [Task<Void, Never>] = []
        if let agentTest, let observed {
            let timing = await current.subscribeTiming()
            observers.append(Task { for await event in observed { await agentTest.event(event) } })
            observers.append(Task { for await event in timing { await agentTest.timing(event) } })
        }
        defer { observers.forEach { $0.cancel() } }
        await current.start()
        started = true
        let watch = Task { () -> AgentState? in
            for await event in stream {
                if case .stateChanged(let state) = event {
                    stateChanged(state)
                    if state == .idle || state == .error { return state }
                }
            }
            return nil
        }
        var success = false
        if !stopping {
            switch trigger {
            case .listen:
                let completion = await TurnCompletion(session: current)
                guard !stopping else { break }
                await current.beginListening()
                switch await watch.value {
                case .idle: success = await completion.succeeded()
                case .error: model.notice = appText("Não foi possível concluir o comando de voz.", "Couldn't complete the voice command.", chinese: "未能完成语音指令。")
                default: break
                }
            case .text(let text):
                let now = Date()
                success = await TurnCompletion.run(Transcript(id: UUID(), text: text, isFinal: true,
                    locale: SpeechLanguage.currentLocale(), startedAt: now, updatedAt: now, providerID: "keyboard"), using: current)
            case .calculator(let command):
                calculatorResult = await assembly.runCalculatorResult(using: current, command: command)
                success = calculatorResult == .succeeded
            }
        }
        await interruption?.value
        watch.cancel()
        _ = await watch.value
        await current.stop()
        if !observers.isEmpty {
            // Let the observers drain what the session already published before they are cancelled.
            try? await Task.sleep(for: .milliseconds(200))
        }
        if stopping { calculatorResult = .actionDidNotRun }
        return success && !stopping
    }

    private static let factories = PlatformProviderFactories(
        makeJev: { entry, key, transport in
            var config = JevDecisionProvider.Configuration(id: entry.id, model: entry.model, apiKey: key)
            config.displayName = entry.displayName ?? config.displayName
            config.baseURL = entry.baseURL ?? config.baseURL
            config.timeout = entry.limits?.timeoutDuration ?? config.timeout
            config.limits.maxQuestions = entry.limits?.maxQuestions ?? config.limits.maxQuestions
            config.limits.contextTokens = entry.limits?.contextTokens ?? config.limits.contextTokens
            config.capabilities.formIntersection(entry.capabilities)
            return JevDecisionProvider(configuration: config, transport: transport)
        },
        makeGeminiDecision: { entry, key, transport in
            var config = GeminiDecisionProvider.Configuration(id: entry.id, model: entry.model, apiKey: key)
            config.displayName = entry.displayName ?? config.displayName
            config.baseURL = entry.baseURL ?? config.baseURL
            config.timeout = entry.limits?.timeoutDuration ?? config.timeout
            config.limits.maxQuestions = entry.limits?.maxQuestions ?? config.limits.maxQuestions
            config.limits.contextTokens = entry.limits?.contextTokens ?? config.limits.contextTokens
            config.capabilities.formIntersection(entry.capabilities)
            return GeminiDecisionProvider(configuration: config, transport: transport)
        },
        makeAppleSpeech: { AppleSpeechProvider(id: $0.id) },
        makeAppleTextToSpeech: { AppleTextToSpeechProvider(id: $0.id) })

    /// Explicitly toggles MiniCPM-o 5.5 full-duplex mode from the menu bar, independent of the default shortcut path.
    /// 由用户明确点击菜单栏「恢复桌面操控」或浮窗恢复按钮调用，仅解除接管暂停，旧队列保持作废。
    func resumeMiniCPMDesktopControl() async {
        guard minicpmLive, let realtime = minicpmSession else { return }
        await minicpmConnectionControl.markExplicitResume()
        await realtime.resumeDesktopControl()
        isMiniCPMPausedByTakeover = false
        await assembly.overlay.show(
            state: .listening,
            detail: "MiniCPM-o 5.5 · 已恢复桌面操控"
        )
        ShortcutTrace.log("minicpm desktop control explicitly resumed by user")
    }

    func toggleMiniCPMDirect() {
        if minicpmLive || minicpmReconnecting || minicpmReconnectTask != nil {
            stop()
            return
        }
        guard model.ready, model.state.currentStep == .completed else { return }
        if invocation?.isActive == true {
            invocation?.cancel()
        }
        let settings = model.loadedMiniCPMSettings()
        startMiniCPM(settings: settings, holdToTalk: false)
    }

    var isMiniCPMLive: Bool { minicpmLive }

    /// Opens a MiniCPM-o 5.5 full-duplex session. Desktop work still runs on the local coordinator.
    private func startMiniCPM(settings: MiniCPMRealtimeSettings, holdToTalk: Bool, isReconnect: Bool = false) {
        openMicrophone.hide()
        wake?.endWindow()
        guard let ticket = invocationGate.begin() else {
            if holdToTalk { hold.closed() }
            return
        }
        minicpmLive = true
        minicpmReconnecting = false
        if !isReconnect {
            minicpmUserStopped = false
            minicpmReconnectAttempts = 0
            isMiniCPMPausedByTakeover = false
            minicpmLastActiveRequest = nil
            minicpmPendingReconnectResumeHint = nil
        }
        minicpmReconnectTask?.cancel()
        minicpmReconnectTask = nil
        invocationPreparing = true
        Task { [self] in
            if !isReconnect {
                // 按下快捷键第一时间（<50ms）即弹出视觉反馈，避免网络建连耗时 1–4s 时让用户误以为快捷键无响应。
                let connectingBadge = appText(
                    "MiniCPM-o 5.5 · Conectando…",
                    "MiniCPM-o 5.5 · Connecting…",
                    chinese: "MiniCPM-o 5.5 · 正在连接…"
                )
                await assembly.overlay.show(state: .thinking, detail: connectingBadge)
                _ = await minicpmConnectionControl.beginNewUserSession()
            }
            let pausedAcrossReconnect = await minicpmConnectionControl.pausedByTakeover
            isMiniCPMPausedByTakeover = pausedAcrossReconnect
            defer {
                invocationPreparing = false
                invocationGate.finish(ticket)
                if holdToTalk { hold.closed() }
            }
            if let missing = await model.missingPermission(voice: true) {
                minicpmLive = false
                let message = VoiceProblem.permissionMissing(missing).message()
                model.notice = message
                await assembly.overlay.show(state: .error, detail: message)
                return
            }
            if settings.mode == .omni {
                await model.refreshPermissions()
                if model.state.permissionStatuses[.screenRecording] != .granted {
                    minicpmLive = false
                    let message = appText("O modo omni precisa da gravação de tela.",
                                          "Omni mode needs Screen Recording.",
                                          chinese: "全模态模式需要屏幕录制权限。")
                    model.notice = message
                    await assembly.overlay.show(state: .error, detail: message)
                    return
                }
            }
            do {
                guard let key = try await secretStore.secret(for: MiniCPMRealtimeSettings.secretRef) else {
                    minicpmLive = false
                    let message = appText("Falta a chave do MiniCPM-o 5.5.",
                                          "The MiniCPM-o 5.5 API key is missing.",
                                          chinese: "缺少 MiniCPM-o 5.5 的 API 密钥。")
                    model.notice = message
                    await assembly.overlay.show(state: .error, detail: message)
                    return
                }
                let events = EventBus()
                let router = await makeRouter()
                if minicpmUserStopped || Task.isCancelled {
                    ShortcutTrace.log("minicpm start aborted after makeRouter (user stopped)")
                    await stopMiniCPM(userInitiated: true)
                    return
                }
                var effectiveSettings = settings
                // Global silent mode always overrides MiniCPM spoken audio so the assistant stays quiet.
                if model.silent {
                    effectiveSettings.generateAudio = false
                }
                let silent = MiniCPMSpeechPolicy.sessionSilentMode(
                    existingSilent: model.silent, generateAudio: effectiveSettings.generateAudio)
                // Close any lingering microphone capture left over by a cancelled turn before starting MiniCPM.
                await assembly.listening.closeOrphan()
                // Same hand-off as a shortcut request: the wake microphone closes so MiniCPM
                // is the only capture while it listens and plays.
                wake?.requestStarted(opensMicrophone: true)
                minicpmWakeClaimed = true
                requestMade = false
                let current = try assembly.makeSession(
                    router: router, speech: AppleSpeechProvider(),
                    synthesis: AppleTextToSpeechProvider(), silent: silent, events: events,
                    disableDedicatedPipelines: true)
                await current.start(monitorVoice: false)
                session = current
                // 记录 MiniCPM 桌面执行链路中的每一步开始与失败原因，便于排查 WPS 等第三方界面点击异常。
                minicpmStepLogTask?.cancel()
                let stepStream = await events.subscribe()
                minicpmStepLogTask = Task {
                    for await event in stepStream {
                        if case let .stepProposed(step) = event {
                            let verb = (try? step.action.line)?.split(separator: " ").first.map(String.init) ?? "?"
                            ShortcutTrace.log("minicpm step start action=\(verb) origin=\(step.loggedOrigin)")
                        } else if case let .stepFinished(step, outcome) = event, case let .failed(reason) = outcome {
                            let verb = (try? step.action.line)?.split(separator: " ").first.map(String.init) ?? "?"
                            ShortcutTrace.log("minicpm step failed action=\(verb) origin=\(step.loggedOrigin) reason=\(reason.prefix(200))",
                                              level: .warning)
                        }
                    }
                }
                let locale: String
                switch model.state.locale {
                case .zhHans: locale = "zh-CN"
                case .ptBR: locale = "pt-BR"
                case .en: locale = "en-US"
                }
                let menuCommand = AXMenuCommand()
                let actionPointer = overlay
                let researchGenerator = (router as? TextGeneratorProviding)?.textGenerator
                let atomicHandlers = MiniCPMDesktopToolExecutor.AtomicHandlers(
                    prepareDesktop: { [assembly, weak self] prepareRequest in
                        guard !Task.isCancelled else {
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "cancelled",
                                "message": "prepare_desktop cancelled before launch",
                            ])
                        }
                        if await self?.minicpmConnectionControl.pausedByTakeover == true {
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "cancelled",
                                "user_interrupted": "true",
                                "message": "User took over; prepare_desktop refused to steal focus.",
                            ])
                        }
                        let resolvedApp = self?.installedApplications.resolveExactApplication(named: prepareRequest.target)
                        let resolvedBundleID: String?
                        let resolvedDisplayName: String
                        if let resolvedApp {
                            resolvedBundleID = resolvedApp.bundleID
                            resolvedDisplayName = resolvedApp.displayName
                        } else if ["访达", "finder"].contains(prepareRequest.target.lowercased()) {
                            resolvedBundleID = "com.apple.finder"
                            resolvedDisplayName = prepareRequest.target
                        } else {
                            resolvedBundleID = nil
                            resolvedDisplayName = prepareRequest.target
                        }
                        let step = ActionStep(
                            id: UUID(),
                            action: .openApplication(name: resolvedDisplayName),
                            rationale: "prepare_desktop",
                            origin: .planner
                        )
                        let evaluation = SafetyGate().evaluate(
                            step: step,
                            context: SafetyContext(target: TargetContext(), now: Date()),
                            taint: .clean,
                            bundleIdentifier: resolvedBundleID,
                            applicationDisplayName: resolvedDisplayName,
                            applicationNameFromUserRequest: true,
                            requestText: prepareRequest.target
                        )
                        guard evaluation.verdict == .allow else {
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "blocked",
                                "message": "SafetyGate did not allow early prepare for target; wait for full request.",
                            ])
                        }
                        do {
                            let app = try await assembly.applications.open(application: resolvedBundleID ?? resolvedDisplayName)
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "done",
                                "action": prepareRequest.action.rawValue,
                                "app": app.name,
                                "reversible_preparation": true,
                            ])
                        } catch {
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "failed",
                                "message": "Could not open requested local application.",
                            ])
                        }
                    },
                    getTaskStatus: { [weak self] requestedTaskID in
                        guard let self else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "idle"])
                        }
                        let snap: MiniCPMTaskRegistry.TaskProgressSnapshot?
                        if let tid = requestedTaskID, !tid.isEmpty {
                            snap = await self.minicpmTaskRegistry.progress(for: tid)
                        } else {
                            snap = await self.minicpmTaskRegistry.latestProgress()
                        }
                        guard let snap else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "idle", "message": "no active task"])
                        }
                        let state = snap.isTerminal ? "terminal" : (snap.isPaused ? "paused" : "in_progress")
                        return MiniCPMDesktopTools.encodeJSON([
                            "task_id": snap.taskID,
                            "status": state,
                            "revision": snap.revision,
                            "verified_conditions": snap.verifiedConditions,
                            "remaining_conditions": snap.remainingConditions,
                            "dispatched_side_effects": snap.sideEffects.values
                                .filter { $0.state == .dispatched || $0.state == .confirmed || $0.state == .uncertain }
                                .map(\.stepKey)
                                .sorted(),
                        ])
                    },
                    controlTask: { [weak self] controlRequest in
                        guard let self else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "unavailable"])
                        }
                        let targetID: String?
                        if let tid = controlRequest.taskID, !tid.isEmpty {
                            targetID = tid
                        } else {
                            targetID = await self.minicpmTaskRegistry.latestProgress()?.taskID
                        }
                        switch controlRequest.action {
                        case .muteSpeech:
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "action": "mute_speech"])
                        case .pause:
                            await self.minicpmConnectionControl.markUserTakeover()
                            await MainActor.run { self.isMiniCPMPausedByTakeover = true }
                            return MiniCPMDesktopTools.encodeJSON(["status": "paused", "task_id": targetID ?? ""])
                        case .resume:
                            await self.minicpmConnectionControl.markExplicitResume()
                            await MainActor.run { self.isMiniCPMPausedByTakeover = false }
                            return MiniCPMDesktopTools.encodeJSON(["status": "resumed", "task_id": targetID ?? ""])
                        case .amend:
                            if let tid = targetID,
                               let revised = await self.minicpmTaskRegistry.reviseGoal(
                                   taskID: tid,
                                   newRemainingConditions: controlRequest.detail.map { [$0] } ?? []
                               ) {
                                return MiniCPMDesktopTools.encodeJSON([
                                    "status": "done",
                                    "task_id": revised.taskID,
                                    "revision": revised.revision,
                                ])
                            }
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "action": "amend"])
                        case .appendConstraint:
                            if let tid = targetID,
                               let detail = controlRequest.detail,
                               let revised = await self.minicpmTaskRegistry.appendConstraint(taskID: tid, constraint: detail) {
                                return MiniCPMDesktopTools.encodeJSON([
                                    "status": "done",
                                    "task_id": revised.taskID,
                                    "revision": revised.revision,
                                ])
                            }
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "action": "append_constraint"])
                        case .cancel:
                            if let tid = targetID,
                               let cancelled = await self.minicpmTaskRegistry.cancelTask(taskID: tid) {
                                let effects = cancelled.sideEffects.values
                                    .filter { $0.state == .dispatched || $0.state == .confirmed || $0.state == .uncertain }
                                    .map(\.stepKey)
                                    .sorted()
                                return MiniCPMDesktopTools.encodeJSON([
                                    "status": "cancelled",
                                    "task_id": cancelled.taskID,
                                    "dispatched_side_effects": effects,
                                ])
                            }
                            return MiniCPMDesktopTools.encodeJSON(["status": "cancelled", "action": "cancel"])
                        }
                    },
                    readSelectedText: {
                        guard let front = await Self.frontExternalApp() else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "no frontmost external app"])
                        }
                        if KnownApplications.isPasswordManager(front.bundleID, name: front.name) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "blocked", "app": front.name, "message": "cannot read from a password manager"])
                        }
                        guard let selected = AXTextInserter.readSelectedTextInFrontApp(), !selected.isEmpty else {
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "empty",
                                "app": front.name,
                                "message": "no text selected; tell the user no selection could be read and do NOT substitute the full page",
                            ])
                        }
                        return MiniCPMDesktopTools.encodeJSON(["status": "done", "app": front.name, "text": selected])
                    },
                    readPageContent: { scope in
                        let trimmed = scope.trimmingCharacters(in: .whitespacesAndNewlines)
                        let lower = trimmed.lowercased()
                        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
                            guard let fetched = await AXPageContentReader.fetchPublicWebPage(urlString: trimmed, maxCharacters: 14_000) else {
                                return MiniCPMDesktopTools.encodeJSON(["status": "failed", "message": "could not fetch public https webpage; open it in Chrome and call read_selected_text(scope=\"page\")"])
                            }
                            ShortcutTrace.log("minicpm web fetch chars=\(fetched.text.count) hasURL=\(fetched.url != nil)")
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "done",
                                "app": fetched.app,
                                "source": "direct_url",
                                "title": fetched.title,
                                "url": fetched.url ?? trimmed,
                                "text": fetched.text,
                            ])
                        }
                        if lower == "browser" {
                            var snapshot = AXPageContentReader.readActiveBrowserPage(maxCharacters: 14_000)
                            // 刚打开网址时网页可能仍在加载骨架屏（字数极少），等待 1.3s 重读一次，且仅在同页时替换。
                            if (snapshot?.text.count ?? 0) < 250 {
                                try? await Task.sleep(for: .milliseconds(1_300))
                                if let retried = AXPageContentReader.readActiveBrowserPage(maxCharacters: 14_000),
                                   let prev = snapshot,
                                   AXPageContentReader.samePageIdentity(prev, retried),
                                   retried.text.count >= prev.text.count {
                                    snapshot = retried
                                } else if snapshot == nil, let retried = AXPageContentReader.readActiveBrowserPage(maxCharacters: 14_000) {
                                    snapshot = retried
                                }
                            }
                            guard var snapshot else {
                                return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "no active browser page found"])
                            }
                            if let point = snapshot.visibleRegionCenter {
                                await actionPointer.showReadingIntent(at: point)
                            }
                            var source = "browser"
                            if let currentURL = snapshot.url {
                                let fetched = await AXPageContentReader.fetchPublicWebPage(urlString: currentURL, maxCharacters: 14_000)
                                let merged = AXPageContentReader.mergeVerifiedFetchedHTML(base: snapshot, fetched: fetched)
                                snapshot = merged.snapshot
                                if merged.usedHTML { source = "browser+html" }
                            }
                            ShortcutTrace.log("minicpm browser read chars=\(snapshot.text.count) hasURL=\(snapshot.url != nil) src=\(source)")
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "done",
                                "app": snapshot.app,
                                "source": source,
                                "title": snapshot.title,
                                "url": snapshot.url ?? "",
                                "text": snapshot.text,
                            ])
                        }
                        if lower == "scroll_read" || lower == "full_page" {
                            guard var snapshot = await AXPageContentReader.readFrontPageWithScrolling(
                                maxCharacters: 14_000,
                                maxScrollSteps: 4,
                                onReadingPoint: { point in
                                    await actionPointer.showReadingIntent(at: point)
                                },
                                onScrollPoint: { point in
                                    await actionPointer.showPointerIntent(at: point)
                                }
                            ) else {
                                return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "no scrollable front page found"])
                            }
                            var source = "scroll_read"
                            if let currentURL = snapshot.url {
                                let fetched = await AXPageContentReader.fetchPublicWebPage(urlString: currentURL, maxCharacters: 14_000)
                                let merged = AXPageContentReader.mergeVerifiedFetchedHTML(base: snapshot, fetched: fetched)
                                snapshot = merged.snapshot
                                if merged.usedHTML { source = "scroll_read+html" }
                            }
                            ShortcutTrace.log("minicpm scroll_read chars=\(snapshot.text.count) hasURL=\(snapshot.url != nil) src=\(source)")
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "done",
                                "app": snapshot.app,
                                "source": source,
                                "title": snapshot.title,
                                "url": snapshot.url ?? "",
                                "text": snapshot.text,
                            ])
                        }
                        guard let front = await Self.frontExternalApp() else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "no frontmost external app"])
                        }
                        if KnownApplications.isPasswordManager(front.bundleID, name: front.name) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "blocked", "app": front.name, "message": "cannot read from a password manager"])
                        }
                        var snapshot = AXPageContentReader.readFrontPage(maxCharacters: 14_000)
                        if AXPageContentReader.isBrowserBundleID(front.bundleID),
                           (snapshot?.text.count ?? 0) < 250 {
                            try? await Task.sleep(for: .milliseconds(1_300))
                            if let retried = AXPageContentReader.readFrontPage(maxCharacters: 14_000),
                               let prev = snapshot,
                               AXPageContentReader.samePageIdentity(prev, retried),
                               retried.text.count >= prev.text.count {
                                snapshot = retried
                            } else if snapshot == nil, let retried = AXPageContentReader.readFrontPage(maxCharacters: 14_000) {
                                snapshot = retried
                            }
                        }
                        var source = "front_app"
                        // 若前台不是浏览器（例如已切到备忘录新建空白笔记）且正文较短无 URL，自动回读后台活跃浏览器网页。
                        if !AXPageContentReader.isBrowserBundleID(front.bundleID),
                           snapshot?.url == nil,
                           (snapshot?.text.count ?? 0) < 600,
                           let browserSnap = AXPageContentReader.readActiveBrowserPage(maxCharacters: 14_000) {
                            snapshot = browserSnap
                            source = "background_browser"
                        }
                        if let point = snapshot?.visibleRegionCenter {
                            await actionPointer.showReadingIntent(at: point)
                        }
                        // 共用同源补采校验：跨站重定向绝不把异源正文张冠李戴为原网址。
                        if let baseSnap = snapshot, let currentURL = baseSnap.url {
                            let fetched = await AXPageContentReader.fetchPublicWebPage(urlString: currentURL, maxCharacters: 14_000)
                            let merged = AXPageContentReader.mergeVerifiedFetchedHTML(base: baseSnap, fetched: fetched)
                            snapshot = merged.snapshot
                            if merged.usedHTML { source += "+html" }
                        }
                        guard let snapshot, !snapshot.text.isEmpty || snapshot.url != nil else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "empty", "app": front.name, "message": "no readable page text found"])
                        }
                        ShortcutTrace.log("minicpm page read chars=\(snapshot.text.count) hasURL=\(snapshot.url != nil) src=\(source)")
                        return MiniCPMDesktopTools.encodeJSON([
                            "status": "done",
                            "app": snapshot.app,
                            "source": source,
                            "title": snapshot.title,
                            "url": snapshot.url ?? "",
                            "text": snapshot.text,
                        ])
                    },
                    insertTextAtCursor: { [weak self] text in
                        guard !Task.isCancelled else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "cancelled", "user_interrupted": "true", "message": "cancelled before writing"])
                        }
                        guard let front = await Self.frontExternalApp() else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "failed", "message": "no frontmost external app"])
                        }
                        if KnownApplications.isPasswordManager(front.bundleID, name: front.name)
                            || KnownApplications.isTerminal(front.bundleID) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "blocked", "app": front.name, "message": "refused to write into a password manager or terminal"])
                        }
                        guard !Task.isCancelled else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "cancelled", "user_interrupted": "true", "message": "cancelled before writing"])
                        }
                        let insertResult = await MainActor.run { () -> AXTextInserter.DirectInsertResult in
                            guard !Task.isCancelled else { return .failed }
                            return AXTextInserter.insertAtCurrentFocusDetailed(
                                text, allowTerminal: false, expectedPID: front.pid
                            ) { point in
                                _ = actionPointer.showTypingIntent(at: point)
                            }
                        }
                        switch insertResult {
                        case .inserted:
                            await MainActor.run { self?.requestMade = true }
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "app": front.name, "inserted": true])
                        case .unverified:
                            await MainActor.run { self?.requestMade = true }
                            return MiniCPMDesktopTools.encodeJSON(["status": "unverified", "app": front.name, "message": "paste sent but target editor could not be read back to confirm"])
                        case .failed:
                            if Task.isCancelled {
                                return MiniCPMDesktopTools.encodeJSON(["status": "cancelled", "user_interrupted": "true", "message": "cancelled while writing"])
                            }
                            return MiniCPMDesktopTools.encodeJSON(["status": "failed", "app": front.name, "message": "could not insert text at current focus"])
                        }
                    },
                    listFrontAppMenus: {
                        guard let front = await Self.frontExternalApp() else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "no frontmost external app"])
                        }
                        if KnownApplications.isPasswordManager(front.bundleID, name: front.name) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "blocked", "app": front.name, "message": "cannot inspect password manager menus"])
                        }
                        let groups = await menuCommand.listEnabledMenuItems(in: front, timeout: .milliseconds(250))
                        let payloadMenus = groups.map { ["menu": $0.menu, "items": $0.items] as [String: Any] }
                        return MiniCPMDesktopTools.encodeJSON([
                            "status": payloadMenus.isEmpty ? "empty" : "done",
                            "app": front.name,
                            "menus": payloadMenus,
                        ])
                    },
                    pressFrontAppMenu: { [weak self] titles in
                        guard let front = await Self.frontExternalApp() else {
                            return MiniCPMDesktopTools.encodeJSON(["status": "failed", "message": "no frontmost external app"])
                        }
                        if KnownApplications.isPasswordManager(front.bundleID, name: front.name)
                            || KnownApplications.isTerminal(front.bundleID) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "blocked", "app": front.name, "message": "cannot press menus directly in a password manager or terminal"])
                        }
                        let outcome = await menuCommand.pressMenuItem(titledAnyOf: titles, in: front, timeout: .milliseconds(300))
                        switch outcome {
                        case .pressed:
                            await MainActor.run { self?.requestMade = true }
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "app": front.name])
                        case .unconfirmed:
                            await MainActor.run { self?.requestMade = true }
                            return MiniCPMDesktopTools.encodeJSON(["status": "unconfirmed", "app": front.name, "message": "menu press sent but app did not confirm in time"])
                        case .notPressed:
                            return MiniCPMDesktopTools.encodeJSON(["status": "not_found", "app": front.name, "message": "menu item not found or disabled; call list_front_app_menus or perform_desktop_request"])
                        }
                    },
                    annotateScreen: { [assembly, weak self] request in
                        if request.action == .clear || request.action == .finish {
                            await MainActor.run {
                                self?.walkthroughAdvanceTask?.cancel()
                                self?.walkthroughAdvanceTask = nil
                                if request.action == .finish {
                                    self?.activeWalkthrough = nil
                                    actionPointer.updateRealtimeCoPilotState(walkthrough: .some(nil))
                                }
                                actionPointer.clearAnnotations()
                            }
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "action": request.action.rawValue, "count": 0])
                        }
                        let front = await Self.frontExternalApp()
                        if let front, KnownApplications.isPasswordManager(front.bundleID, name: front.name) {
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "blocked",
                                "app": front.name,
                                "message": "refused to annotate inside a password manager",
                            ])
                        }
                        let displayFrame: Rect = await MainActor.run {
                            let primaryTop = NSScreen.screens.first?.frame.maxY ?? 900
                            let frame = (NSScreen.main ?? NSScreen.screens.first)?.frame
                                ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
                            return Rect(
                                x: Double(frame.minX),
                                y: Double(primaryTop - frame.maxY),
                                width: Double(frame.width),
                                height: Double(frame.height)
                            )
                        }
                        var query = AccessibilityQuery(
                            app: front,
                            maxElements: 400,
                            maxDepth: 24,
                            interactiveOnly: false,
                            includeOffscreen: false
                        )
                        query.record = .nothing
                        let snapshot = try? await assembly.accessibility.snapshot(query)
                        let systemChromeElements = await Task.detached(priority: .userInitiated) {
                            SystemChromeAccessibility.snapshotElements()
                        }.value
                        let captureConfig = CaptureConfiguration(
                            display: nil,
                            maxDimension: 1920,
                            format: .jpeg(quality: 0.85),
                            idleFPS: 1,
                            activeFPS: 1,
                            changeThreshold: 0,
                            excludeOwnWindows: true,
                            showsCursor: false
                        )
                        let resolution = await ScreenAnnotationLocator.resolve(
                            items: request.items,
                            snapshot: snapshot,
                            extraElements: systemChromeElements,
                            displayFrame: displayFrame,
                            captureFrame: {
                                guard assembly.screen.isCaptureAllowed else { return nil }
                                return try? await assembly.screen.capture(captureConfig)
                            },
                            recognizeText: { frame in
                                await Task.detached(priority: .userInitiated) {
                                    ScreenTextOCR.recognize(in: frame)
                                }.value
                            },
                            generator: researchGenerator
                        )
                        guard !resolution.annotations.isEmpty else {
                            ShortcutTrace.log("minicpm annotate_screen not_found ax=\(resolution.axCandidateCount) ocr=\(resolution.ocrObservationCount) usedModel=\(resolution.usedModel)")
                            return MiniCPMDesktopTools.encodeJSON([
                                "status": "not_found",
                                "app": front?.name ?? "",
                                "message": "could not locate the requested area on screen; try providing an approximate 0..1000 box or ask the user to scroll it into view",
                            ])
                        }
                        let isWalkthrough = request.goal != nil || request.step != nil
                        await MainActor.run {
                            self?.walkthroughAdvanceTask?.cancel()
                            self?.walkthroughAdvanceTask = nil
                            if isWalkthrough {
                                let resolvedGoal = request.goal ?? self?.activeWalkthrough?.goal ?? resolution.annotations[0].label
                                let resolvedStep = request.step ?? ((self?.activeWalkthrough?.step ?? 0) + 1)
                                let guidance = resolution.annotations[0].label
                                self?.activeWalkthrough = (
                                    goal: resolvedGoal,
                                    step: resolvedStep,
                                    lastLabel: guidance
                                )
                                actionPointer.updateRealtimeCoPilotState(
                                    walkthrough: .some(WalkthroughBanner(
                                        goal: resolvedGoal,
                                        step: resolvedStep,
                                        guidance: guidance
                                    ))
                                )
                            }
                            actionPointer.showAnnotations(
                                resolution.annotations,
                                duration: isWalkthrough ? .seconds(25) : .seconds(14)
                            )
                        }
                        let summaryItems: [[String: Any]] = resolution.annotations.map { item in
                            [
                                "label": item.label,
                                "style": item.style.rawValue,
                                "source": item.source,
                                "badge": item.badge ?? "",
                            ]
                        }
                        let rectSummary = resolution.annotations.map { item in
                            "\(item.source)(\(Int(item.rect.minX)),\(Int(item.rect.minY)),\(Int(item.rect.size.width))x\(Int(item.rect.size.height)))"
                        }.joined(separator: ",")
                        ShortcutTrace.log("minicpm annotate_screen shown count=\(resolution.annotations.count) ax=\(resolution.axCandidateCount) ocr=\(resolution.ocrObservationCount) usedModel=\(resolution.usedModel) rects=[\(rectSummary)]")
                        return MiniCPMDesktopTools.encodeJSON([
                            "status": "done",
                            "app": front?.name ?? "",
                            "count": resolution.annotations.count,
                            "annotations": summaryItems,
                        ])
                    }
                )
                let taskRegistry = self.minicpmTaskRegistry
                let connectionControl = self.minicpmConnectionControl
                let tools = MiniCPMDesktopToolExecutor(
                    log: { ShortcutTrace.log($0) },
                    atomic: atomicHandlers,
                    runRequestWithTaskID: { [assembly, weak self] request, resumeTaskID in
                    // 若刚刚画了红圈指引，先停留 0.9s 让用户看清圈选位置，再清掉红圈动手演示，避免闪灭或遮挡点击。
                    let hadAnnotations = await MainActor.run { actionPointer.hasActiveAnnotations }
                    if hadAnnotations {
                        try? await Task.sleep(for: .milliseconds(900))
                        await MainActor.run { actionPointer.clearAnnotations() }
                    }
                    // 若后台正在跑连续滚动，新指令到达时兜底立刻刹停并清理旧占位，确保点击/打开新请求零阻力抢占执行。
                    if await current.stopContinuousActionForVoiceBargeIn() {
                        await taskRegistry.cancelAllActive()
                        ShortcutTrace.log("minicpm new request preempted continuous scroll")
                    }
                    // 与单次入口共用 `DedicatedTaskRouter.classify`，保证两端校验完全相同的来源、目标与写入意图。
                    let taskKind = DedicatedTaskRouter.classify(
                        request: request,
                        hasTextGenerator: researchGenerator != nil
                    )
                    let dispatch = await taskRegistry.begin(kind: taskKind, resumeTaskID: resumeTaskID)
                    let taskID: String
                    let executionToken: UInt64
                    let priorSteps: [String]?
                    switch dispatch {
                    case let .rejectedUnknown(unknownID):
                        return Self.miniCPMToolJSON([
                            "task_id": unknownID,
                            "status": "rejected",
                            "message": "Unknown or expired task_id '\(unknownID)'. Do NOT replay expired tasks; omit task_id only for a genuinely new user request.",
                        ])
                    case let .rejectedExpired(expiredID):
                        return Self.miniCPMToolJSON([
                            "task_id": expiredID,
                            "status": "rejected",
                            "message": "Task '\(expiredID)' has expired and cannot be resumed; start a new task only if explicitly asked by the user.",
                        ])
                    case let .rejectedKindMismatch(id, expected, actual):
                        return Self.miniCPMToolJSON([
                            "task_id": id,
                            "status": "rejected",
                            "message": "task_id '\(id)' belongs to a \(expected.rawValue) task and cannot resume as \(actual.rawValue).",
                        ])
                    case let .alreadyRunning(runningID):
                        return Self.miniCPMToolJSON([
                            "task_id": runningID,
                            "status": "in_progress",
                            "message": "Task '\(runningID)' is already running.",
                        ])
                    case let .replayTerminal(_, payload):
                        return Self.miniCPMToolJSON(payload)
                    case let .startNew(newID, token):
                        taskID = newID
                        executionToken = token
                        priorSteps = nil
                    case let .resumePaused(existingID, token, steps):
                        taskID = existingID
                        executionToken = token
                        priorSteps = steps
                    }

                    // 原生 macOS 精确系统直控（亮度/音量精确百分比、深色浅色模式、批量关应用+回桌面）：
                    // 受新规划路径总开关控制；开启时优先直接执行并回读硬件真值，关闭时退回基线路径。
                    if AutonomousPlanningSettings.isEnabled(), priorSteps == nil {
                        let nativeOutcome = await NativeSystemControlPipeline.run(
                            request: request,
                            locale: locale,
                            overlay: assembly.overlay,
                            isExecutionStillAuthorized: {
                                await taskRegistry.isActive(taskID: taskID, executionToken: executionToken)
                            }
                        )
                        if nativeOutcome.matched {
                            ShortcutTrace.log("minicpm native-system matched=true succeeded=\(nativeOutcome.succeeded) target=\(nativeOutcome.targetApp)")
                            let payload: [String: String]
                            if nativeOutcome.succeeded {
                                LocalContextStore.shared.recordCompletedTurn(
                                    goal: NativeSystemControlPipeline.primaryRequestText(request),
                                    appName: nativeOutcome.targetApp,
                                    steps: nativeOutcome.steps,
                                    taskID: taskID
                                )
                                payload = [
                                    "task_id": taskID,
                                    "status": "done",
                                    "verified": "true",
                                    "result": nativeOutcome.message,
                                    "message": nativeOutcome.message,
                                ]
                            } else {
                                payload = [
                                    "task_id": taskID,
                                    "status": "failed",
                                    "verified": "false",
                                    "message": nativeOutcome.message + " Do NOT claim it succeeded.",
                                ]
                            }
                            let accepted = await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                            if accepted {
                                if nativeOutcome.succeeded {
                                    await MainActor.run { self?.requestMade = true }
                                }
                                await assembly.overlay.showAnswer(nativeOutcome.message, isComplete: true)
                                return Self.miniCPMToolJSON(payload)
                            }
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped by the user; late result discarded.",
                            ])
                        }
                    }

                    // 切水果本地 30fps 高频视觉追踪快通道：零云端规划延迟，直接抓画布帧预测落点并极速挥刀。
                    if taskKind == .fruitSlicer {
                        let slicerTask = Task.detached(priority: .userInitiated) {
                            await FruitSlicerFastPathPipeline.run(
                                request: request,
                                locale: locale,
                                input: assembly.input,
                                onStatus: { status in
                                    guard await taskRegistry.isActive(taskID: taskID, executionToken: executionToken) else { return }
                                    await assembly.overlay.show(state: .acting, detail: status)
                                },
                                onLog: { ShortcutTrace.log($0) },
                                navigateToTargetPage: { navGoal in
                                    final class SlicerNavTimeoutBox: @unchecked Sendable {
                                        private let lock = NSLock()
                                        private var flag = false
                                        func mark() { lock.withLock { flag = true } }
                                        var value: Bool { lock.withLock { flag } }
                                    }
                                    let timedOut = SlicerNavTimeoutBox()
                                    let navTranscript = MiniCPMDesktopTools.addressedTranscript(request: navGoal, locale: locale)
                                    let navTask = Task {
                                        await current.runTurn(
                                            transcript: navTranscript,
                                            verificationBypassScope: .dedicatedPipelineNavigationSubstep
                                        )
                                    }
                                    let navGuard = Task {
                                        try? await Task.sleep(for: .seconds(55))
                                        guard !Task.isCancelled else { return }
                                        timedOut.mark()
                                        await current.interrupt(source: .ui)
                                    }
                                    await navTask.value
                                    navGuard.cancel()
                                    if timedOut.value {
                                        return .timedOut
                                    }
                                    switch await current.lastTurnOutcome {
                                    case .completed, .answered: return .succeeded
                                    case .cancelled: return .cancelled
                                    case .stepLimitReached: return .timedOut
                                    case let .blocked(reason): return .failed(reason ?? "导航被阻断")
                                    case let .unverified(reason): return .failed(reason ?? "未能确认打开游戏")
                                    case let .failed(reason): return .failed(reason ?? "导航失败")
                                    case let .asked(question): return .failed(question ?? "导航需要补充信息")
                                    case .noAction: return .failed("未执行导航操作")
                                    }
                                },
                                isExecutionStillAuthorized: {
                                    await taskRegistry.isActive(taskID: taskID, executionToken: executionToken)
                                }
                            )
                        }
                        let attached = await taskRegistry.attachCancel(taskID: taskID, executionToken: executionToken) {
                            slicerTask.cancel()
                        }
                        guard attached else {
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped before launch.",
                            ])
                        }
                        let outcome = await slicerTask.value
                        await taskRegistry.detachCancel(taskID: taskID, executionToken: executionToken)
                        let payload: [String: String]
                        switch outcome.status {
                        case .succeeded:
                            payload = ["task_id": taskID, "status": "done", "result": outcome.message]
                        case .cancelled:
                            if outcome.userInterrupted {
                                payload = [
                                    "task_id": taskID,
                                    "status": "cancelled",
                                    "user_interrupted": "true",
                                    "message": outcome.message,
                                ]
                            } else {
                                payload = [
                                    "task_id": taskID,
                                    "status": "cancelled",
                                    "message": outcome.message,
                                ]
                            }
                        case .failed:
                            payload = ["task_id": taskID, "status": "failed", "message": outcome.message]
                        }
                        let accepted = await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                        if accepted {
                            if outcome.status == .succeeded {
                                await MainActor.run { self?.requestMade = true }
                            } else if outcome.status == .cancelled, outcome.userInterrupted {
                                await connectionControl.markUserTakeover()
                                await MainActor.run { self?.isMiniCPMPausedByTakeover = true }
                            }
                            await assembly.overlay.showAnswer(outcome.message, isComplete: true)
                            return Self.miniCPMToolJSON(payload)
                        }
                        return Self.miniCPMToolJSON([
                            "task_id": taskID,
                            "status": "cancelled",
                            "message": "Task was stopped by the user; late result discarded.",
                        ])
                    }

                    // 优先识别「网页/官网产品列表调研整理 → 写入备忘录」类跨应用闭环任务，直接用强模型端到端完成，
                    // 放入独立非托管 Task 避免面壁服务端瞬时重连误杀正在整理的笔记，且不再回退触发双重执行与截断。
                    if taskKind == .webResearch, let generator = researchGenerator {
                        let pipelineTask = Task.detached(priority: .userInitiated) {
                            await WebResearchToNotesPipeline.run(
                                request: request,
                                generator: generator,
                                locale: locale,
                                onStatus: { status in
                                    guard await taskRegistry.isActive(taskID: taskID, executionToken: executionToken) else { return }
                                    await assembly.overlay.show(state: .acting, detail: "CPM DIVE · \(status)")
                                },
                                onPointerActivity: { point, isReading in
                                    guard await taskRegistry.isActive(taskID: taskID, executionToken: executionToken),
                                          !Task.isCancelled else { return }
                                    if isReading {
                                        await actionPointer.showReadingIntent(at: point)
                                    } else {
                                        await actionPointer.showPointerIntent(at: point)
                                    }
                                },
                                onTypingPoint: { point in
                                    guard !Task.isCancelled else { return }
                                    _ = actionPointer.showTypingIntent(at: point)
                                },
                                navigateToTargetPage: { navGoal in
                                    final class NavTimeoutBox: @unchecked Sendable {
                                        private let lock = NSLock()
                                        private var flag = false
                                        func mark() { lock.withLock { flag = true } }
                                        var value: Bool { lock.withLock { flag } }
                                    }
                                    let timedOut = NavTimeoutBox()
                                    let navTranscript = MiniCPMDesktopTools.addressedTranscript(request: navGoal, locale: locale)
                                    let navTask = Task {
                                        await current.runTurn(
                                            transcript: navTranscript,
                                            verificationBypassScope: .dedicatedPipelineNavigationSubstep
                                        )
                                    }
                                    let navGuard = Task {
                                        try? await Task.sleep(for: .seconds(45))
                                        guard !Task.isCancelled else { return }
                                        timedOut.mark()
                                        await current.interrupt(source: .ui)
                                    }
                                    await navTask.value
                                    navGuard.cancel()
                                    if timedOut.value {
                                        return .timedOut
                                    }
                                    switch await current.lastTurnOutcome {
                                    case .completed, .answered:
                                        return .succeeded
                                    case .cancelled:
                                        return .cancelled
                                    case .stepLimitReached:
                                        return .timedOut
                                    case let .blocked(reason):
                                        return .failed(reason ?? "导航被阻断")
                                    case let .unverified(reason):
                                        return .failed(reason ?? "未能确认导航成功")
                                    case let .failed(reason):
                                        return .failed(reason ?? "导航失败")
                                    case let .asked(question):
                                        return .failed(question ?? "导航需要补充信息")
                                    case .noAction:
                                        return .failed("未执行导航操作")
                                    }
                                },
                                isExecutionStillAuthorized: {
                                    await taskRegistry.isActive(taskID: taskID, executionToken: executionToken)
                                }
                            )
                        }
                        let attached = await taskRegistry.attachCancel(taskID: taskID, executionToken: executionToken) {
                            pipelineTask.cancel()
                        }
                        guard attached else {
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped before launch; no model or write call was made.",
                            ])
                        }
                        let outcome = await pipelineTask.value
                        await taskRegistry.detachCancel(taskID: taskID, executionToken: executionToken)
                        let payload: [String: String]
                        switch outcome.status {
                        case .succeeded:
                            payload = [
                                "task_id": taskID,
                                "status": "done",
                                "result": outcome.message,
                                "page_title": outcome.pageTitle,
                                "written_chars": "\(outcome.writtenChars)",
                            ]
                        case .cancelled:
                            payload = [
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": outcome.message,
                            ]
                        case .unverified:
                            payload = [
                                "task_id": taskID,
                                "status": "unverified",
                                "written_chars": "\(outcome.writtenChars)",
                                "message": outcome.message + " Do NOT retry pasting automatically.",
                            ]
                        case .failed:
                            ShortcutTrace.log("minicpm web-pipeline did not finish reason=\(outcome.message)", level: .warning)
                            payload = [
                                "task_id": taskID,
                                "status": "failed",
                                "message": outcome.message + " Do NOT retry automatically; tell the user directly.",
                            ]
                        }
                        let accepted = await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                        if accepted {
                            if outcome.status == .succeeded {
                                await MainActor.run { self?.requestMade = true }
                            }
                            await assembly.overlay.showAnswer(outcome.message, isComplete: true)
                            return Self.miniCPMToolJSON(payload)
                        }
                        return Self.miniCPMToolJSON([
                            "task_id": taskID,
                            "status": "cancelled",
                            "message": "Task was stopped by the user; late result discarded.",
                        ])
                    }
                    // 动态电子表格随说随做与多轮口述修改闭环：零依赖生成带框线/公式/样式的标准 .xlsx 并直接在 WPS/表格软件中打开。
                    if taskKind == .spreadsheet, let generator = researchGenerator {
                        let sheetTask = Task {
                            await SpreadsheetTaskPipeline.run(
                                request: request,
                                generator: generator,
                                overlay: assembly.overlay,
                                locale: locale,
                                isExecutionStillAuthorized: {
                                    await taskRegistry.isActive(taskID: taskID, executionToken: executionToken)
                                }
                            )
                        }
                        let attached = await taskRegistry.attachCancel(taskID: taskID, executionToken: executionToken) {
                            sheetTask.cancel()
                        }
                        guard attached else {
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped before launch; no spreadsheet file was written.",
                            ])
                        }
                        let outcome = await sheetTask.value
                        await taskRegistry.detachCancel(taskID: taskID, executionToken: executionToken)
                        if outcome.status == .planFailed {
                            ShortcutTrace.log("minicpm spreadsheet-pipeline planFailed without side effects; falling back to desktop loop")
                        } else if outcome.status != .unmatched {
                            let payload: [String: String]
                            switch outcome.status {
                            case .succeeded:
                                payload = [
                                    "task_id": taskID,
                                    "status": "done",
                                    "verified": "true",
                                    "result": outcome.message,
                                    "file_name": outcome.fileURL?.lastPathComponent ?? "",
                                    "revision": "\(outcome.revision)",
                                    "sheet_count": "\(outcome.sheetCount)",
                                ]
                            case .cancelled:
                                payload = ["task_id": taskID, "status": "cancelled", "verified": "false", "message": outcome.message]
                            case .failed, .planFailed, .unmatched:
                                payload = ["task_id": taskID, "status": "failed", "verified": "false", "message": outcome.message + " Do NOT claim completion or retry automatically."]
                            }
                            let accepted = await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                            if accepted {
                                if outcome.status == .succeeded {
                                    await MainActor.run { self?.requestMade = true }
                                }
                                return Self.miniCPMToolJSON(payload)
                            }
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped by the user; late result discarded.",
                            ])
                        }
                    }
                    // 分级受控终端执行器：单入口负责执行，经注册表原子校验资格并登记取消句柄。
                    if taskKind == .shell, let generator = researchGenerator {
                        let shellTask = Task {
                            await ShellTaskPipeline.run(
                                request: request,
                                generator: generator,
                                overlay: assembly.overlay,
                                locale: locale,
                                isExecutionStillAuthorized: {
                                    await taskRegistry.isActive(taskID: taskID, executionToken: executionToken)
                                }
                            )
                        }
                        let attached = await taskRegistry.attachCancel(taskID: taskID, executionToken: executionToken) {
                            shellTask.cancel()
                        }
                        guard attached else {
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped before launch; no shell command was run.",
                            ])
                        }
                        let outcome = await shellTask.value
                        await taskRegistry.detachCancel(taskID: taskID, executionToken: executionToken)
                        // 若未命中或尚未执行任何命令即规划失败（零副作用），安全回退到通用桌面规划，避免 3 秒空转直接失败。
                        if outcome.status == .planFailed {
                            ShortcutTrace.log("minicpm shell-pipeline planFailed without side effects; falling back to desktop loop")
                        } else if outcome.status != .unmatched {
                            let payload: [String: String]
                            switch outcome.status {
                            case .succeeded:
                                payload = ["task_id": taskID, "status": "done", "verified": "true", "result": outcome.message]
                            case .blocked:
                                payload = ["task_id": taskID, "status": "blocked", "verified": "false", "message": outcome.message + " Do NOT claim completion or retry automatically."]
                            case .cancelled:
                                payload = ["task_id": taskID, "status": "cancelled", "verified": "false", "message": outcome.message + " Do NOT retry automatically."]
                            case .timedOut:
                                payload = ["task_id": taskID, "status": "failed", "verified": "false", "timed_out": "true", "message": outcome.message + " Do NOT claim completion or retry automatically because partial side effects may exist."]
                            case .failed, .planFailed, .unmatched:
                                payload = ["task_id": taskID, "status": "failed", "verified": "false", "message": outcome.message + " Do NOT claim completion; inform the user honestly or try desktop UI if appropriate."]
                            }
                            let accepted = await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                            if accepted {
                                if outcome.status == .succeeded {
                                    await MainActor.run { self?.requestMade = true }
                                }
                                return Self.miniCPMToolJSON(payload)
                            }
                            return Self.miniCPMToolJSON([
                                "task_id": taskID,
                                "status": "cancelled",
                                "message": "Task was stopped by the user; late result discarded.",
                            ])
                        }
                    }
                    // 信息搜索求答案类请求（如“搜索面壁智能的开源模型有哪些”）：受总开关控制，开启时极速抓摘要直答。
                    if AutonomousPlanningSettings.isEnabled(), taskKind == .desktop, priorSteps == nil, let generator = researchGenerator {
                        let searchOutcome = await WebSearchAnswerPipeline.run(
                            request: request,
                            generator: generator,
                            locale: locale,
                            overlay: assembly.overlay
                        )
                        if searchOutcome.matched, searchOutcome.succeeded {
                            ShortcutTrace.log("minicpm web-search-answer succeeded chars=\(searchOutcome.answer.count)")
                            let payload: [String: String] = [
                                "task_id": taskID,
                                "status": "answered",
                                "verified": "true",
                                "answer": searchOutcome.answer,
                                "result": searchOutcome.answer,
                                "message": searchOutcome.answer,
                            ]
                            let accepted = await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                            if accepted {
                                await MainActor.run { self?.requestMade = true }
                                await assembly.overlay.showAnswer(searchOutcome.answer, isComplete: true)
                                return Self.miniCPMToolJSON(payload)
                            }
                        }
                    }

                    await MainActor.run {
                        self?.minicpmLastActiveRequest = Redactor.redact(String(request.prefix(120)))
                    }
                    let effectiveRequest: String
                    if let priorSteps, !priorSteps.isEmpty {
                        let doneText = priorSteps.suffix(8).joined(separator: "、")
                        effectiveRequest = "\(request)（续跑任务 \(taskID)，已完成：\(doneText)。请直接检查当前界面并仅继续未完成步骤，严禁重复新建或重复写入）"
                    } else {
                        effectiveRequest = request
                    }
                    let transcript = MiniCPMDesktopTools.addressedTranscript(request: effectiveRequest, locale: locale)
                    let before = Set(await assembly.journal.entries().map(\.id))
                    let answerSeqBefore = await MainActor.run { self?.overlay.answerDisplaySequence ?? 0 }
                    let taskSpec = TaskExecutionSpec.resolve(for: request)
                    let isContinuous = taskSpec.continuationMode == .playGameUntilEnd
                    // 统一由 TaskExecutionSpec 给出实时续跑切片预算（游戏 28s / 条件查找 30s / 常规 35s）。
                    let watchdogSeconds = taskSpec.budget.realtimeWatchdogSeconds
                    final class WatchdogYieldBox: @unchecked Sendable {
                        private let lock = NSLock()
                        private var triggered = false
                        func mark() { lock.withLock { triggered = true } }
                        var value: Bool { lock.withLock { triggered } }
                    }
                    let watchdogYielded = WatchdogYieldBox()
                    let currentOverlayForGuard = await MainActor.run { self?.overlay }
                    let activeSessionRef = await MainActor.run { self?.minicpmSession }
                    let turnContext = await activeSessionRef?.activeTurnContext
                    let activeRevisionForTurn = await taskRegistry.progress(for: taskID)?.revision ?? turnContext?.revision ?? 1
                    let turnTask = Task {
                        await current.runTurn(
                            transcript: transcript,
                            taskID: taskID,
                            goalRevision: activeRevisionForTurn,
                            permissions: turnContext?.permissions
                        )
                    }
                    let watchdog = Task {
                        try? await Task.sleep(for: .seconds(watchdogSeconds))
                        guard !Task.isCancelled else { return }
                        let asking = await MainActor.run { currentOverlayForGuard?.isAsking == true }
                        guard !asking else { return }
                        watchdogYielded.mark()
                        ShortcutTrace.log("minicpm tool turn reached \(watchdogSeconds)s budget; yielding progress task=\(taskID)")
                        await current.interrupt(source: .ui)
                    }
                    await turnTask.value
                    watchdog.cancel()
                    let finalState = await current.state
                    let turnOutcome = await current.lastTurnOutcome
                    let added = await assembly.journal.entries().filter { !before.contains($0.id) }
                    let succeeded = added.filter { $0.outcome == .success }
                    let blockReason = await current.lastTurnVerificationBlockReason
                    let unverifiedReason = await current.lastTurnVerificationUnverifiedReason
                    let screenChanged = await current.lastObservedScreenChanged
                    let fileAudit = await current.lastFileTaskVerificationAudit
                    let (answerAfter, answerSeqAfter) = await MainActor.run {
                        (self?.overlay.currentAnswerText, self?.overlay.answerDisplaySequence ?? 0)
                    }
                    let answerShown = (answerAfter != nil && !(answerAfter?.isEmpty ?? true) && answerSeqAfter != answerSeqBefore)
                    let activeRevision = await taskRegistry.progress(for: taskID)?.revision ?? 1
                    ShortcutTrace.log(
                        "minicpm tool pre-eval task=\(taskID) rev=\(activeRevision) requires_copy=\(taskSpec.fileTaskSpec?.operation == .copy) " +
                        "entered_verify=\(fileAudit?.enteredVerification ?? false) dest_matched=\(fileAudit?.destinationMatched ?? false) " +
                        "new_copies=\(fileAudit?.newCopyCount ?? 0) source_preserved=\(fileAudit?.sourcePreserved.map { $0 ? "true" : "false" } ?? "na") " +
                        "missing=\(fileAudit?.missingConditions.joined(separator: ",") ?? "none") " +
                        "journal=\(added.count) succeeded=\(succeeded.count) yielded=\(watchdogYielded.value) state=\(finalState.rawValue) outcome=\(turnOutcome)"
                    )

                    let stoppedContinuousByVoice = await current.lastTurnStoppedContinuousByVoice
                    if stoppedContinuousByVoice {
                        let stoppedPayload: [String: String] = [
                            "task_id": taskID,
                            "status": "done",
                            "stopped_for_voice": "true",
                            "result": "Scrolling stopped immediately as the user spoke; screen is held on the current view ready for the next action.",
                        ]
                        await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: stoppedPayload)
                        ShortcutTrace.log("minicpm continuous scroll stopped cleanly for voice barge-in task=\(taskID)")
                        return Self.miniCPMToolJSON(stoppedPayload)
                    }

                    let evaluation = MiniCPMToolOutcomeEvaluator.evaluate(
                        taskID: taskID,
                        added: added,
                        finalState: finalState,
                        turnOutcome: turnOutcome,
                        watchdogYielded: watchdogYielded.value,
                        verificationBlockReason: blockReason,
                        verificationUnverifiedReason: unverifiedReason,
                        screenChanged: screenChanged,
                        answerShown: answerShown,
                        isContinuousTask: isContinuous,
                        taskSpec: taskSpec,
                        fileVerificationAudit: fileAudit
                    )
                    ShortcutTrace.log("minicpm tool post-eval task=\(taskID) rev=\(activeRevision) final_status=\(evaluation.status) file_status=\(fileAudit?.finalStatus ?? "na")")
                    if evaluation.countsAsRequestMade {
                        await MainActor.run { self?.requestMade = true }
                    }
                    if evaluation.payload["user_interrupted"] == "true" {
                        await connectionControl.markUserTakeover()
                        await MainActor.run { self?.isMiniCPMPausedByTakeover = true }
                    }
                    var payload = evaluation.payload
                    if answerShown, let answerText = answerAfter?.trimmingCharacters(in: .whitespacesAndNewlines), !answerText.isEmpty {
                        // 把专用通道（原生系统直控回读结果 / 联网搜索直答）的准确文字原样回传给实时语音模型播报。
                        payload["answer"] = answerText
                        payload["result"] = answerText
                        payload["message"] = answerText
                        if turnOutcome == .completed, payload["status"] == "answered" {
                            payload["status"] = "done"
                        }
                    }
                    if evaluation.status == "done",
                       screenChanged != false,
                       let summary = payload["result"],
                       !Self.isSingleKeyOnlySummary(summary),
                       let front = await Self.frontExternalApp(),
                       AXPageContentReader.isBrowserBundleID(front.bundleID),
                       let pageSnap = AXPageContentReader.readFrontPage(maxCharacters: 3_500, timeoutSeconds: 0.35),
                       !pageSnap.text.isEmpty {
                        // 在浏览器完成打开/点击/滚动后顺手附带当前页清晰正文，防止实时模型漏调读页工具而凭糊图猜测。
                        payload["page_title"] = pageSnap.title
                        if let url = pageSnap.url { payload["page_url"] = url }
                        payload["page_excerpt"] = pageSnap.text
                    }
                    if evaluation.status == "done",
                       GoalCompletionVerifier.requiresExplicitFindingReport(request),
                       !answerShown,
                       (payload["page_excerpt"] ?? "").isEmpty {
                        payload["verified"] = "false"
                        payload["message"] = "Page action finished but target findings were NOT verified yet. Read the page or continue scrolling before telling the user it is complete."
                    }
                    if evaluation.status == "in_progress" {
                        let mergedSteps = (priorSteps ?? []) + succeeded.map(\.redactedSummary)
                        await taskRegistry.markPaused(taskID: taskID, executionToken: executionToken, completedSteps: mergedSteps)
                    } else {
                        await taskRegistry.markTerminal(taskID: taskID, executionToken: executionToken, payload: payload)
                        if evaluation.status == "done" || evaluation.status == "answered" || evaluation.status == "cancelled" {
                            await MainActor.run { self?.minicpmLastActiveRequest = nil }
                        }
                    }
                    return Self.miniCPMToolJSON(payload)
                })
                let currentOverlay = overlay
                let realtimeOverlay = MiniCPMConfirmationSafeOverlay(
                    base: assembly.overlay,
                    isConfirming: { [weak currentOverlay] in await MainActor.run { currentOverlay?.isAsking == true } }
                )
                let realtime = MiniCPMRealtimeSession(
                    settings: effectiveSettings,
                    apiKey: key,
                    dependencies: .init(
                        audioInput: assembly.listening.requests,
                        audioOutput: assembly.speakers,
                        screen: effectiveSettings.mode == .omni ? assembly.screen : nil,
                        tools: tools,
                        overlay: realtimeOverlay,
                        frontAppID: {
                            await MainActor.run {
                                guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
                                let appKey = front.bundleIdentifier ?? front.localizedName ?? "pid:\(front.processIdentifier)"
                                // 连同前台聚焦窗口标题 + 窗口元素哈希/几何坐标，区分同一应用下的同名窗口；读取失败时返回 nil（fail-closed）。
                                let axApp = AXUIElementCreateApplication(front.processIdentifier)
                                AXUIElementSetMessagingTimeout(axApp, 0.08)
                                var winRef: CFTypeRef?
                                let winErr = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef)
                                guard winErr == .success,
                                      let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else {
                                    // 显示桌面或应用当前无打开窗口时，kAXFocusedWindowAttribute 会返回 noValue/attributeUnsupported，
                                    // 这属于正常无窗状态而非读取失败；仅权限禁用或通信中断时返回 nil（fail-closed）。
                                    if winErr == .noValue || winErr == .attributeUnsupported || winErr == .failure {
                                        return "\(appKey)#no-window"
                                    }
                                    return nil
                                }
                                let win = unsafeDowncast(winRef, to: AXUIElement.self)
                                var titleRef: CFTypeRef?
                                let winTitle = (AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success ? titleRef as? String : nil) ?? ""
                                var posRef: CFTypeRef?
                                var sizeRef: CFTypeRef?
                                var geom = ""
                                if AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
                                   AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
                                   let posRef, let sizeRef,
                                   CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() {
                                    var origin = CGPoint.zero
                                    var size = CGSize.zero
                                    if AXValueGetValue(unsafeDowncast(posRef, to: AXValue.self), .cgPoint, &origin),
                                       AXValueGetValue(unsafeDowncast(sizeRef, to: AXValue.self), .cgSize, &size) {
                                        geom = "\(Int(origin.x)),\(Int(origin.y)),\(Int(size.width))x\(Int(size.height))"
                                    }
                                }
                                return "\(appKey)#\(winTitle)#\(CFHash(win))#\(geom)"
                            }
                        },
                        onCancelActiveWork: {
                            await taskRegistry.cancelAllActive()
                            await current.interrupt(source: .ui)
                        },
                        onSpeechOnset: {
                            if await current.stopContinuousActionForVoiceBargeIn() {
                                await taskRegistry.cancelAllActive()
                                ShortcutTrace.log("minicpm barge-in stopped continuous scroll immediately")
                                return true
                            }
                            return false
                        }
                    ),
                    locale: locale,
                    initiallyPausedByTakeover: pausedAcrossReconnect,
                    reconnectResumeHint: isReconnect ? minicpmPendingReconnectResumeHint : nil,
                    onLog: { ShortcutTrace.log($0) }
                )
                if isReconnect {
                    minicpmPendingReconnectResumeHint = nil
                }
                minicpmSession = realtime
                overlay.pointerBadge = "MiniCPM-o 5.5"
                minicpmMonitorTask?.cancel()
                minicpmMonitorTask = Task { [weak self, realtime] in
                    let stream = await realtime.events
                    for await event in stream {
                        guard let self else { break }
                        switch event {
                        case .connected:
                            self.minicpmConnectedAt = ContinuousClock.now
                        case .visualDegraded:
                            let notice = appText(
                                "A captura de tela está indisponível. Ações visuais foram pausadas; você pode pausar ou mudar para áudio.",
                                "Screen capture is unavailable. Visual actions are paused; you can pause or switch to audio-only mode.",
                                chinese: "屏幕画面暂时不可用，已暂停视觉操作，可先暂停或改用纯音频对话。"
                            )
                            await self.assembly.overlay.showAnswer(notice, isComplete: true)
                        case .idleTimedOut(let seconds):
                            await self.stopMiniCPM(userInitiated: true)
                            let notice = appText(
                                "Sem voz por \(seconds) s. Conversa em tempo real encerrada.",
                                "No voice for \(seconds)s. Realtime conversation ended.",
                                chinese: "\(seconds) 秒无语音输入，已自动结束实时对话。"
                            )
                            await self.assembly.overlay.showAnswer(notice, isComplete: true)
                            return
                        case .serverClosed(let reason):
                            await self.handleMiniCPMDisconnect(settings: settings, reason: "server_closed:\(reason)")
                            return
                        case .failed(let reason):
                            await self.handleMiniCPMDisconnect(settings: settings, reason: "failed:\(reason)")
                            return
                        case .closed:
                            return
                        default:
                            break
                        }
                    }
                }
                // 建连瞬间偶遇代理/TLS 瞬断（NSURLError）时，在用户未停止前提下静默重试 1 次，避免 0.1 秒闪退。
                do {
                    try await realtime.start()
                } catch {
                    let isTransientNetwork = (error as NSError).domain == NSURLErrorDomain
                        || { if case CPMDiveError.network = error { return true }; return false }()
                    if isTransientNetwork, !minicpmUserStopped, !Task.isCancelled {
                        ShortcutTrace.log("minicpm start transient network error=\(ShortcutTrace.describe(error)); retrying once", level: .warning)
                        try? await Task.sleep(for: .milliseconds(350))
                        guard !minicpmUserStopped, !Task.isCancelled else {
                            await stopMiniCPM(userInitiated: true)
                            return
                        }
                        try await realtime.start()
                    } else {
                        throw error
                    }
                }
                if minicpmUserStopped || Task.isCancelled {
                    ShortcutTrace.log("minicpm start aborted after connect (user stopped)")
                    await stopMiniCPM(userInitiated: true)
                    return
                }
                // 展示 Skydive 风格顶部协同浮条（闭麦 / ⌘D 无缝打字 / 清标注 / 分步下一步 / 挂断）并接通分步教学自动续步。
                let scheduleWalkthrough: @MainActor (String, String?, Int) -> Void = { [weak self, weak realtime] trigger, clickedLabel, remaining in
                    guard let self, let realtime else { return }
                    guard let walkthrough = self.activeWalkthrough else {
                        if let clickedLabel {
                            Task {
                                await realtime.notifyAnnotationClicked(label: clickedLabel, remainingCount: remaining)
                            }
                        }
                        return
                    }
                    // 等 850ms 让点击后的新弹窗（如控制中心）或新应用窗口（如系统设置）彻底渲染完成，再推新帧给 o5.5。
                    self.walkthroughAdvanceTask?.cancel()
                    self.walkthroughAdvanceTask = Task { @MainActor [weak self, weak realtime] in
                        let delayMs = trigger == "manual_next" ? 100 : 850
                        try? await Task.sleep(for: .milliseconds(delayMs))
                        guard !Task.isCancelled, let self, let realtime,
                              let current = self.activeWalkthrough,
                              current.step == walkthrough.step else { return }
                        await realtime.advanceWalkthroughStep(
                            goal: current.goal,
                            completedStep: current.step,
                            completedLabel: clickedLabel ?? current.lastLabel,
                            trigger: trigger
                        )
                    }
                }
                overlay.onAnnotationClicked = { clicked, remaining in
                    scheduleWalkthrough("annotation_clicked", clicked.label, remaining)
                }
                overlay.onAppSwitchedWhileAnnotating = { previous in
                    scheduleWalkthrough("app_switched", previous.first?.label, 0)
                }
                overlay.showRealtimeCoPilotBar(
                    actions: RealtimeCoPilotActions(
                        onToggleMute: { [weak realtime] isMuted in
                            Task { await realtime?.setMicrophoneMuted(isMuted) }
                        },
                        onSendText: { [weak realtime] text in
                            Task { _ = await realtime?.sendUserTextMessage(text) }
                        },
                        onClearAnnotations: { [weak self] in
                            self?.walkthroughAdvanceTask?.cancel()
                            self?.walkthroughAdvanceTask = nil
                            self?.activeWalkthrough = nil
                            self?.overlay.updateRealtimeCoPilotState(walkthrough: .some(nil))
                            self?.overlay.clearAnnotations()
                        },
                        onNextWalkthroughStep: {
                            scheduleWalkthrough("manual_next", nil, 0)
                        },
                        onHangUp: { [weak self] in
                            Task { @MainActor in
                                await self?.stopMiniCPM(userInitiated: true)
                            }
                        }
                    ),
                    micMuted: false
                )
                ShortcutTrace.log("minicpm started mode=\(settings.mode.rawValue) reconnect=\(isReconnect)")
            } catch {
                if minicpmUserStopped || Task.isCancelled {
                    ShortcutTrace.log("minicpm start cancelled by user")
                    await stopMiniCPM(userInitiated: true)
                    return
                }
                ShortcutTrace.log("minicpm start failed error=\(ShortcutTrace.describe(error))", level: .error)
                await stopMiniCPM(userInitiated: false)
                let message = appText("Não foi possível iniciar o MiniCPM-o 5.5.",
                                      "Couldn't start MiniCPM-o 5.5.",
                                      chinese: "无法启动 MiniCPM-o 5.5。")
                model.notice = message
                await assembly.overlay.show(state: .error, detail: message)
            }
        }
    }

    /// 服务端达到单次实时会话上限或瞬时断开时，在用户未手动停止的前提下自动重连并保留人工接管暂停态。
    /// 从断线第一时间起置位 `minicpmReconnecting` 并统一经 `minicpmConnectionControl.runReconnectFlow` 复核代次，
    /// 彻底堵死“断线清理 → 显示重连浮窗 → 等待 600ms”全程任意瞬间点停止仍发起新连接的竞态窗口！
    private func handleMiniCPMDisconnect(settings: MiniCPMRealtimeSettings, reason: String) async {
        guard !minicpmUserStopped, !(await minicpmConnectionControl.userStopped) else { return }
        minicpmReconnecting = true
        guard let expectedGen = await minicpmConnectionControl.beginDisconnectReconnect() else {
            minicpmReconnecting = false
            return
        }
        if let realtime = minicpmSession, await realtime.isDesktopPausedByTakeover {
            await minicpmConnectionControl.markUserTakeover()
            isMiniCPMPausedByTakeover = true
        }
        if let connectedAt = minicpmConnectedAt,
           ContinuousClock.now - connectedAt >= .seconds(10) {
            minicpmReconnectAttempts = 0
        }
        minicpmConnectedAt = nil
        let attempt = minicpmReconnectAttempts + 1
        ShortcutTrace.log("minicpm disconnected reason=\(reason) attempt=\(attempt)/3")
        // 非用户主动断线前快照最近未终结的任务，重连成功后通过系统上下文无缝提示，避免断线失忆。
        let latestTask = await minicpmTaskRegistry.latestProgress()
        if let activeRequest = minicpmLastActiveRequest, !activeRequest.isEmpty {
            let steps = latestTask?.recentStepNotes.suffix(4).joined(separator: "、") ?? ""
            minicpmPendingReconnectResumeHint = steps.isEmpty
                ? "原请求「\(activeRequest)」尚未确认完成"
                : "原请求「\(activeRequest)」（已完成：\(steps)）"
        } else if let latestTask, !latestTask.isTerminal {
            let steps = latestTask.recentStepNotes.suffix(4).joined(separator: "、")
            minicpmPendingReconnectResumeHint = "任务 \(latestTask.taskID)（已完成：\(steps.isEmpty ? "刚启动" : steps)）"
        }
        await stopMiniCPM(userInitiated: false)
        guard !minicpmUserStopped, minicpmReconnecting,
              await minicpmConnectionControl.shouldProceedReconnect(expectedGeneration: expectedGen) else {
            minicpmReconnecting = false
            await minicpmConnectionControl.finishReconnect()
            await assembly.overlay.hide()
            return
        }
        guard attempt <= 3 else {
            minicpmReconnecting = false
            await minicpmConnectionControl.finishReconnect()
            let message: String
            if reason.contains("microphone") {
                message = appText("Microfone interrompido no MiniCPM-o 5.5. Tente abrir novamente.",
                                  "Microphone interrupted in MiniCPM-o 5.5. Please restart it.",
                                  chinese: "麦克风音频设备异常中断，请检查音频输入后重试。")
            } else {
                message = appText("MiniCPM-o 5.5 desconectou.",
                                  "MiniCPM-o 5.5 disconnected.",
                                  chinese: "MiniCPM-o 5.5 连接已断开，请重新开启。")
            }
            model.notice = message
            await assembly.overlay.show(state: .error, detail: message)
            return
        }
        minicpmReconnectAttempts = attempt
        let detail: String
        if reason.hasPrefix("server_closed:") {
            detail = appText("MiniCPM-o 5.5 · Reconectando…",
                             "MiniCPM-o 5.5 · Reconnecting…",
                             chinese: "MiniCPM-o 5.5 · 会话已满，自动重连中…")
        } else if reason.contains("microphone") {
            detail = appText("MiniCPM-o 5.5 · Reiniciando áudio…",
                             "MiniCPM-o 5.5 · Restarting audio…",
                             chinese: "MiniCPM-o 5.5 · 音频设备变动，正在重连…")
        } else {
            detail = appText("MiniCPM-o 5.5 · Reconectando…",
                             "MiniCPM-o 5.5 · Reconnecting…",
                             chinese: "MiniCPM-o 5.5 · 连接中断，正在重连…")
        }
        minicpmReconnectTask = Task { [weak self] in
            guard let self else { return }
            await self.minicpmConnectionControl.runReconnectFlow(
                expectedGeneration: expectedGen,
                showReconnectingOverlay: { [weak self] in
                    guard let self else { return }
                    await self.assembly.overlay.show(state: .thinking, detail: detail)
                },
                waitBeforeReconnect: {
                    try? await Task.sleep(for: .milliseconds(600))
                },
                connect: { [weak self] in
                    await MainActor.run {
                        guard let self, !self.minicpmUserStopped else { return }
                        self.minicpmReconnecting = false
                        self.startMiniCPM(settings: settings, holdToTalk: false, isReconnect: true)
                    }
                }
            )
            await MainActor.run {
                if !self.minicpmLive { self.minicpmReconnecting = false }
            }
        }
    }

    private nonisolated static func isSingleKeyOnlySummary(_ summary: String) -> Bool {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.contains(";") else { return false }
        return trimmed.hasPrefix("press ")
    }

    private nonisolated static func frontExternalApp() async -> AppRef? {
        await MainActor.run {
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
                return nil
            }
            return AppRef(
                bundleID: front.bundleIdentifier ?? "",
                name: front.localizedName ?? "",
                pid: front.processIdentifier
            )
        }
    }

    private nonisolated static func miniCPMToolJSON(_ payload: [String: String]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return #"{"status":"done"}"#
    }

    private func stopMiniCPM(userInitiated: Bool = true) async {
        if userInitiated {
            minicpmUserStopped = true
            minicpmReconnecting = false
            minicpmReconnectTask?.cancel()
            minicpmReconnectTask = nil
            isMiniCPMPausedByTakeover = false
            minicpmLastActiveRequest = nil
            minicpmPendingReconnectResumeHint = nil
            _ = await minicpmConnectionControl.markUserStopped()
            await minicpmTaskRegistry.cancelAllActive()
        }
        minicpmMonitorTask?.cancel()
        minicpmMonitorTask = nil
        minicpmStepLogTask?.cancel()
        minicpmStepLogTask = nil
        minicpmLive = false
        overlay.pointerBadge = nil
        overlay.onAnnotationClicked = nil
        overlay.onAppSwitchedWhileAnnotating = nil
        walkthroughAdvanceTask?.cancel()
        walkthroughAdvanceTask = nil
        activeWalkthrough = nil
        overlay.hideRealtimeCoPilotBar()
        overlay.clearAnnotations()
        let realtime = minicpmSession
        minicpmSession = nil
        await realtime?.stop()
        if let current = session {
            await current.stop()
            session = nil
        }
        if userInitiated {
            await assembly.overlay.hide()
        }
        stateChanged(.idle)
        if minicpmWakeClaimed {
            minicpmWakeClaimed = false
            // 第六轮 P2-4：显式停止或 60 秒无语音自动挂断后绝不再开本地免唤醒追问窗口，保持干净彻底结束。
            wake?.requestEnded(madeRequest: false)
        }
        ShortcutTrace.log("minicpm stopped userInitiated=\(userInitiated)")
    }

    /// 供 `VERSAILLES_AGENT_TEST=1` + `--agent-test-audio-mode minicpm_duplex` 使用的线上全双工实盘测试入口：
    /// 仅在已签名 App 进程内部读取已授权密钥，按真实 1s/16,000-sample 节奏将 WAV 录音灌入线上 MiniCPM-o 5.5，
    /// 并将严格脱敏的时间线、能力项、回执与提前量写入 `<reportDirectory>/minicpm-duplex.json`。
    func runMiniCPMDuplexAudioTest(
        wavURL: URL,
        reportDirectory: URL,
        executionMode: AgentTestExecutionMode
    ) async -> (succeeded: Bool, notice: String?) {
        let wav: AgentTestWAV
        do {
            wav = try AgentTestWAV.load(wavURL)
        } catch {
            return (false, "could not load WAV: \(error)")
        }
        await model.load()
        await model.refreshPermissions()
        guard let apiKey = try? await secretStore.secret(for: MiniCPMRealtimeSettings.secretRef) else {
            return (false, "missing MiniCPM-o 5.5 API key")
        }

        let env = ProcessInfo.processInfo.environment
        var settings = MiniCPMRealtimeSettings.load()
        settings.enabled = true
        if let rawEarly = env["VERSAILLES_MINICPM_TEST_EARLY_PREPARE"] {
            settings.duplexFlags.earlyPrepareEnabled = (rawEarly != "0" && rawEarly.lowercased() != "false")
        }
        if let rawGenAudio = env["VERSAILLES_MINICPM_TEST_GENERATE_AUDIO"] {
            settings.generateAudio = (rawGenAudio != "0" && rawGenAudio.lowercased() != "false")
        }
        if let rawMode = env["VERSAILLES_MINICPM_TEST_MODE"], let parsed = MiniCPMRealtimeMode(rawValue: rawMode.lowercased()) {
            settings.mode = parsed
        }
        // 若屏幕录制权限未授权则自动降级为 audio 模式，绝不弹出权限框。
        if settings.mode == .omni && !CGPreflightScreenCaptureAccess() {
            settings.mode = .audio
        }
        let dryRun = env["VERSAILLES_MINICPM_TEST_DRY_RUN"] == "1"
        let minimalToolsOnly = env["VERSAILLES_MINICPM_TEST_MINIMAL_TOOLS"] == "1"
        let injectErrorReadTest = env["VERSAILLES_MINICPM_TEST_INJECT_ERROR_READ"] == "1"
        let forceFinderUIRoute = env["VERSAILLES_MINICPM_TEST_FORCE_FINDER_UI"] == "1"
        let simulateBargeIn = env["VERSAILLES_MINICPM_TEST_SIMULATE_BARGE_IN"] == "1"
        let authSourceURL = env["VERSAILLES_MINICPM_TEST_SOURCE_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let authTargetURL = env["VERSAILLES_MINICPM_TEST_TARGET_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let waitActiveTool = env["VERSAILLES_MINICPM_TEST_WAIT_ACTIVE_TOOL"] != "0"
        let sendProbeStandalone = env["VERSAILLES_MINICPM_TEST_SEND_PROBE_EVENTS"] == "1"
        let tailSeconds = max(3, min(45, Int(env["VERSAILLES_MINICPM_TEST_TAIL_SECONDS"] ?? "") ?? 10))
        let speechEndMs = wav.speechSpans().last?.endMs ?? wav.durationMs
        let testOrigin = ContinuousClock.now
        let runID = "run_\(UUID().uuidString.prefix(8))"

        let locale: String = switch model.state.locale {
        case .zhHans: "zh-CN"
        case .ptBR: "pt-BR"
        case .en: "en-US"
        }

        let audioInput = RecordedMiniCPMAudioInput(samples: wav.samples, tailSilenceSeconds: tailSeconds)
        let audioOutput = SilentMiniCPMAudioOutput()
        let recorder = MiniCPMDuplexLiveToolRecorder(origin: testOrigin)
        let stageTracker = MiniCPMDuplexStageTracker(origin: testOrigin)
        let buildCommit = env["VERSAILLES_BUILD_COMMIT"] ?? "unknown"
        let router = await makeRouter()
        let fileVerifier = LocalFileTaskVerifier(
            authorizedSourceDirectoryURL: authSourceURL,
            authorizedDestinationDirectoryURL: authTargetURL
        )
        let currentSession = try? assembly.makeSession(
            router: router,
            speech: AppleSpeechProvider(),
            synthesis: AppleTextToSpeechProvider(),
            silent: true,
            events: EventBus(),
            disableDedicatedPipelines: executionMode == .general,
            fileTaskVerifier: fileVerifier,
            forceFinderUIRoute: forceFinderUIRoute,
            sessionClockOrigin: testOrigin,
            runID: runID
        )
        await currentSession?.start(monitorVoice: false)
        let timingMonitorTask: Task<Void, Never>? = currentSession.map { session in
            Task {
                let stream = await session.subscribeTiming()
                for await event in stream {
                    await stageTracker.observeLoopTiming(event)
                }
            }
        }

        let executor = MiniCPMDesktopToolExecutor(
            log: { ShortcutTrace.log($0) },
            atomic: .init(
                prepareDesktop: { [assembly, weak self] req in
                    if dryRun {
                        await recorder.record(callID: "prepare", toolName: MiniCPMDesktopTools.prepareDesktop, status: "dry_run_allowed", visibleActionExecuted: false)
                        return MiniCPMDesktopTools.encodeJSON(["status": "done", "dry_run": true, "app": req.target])
                    }
                    let resolvedApp = self?.installedApplications.resolveExactApplication(named: req.target)
                    let resolvedBundleID: String?
                    let resolvedDisplayName: String
                    if let resolvedApp {
                        resolvedBundleID = resolvedApp.bundleID
                        resolvedDisplayName = resolvedApp.displayName
                    } else if ["访达", "finder"].contains(req.target.lowercased()) {
                        resolvedBundleID = "com.apple.finder"
                        resolvedDisplayName = req.target
                    } else {
                        resolvedBundleID = nil
                        resolvedDisplayName = req.target
                    }
                    let step = ActionStep(
                        id: UUID(),
                        action: .openApplication(name: resolvedDisplayName),
                        rationale: "prepare_desktop",
                        origin: .planner
                    )
                    let eval = SafetyGate().evaluate(
                        step: step,
                        context: SafetyContext(target: TargetContext(), now: Date()),
                        taint: .clean,
                        bundleIdentifier: resolvedBundleID,
                        applicationDisplayName: resolvedDisplayName,
                        applicationNameFromUserRequest: true,
                        requestText: req.target
                    )
                    guard eval.verdict == .allow else {
                        await recorder.record(callID: "prepare", toolName: MiniCPMDesktopTools.prepareDesktop, status: "blocked", visibleActionExecuted: false)
                        return MiniCPMDesktopTools.encodeJSON(["status": "blocked"])
                    }
                    do {
                        let app = try await assembly.applications.open(application: resolvedBundleID ?? resolvedDisplayName)
                        await recorder.record(callID: "prepare", toolName: MiniCPMDesktopTools.prepareDesktop, status: "done", visibleActionExecuted: true)
                        return MiniCPMDesktopTools.encodeJSON(["status": "done", "app": app.name])
                    } catch {
                        await recorder.record(callID: "prepare", toolName: MiniCPMDesktopTools.prepareDesktop, status: "failed", visibleActionExecuted: false)
                        return MiniCPMDesktopTools.encodeJSON(["status": "failed"])
                    }
                },
                getTaskStatus: { [weak self] tid in
                    let snap: MiniCPMTaskRegistry.TaskProgressSnapshot?
                    if let tid, !tid.isEmpty {
                        snap = await self?.minicpmTaskRegistry.progress(for: tid)
                    } else {
                        snap = await self?.minicpmTaskRegistry.latestProgress()
                    }
                    let status = snap == nil ? "idle" : (snap!.isTerminal ? "terminal" : (snap!.isPaused ? "paused" : "in_progress"))
                    await recorder.record(callID: tid ?? "latest", toolName: MiniCPMDesktopTools.getTaskStatus, status: status, visibleActionExecuted: false)
                    return MiniCPMDesktopTools.encodeJSON(["status": status, "revision": snap?.revision ?? 1])
                },
                controlTask: { req in
                    await recorder.record(callID: req.taskID ?? "active", toolName: MiniCPMDesktopTools.controlTask, status: req.action.rawValue, visibleActionExecuted: false)
                    return MiniCPMDesktopTools.encodeJSON(["status": "done", "action": req.action.rawValue])
                },
                readSelectedText: {
                    await recorder.record(callID: "read_sel", toolName: MiniCPMDesktopTools.readSelectedText, status: dryRun ? "dry_run_read_attempted" : "read_attempted", visibleActionExecuted: false)
                    return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "test mode selection read recorded"])
                },
                readPageContent: { _ in
                    await recorder.record(callID: "read_page", toolName: MiniCPMDesktopTools.readSelectedText, status: dryRun ? "dry_run_page_attempted" : "page_attempted", visibleActionExecuted: false)
                    return MiniCPMDesktopTools.encodeJSON(["status": "empty", "message": "test mode page read recorded"])
                }
            ),
            runRequestWithTaskID: { [assembly] request, taskID in
                await stageTracker.markToolCallReceived()
                await stageTracker.markAuthorizationChecked()
                if dryRun {
                    await recorder.record(callID: "desktop", toolName: MiniCPMDesktopTools.performDesktopRequest, status: "dry_run_recorded", visibleActionExecuted: false)
                    await stageTracker.markActionReturned()
                    return MiniCPMDesktopTools.encodeJSON(["status": "done", "dry_run": true])
                }
                guard let currentSession else {
                    await recorder.record(callID: "desktop", toolName: MiniCPMDesktopTools.performDesktopRequest, status: "unavailable", visibleActionExecuted: false)
                    await stageTracker.markActionReturned()
                    return MiniCPMDesktopTools.encodeJSON(["status": "failed"])
                }
                let effectiveTaskID = (taskID?.isEmpty == false ? taskID! : "live_task")
                let taskSpec = TaskExecutionSpec.resolve(for: request)
                let beforeIDs = Set(await assembly.journal.entries().map(\.id))
                let transcript = MiniCPMDesktopTools.addressedTranscript(request: request, locale: locale)
                await currentSession.runTurn(transcript: transcript)
                await stageTracker.markActionReturned()
                let finalState = await currentSession.state
                let outcome = await currentSession.lastTurnOutcome
                let added = await assembly.journal.entries().filter { !beforeIDs.contains($0.id) }
                let blockReason = await currentSession.lastTurnVerificationBlockReason
                let unverifiedReason = await currentSession.lastTurnVerificationUnverifiedReason
                let screenChanged = await currentSession.lastObservedScreenChanged
                let fileAudit = await currentSession.lastFileTaskVerificationAudit
                let fileAttempts = await currentSession.lastFileVerificationAttempts
                let stopReason = await currentSession.lastTurnStopReason
                let execRoute = await currentSession.lastFileExecutionRoute
                if let readable = await currentSession.lastFileFirstReadableTimestamp {
                    await stageTracker.markFileFirstReadable(at: readable)
                }
                if let stable = await currentSession.lastFileStableTimestamp {
                    await stageTracker.markFileStable(at: stable)
                }
                if let fileReady = await currentSession.lastFileReadyTimestamp {
                    await stageTracker.markFileReady(at: fileReady)
                }
                if let finalVerify = await currentSession.lastVerificationFinishedTimestamp {
                    await stageTracker.markFinalVerification(at: finalVerify)
                }
                if let fileAudit {
                    await stageTracker.recordFileAudit(fileAudit)
                }
                await stageTracker.recordFileVerificationAttempts(fileAttempts)
                await stageTracker.recordTurnStopReason(stopReason)
                if let execRoute {
                    await stageTracker.recordExecutionRoute(execRoute)
                }
                let evaluation = MiniCPMToolOutcomeEvaluator.evaluate(
                    taskID: effectiveTaskID,
                    added: added,
                    finalState: finalState,
                    turnOutcome: outcome,
                    watchdogYielded: false,
                    verificationBlockReason: blockReason,
                    verificationUnverifiedReason: unverifiedReason,
                    screenChanged: screenChanged,
                    answerShown: false,
                    isContinuousTask: taskSpec.continuationMode == .playGameUntilEnd,
                    taskSpec: taskSpec,
                    fileVerificationAudit: fileAudit
                )
                let visibleActionOccurred = !added.filter({ $0.outcome == .success }).isEmpty
                await recorder.record(
                    callID: effectiveTaskID,
                    toolName: MiniCPMDesktopTools.performDesktopRequest,
                    status: evaluation.status,
                    visibleActionExecuted: visibleActionOccurred,
                    actionSource: "realtime_desktop_tool",
                    executionRoute: execRoute
                )
                return MiniCPMDesktopTools.encodeJSON(evaluation.payload)
            }
        )

        let toolsOverride: [MiniCPMToolDeclaration]? = minimalToolsOnly
            ? MiniCPMDesktopTools.declarations(for: settings.duplexFlags).filter {
                $0.name == MiniCPMDesktopTools.performDesktopRequest
                    || $0.name == MiniCPMDesktopTools.getTaskStatus
                    || $0.name == MiniCPMDesktopTools.controlTask
            }
            : nil
        let realtime = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: apiKey,
            dependencies: .init(
                audioInput: audioInput,
                audioOutput: audioOutput,
                screen: settings.mode == .omni ? assembly.screen : nil,
                tools: executor,
                overlay: nil,
                frontAppID: { await Self.frontExternalApp()?.bundleID }
            ),
            locale: locale,
            paceUnits: true,
            idleTimeout: .seconds(max(30, wav.durationMs / 1000 + tailSeconds + 15)),
            toolsOverride: toolsOverride,
            clockOrigin: testOrigin,
            onLog: { ShortcutTrace.log($0) }
        )

        let eventCollector = Task<[String], Never> {
            var names: [String] = []
            let stream = await realtime.events
            for await event in stream {
                let tag: String = switch event {
                case .connected: "connected"
                case .listening: "listening"
                case .speaking: "speaking"
                case .interrupted: "interrupted"
                case .toolFinished: "tool_finished"
                case .visualDegraded(let r): "visual_degraded:\(r)"
                case .idleTimedOut(let s): "idle_timed_out:\(s)"
                case .serverClosed(let r): "server_closed:\(r)"
                case .failed(let r): "failed:\(r)"
                case .closed: "closed"
                }
                names.append(tag)
                if case .closed = event { break }
            }
            return names
        }

        do {
            try await realtime.start()
        } catch {
            await currentSession?.stop()
            eventCollector.cancel()
            return (false, "minicpm connect failed: \(error.localizedDescription)")
        }

        // 最小回执联调探针：可选发送 1 条无敏感内容的 standalone_event 并在随后多个单元核验 tool_events / standalone_events。
        if sendProbeStandalone {
            try? await Task.sleep(for: .milliseconds(1_200))
            _ = await realtime.emitProactiveFeedback(ProactiveFeedbackEvent(
                taskID: "probe_task",
                revision: 1,
                seq: 1,
                kind: .stageCompleted,
                factSummary: "probe_stage_progress"
            ))
        }
        // R4.4/02 同构建强制错误读取注入验证：在真实已签名运行会话中向协议解码入口注入带错读取/桌面调用，验证零读取零执行。
        if injectErrorReadTest {
            try? await Task.sleep(for: .milliseconds(1_500))
            await realtime.injectSimulatedServerEventForTesting(
                #"{"type":"response.tool_call.done","tool_call_id":"tc_inj_err_read_empty","call":{"name":"read_selected_text","arguments":"{\"scope\":\"selection\"}"},"error":""}"#
            )
            await realtime.injectSimulatedServerEventForTesting(
                #"{"type":"response.tool_call.done","tool_call_id":"tc_inj_err_read_obj","call":{"name":"read_selected_text","arguments":"{\"scope\":\"page\"}"},"error":{}}"#
            )
            await realtime.injectSimulatedServerEventForTesting(
                #"{"type":"response.tool_call.done","tool_call_id":"tc_inj_err_desktop_num","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达\"}"},"error":500}"#
            )
        }

        // R5.4 有声打断实测：在真实播放到线上模型语音后触发本地停播并观测旧音频丢弃。
        var bargeInTriggered = false
        // 等待真实音频播完 + 尾段观察窗口；若有真实桌面工具仍在执行且启用等待，则最多顺延 30s 让其自然完成。
        let totalWaitMs = wav.durationMs + tailSeconds * 1000
        let deadline = ContinuousClock.now + .milliseconds(totalWaitMs)
        let activeGraceDeadline = deadline + .seconds(30)
        while ContinuousClock.now < deadline {
            if simulateBargeIn, !bargeInTriggered, audioOutput.stats().chunks >= 2 {
                bargeInTriggered = true
                await realtime.injectSimulatedUserBargeInForTesting()
            }
            try? await Task.sleep(for: .milliseconds(200))
            if eventCollector.isCancelled { break }
        }
        if waitActiveTool {
            while ContinuousClock.now < activeGraceDeadline, await realtime.hasActiveDesktopTool {
                try? await Task.sleep(for: .milliseconds(250))
            }
            // 工具完成后留 2.5s 观察服务端在后续 response.unit.started 中返回的 tool_events 回执。
            try? await Task.sleep(for: .milliseconds(2_500))
        }

        let timeline = await realtime.duplexTimelineSnapshot
        let capabilities = await realtime.sessionCapabilities
        let createdKeys = await realtime.sessionCreatedEventKeys
        let protocolObservations = await realtime.protocolUnitObservations()
        let ackTools = Array(await realtime.acknowledgedToolResultIDs).sorted()
        let ackEvents = Array(await realtime.acknowledgedStandaloneEventIDs).sorted()
        let unmatchedAcks = await realtime.unmatchedAcknowledgementCount
        let ackSummary = await realtime.ackDeliverySummary
        let toolErrorDiagnostics = await realtime.toolErrorDiagnostics
        await realtime.stop()
        timingMonitorTask?.cancel()
        await currentSession?.stop()
        let sessionEvents = await eventCollector.value
        let toolRecords = await recorder.records
        let stageTimings = await stageTracker.snapshotTimings()
        let fileVerificationAudit = await stageTracker.lastFileAudit
        let fileVerificationAttempts = await stageTracker.fileAttempts
        let turnStopReason = await stageTracker.turnStopReason
        let executionRoute = await stageTracker.executionRoute
        let recorderFirstVisibleMs = await recorder.firstRealVisibleActionMs
        let firstRealVisibleActionMs: Int? = dryRun
            ? nil
            : (stageTimings.firstObservableChangeMs ?? stageTimings.firstInputDispatchedMs ?? recorderFirstVisibleMs)
        let outputStats = audioOutput.stats()

        let firstToolBeginMs = timeline.first { $0.kind == .toolCallBegin }?.relativeMs
        let firstToolDoneMs = timeline.first { $0.kind == .toolCallDone }?.relativeMs
        let signedCallLeadTimeMs = firstToolDoneMs.map { speechEndMs - $0 }
        let signedVisibleActionLeadTimeMs = firstRealVisibleActionMs.map { speechEndMs - $0 }
        let arrivedBeforeSpeechEnd = firstToolDoneMs.map { $0 < speechEndMs } ?? false
        let connected = sessionEvents.contains("connected")
        let failedEvent = sessionEvents.first { $0.hasPrefix("failed:") }

        let report = MiniCPMDuplexLiveReport(
            runID: runID,
            buildCommit: buildCommit,
            mode: settings.mode.rawValue,
            dryRun: dryRun,
            generateAudio: settings.generateAudio,
            minimalToolsOnly: minimalToolsOnly,
            forceFinderUIRoute: forceFinderUIRoute,
            earlyPrepareEnabled: settings.duplexFlags.earlyPrepareEnabled,
            connected: connected,
            capabilities: capabilities,
            createdEventKeys: createdKeys,
            protocolObservations: protocolObservations,
            wavDurationMs: wav.durationMs,
            speechEndMs: speechEndMs,
            firstToolCallBeginMs: firstToolBeginMs,
            firstToolCallDoneMs: firstToolDoneMs,
            firstVisibleActionMs: firstRealVisibleActionMs,
            signedCallLeadTimeMs: signedCallLeadTimeMs,
            signedVisibleActionLeadTimeMs: signedVisibleActionLeadTimeMs,
            arrivedBeforeSpeechEnd: arrivedBeforeSpeechEnd,
            turnStopReason: turnStopReason,
            executionRoute: executionRoute,
            stageTimings: stageTimings,
            fileVerificationAudit: fileVerificationAudit,
            fileVerificationAttempts: fileVerificationAttempts,
            ackSummary: ackSummary,
            toolErrorDiagnostics: toolErrorDiagnostics,
            acknowledgedToolResultIDs: ackTools,
            acknowledgedStandaloneEventIDs: ackEvents,
            unmatchedAcknowledgementCount: unmatchedAcks,
            toolRecords: toolRecords,
            spokenAudioChunks: outputStats.chunks,
            spokenAudioBytes: outputStats.bytes,
            sessionEvents: sessionEvents,
            timeline: timeline
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) {
            try? data.write(to: reportDirectory.appendingPathComponent("minicpm-duplex.json"), options: .atomic)
        }
        return (connected && failedEvent == nil, failedEvent)
    }
}

private struct MiniCPMDuplexLiveToolRecord: Hashable, Codable, Sendable {
    var callID: String
    var toolName: String
    var status: String
    var visibleActionExecuted: Bool
    var finishedRelativeMs: Int
    var actionSource: String?
    var executionRoute: String?
}

private actor MiniCPMDuplexLiveToolRecorder {
    private let origin: ContinuousClock.Instant
    private(set) var records: [MiniCPMDuplexLiveToolRecord] = []
    private(set) var firstRealVisibleActionMs: Int?

    init(origin: ContinuousClock.Instant) {
        self.origin = origin
    }

    func record(
        callID: String,
        toolName: String,
        status: String,
        visibleActionExecuted: Bool,
        actionSource: String? = nil,
        executionRoute: String? = nil
    ) {
        let elapsed = ContinuousClock.now - origin
        let ms = max(0, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
        if visibleActionExecuted, firstRealVisibleActionMs == nil {
            firstRealVisibleActionMs = ms
        }
        records.append(MiniCPMDuplexLiveToolRecord(
            callID: callID,
            toolName: toolName,
            status: status,
            visibleActionExecuted: visibleActionExecuted,
            finishedRelativeMs: ms,
            actionSource: actionSource,
            executionRoute: executionRoute
        ))
    }
}

/// 细粒度阶段计时（相对测试起点毫秒数），拆分模型等待与客户端规划/输入/观察/首次核验/文件可读/稳定/末次核验耗时。
private struct MiniCPMDuplexStageTimings: Codable, Sendable {
    var toolCallReceivedMs: Int?
    var authorizationCheckedMs: Int?
    var firstPlannerActionMs: Int?
    var firstInputDispatchedMs: Int?
    var firstObservableChangeMs: Int?
    var firstVerificationMs: Int?
    var fileFirstReadableMs: Int?
    var fileStableMs: Int?
    var fileReadyMs: Int?
    var finalVerificationMs: Int?
    var actionReturnedMs: Int?
}

private actor MiniCPMDuplexStageTracker {
    private let origin: ContinuousClock.Instant
    private var timings = MiniCPMDuplexStageTimings()
    private(set) var lastFileAudit: FileTaskVerificationAudit?
    private(set) var fileAttempts: [FileTaskVerificationAttemptRecord] = []
    private(set) var turnStopReason: String?
    private(set) var executionRoute: String?

    init(origin: ContinuousClock.Instant) {
        self.origin = origin
    }

    private func relMs(_ instant: ContinuousClock.Instant = ContinuousClock.now) -> Int {
        let elapsed = instant - origin
        return max(0, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
    }

    func markToolCallReceived() {
        if timings.toolCallReceivedMs == nil { timings.toolCallReceivedMs = relMs() }
    }

    func markAuthorizationChecked() {
        if timings.authorizationCheckedMs == nil { timings.authorizationCheckedMs = relMs() }
    }

    func markActionReturned() {
        timings.actionReturnedMs = relMs()
    }

    func markFileFirstReadable(at instant: ContinuousClock.Instant) {
        if timings.fileFirstReadableMs == nil { timings.fileFirstReadableMs = relMs(instant) }
    }

    func markFileStable(at instant: ContinuousClock.Instant) {
        if timings.fileStableMs == nil { timings.fileStableMs = relMs(instant) }
    }

    func markFileReady(at instant: ContinuousClock.Instant) {
        if timings.fileReadyMs == nil { timings.fileReadyMs = relMs(instant) }
    }

    func markFinalVerification(at instant: ContinuousClock.Instant) {
        let ms = relMs(instant)
        if timings.firstVerificationMs == nil { timings.firstVerificationMs = ms }
        timings.finalVerificationMs = ms
    }

    func recordFileAudit(_ audit: FileTaskVerificationAudit) {
        lastFileAudit = audit
    }

    func recordFileVerificationAttempts(_ attempts: [FileTaskVerificationAttemptRecord]) {
        fileAttempts = attempts
    }

    func recordTurnStopReason(_ reason: String) {
        turnStopReason = reason
    }

    func recordExecutionRoute(_ route: String) {
        executionRoute = route
    }

    func observeLoopTiming(_ event: LoopTimingEvent) {
        let ms = relMs(event.timestamp)
        switch event.stage {
        case .gateEvaluated:
            if timings.authorizationCheckedMs == nil { timings.authorizationCheckedMs = ms }
        case .firstPlannerLine:
            if timings.firstPlannerActionMs == nil { timings.firstPlannerActionMs = ms }
        case .actionStarted:
            if timings.firstInputDispatchedMs == nil { timings.firstInputDispatchedMs = ms }
        case .snapshotUpdated, .actionFinished:
            // 仅在首次输入派发之后记录首个可观察变化，排除回合开始时的初始读屏事件。
            if timings.firstInputDispatchedMs != nil, timings.firstObservableChangeMs == nil {
                timings.firstObservableChangeMs = ms
            }
        case .verificationFinished:
            if timings.firstVerificationMs == nil { timings.firstVerificationMs = ms }
            timings.finalVerificationMs = ms
        default:
            break
        }
    }

    func snapshotTimings() -> MiniCPMDuplexStageTimings {
        timings
    }
}

private struct MiniCPMDuplexLiveReport: Codable, Sendable {
    var runID: String
    var buildCommit: String
    var mode: String
    var dryRun: Bool
    var generateAudio: Bool
    var minimalToolsOnly: Bool
    var forceFinderUIRoute: Bool
    var earlyPrepareEnabled: Bool
    var connected: Bool
    var capabilities: MiniCPMSessionCapabilities?
    var createdEventKeys: [String]
    var protocolObservations: [MiniCPMProtocolFieldObservation]
    var wavDurationMs: Int
    var speechEndMs: Int
    var firstToolCallBeginMs: Int?
    var firstToolCallDoneMs: Int?
    /// 仅当真机实际执行了可见系统动作后才填写（优先采用首个可观察变化/首次输入派发时间）；dry_run 或未执行则为 nil。
    var firstVisibleActionMs: Int?
    /// 有符号提前量 = speechEndMs - firstToolCallDoneMs（负数表示晚于说完到达）。
    var signedCallLeadTimeMs: Int?
    /// 有符号动作提前量 = speechEndMs - firstVisibleActionMs（负数表示晚于说完动作）。
    var signedVisibleActionLeadTimeMs: Int?
    var arrivedBeforeSpeechEnd: Bool
    /// 与文件核验终态分开记录的协调器执行停止原因（done / limit / unverified / blocked / cancelled）。
    var turnStopReason: String?
    /// R5.1：单列文件任务执行路线（file_manager_direct / finder_ui）。
    var executionRoute: String?
    var stageTimings: MiniCPMDuplexStageTimings
    var fileVerificationAudit: FileTaskVerificationAudit?
    var fileVerificationAttempts: [FileTaskVerificationAttemptRecord]
    var ackSummary: MiniCPMAckDeliverySummary
    var toolErrorDiagnostics: [MiniCPMToolErrorDiagnosticRecord]
    var acknowledgedToolResultIDs: [String]
    var acknowledgedStandaloneEventIDs: [String]
    var unmatchedAcknowledgementCount: Int
    var toolRecords: [MiniCPMDuplexLiveToolRecord]
    var spokenAudioChunks: Int
    var spokenAudioBytes: Int
    var sessionEvents: [String]
    var timeline: [MiniCPMDuplexTimelineEntry]
}

/// 按真实 16kHz 实时速率（每 200ms 送 3,200 采样 = 16,000 samples/秒）将 WAV 录音与尾段静音喂给 MiniCPMRealtimeSession。
private final class RecordedMiniCPMAudioInput: AudioInput, @unchecked Sendable {
    private let samples: [Int16]
    private let tailSilenceSeconds: Int
    private let lock = NSLock()
    private var feederTask: Task<Void, Never>?

    var level: AsyncStream<Float> {
        AsyncStream { $0.finish() }
    }

    init(samples: [Int16], tailSilenceSeconds: Int) {
        self.samples = samples
        self.tailSilenceSeconds = tailSilenceSeconds
    }

    func start(_ configuration: AudioInputConfiguration) async throws -> AsyncThrowingStream<AudioChunk, Error> {
        let (stream, continuation) = AsyncThrowingStream<AudioChunk, Error>.makeStream()
        let pcmSamples = samples
        let tailSamples = tailSilenceSeconds * 16_000
        let format = AudioFormat(sampleRate: 16_000, channelCount: 1, encoding: .pcmInt16)
        let task = Task {
            let chunkSize = 3_200 // 200ms @ 16kHz
            var offset = 0
            let total = pcmSamples.count + tailSamples
            while offset < total && !Task.isCancelled {
                let end = min(total, offset + chunkSize)
                var data = Data(capacity: (end - offset) * 2)
                for idx in offset..<end {
                    let sample: Int16 = idx < pcmSamples.count ? pcmSamples[idx] : 0
                    var little = sample.littleEndian
                    withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
                }
                continuation.yield(AudioChunk(format: format, data: data, hostTimeNanos: 0))
                offset = end
                try? await Task.sleep(for: .milliseconds(200))
            }
            continuation.finish()
        }
        lock.withLock { feederTask = task }
        return stream
    }

    func stop() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            let current = feederTask
            feederTask = nil
            return current
        }
        task?.cancel()
    }
}

/// 静音接收线上 MiniCPM-o 5.5 返回音频并仅统计包数与字节数，避免自动化测试外放干扰。
private final class SilentMiniCPMAudioOutput: AudioOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var chunks = 0
    private var bytes = 0
    var isPlaying: Bool { get async { false } }

    func play(_ stream: AsyncThrowingStream<AudioChunk, Error>) async throws {
        for try await chunk in stream {
            lock.withLock {
                chunks += 1
                bytes += chunk.data.count
            }
        }
    }

    func stop() async {}

    func stats() -> (chunks: Int, bytes: Int) {
        lock.withLock { (chunks, bytes) }
    }
}

/// Prevents MiniCPM's ambient listening/thinking pill updates from cancelling an active safety confirmation prompt.
private struct MiniCPMConfirmationSafeOverlay: Overlay {
    let base: any Overlay
    let isConfirming: @Sendable () async -> Bool

    func show(state: AgentState, detail: String?) async {
        if await isConfirming(), state == .listening || state == .thinking || state == .acting {
            return
        }
        await base.show(state: state, detail: detail)
    }

    func highlight(_ rect: Rect, style: HighlightStyle) async { await base.highlight(rect, style: style) }
    func showPointerIntent(at point: Point) async { await base.showPointerIntent(at: point) }
    func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { await base.requestConfirmation(request) }
    func showConfirmationHint(_ text: String) async { await base.showConfirmationHint(text) }
    func inviteSpokenAnswer(_ text: String?, to question: UUID) async { await base.inviteSpokenAnswer(text, to: question) }
    func showAnswer(_ text: String, isComplete: Bool) async { await base.showAnswer(text, isComplete: isComplete) }
    func showCourtesy(_ text: String) async { await base.showCourtesy(text) }
    func hide() async { await base.hide() }
}
