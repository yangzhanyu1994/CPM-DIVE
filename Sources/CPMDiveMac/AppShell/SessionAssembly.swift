import AppKit
import AVFoundation
import Foundation
import os
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime

/// Services shared by the routing port and the streaming planner.
public struct RoutingServices: Sendable {
    public let registry: ProviderRegistry
    public let fastPath: FastPathEngine
    public let prompt = PlannerPromptBuilder()
    public let parser = StreamingPlanParser()
    private let citedApplications: CitedApplicationFinder?
    /// What the person reads when a request needs a decision model and there is none.
    public var missingDecision: SpokenMessages.DecisionProblem = .notConfigured

    public init(registry: ProviderRegistry,
                applications: (any FastPathApplicationResolving)? = nil) {
        self.registry = registry
        citedApplications = applications.map {
            CitedApplicationFinder(applications: $0, openBundleIDs: {
                Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            })
        }
        var config = FastPathConfig.default
        config.appAliases["calculadora"] = "com.apple.calculator"
        config.appAliases["计算器"] = "com.apple.calculator"
        config.appAliases["calculator"] = "com.apple.calculator"
        config.appAliases["谷歌浏览器"] = "Google Chrome"
        config.appAliases["谷歌"] = "Google Chrome"
        // "abre o X": a short name that is no installed app opens the site the browsers' history knows by it. The
        // index refreshes in the background, at most every few minutes; a lookup never waits for it. The first one starts
        // when the app opens, once the setup is finished (`BrowserHistorySites.setupFinished`).
        let sites = BrowserHistorySites.shared
        if applications != nil { sites.refreshIfStale() }
        fastPath = FastPathEngine(
            config: config,
            appResolver: applications.map(Self.resolver)
        )
    }

    /// The installed apps, with what only the system knows of them.
    static func resolver(over applications: any FastPathApplicationResolving) -> any FastPathApplicationResolving {
        let sites = BrowserHistorySites.shared
        return DefaultBrowserApplicationResolver(base: applications, defaultBrowser: DefaultBrowser.current,
                                                 knownSite: { sites.site(named: $0) },
                                                 firstKnownSitesArrived: { await sites.firstIndexArrived() },
                                                 isRunning: RunningApplication.isRunning,
                                                 frontBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier })
    }

    public func makeRouter() async -> any TurnRouter {
        let decision = await registry.decisionProvider(requiring: [.decisionChoice, .decisionNoul])
        // Every connected text model in priority order: one that cannot answer (an old key, an expired
        // session) hands the turn to the next instead of ending it.
        let generators = await registry.generatorProviders(requiring: [.textGeneration, .streamingOutput])
        let generator = GeneratorFallback.make(generators)
        // Internal switch, off by default: with no text model, the Jev steps the
        // request over options built from the screen. The log line carries timings and counts only.
        let jevOnly = decision.flatMap { provider -> JevOnlyPlanner? in
            guard JevOnlySettings.isEnabled() else { return nil }
            return JevOnlyPlanner(decision: provider, fastPath: fastPath, onMetrics: { metrics in
                let ms = { (d: Duration?) in d.map { Int(Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15) } ?? -1 }
                let outcome = metrics.kind == .failed ? "error" : "ok"
                let imageFields = metrics.decisionDuration == nil ? "" : " hasImage=false imageBytes=0 outcome=\(outcome)"
                ShortcutTrace.log("jevonly: kind=\(metrics.kind.rawValue) clause=\(metrics.clauseIndex + 1)/\(metrics.clauseCount) "
                    + "options=\(metrics.optionCount) build_ms=\(ms(metrics.buildDuration)) "
                    + "decision_ms=\(ms(metrics.decisionDuration)) total_ms=\(ms(metrics.totalDuration))\(imageFields)", category: "jevonly")
            })
        }
        ShortcutTrace.log("router: decision=\(decision?.id.rawValue ?? "none") "
            + "planner=[\(generators.map(\.id.rawValue).joined(separator: ", "))] jevonly=\(jevOnly != nil)", category: "router")
        var engine = TurnRouterEngine(fastPath: fastPath,
            decisionProvider: decision, generator: generator, plannerPromptBuilder: prompt, planParser: parser,
            jevOnly: jevOnly)
        // 真机调优：带图思考偶发 6-10s 首字延迟，放宽首试超时至 14s 防止误熔断降级给无视觉备用模型盲点。
        engine.textModelWait = TextModelWaitLimits(
            firstText: .seconds(18),
            betweenText: .seconds(10),
            firstTextBeforeNewTry: .seconds(14)
        )
        // One line per text-model call: who answered, how fast, how it ended. Ids, times and tags only.
        engine.onPlannerCall = { report in ShortcutTrace.log(report.logLine, category: "router") }
        // One line per decision call: provider, model, ms, image metadata and outcome. No utterance or screen text.
        engine.onDecisionCall = { report in ShortcutTrace.log(report.logLine, category: "router") }
        // Each paid planner draft: started, reused by the final, or discarded with the reason. Counts only.
        engine.onSpeculation = { event in ShortcutTrace.log(event.logLine, category: "router") }
        // Screen commands ("tela cheia"): the menu step presses the front app's menu item by title. One line each.
        engine.menuCommand = AXMenuCommand()
        // A browser whose tab strip cannot be read is asked through its own tab search. One line each.
        engine.tabSearch = TabSearch(menu: AXMenuCommand(), surface: AXTabSearchSurface(),
                                     onReport: { report in ShortcutTrace.log(report.logLine, category: "router") })
        // The planner is told which of the apps named in the request exist here and whether they are open.
        engine.citedApplications = citedApplications
        engine.missingDecision = missingDecision
        engine.onScreenIntent = { report in ShortcutTrace.log(report.logLine, category: "router") }
        engine.onOrdinalGiveUp = { report in ShortcutTrace.log(report.logLine, category: "router") }
        // Off unless `Versailles.debug.logTranscripts` is set on this Mac: the text the grammar and the planner read.
        engine.onStageText = { stage, text in ShortcutTrace.transcripts.record(stage, text) }
        return InvokedRouter(engine: engine)
    }
}

