import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

@Suite("AgentTestBaseline")
struct AgentTestBaselineTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func optionsParseExecutionModeAndBaselineStatsWhileKeepingDefaultsUnchanged() {
        let env = ["VERSAILLES_AGENT_TEST": "1"]
        let baseArgs = ["CPMDiveApp", "--agent-test-command", "打开计算器", "--agent-test-report", "/tmp/report"]

        // 默认配置：标准模式、关闭基线统计，保持生产默认值不变。
        guard case let .enabled(defaultOpts) = AgentTestOptions.parse(arguments: baseArgs, environment: env) else {
            Issue.record("expected enabled for default options"); return
        }
        #expect(defaultOpts.executionMode == .standard)
        #expect(defaultOpts.collectBaselineStats == false)

        // 命令行启用通用模式与基线统计。
        let generalArgs = baseArgs + ["--agent-test-mode", "general", "--agent-test-baseline-stats"]
        guard case let .enabled(generalOpts) = AgentTestOptions.parse(arguments: generalArgs, environment: env) else {
            Issue.record("expected enabled for general mode"); return
        }
        #expect(generalOpts.executionMode == .general)
        #expect(generalOpts.collectBaselineStats == true)

        // 环境变量亦可控制通用模式与基线统计。
        var envGeneral = env
        envGeneral[AgentTestOptions.executionModeVariable] = "general"
        envGeneral[AgentTestOptions.baselineStatsVariable] = "1"
        guard case let .enabled(envOpts) = AgentTestOptions.parse(arguments: baseArgs, environment: envGeneral) else {
            Issue.record("expected enabled from environment"); return
        }
        #expect(envOpts.executionMode == .general)
        #expect(envOpts.collectBaselineStats == true)

