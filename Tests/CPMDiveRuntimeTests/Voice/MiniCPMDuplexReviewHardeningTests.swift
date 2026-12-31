import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class ReviewSocket: MiniCPMRealtimeSocket, @unchecked Sendable {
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

private actor ReviewToolsRecorder: MiniCPMToolExecuting {
    private(set) var executedCalls: [MiniCPMToolCall] = []
    private var holdCallID: String?
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseGate: CheckedContinuation<Void, Never>?
    private var entered = false

    func hold(callID: String) { holdCallID = callID }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func releaseHeld() {
        releaseGate?.resume()
        releaseGate = nil
    }

    func execute(_ call: MiniCPMToolCall) async -> String {
        executedCalls.append(call)
        if call.id == holdCallID {
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
            await withCheckedContinuation { releaseGate = $0 }
        }
        if call.name == MiniCPMDesktopTools.readSelectedText {
            return MiniCPMDesktopTools.encodeJSON(["status": "done", "text": "SELECTED_SECRET_FIXTURE"])
        }
        if call.name == MiniCPMDesktopTools.getTaskStatus {
            return MiniCPMDesktopTools.encodeJSON(["status": "in_progress", "task_id": "copy_1"])
        }
        return MiniCPMDesktopTools.encodeJSON(["status": "done", "tool": call.name])
    }
}

@Suite(.serialized) struct MiniCPMDuplexReviewHardeningTests {
    /// 复审 1：earlyPrepareEnabled 默认关闭（全新安装、UserDefaults 空值及默认声明均不含 prepare_desktop）。
    @Test func earlyPrepareDefaultsOffAcrossFreshInstallAndDefaultsLoad() throws {
        let defaults = MiniCPMRealtimeSettings()
        #expect(defaults.duplexFlags.earlyPrepareEnabled == false)
        #expect(defaults.duplexFlags.proactiveFeedbackEnabled == true)
        #expect(defaults.duplexFlags.taskControlEnabled == true)

        let suite = "Versailles.review.defaults.\(UUID().uuidString)"
        let ud = try #require(UserDefaults(suiteName: suite))
        defer { ud.removePersistentDomain(forName: suite) }
        let loaded = MiniCPMRealtimeSettings.load(from: ud)
        #expect(loaded.duplexFlags.earlyPrepareEnabled == false)

        let declared = MiniCPMDesktopTools.declarations(for: loaded.duplexFlags).map(\.name)
        #expect(!declared.contains(MiniCPMDesktopTools.prepareDesktop))
        #expect(declared.contains(MiniCPMDesktopTools.getTaskStatus))
        #expect(declared.contains(MiniCPMDesktopTools.controlTask))
    }

    /// 复审额外必查：带 errorMessage 但参数合法的读取、输入、菜单与桌面调用，必须零执行、零内容回传、仅返脱敏错误。
    @Test func erroredToolCallsNeverExecuteOrLeakSelectionAcrossAllToolTypes() async throws {
        let socket = ReviewSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_err_guard"}"#)
        let tools = ReviewToolsRecorder()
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

        let calls = [
            #"{"type":"response.tool_call.done","tool_call_id":"tc_err_read","error":"malformed","call":{"name":"read_selected_text","arguments":"{\"scope\":\"selection\"}"}}"#,
            #"{"type":"response.tool_call.done","tool_call_id":"tc_err_insert","error":"malformed","call":{"name":"insert_text_at_cursor","arguments":"{\"text\":\"你好\"}"}}"#,
            #"{"type":"response.tool_call.done","tool_call_id":"tc_err_menu","error":"malformed","call":{"name":"press_front_app_menu","arguments":"{\"title\":\"保存\"}"}}"#,
            #"{"type":"response.tool_call.done","tool_call_id":"tc_err_desktop","error":"malformed","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达\"}"}}"#,
        ]
        for frame in calls { socket.enqueue(frame) }
        try await waitUntil {
            socket.toolResultJSON(for: "tc_err_read")?["reason"] as? String == "tool_call_parse_error"
                && socket.toolResultJSON(for: "tc_err_insert")?["reason"] as? String == "tool_call_parse_error"
                && socket.toolResultJSON(for: "tc_err_menu")?["reason"] as? String == "tool_call_parse_error"
                && socket.toolResultJSON(for: "tc_err_desktop")?["reason"] as? String == "tool_call_parse_error"
        }
        #expect(await tools.executedCalls.isEmpty)
        #expect(!socket.sent().joined().contains("SELECTED_SECRET_FIXTURE"))

        await session.stop()
    }

    /// 复审四条核心回归：否定纯问答零读取零操作 / 别开A改开B放行B / 犹豫不操作 / 复制中查进度不读前台选区。
    @Test func unifiedAuthorizationEnforcesFourReviewRegressionsAndDropsStaleReads() async throws {
        let socket = ReviewSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_auth_4"}"#)
        let tools = ReviewToolsRecorder()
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

        // 回归 1：“先别打开访达，只解释 PDF 和网页的区别” -> 拦截 read_selected_text 与 perform_desktop_request，零读取零回传。
        _ = await session.recordUserInputEvent(source: .trustedVoice, text: "先别打开访达，只解释 PDF 和网页的区别")
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_r1_read","call":{"name":"read_selected_text","arguments":"{\"scope\":\"selection\"}"}}"#)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_r1_desk","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达\"}"}}"#)
        try await waitUntil {
            socket.toolResultJSON(for: "tc_r1_read")?["status"] as? String == "no_action_needed"
                && socket.toolResultJSON(for: "tc_r1_desk")?["status"] as? String == "no_action_needed"
        }
        #expect(await tools.executedCalls.isEmpty)
        #expect(!socket.sent().joined().contains("SELECTED_SECRET_FIXTURE"))

        // 回归 2：“别打开访达，改开计算器” -> 放行计算器，不能一律拒绝！
        _ = await session.recordUserInputEvent(source: .trustedVoice, text: "别打开访达，改开计算器")
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_r2_calc","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开计算器\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_r2_calc")?["status"] as? String == "done" }
        #expect(await tools.executedCalls.map(\.id) == ["tc_r2_calc"])

        // 回归 3：“可能要整理资料，还没想好” -> 不调用准备工具、不操作桌面。
        _ = await session.recordUserInputEvent(source: .trustedVoice, text: "可能要整理资料，还没想好")
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_r3_desk","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达整理资料\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_r3_desk")?["status"] as? String == "no_action_needed" }
        #expect(await tools.executedCalls.count == 1)

        // 回归 4：正在复制时问“现在到哪了” -> 拦截 read_selected_text 不读前台选区，允许 get_task_status 优先通过且原任务继续。
        await tools.hold(callID: "tc_copy_active")
        _ = await session.recordUserInputEvent(source: .trustedVoice, text: "复制 X8 说明书到桌面")
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_copy_active","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"复制 X8 说明书到桌面\"}"}}"#)
        await tools.waitUntilEntered()

        _ = await session.recordUserInputEvent(source: .trustedVoice, text: "现在到哪了")
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_r4_read","call":{"name":"read_selected_text","arguments":"{\"scope\":\"selection\"}"}}"#)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_r4_status","call":{"name":"get_task_status","arguments":"{}"}}"#)
        try await waitUntil {
            socket.toolResultJSON(for: "tc_r4_read")?["reason"] as? String == "use_get_task_status_for_progress"
                && socket.toolResultJSON(for: "tc_r4_status")?["status"] as? String == "in_progress"
        }
        #expect(!socket.sent().joined().contains("SELECTED_SECRET_FIXTURE"))

        await tools.releaseHeld()
        try await waitUntil { socket.toolResultJSON(for: "tc_copy_active")?["status"] as? String == "done" }

        // 改口后旧只读工具的迟到结果也不得回传！
        await tools.hold(callID: "tc_stale_read")
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_stale_read","call":{"name":"read_selected_text","arguments":"{\"scope\":\"selection\"}"}}"#)
        try await Task.sleep(for: .milliseconds(30))
        await session.recordUserTakeover()
        await tools.releaseHeld()
        try await Task.sleep(for: .milliseconds(30))
        #expect(socket.toolResultJSON(for: "tc_stale_read") == nil)
        #expect(!socket.sent().joined().contains("SELECTED_SECRET_FIXTURE"))

        await session.stop()
    }

    /// 复审问题 4：官方 `tool_events` / `standalone_events` 解码、脱敏键名结构观测、消费未知态与播报打断单列。
    @Test func officialUnitStartedToolAndStandaloneEventsDecodeAndInspectSafely() throws {
        let unitFrame = """
        {"type":"response.unit.started","unit_index":5,"input_id":"unit_000005","tool_events":[{"tool_call_id":"tc_42","status":"consumed"}],"standalone_events":[{"event_id":"t1:r1:s1","status":"consumed"}]}
        """
        let acks = MiniCPMRealtimeProtocol.decodeUnitConsumedAcks(unitFrame)
        #expect(acks == [
            .toolResultAck(id: "tc_42", consumed: true, unitIndex: 5),
            .standaloneEventAck(id: "t1:r1:s1", consumed: true, unitIndex: 5),
        ])
        let obs = try #require(MiniCPMRealtimeProtocol.inspectUnitEventStructure(unitFrame))
        #expect(obs.toolEventsState == .nonEmpty(count: 1, elementKeys: ["status", "tool_call_id"]))
        #expect(obs.standaloneEventsState == .nonEmpty(count: 1, elementKeys: ["event_id", "status"]))
        #expect(obs.decodedToolAcks == 1)
        #expect(obs.decodedStandaloneAcks == 1)

        // 空数组与字段缺失精确区分。
        let emptyFrame = #"{"type":"response.unit.started","unit_index":6,"tool_events":[]}"#
        let emptyObs = try #require(MiniCPMRealtimeProtocol.inspectUnitEventStructure(emptyFrame))
        #expect(emptyObs.toolEventsState == .empty)
        #expect(emptyObs.standaloneEventsState == .missing)

        // 消费未知时允许独立播报与打断单列，回执绝不替代用户确认。
        var coordinator = ProactiveFeedbackCoordinator()
        let ev = ProactiveFeedbackEvent(taskID: "t1", revision: 1, seq: 1, kind: .fileConflict, factSummary: "dup", boundTarget: "a.pdf", boundAction: "keep_both")
        #expect(coordinator.submit(ev, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .sendNow(ev))
        coordinator.markNextEventSpoken()
        coordinator.markLatestSpokenInterrupted()
        let state = try #require(coordinator.deliveryState(for: ev.eventID))
        #expect(state.sent == true)
        #expect(state.consumptionStatus == .unknown)
        #expect(state.serverConsumed == false)
        #expect(state.spoken == true)
        #expect(state.spokenInterrupted == true)
        #expect(state.userConfirmed == false)
    }

    /// 复审防测试入口误用：普通启动（无 VERSAILLES_AGENT_TEST=1）绝不启用录音回放测试模式。
    @Test func ordinaryLaunchNeverEnablesMinicpmDuplexAudioTestMode() {
        let parsed = AgentTestOptions.parse(
            arguments: ["CPMDive", "--agent-test-audio", "/tmp/a.wav", "--agent-test-audio-mode", "minicpm_duplex", "--agent-test-report", "/tmp/r"],
            environment: [:]
        )
        #expect(parsed == .disabled)
    }

    /// 复审 02 + 00：注入空错误/未知格式错误的读取与桌面调用一律零读取零执行；
    /// 跨会话同号、调用下发、重复与未知类型回执绝不误记为当前会话已消费。
    @Test func emptyAndUnknownErrorsBlockExecutionAndCrossSessionOrUnknownAcksNeverCountAsConsumed() async throws {
        let socket = ReviewSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_err_presence"}"#)
        let tools = ReviewToolsRecorder()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("test-key"),
            dependencies: .init(
                audioInput: FakeAudioInput(staysOpen: true),
                audioOutput: FakeAudioOutput(),
                tools: tools
            ),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        // 1. 注入空字符串错误、空对象错误、数字错误到 read_selected_text 与 perform_desktop_request。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_err_empty_str","call":{"name":"read_selected_text","arguments":"{}"},"error":""}"#)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_err_empty_obj","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开计算器\"}"},"error":{}}"#)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_err_num","call":{"name":"read_selected_text","arguments":"{}"},"error":422}"#)

        try await waitUntil {
            socket.toolResultJSON(for: "tc_err_empty_str")?["status"] as? String == "error"
                && socket.toolResultJSON(for: "tc_err_empty_obj")?["status"] as? String == "error"
                && socket.toolResultJSON(for: "tc_err_num")?["status"] as? String == "error"
        }
        #expect(await tools.executedCalls.isEmpty)
        #expect(!socket.sent().joined().contains("SELECTED_SECRET_FIXTURE"))

        // 2. 跨会话遗留同号、调用下发与未知类型均不得计入当前会话消费集合。
        socket.enqueue(#"{"type":"response.unit.started","unit_index":10,"tool_events":[{"tool_call_id":"tc_from_other_session","type":"tool_result"},{"tool_call_id":"tc_err_empty_str","type":"tool_call"},{"tool_call_id":"tc_err_empty_str","type":"unknown_type"}],"standalone_events":[{"event_id":"evt_from_other_session","type":"standalone_event"},{"event_id":"evt_unknown","type":"heartbeat"}]}"#)
        try await Task.sleep(for: .milliseconds(40))
        #expect(await session.acknowledgedToolResultIDs.isEmpty)
        #expect(await session.acknowledgedStandaloneEventIDs.isEmpty)
        #expect(await session.unmatchedAcknowledgementCount == 2)

        // 3. 真正匹配当前会话已发送结果且重复两次到达时只幂等计为 1 个消费 ID。
        socket.enqueue(#"{"type":"response.unit.started","unit_index":11,"tool_events":[{"tool_call_id":"tc_err_empty_str","type":"tool_result"}]}"#)
        socket.enqueue(#"{"type":"response.unit.started","unit_index":12,"tool_events":[{"tool_call_id":"tc_err_empty_str","type":"tool_result"}]}"#)
        try await waitUntil { await session.acknowledgedToolResultIDs == ["tc_err_empty_str"] }
        #expect(await session.acknowledgedToolResultIDs.count == 1)

        await session.stop()
    }

    @Test func takeoverBadgeAndReplyGuideModelToResumeViaControlTask() async throws {
        actor BadgeOverlay: Overlay {
            private(set) var details: [String] = []
            func show(state: AgentState, detail: String?) async {
                if let detail { details.append(detail) }
            }
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let socket = ReviewSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_takeover_ui"}"#)
        let tools = ReviewToolsRecorder()
        let overlay = BadgeOverlay()
        let session = MiniCPMRealtimeSession(
            settings: MiniCPMRealtimeSettings(enabled: true, mode: .audio, generateAudio: false, duplexFlags: .defaultProduction),
            apiKey: Secret("fixture-key"),
            dependencies: .init(
                audioInput: FakeAudioInput(staysOpen: true),
                audioOutput: FakeAudioOutput(),
                screen: nil,
                tools: tools,
                overlay: overlay
            ),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        await session.recordUserTakeover()
        let detailsAfterTakeover = await overlay.details
        #expect(detailsAfterTakeover.last?.contains("已接管暂停") == true)

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_while_paused","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达\"}"}}"#)
        try await waitUntil {
            socket.toolResultJSON(for: "tc_while_paused")?["user_interrupted"] as? String == "true"
        }
        let reply = socket.toolResultJSON(for: "tc_while_paused")
        #expect(reply?["paused_by_takeover"] as? String == "true")
        #expect((reply?["message"] as? String)?.contains("control_task(action=\"resume\")") == true)

        await session.resumeDesktopControl()
        try await waitUntil {
            await overlay.details.last?.contains("实时聆听中") == true
        }
        await session.stop()
    }

    @Test func barePauseWithoutActiveCPMDiveTaskGuidesModelToClickInAppStopInsteadOfLockingTakeover() async throws {
        let socket = ReviewSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_inapp_pause"}"#)
        let tools = ReviewToolsRecorder()
        let session = MiniCPMRealtimeSession(
            settings: MiniCPMRealtimeSettings(enabled: true, mode: .audio, generateAudio: false, duplexFlags: .allEnabled),
            apiKey: Secret("fixture-key"),
            dependencies: .init(
                audioInput: FakeAudioInput(staysOpen: true),
                audioOutput: FakeAudioOutput(),
                screen: nil,
                tools: tools,
                overlay: nil
            ),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_bare_pause","call":{"name":"control_task","arguments":"{\"action\":\"pause\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_bare_pause") != nil }
        let reply = try #require(socket.toolResultJSON(for: "tc_bare_pause"))
        #expect(reply["status"] as? String == "no_active_cpmdive_task")
        #expect((reply["hint"] as? String)?.contains("perform_desktop_request") == true)
        #expect(await session.isDesktopPausedByTakeover == false)

        await session.stop()
    }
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
    Issue.record("timed out waiting for review hardening condition")
}
