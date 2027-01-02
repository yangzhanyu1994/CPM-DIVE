import AppKit
import SwiftUI
import CPMDiveCore
import CPMDivePlatform
import CPMDiveRuntime

/// A nonactivating Dobra HUD. Pass AudioInput.level to drive the listening meter.
@MainActor
public final class NotchOverlay: Overlay {
    /// How long an action's text stays on screen after it is fully readable, when the action ends first.
    /// The hold only exists so a very fast action does not flash; it is not a dwell time. It was 2.5 s,
    /// which kept "Agindo" up about 2.5 s after the work had finished and the app was already open.
    static let actionMinimumReadableDuration: Duration = .milliseconds(250)

    private enum PendingAfterAction: Equatable {
        case idle(String?)
        case hide
    }

    private let pill = OverlayPanel()
    private let buttons = OverlayPanel(interactive: true)
    private let target = OverlayPanel()
    private let annotations: ScreenAnnotationOverlay
    private let coPilotBar = RealtimeCoPilotBar()
    private let comet = SessionComet()
    private var acceptsPointer = false
    private let gate = ConfirmationGate()
    private let signals = PillSignals()
    private let targetWindow: @MainActor (CGRect, CGFloat) -> CGRect?
    private let reduceMotion: @MainActor () -> Bool
    private let actionHoldDuration: Duration
    private let onStop: (@MainActor () -> Void)?
    private let onRetry: (@MainActor () -> Void)?
    private var audio: Task<Void, Never>?
    private var transition: Task<Void, Never>?
    private var errorExpiry: Task<Void, Never>?
    private var actionHoldTask: Task<Void, Never>?
    private var actionHoldDeadline: ContinuousClock.Instant?
    private var pendingAfterAction: PendingAfterAction?
    private var finishingSession = false
    /// 模拟鼠标旁显示的当前执行模型徽章（如 `"MiniCPM-o 5.5"`），仅视觉展示，不拦截鼠标事件。
    public var pointerBadge: String?
    private var motion: DobraMotion? {
        didSet {
            if oldValue == nil, motion != nil { appeared() }
            if oldValue != nil, motion == nil { dismissed() }
        }
    }
    /// Whether the pill is on screen, and what runs as it comes and once it left.
    public var isPresenting: Bool { motion != nil }
    public var appeared: () -> Void = {}
    public var dismissed: () -> Void = {}
    /// Told each answer once, whole, when it is on the pill (the test mode's report).
    public var answered: (String) -> Void = { _ in }
    /// Called when the person asks to insert the completed answer into the current focused field (right-click or ⌘↩).
    public var onInsertAnswer: (@MainActor (String) -> Void)?
    private var lastAnchor: CGPoint?
    private var state = AgentState.idle { didSet { notice = nil } }
    /// The title of a notice of the app, until another state takes the pill. It gives way to any request.
    private var notice: String?
    private var detail: String?
    private var controls = PillControls.none
    private var presentedToken: UUID?
    /// The question on the pill, and the invitation to answer one by voice, which may come before it does.
    private var presentedQuestion: UUID?
    private var invitation: (question: UUID, text: String)?
    private var observers: [Task<Void, Never>] = []
    /// The answer on screen, from its first words until it leaves.
    private(set) var answer: AnswerPresentation?
    private var answerExpiry: Task<Void, Never>?
    private var answerReading = AnswerReadingTime()
    private var answerKeys: [Any] = []
    private let copy: @MainActor (String) -> Void
    /// An answer is on screen: the open conversation keeps its own pill away meanwhile.
    public var isShowingAnswer: Bool { answer != nil }
    /// The text of the answer currently on screen, if any.
    public var currentAnswerText: String? { answer?.text }
    /// 单调递增的答案展示序号，保证连续两次展示相同文本时也能准确识别为新一轮有效结果（T19）。
    public private(set) var answerDisplaySequence: UInt64 = 0
    /// The pill's height now, for what sits under it.
    public var presentedHeight: CGFloat { answer?.targetSize.height ?? AnswerLayout.singleLineHeight }