        // 非法模式值或重复开关应被拒绝。
        guard case .invalid = AgentTestOptions.parse(arguments: baseArgs + ["--agent-test-mode", "turbo"], environment: env) else {
            Issue.record("expected invalid for unknown execution mode"); return
        }
        guard case .invalid = AgentTestOptions.parse(arguments: baseArgs + ["--agent-test-baseline-stats", "--agent-test-baseline-stats"], environment: env) else {
            Issue.record("expected invalid for repeated baseline stats flag"); return
        }
    }

    @Test func disablingBaselineStatsProducesIdenticalLegacyReportOutput() async throws {
        let recorder = AgentTestRecorder(
            command: "打开计算器",
            provider: .scripted,
            startedAt: start,
            executionMode: .standard,
            collectBaselineStats: false
        )
        let report = await recorder.finish(
            succeeded: true,
            timedOut: false,
            journal: [],
            captures: .init(before: "before.png", after: "after.png"),
            finishedAt: start.addingTimeInterval(0.25)
        )
        #expect(report.executionMode == nil)
        #expect(report.baselineMetrics == nil)
        let json = String(decoding: try report.encoded(), as: UTF8.self)
        #expect(!json.contains("baselineMetrics"))
        #expect(!json.contains("executionMode"))
    }

    @Test func baselineMetricsAndWhitelistedExportExcludeRawCommandAndCaptures() async throws {
        let secretCommand = "RAW_SECRET_COMMAND_TOKEN_9981 打开支持页并滚动"
        let recorder = AgentTestRecorder(
            command: secretCommand,
            provider: .configured,
            startedAt: start,
            executionMode: .general,
            collectBaselineStats: true,
            anonymousTaskID: "task-anon01",
            goalRevision: 2
        )
        let turnID = UUID()
        let base = ContinuousClock.now
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .routeDecided, timestamp: base, elapsedSinceTurnStart: .milliseconds(12), detail: "planner"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .firstPlannerLine, timestamp: base, elapsedSinceTurnStart: .milliseconds(90), detail: "round1"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .verificationStarted, timestamp: base, elapsedSinceTurnStart: .milliseconds(140), detail: "deterministic"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .verificationFinished, timestamp: base, elapsedSinceTurnStart: .milliseconds(145), detail: "incomplete"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .firstPlannerLine, timestamp: base, elapsedSinceTurnStart: .milliseconds(210), detail: "round2"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .verificationStarted, timestamp: base, elapsedSinceTurnStart: .milliseconds(250), detail: "model"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .verificationFinished, timestamp: base, elapsedSinceTurnStart: .milliseconds(310), detail: "verified"))
        await recorder.record(LoopTimingEvent(turnID: turnID, stage: .turnFinished, timestamp: base, elapsedSinceTurnStart: .milliseconds(330), detail: "done"))

        let entries = [
            JournalEntry(
                stepID: UUID(), origin: .planner, risk: .low,
                redactedLine: "scroll focused 0,-240", outcome: .failed(reason: "no change"),
                effectApplied: false, duration: .milliseconds(30), recordedAt: start, undoStrategy: .none(reason: "test")
            ),
            JournalEntry(
                stepID: UUID(), origin: .planner, risk: .low,
                redactedLine: "scroll focused 0,-240", outcome: .success,
                effectApplied: true, duration: .milliseconds(35), recordedAt: start, undoStrategy: .none(reason: "test")
            ),
        ]

        var report = await recorder.finish(
            succeeded: true,
            timedOut: false,
            journal: entries,
            captures: .init(before: "before_secret.png", after: "after_secret.png"),
            finishedAt: start.addingTimeInterval(0.35),
            paidCalls: 3
        )
        report.answer = "ANSWER_SHOULD_NOT_EXPORT"

        let metrics = try #require(report.baselineMetrics)
        #expect(metrics.taskID == "task-anon01")
        #expect(metrics.goalRevision == 2)
        #expect(metrics.executionMode == .general)
        #expect(metrics.actualRoute == "planner")
        #expect(metrics.verificationCalls == 2)
        #expect(metrics.plannerCalls == 2)
        #expect(metrics.retryCount >= 2)
        #expect(metrics.stageDurationsMs["verificationTotal"] == 65)
        #expect(metrics.steps.count == 2)
        #expect(metrics.steps[0].taskID == "task-anon01")
        #expect(metrics.steps[0].goalRevision == 2)
        #expect(metrics.steps[0].actionVerb == "scroll")
        #expect(metrics.steps[0].failureCategory == "action_failed")
        #expect(metrics.steps[1].retryIndex == 1)

        // 脱敏导出严格只包含白名单字段，不包含原始命令、截图文件名或回答内容。
        let exportJSON = String(decoding: try report.encodedBaselineExport(), as: UTF8.self)
        #expect(!exportJSON.contains(secretCommand))
        #expect(!exportJSON.contains("RAW_SECRET_COMMAND_TOKEN_9981"))
        #expect(!exportJSON.contains("before_secret.png"))
        #expect(!exportJSON.contains("after_secret.png"))
        #expect(!exportJSON.contains("ANSWER_SHOULD_NOT_EXPORT"))
        #expect(exportJSON.contains("\"taskID\" : \"task-anon01\""))
        #expect(exportJSON.contains("\"verificationCalls\" : 2"))
    }

    @Test func generalModeDisablesDedicatedPipelinesWhilePreservingGeneralActionsAndSafetyGate() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.withLock { value += 1 } }
            var current: Int { lock.withLock { value } }
        }

        func runMode(disableDedicated: Bool, blockInGate: Bool) async -> (dedicatedCalls: Int, routes: [String], gateDetails: [String], executedCount: Int, outcome: SessionTurnOutcome) {
            let dedicatedCalls = Counter()
            let clickStep = LoopTestFixtures.step(.openApplication(name: "Notes"), origin: .fastPath)
            let router = FakeTurnRouter { _, _ in .local(steps: [clickStep]) }
            let executor = FakeStepExecutor()
            let gate = FakeStepGate { _, _ in
                blockInGate ? .block(reason: "safety test block") : .allow
            }
            let coordinator = SessionCoordinator(
                dependencies: .init(
                    router: router,
                    gate: gate,
                    executor: executor,
                    observer: FakeObserver(),
                    voice: FakeVoiceIO(),
                    overlay: LoopFakeOverlay(),
                    journal: ActionJournal(),
                    eventBus: EventBus(),
                    webResearchHandler: { _, _, _ in
                        dedicatedCalls.inc()
                        return DedicatedTaskResult(outcome: .completed, message: "dedicated", routeTag: "dedicated:webResearch")
                    }
                ),
                configuration: .init(disableDedicatedPipelines: disableDedicated)
            )
            let timingStream = await coordinator.subscribeTiming()
            actor Collector {
                var routes: [String] = []
                var gateDetails: [String] = []
                func addRoute(_ detail: String) { routes.append(detail) }
                func addGate(_ detail: String) { gateDetails.append(detail) }
            }
            let collector = Collector()
            let listener = Task {
                for await event in timingStream {
                    if event.stage == .routeDecided, let detail = event.detail {
                        await collector.addRoute(detail)
                    } else if event.stage == .gateEvaluated, let detail = event.detail {
                        await collector.addGate(detail)
                    }
                }
            }
            await coordinator.start(monitorVoice: false)
            let now = Date()
            let transcript = Transcript(
                id: UUID(),
                text: "整理当前网页写进备忘录",
                isFinal: true,
                locale: "zh-CN",
                confidence: 1,
                startedAt: now,
                updatedAt: now,
                providerID: FastPathEngine.typedProviderID,
                origin: .typed
            )
            await coordinator.runTurn(transcript: transcript)
            for _ in 0..<40 { await Task.yield() }
            let outcome = await coordinator.lastTurnOutcome
            let routes = await collector.routes
            let gateDetails = await collector.gateDetails
            let executedCount = await executor.executedSteps.count
            listener.cancel()
            await coordinator.stop()
            return (dedicatedCalls.current, routes, gateDetails, executedCount, outcome)
        }

        // 默认模式：命中专用流程并记录实际路由。
        let standardRun = await runMode(disableDedicated: false, blockInGate: false)
        #expect(standardRun.dedicatedCalls == 1)
        #expect(standardRun.routes == ["dedicated:webResearch"])
        #expect(standardRun.outcome == .completed)

        // 通用模式：跳过专用流程，走通用路径。
        let generalRun = await runMode(disableDedicated: true, blockInGate: false)
        #expect(generalRun.dedicatedCalls == 0)
        #expect(generalRun.routes == ["local"])
        #expect(generalRun.executedCount == 1)
        #expect(generalRun.outcome == .completed)

        // 通用模式仍完整保留安全门拦截（执行器调用次数严格为 0）。
        let generalBlocked = await runMode(disableDedicated: true, blockInGate: true)
        #expect(generalBlocked.dedicatedCalls == 0)
        #expect(generalBlocked.routes == ["local"])
        #expect(generalBlocked.gateDetails.contains("block"))
        #expect(generalBlocked.executedCount == 0)
    }

    @Test func pr02CounterexamplesVerifyDecoupledStopConditionsAndReadOnlyRouting() {
        // 01.3 / 02.2 行为断言随 PR02 修复进入主测试集：
        // 反例 1：“向下滚动，直到看到退货政策” -> 目标可见才停；只见 Try again 时不得判为完成。
        let chrome = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 601)
        let tryAgainSnap = AccessibilitySnapshot(
            app: chrome,
            windowTitle: "支持页",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e1"), role: .button, rawRole: "AXButton",
                    subrole: nil, title: "Try again", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let scrollEntry = JournalEntry(
            id: UUID(), stepID: UUID(), origin: .planner, risk: .low,
            redactedLine: "scroll focused 0,-240", outcome: .success,
            effectApplied: true, duration: .milliseconds(30), recordedAt: Date(),
            undoStrategy: .none(reason: "test")
        )
        let scrollSpec = TaskExecutionSpec.resolve(for: "向下滚动，直到看到退货政策")
        #expect(scrollSpec.continuationMode == .untilCondition)
        #expect(scrollSpec.stopCondition == .targetVisible(target: "退货政策"))
        #expect(scrollSpec.allowedOperations == .readOnly)
        #expect(!PlannerPromptBuilder.isContinuousUntilGoalRequest("向下滚动，直到看到退货政策"))

        let tryAgainVerdict = GoalCompletionVerifier.verifyDeterministic(
            request: "向下滚动，直到看到退货政策",
            checklist: GoalChecklist.build(for: "向下滚动，直到看到退货政策"),
            history: [scrollEntry],
            snapshot: tryAgainSnap,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = tryAgainVerdict {
            #expect(missing.contains("退货政策"))
        } else {
            Issue.record("Expected incomplete when only Try again is visible, got \(tryAgainVerdict)")
        }

        // 真正看到“退货政策”时放行完成。
        let policySnap = AccessibilitySnapshot(
            app: chrome,
            windowTitle: "支持页",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e2"), role: .staticText, rawRole: "AXStaticText",
                    subrole: nil, title: "退货政策：支持 30 天无理由退货", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let visibleVerdict = GoalCompletionVerifier.verifyDeterministic(
            request: "向下滚动，直到看到退货政策",
            checklist: GoalChecklist.build(for: "向下滚动，直到看到退货政策"),
            history: [scrollEntry],
            snapshot: policySnap,
            lastScreenChanged: true
        )
        #expect(visibleVerdict == .verified)

        // 反例 2：“将图片宽度改为 2048 像素”不触发游戏逻辑，而是要求回读宽度 2048。
        let resizeSpec = TaskExecutionSpec.resolve(for: "将图片宽度改为 2048 像素")
        #expect(resizeSpec.continuationMode == .standard)
        #expect(resizeSpec.stopCondition == .valueReadback(expectedValue: "2048"))
        #expect(!PlannerPromptBuilder.isContinuousUntilGoalRequest("将图片宽度改为 2048 像素"))
        // 反例 3：“总结备忘录里的内容”为只读，不触发写入备忘录管道。
        let readNotesIntent = TaskIntentClassification.analyze("总结备忘录里的内容")
        #expect(readNotesIntent.source == .notes)
        #expect(readNotesIntent.isWriteIntent == false)
        #expect(readNotesIntent.matchesNotesWritePipeline == false)
    }
}
