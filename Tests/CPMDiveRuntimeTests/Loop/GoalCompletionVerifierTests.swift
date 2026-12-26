import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

struct GoalCompletionVerifierTests {
    private func entry(_ line: String, outcome: ActionOutcome = .success, targetName: String? = nil) -> JournalEntry {
        var item = JournalEntry(
            id: UUID(),
            stepID: UUID(),
            origin: .planner,
            risk: .low,
            redactedLine: line,
            outcome: outcome,
            effectApplied: outcome == .success,
            duration: .milliseconds(50),
            recordedAt: Date(),
            undoStrategy: .none(reason: "test")
        )
        if let targetName {
            item.scene = StepScene(targetRole: .button, targetName: targetName, windowTitle: nil)
        }
        return item
    }

    @Test func checklistBuildsForMultiStepRequestsAndTracksProgress() {
        #expect(GoalChecklist.build(for: "打开计算器") == nil)
        #expect(GoalChecklist.build(for: "刷新") == nil)

        var list = try! #require(GoalChecklist.build(for: "打开WPS新建一个表格并填入数据"))
        #expect(list.items.count == 3)
        #expect(list.overlaySummary().contains("进度 0/3"))

        list.update(history: [entry("open \"WPS\"")], snapshot: nil)
        #expect(list.overlaySummary().contains("进度 1/3"))
        #expect(list.overlaySummary().contains("✓打开目标页面/应用"))
        #expect(list.plannerNote()?.contains("Remaining subgoals") == true)

        list.update(history: [
            entry("open \"WPS\""),
            entry("press cmd+n"),
            entry("type [12 chars]"),
        ], snapshot: nil)
        #expect(list.remainingItems.isEmpty)
        #expect(list.overlaySummary().contains("进度 3/3"))
        #expect(list.plannerNote() == nil)
    }

    @Test func verifierCatchesPrematureDoneAndExternalLoginBlocker() {
        let wps = AppRef(bundleID: "com.kingsoft.wpsoffice.mac.global", name: "WPS Office", pid: 401)
        let loginSnap = AccessibilitySnapshot(
            app: wps,
            windowTitle: "WPS 账号登录",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e1"), role: .textField, rawRole: "AXSecureTextField",
                    subrole: "AXSecureTextField", title: "密码", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: wps
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let blocked = GoalCompletionVerifier.verifyDeterministic(
            request: "打开WPS新建一个表格",
            checklist: GoalChecklist.build(for: "打开WPS新建一个表格"),
            history: [entry("open \"WPS\"")],
            snapshot: loginSnap,
            lastScreenChanged: true
        )
        if case let .blocked(reason) = blocked {
            #expect(reason.contains("登录"))
        } else {
            Issue.record("Expected blocked on WPS login window, got \(blocked)")
        }

        // 未真正写入备忘录却提前 done 必须被拦截。
        var notesChecklist = GoalChecklist.build(for: "去Aqara官网看产品整理到备忘录")
        notesChecklist?.update(history: [entry("open \"Chrome\""), entry("click @e12")], snapshot: nil)
        let premature = GoalCompletionVerifier.verifyDeterministic(
            request: "去Aqara官网看产品整理到备忘录",
            checklist: notesChecklist,
            history: [entry("open \"Chrome\""), entry("click @e12")],
            snapshot: nil,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = premature {
            #expect(missing.contains("写入"))
        } else {
            Issue.record("Expected incomplete when nothing was written, got \(premature)")
        }

        // 2048 画面仍在变化且未出现 Game Over 时拦下过早的 done。
        let gameIncomplete = GoalCompletionVerifier.verifyDeterministic(
            request: "帮我一直玩2048直到游戏结束",
            checklist: GoalChecklist.build(for: "帮我一直玩2048直到游戏结束"),
            history: [entry("press down")],
            snapshot: nil,
            lastScreenChanged: true
        )
        if case .incomplete = gameIncomplete {
            // expected
        } else {
            Issue.record("Expected incomplete while 2048 is still moving, got \(gameIncomplete)")
        }

        // 屏幕出现 Game Over 时放行。
        let chrome = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 500)
        let gameOverSnap = AccessibilitySnapshot(
            app: chrome,
            windowTitle: "2048",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e9"), role: .staticText, rawRole: "AXStaticText",
                    title: "Game Over!", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let gameDone = GoalCompletionVerifier.verifyDeterministic(
            request: "帮我一直玩2048直到游戏结束",
            checklist: GoalChecklist.build(for: "帮我一直玩2048直到游戏结束"),
            history: [entry("press down")],
            snapshot: gameOverSnap,
            lastScreenChanged: false
        )
        #expect(gameDone == .verified)
    }

    @Test func parsesModelVerdictStrictly() {
        #expect(GoalCompletionVerifier.parseModelVerdict("VERIFIED") == .verified)
        #expect(GoalCompletionVerifier.parseModelVerdict("INCOMPLETE: 还未把产品清单粘贴进备忘录") == .incomplete(missing: "还未把产品清单粘贴进备忘录"))
        #expect(GoalCompletionVerifier.parseModelVerdict("BLOCKED: 卡在微信扫码登录弹窗") == .blocked(reason: "卡在微信扫码登录弹窗"))
        // 回归 01b：空白或未知格式绝不能默认落入 .verified。
        if case .unverified = GoalCompletionVerifier.parseModelVerdict("") {} else {
            Issue.record("Expected .unverified for blank verdict")
        }
        if case .unverified = GoalCompletionVerifier.parseModelVerdict("   \n  ") {} else {
            Issue.record("Expected .unverified for whitespace verdict")
        }
        if case .unverified = GoalCompletionVerifier.parseModelVerdict("看起来差不多完成了") {} else {
            Issue.record("Expected .unverified for unknown format verdict")
        }
    }

    @Test func modelVerifierReturnsUnverifiedOnTransportFailureAndPartialFailureNeverReportsDone() async {
        // 回归 01b：验收模型抛网络/超时异常时返回 .unverified，不降级为 .verified。
        struct FailingGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "test-fail")
            let kind = ProviderKind.generator
            let displayName = "Test Fail"
            let capabilities: Set<Capability> = []
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                AsyncThrowingStream { continuation in
                    continuation.finish(throwing: URLError(.timedOut))
                }
            }
        }
        let verdict = await GoalCompletionVerifier.verifyWithModel(
            request: "把网页内容整理到备忘录",
            history: [entry("open \"Notes\"")],
            snapshot: nil,
            screenImage: nil,
            generator: FailingGenerator()
        )
        if case .unverified = verdict {} else {
            Issue.record("Expected .unverified on generator error, got \(verdict)")
        }