    public convenience init(audioLevels: AsyncStream<Float>? = nil,
                            onStop: (@MainActor () -> Void)? = nil, onRetry: (@MainActor () -> Void)? = nil) {
        self.init(audioLevels: audioLevels, onStop: onStop, onRetry: onRetry,
                  reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion })
    }

    init(audioLevels: AsyncStream<Float>? = nil,
         onStop: (@MainActor () -> Void)? = nil, onRetry: (@MainActor () -> Void)? = nil,
         actionHoldDuration: Duration = NotchOverlay.actionMinimumReadableDuration,
         targetWindow: @escaping @MainActor (CGRect, CGFloat) -> CGRect? = TargetClip.frontWindow,
         copy: @escaping @MainActor (String) -> Void = {
             NSPasteboard.general.clearContents()
             NSPasteboard.general.setString($0, forType: .string)
         },
         reduceMotion: @escaping @MainActor () -> Bool) {
        self.copy = copy
        self.targetWindow = targetWindow
        self.reduceMotion = reduceMotion
        self.actionHoldDuration = actionHoldDuration
        self.onStop = onStop
        self.onRetry = onRetry
        self.annotations = ScreenAnnotationOverlay(reduceMotion: reduceMotion)
        self.annotations.onActiveCountChanged = { [weak self] count in
            self?.coPilotBar.update(hasAnnotations: count > 0)
        }
        if let audioLevels {
            audio = Task { [weak self] in
                for await level in audioLevels { self?.updateAudioLevel(level) }
            }
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification)
    }

    deinit {
        errorExpiry?.cancel()
        answerExpiry?.cancel()
        actionHoldTask?.cancel()
        audio?.cancel()
        transition?.cancel()
        for task in observers { task.cancel() }
        Task { @MainActor [pill, buttons, target, annotations, coPilotBar] in
            coPilotBar.hide()
            annotations.clear()
            for panel in [pill, buttons, target] { panel.dismiss() }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        let changes = center.notifications(named: name).map { _ in () }
        observers.append(Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                if name == NSWorkspace.didActivateApplicationNotification {
                    // 切换前台应用后，旧目标坐标已属于上一个窗口：先收回顶部状态条停靠，等待新窗口给出可信目标。
                    if self.acceptsPointer, self.comet.isRunning, self.pill.isVisible, let screen = self.pill.screen {
                        let home = CGPoint(x: self.pill.frame.midX, y: self.pill.frame.minY + 12)
                        self.comet.parkAtStatusBar(home: home, screen: screen.frame,
                                                   badge: self.pointerBadge, reduced: self.reduceMotion())
                    }
                    if self.lastAnchor == DobraLayout.current?.anchor { continue }
                } else {
                    self.stopPointer()
                    self.clearMarks()
                }
                if self.answer != nil {
                    self.placeAnswer()
                } else if let motion = self.motion, !motion.closing {
                    self.render()
                }
            }
        })
    }

    /// Accepts an individual normalized RMS sample, including from a simulated source.
    public func updateAudioLevel(_ level: Float) {
        guard state == .listening, motion?.closing == false else { return }
        let normalized = VoiceMeter.normalized(level)
        if signals.level != normalized { signals.level = normalized }
    }

    /// Ignores .awaitingConfirmation. Only requestConfirmation(_:) can present a prompt.
    public func show(state: AgentState, detail: String?) async {
        let restarting = (state == .acting || state == .thinking) && comet.isReturningHome
        if state == .acting || state == .thinking {
            acceptsPointer = true
            comet.setThinking(state == .thinking)
        } else if state == .idle, self.state == .acting || self.state == .thinking {
            // 正常完成任务时：先禁止迟到坐标再激活，然后平滑飞回顶部状态条收起（减少动态效果时直接收起）。
            retirePointerSmoothly()
        } else {
            // 用户停止、中断、人工接管、回到纯监听、错误或确认均立即直接消失，绝不拖延。
            stopPointer()
        }
        // SessionCoordinator.stop sends idle followed by hide immediately after a failure.
        if state == .idle, errorExpiry != nil {
            finishingSession = true
            return
        }
        // A written answer outlives its session: only its own reading time, the person or a new request ends it.
        if state == .idle, answer != nil {
            if answer?.isComplete == false { dismiss() }
            return
        }
        // Keep an action's text readable for at least `actionHoldDuration` before transitioning
        // to idle or retracting.
        if state == .idle, isHoldingAction, let deadline = actionHoldDeadline {
            clearMarks()
            if pendingAfterAction != .hide {
                pendingAfterAction = .idle(detail.map(Redactor.redact))
            }
            scheduleActionRelease(until: deadline)
            return
        }
        let controls: PillControls
        switch state {
        case .listening, .thinking, .acting: controls = .stop
        case .error: controls = onRetry == nil ? .dismiss : .retry
        case .interrupted: controls = .dismiss
        case .idle: controls = .none
        case .awaitingConfirmation: return
        }
        let detail = detail.map(Redactor.redact)
        if state != .acting { clearMarks() }
        if !restarting, state != .error, presentedToken == nil, pendingAfterAction == nil,
           motion?.closing == false, self.state == state, self.detail == detail { return }
        gate.cancel()
        presentedToken = nil
        cancelActionHold()
        let alreadyListening = self.state == .listening && motion?.closing == false
        if state == .listening && !alreadyListening { signals.level = 0 }
        self.state = state
        self.detail = detail
        self.controls = controls
        cancelErrorExpiry()
        render()
        // Park at the status pill until a step supplies its destination.
        // A new task may arrive during the previous task's fade. Replace its path in
        // the same window before the next frame can stop the animation.
        if restarting && (reduceMotion() || !pill.isVisible || pill.screen == nil) { comet.stop() }
        if (state == .acting && !comet.isRunning) || restarting,
           acceptsPointer, !reduceMotion(), pill.isVisible,
           let screen = pill.screen {
            let home = CGPoint(x: pill.frame.midX, y: pill.frame.minY + 12)
            signals.pointing = true
            comet.move(to: home, from: home, screen: screen.frame, badge: pointerBadge,
                       reduced: false, parked: true)
            if state == .thinking {
                comet.setThinking(true)
            }
        }
        if state == .acting,
           let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let currentMotion = motion {
            actionHoldDeadline = ContinuousClock.now
                + .seconds(currentMotion.readableDelay)
                + actionHoldDuration
        }
        if let detail, let hold = Self.readableHold(for: state, detail: detail) {
            AccessibilityNotification.Announcement(detail).post()
            errorExpiry = Task { [weak self] in
                do { try await Task.sleep(for: hold) } catch { return }
                guard !Task.isCancelled else { return }
                self?.dismiss()
            }
        }
    }

    /// How long an interruption that explains itself (a safety refusal, "Não posso digitar em campos de senha")
    /// stays readable. While it shows, the end of the session ("Pronto", then hiding) waits, as for an error:
    /// the text turn used to end 0.2 s after the refusal and the pill went to "Pronto" (tests 1.5 and 7.1).
    nonisolated static let explanationReadableDuration: Duration = .seconds(3)
    nonisolated static let errorReadableDuration: Duration = .seconds(6)

    /// The readable hold of a state, nil when it has none: an error, or an interruption with words.
    nonisolated static func readableHold(for state: AgentState, detail: String?) -> Duration? {
        guard let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        switch state {
        case .error: return errorReadableDuration
        case .interrupted: return isQuestion(state, detail) ? errorReadableDuration : explanationReadableDuration
        default: return nil
        }
    }

    /// The assistant asked something back: read whole, for as long as an error, but with the neutral icon and nothing
    /// to try again.
    nonisolated static func isQuestion(_ state: AgentState, _ detail: String?) -> Bool {
        state == .interrupted && detail?.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") == true
    }

    /// What the pill shows now (tests).
    var presentedState: AgentState { state }
    var presentedDetail: String? { detail }

    /// The point is the original mouseDown in Quartz global points. A missing point
    /// cannot establish that the click was inside the confirmation panel.
    public func shouldInterrupt(for event: UserInputEvent, mouseDown: Point? = nil) -> Bool {
        guard presentedToken != nil else { return true }
        switch event {
        case .mouseMoved: return false
        case .mouseClicked:
            guard buttons.isVisible, let top = NSScreen.screens.first?.frame.maxY else { return true }
            return Self.clickInterrupts(mouseDown, panel: buttons.frame, primaryTop: top)
        default: return true
        }
    }

    static func clickInterrupts(_ mouseDown: Point?, panel: CGRect, primaryTop: CGFloat) -> Bool {
        guard let mouseDown, mouseDown.x.isFinite, mouseDown.y.isFinite else { return true }
        return !panel.contains(CGPoint(x: mouseDown.x, y: primaryTop - mouseDown.y))
    }

    public func requestConfirmation(_ request: ConfirmationRequest) async -> Bool {
        stopPointer()
        cancelActionHold()
        cancelErrorExpiry()
        var presentation: UUID?
        let result = await gate.ask(request) { token in
            presentation = token
            presentedToken = token
            clearMarks()
            state = .awaitingConfirmation
            detail = nil
            controls = .confirmation(Redactor.redact(request.summary))
            signals.confirmationHint = nil
            signals.answerWords = nil
            presentedQuestion = request.id
            signals.invitation = invitation?.question == request.id ? invitation?.text : nil
            render()
        }
        if let presentation, presentation == presentedToken {
            presentedToken = nil
            dismiss()
        }
        return result
    }

    public func showConfirmationHint(_ text: String) async {
        guard presentedToken != nil, case .confirmation = controls else { return }
        signals.confirmationHint = text
        signals.answerWords = nil
    }

    public func inviteSpokenAnswer(_ text: String?, to question: UUID) async {
        invitation = text.map { (question, $0) }
        guard presentedToken != nil, presentedQuestion == question else { return }
        signals.invitation = text
    }

    /// A question waits for its answer on the pill.
    public var isAsking: Bool { presentedToken != nil }

    /// What the held shortcut hears, under the question; nil gives the line back. The question itself does not move.
    public func showAnswerWords(_ words: String?) {
        guard presentedToken != nil, case .confirmation = controls, signals.answerWords != words else { return }
        signals.answerWords = words
    }

    /// The line under the question now (tests). An invitation is one only when the question leaves room for it.
    var presentedHint: String? {
        presentedToken == nil ? nil : signals.answerWords ?? signals.confirmationHint ?? signals.invitation
    }

    private func cancelErrorExpiry() {
        errorExpiry?.cancel()
        errorExpiry = nil
        finishingSession = false
    }

    private var isHoldingAction: Bool {
        guard state == .acting, motion?.closing == false, let deadline = actionHoldDeadline else {
            return false
        }
        return ContinuousClock.now < deadline
    }

    private func cancelActionHold() {
        actionHoldTask?.cancel()
        actionHoldTask = nil
        actionHoldDeadline = nil
        pendingAfterAction = nil
    }

    private func scheduleActionRelease(until deadline: ContinuousClock.Instant) {
        actionHoldTask?.cancel()
        actionHoldTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.finishActionHold()
        }
    }

    private func finishActionHold() {
        let pending = pendingAfterAction
        actionHoldTask = nil
        actionHoldDeadline = nil
        pendingAfterAction = nil
        switch pending {
        case .hide:
            dismiss()
        case .idle(let idleDetail):
            clearMarks()
            state = .idle
            detail = idleDetail
            controls = .none
            render()
        case nil:
            break
        }
    }

    public func hide() async {
        // 如果正在正常完成后的平滑回顶动画中且未遇到中断/错误，保持收尾回飞直到到达顶部自动释放；
        // 其余任何直接 hide 均立即消失。
        if !comet.isReturningHome {
            stopPointer()
        } else {
            acceptsPointer = false
            signals.pointing = false
        }
        // After the session's end (its idle) came during the hold, every hide waits for the words to be readable: a
        // second stop of the same session finds it already idle and sends only a hide, which dropped the refusal
        // (field test 7.1, 21/12/2026). A hide with no idle before it still closes at once (the menu's `--demo`).
        if finishingSession { return }
        if let answer {
            if !answer.isComplete { dismiss() }
            return
        }
        if isHoldingAction, let deadline = actionHoldDeadline {
            clearMarks()
            pendingAfterAction = .hide
            scheduleActionRelease(until: deadline)
            return
        }
        gate.cancel()
        presentedToken = nil
        dismiss(preserveReturnHome: comet.isReturningHome)
    }

    /// The request was sent and the listening pill is about to leave: "Pensando" starts from its size, in the same
    /// place, before it does. Without this there was no pill at all until the session's first state.
    public func takesOverListening() {
        guard presentedToken == nil, answer == nil, motion == nil || motion?.closing == true else { return }
        cancelActionHold()
        cancelErrorExpiry()
        state = .thinking
        detail = nil
        controls = .stop
        let width = InvocationPanel.width
        motion = DobraMotion(start: CACurrentMediaTime() - 10, fromWidth: width, toWidth: width, opening: false,
                             closing: false, reduced: reduceMotion())
        render()
    }

    /// Something short from the app itself, with nothing going on: read once, it leaves by itself. False when the place
    /// is taken.
    public func showNotice(_ title: String, _ text: String) -> Bool {
        guard motion == nil, presentedToken == nil else { return false }
        cancelActionHold()
        cancelErrorExpiry()
        state = .idle
        detail = text
        controls = .none
        notice = title
        render()
        guard motion != nil else { return false }
        AccessibilityNotification.Announcement(title + ". " + text).post()
        errorExpiry = Task { [weak self] in
            do { try await Task.sleep(for: Self.errorReadableDuration) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
        return true
    }

    /// The typing field took over the words on screen (a question waiting for its answer): the pill steps aside at
    /// once instead of holding them, so the two are never drawn one over the other. A confirmation is never taken.
    public func yieldToTypingField() {
        guard presentedToken == nil else { return }
        if answer != nil { answerStepsAside() } else { dismiss() }
    }

    private func dismiss(preserveReturnHome: Bool = false) {
        if preserveReturnHome && comet.isReturningHome {
            acceptsPointer = false
            signals.pointing = false
        } else {
            stopPointer()
        }
        cancelActionHold()
        cancelErrorExpiry()
        clearMarks()
        guard let motion, !motion.closing else { return }
        if answer != nil {
            retractAnswer()
        } else {
            render(closing: true)
        }
    }

    // MARK: Answer

    public func showCourtesy(_ text: String) async {
        await showAnswer(text, isComplete: true)
        guard answer != nil, presentedToken == nil else { return }
        answerReading = AnswerReadingTime(lasting: AnswerReadingTime.courtesy)
        countReading()
    }

    public func showAnswer(_ text: String, isComplete: Bool) async {
        stopPointer()
        guard presentedToken == nil else { return }
        // Already without secrets (`AnswerText`): the log's redaction would eat ordinary words ("Basic English").
        guard !text.isEmpty else { return }
        answerDisplaySequence &+= 1
        // Only fades with reduced motion: it appears once, whole, at its final size.
        let reduced = reduceMotion()
        if reduced, !isComplete { return }
        let now = CACurrentMediaTime()
        if answer == nil {
            cancelActionHold()
            cancelErrorExpiry()
            clearMarks()
            transition?.cancel()
            buttons.dismiss()
            let shown = motion.flatMap { $0.closing ? nil : $0 }
            let frame = shown?.frame(at: now)
            answer = AnswerPresentation(
                from: state, size: CGSize(width: frame?.width ?? AnswerLayout.singleLineHeight, height: AnswerLayout.singleLineHeight),
                fadesIn: shown.map { $0.opening && now - $0.start < 0.16 } ?? true, reduced: reduced,
                topExtension: Self.topExtension, at: now
            )
            detail = nil
            controls = .none
        }
        guard let answer else { return }
        answer.write(text, isComplete: isComplete, at: now)
        // The next state starts from the size this one has.
        motion = DobraMotion(start: now - 10, fromWidth: answer.targetSize.width, toWidth: answer.targetSize.width,
                             opening: false, closing: false, reduced: reduced)
        placeAnswer()
        stopTimelineWhenStill(answer)
        guard isComplete else { return }
        installAnswerPointer(answer)
        watchEscape()
        // Spoken by VoiceOver once and whole, never word by word.
        AccessibilityNotification.Announcement(text).post()
        answered(text)
        answerReading = AnswerReadingTime(characters: text.count)
        countReading()
    }

    /// The drawing's panel, made once at the largest size an answer takes: it never changes while the pill grows in it.
    private func placeAnswer() {
        guard let answer else { return }
        guard let layout = DobraLayout.current, layout.availableWidth >= 320 else {
            stopPointer()
            dropAnswer()
            pill.dismiss()
            motion = nil
            return
        }
        let height = AnswerLayout.singleLineHeight + CGFloat(AnswerLayout.maximumLines - 1) * AnswerLayout.lineHeight
        let width = AnswerLayout.leading + AnswerLayout.maximumTextWidth + AnswerLayout.trailing
        let bounds = layout.panelFrame(width: width + 96, height: 36 + height + 56 + answer.topExtension)
        let raised = CGRect(x: bounds.minX, y: bounds.minY + answer.topExtension, width: bounds.width, height: bounds.height)
        lastAnchor = layout.anchor
        if pill.isVisible, pill.shows(AnswerPill.self) {
            if pill.frame != raised { pill.setFrame(raised, display: true) }
        } else {
            pill.display(AnswerPill(answer: answer), in: raised)
        }
        if answer.isComplete { installAnswerPointer(answer) }
    }

    private func stopTimelineWhenStill(_ answer: AnswerPresentation) {
        transition?.cancel()
        transition = Task { [weak answer] in
            while let answer, answer.movingUntil > CACurrentMediaTime() {
                do { try await Task.sleep(for: .seconds(answer.movingUntil - CACurrentMediaTime())) } catch { return }
            }
            answer?.settled = true
        }
    }

    private func installAnswerPointer(_ answer: AnswerPresentation) {
        guard let layout = DobraLayout.current else { return }
        let size = answer.targetSize
        let frame = CGRect(x: layout.anchor.x - size.width / 2, y: layout.anchor.y - 36 - size.height,
                           width: size.width, height: size.height)
        let area = AnswerPointerView(frame: CGRect(origin: .zero, size: frame.size))
        area.setAccessibilityLabel(answer.text)
        area.setAccessibilityHelp(AnswerStrings.copyHint())
        area.hovered = { [weak self] in self?.pointer(over: $0) }
        area.clicked = { [weak self] in self?.copyAnswer() }
        area.rightClicked = { [weak self] in self?.insertAnswer() }
        area.scrolled = { [weak self] in self?.scrollAnswer(by: $0) }
        buttons.display(area, in: frame)
    }

    func pointer(over: Bool) {
        guard let answer else { return }
        answer.setMark(over ? .copy : .ribbon, at: CACurrentMediaTime())
        stopTimelineWhenStill(answer)
        if over { answerReading.pause() } else { answerReading.resume() }
        countReading()
    }

    func scrollAnswer(by delta: CGFloat) {
        guard let answer, answer.scrollLimit > 0 else { return }
        answer.scroll -= delta
        // Read by the wheel: the time starts over, whether or not the pointer is known to be here.
        answerReading.restart()
        countReading()
    }

    func copyAnswer() {
        guard let answer, answer.isComplete else { return }
        copy(answer.text)
        answer.setMark(.copied, at: CACurrentMediaTime())
        stopTimelineWhenStill(answer)
        AccessibilityNotification.Announcement(AnswerStrings.copied()).post()
    }

    func insertAnswer() {
        guard let answer, answer.isComplete else { return }
        let text = answer.text
        if let onInsertAnswer {
            answer.setMark(.copied, at: CACurrentMediaTime())
            stopTimelineWhenStill(answer)
            AccessibilityNotification.Announcement(AnswerStrings.inserted()).post()
            dismiss()
            onInsertAnswer(text)
        } else {
            copyAnswer()
        }
    }

    /// Leaves when the reading time is over; asked again whenever the pointer stops or restarts it.
    private func countReading() {
        answerExpiry?.cancel()
        guard answer != nil, let left = answerReading.remaining() else { return }
        answerExpiry = Task { [weak self] in
            do { try await Task.sleep(for: left) } catch { return }
            self?.dismiss()
        }
    }

    private func watchEscape() {
        guard answerKeys.isEmpty else { return }
        let elsewhere = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // The agent's own Escape ("fechar") is not the person's.
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != CGInputMapping.defaultAgentEventTag else {
                return
            }
            if event.keyCode == 53 {
                Task { @MainActor in self?.escapeAnswer() }
            } else if event.keyCode == 36, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                Task { @MainActor in self?.insertAnswer() }
            }
        }
        let here = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard self?.answer != nil else { return event }
            if event.keyCode == 53 {
                self?.escapeAnswer()
                return nil
            }
            if event.keyCode == 36, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                self?.insertAnswer()
                return nil
            }
            return event
        }
        answerKeys = [elsewhere, here].compactMap { $0 }
    }

    func escapeAnswer() {
        if answer != nil { dismiss() }
    }

    /// A new request took the place: the answer fades where it is, at once.
    public func answerStepsAside() {
        if notice != nil, answer == nil { return dismiss() }
        guard let answer else { return }
        answer.stepAside(at: CACurrentMediaTime())
        leave(answer, after: AnswerPresentation.stepAside)
    }

    private func retractAnswer() {
        guard let answer else { return }
        leave(answer, after: answer.leave(at: CACurrentMediaTime()).duration)
    }

    private func leave(_ answer: AnswerPresentation, after duration: TimeInterval) {
        dropAnswer()
        buttons.dismiss()
        motion = DobraMotion(start: CACurrentMediaTime(), fromWidth: answer.targetSize.width, toWidth: 56, opening: false,
                             closing: true, reduced: answer.reduced, fromHeight: answer.targetSize.height)
        transition?.cancel()
        transition = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            pill.dismiss()
            motion = nil
        }
    }

    /// Forgets the answer: no reading time, no key and no pointer of it is left.
    private func dropAnswer() {
        answer = nil
        answerExpiry?.cancel()
        answerExpiry = nil
        for monitor in answerKeys { NSEvent.removeMonitor(monitor) }
        answerKeys = []
    }

    private static var topExtension: CGFloat {
        NSScreen.main?.safeAreaInsets.top == 0 ? NSStatusBar.system.thickness : 0
    }

    private func render(closing: Bool = false) {
        transition?.cancel()
        buttons.dismiss()
        signals.confirmationControlsInstalled = false
        guard let layout = DobraLayout.current, layout.availableWidth >= 320 else {
            stopPointer()
            gate.cancel()
            pill.dismiss()
            motion = nil
            return
        }
        let now = CACurrentMediaTime()
        // From an answer: the capsule of the next state closes from the size the answer has now.
        let leavingSize = answer.map { $0.frame(at: now) }
        dropAnswer()
        if let leavingSize {
            motion = DobraMotion(start: now - 10, fromWidth: leavingSize.width, toWidth: leavingSize.width, opening: false,
                                 closing: false, reduced: reduceMotion())
        }
        lastAnchor = layout.anchor
        var desired = detail == nil ? state.pillWidth : max(state.pillWidth, 350)
        if state == .error || Self.isQuestion(state, detail) || notice != nil {
            desired = DobraLayout.messageWidth(detail ?? "", controls: controls, least: 396 + controls.width)
        }
        if case .confirmation(let summary) = controls {
            let font = NSFont.systemFont(ofSize: 15, weight: .semibold)
            let labelWidth = (summary as NSString).size(withAttributes: [.font: font]).width
            desired = min(640, max(desired, ceil(labelWidth) + 288))
        }
        let width = min(layout.availableWidth, desired)
        // The listening pill still on screen is where this one appears: a drop would fall over its words.
        let editorVisible = NSApp?.windows.contains { $0.isVisible && $0.contentView is NSHostingView<InvocationPanel> } ?? false
        var next = DobraMotion.transition(from: motion, at: now, width: width, closing: closing, reduced: reduceMotion(),
                                          inPlace: editorVisible || state == .thinking || state == .interrupted)
        if let leavingSize { next.fromHeight = leavingSize.height }
        motion = next
        signals.settled = false
        let view = DobraPill(state: state, detail: detail, title: notice, controls: controls, motion: next, signals: signals)
        let extra = Self.topExtension
        signals.topExtension = extra
        var bounds = layout.panelFrame(width: max(width, next.fromWidth) + 96, height: 92 + next.fromHeight)
        bounds.size.height += extra
        pill.display(view, in: bounds)
        // Protect against an accidental click even on a short morph or a reduced-motion fade.
        let safeToClick = ContinuousClock.now + .milliseconds(850)
        transition = Task { [weak self] in
            let remaining = next.start + next.duration - CACurrentMediaTime()
            do { try await Task.sleep(for: .seconds(max(0, remaining))) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.signals.settled = true
            if closing {
                self.pill.dismiss()
                self.motion = nil
                self.controls = .none
                self.detail = nil
            } else {
                if let token = self.presentedToken {
                    do { try await Task.sleep(until: safeToClick, clock: .continuous) } catch { return }
                    guard !Task.isCancelled, self.gate.token == token else { return }
                }
                self.installButtons(layout: layout, width: width)
            }
        }
    }

    private func installButtons(layout: DobraLayout, width: CGFloat) {
        guard controls.width > 0 else { return }
        let token = presentedToken
        let frame = layout.controlsFrame(pillWidth: width, controlsWidth: token == nil ? controls.width : width - 68,
                                         centerY: 64)
        let view = DobraButtons(controls: controls, signals: signals) { [weak self] accepted in
            guard let self else { return }
            if let token {
                self.gate.answer(accepted, token: token)
            } else if self.state == .error {
                self.dismiss()
                if accepted { self.onRetry?() }
            } else if self.pendingAfterAction != nil {
                self.dismiss()
            } else if let stop = self.onStop {
                self.stopPointer()
                stop()
            } else {
                self.dismiss()
            }
        }
        buttons.display(view, in: frame)
        if case .confirmation = controls {
            signals.confirmationControlsInstalled = true
        }
    }

    public func highlight(_ rect: Rect, style: HighlightStyle) async {
        target.dismiss()
        guard let top = NSScreen.screens.first?.frame.maxY,
              let frame = DobraLayout.convert(rect, primaryTop: top) else { return }
        guard let window = targetWindow(frame, top),
              let panel = TargetClip.panel(frame, window: window, screens: NSScreen.screens.map(\.frame))
        else { return }
        target.display(TargetMark(style: style, reduced: reduceMotion()), in: panel)
    }

    /// 在屏幕任意位置展示一组带文字指引的高亮标注（完全鼠标穿透、不抢焦点）。
    public func showAnnotations(_ items: [ScreenAnnotation], duration: Duration = .seconds(14)) {
        annotations.show(items, duration: duration)
    }

    /// 立即清除所有屏幕视觉标注。
    public func clearAnnotations() {
        annotations.clear()
    }

    /// 当前屏幕是否正在展示视觉标注。
    public var hasActiveAnnotations: Bool { annotations.isShowing }

    /// 当用户点击某个屏幕标注指引框时的分步教学回调。
    public var onAnnotationClicked: (@MainActor (ScreenAnnotation, Int) -> Void)? {
        get { annotations.onAnnotationClicked }
        set { annotations.onAnnotationClicked = newValue }
    }

    /// 当有标注展示期间用户切到新应用（如点 Dock 打开了系统设置）时的回调。
    public var onAppSwitchedWhileAnnotating: (@MainActor ([ScreenAnnotation]) -> Void)? {
        get { annotations.onAppSwitchedWhileShowing }
        set { annotations.onAppSwitchedWhileShowing = newValue }
    }

    /// 展示 Skydive 风格顶部实时协同浮条（闭麦、⌘D 文字输入、清标注、分步下一步、挂断）。
    public func showRealtimeCoPilotBar(actions: RealtimeCoPilotActions, micMuted: Bool = false) {
        coPilotBar.show(actions: actions, micMuted: micMuted, hasAnnotations: annotations.isShowing)
    }

    /// 隐藏实时协同浮条。
    public func hideRealtimeCoPilotBar() {
        coPilotBar.hide()
    }

    /// 同步协同浮条状态（麦克风静音态 / 是否有活跃标注 / 分步教学指引卡）。
    public func updateRealtimeCoPilotState(micMuted: Bool? = nil, hasAnnotations: Bool? = nil, walkthrough: WalkthroughBanner?? = nil) {
        coPilotBar.update(micMuted: micMuted, hasAnnotations: hasAnnotations, walkthrough: walkthrough)
    }

    /// 正常完成任务时的平滑回顶：立即关闭坐标接收（迟到坐标无法再次唤醒），并让光标平滑飞回顶部后自行释放。
    private func retirePointerSmoothly() {
        acceptsPointer = false
        signals.pointing = false
        guard !reduceMotion(), comet.isRunning, pill.isVisible, let screen = pill.screen else {
            comet.stop()
            return
        }
        let home = CGPoint(x: pill.frame.midX, y: pill.frame.minY + 12)
        comet.returnHomeAndStop(to: home, screen: screen.frame, badge: pointerBadge)
    }

    public func showPointerIntent(at point: Point) async {
        _ = guidePointer(to: point, milliseconds: nil)
    }

    /// 供阅读网页正文、滚屏与光标直接输入等可见动作调用，复用唯一 `SessionComet` 并切换对应视觉态。
    public func showReadingIntent(at point: Point) {
        _ = guidePointer(to: point, milliseconds: nil, mode: .reading)
    }

    public func showTypingIntent(at point: Point) -> Bool {
        guidePointer(to: point, milliseconds: nil, mode: .typing)
    }

    func pulsePointer() {
        guard acceptsPointer else { return }
        comet.pulse()
    }

    func guidePointer(
        to point: Point,
        milliseconds: Int?,
        mode: SessionComet.ActivityMode = .pointing
    ) -> Bool {
        guard acceptsPointer, !Task.isCancelled, presentedToken == nil, answer == nil,
              motion?.closing == false, state == .acting || state == .thinking,
              point.x.isFinite, point.y.isFinite, let top = NSScreen.screens.first?.frame.maxY else { return false }
        let end = CGPoint(x: point.x, y: top - point.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(end) }) else { return false }
        let start = pill.isVisible ? CGPoint(x: pill.frame.midX, y: pill.frame.minY) : NSEvent.mouseLocation
        signals.pointing = true
        comet.move(to: end, from: start, screen: screen.frame, badge: pointerBadge,
                   reduced: reduceMotion(), mode: mode, milliseconds: milliseconds)
        return true
    }

    /// 暴露给图形单元测试校验空闲/停止状态下无残留动画定时器与思考态延续。
    var hasActivePointerAnimationForTesting: Bool { comet.hasActiveAnimationTimer }
    var isThinkingPointerForTesting: Bool { comet.isThinking }

    private func stopPointer() {
        acceptsPointer = false
        signals.pointing = false
        comet.stop()
    }

    private func clearMarks() {
        target.dismiss()
    }
}

