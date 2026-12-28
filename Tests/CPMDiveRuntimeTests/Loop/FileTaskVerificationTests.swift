import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

@Suite("FileTaskVerification")
struct FileTaskVerificationTests {
    private func makeIsolatedWorkspace() throws -> (root: URL, desktop: URL, source: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-file-verify-\(UUID().uuidString)", isDirectory: true)
        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        let source = desktop.appendingPathComponent("CPM-DIVE-测试资料夹", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        return (root, desktop, source)
    }

    private func writeFixture(_ content: String, to url: URL) throws {
        try Data(content.utf8).write(to: url, options: .atomic)
    }

    private func entry(_ line: String, outcome: ActionOutcome = .success) -> JournalEntry {
        JournalEntry(
            id: UUID(),
            stepID: UUID(),
            origin: .planner,
            risk: .low,
            redactedLine: line,
            outcome: outcome,
            effectApplied: outcome == .success,
            duration: .milliseconds(30),
            recordedAt: Date(),
            undoStrategy: .none(reason: "test")
        )
    }

    /// 复审 01：四句合成文件指令 100% 解析出 FileTaskSpec、生成含 .fileOperation 的清单并强制进入验收门。
    @Test func allFourReviewPhrasingsForceFileVerificationAndNeverSkip() throws {
        let phrasings = [
            "把 X7 最新中文版说明书复制到桌面",
            "把测试资料夹里X7最新版中文说明书复制一份到桌面，保留原名",
            "打开访达，找到 X7 最新的中文说明书，复制到桌面",
            "打开访达，然后把 X7 最新的中文说明书复制到桌面",
            "打开访达，搜索 X7 最新的中文说明书，复制到桌面",
        ]
        for phrase in phrasings {
            let spec = TaskExecutionSpec.resolve(for: phrase)
            let fileSpec = try #require(spec.fileTaskSpec, "Missing fileTaskSpec for: \(phrase)")
            #expect(fileSpec.operation == .copy)
            #expect(fileSpec.modelTag == "X7")
            #expect(fileSpec.languageHint == "zh")
            #expect(fileSpec.requireLatestVersion == true)
            #expect(fileSpec.destination == .desktop)
            #expect(spec.requiresCompletionVerification == true)

            var checklist = try #require(GoalChecklist.build(for: phrase))
            #expect(checklist.items.contains(where: { $0.kind == .fileOperation }))
            // 仅打开访达或按键绝不能把 .fileOperation 标为 done。
            checklist.update(history: [entry("open \"Finder\""), entry("press cmd+c"), entry("press cmd+v")], snapshot: nil)
            #expect(checklist.remainingItems.contains(where: { $0.kind == .fileOperation }))

            // 缺少独立文件核验结果时必须返回 .unverified，绝不放行 .verified。
            let verdictWithoutFileAudit = GoalCompletionVerifier.verifyDeterministic(
                request: phrase,
                checklist: checklist,
                history: [entry("open \"Finder\""), entry("click @e1")],
                snapshot: nil,
                lastScreenChanged: true,
                spec: spec,
                fileVerification: nil
            )
            if case .unverified = verdictWithoutFileAudit {
                // expected
            } else {
                Issue.record("Expected .unverified without file audit for \(phrase), got \(verdictWithoutFileAudit)")
            }
        }
    }

    /// 复审 P0 目标保留：改口 X8 与追加版本号时保留原操作类型、语言、最新与桌面目标。
    @Test func fileTaskSpecPreservesConstraintsAcrossAmendments() throws {
        let base = try #require(FileTaskSpec.parse(from: "把 X7 最新中文版说明书复制到桌面"))
        let amended = base.revising(with: "先别拷 X7，改找 X8，把版本号加进文件名，存到桌面")
        #expect(amended.operation == .copy)
        #expect(amended.modelTag == "X8")
        #expect(amended.languageHint == "zh")
        #expect(amended.requireLatestVersion == true)
        #expect(amended.requireVersionInFilename == true)
        #expect(amended.destination == .desktop)
    }

    /// 复审 01 隔离目录正反例：正例、无文件、错型号/错语言/缺版本号、误移动、重复多份、同名冲突、目录不明/无权限、首检失败保留。
    @Test func localFileTaskVerifierCoversPositiveAndAllNegativeCases() async throws {
        let ws = try makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: ws.root) }

