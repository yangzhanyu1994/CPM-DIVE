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

        // 已在 Chrome 浏览器内通过点击链接进入目标页后，不再要求重复调用 open-url 导致多开网页。
        let browseChrome = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 402)
        let chromeSnap = AccessibilitySnapshot(
            app: browseChrome,
            windowTitle: "Aqara 产品列表",
            elements: [],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        var browseChecklist = GoalChecklist.build(for: "打开产品页查看产品列表")
        let browseHistory = [entry("click @e259"), entry("click @e256")]
        browseChecklist?.update(history: browseHistory, snapshot: chromeSnap)
        let browseVerdict = GoalCompletionVerifier.verifyDeterministic(
            request: "打开产品页查看产品列表",
            checklist: browseChecklist,
            history: browseHistory,
            snapshot: chromeSnap,
            lastScreenChanged: true
        )
        if case .verified = browseVerdict {
        } else {
            Issue.record("Expected .verified after in-tab browser clicks without duplicate open-url, got \(browseVerdict)")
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

        // 2048 单次方向键撞墙（lastScreenChanged == false）但未出现 Game Over 时，绝不能误判为已完成。
        let gameWallHit = GoalCompletionVerifier.verifyDeterministic(
            request: "打开网页玩一局2048小游戏",
            checklist: GoalChecklist.build(for: "打开网页玩一局2048小游戏"),
            history: [entry("press left")],
            snapshot: nil,
            lastScreenChanged: false
        )
        if case let .incomplete(missing) = gameWallHit {
            #expect(missing.contains("不同方向"))
        } else {
            Issue.record("Expected incomplete when 2048 hits a wall without Game Over, got \(gameWallHit)")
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
        // 第四轮 P1·01 + 第六轮测试改进：先用同一重连起点验证“未停止时确实能发起 1 次连接”，
        // 再用完全相同的起点验证“600ms 等待期间点停止，新连接数严格为 0”。
        let control = MiniCPMConnectionControl()

        // 1. 正例基线：进入重连态且未停止 -> 600ms 到期后成功发起 1 次新连接。
        _ = await control.beginNewUserSession()
        guard let baselineGen = await control.beginDisconnectReconnect() else {
            Issue.record("Expected baseline reconnect generation")
            return
        }
        var baselineConnections = 0
        if await control.shouldProceedReconnect(expectedGeneration: baselineGen) {
            baselineConnections += 1
            await control.finishReconnect()
        }
        #expect(baselineConnections == 1)

        // 2. 反例：同样先进入重连态，在 600ms 等待期第 250ms 用户点击停止 -> 到期后新连接数严格为 0。
        let sessionGen = await control.beginNewUserSession()
        guard let reconnectGen = await control.beginDisconnectReconnect() else {
            Issue.record("Expected reconnect generation before stop")
            return
        }
        #expect(reconnectGen == sessionGen)
        var clockMs = 0
        var reconnectScheduledAtMs: Int? = clockMs + 600
        var newConnectionCount = 0

        clockMs = 250
        let stoppedGen = await control.markUserStopped()
        #expect(stoppedGen != sessionGen)

        clockMs = 600
        if let due = reconnectScheduledAtMs, clockMs >= due {
            if await control.shouldProceedReconnect(expectedGeneration: reconnectGen) {
                newConnectionCount += 1
            }
            reconnectScheduledAtMs = nil
        }
        #expect(newConnectionCount == 0)

        // 3. 另一独立场景：新会话期间人工接管 -> 断线重连（不重置接管态）-> 仍保持暂停 -> 显式恢复后解除。
        let activeGen = await control.beginNewUserSession()
        await control.markUserTakeover()
        #expect(await control.pausedByTakeover == true)
        let takeoverReconnectGen = await control.beginDisconnectReconnect()
        #expect(takeoverReconnectGen == activeGen)
        #expect(await control.shouldProceedReconnect(expectedGeneration: activeGen) == true)
        #expect(await control.pausedByTakeover == true)
        await control.markExplicitResume()
        #expect(await control.pausedByTakeover == false)
    }

    @Test func stopWhileReconnectingOverlayIsBlockedProducesZeroNewConnections() async {
        // 第五轮 P1·02：模拟浮窗阻塞在显示“重连中”，在此期间用户调用停止，释放浮窗并推进等待，断言新连接次数严格为 0。
        let control = MiniCPMConnectionControl()
        _ = await control.beginNewUserSession()
        guard let reconnectGen = await control.beginDisconnectReconnect() else {
            Issue.record("Expected reconnect generation")
            return
        }
        actor OverlayGate {
            var shown = false
            var continuation: CheckedContinuation<Void, Never>?
            func waitUntilReleased() async {
                shown = true
                await withCheckedContinuation { continuation = $0 }
            }
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func inc() { lock.withLock { _value += 1 } }
        }
        let gate = OverlayGate()
        let newConnections = Counter()

        let flowTask = Task {
            await control.runReconnectFlow(
                expectedGeneration: reconnectGen,
                showReconnectingOverlay: { await gate.waitUntilReleased() },
                waitBeforeReconnect: { /* 可控零延迟模拟推进 600ms */ },
                connect: { newConnections.inc() }
            )
        }
        for _ in 0..<2_000 {
            if await gate.shown { break }
            await Task.yield()
        }
        #expect(await gate.shown == true)
        // 模拟在重连浮窗显示阻塞期触发真实停止条件（isReconnecting == true）
        #expect(await control.isReconnecting == true)
        _ = await control.markUserStopped()
        await gate.release()
        await flowTask.value
        #expect(newConnections.value == 0)
        #expect(await control.isReconnecting == false)
    }

    @Test func busySecondTaskDoesNotClearFirstTaskCancellationHandle() async {
        // 第五轮 P1·03 + 第六轮 P1·02：
        // 1. 同一注册表按 `(taskID, executionToken)` 托管取消句柄，B 返回忙碌只注销自身，绝不清除 A 的取消引用；
        // 2. 在取得任务代次后、登记取消前触发应用停止并完成清理，随后迟到的 attachCancel 必须立即触发取消且不留存（登记表为空）。
        let registry = MiniCPMTaskRegistry()
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var _v = false
            var value: Bool { lock.withLock { _v } }
            func set() { lock.withLock { _v = true } }
        }

        guard case let .startNew(idA, tokA) = await registry.begin(kind: .webResearch, resumeTaskID: nil) else {
            Issue.record("Expected startNew for A"); return
        }
        let cancelledA = Flag()
        #expect(await registry.attachCancel(taskID: idA, executionToken: tokA) { cancelledA.set() } == true)

        // 断线重连后提交 B，B 返回忙碌并注销自身，绝不破坏 A 的取消引用！
        guard case let .startNew(idB, tokB) = await registry.begin(kind: .webResearch, resumeTaskID: nil) else {
            Issue.record("Expected startNew for B"); return
        }
        #expect(await registry.attachCancel(taskID: idB, executionToken: tokB) {} == true)
        await registry.detachCancel(taskID: idB, executionToken: tokB)
        #expect(await registry.activeCancelHandlerCount == 1)

        // 同时模拟任务 C：已取得代次，但暂停在登记取消之前。
        guard case let .startNew(idC, tokC) = await registry.begin(kind: .shell, resumeTaskID: nil) else {
            Issue.record("Expected startNew for C"); return
        }

        // 用户点击停止：先令全部任务失效并触发全部已登记取消。
        await registry.cancelAllActive()
        #expect(cancelledA.value == true)
        #expect(await registry.activeCancelHandlerCount == 0)

        // 此时 C 迟到调用 attachCancel：必须被拒绝、立即同步执行取消回调，且登记表仍为空！
        let cancelledC = Flag()
        #expect(await registry.attachCancel(taskID: idC, executionToken: tokC) { cancelledC.set() } == false)
        #expect(cancelledC.value == true)
        #expect(await registry.activeCancelHandlerCount == 0)

        #expect(await registry.isActive(taskID: idA, executionToken: tokA) == false)
        #expect(await registry.isActive(taskID: idC, executionToken: tokC) == false)
        #expect(await registry.markTerminal(taskID: idA, executionToken: tokA, payload: ["status": "done"]) == false)
        if case let .replayTerminal(_, payload) = await registry.begin(kind: .webResearch, resumeTaskID: idA) {
            #expect(payload["status"] == "cancelled")
        } else {
            Issue.record("Expected cancelled replay for A")
        }
    }

    @Test func interruptingDuringWebNavigationEmitsSingleParentOutcomeAndAllowsNextTurn() async {
        // 第五轮 P2·06：导航中途触发外部中断停止，验证父任务不漏发终态且仅产生 1 次正确终态；
        // 紧接着发起第二个正常请求，验证第二个父任务也严格产生 1 次正确终态。
        actor NavBlocker {
            var entered = false
            var continuation: CheckedContinuation<Void, Never>?
            var enteredWaiter: CheckedContinuation<Void, Never>?
            func block() async {
                entered = true
                enteredWaiter?.resume()
                enteredWaiter = nil
                await withCheckedContinuation { continuation = $0 }
            }
            func waitUntilEntered() async {
                if entered { return }
                await withCheckedContinuation { enteredWaiter = $0 }
            }
            func release() {
                continuation?.resume()
                continuation = nil
            }
        }
        let blocker = NavBlocker()
        let openStep = LoopTestFixtures.step(.openApplication(name: "Google Chrome"), origin: .fastPath)
        final class TurnCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _n = 0
            func next() -> Int { lock.withLock { _n += 1; return _n } }
        }
        let routerCalls = TurnCounter()
        let router = FakeTurnRouter { _, _ in
            if routerCalls.next() == 1 {
                await blocker.block()
            }
            return .local(steps: [openStep])
        }
        let coordinator = SessionCoordinator(dependencies: .init(
            router: router,
            gate: FakeStepGate(),
            executor: FakeStepExecutor(),
            observer: FakeObserver(),
            voice: FakeVoiceIO(),
            overlay: LoopFakeOverlay(),
            journal: ActionJournal(),
            eventBus: EventBus(),
            webResearchHandler: { request, _, navigate in
                if request.contains("第一个") {
                    _ = await navigate("打开谷歌浏览器进入Aqara官网")
                    return DedicatedTaskResult(outcome: .completed, message: "ok")
                }
                return DedicatedTaskResult(outcome: .completed, message: "second ok")
            }
        ))

        let timingStream = await coordinator.subscribeTiming()
        actor Collector {
            var finishes: [LoopTimingEvent] = []
            func add(_ e: LoopTimingEvent) { finishes.append(e) }
        }
        let collector = Collector()
        let listener = Task {
            for await event in timingStream where event.stage == .turnFinished {
                await collector.add(event)
            }
        }

        await coordinator.start(monitorVoice: false)
        let t1 = Transcript(
            id: UUID(), text: "第一个：去Aqara官网整理到备忘录", isFinal: true, locale: "zh-CN",
            confidence: 1, startedAt: Date(), updatedAt: Date(),
            providerID: FastPathEngine.typedProviderID, origin: .typed
        )
        let turn1Task = Task { await coordinator.runTurn(transcript: t1) }
        await blocker.waitUntilEntered()
        #expect(await blocker.entered == true)
        let interruptTask = Task { await coordinator.interrupt(source: .ui) }
        for _ in 0..<20 { await Task.yield() }
        await blocker.release()
        await interruptTask.value
        await turn1Task.value
        for _ in 0..<40 { await Task.yield() }

        let finishesAfterFirst = await collector.finishes
        #expect(finishesAfterFirst.count == 1)
        #expect(await coordinator.lastTurnOutcome == .cancelled)

        // 紧接着发起第二个新请求，必须也准确且仅产出 1 次终态（总计 2 次，彼此不同 turnID）。
        let t2 = Transcript(
            id: UUID(), text: "第二个：整理当前页到备忘录", isFinal: true, locale: "zh-CN",
            confidence: 1, startedAt: Date(), updatedAt: Date(),
            providerID: FastPathEngine.typedProviderID, origin: .typed
        )
        await coordinator.runTurn(transcript: t2)
        for _ in 0..<40 { await Task.yield() }

        let finishesAfterSecond = await collector.finishes
        #expect(finishesAfterSecond.count == 2)
        #expect(finishesAfterSecond[0].turnID != finishesAfterSecond[1].turnID)
        #expect(await coordinator.lastTurnOutcome == .completed)

        listener.cancel()
        await coordinator.stop()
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

    @Test func decoupledStopConditionsHandleScrollTargetNumericReadbackPlay2048AndOpenedSubstep() {
        // 02.1 & 02.2 回归：
        // 1. “向下滚动，直到看到退货政策”：只看到 Try again 不得完成；看到退货政策才放行；实时续跑提示不提 Game Over。
        let chrome = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 701)
        let tryAgainSnap = AccessibilitySnapshot(
            app: chrome,
            windowTitle: "帮助中心",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e1"), role: .button, rawRole: "AXButton",
                    subrole: nil, title: "Try again", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let scrollSpec = TaskExecutionSpec.resolve(for: "向下滚动，直到看到退货政策")
        #expect(scrollSpec.continuationMode == .untilCondition)
        #expect(scrollSpec.stopCondition == .targetVisible(target: "退货政策"))
        #expect(scrollSpec.allowedOperations == .readOnly)

        let tryAgainVerdict = GoalCompletionVerifier.verifyDeterministic(
            request: "向下滚动，直到看到退货政策",
            checklist: GoalChecklist.build(for: "向下滚动，直到看到退货政策"),
            history: [entry("scroll focused 0,-300")],
            snapshot: tryAgainSnap,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = tryAgainVerdict {
            #expect(missing.contains("退货政策"))
        } else {
            Issue.record("Expected incomplete when only Try again is visible, got \(tryAgainVerdict)")
        }

        let scrollProgress = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t-scroll",
            added: [entry("scroll focused 0,-300")],
            finalState: .interrupted,
            turnOutcome: .cancelled,
            watchdogYielded: true,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false,
            taskSpec: scrollSpec
        )
        #expect(scrollProgress.payload["message"]?.contains("退货政策") == true)
        #expect(scrollProgress.payload["message"]?.contains("Game Over") == false)

        // 2. “将图片宽度改为 2048 像素”：不进游戏逻辑；未回读到 2048 时拒绝完成；回读到 2048 放行。
        let preview = AppRef(bundleID: "com.apple.Preview", name: "Preview", pid: 702)
        let oldWidthSnap = AccessibilitySnapshot(
            app: preview,
            windowTitle: "调整大小",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e3"), role: .textField, rawRole: "AXTextField",
                    subrole: nil, title: "宽度", label: "宽度", value: "1024", frame: nil,
                    isEnabled: true, isFocused: true, isSelected: false, actions: [], depth: 1, app: preview
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: ElementID(rawValue: "e3")
        )
        let newWidthSnap = AccessibilitySnapshot(
            app: preview,
            windowTitle: "调整大小",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e3"), role: .textField, rawRole: "AXTextField",
                    subrole: nil, title: "宽度", label: "宽度", value: "2048", frame: nil,
                    isEnabled: true, isFocused: true, isSelected: false, actions: [], depth: 1, app: preview
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: ElementID(rawValue: "e3")
        )
        let resizeSpec = TaskExecutionSpec.resolve(for: "将图片宽度改为 2048 像素")
        #expect(resizeSpec.continuationMode == .standard)
        #expect(resizeSpec.stopCondition == .valueReadback(expectedValue: "2048"))
        #expect(!PlannerPromptBuilder.isContinuousUntilGoalRequest("将图片宽度改为 2048 像素"))

        let notReadBack = GoalCompletionVerifier.verifyDeterministic(
            request: "将图片宽度改为 2048 像素",
            checklist: nil,
            history: [entry("type [4 chars]")],
            snapshot: oldWidthSnap,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = notReadBack {
            #expect(missing.contains("2048"))
        } else {
            Issue.record("Expected incomplete before width readback shows 2048, got \(notReadBack)")
        }
        let readBackOK = GoalCompletionVerifier.verifyDeterministic(
            request: "将图片宽度改为 2048 像素",
            checklist: nil,
            history: [entry("set-value @e3 \"2048\"")],
            snapshot: newWidthSnap,
            lastScreenChanged: true
        )
        #expect(readBackOK == .verified)

        // 3. 另测“玩 2048 到结束”：保留原游戏结束逻辑。
        let play2048Spec = TaskExecutionSpec.resolve(for: "玩 2048 到结束")
        #expect(play2048Spec.continuationMode == .playGameUntilEnd)
        #expect(play2048Spec.stopCondition == .gameOver)
        #expect(PlannerPromptBuilder.isContinuousUntilGoalRequest("玩 2048 到结束"))

        // 4. 子步骤“已打开”不能代表包含后续操作的父任务完成。
        let onlyOpened = GoalCompletionVerifier.verifyDeterministic(
            request: "打开预览，然后把图片宽度改为 2048 像素",
            checklist: GoalChecklist.build(for: "打开预览，然后把图片宽度改为 2048 像素"),
            history: [entry("open \"Preview\""), entry("activate \"Preview\"")],
            snapshot: newWidthSnap,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = onlyOpened {
            #expect(missing.contains("打开"))
        } else {
            Issue.record("Expected incomplete when only open/activate substeps ran, got \(onlyOpened)")
        }
    }

    @Test func askedOutcomeRelaysQuestionAndSpreadsheetTasksGetLargerStepBudget() {
        let askedOutcome = SessionCoordinator.classifyTurnOutcome(
            detail: "ask",
            blockReason: nil,
            unverifiedReason: nil,
            askedQuestion: "请问表格需要几列、表头是什么？"
        )
        #expect(askedOutcome == .asked("请问表格需要几列、表头是什么？"))

        let eval = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t-wps-ask",
            added: [entry("type \"姓名\""), entry("press tab")],
            finalState: .idle,
            turnOutcome: askedOutcome,
            watchdogYielded: false,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false
        )
        #expect(eval.status == "needs_input")
        #expect(eval.payload["question"] == "请问表格需要几列、表头是什么？")
        #expect(eval.payload["completed_steps"]?.contains("press tab") == true)
        #expect(eval.countsAsRequestMade)

        let spreadsheetSpec = TaskExecutionSpec.resolve(for: "在WPS表格里填入数据并加上所有框线")
        #expect(spreadsheetSpec.budget.maxStepsPerTurn >= 28)
    }

    @Test func enforcesBatchDeleteCountsFindingReportsAndVerifiedToolPayloads() {
        // 1. 批量删除 3 个文件但只删了 2 次：绝不放行 done。
        let deleteRequest = "把桌面上这三个Excel表拖到回收站"
        #expect(GoalCompletionVerifier.expectedDeleteCount(from: deleteRequest) == 3)
        let twoDeletes = [entry("click \"表1.xlsx\""), entry("press cmd+delete"), entry("click \"表2.xlsx\""), entry("press cmd+delete")]
        let shortVerdict = GoalCompletionVerifier.verifyDeterministic(
            request: deleteRequest,
            checklist: nil,
            history: twoDeletes,
            snapshot: nil,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = shortVerdict {
            #expect(missing.contains("3"))
            #expect(missing.contains("2"))
        } else {
            Issue.record("Expected incomplete verdict when only 2 of 3 deletes ran, got \(shortVerdict)")
        }
        let threeDeletes = twoDeletes + [entry("click \"表3.xlsx\""), entry("press cmd+delete")]
        let okDelete = GoalCompletionVerifier.verifyDeterministic(
            request: deleteRequest,
            checklist: nil,
            history: threeDeletes,
            snapshot: nil,
            lastScreenChanged: true
        )
        #expect(okDelete == .verified)

        // 2. “核对/查看有哪些型号”类长任务：仅点滚 2 步且未输出 answer 汇报，不得提前打勾或放行 done。
        let auditRequest = "点开产品中心，然后往下滑找到智能开关，查看里面都有哪些型号"
        #expect(GoalCompletionVerifier.requiresExplicitFindingReport(auditRequest))
        var checklist = GoalChecklist.build(for: auditRequest)
        #expect(checklist != nil)
        let browsed = [entry("click \"产品中心\""), entry("scroll \"产品中心\" 0,-500")]
        checklist?.update(history: browsed, snapshot: nil, request: auditRequest, answerShown: false)
        #expect(checklist?.remainingItems.contains(where: { $0.kind == .collectOrSearch }) == true)
        let prematureAudit = GoalCompletionVerifier.verifyDeterministic(
            request: auditRequest,
            checklist: checklist,
            history: browsed,
            snapshot: nil,
            lastScreenChanged: true,
            answerShown: false
        )
        if case .incomplete = prematureAudit {} else {
            Issue.record("Expected incomplete verdict before answer report, got \(prematureAudit)")
        }

        // 3. 工具回执严格区分 verified=true / false，屏幕未变或未核实时严禁标 verified=true。
        let unconfirmed = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t-unconfirmed",
            added: [entry("scroll \"产品中心\" 0,-500")],
            finalState: .idle,
            turnOutcome: .completed,
            watchdogYielded: false,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: false,
            answerShown: false,
            isContinuousTask: false
        )
        #expect(unconfirmed.payload["verified"] == "false")

        let confirmed = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t-confirmed",
            added: [entry("click \"产品中心\"")],
            finalState: .idle,
            turnOutcome: .completed,
            watchdogYielded: false,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false
        )
        #expect(confirmed.payload["verified"] == "true")

        // 4. 实时会话重连提示词注入：包含未完成任务上下文与 verified=true 禁谎报红线。
        let prompt = MiniCPMRealtimeSession.systemPrompt(
            locale: "zh-CN",
            mode: .omni,
            reconnectResumeHint: "原请求「核对官网开关型号」（已完成：click 产品中心）"
        )
        #expect(prompt.contains("verified=true"))
        #expect(prompt.contains("重连上下文"))
        #expect(prompt.contains("核对官网开关型号"))
    }
}