/// The menu, settings, confirmation panel and overlay all run in the app process.
private enum ShellIdentity {
    static let pid = ProcessInfo.processInfo.processIdentifier
    static let bundles: Set<String> = {
        var ids: Set<String> = ["com.cpmdive.app", "dev.versailles.app", "dev.versailles.testhost"]
        if let bundle = Bundle.main.bundleIdentifier { ids.insert(bundle) }
        return ids
    }()
    static let agent = AgentProcessIdentity(pids: [pid], bundleIDPrefixes: bundles.sorted())
}

public protocol InvocationFastPathProviding {
    var invocationFastPath: FastPathEngine { get }
}

/// The router of one press of the shortcut.
public enum PressedRouter {
    /// Starts building it now and, as soon as it exists, opens its connections. Whoever awaits the value waits for the
    /// router, never for the network.
    public static func prepare(_ make: @escaping @Sendable () async -> any TurnRouter) -> Task<any TurnRouter, Never> {
        Task {
            let router = await make()
            Task { await router.warmUp() }
            return router
        }
    }
}

/// Runs its work the first time; whoever asks again, meanwhile or later, waits for that one.
private final class OnceTask: Sendable {
    private let task = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    func run(_ work: @escaping @Sendable () async -> Void) async {
        await task.withLock { task in
            if let task { return task }
            let started = Task { await work() }
            task = started
            return started
        }.value
    }
}

/// Preserve the invocation's privacy boundary during speculation and final routing.
struct InvokedRouter: TurnRouter, InvocationFastPathProviding, DirectTextWriting, EarlyRoundPlanning, ScreenlessRouting, TextGeneratorProviding {
    let engine: TurnRouterEngine
    private let warming = OnceTask()

    init(engine: TurnRouterEngine) { self.engine = engine }

    var invocationFastPath: FastPathEngine { engine.fastPath }
    var textGenerator: (any GeneratorProvider)? { engine.generator }

    func screenNeed(_ transcript: Transcript, context: RoutingContext) -> ScreenNeed {
        transcript.isFinal ? engine.screenNeed(transcript, context: context) : .wholeScreen
    }

    func settles(_ transcript: Transcript, on snapshot: AccessibilitySnapshot, context: RoutingContext) -> Bool {
        engine.settles(transcript, on: snapshot, context: context)
    }

    func needsNoModel(_ transcript: Transcript, on snapshot: AccessibilitySnapshot, context: RoutingContext) -> Bool {
        engine.needsNoModel(transcript, on: snapshot, context: context)
    }

    /// Direct writing uses the planner's own split and text model, fallback and limits included.
    private var writer: DirectTextWriter {
        DirectTextWriter(fastPath: engine.fastPath, generator: engine.generator,
                         limits: engine.textModelWait, onCall: engine.onPlannerCall)
    }

    func directWritingInstruction(for transcript: Transcript, snapshot: AccessibilitySnapshot?) -> String? {
        writer.directWritingInstruction(for: transcript, snapshot: nil)
    }

    func directWritingPlan(for transcript: Transcript, snapshot: AccessibilitySnapshot?) -> DirectWritePlan? {
        writer.directWritingPlan(for: transcript, snapshot: nil)
    }

