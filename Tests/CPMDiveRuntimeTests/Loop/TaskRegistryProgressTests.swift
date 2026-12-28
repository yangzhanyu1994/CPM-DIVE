import Foundation
import Testing
@testable import CPMDiveRuntime

@Suite("TaskRegistryProgress")
struct TaskRegistryProgressTests {
    private final class MockClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval
        init(_ initial: TimeInterval = 1_000) { current = initial }
        func now() -> TimeInterval { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
    }

    @Test func tracksRevisionConditionsSideEffectsAcrossRevisionsAndReconnect() async throws {
        let clock = MockClock()
        let registry = MiniCPMTaskRegistry(taskTTLSeconds: 120, clock: { clock.now() })

        guard case let .startNew(taskID, tok1) = await registry.begin(kind: .desktop, resumeTaskID: nil) else {
            Issue.record("expected startNew"); return
        }

        // 更新已验证条件、剩余条件与当前目标引用。
        let targetRef = MiniCPMTaskRegistry.TargetReference(
            appBundleID: "com.google.Chrome",
            windowTitle: "X7 Support",
            pageIdentity: "tab:support-x7",
            targetHint: "X7 manual v2.1"
        )
        #expect(await registry.updateProgress(
            taskID: taskID,
            executionToken: tok1,
            expectedRevision: 1,
            verifiedConditions: ["model=X7"],
            remainingConditions: ["download manual", "rename file"],
            currentTargetRef: .some(targetRef),
            recentStepNote: "opened support page"
        ))

        // 在点击下载前登记副作用步骤：pending -> dispatched；并登记另一个未发出的保存步骤 pending。
        guard case .registered(let dlPending) = await registry.registerSideEffect(
            taskID: taskID, executionToken: tok1, stepKey: "download:x7-v2.1", actionKind: "download"
        ) else {
            Issue.record("expected registered for download"); return
        }
        #expect(dlPending.state == .pending)
        #expect(dlPending.revision == 1)
        #expect(await registry.transitionSideEffect(
            taskID: taskID, executionToken: tok1, stepKey: "download:x7-v2.1", to: .dispatched
        ))

        guard case .registered(let savePending) = await registry.registerSideEffect(
            taskID: taskID, executionToken: tok1, stepKey: "save:downloads", actionKind: "save"
        ) else {
            Issue.record("expected registered for save"); return
        }
        #expect(savePending.state == .pending)

        // 模拟用户改口（“只要中文版，改存到桌面”）：递增 revision，作废未发出的 save:downloads，但跨版本保留已发出的 download:x7-v2.1。
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var current: Bool { lock.withLock { value } }
        }
        let oldCancelled = Flag()
        #expect(await registry.attachCancel(taskID: taskID, executionToken: tok1) { oldCancelled.set() })

        let revised = try #require(await registry.reviseGoal(
            taskID: taskID,
            keepVerifiedConditions: ["model=X7"],
            newRemainingConditions: ["language=zh", "destination=Desktop"]
        ))
        #expect(oldCancelled.current == true)
        #expect(revised.revision == 2)
        #expect(revised.executionToken != tok1)
        #expect(revised.supersededPendingKeys == ["save:downloads"])
        #expect(revised.preservedDispatchedSteps.map(\.stepKey) == ["download:x7-v2.1"])

        // 旧令牌/旧版本回调无法改写任务或推进副作用状态。
        #expect(!(await registry.isActive(taskID: taskID, executionToken: tok1)))
        #expect(!(await registry.updateProgress(taskID: taskID, executionToken: tok1, recentStepNote: "late")))
        #expect(!(await registry.transitionSideEffect(taskID: taskID, executionToken: tok1, stepKey: "download:x7-v2.1", to: .confirmed)))
        #expect(!(await registry.markTerminal(taskID: taskID, executionToken: tok1, payload: ["status": "done"])))

        // 新版本试图重复登记已发出的 download:x7-v2.1 -> 必须返回 alreadyCommitted，避免跨版本重复提交。
        let dupCheck = await registry.registerSideEffect(
            taskID: taskID, executionToken: revised.executionToken, stepKey: "download:x7-v2.1", actionKind: "download"
        )
        if case let .alreadyCommitted(existing) = dupCheck {
            #expect(existing.state == .dispatched)
            #expect(existing.revision == 1)
        } else {
            Issue.record("Expected alreadyCommitted for dispatched step across revisions, got \(dupCheck)")
        }

        // 新版本可对结果不明的已发出步骤标记 uncertain，并暂停后重连恢复沿用同一标识与状态。
        #expect(await registry.transitionSideEffect(
            taskID: taskID, executionToken: revised.executionToken, stepKey: "download:x7-v2.1", to: .uncertain, evidence: "response lost"
        ))
        #expect(await registry.markPaused(taskID: taskID, executionToken: revised.executionToken, completedSteps: ["verified X7"]))

        // 模拟重连（未过期，推进 30 秒）：沿用同一 taskID 与副作用事实。
        clock.advance(by: 30)
        guard case let .resumePaused(resumedID, tok3, _) = await registry.begin(kind: .desktop, resumeTaskID: taskID) else {
            Issue.record("expected resumePaused after reconnect"); return
        }
        #expect(resumedID == taskID)
        let snapAfterReconnect = try #require(await registry.progress(for: taskID))
        #expect(snapAfterReconnect.revision == 2)
        #expect(snapAfterReconnect.sideEffects["download:x7-v2.1"]?.state == .uncertain)

        // 重连后仍不允许重复提交结果不明的步骤，核对确认后方可标为 confirmed。
        if case let .alreadyCommitted(uncertainRec) = await registry.registerSideEffect(
            taskID: taskID, executionToken: tok3, stepKey: "download:x7-v2.1", actionKind: "download"
        ) {
            #expect(uncertainRec.state == .uncertain)
        } else {
            Issue.record("Expected alreadyCommitted for uncertain step after reconnect")
        }
        #expect(await registry.transitionSideEffect(
            taskID: taskID, executionToken: tok3, stepKey: "download:x7-v2.1", to: .confirmed, evidence: "file exists on Desktop"
        ))
        // 已证实不可被降级回 uncertain 或 pending。
        #expect(!(await registry.transitionSideEffect(
            taskID: taskID, executionToken: tok3, stepKey: "download:x7-v2.1", to: .uncertain
        )))
    }

    @Test func mockClockEnforcesExpirationAndSessionCleanupClearsSensitiveContext() async throws {
        let clock = MockClock(5_000)
        let registry = MiniCPMTaskRegistry(taskTTLSeconds: 60, clock: { clock.now() })

        guard case let .startNew(taskID, tok1) = await registry.begin(kind: .desktop, resumeTaskID: nil) else {
            Issue.record("expected startNew"); return
        }
        #expect(await registry.updateProgress(
            taskID: taskID,
            executionToken: tok1,
            currentTargetRef: .some(.init(appBundleID: "com.apple.Safari", windowTitle: "Secret Window", pageIdentity: "https://private.example/doc"))
        ))
        #expect(await registry.markPaused(taskID: taskID, executionToken: tok1, completedSteps: ["step1"]))

        // 模拟时钟超时（前进 61 秒 > TTL 60 秒）：过期任务必须拒绝续跑且清空敏感目标引用。
        clock.advance(by: 61)
        let expiredDecision = await registry.begin(kind: .desktop, resumeTaskID: taskID)
        #expect(expiredDecision == .rejectedExpired(taskID: taskID))
        let expiredProgress = try #require(await registry.progress(for: taskID))
        #expect(expiredProgress.currentTargetRef == nil)
        #expect(expiredProgress.isTerminal == true)

        // 新建会话任务后调用 endSessionCleanup()：清空所有敏感目标引用与取消句柄。
        guard case let .startNew(taskID2, tok2) = await registry.begin(kind: .webResearch, resumeTaskID: nil) else {
            Issue.record("expected startNew for second task"); return
        }
        #expect(await registry.updateProgress(
            taskID: taskID2,
            executionToken: tok2,
            currentTargetRef: .some(.init(appBundleID: "com.google.Chrome", windowTitle: "Sensitive Tab", pageIdentity: "tab:99"))
        ))
        await registry.endSessionCleanup()
        let cleaned = try #require(await registry.progress(for: taskID2))
        #expect(cleaned.currentTargetRef == nil)
        #expect(cleaned.isTerminal == true)
        #expect(await registry.activeCancelHandlerCount == 0)
        // 清理后的晚到回调绝不能改写任务。
        #expect(!(await registry.markTerminal(taskID: taskID2, executionToken: tok2, payload: ["status": "done"])))
    }
}
