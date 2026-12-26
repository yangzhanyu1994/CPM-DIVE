import Foundation
import Testing
import CPMDiveCore
import CPMDiveProviders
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
        // 第三轮 P1·05：先验 task_id 再选路径；未知/过期拒绝，已完成跨两次调用幂等重放，不增加底层执行次数。
        let registry = MiniCPMTaskRegistry()

        // 1. 未知/过期 ID 直接拒绝，绝不创建新任务。
        let unknown = await registry.begin(resumeTaskID: "expired_99")
        #expect(unknown == .rejectedUnknown(taskID: "expired_99"))

        // 2. 不带 ID 正常创建新任务；执行中重放返回 alreadyRunning。
        let first = await registry.begin(resumeTaskID: nil)
        guard case let .startNew(id1) = first else {
            Issue.record("Expected startNew, got \(first)")
            return
        }
        #expect(await registry.begin(resumeTaskID: id1) == .alreadyRunning(taskID: id1))

        // 3. 标记暂停后再带同 ID 恢复，带回已完成步骤。
        await registry.markPaused(taskID: id1, completedSteps: ["open Notes", "press cmd+n"])
        #expect(await registry.begin(resumeTaskID: id1) == .resumePaused(taskID: id1, completedSteps: ["open Notes", "press cmd+n"]))

        // 4. 完成后保留终态，即使换一个 tool_call_id 再次重放也幂等返回最近结果，绝不从头执行。
        await registry.markTerminal(taskID: id1, payload: ["status": "done", "result": "wrote once"])
        let replay = await registry.begin(resumeTaskID: id1)
        #expect(replay == .replayTerminal(taskID: id1, payload: ["task_id": id1, "status": "done", "result": "wrote once"]))

        // 5. 新请求不带 task_id 仍能正常开启全新任务。
        let second = await registry.begin(resumeTaskID: nil)
        guard case let .startNew(id2) = second else {
            Issue.record("Expected second startNew, got \(second)")
            return
        }
        #expect(id2 != id1)

        // 第三轮 P2·01/04：快捷入口专用处理器返回失败/取消/未核实，终态分类必须与文案一致，绝不误标 completed。
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "failed", blockReason: "exit 1", unverifiedReason: nil) == .failed("exit 1"))
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "cancelled", blockReason: nil, unverifiedReason: nil) == .cancelled)
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "unverified", blockReason: nil, unverifiedReason: "partial") == .unverified("partial"))
        #expect(SessionCoordinator.classifyTurnOutcome(detail: "web-research-done", blockReason: nil, unverifiedReason: nil) == .completed)
    }
}