    func directTextStream(instruction: String, locale: String) -> AsyncThrowingStream<String, Error>? {
        writer.directTextStream(instruction: instruction, locale: locale)
    }

    func directTextStream(instruction: String, locale: String, hasTitle: Bool) -> AsyncThrowingStream<String, Error>? {
        writer.directTextStream(instruction: instruction, locale: locale, hasTitle: hasTitle)
    }

    /// Once per router, that is, per press: the press asks for it, and so does the session when the pill opens.
    func warmUp() async {
        await warming.run { [engine] in
            async let grammar: Void? = engine.jevOnly?.prewarm()
            async let decision: Void? = engine.decisionProvider?.warmUp()
            async let writing: Void? = engine.generator?.warmUp()
            _ = await (grammar, decision, writing)
        }
    }

    // Keep the original observation available to the safety gate. Only the outbound
    // tree is pruned, including descendants whose AX owner was not populated.
    static func externalSnapshot(_ source: AccessibilitySnapshot?,
                                 metadata: ObservationMetadata? = nil) -> AccessibilitySnapshot? {
        let identity = ShellIdentity.agent
        guard var snapshot = source else { return nil }
        // Closing Settings leaves Versailles frontmost with an empty own-app tree. Returning nil
        // made the planner refuse the turn in a few milliseconds ("no window to read"), so a
        // desktop request never ran. Keep the empty snapshot: own controls stay out, and the
        // picture (own windows already excluded) can still be planned from.
        if identity.matches(snapshot.app) {
            snapshot.elements = []
            snapshot.focusedElement = nil
            snapshot.windowTitle = nil
            return snapshot
        }
        var removed = Set(snapshot.elements.filter { identity.matches($0.app) }.map(\.id))
        if !removed.isEmpty {
            var children: [ElementID: [ElementID]] = [:]
            for element in snapshot.elements {
                if let parent = element.parent { children[parent, default: []].append(element.id) }
            }
            var pending = Array(removed)
            while let parent = pending.popLast() {
                for child in children[parent, default: []] where removed.insert(child).inserted {
                    pending.append(child)
                }
            }
            snapshot.elements.removeAll { removed.contains($0.id) }
            if let focus = snapshot.focusedElement, removed.contains(focus) { snapshot.focusedElement = nil }
        }
        var secureIDs: Set<ElementID> = []
        if let metadata {
            secureIDs.formUnion(metadata.secureElementIDs)
            secureIDs.formUnion(metadata.hiddenValueElementIDs)
            if metadata.focusedElementIsSecure,
               let focusedID = metadata.focusedElement?.id ?? snapshot.focusedElement {
                secureIDs.insert(focusedID)
            }
        }
        for index in snapshot.elements.indices {
            let element = snapshot.elements[index]
            if secureIDs.contains(element.id) || SurfaceClassifier.isSecureTextField(element) {
                snapshot.elements[index].value = nil
                snapshot.elements[index].placeholder = nil
                snapshot.elements[index].help = nil
            }
        }
        return snapshot
    }

    func speculate(transcript: Transcript, context: RoutingContext) async -> PreparedRoute? {
        var outbound = context
        outbound.snapshot = Self.externalSnapshot(context.snapshot, metadata: context.observationMetadata)
        return await engine.speculate(transcript: transcript, context: outbound)
    }

    func cancelSpeculation() async {
        await engine.cancelSpeculation()
    }

    func route(transcript: Transcript, context: RoutingContext) async throws -> TurnRoute {
        try await route(transcript: transcript, context: context, preparedRoute: nil)
    }

    /// Selection text read when a turn routes, injectable for tests.
    var readSelectedText: @Sendable () -> String? = { AXTextInserter.readSelectedTextInFrontApp() }

