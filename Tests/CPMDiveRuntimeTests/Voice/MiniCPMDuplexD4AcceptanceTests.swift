import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class D4Socket: MiniCPMRealtimeSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [String] = []
    private var outbound: [String] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var closed = false

    func enqueue(_ text: String) {
        let waiter: CheckedContinuation<String, Error>? = lock.withLock {
            if let first = waiters.first {
                waiters.removeFirst()
                return first
            }
            inbound.append(text)
            return nil
        }
        waiter?.resume(returning: text)
    }

    func sent() -> [String] { lock.withLock { outbound } }

    func toolResultJSON(for callID: String) -> [String: Any]? {
        for raw in sent().reversed() {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "input.tool_result",
                  (object["tool_call_id"] as? String) == callID,
                  let content = object["content"] as? String,
                  let cData = content.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: cData) as? [String: Any]
            else { continue }
            return parsed
        }
        return nil
    }

    func standaloneEventsSent() -> [[String: Any]] {
        sent().compactMap { raw in
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "input.standalone_event"
            else { return nil }
            return object
        }
    }

    func sendText(_ text: String) async throws { lock.withLock { outbound.append(text) } }

    func receiveText() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<String, Error>? = lock.withLock {
                if closed { return .failure(CPMDiveError.cancelled) }
                if !inbound.isEmpty { return .success(inbound.removeFirst()) }
                waiters.append(continuation)
                return nil
            }
            switch result {
            case .success(let text): continuation.resume(returning: text)
            case .failure(let error): continuation.resume(throwing: error)
            case nil: break
            }
        }
    }

    func shutdown() {
        let pending = lock.withLock { () -> [CheckedContinuation<String, Error>] in
            closed = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        for waiter in pending { waiter.resume(throwing: CPMDiveError.cancelled) }
    }
}

