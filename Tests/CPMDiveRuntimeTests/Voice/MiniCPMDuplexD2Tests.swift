import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class D2Socket: MiniCPMRealtimeSocket, @unchecked Sendable {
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

private actor D2SlowTools: MiniCPMToolExecuting {
    private(set) var calls: [MiniCPMToolCall] = []
    private var desktopStarted = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var desktopGate: CheckedContinuation<Void, Never>?

    func waitForDesktopStart() async {
        if desktopStarted { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func releaseDesktop() {
        desktopGate?.resume()
        desktopGate = nil
    }

    func execute(_ call: MiniCPMToolCall) async -> String {
        calls.append(call)
        if call.name == MiniCPMDesktopTools.getTaskStatus {
            return MiniCPMDesktopTools.encodeJSON([
                "status": "in_progress",
                "task_id": "task_x7",
                "stage": "checking_manuals",
            ])
        }
        if call.name == MiniCPMDesktopTools.controlTask {
            return MiniCPMDesktopTools.encodeJSON([
                "status": "done",
                "dispatched_side_effects": "opened_finder",
            ])
        }
        if call.name == MiniCPMDesktopTools.performDesktopRequest && call.id == "tc_x7_work" {
            desktopStarted = true
            startedWaiter?.resume()
            startedWaiter = nil
            await withCheckedContinuation { desktopGate = $0 }
            return MiniCPMDesktopTools.encodeJSON(["status": "done", "result": "x7_done"])
        }
        return MiniCPMDesktopTools.encodeJSON(["status": "done", "tool": call.name])
    }
}

@Suite(.serialized) struct MiniCPMDuplexD2Tests {
    @Test func priorityStatusAndSixInterruptionsWorkWhileDesktopTaskRuns() async throws {
        let socket = D2Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_d2"}"#)
        let tools = D2SlowTools()
        let audioOutput = FakeAudioOutput()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: audioOutput, tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        // 启动一个慢桌面任务（X7 查找），在它运行期间测试全部 6 种插话：
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_x7_work","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"在测试资料夹找 X7 中文说明书\"}"}}"#)
        await tools.waitForDesktopStart()

        // 1) “你找到哪了？” -> get_task_status 优先通过，不被忙碌挡回，不重跑原任务。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_status_1","call":{"name":"get_task_status","arguments":"{\"task_id\":\"task_x7\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_status_1") != nil }
        let statusRes = try #require(socket.toolResultJSON(for: "tc_status_1"))
        #expect(statusRes["status"] as? String == "in_progress")
        #expect(statusRes["stage"] as? String == "checking_manuals")

        // 2) “别说了，继续做” -> 仅停止播报并抑制普通进度语音，保留任务运行，确认卡仍可见。
        let muteDir = await session.recordUserInputEvent(source: .trustedVoice, text: "别说了，继续做")
        #expect(muteDir == .muteSpeechOnly)
        #expect(await session.isRoutineProgressSpeechSuppressed == true)
        #expect(await session.isDesktopPausedByTakeover == false)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_mute_1","call":{"name":"control_task","arguments":"{\"action\":\"mute_speech\",\"task_id\":\"task_x7\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_mute_1") != nil }
        let muteRes = try #require(socket.toolResultJSON(for: "tc_mute_1"))
        #expect(muteRes["task_preserved"] as? Bool == true)
        #expect(muteRes["confirmation_cards_visible"] as? Bool == true)

        // 3) “不对，换成 X8” -> 先冻结冲突动作、递增目标版本，旧 X7 迟到结果必须被丢弃！
        let revBeforeAmend = await session.currentGoalRevision
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_amend_x8","call":{"name":"control_task","arguments":"{\"action\":\"amend\",\"task_id\":\"task_x7\",\"detail\":\"换成 X8\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_amend_x8") != nil }
        let amendRes = try #require(socket.toolResultJSON(for: "tc_amend_x8"))
        #expect(amendRes["previous_confirmations_invalidated"] as? Bool == true)
        #expect(await session.currentGoalRevision == revBeforeAmend + 1)

        // 放行旧的 X7 任务，其迟到回报绝不能作为 tool_result 发出。
        await tools.releaseDesktop()
        try await Task.sleep(for: .milliseconds(40))
        #expect(socket.toolResultJSON(for: "tc_x7_work") == nil)

        // 4) “再加上版本号” -> append_constraint 追加约束并递增版本重新核对。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_append_ver","call":{"name":"control_task","arguments":"{\"action\":\"append_constraint\",\"task_id\":\"task_x7\",\"detail\":\"文件名加入版本号\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_append_ver") != nil }
        let appendRes = try #require(socket.toolResultJSON(for: "tc_append_ver"))
        #expect(appendRes["recheck_completion_required"] as? Bool == true)
        #expect(await session.currentTaskConstraints.contains("文件名加入版本号"))

        // 5) 暂停/人工接管 -> 暂停派发保留检查点；恢复后标记须重读屏幕。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_pause_1","call":{"name":"control_task","arguments":"{\"action\":\"pause\",\"task_id\":\"task_x7\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_pause_1") != nil }
        #expect(await session.isDesktopPausedByTakeover == true)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_resume_1","call":{"name":"control_task","arguments":"{\"action\":\"resume\",\"task_id\":\"task_x7\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_resume_1") != nil }
        #expect(await session.isDesktopPausedByTakeover == false)
        #expect(await session.needsScreenReverificationAfterResume == true)

        // 6) “取消这个任务” -> 撤销待发动作终结任务，后续持旧 task_id 续跑被拒绝。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_cancel_1","call":{"name":"control_task","arguments":"{\"action\":\"cancel\",\"task_id\":\"task_x7\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_cancel_1") != nil }
        let cancelRes = try #require(socket.toolResultJSON(for: "tc_cancel_1"))
        #expect(cancelRes["status"] as? String == "cancelled")

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_revive_late","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"继续复制\",\"task_id\":\"task_x7\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_revive_late") != nil }
        #expect(socket.toolResultJSON(for: "tc_revive_late")?["reason"] as? String == "task_already_cancelled")

        await session.stop()
    }

    @Test func suspectedBargeInDefersWritesAllowsReadOnlyAndUnhealthyControlBlocksActions() async throws {
        let socket = D2Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_d2_guard"}"#)
        let audioInput = FakeAudioInput(staysOpen: true)
        let tools = D2SlowTools()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: audioInput, audioOutput: FakeAudioOutput(), tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !audioInput.recordedConfigurations().isEmpty }

        // 触发持续人声 -> 进入疑似插话态（暂缓新写入，允许只读查询继续）。
        for _ in 0..<4 {
            audioInput.deliver(pcmChunk(samples: 1_600, amplitude: 0.35))
        }
        try await waitUntil { await session.isSuspectedBargeInDeferringWrites }

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_write_defer","call":{"name":"insert_text_at_cursor","arguments":"{\"text\":\"不要现在写\"}"}}"#)
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_ro_allow","call":{"name":"read_selected_text","arguments":"{\"scope\":\"selection\"}"}}"#)
        try await waitUntil {
            socket.toolResultJSON(for: "tc_write_defer") != nil && socket.toolResultJSON(for: "tc_ro_allow") != nil
        }
        #expect(socket.toolResultJSON(for: "tc_write_defer")?["status"] as? String == "deferred")
        #expect(socket.toolResultJSON(for: "tc_ro_allow")?["status"] as? String == "done")

        // 静音回落后清除暂缓；接着模拟控制通道异常 -> 必须禁止新桌面写入，同时保留本地停止。
        audioInput.deliver(pcmChunk(samples: 1_600, amplitude: 0.001))
        try await waitUntil { !(await session.isSuspectedBargeInDeferringWrites) }
        await session.setControlChannelHealthy(false)

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_blocked_ctrl","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达\"}"}}"#)
        try await waitUntil { socket.toolResultJSON(for: "tc_blocked_ctrl") != nil }
        #expect(socket.toolResultJSON(for: "tc_blocked_ctrl")?["reason"] as? String == "control_channel_unhealthy")

        await session.stop()
    }

    @Test func taskRegistryAppendConstraintAndCancelPreservesDispatchedEffects() async throws {
        let registry = MiniCPMTaskRegistry()
        guard case let .startNew(taskID, token) = await registry.begin(kind: .desktop, resumeTaskID: nil) else {
            Issue.record("expected startNew")
            return
        }
        _ = await registry.updateProgress(
            taskID: taskID,
            executionToken: token,
            verifiedConditions: ["finder_opened", "folder_located"],
            remainingConditions: ["copy_x8"]
        )
        _ = await registry.registerSideEffect(taskID: taskID, executionToken: token, stepKey: "copy_step", actionKind: "copy")
        _ = await registry.transitionSideEffect(taskID: taskID, executionToken: token, stepKey: "copy_step", to: .dispatched)
        _ = await registry.registerSideEffect(taskID: taskID, executionToken: token, stepKey: "rename_step", actionKind: "rename")

        let revised = try #require(await registry.appendConstraint(taskID: taskID, constraint: "include_version_in_filename"))
        #expect(revised.revision == 2)
        #expect(revised.preservedDispatchedSteps.map(\.stepKey) == ["copy_step"])
        #expect(revised.supersededPendingKeys == ["rename_step"])

        let cancelled = try #require(await registry.cancelTask(taskID: taskID, reason: "user_cancelled"))
        #expect(cancelled.isTerminal == true)
        #expect(cancelled.sideEffects["copy_step"]?.state == .dispatched)
    }
}

private func pcmChunk(samples: Int, amplitude: Float) -> AudioChunk {
    var data = Data(capacity: samples * 2)
    let intSample = Int16(max(-32767, min(32767, Int(amplitude * 32767))))
    var little = intSample.littleEndian
    for _ in 0..<samples {
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    return AudioChunk(
        format: AudioFormat(sampleRate: 16_000, channelCount: 1, encoding: .pcmInt16),
        data: data,
        hostTimeNanos: 0
    )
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
    Issue.record("timed out waiting for D2 condition")
}