    func route(transcript: Transcript, context: RoutingContext, preparedRoute: PreparedRoute?) async throws -> TurnRoute {
        guard transcript.isFinal else { return .ignore }
        let snapshot = Self.externalSnapshot(context.snapshot, metadata: context.observationMetadata)
        let session = RouterSessionContext(context)
        let effectiveTranscript = Self.attachingSelectionIfNeeded(
            transcript,
            fastPath: engine.fastPath,
            sessionOpen: context.sessionOpen,
            snapshot: snapshot,
            lastActionLine: context.history.last?.redactedLine,
            selectedText: readSelectedText()
        )
        // Keep the spoken explanation for an unavailable route.
        switch try await engine.route(transcript: effectiveTranscript, snapshot: snapshot,
            screenImage: context.screenImage, context: session,
            speculated: preparedRoute) {
        // A menu item already did it (`screenIntentDecision`): there is nothing to run and nothing to explain.
        case let .steps(steps, _, .local) where steps.isEmpty
            && engine.fastPath.evaluate(transcript: transcript, sessionOpen: context.sessionOpen, snapshot: snapshot,
                                        lastActionLine: context.history.last?.redactedLine).intent != nil:
            return .local(steps: [], spokenReply: nil)
        case let .steps(steps, _, .local) where steps.isEmpty:
            return .local(steps: [], spokenReply: setAsideReply(transcript, context: context, snapshot: snapshot))
        case let .steps(steps, _, .local):
            // A search opened in the browser (the screen could not be read) says so on the pill.
            let searched = steps.count == 1 && steps[0].rationale == SearchSites.browserSearchRationale
            return .local(steps: steps, spokenReply: searched ? SpokenMessages.searchedInBrowser() : nil)
        case let .steps(steps, _, .decision): return .decision(steps: steps)
        case let .planned(stream, _): return .planner(stream: stream)
        case let .unableToDecide(message, _): return .local(steps: [], spokenReply: message)
        // A request made with the shortcut or the keyboard is set aside only when it is noise or half a sentence.
        // The person called on purpose, so it is answered on the pill, never with silence ("thinking" then idle
        // in 60 ms, nothing done and nothing said).
        case .ignored: return .local(steps: [], spokenReply: setAsideReply(transcript, context: context, snapshot: snapshot))
        case let .continuous(request, _): return .continuous(request)
        case .steps: return .ignore
        }
    }

    /// Attaches the currently selected text in the frontmost app when the request is not already
    /// handled locally by FastPath, giving Sky-style "select and ask/rewrite" context without logging it.
    static func attachingSelectionIfNeeded(
        _ transcript: Transcript,
        fastPath: FastPathEngine,
        sessionOpen: Bool,
        snapshot: AccessibilitySnapshot?,
        lastActionLine: String?,
        selectedText: String?
    ) -> Transcript {
        guard let selected = selectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty else {
            return transcript
        }
        let preview = fastPath.evaluate(
            transcript: transcript,
            sessionOpen: sessionOpen,
            snapshot: snapshot,
            lastActionLine: lastActionLine
        )
        // Never alter pure local FastPath commands, stop phrases, or ignored noise.
        guard preview.route == .planner || preview.route == .decision else {
            return transcript
        }
        var enriched = transcript
        let header = transcript.locale.lowercased().hasPrefix("zh") ? "[当前选中文本]" : "[Selected text]"
        enriched.text = "\(transcript.text)\n\n\(header)\n\(selected)"
        return enriched
    }

    /// Why the FastPath set the request aside, in the person's words, and one log line with the reason tag
    /// and the word count (never the words). Nil for a stop phrase: stopping needs no answer.
    func setAsideReply(_ transcript: Transcript, context: RoutingContext,
                       snapshot: AccessibilitySnapshot?) -> String? {
        let fast = engine.fastPath.evaluate(transcript: transcript, sessionOpen: context.sessionOpen,
                                            snapshot: snapshot, lastActionLine: context.history.last?.redactedLine)
        let words = TextNormalizer.words(TextNormalizer.normalize(transcript.text)).count
        ShortcutTrace.log("router: set aside reason=\(fast.reason?.rawValue ?? "none") words=\(words) "
            + "input=\(transcript.providerID == FastPathEngine.typedProviderID ? "typed" : "voice") "
            + "origin=\(transcript.origin.rawValue)", category: "router")
        if fast.stop { return nil }
        switch fast.reason {
        case .incompleteUtterance:
            return SpokenMessages.notARequest(.incomplete)
        case .trivialFragment:
            return SpokenMessages.notARequest(.nothingHeard)
        case .notAddressed where words <= 2:
            // A sound or a word or two ("hum", "tá bom"): nothing that reads as a request was heard.
            return SpokenMessages.notARequest(.nothingHeard)
        default:
            return SpokenMessages.notARequest(.notACommand)
        }
    }

    func continuePlanner(transcript: Transcript, context: RoutingContext) async throws
        -> AsyncThrowingStream<PlannedStep, Error>? {
        // The planner sees only the outbound tree; without a text model the engine says what is missing.
        var outbound = context
        outbound.snapshot = Self.externalSnapshot(context.snapshot, metadata: context.observationMetadata)
        return try await engine.continuePlanner(transcript: transcript, context: outbound)
    }

    func earlyRound(transcript: Transcript, context: RoutingContext) async -> EarlyPlannerRound? {
        var outbound = context
        outbound.snapshot = Self.externalSnapshot(context.snapshot, metadata: context.observationMetadata)
        return await engine.earlyRound(transcript: transcript, context: outbound)
    }
}