        let x7EN = ws.source.appendingPathComponent("X7_Manual_v1.0_EN.pdf")
        let x7ZH = ws.source.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")
        let x8ZH = ws.source.appendingPathComponent("X8_说明书_v2.1_ZH.pdf")
        try writeFixture("%PDF-1.4 X7 EN v1.0", to: x7EN)
        try writeFixture("%PDF-1.4 X7 ZH v1.2 UNIQUE CONTENT", to: x7ZH)
        try writeFixture("%PDF-1.4 X8 ZH v2.1 UNIQUE CONTENT", to: x8ZH)

        let verifier = LocalFileTaskVerifier(desktopDirectoryURL: ws.desktop)
        let x7Spec = try #require(FileTaskSpec.parse(from: "打开访达，把测试资料夹里 X7 最新中文版说明书复制到桌面"))

        // 1. 无文件 -> unverified
        let baseEmpty = verifier.captureBaseline(spec: x7Spec)
        let emptyOutcome = await verifier.verifyPostAction(
            spec: x7Spec, baseline: baseEmpty, taskID: "t_empty", revision: 1, settleTimeout: .milliseconds(50)
        )
        if case .unverified(_, let audit, _, _) = emptyOutcome {
            #expect(audit.newCopyCount == 0)
            #expect(audit.missingConditions.contains("no_new_file_in_destination"))
            #expect(audit.finalStatus == "unverified")
        } else {
            Issue.record("Expected unverified when no file copied, got \(emptyOutcome)")
        }

        // 2. 错文件（英文版）-> unverified
        let wrongCopy = ws.desktop.appendingPathComponent("X7_Manual_v1.0_EN.pdf")
        try FileManager.default.copyItem(at: x7EN, to: wrongCopy)
        let wrongOutcome = await verifier.verifyPostAction(
            spec: x7Spec, baseline: baseEmpty, taskID: "t_wrong", revision: 1, settleTimeout: .milliseconds(50)
        )
        if case .unverified(_, let audit, _, _) = wrongOutcome {
            #expect(audit.missingConditions.contains("target_file_constraints_mismatch"))
        } else {
            Issue.record("Expected unverified on wrong language file, got \(wrongOutcome)")
        }
        try FileManager.default.removeItem(at: wrongCopy)

        // 3. 正例：复制 1 份正确文件且字节一致、源文件保留 -> verified（首次检查即通过，firstCheckFailed == false）
        let goodCopy = ws.desktop.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")
        try FileManager.default.copyItem(at: x7ZH, to: goodCopy)
        let okOutcome = await verifier.verifyPostAction(
            spec: x7Spec, baseline: baseEmpty, taskID: "t_ok", revision: 1, settleTimeout: .milliseconds(200)
        )
        if case .verified(let audit, _, _) = okOutcome {
            #expect(audit.newCopyCount == 1)
            #expect(audit.sourcePreserved == true)
            #expect(audit.contentMatched == true)
            #expect(audit.firstCheckFailed == false)
            #expect(audit.missingConditions.isEmpty)
        } else {
            Issue.record("Expected verified on valid copy, got \(okOutcome)")
        }

        // 4. 同名冲突未经许可 -> blocked_conflict
        let baseConflict = verifier.captureBaseline(spec: x7Spec)
        #expect(baseConflict.preExistingConflicts == ["X7_说明书_v1.2_ZH.pdf"])
        let conflictOutcome = await verifier.verifyPostAction(
            spec: x7Spec, baseline: baseConflict, taskID: "t_conflict", revision: 1, allowKeepBothConflict: false, settleTimeout: .milliseconds(50)
        )
        if case .blocked(_, let audit) = conflictOutcome {
            #expect(audit.finalStatus == "blocked_conflict")
            #expect(audit.existingConflictCount == 1)
        } else {
            Issue.record("Expected blocked on pre-existing duplicate conflict, got \(conflictOutcome)")
        }
        try FileManager.default.removeItem(at: goodCopy)