enum TargetClip {
    // Highlight receives only geometry. Use the first overlapping normal window
    // of the active app, never a larger window behind it from another app.
    @MainActor static func frontWindow(_ frame: CGRect, top: CGFloat) -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = OwnProcessAccessibility.onScreenWindowsFrontToBack() else { return nil }
        for window in windows where window.ownerPID == pid && window.layer == 0 && window.alpha > 0 {
            if let bounds = DobraLayout.convert(window.frame, primaryTop: top), bounds.intersects(frame) {
                return bounds
            }
        }
        return nil
    }

    static func panel(_ frame: CGRect, window: CGRect, screens: [CGRect]) -> CGRect? {
        func area(_ rect: CGRect) -> CGFloat { rect.isEmpty ? 0 : rect.width * rect.height }
        let regions = screens.map { window.intersection($0) }
        guard let region = regions.max(by: { area(frame.intersection($0)) < area(frame.intersection($1)) }),
              region.width > 20, region.height > 20,
              area(frame.intersection(region)) >= area(frame) * 0.1 else { return nil }
        // Reserve eight points for the existing shadows and two for the outer gap.
        let stroke = frame.intersection(region.insetBy(dx: 10, dy: 10))
        guard stroke.width >= 4, stroke.height >= 4 else { return nil }
        return stroke.insetBy(dx: -8, dy: -8)
    }
}