public enum CalculatorDemoResult: Sendable {
    case succeeded
    case actionDidNotRun
    case actionFailed
}

/// Concrete platform ports are supplied at the executable boundary or by TestSupport.
public struct SessionAssembly: Sendable {
    public let observer: any Observer
    public let screen: any ScreenSource
    public let screenObserver: ScreenObserver?
    public var detailedObserver: (any DetailedObserver)? { observer as? any DetailedObserver }
    public let input: any InputDriver
    public let applications: any ApplicationController
    public let accessibility: any AccessibilityReader
    public let microphone: any AudioInput
    /// ``microphone``, for everybody who listens to it in a session, and what was heard last by it and by the one that waits
    /// for the name: one goes on where the other was.
    public let listening: SharedMicrophone
    public let tail: MicrophoneTail
    public let speakers: any AudioOutput
    public let overlay: any Overlay
    private let pointerOverlay: NotchOverlay?
    public let journal = ActionJournal()
    /// What the last request left to go on with, for every session and for whoever judges the words between them.
    public let recentRequest = RecentRequest()
    /// Session-safety facts handed to the coordinator before each gate evaluation.
    public let gateEnrichment: any StepGateContextEnrichmentProvider
    public let installedApplications: (any FastPathApplicationResolving)?
    let acceptsInput: @MainActor @Sendable (UserInputEvent, Point?) -> Bool
    /// The confirmation preferences the gate reads at every step: the app's defaults in production, an
    /// in-memory store in tests (so no test reads the machine's settings).
    let confirmationPreferences: any ConfirmationPreferencesStore
    /// Whether the Mac is playing sound: Core Audio in the app, a fixed answer in tests.
    private let mediaPlayback: any MediaPlaybackProbing

    /// Replaces the microphone-permission question of the stop-only microphone when the audio does not come
    /// from a device (agent test mode with a recording).
    let mayOpenStopMicrophone: (@Sendable () -> Bool)?

    public init(screen: any ScreenSource, accessibility: any AccessibilityReader,
                input: any InputDriver, applications: any ApplicationController,
                microphone: any AudioInput, speakers: any AudioOutput, overlay: any Overlay,
                pointerOverlay: NotchOverlay? = nil,
                observer: (any Observer)? = nil,
                gateEnrichment: any StepGateContextEnrichmentProvider = SessionGateEnrichment(),
                installedApplications: (any FastPathApplicationResolving)? = nil,
                acceptsInput: @escaping @MainActor @Sendable (UserInputEvent, Point?) -> Bool = { _, _ in true },
                confirmationPreferences: any ConfirmationPreferencesStore = UserDefaultsConfirmationPreferencesStore(),
                mayOpenStopMicrophone: (@Sendable () -> Bool)? = nil,
                mediaPlayback: any MediaPlaybackProbing = CoreAudioPlaybackProbe()) {
        self.mediaPlayback = mediaPlayback
        self.mayOpenStopMicrophone = mayOpenStopMicrophone
        self.confirmationPreferences = confirmationPreferences
        let selected = observer ?? ScreenObserver(accessibilityReader: accessibility, screenSource: screen,
            configuration: Self.observation)
        self.screen = screen
        self.observer = selected
        self.screenObserver = selected as? ScreenObserver
        self.accessibility = accessibility
        self.input = input
        self.applications = applications
        self.microphone = microphone
        let tail = MicrophoneTail(now: { EngineAudioInput.hostTimeNanos() }, latency: { microphone.latency },
                                  soundPlaying: { await mediaPlayback.isAnySoundPlaying() })
        self.tail = tail
        listening = SharedMicrophone(microphone, tail: tail, mayOpen: mayOpenStopMicrophone ?? Self.microphoneIsAllowed)
        self.speakers = AssistantSpeakers(speakers, tail: tail)
        self.overlay = overlay
        self.pointerOverlay = pointerOverlay ?? (overlay as? NotchOverlay)
        self.gateEnrichment = gateEnrichment
        self.installedApplications = installedApplications
        self.acceptsInput = acceptsInput
    }