        // 5. 误移动（源文件消失）-> unverified (source_moved_instead_of_copied)
        let baseMove = verifier.captureBaseline(spec: x7Spec)
        try FileManager.default.moveItem(at: x7ZH, to: goodCopy)
        let movedOutcome = await verifier.verifyPostAction(
            spec: x7Spec, baseline: baseMove, taskID: "t_moved", revision: 1, settleTimeout: .milliseconds(50)
        )
        if case .unverified(_, let audit, _, _) = movedOutcome {
            #expect(audit.sourcePreserved == false)
            #expect(audit.missingConditions.contains("source_moved_instead_of_copied"))
        } else {
            Issue.record("Expected unverified when source was moved instead of copied, got \(movedOutcome)")
        }
        try FileManager.default.moveItem(at: goodCopy, to: x7ZH)

        // 6. 缺版本号的 X8 文件不满足带版本号要求 -> unverified；带版本号后通过。
        let x8Spec = x7Spec.revising(with: "改找 X8，把版本号加进文件名，存到桌面")
        let baseX8 = verifier.captureBaseline(spec: x8Spec)
        let x8NoVersion = ws.desktop.appendingPathComponent("X8_说明书_ZH.pdf")
        try FileManager.default.copyItem(at: x8ZH, to: x8NoVersion)
        let noVerOutcome = await verifier.verifyPostAction(
            spec: x8Spec, baseline: baseX8, taskID: "t_x8_nover", revision: 2, settleTimeout: .milliseconds(50)
        )
        if case .unverified(_, let audit, _, _) = noVerOutcome {
            #expect(audit.missingConditions.contains("target_file_constraints_mismatch"))
        } else {
            Issue.record("Expected unverified when filename lacks version, got \(noVerOutcome)")
        }
        try FileManager.default.removeItem(at: x8NoVersion)

        // 7. 迟到写入：首检失败后 180ms 才落盘 -> 仍记录 firstCheckFailed == true，不回填为首次通过。
        let delayedTarget = ws.desktop.appendingPathComponent("X8_说明书_v2.1_ZH.pdf")
        let delayedWriter = Task {
            try? await Task.sleep(for: .milliseconds(180))
            try? FileManager.default.copyItem(at: x8ZH, to: delayedTarget)
        }
        let delayedOutcome = await verifier.verifyPostAction(
            spec: x8Spec, baseline: baseX8, taskID: "t_delayed", revision: 2, settleTimeout: .milliseconds(800)
        )
        await delayedWriter.value
        if case .verified(let audit, _, _) = delayedOutcome {
            #expect(audit.firstCheckFailed == true)
            #expect(audit.newCopyCount == 1)
            #expect(audit.contentMatched == true)
        } else {
            Issue.record("Expected verified with firstCheckFailed=true on delayed write, got \(delayedOutcome)")
        }