        // 回归 01a：模拟打开成功、写入失败，实时工具统一判定绝不能返回 done，且保留已完成步骤。
        let mixedHistory = [
            entry("open \"Notes\"", outcome: .success),
            entry("type [3000 chars]", outcome: .failed(reason: "paste failed")),
        ]
        let det = GoalCompletionVerifier.verifyDeterministic(
            request: "打开备忘录写入笔记",
            checklist: nil,
            history: mixedHistory,
            snapshot: nil,
            lastScreenChanged: true
        )
        if case .incomplete = det {} else {
            Issue.record("Expected .incomplete when trailing step failed, got \(det)")
        }
        let eval = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t01a",
            added: mixedHistory,
            finalState: .idle,
            turnOutcome: .failed("write failed"),
            watchdogYielded: false,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false
        )
        #expect(eval.status == "failed")
        #expect(eval.payload["task_id"] == "t01a")
        #expect(eval.payload["completed_steps"]?.isEmpty == false)

        // 第二轮回归 01：成功 1 步后达到步数上限，无额外失败日志也绝不能报 done。
        let limitEval = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t01-limit",
            added: [entry("open \"Notes\"", outcome: .success)],
            finalState: .idle,
            turnOutcome: .stepLimitReached,
            watchdogYielded: false,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false
        )
        #expect(limitEval.status == "limit_reached")
        #expect(limitEval.payload["completed_steps"]?.isEmpty == false)
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "limit", blockReason: nil, unverifiedReason: nil) == .stepLimitReached)
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "done", blockReason: nil, unverifiedReason: nil) == .completed)
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "unverified", blockReason: nil, unverifiedReason: "timeout") == .unverified("timeout"))

        // 回归 05：让出保活携带 task_id 与防重做指引，且仅显式传 task_id 才解析出续跑 ID。
        let progress = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t05",
            added: [entry("open \"Notes\"", outcome: .success), entry("press cmd+n", outcome: .success)],
            finalState: .interrupted,
            turnOutcome: .cancelled,
            watchdogYielded: true,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false
        )
        #expect(progress.status == "in_progress")
        #expect(progress.payload["task_id"] == "t05")
        #expect(progress.payload["message"]?.contains("task_id=\"t05\"") == true)
        #expect(MiniCPMDesktopTools.taskID(from: #"{"request":"继续写入","task_id":"t05"}"#) == "t05")
        #expect(MiniCPMDesktopTools.taskID(from: #"{"request":"打开备忘录写另一条"}"#) == nil)
    }

    @Test func taskRegistryRejectsExpiredAndReplaysCompletedWithoutReExecuting() async {
        // 第三轮 P1·05 + 第四轮 P2·05：先验 task_id 与原任务类型再选路径；
        // 未知/过期与切换任务类型拒绝；已完成幂等重放；停止后迟到的成功/暂停回调无法改写已取消状态。
        let registry = MiniCPMTaskRegistry()

        // 1. 未知/过期 ID 直接拒绝，绝不创建新任务。
        let unknown = await registry.begin(kind: .desktop, resumeTaskID: "expired_99")
        #expect(unknown == .rejectedUnknown(taskID: "expired_99"))

        // 2. 不带 ID 正常创建新任务；执行中重放返回 alreadyRunning，切换任务类型返回 rejectedKindMismatch。
        let first = await registry.begin(kind: .desktop, resumeTaskID: nil)
        guard case let .startNew(id1, tok1) = first else {
            Issue.record("Expected startNew, got \(first)")
            return
        }
        #expect(await registry.begin(kind: .desktop, resumeTaskID: id1) == .alreadyRunning(taskID: id1))
        #expect(await registry.begin(kind: .shell, resumeTaskID: id1) == .rejectedKindMismatch(taskID: id1, expected: .desktop, actual: .shell))

        // 3. 标记暂停后再带同 ID 恢复，带回已完成步骤；切换任务类型续跑同样被明确拒绝。
        let pausedOK = await registry.markPaused(taskID: id1, executionToken: tok1, completedSteps: ["open Notes", "press cmd+n"])
        #expect(pausedOK)
        #expect(await registry.begin(kind: .webResearch, resumeTaskID: id1) == .rejectedKindMismatch(taskID: id1, expected: .desktop, actual: .webResearch))
        let resumed = await registry.begin(kind: .desktop, resumeTaskID: id1)
        guard case let .resumePaused(resumedID, tok2, steps) = resumed else {
            Issue.record("Expected resumePaused, got \(resumed)")
            return
        }
        #expect(resumedID == id1)
        #expect(tok2 != tok1)
        #expect(steps == ["open Notes", "press cmd+n"])
        // 旧执行代次提交被拒。
        #expect(!(await registry.markTerminal(taskID: id1, executionToken: tok1, payload: ["status": "done"])))

        // 4. 完成后保留终态，即使换一个 tool_call_id 再次重放也幂等返回最近结果，绝不从头执行。
        let termOK = await registry.markTerminal(taskID: id1, executionToken: tok2, payload: ["status": "done", "result": "wrote once"])
        #expect(termOK)
        let replay = await registry.begin(kind: .desktop, resumeTaskID: id1)
        #expect(replay == .replayTerminal(taskID: id1, payload: ["task_id": id1, "status": "done", "result": "wrote once"]))

        // 5. 第四轮 P2·05：用户停止触发 cancelAllActive() 后，运行中与已暂停记录均失效为 cancelled；
        // 停止后迟到的 markTerminal / markPaused 回调均被拒绝，重放同一 ID 始终保持 cancelled。
        let runningStart = await registry.begin(kind: .webResearch, resumeTaskID: nil)
        guard case let .startNew(runID, runTok) = runningStart else {
            Issue.record("Expected startNew for runID")
            return
        }
        let pausedStart = await registry.begin(kind: .shell, resumeTaskID: nil)
        guard case let .startNew(pauseID, pauseTok) = pausedStart else {
            Issue.record("Expected startNew for pauseID")
            return
        }
        #expect(await registry.markPaused(taskID: pauseID, executionToken: pauseTok, completedSteps: ["ls"]))

        await registry.cancelAllActive()

        // 停止后迟到的成功与暂停回调必须全部返回 false，不得改写 cancelled。
        #expect(!(await registry.markTerminal(taskID: runID, executionToken: runTok, payload: ["status": "done", "result": "late"])))
        #expect(!(await registry.markPaused(taskID: runID, executionToken: runTok, completedSteps: ["late"])))
        if case let .replayTerminal(_, payload) = await registry.begin(kind: .webResearch, resumeTaskID: runID) {
            #expect(payload["status"] == "cancelled")
        } else {
            Issue.record("Expected cancelled terminal replay for \(runID)")
        }
        if case let .replayTerminal(_, payload) = await registry.begin(kind: .shell, resumeTaskID: pauseID) {
            #expect(payload["status"] == "cancelled")
        } else {
            Issue.record("Expected cancelled terminal replay for paused \(pauseID)")
        }

        // 第三轮 P2·01/04：快捷入口专用处理器返回失败/取消/未核实，终态分类必须与文案一致，绝不误标 completed。
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "failed", blockReason: "exit 1", unverifiedReason: nil) == .failed("exit 1"))
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "cancelled", blockReason: nil, unverifiedReason: nil) == .cancelled)
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "unverified", blockReason: nil, unverifiedReason: "partial") == .unverified("partial"))
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "web-research-done", blockReason: nil, unverifiedReason: nil) == .completed)
    }

    @Test func connectionControlPreventsReconnectAfterStopDuringWaitAndPreservesTakeover() async {
        // 第四轮 P1·01：用可控时钟模拟 600ms 等待重连窗口期间点击停止，断言新连接数为 0；
        // 同时验证人工接管后断线再重连，暂停态跨连接持续保留，直到用户显式恢复。
        let control = MiniCPMConnectionControl()
        let sessionGen = await control.beginNewUserSession()

        // 模拟断线后排程等待 600ms 重连（可控时间推进，不依赖真实 sleep）。
        var clockMs = 0
        var reconnectScheduledAtMs: Int? = clockMs + 600
        var newConnectionCount = 0

        // 第 250ms 时用户点击停止（即使此时 minicpmLive 已为 false）。
        clockMs = 250
        let stoppedGen = await control.markUserStopped()
        #expect(stoppedGen != sessionGen)

        // 时钟推进至 600ms，重连触发前向跨连接状态机核验，必须被拦下，新连接数严格为 0。
        clockMs = 600
        if let due = reconnectScheduledAtMs, clockMs >= due {
            if await control.shouldProceedReconnect(expectedGeneration: sessionGen) {
                newConnectionCount += 1
            }
            reconnectScheduledAtMs = nil
        }
        #expect(newConnectionCount == 0)

        // 另一独立场景：新会话期间人工接管 -> 断线重连（不重置接管态）-> 仍保持暂停 -> 显式恢复后解除。
        let activeGen = await control.beginNewUserSession()
        await control.markUserTakeover()
        #expect(await control.pausedByTakeover == true)
        #expect(await control.shouldProceedReconnect(expectedGeneration: activeGen) == true)
        #expect(await control.pausedByTakeover == true)
        await control.markExplicitResume()
        #expect(await control.pausedByTakeover == false)
    }

    @Test func webResearchNavigationSubTurnDoesNotFinishOuterTurnPrematurely() async {
        // 第四轮 P2·04 集成测试：普通入口命中 webResearchHandler，导航子任务成功、外层写入返回 unverified；
        // 断言外层 .turnFinished 严格只产生 1 次，且 lastTurnOutcome 确为 .unverified。
        let openStep = LoopTestFixtures.step(.openApplication(name: "Google Chrome"), origin: .fastPath)
        let router = FakeTurnRouter { _, _ in
            .local(steps: [openStep])
        }
        let executor = FakeStepExecutor()
        let journal = ActionJournal()
        final class NavBox: @unchecked Sendable {
            private let lock = NSLock()
            var outcome: WebNavigationOutcome?
            var count = 0
            func record(_ o: WebNavigationOutcome) {
                lock.withLock {
                    count += 1
                    outcome = o
                }
            }
        }
        let navBox = NavBox()
        let coordinator = SessionCoordinator(dependencies: .init(
            router: router,
            gate: FakeStepGate(),
            executor: executor,
            observer: FakeObserver(),
            voice: FakeVoiceIO(),
            overlay: LoopFakeOverlay(),
            journal: journal,
            eventBus: EventBus(),
            webResearchHandler: { _, _, navigate in
                let navOutcome = await navigate("打开谷歌浏览器进入Aqara官网")
                navBox.record(navOutcome)
                return DedicatedTaskResult(
                    outcome: .unverified("仅确认新增 200 字"),
                    message: "未核实备忘录是否完整写入"
                )
            }
        ))

        let timingStream = await coordinator.subscribeTiming()
        actor FinishCollector {
            var events: [LoopTimingEvent] = []
            func append(_ event: LoopTimingEvent) { events.append(event) }
        }
        let collector = FinishCollector()
        let listenTask = Task {
            for await event in timingStream {
                if event.stage == .turnFinished {
                    await collector.append(event)
                }
            }
        }

        await coordinator.start(monitorVoice: false)
        let now = Date()
        let outerTranscript = Transcript(
            id: UUID(),
            text: "去Aqara官网看产品整理到备忘录",
            isFinal: true,
            locale: "zh-CN",
            confidence: 1,
            startedAt: now,
            updatedAt: now,
            providerID: FastPathEngine.typedProviderID,
            origin: .typed
        )
        await coordinator.runTurn(transcript: outerTranscript)
        for _ in 0..<40 { await Task.yield() }

        #expect(navBox.count == 1)
        #expect(navBox.outcome == .succeeded)
        let finishes = await collector.events
        #expect(finishes.count == 1)
        #expect(finishes.first?.detail == "unverified")
        #expect(await coordinator.lastTurnOutcome == .unverified("仅确认新增 200 字"))

        listenTask.cancel()
        await coordinator.stop()
    }
}