    private static let microphoneIsAllowed: @Sendable () -> Bool = {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// The app listens for notifications only (no frame stream), and the first notification does not end a wait.
    static var observation: ScreenObserverConfiguration {
        var configuration = ScreenObserverConfiguration(
            ownProcessID: ShellIdentity.pid, ownBundleIdentifiers: ShellIdentity.bundles)
        configuration.notificationsEndWait = false
        return configuration
    }

    // Keep the tracker scoped to one invocation, even when the assembly is reused.
    private func makeGate() -> SafetyStepGate {
        SafetyStepGate(taintTracker: TaintTracker(), ownProcessIdentity: ShellIdentity.agent,
                       preferencesStore: confirmationPreferences, diagnostics: { ShortcutTrace.log($0) })
    }

    /// Create a fresh stream subscription only for an explicitly invoked, authorized session.
    /// `listener`: what the request's microphone is read with, when it is more than `speech` alone (`HeldSecondHearing`).
    @MainActor
    public func makeSession(router: any TurnRouter, speech: any SpeechToTextProvider,
                            listener: (any SpeechToTextProvider)? = nil,
                            synthesis: (any TextToSpeechProvider)?, silent: Bool,
                            events: EventBus, reopenListeningOnAsk: Bool = false,
                            answerShortcut: String? = nil,
                            disableDedicatedPipelines: Bool = false,
                            fileTaskVerifier: LocalFileTaskVerifier = LocalFileTaskVerifier(),
                            forceFinderUIRoute: Bool = false,
                            sessionClockOrigin: ContinuousClock.Instant? = nil,
                            runID: String? = nil) throws -> SessionCoordinator {
        let filtered = try filteredActivity()
        VoiceInTheRoom.compareWords(with: speech)
        let executor = ActionExecutor(input: input, applications: applications,
                                      accessibility: accessibility, eventBus: events,
                                      applicationResolver: installedApplications,
                                      textInserter: AXTextInserter(),
                                      pointerGuide: AzougueCursorGuide(overlay: pointerOverlay),
                                      logSink: ShortcutTraceLogSink())
        // A recording says nothing of the microphone of this Mac.
        let isRecording = mayOpenStopMicrophone != nil
        let voiceHeard: @Sendable (Float) -> Void = { if !isRecording { MicrophoneVoiceMemory().learn($0) } }
        let voice = VoicePipeline(dependencies: .init(audioInput: listening.requests, speechToText: listener ?? speech,
                                                      textToSpeech: synthesis, audioOutput: speakers,
                                                      hostTime: { EngineAudioInput.hostTimeNanos() },
                                                      releasedAt: { [tail] in tail.releasedAt },
                                                      voiceHeard: voiceHeard))
        // While a continuous scroll runs, the same microphone hears only stop phrases, and over a question its answer,
        // recognized on this Mac whatever recognizer the person chose for requests. It never asks for the microphone
        // permission.
        let stopListener = StopOnlyListener(
            audioInput: listening.commands, recognizer: (speech as? AppleSpeechProvider) ?? AppleSpeechProvider(),
            mayOpenMicrophone: mayOpenStopMicrophone ?? Self.microphoneIsAllowed,
            names: { WakePhraseDetector(settings: .load()) }, diagnostics: { ShortcutTrace.log($0) },
            hostTime: { EngineAudioInput.hostTimeNanos() }, onCommand: { [tail] in tail.begin() })
        let researchOverlay = overlay
        let researchPointerOverlay = pointerOverlay
        let slicerInput = input
        let generator = (router as? TextGeneratorProviding)?.textGenerator
        let webResearchHandler: (@Sendable (_ request: String, _ locale: String, _ navigate: @escaping @Sendable (String) async -> WebNavigationOutcome) async -> DedicatedTaskResult?)? = { @Sendable request, locale, navigate in
            // 1. 原生 macOS 精确系统直控（受新规划路径总开关控制；关闭开关时彻底退回基线路径）。
            if !disableDedicatedPipelines, AutonomousPlanningSettings.isEnabled() {
                let nativeOutcome = await NativeSystemControlPipeline.run(
                    request: request,
                    locale: locale,
                    overlay: researchOverlay
                )
                if nativeOutcome.matched {
                    if nativeOutcome.succeeded {
                        LocalContextStore.shared.recordCompletedTurn(
                            goal: NativeSystemControlPipeline.primaryRequestText(request),
                            appName: nativeOutcome.targetApp,
                            steps: nativeOutcome.steps
                        )
                        return DedicatedTaskResult(
                            outcome: .completed,
                            message: nativeOutcome.message,
                            routeTag: "dedicated:nativeSystem"
                        )
                    } else {
                        // 原生直控已尝试但回读未达标：诚实上报失败原因，严禁回退乱点再谎报已完成。
                        return DedicatedTaskResult(
                            outcome: .failed(nativeOutcome.message),
                            message: nativeOutcome.message,
                            routeTag: "dedicated:nativeSystem"
                        )
                    }
                }
            }
            guard let generator else { return nil }
            switch DedicatedTaskRouter.classify(
                request: request,
                hasTextGenerator: true,
                disableDedicatedPipelines: disableDedicatedPipelines
            ) {
            case .fruitSlicer:
                let outcome = await FruitSlicerFastPathPipeline.run(
                    request: request,
                    locale: locale,
                    input: slicerInput,
                    onStatus: { @Sendable status in
                        await researchOverlay.show(state: .acting, detail: status)
                    },
                    navigateToTargetPage: navigate
                )
                let turnOutcome: SessionTurnOutcome
                switch outcome.status {
                case .succeeded: turnOutcome = .completed
                case .cancelled: turnOutcome = .cancelled
                case .failed: turnOutcome = .failed(outcome.message)
                }
                return DedicatedTaskResult(outcome: turnOutcome, message: outcome.message, routeTag: "dedicated:fruitSlicer")
            case .webResearch:
                let outcome = await WebResearchToNotesPipeline.run(
                    request: request,
                    generator: generator,
                    locale: locale,
                    onStatus: { @Sendable status in
                        await researchOverlay.show(state: .acting, detail: status)
                    },
                    onPointerActivity: { @Sendable point, isReading in
                        await MainActor.run {
                            if isReading {
                                researchPointerOverlay?.showReadingIntent(at: point)
                            } else {
                                _ = researchPointerOverlay?.guidePointer(to: point, milliseconds: nil)
                            }
                        }
                    },
                    onTypingPoint: { point in
                        _ = researchPointerOverlay?.showTypingIntent(at: point)
                    },
                    navigateToTargetPage: navigate
                )
                // 返回精确状态与文案，避免取消/未核实/失败被协调器记作 completed。
                let turnOutcome: SessionTurnOutcome
                switch outcome.status {
                case .succeeded: turnOutcome = .completed
                case .cancelled: turnOutcome = .cancelled
                case .unverified: turnOutcome = .unverified(outcome.message)
                case .failed: turnOutcome = .failed(outcome.message)
                }
                return DedicatedTaskResult(outcome: turnOutcome, message: outcome.message, routeTag: "dedicated:webResearch")
            case .spreadsheet:
                let outcome = await SpreadsheetTaskPipeline.run(
                    request: request,
                    generator: generator,
                    overlay: researchOverlay,
                    locale: locale
                )
                switch outcome.status {
                case .unmatched, .planFailed:
                    return nil
                case .succeeded:
                    return DedicatedTaskResult(outcome: .completed, message: outcome.message, routeTag: "dedicated:spreadsheet")
                case .cancelled:
                    return DedicatedTaskResult(outcome: .cancelled, message: outcome.message, routeTag: "dedicated:spreadsheet")
                case .failed:
                    return DedicatedTaskResult(outcome: .failed(outcome.message), message: outcome.message, routeTag: "dedicated:spreadsheet")
                }
            case .shell:
                let outcome = await ShellTaskPipeline.run(
                    request: request,
                    generator: generator,
                    overlay: researchOverlay,
                    locale: locale
                )
                // 仅当真正未匹配时才返回 nil 交给下一路径；其余状态均原样上报终态，严禁重跑或误标完成。
                switch outcome.status {
                case .unmatched:
                    return nil
                case .succeeded:
                    return DedicatedTaskResult(outcome: .completed, message: outcome.message, routeTag: "dedicated:shell")
                case .blocked:
                    return DedicatedTaskResult(outcome: .blocked(outcome.message), message: outcome.message, routeTag: "dedicated:shell")
                case .cancelled:
                    return DedicatedTaskResult(outcome: .cancelled, message: outcome.message, routeTag: "dedicated:shell")
                case .timedOut, .failed, .planFailed:
                    return DedicatedTaskResult(outcome: .failed(outcome.message), message: outcome.message, routeTag: "dedicated:shell")
                }
            case .desktop:
                // 2. 信息搜索求答案类任务（受新规划路径总开关控制；关开关时回退基线路径）。
                if !disableDedicatedPipelines, AutonomousPlanningSettings.isEnabled() {
                    let searchOutcome = await WebSearchAnswerPipeline.run(
                        request: request,
                        generator: generator,
                        locale: locale,
                        overlay: researchOverlay
                    )
                    if searchOutcome.matched, searchOutcome.succeeded {
                        return DedicatedTaskResult(
                            outcome: .answered,
                            message: searchOutcome.answer,
                            routeTag: "dedicated:webSearchAnswer"
                        )
                    }
                }
                return nil
            }
        }
        let completionVerifier: (@Sendable (_ request: String, _ history: [JournalEntry], _ snapshot: AccessibilitySnapshot?, _ screenImage: ImagePayload?) async -> CompletionVerdict)? = generator.map { generator in
            { @Sendable request, history, snapshot, screenImage in
                await GoalCompletionVerifier.verifyWithModel(
                    request: request,
                    history: history,
                    snapshot: snapshot,
                    screenImage: screenImage,
                    generator: generator
                )
            }
        }
        return SessionCoordinator(dependencies: .init(router: router, gate: makeGate(), executor: executor,
            observer: observer, voice: voice, overlay: overlay, journal: journal, eventBus: events,
            userActivity: filtered, gateContextEnrichmentProvider: gateEnrichment,
            diagnostics: { ShortcutTrace.log($0) }, frontWaiter: WorkspaceFrontApplicationWaiter(),
            newItemMenuProbe: AXNewItemMenuProbe(), stopListener: stopListener,
            mediaPlayback: mediaPlayback, recentRequest: recentRequest,
            measureVoice: { await VoiceInTheRoom.measure($0, at: $1) },
            webResearchHandler: webResearchHandler,
            completionVerifier: completionVerifier,
            fileTaskVerifier: fileTaskVerifier,
            forceFinderUIRoute: forceFinderUIRoute,
            sessionClockOrigin: sessionClockOrigin,
            runID: runID,
            localContext: .shared),
            configuration: .init(silentMode: silent, reopenListeningOnAsk: reopenListeningOnAsk,
                                 answerShortcut: answerShortcut,
                                 disableDedicatedPipelines: disableDedicatedPipelines),
            applicationResolver: installedApplications.map(RoutingServices.resolver))
    }

    /// Opens the microphone at the press, while the recognizer and the pill get ready; whoever listens first starts from
    /// its first sound. Only with the permission already given; closed by ``SharedMicrophone/closeIfUnused()``, or by itself.
    public func openMicrophoneAhead() async {
        await listening.openAhead(VoiceInputSettings.load().inputConfiguration(
            format: AudioFormat(sampleRate: 16_000, channelCount: 1, encoding: .pcmInt16)))
    }

    /// The microphone of an answer said with the shortcut held (`HeldAnswer`), beside a session whose own may be closed.
    @MainActor
    public func makeAnswerVoice(speech: any SpeechToTextProvider) async -> any InvocationVoiceControlling {
        await InvocationVoiceAdapter(pipeline: VoicePipeline(dependencies: .init(
            audioInput: listening.requests, speechToText: speech, hostTime: { EngineAudioInput.hostTimeNanos() },
            releasedAt: { [tail] in tail.releasedAt })))
    }

    /// A dedicated, text-only turn. A skipped or interrupted action cannot complete onboarding.
    public func runCalculator(using session: SessionCoordinator, command: String) async -> Bool {
        await runCalculatorResult(using: session, command: command) == .succeeded
    }

    /// Runs the demo and distinguishes an unexecuted route from a failed calculator opening.
    public func runCalculatorResult(using session: SessionCoordinator, command: String) async -> CalculatorDemoResult {
        guard OnboardingLocale.allCases.contains(where: { OnboardingStrings.demoCommand(locale: $0) == command }) else {
            return .actionDidNotRun
        }
        let before = await journal.entries().map(\.id)
        let now = Date()
        let chinese = command == OnboardingStrings.demoCommand(locale: .zhHans)
        let portuguese = command == OnboardingStrings.demoCommand(locale: .ptBR)
        let transcript = Transcript(id: UUID(), text: command, isFinal: true, locale: chinese ? "zh-CN" : (portuguese ? "pt-BR" : "en-US"),
                                    startedAt: now, updatedAt: now, providerID: "local-demo")
        let completed = await TurnCompletion.run(transcript, using: session)
        let newEntries = await journal.entries().filter { !before.contains($0.id) }
        guard newEntries.count == 1, let entry = newEntries.first, entry.origin == .fastPath else {
            return .actionDidNotRun
        }
        if case .skipped = entry.outcome { return .actionDidNotRun }
        if entry.outcome == .cancelled && !entry.effectApplied { return .actionDidNotRun }
        guard completed, entry.outcome == .success,
              entry.openedApplication?.bundleID == "com.apple.calculator" else {
            return .actionFailed
        }
        return .succeeded
    }
}

/// Apple's recognizer runs on this Mac (`SpeechAnalyzer`): it may serve the stop-only microphone.
extension AppleSpeechProvider: OnDeviceSpeechRecognizing {}

/// 将执行器脱敏诊断日志转发到统一系统日志，避免桌面启动后丢进 stderr 无法排查。
private struct ShortcutTraceLogSink: LogSink {
    func log(_ level: LogLevel, category: String, _ message: String) {
        let text = "[\(category)] \(Redactor.redact(message))"
        switch level {
        case .debug: ShortcutTrace.log(text, level: .debug)
        case .info, .notice: ShortcutTrace.log(text)
        case .warning: ShortcutTrace.log(text, level: .warning)
        case .error: ShortcutTrace.log(text, level: .error)
        }
    }
}