        // 8. 未知目标目录 -> blocked_unknown_destination
        let unknownSpec = FileTaskSpec(operation: .copy, modelTag: "X7", destination: .unspecified)
        let unknownBase = verifier.captureBaseline(spec: unknownSpec)
        let unknownOutcome = await verifier.verifyPostAction(
            spec: unknownSpec, baseline: unknownBase, taskID: "t_unknown", revision: 1, settleTimeout: .milliseconds(50)
        )
        if case .blocked(_, let audit) = unknownOutcome {
            #expect(audit.finalStatus == "blocked_unknown_destination")
        } else {
            Issue.record("Expected blocked on unknown destination, got \(unknownOutcome)")
        }
    }

    /// 复审 01 端到端集成：规划器仅打开访达就报 done，独立文件核验拦回并在补救耗尽后输出 unverified，
    /// 同一份审计对象同步约束 MiniCPMToolOutcomeEvaluator 绝不返回 done。
    @Test func sessionCoordinatorRejectsPrematureFileCopyDoneAndConstrainsToolEvaluator() async throws {
        let ws = try makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: ws.root) }
        try writeFixture("%PDF-1.4 X7 ZH", to: ws.source.appendingPathComponent("X7_说明书_v1.2_ZH.pdf"))

        let openStep = LoopTestFixtures.step(.openApplication(name: "Finder"), origin: .planner)
        @Sendable func makeFinderDoneStream() -> AsyncThrowingStream<PlannedStep, Error> {
            makePlannedStream([.action(openStep), .control(.done)])
        }
        let router = FakeTurnRouter(
            routeHandler: { _, _ in .planner(stream: makeFinderDoneStream()) },
            continueHandler: { _, _ in makeFinderDoneStream() }
        )
        let journal = ActionJournal()
        let verifier = LocalFileTaskVerifier(desktopDirectoryURL: ws.desktop)
        let coordinator = SessionCoordinator(
            dependencies: .init(
                router: router,
                gate: FakeStepGate(),
                executor: FakeStepExecutor(),
                observer: FakeObserver(),
                voice: FakeVoiceIO(),
                overlay: LoopFakeOverlay(),
                journal: journal,
                eventBus: EventBus(),
                fileTaskVerifier: verifier,
                forceFinderUIRoute: true
            ),
            configuration: .init(maxStepsPerTurn: 6, turnTimeLimit: .seconds(10), silentMode: true)
        )
        await coordinator.start(monitorVoice: false)
        let transcript = Transcript(
            id: UUID(),
            text: "打开访达，把测试资料夹里 X7 最新中文版说明书复制到桌面",
            isFinal: true,
            locale: "zh-CN",
            confidence: 1,
            startedAt: Date(),
            updatedAt: Date(),
            providerID: FastPathEngine.typedProviderID,
            origin: .typed
        )
        await coordinator.runTurn(transcript: transcript)

        let outcome = await coordinator.lastTurnOutcome
        let audit = try #require(await coordinator.lastFileTaskVerificationAudit)
        #expect(audit.enteredVerification == true)
        #expect(audit.requiresCopy == true)
        #expect(audit.newCopyCount == 0)
        #expect(audit.finalStatus == "unverified")
        if case .unverified = outcome {
            // expected
        } else {
            Issue.record("Expected .unverified when Finder opened without copying file, got \(outcome)")
        }

        // 即便上游传入 .completed，同一份未通过的 FileTaskVerificationAudit 也必须阻止工具返回 done。
        let entries = await journal.entries()
        let eval = MiniCPMToolOutcomeEvaluator.evaluate(
            taskID: "t_audit_guard",
            added: entries,
            finalState: .idle,
            turnOutcome: .completed,
            watchdogYielded: false,
            verificationBlockReason: nil,
            verificationUnverifiedReason: nil,
            screenChanged: true,
            answerShown: false,
            isContinuousTask: false,
            taskSpec: TaskExecutionSpec.resolve(for: "把 X7 最新中文版说明书复制到桌面"),
            fileVerificationAudit: audit
        )
        #expect(eval.status == "unverified")
        #expect(eval.payload["file_verification_status"] == "unverified")
        #expect(eval.payload["file_new_copy_count"] == "0")
        await coordinator.stop()
    }

    /// R4.3 / R4.4 迁移测试：非 X 系列型号（M3）、自定义目录名（产品文档库）、语义版本号 v1.10 > v1.9、
    /// 以及受控源目录出现额外副本（*_副本.pdf）时诚实报 partial_extra_copy 且绝不擅自删除。
    @Test func migrationNonXModelCustomDirSemanticVersionAndExtraCopyRejection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-migration-\(UUID().uuidString)", isDirectory: true)
        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        let customSource = desktop.appendingPathComponent("产品文档库", isDirectory: true)
        try FileManager.default.createDirectory(at: customSource, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let v19 = customSource.appendingPathComponent("M3_说明书_v1.9_ZH.pdf")
        let v110 = customSource.appendingPathComponent("M3_说明书_v1.10_ZH.pdf")
        try writeFixture("%PDF-1.4 M3 v1.9 OLD", to: v19)
        try writeFixture("%PDF-1.4 M3 v1.10 NEWEST SEMANTIC VERSION", to: v110)

        // 1. 语义版本排序校验：v1.10 必须排在 v1.9 之前！
        #expect(LocalFileTaskVerifier.compareVersionDescending("M3_说明书_v1.10_ZH.pdf", "M3_说明书_v1.9_ZH.pdf") == true)
        #expect(LocalFileTaskVerifier.extractSemanticVersion("M3_说明书_v1.10_ZH.pdf") == [1, 10])
        #expect(LocalFileTaskVerifier.extractSemanticVersion("M3_说明书_v1.9_ZH.pdf") == [1, 9])

        let spec = try #require(FileTaskSpec.parse(from: "从产品文档库把 M3 最新中文版说明书复制到桌面"))
        #expect(spec.modelTag == "M3")
        #expect(spec.sourceDirectoryHint == "产品文档库")
        #expect(spec.destination == .desktop)

        let verifier = LocalFileTaskVerifier(desktopDirectoryURL: desktop)
        let baseline = verifier.captureBaseline(spec: spec)
        #expect(baseline.sourceDirectoryURL?.lastPathComponent == "产品文档库")
        #expect(baseline.matchingSourceCandidates.first?.fileName == "M3_说明书_v1.10_ZH.pdf")

        // 2. 复制正确的 v1.10 到桌面，但同时在源目录意外留下一个 *_副本.pdf -> 必须拒绝（partial_extra_copy），且不删文件！
        let desktopTarget = desktop.appendingPathComponent("M3_说明书_v1.10_ZH.pdf")
        let extraInSource = customSource.appendingPathComponent("M3_说明书_v1.10_ZH_副本.pdf")
        try FileManager.default.copyItem(at: v110, to: desktopTarget)
        try FileManager.default.copyItem(at: v110, to: extraInSource)

        let extraOutcome = await verifier.verifyPostAction(
            spec: spec, baseline: baseline, taskID: "t_extra", revision: 1, settleTimeout: .milliseconds(50)
        )
        if case .unverified(_, let audit, _, _) = extraOutcome {
            #expect(audit.finalStatus == "partial_extra_copy")
            #expect(audit.newCopyCount == 1)
            #expect(audit.unexpectedExtraCount == 1)
            #expect(audit.missingConditions.contains("unexpected_extra_copy_in_source_dir"))
        } else {
            Issue.record("Expected partial_extra_copy when source dir has extra duplicate, got \(extraOutcome)")
        }
        // 核验器绝不能擅自删除额外文件。
        #expect(FileManager.default.fileExists(atPath: extraInSource.path))

        // 3. 清除额外副本后，首检即通过且记录文件首次可读与稳定时刻。
        try FileManager.default.removeItem(at: extraInSource)
        let cleanOutcome = await verifier.verifyPostAction(
            spec: spec, baseline: baseline, taskID: "t_clean_m3", revision: 1, settleTimeout: .milliseconds(200)
        )
        if case .verified(let audit, let readableAt, let stableAt) = cleanOutcome {
            #expect(audit.finalStatus == "verified")
            #expect(audit.newCopyCount == 1)
            #expect(audit.unexpectedExtraCount == 0)
            #expect(audit.contentMatched == true)
            #expect(audit.sourcePreserved == true)
            #expect(readableAt != nil)
            #expect(stableAt != nil)
        } else {
            Issue.record("Expected verified for clean M3 v1.10 copy, got \(cleanOutcome)")
        }
    }

    /// R4.1 / R4.2 / R4.3：步骤执行后只读复查一旦确认目标文件就绪且无额外副本，立即早停规划并准确返回 completed，
    /// 绝不多跑后续轮次耗尽步数或造出重复副本。
    @Test func sessionCoordinatorStopsImmediatelyOncePostStepReadOnlyCheckPasses() async throws {
        let ws = try makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: ws.root) }
        let srcFile = ws.source.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")
        try writeFixture("%PDF-1.4 X7 ZH v1.2 EARLY STOP", to: srcFile)
        let destFile = ws.desktop.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")

        // 模拟规划器每轮都只发一个步骤、永远不主动发 done（复现第三轮 round=1 复制完不发 done 导致继续空跑的根因）。
        let copyStep = LoopTestFixtures.step(.press(try KeyCombo(key: "v", modifiers: [.command])), origin: .planner)
        final class RoundBox: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func bump() -> Int { lock.withLock { count += 1; return count } }
            var value: Int { lock.withLock { count } }
        }
        let plannerRounds = RoundBox()
        let router = FakeTurnRouter(
            routeHandler: { _, _ in
                _ = plannerRounds.bump()
                return .planner(stream: makePlannedStream([.action(copyStep)]))
            },
            continueHandler: { _, _ in
                _ = plannerRounds.bump()
                return makePlannedStream([.action(copyStep)])
            }
        )
        let executor = FakeStepExecutor(customHandler: { step in
            // 模拟第一步执行时将文件落盘到目标桌面。
            if !FileManager.default.fileExists(atPath: destFile.path) {
                try? FileManager.default.copyItem(at: srcFile, to: destFile)
            }
            return ActionExecutionResult(step: step, outcome: .success, duration: .milliseconds(10), effectApplied: true)
        })

        let verifier = LocalFileTaskVerifier(desktopDirectoryURL: ws.desktop)
        let coordinator = SessionCoordinator(
            dependencies: .init(
                router: router,
                gate: FakeStepGate(),
                executor: executor,
                observer: FakeObserver(),
                voice: FakeVoiceIO(),
                overlay: LoopFakeOverlay(),
                journal: ActionJournal(),
                eventBus: EventBus(),
                fileTaskVerifier: verifier,
                forceFinderUIRoute: true
            ),
            configuration: .init(maxStepsPerTurn: 8, turnTimeLimit: .seconds(10), silentMode: true)
        )
        await coordinator.start(monitorVoice: false)
        let transcript = Transcript(
            id: UUID(),
            text: "把测试资料夹里 X7 最新中文版说明书复制到桌面",
            isFinal: true,
            locale: "zh-CN",
            confidence: 1,
            startedAt: Date(),
            updatedAt: Date(),
            providerID: FastPathEngine.typedProviderID,
            origin: .typed
        )
        await coordinator.runTurn(transcript: transcript)

        // 仅需 1 轮即通过只读复查自动早停，绝不继续跑第 2 轮！
        #expect(plannerRounds.value == 1)
        let outcome = await coordinator.lastTurnOutcome
        #expect(outcome == .completed)
        let stopReason = await coordinator.lastTurnStopReason
        #expect(stopReason == "done")
        let audit = try #require(await coordinator.lastFileTaskVerificationAudit)
        #expect(audit.finalStatus == "verified")
        #expect(audit.newCopyCount == 1)
        #expect(audit.unexpectedExtraCount == 0)
        #expect(audit.firstCheckFailed == false)
        let attempts = await coordinator.lastFileVerificationAttempts
        #expect(attempts.count >= 1)
        let readableTs = await coordinator.lastFileFirstReadableTimestamp
        let stableTs = await coordinator.lastFileStableTimestamp
        #expect(readableTs != nil)
        #expect(stableTs != nil)
        await coordinator.stop()
    }

    /// R5.1 + R5.2 统一文件动作执行器全反例：
    /// 外部非桌面已授权来源 vs 桌面同名干扰文件、多来源歧义询问、同目录禁止原地复制、
    /// 同名冲突（禁止覆盖/保留两份/拒绝/取消）、唯一写入防重、旧版本/接管拦截，以及 SessionCoordinator 统一时钟直通复制。
    @Test func r5DirectCopyExecutorHandlesAuthorizedExternalSourceDecoysConflictsAndWriteDedupe() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-r5-direct-\(UUID().uuidString)", isDirectory: true)
        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        let decoyDir = desktop.appendingPathComponent("测试资料夹", isDirectory: true)
        let externalAuthorizedSource = root.appendingPathComponent("ExternalAuthorizedSource", isDirectory: true)
        let isolatedTarget = root.appendingPathComponent("AuthorizedTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalAuthorizedSource, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: isolatedTarget, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let decoyContent = "%PDF-1.4 DECOY WRONG FILE ON DESKTOP"
        let realContent = "%PDF-1.4 REAL AUTHORIZED X7 ZH v1.2 CONTENT (OUTSIDE DESKTOP)"
        try writeFixture(decoyContent, to: decoyDir.appendingPathComponent("X7_说明书_v1.2_ZH.pdf"))
        try writeFixture(realContent, to: externalAuthorizedSource.appendingPathComponent("X7_说明书_v1.2_ZH.pdf"))

        // 1. 来源在桌面外，桌面子目录放同名干扰文件 -> 验收人授权外部目录后必须复制外部真实内容！
        let verifier = LocalFileTaskVerifier(
            desktopDirectoryURL: desktop,
            authorizedSourceDirectoryURL: externalAuthorizedSource,
            authorizedDestinationDirectoryURL: isolatedTarget
        )
        let spec = try #require(FileTaskSpec.parse(from: "把测试资料夹里 X7 最新中文版说明书复制到桌面"))
        let baseline = verifier.captureBaseline(spec: spec)
        let ledger = FileWriteLedger()

        // 人工接管与旧版本均拦截。
        let takeoverBlocked = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: baseline, verifier: verifier, ledger: ledger,
            taskID: "t_r5", revision: 1, expectedRevision: 1, pausedByTakeover: true, requestText: "复制 X7"
        )
        if case let .blocked(_, code, _) = takeoverBlocked { #expect(code == "blocked_takeover") } else {
            Issue.record("Expected blocked_takeover, got \(takeoverBlocked)")
        }
        let staleBlocked = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: baseline, verifier: verifier, ledger: ledger,
            taskID: "t_r5", revision: 1, expectedRevision: 2, pausedByTakeover: false, requestText: "复制 X7"
        )
        if case let .blocked(_, code, _) = staleBlocked { #expect(code == "blocked_stale_revision") } else {
            Issue.record("Expected blocked_stale_revision, got \(staleBlocked)")
        }

        // 同目录禁止原地复制。
        let sameDirVerifier = LocalFileTaskVerifier(
            authorizedSourceDirectoryURL: externalAuthorizedSource,
            authorizedDestinationDirectoryURL: externalAuthorizedSource
        )
        let sameBase = sameDirVerifier.captureBaseline(spec: spec)
        let sameBlocked = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: sameBase, verifier: sameDirVerifier, ledger: ledger,
            taskID: "t_same", revision: 1, expectedRevision: 1, requestText: "复制 X7"
        )
        if case let .blocked(_, code, _) = sameBlocked { #expect(code == "blocked_same_directory") } else {
            Issue.record("Expected blocked_same_directory, got \(sameBlocked)")
        }

        // 正式受控复制：产出唯一目标文件且内容严格等于外部已授权源文件，绝不是桌面干扰文件！
        let okExec = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: baseline, verifier: verifier, ledger: ledger,
            taskID: "t_r5_ok", revision: 1, expectedRevision: 1, requestText: "把 X7 最新中文版说明书复制到桌面"
        )
        let copiedTarget = isolatedTarget.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")
        if case let .copiedAndVerified(verifyOutcome, writeID) = okExec {
            #expect(!writeID.isEmpty)
            #expect(verifyOutcome.audit.finalStatus == "verified")
            #expect(verifyOutcome.audit.newCopyCount == 1)
            #expect(verifyOutcome.audit.unexpectedExtraCount == 0)
            #expect(verifyOutcome.audit.contentMatched == true)
            #expect(verifyOutcome.audit.sourcePreserved == true)
            #expect(String(data: try Data(contentsOf: copiedTarget), encoding: .utf8) == realContent)
        } else {
            Issue.record("Expected copiedAndVerified, got \(okExec)")
        }

        // 2. 唯一写入编号防重：重入同一写入键（模拟重连/重试）不再二次写入。
        try FileManager.default.removeItem(at: copiedTarget)
        let replay = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: baseline, verifier: verifier, ledger: ledger,
            taskID: "t_r5_ok", revision: 1, expectedRevision: 1, requestText: "把 X7 最新中文版说明书复制到桌面"
        )
        if case .alreadyDispatchedOrUncertain = replay {
            #expect(!FileManager.default.fileExists(atPath: copiedTarget.path))
        } else {
            Issue.record("Expected alreadyDispatchedOrUncertain on write replay, got \(replay)")
        }

        // 3. 同名冲突 4 分支（禁止覆盖 / 拒绝 / 取消 / 明确保留两份）。
        let origConflictBytes = Data("%PDF-1.4 ORIGINAL CONFLICT MUST STAY INTACT".utf8)
        try origConflictBytes.write(to: copiedTarget, options: .atomic)
        let conflictBase = verifier.captureBaseline(spec: spec)
        #expect(conflictBase.preExistingConflicts == ["X7_说明书_v1.2_ZH.pdf"])

        for (res, expectedCode) in [(FileConflictResolution.forbidOverwrite, "blocked_conflict"),
                                    (.refuse, "blocked_conflict_refused"),
                                    (.cancel, "cancelled_conflict")] {
            let out = await FileCopyOperationExecutor.executeCopy(
                spec: spec, baseline: conflictBase, verifier: verifier, ledger: FileWriteLedger(),
                taskID: "t_conf_\(expectedCode)", revision: 1, expectedRevision: 1, conflictResolution: res, requestText: "复制 X7"
            )
            if case let .blocked(_, code, _) = out { #expect(code == expectedCode) } else {
                Issue.record("Expected \(expectedCode), got \(out)")
            }
            #expect((try Data(contentsOf: copiedTarget)) == origConflictBytes)
        }

        let keepBoth = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: conflictBase, verifier: verifier, ledger: FileWriteLedger(),
            taskID: "t_keep_both", revision: 1, expectedRevision: 1,
            conflictResolution: .keepBoth(newFileName: "X7_说明书_v1.2_ZH_副本.pdf"),
            requestText: "保留两份"
        )
        if case let .copiedAndVerified(outcome, _) = keepBoth {
            #expect(outcome.audit.finalStatus == "verified")
            #expect((try Data(contentsOf: copiedTarget)) == origConflictBytes)
            #expect(String(data: try Data(contentsOf: isolatedTarget.appendingPathComponent("X7_说明书_v1.2_ZH_副本.pdf")), encoding: .utf8) == realContent)
        } else {
            Issue.record("Expected copiedAndVerified on keepBoth, got \(keepBoth)")
        }

        // 4. 多个同名候选目录且无唯一授权 -> needsSelection（禁止盲猜）。
        let multiDesktop = root.appendingPathComponent("MultiDesktop", isDirectory: true)
        let dirA = multiDesktop.appendingPathComponent("资料A", isDirectory: true)
        let dirB = multiDesktop.appendingPathComponent("资料B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try writeFixture(realContent, to: dirA.appendingPathComponent("X7_说明书_v1.2_ZH.pdf"))
        try writeFixture(decoyContent, to: dirB.appendingPathComponent("X7_说明书_v1.2_ZH.pdf"))
        let ambVerifier = LocalFileTaskVerifier(desktopDirectoryURL: multiDesktop)
        let ambBase = ambVerifier.captureBaseline(spec: spec)
        #expect(ambBase.ambiguousSourceCandidateCount == 2)
        let ambOut = await FileCopyOperationExecutor.executeCopy(
            spec: spec, baseline: ambBase, verifier: ambVerifier, ledger: FileWriteLedger(),
            taskID: "t_amb", revision: 1, expectedRevision: 1, requestText: "复制 X7"
        )
        if case .needsSelection = ambOut {} else {
            Issue.record("Expected needsSelection for ambiguous sources, got \(ambOut)")
        }

        // 5. SessionCoordinator 默认系统直通路线（forceFinderUIRoute=false）+ 统一时钟原点。
        let cleanTarget = root.appendingPathComponent("DirectCleanTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanTarget, withIntermediateDirectories: true)
        let sharedOrigin = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(25))
        let directVerifier = LocalFileTaskVerifier(
            authorizedSourceDirectoryURL: externalAuthorizedSource,
            authorizedDestinationDirectoryURL: cleanTarget
        )
        let coordinator = SessionCoordinator(
            dependencies: .init(
                router: FakeTurnRouter(routeHandler: { _, _ in .local(steps: []) }),
                gate: FakeStepGate(),
                executor: FakeStepExecutor(),
                observer: FakeObserver(),
                voice: FakeVoiceIO(),
                overlay: LoopFakeOverlay(),
                journal: ActionJournal(),
                eventBus: EventBus(),
                fileTaskVerifier: directVerifier,
                forceFinderUIRoute: false,
                sessionClockOrigin: sharedOrigin,
                runID: "run_r5_direct"
            ),
            configuration: .init(maxStepsPerTurn: 6, turnTimeLimit: .seconds(10), silentMode: true)
        )
        await coordinator.start(monitorVoice: false)
        let transcript = Transcript(
            id: UUID(), text: "把 X7 最新中文版说明书复制到桌面", isFinal: true, locale: "zh-CN",
            confidence: 1, startedAt: Date(), updatedAt: Date(), providerID: FastPathEngine.typedProviderID, origin: .typed
        )
        await coordinator.runTurn(transcript: transcript)

        #expect(await coordinator.lastTurnOutcome == .completed)
        #expect(await coordinator.lastFileExecutionRoute == "file_manager_direct")
        let attempts = await coordinator.lastFileVerificationAttempts
        #expect(attempts.count == 1)
        #expect(attempts[0].runID == "run_r5_direct")
        #expect(attempts[0].executionRoute == "file_manager_direct")
        #expect(attempts[0].startedRelativeMs >= 20)
        #expect(attempts[0].finishedRelativeMs >= attempts[0].startedRelativeMs)
        #expect(String(data: try Data(contentsOf: cleanTarget.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")), encoding: .utf8) == realContent)
        await coordinator.stop()
    }
}
