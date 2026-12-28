import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

@Suite("ActionEffectPolicy")
struct ActionEffectPolicyTests {
    @Test func handlesLoadingNoProgressTimedOutSaveAndWrongPageDeterministically() {
        // 1. 页面加载中（忽略广告动画）-> 限时重读，超限则暂停。
        let loadExp = ActionExpectation(kind: .targetAreaReady, hasSideEffect: false, expectedMarker: "X7 中文版")
        #expect(ActionEffectPolicy.decideNextStep(
            expectation: loadExp,
            observation: .init(pageStillLoading: true, onlyUnrelatedAnimation: true, loadingRecheckAttempts: 1, maxLoadingRechecks: 3)
        ) == .waitForTargetAreaAndReread(remainingAttempts: 2))
        if case .pauseAndReport = ActionEffectPolicy.decideNextStep(
            expectation: loadExp,
            observation: .init(pageStillLoading: true, loadingRecheckAttempts: 3, maxLoadingRechecks: 3)
        ) {
            // expected
        } else {
            Issue.record("Expected pause after exhausting bounded loading rechecks")
        }

        // 2. 只读步骤无进展 -> 第 1 次重定位，第 2 次换方法，第 3 次有限退出。
        let readExp = ActionExpectation(kind: .readOnlyNavigation, hasSideEffect: false)
        #expect(ActionEffectPolicy.decideNextStep(expectation: readExp, observation: .init(readOnlyNoProgressAttempts: 0)) == .relocateOnce)
        #expect(ActionEffectPolicy.decideNextStep(expectation: readExp, observation: .init(readOnlyNoProgressAttempts: 1)) == .switchMethodOnce)
        if case .pauseAndReport = ActionEffectPolicy.decideNextStep(expectation: readExp, observation: .init(readOnlyNoProgressAttempts: 2)) {
            // expected
        } else {
            Issue.record("Expected pause after relocate + switch method")
        }

        // 3. 保存已发出但超时 / AX 操作超时 -> 绝不直接再点一次，只读核对结果。
        let saveExp = ActionExpectation(kind: .mutatingSaveOrDownload, hasSideEffect: true)
        if case .readOnlyVerifySideEffect = ActionEffectPolicy.decideNextStep(
            expectation: saveExp,
            observation: .init(executionTimedOut: true, provedNoEffect: false)
        ) {
            // expected
        } else {
            Issue.record("Expected readOnlyVerifySideEffect when save timed out")
        }
        // 仅明确证明上次未产生效果时才允许安全重试。
        #expect(ActionEffectPolicy.decideNextStep(
            expectation: saveExp,
            observation: .init(executionTimedOut: false, provedNoEffect: true)
        ) == .retryUnappliedStep)

        // 4. 找到错误页面或文件 -> 回退到最近已验证步骤重选候选。
        let wrongExp = ActionExpectation(kind: .readOnlyNavigation, hasSideEffect: false, lastVerifiedCheckpoint: "verified_x7_model_list")
        if case let .rollbackToVerifiedCheckpoint(cp, _) = ActionEffectPolicy.decideNextStep(
            expectation: wrongExp,
            observation: .init(wrongTargetMatched: true)
        ) {
            #expect(cp == "verified_x7_model_list")
        } else {
            Issue.record("Expected rollback to last verified checkpoint")
        }

        // 5. 确定性证据优先：模型判断不得推翻明确的失败或安全拦截。
        let blocked = ActionEffectPolicy.reconcile(
            deterministic: .incomplete(missing: "未回读宽度"),
            modelVerdict: .verified
        )
        #expect(blocked == .incomplete(missing: "未回读宽度"))
        let safetyOverride = ActionEffectPolicy.reconcile(
            deterministic: .verified,
            modelVerdict: .verified,
            safetyBlocked: true
        )
        if case .blocked = safetyOverride {} else {
            Issue.record("Model must never override safety block")
        }

        // 6. 部分完成报告包含已完成项、缺失项与最小用户动作。
        let partial = PartialCompletionReport(
            completedItems: ["已找到 X7 中文版说明书"],
            missingItems: ["尚未写入桌面"],
            minimalUserAction: "请在弹出的保存框中点击保存"
        )
        let summary = partial.formattedMessage(chinese: true)
        #expect(summary.contains("已完成"))
        #expect(summary.contains("缺失"))
        #expect(summary.contains("请你协助"))
    }

    @Test func dedicatedPipelineExitAllowsFallbackOnlyWhenPreconditionUnmetWithoutSideEffect() async {
        // 前置条件不满足且无副作用 -> 允许转回通用循环。
        #expect(DedicatedPipelineExitPolicy.decide(
            outcome: .failed("未匹配到专用站点结构"),
            preconditionUnmet: true,
            sideEffectDispatchedOrWritten: false
        ) == .fallbackToGeneralLoop)

        // 已写入或已提交 -> 先核对结果，不切通道重跑。
        #expect(DedicatedPipelineExitPolicy.decide(
            outcome: .failed("响应丢失"),
            preconditionUnmet: true,
            sideEffectDispatchedOrWritten: true
        ) == .verifyExistingSideEffectFirst)

        // 安全拦截、拒绝或用户停止 -> 严禁切换通道继续执行。
        #expect(DedicatedPipelineExitPolicy.decide(
            outcome: .blocked("敏感操作拦截"),
            preconditionUnmet: true,
            sideEffectDispatchedOrWritten: false
        ) == .stopAndReport(.blocked("敏感操作拦截")))
        #expect(DedicatedPipelineExitPolicy.decide(
            outcome: .cancelled,
            preconditionUnmet: true,
            sideEffectDispatchedOrWritten: false
        ) == .stopAndReport(.cancelled))

        // 端到端 SessionCoordinator 集成验证：
        // A) 专用流程前置条件不满足且无副作用 -> 自动回退到通用路由并完成。
        let step = LoopTestFixtures.step(.openApplication(name: "Safari"), origin: .fastPath)
        let executorA = FakeStepExecutor()
        let coordA = SessionCoordinator(dependencies: .init(
            router: FakeTurnRouter { _, _ in .local(steps: [step]) },
            gate: FakeStepGate(),
            executor: executorA,
            observer: FakeObserver(),
            voice: FakeVoiceIO(),
            overlay: LoopFakeOverlay(),
            journal: ActionJournal(),
            eventBus: EventBus(),
            webResearchHandler: { _, _, _ in
                DedicatedTaskResult(
                    outcome: .failed("precondition unmet"),
                    message: "无专用结构，交回通用循环",
                    routeTag: "dedicated:webResearch",
                    preconditionUnmetWithoutSideEffect: true,
                    sideEffectDispatched: false
                )
            }
        ))
        await coordA.start(monitorVoice: false)
        let now = Date()
        let transcript = Transcript(
            id: UUID(), text: "下载 X7 说明书", isFinal: true, locale: "zh-CN",
            confidence: 1, startedAt: now, updatedAt: now,
            providerID: FastPathEngine.typedProviderID, origin: .typed
        )
        await coordA.runTurn(transcript: transcript)
        #expect(await executorA.executedSteps.count == 1)
        #expect(await coordA.lastTurnOutcome == .completed)
        await coordA.stop()

        // B) 专用流程被安全拦截 -> 严禁回退通用路由，通用执行器调用严格为 0。
        let executorB = FakeStepExecutor()
        let coordB = SessionCoordinator(dependencies: .init(
            router: FakeTurnRouter { _, _ in .local(steps: [step]) },
            gate: FakeStepGate(),
            executor: executorB,
            observer: FakeObserver(),
            voice: FakeVoiceIO(),
            overlay: LoopFakeOverlay(),
            journal: ActionJournal(),
            eventBus: EventBus(),
            webResearchHandler: { _, _, _ in
                DedicatedTaskResult(
                    outcome: .blocked("安全拦截"),
                    message: "已由安全策略拦截",
                    routeTag: "dedicated:shell",
                    preconditionUnmetWithoutSideEffect: true,
                    sideEffectDispatched: false
                )
            }
        ))
        await coordB.start(monitorVoice: false)
        await coordB.runTurn(transcript: transcript)
        #expect(await executorB.executedSteps.count == 0)
        if case .blocked = await coordB.lastTurnOutcome {} else {
            Issue.record("Expected blocked outcome without falling back to general loop")
        }
        await coordB.stop()
    }
}