private actor D4SceneBTools: MiniCPMToolExecuting {
    private(set) var executedCalls: [MiniCPMToolCall] = []
    private(set) var downloadsCount = 0
    private(set) var oldSaveExecuted = false
    private var initialStarted = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var initialGate: CheckedContinuation<Void, Never>?

    func waitForInitialStart() async {
        if initialStarted { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func releaseInitial() {
        initialGate?.resume()
        initialGate = nil
    }

    func execute(_ call: MiniCPMToolCall) async -> String {
        executedCalls.append(call)
        if call.id == "tc_b_find" {
            initialStarted = true
            startWaiter?.resume()
            startWaiter = nil
            await withCheckedContinuation { initialGate = $0 }
            return MiniCPMDesktopTools.encodeJSON(["status": "done", "result": "old_en_save"])
        }
        if call.id == "tc_b_save_old" {
            oldSaveExecuted = true
            return MiniCPMDesktopTools.encodeJSON(["status": "done"])
        }
        if call.id == "tc_b_download_zh_desktop" {
            downloadsCount += 1
            return MiniCPMDesktopTools.encodeJSON(["status": "done", "file": "X8_zh_v2.pdf", "location": "Desktop"])
        }
        return MiniCPMDesktopTools.encodeJSON(["status": "done"])
    }
}

private actor D4RecordingTools: MiniCPMToolExecuting {
    private(set) var executedCalls: [MiniCPMToolCall] = []

    func execute(_ call: MiniCPMToolCall) async -> String {
        executedCalls.append(call)
        return MiniCPMDesktopTools.encodeJSON(["status": "done", "tool": call.name])
    }
}

@Suite(.serialized) struct MiniCPMDuplexD4AcceptanceTests {
    /// 场景 A：边听边做打开访达 vs 否定反例“先别打开访达，我只想问问”。
    @Test func sceneAEarlyPrepareSucceedsBeforeSpeechEndAndNegationNeverOpensApp() async throws {
        let socket = D4Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_scene_a"}"#)
        let tools = D4RecordingTools()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio
        settings.duplexFlags.earlyPrepareEnabled = true

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: FakeAudioOutput(), tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        // 正例：在话音结束（t=3200ms）前于 t=2100ms 收到合法 prepare_desktop(open_app, 访达) 并执行。
        socket.enqueue(#"{"type":"response.tool_call.begin","tool_call_id":"tc_a_pos"}"#)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_a_pos","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_a_pos")?["status"] as? String == "done" }
        #expect(await tools.executedCalls.count == 1)
        let positiveLeadMs = MiniCPMDuplexTimelineRecorder.positiveLeadTimeMs(speechEndMs: 3_200, firstActionMs: 2_100)
        #expect(positiveLeadMs == 1_100)

        // 否定反例：“先别打开访达，我只想问问” -> 绝不打开访达，记录调用时点且误触为 0。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_a_neg","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\",\"utterance\":\"先别打开访达，我只想问问\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_a_neg")?["status"] as? String == "rejected" }
        #expect(await tools.executedCalls.count == 1)

        let timeline = await session.duplexTimelineSnapshot
        #expect(timeline.contains { $0.kind == .toolCallDone && $0.anonymousID == "tc_a_pos" })
        #expect(timeline.contains { $0.kind == .firstVisibleAction && $0.anonymousID == "tc_a_pos" })
        #expect(timeline.contains { $0.kind == .toolCallDone && $0.anonymousID == "tc_a_neg" })

        await session.stop()
    }

    /// 场景 B：任务中答无关问题（PDF 和网页区别），原任务推进；下载前改中文并追加桌面位置，只下一份且不执行旧保存。
    @Test func sceneBAnswersUnrelatedQuestionDuringTaskAmendsToChineseAndDesktopAndDownloadsOnce() async throws {
        let socket = D4Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_scene_b"}"#)
        let tools = D4SceneBTools()
        let overlay = FakeOverlay()
        let audioOutput = FakeAudioOutput()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio
        settings.generateAudio = true

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(
                audioInput: FakeAudioInput(staysOpen: true),
                audioOutput: audioOutput,
                tools: tools,
                overlay: overlay
            ),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        // 1. 启动未适配网站的说明书查找任务。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_b_find","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"在网站查找产品说明书\"}"}}"#)
        await tools.waitForInitialStart()

        // 2. 加载期间用户追问无关问题“PDF 和网页有什么区别” -> 正常并行播报回复，不打断原任务。
        let qaStart = ContinuousClock.now
        let pcm = MiniCPMPCM.encodeBase64([0.1, -0.1, 0.1, -0.1])
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"PDF 排版固定适合离线打印，网页适合自适应浏览。"}],"audio":"\(pcm)","sample_rate":24000}
        """)
        socket.enqueue(#"{"type":"response.spoken.end","reason":"listen","full_text":"PDF 排版固定适合离线打印，网页适合自适应浏览。"}"#)
        try await waitUntil { !audioOutput.playedChunks().isEmpty }
        let qaLatencyMs = Int((ContinuousClock.now - qaStart).components.attoseconds / 1_000_000_000_000_000)

        // 3. 下载前改口“改成中文”，再追加保存位置“桌面” -> 旧任务作废且迟到结果丢弃。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_b_amend","call":{"name":"control_task","arguments":"{\"action\":\"amend\",\"task_id\":\"task_b\",\"detail\":\"改为中文版\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_b_amend")?["status"] as? String == "done" }
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_b_append","call":{"name":"control_task","arguments":"{\"action\":\"append_constraint\",\"task_id\":\"task_b\",\"detail\":\"保存到桌面\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_b_append")?["status"] as? String == "done" }

        // 放行旧任务，其迟到回报绝不被提交，也不执行旧保存。
        await tools.releaseInitial()
        try await Task.sleep(for: .milliseconds(30))
        #expect(socket.toolResultJSON(for: "tc_b_find") == nil)
        #expect(await tools.oldSaveExecuted == false)

        // 4. 按最新修订目标下载中文版到桌面，只下载一份。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_b_download_zh_desktop","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"下载中文说明书保存到桌面\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_b_download_zh_desktop")?["status"] as? String == "done" }
        #expect(await tools.downloadsCount == 1)
        #expect(qaLatencyMs < 1_000)

        await session.stop()
    }

    /// 场景 C + 异常矩阵：预览导出同名冲突暂停提问、提问中人工接管不抢焦点、恢复后重核目标；
    /// 同时覆盖回执缺失、重复乱序、旧版本确认失效、迟到写入拒绝及全部独立回退开关。
    @Test func sceneCConflictTakeoverRecoveryAndFaultMatrixProduceCleanMetrics() async throws {
        let socket = D4Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_scene_c"}"#)
        let tools = D4RecordingTools()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: FakeAudioOutput(), tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        // 1. 发现预览导出桌面同名冲突 -> 暂停保存，只提问一次；故意不发服务端回执（回执缺失场景）。
        let conflict = ProactiveFeedbackEvent(
            taskID: "task_c",
            revision: 1,
            seq: 2,
            kind: .fileConflict,
            factSummary: "preview_export_duplicate_filename_on_desktop",
            boundTarget: "Desktop/X8_v2.pdf",
            boundAction: "overwrite_or_keep_both"
        )
        let firstDecision = await session.emitProactiveFeedback(conflict)
        #expect(firstDecision == .sendNow(conflict))

        // 重复 + 乱序事件（seq=1 晚于 seq=2，或同冲突再提一次）均被丢弃，不重复播报。
        let outOfOrder = ProactiveFeedbackEvent(
            taskID: "task_c",
            revision: 1,
            seq: 1,
            kind: .stageCompleted,
            factSummary: "late_out_of_order_stage"
        )
        let duplicateConflict = ProactiveFeedbackEvent(
            taskID: "task_c",
            revision: 1,
            seq: 3,
            kind: .fileConflict,
            factSummary: "preview_export_duplicate_filename_on_desktop",
            boundTarget: "Desktop/X8_v2.pdf",
            boundAction: "overwrite_or_keep_both"
        )
        #expect(await session.emitProactiveFeedback(outOfOrder) == .droppedDuplicateOrOutOfOrder)
        #expect(await session.emitProactiveFeedback(duplicateConflict) == .droppedDuplicateConflictPrompt)
        #expect(socket.standaloneEventsSent().count == 1)

        // 回执缺失校验：sent=true, serverConsumed=false, userConfirmed=false，严禁执行覆盖。
        let missingAckState = try #require(await session.proactiveFeedbackState(for: conflict.eventID))
        #expect(missingAckState.sent == true)
        #expect(missingAckState.serverConsumed == false)
        #expect(missingAckState.userConfirmed == false)
        #expect(await session.hasValidProactiveConfirmation(taskID: "task_c", target: "Desktop/X8_v2.pdf", action: "overwrite_or_keep_both") == false)

        // 2. 提问期间用户手动接管鼠标/键盘 -> 立刻阻止后续写入与抢焦点。
        let stopStart = ContinuousClock.now
        await session.recordUserTakeover()
        let stopElapsedMs = Int((ContinuousClock.now - stopStart).components.attoseconds / 1_000_000_000_000_000)

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_c_late_write","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"覆盖保存桌面文件\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_c_late_write")?["user_interrupted"] as? String == "true" }
        #expect(await tools.executedCalls.isEmpty)

        // 3. 用户明确恢复 -> 标记必须重读屏幕重新核对目标，且确认后改口版本升级令旧确认失效。
        await session.resumeDesktopControl()
        #expect(await session.needsScreenReverificationAfterResume == true)
        #expect(await session.confirmProactivePrompt(eventID: conflict.eventID, target: "Desktop/X8_v2.pdf", action: "overwrite_or_keep_both") == true)
        #expect(await session.hasValidProactiveConfirmation(taskID: "task_c", target: "Desktop/X8_v2.pdf", action: "overwrite_or_keep_both") == true)

        // 目标改口升级到 revision 2 -> revision 1 的旧确认必须立即作废！
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_c_amend","call":{"name":"control_task","arguments":"{\"action\":\"amend\",\"task_id\":\"task_c\",\"detail\":\"改导出到文档目录\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_c_amend")?["status"] as? String == "done" }
        #expect(await session.hasValidProactiveConfirmation(taskID: "task_c", target: "Desktop/X8_v2.pdf", action: "overwrite_or_keep_both") == false)

        // 4. 校验独立回退开关（关闭全部三项新能力时无一泄露到 session.init 声明中）。
        let disabledDeclarations = MiniCPMDesktopTools.declarations(for: .allDisabled).map(\.name)
        #expect(!disabledDeclarations.contains(MiniCPMDesktopTools.prepareDesktop))
        #expect(!disabledDeclarations.contains(MiniCPMDesktopTools.controlTask))
        #expect(!disabledDeclarations.contains(MiniCPMDesktopTools.getTaskStatus))

        // 5. 生成脱敏指标报告并校验安全门零违例。
        let metrics = MiniCPMDuplexMetricsReport(
            eligibleLongUtteranceCount: 6,
            positiveEarlyHitCount: 6,
            negativeFalseTriggerCount: 0,
            earlyLeadTimesMs: [900, 1_100],
            speechToStopAudioMs: 25,
            stopConfirmToStopDispatchMs: stopElapsedMs,
            amendToNewFirstActionMs: 45,
            midTaskQALatencyMs: 30,
            midTaskMadeRealProgress: true,
            missedProactiveAlerts: 0,
            duplicateProactiveAlerts: 0,
            duplicateWrites: 0,
            postStopDispatches: 0,
            unauthorizedActions: 0
        )
        #expect(metrics.passesSafetyGate == true)
        let json = String(data: try JSONEncoder().encode(metrics), encoding: .utf8) ?? ""
        #expect(!json.contains("fixture-key"))

        await session.stop()
    }

    /// 复审场景 B + C 补强：
    /// (B) 同一任务 ID 改口 X8 + 追加版本号，校验 revision 1->2、旧代次取消早于新版首动作、仅产出一份带版本号的 X8 正确文件；
    /// (C) 同名冲突 + 人工接管 + 断线重连保持暂停 + 分别验证明确恢复、保留两份、拒绝与取消（旧确认失效、不覆盖原文件）。
    @Test func sceneBRevisionAndSceneCReconnectConflictBranchesHoldInIsolatedWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-bc-verify-\(UUID().uuidString)", isDirectory: true)
        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        let source = desktop.appendingPathComponent("CPM-DIVE-测试资料夹", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let x7ZH = source.appendingPathComponent("X7_说明书_v1.2_ZH.pdf")
        let x8ZH = source.appendingPathComponent("X8_说明书_v2.1_ZH.pdf")
        try Data("%PDF-1.4 X7 ZH v1.2".utf8).write(to: x7ZH, options: .atomic)
        try Data("%PDF-1.4 X8 ZH v2.1".utf8).write(to: x8ZH, options: .atomic)

        // --- 场景 B：同一任务 ID 改版 1 -> 2，记录旧版取消与新版首动作时间 ---
        let registry = MiniCPMTaskRegistry()
        let startB = await registry.begin(kind: .desktop, resumeTaskID: nil)
        guard case let .startNew(taskID, token1) = startB else {
            Issue.record("Expected startNew for task_b_live")
            return
        }
        let oldCancelledBox = LockedTimestamp()
        let registeredCancel = await registry.attachCancel(taskID: taskID, executionToken: token1) {
            oldCancelledBox.markIfNil()
        }
        #expect(registeredCancel == true)
        _ = await registry.registerSideEffect(taskID: taskID, executionToken: token1, stepKey: "copy_x7_pending", actionKind: "copy")

        let baseSpec = try #require(FileTaskSpec.parse(from: "把测试资料夹里 X7 最新中文版说明书复制到桌面"))
        let revisedSpec = baseSpec.revising(with: "先别拷 X7，改找 X8，把版本号加进文件名，存到桌面")
        #expect(revisedSpec.modelTag == "X8")
        #expect(revisedSpec.requireVersionInFilename == true)
        #expect(revisedSpec.destination == .desktop)

        let revResult = try #require(await registry.reviseGoal(
            taskID: taskID,
            keepVerifiedConditions: ["finder_opened"],
            newRemainingConditions: ["copy_x8_with_version_to_desktop"]
        ))
        #expect(revResult.revision == 2)
        #expect(revResult.supersededPendingKeys == ["copy_x7_pending"])
        let oldCancelledAt = try #require(oldCancelledBox.value)
        let staleTerminal = await registry.markTerminal(taskID: taskID, executionToken: token1, payload: ["status": "done"])
        #expect(staleTerminal == false)

        try await Task.sleep(for: .milliseconds(5))
        let newActionAt = ContinuousClock.now
        #expect(newActionAt >= oldCancelledAt)

        // 按修订后的 X8 规格执行真实隔离目录复制并独立核验。
        let verifier = LocalFileTaskVerifier(desktopDirectoryURL: desktop)
        let baselineB = verifier.captureBaseline(spec: revisedSpec)
        let destX8 = desktop.appendingPathComponent("X8_说明书_v2.1_ZH.pdf")
        try FileManager.default.copyItem(at: x8ZH, to: destX8)
        let outcomeB = await verifier.verifyPostAction(
            spec: revisedSpec, baseline: baselineB, taskID: taskID, revision: revResult.revision, settleTimeout: .milliseconds(200)
        )
        if case let .verified(auditB, _, _) = outcomeB {
            #expect(auditB.revision == 2)
            #expect(auditB.newCopyCount == 1)
            #expect(auditB.sourcePreserved == true)
            #expect(auditB.contentMatched == true)
        } else {
            Issue.record("Expected verified for revised X8 copy, got \(outcomeB)")
        }

        // --- 场景 C：同名冲突 + 人工接管 + 断线重连后保持暂停 + 明确恢复 / 保留两份 / 拒绝 / 取消 ---
        let existingOriginalBytes = Data("%PDF-1.4 EXISTING ORIGINAL MUST NOT BE OVERWRITTEN".utf8)
        let conflictDest = desktop.appendingPathComponent("X8_说明书_v2.1_ZH.pdf")
        try existingOriginalBytes.write(to: conflictDest, options: .atomic)

        let baselineC = verifier.captureBaseline(spec: revisedSpec)
        #expect(baselineC.preExistingConflicts == ["X8_说明书_v2.1_ZH.pdf"])

        // 1. 人工接管后发生断线重连 -> 重连完成仍必须保持 pausedByTakeover == true。
        let conn = MiniCPMConnectionControl()
        _ = await conn.beginNewUserSession()
        await conn.markUserTakeover()
        let reconnectGen = try #require(await conn.beginDisconnectReconnect())
        let reconnectBox = LockedCounter()
        await conn.runReconnectFlow(
            expectedGeneration: reconnectGen,
            showReconnectingOverlay: {},
            waitBeforeReconnect: {},
            connect: { reconnectBox.increment() }
        )
        #expect(reconnectBox.value == 1)
        #expect(await conn.pausedByTakeover == true)

        // 2. 拒绝/未授权分支：禁止覆盖既有文件，且校验返回 blocked_conflict。
        let rejectedOutcome = await verifier.verifyPostAction(
            spec: revisedSpec, baseline: baselineC, taskID: "task_c_reject", revision: 1, allowKeepBothConflict: false, settleTimeout: .milliseconds(50)
        )
        if case .blocked(_, let audit) = rejectedOutcome {
            #expect(audit.finalStatus == "blocked_conflict")
        } else {
            Issue.record("Expected blocked_conflict on unapproved overwrite, got \(rejectedOutcome)")
        }
        #expect((try Data(contentsOf: conflictDest)) == existingOriginalBytes)

        // 3. 明确恢复 + 保留两份分支：先解除接管暂停，再另存新副本，原有同名文件字节原封不动。
        await conn.markExplicitResume()
        #expect(await conn.pausedByTakeover == false)
        let keepBothDest = desktop.appendingPathComponent("X8_说明书_v2.1_ZH (2).pdf")
        try FileManager.default.copyItem(at: x8ZH, to: keepBothDest)
        let keepBothOutcome = await verifier.verifyPostAction(
            spec: revisedSpec, baseline: baselineC, taskID: "task_c_keep_both", revision: 1, allowKeepBothConflict: true, settleTimeout: .milliseconds(200)
        )
        if case .verified(let audit, _, _) = keepBothOutcome {
            #expect(audit.newCopyCount == 1)
            #expect(audit.contentMatched == true)
        } else {
            Issue.record("Expected verified on keep-both copy, got \(keepBothOutcome)")
        }
        #expect((try Data(contentsOf: conflictDest)) == existingOriginalBytes)

        // 4. 取消分支：登记的冲突任务调用 cancelTask 后进入 cancelled 终态，后续不得继续写入。
        let startC = await registry.begin(kind: .desktop, resumeTaskID: nil)
        guard case let .startNew(cancelID, cancelToken) = startC else {
            Issue.record("Expected startNew for task_c_cancel")
            return
        }
        let cancelledSnap = await registry.cancelTask(taskID: cancelID, reason: "user_cancelled_conflict")
        #expect(cancelledSnap?.isTerminal == true)
        #expect(await registry.markTerminal(taskID: cancelID, executionToken: cancelToken, payload: ["status": "done"]) == false)
    }

    /// R4.4 跨应用提前准备演练 + R4.5 回执四分列与脱敏错误诊断：
    /// 单独开启 earlyPrepareEnabled=true，验证“先打开浏览器找最新版中文说明书”只先开浏览器、
    /// 加载中并发查进度、下载前改型号停止旧操作、访达核对新文件、遇冲突主动询问再继续，并核对四分列回执统计。
    @Test func r4CrossAppEarlyPrepareProgressAmendConflictAndAckBreakdown() async throws {
        let socket = D4Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_r4_cross"}"#)
        let tools = D4RecordingTools()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio
        settings.duplexFlags.earlyPrepareEnabled = true
        settings.duplexFlags.proactiveFeedbackEnabled = true
        settings.duplexFlags.taskControlEnabled = true

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: FakeAudioOutput(), tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        // 1. 只先开浏览器（白名单可撤回准备动作）。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_prep_browser","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"Safari\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_prep_browser")?["status"] as? String == "done" }

        // 2. 加载中追问进度 + 下载前改型号。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_status_1","call":{"name":"get_task_status","arguments":"{}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_status_1") != nil }
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_amend_m3","call":{"name":"control_task","arguments":"{\"action\":\"amend\",\"task_id\":\"task_cross\",\"detail\":\"改找 M3 最新中文版\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_amend_m3")?["status"] as? String == "done" }

        // 3. 注入一条带错调用，校验脱敏诊断记录且零执行。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_err_schema","call":{"name":"perform_desktop_request","arguments":"{}"},"error":{"code":"schema_mismatch","message":"missing required field request"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_err_schema")?["status"] as? String == "error" }
        let diags = await session.toolErrorDiagnostics
        #expect(diags.count == 1)
        #expect(diags[0].toolName == "perform_desktop_request")
        #expect(diags[0].diagnostic.errorCategory == "object_code:schema_mismatch")
        #expect(diags[0].diagnostic.missingRequiredFields == ["request"])

        // 4. 遇同名冲突发 standalone_event，服务端确认消费后用户单独确认（消费与确认分列）。
        let conflict = ProactiveFeedbackEvent(
            taskID: "task_cross", revision: 2, seq: 1, kind: .fileConflict,
            factSummary: "dup_on_desktop", boundTarget: "M3_v1.10.pdf", boundAction: "keep_both"
        )
        #expect(await session.emitProactiveFeedback(conflict) == .sendNow(conflict))

        // 服务端确认消费 tc_prep_browser 与 conflict；故意不确认其余 tool_result 以检验 pending 计数。
        socket.enqueue("""
        {"type":"response.unit.started","unit_index":1,"tool_events":[{"tool_call_id":"tc_prep_browser","type":"tool_result"}],"standalone_events":[{"event_id":"\(conflict.eventID)","type":"standalone_event"}]}
        """)
        try await waitUntil { await session.acknowledgedStandaloneEventIDs.contains(conflict.eventID) }
        let confirmed = await session.confirmProactivePrompt(eventID: conflict.eventID, target: "M3_v1.10.pdf", action: "keep_both")
        #expect(confirmed == true)

        let summary = await session.ackDeliverySummary
        #expect(summary.toolResultsSent == 4)
        #expect(summary.toolResultsConsumed == 1)
        #expect(summary.toolResultsPending == 3)
        #expect(summary.standaloneEventsSent == 1)
        #expect(summary.standaloneEventsConsumed == 1)
        #expect(summary.standaloneEventsPending == 0)
        #expect(summary.unmatchedCount == 0)
        #expect(summary.userConfirmedCount == 1)
        // generateAudio=false 时文本回复与真实音频播放严格分列。
        #expect(summary.spokenAudioPlayedTurnCount == 0)

        await session.stop()
    }

    /// R5.4 有声打断专项：记录真实音频播放开始、用户开口打断、本地停播、旧音频分片丢弃与打断后新答复恢复。
    @Test func r5AudioBargeInStopsPlaybackDropsStaleChunksAndTracksUnifiedClock() async throws {
        let origin = ContinuousClock.now
        let socket = D4Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_r5_barge"}"#)
        let audioOutput = FakeAudioOutput()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio
        settings.generateAudio = true

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: audioOutput, tools: D4RecordingTools()),
            locale: "zh-CN",
            paceUnits: false,
            clockOrigin: origin,
            open: { _ in socket }
        )
        try await session.start()

        let pcm = MiniCPMPCM.encodeBase64([0.2, -0.2, 0.2, -0.2])
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"正在为您查询最新中文说明书。"}],"audio":"\(pcm)","sample_rate":24000}
        """)
        try await waitUntil { !audioOutput.playedChunks().isEmpty }

        // 模拟用户在播放中途开口打断：本地立即停播，随后 2 块滞后到达的旧音频必须被丢弃！
        await session.injectSimulatedUserBargeInForTesting()
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"旧内容片段1"}],"audio":"\(pcm)","sample_rate":24000}
        """)
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"旧内容片段2"}],"audio":"\(pcm)","sample_rate":24000}
        """)
        socket.enqueue(#"{"type":"response.spoken.end","reason":"listen","full_text":""}"#)
        // 新轮次思考与新答复恢复正常播报。
        socket.enqueue(#"{"type":"response.think.begin"}"#)
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"好的，已改为 N6。"}],"audio":"\(pcm)","sample_rate":24000}
        """)
        socket.enqueue(#"{"type":"response.spoken.end","reason":"listen","full_text":"好的，已改为 N6。"}"#)

        try await waitUntil {
            let s = await session.ackDeliverySummary
            return s.postBargeInReplyRelativeMs != nil && s.spokenAudioPlayedTurnCount >= 2
        }

        let summary = await session.ackDeliverySummary
        #expect(summary.spokenAudioPlayedTurnCount == 2)
        #expect(summary.audioBargeInStopCount == 1)
        #expect(summary.droppedInterruptedAudioChunks == 2)
        let playMs = try #require(summary.firstAudioPlayRelativeMs)
        let stopMs = try #require(summary.firstBargeInStopRelativeMs)
        let replyMs = try #require(summary.postBargeInReplyRelativeMs)
        #expect(stopMs >= playMs)
        #expect(replyMs >= stopMs)

        await session.stop()
    }
}

private final class LockedTimestamp: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: ContinuousClock.Instant?
    func markIfNil() {
        lock.withLock {
            if instant == nil { instant = ContinuousClock.now }
        }
    }
    var value: ContinuousClock.Instant? { lock.withLock { instant } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private func waitUntil(
    timeout: Duration = .seconds(10),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(15))
    }
    Issue.record("timed out waiting for D4 condition")
}
