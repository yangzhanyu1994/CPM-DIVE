import Foundation
import Network
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

/// 仅用于联调测试的真实本机环回 RFC 6455 WebSocket 服务端（绑定 127.0.0.1 随机端口，零第三方依赖）。
/// 让 `MiniCPMRealtimeClient` 与 `MiniCPMRealtimeSession` 走真实 `URLSession.shared.webSocketTask` 完整网络协议栈。
private final class LoopbackWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cpmdive.test.minicpm.loopback.ws")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var receivedTexts: [String] = []
    private var onText: (@Sendable (String, LoopbackWebSocketServer) -> Void)?
    private(set) var port: UInt16 = 0

    init(onText: (@Sendable (String, LoopbackWebSocketServer) -> Void)? = nil) async throws {
        self.onText = onText
        let tcp = NWProtocolTCP.Options()
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        self.port = 0

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.markOnce(), let p = listener.port?.rawValue {
                        continuation.resume(returning: p)
                    }
                case .failed(let error):
                    if resumed.markOnce() {
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if resumed.markOnce() {
                        continuation.resume(throwing: CPMDiveError.cancelled)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener.start(queue: self.queue)
        }
        self.port = readyPort
    }

    deinit {
        stop()
    }

    var endpointURL: String {
        "ws://127.0.0.1:\(port)/v1/realtime"
    }

    func setHandler(_ handler: @escaping @Sendable (String, LoopbackWebSocketServer) -> Void) {
        lock.withLock { onText = handler }
    }

    func receivedMessages() -> [String] {
        lock.withLock { receivedTexts }
    }

    func receivedJSONObjects() -> [[String: Any]] {
        receivedMessages().compactMap { text in
            guard let data = text.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
    }

    func toolResultJSON(for callID: String) -> [String: Any]? {
        for obj in receivedJSONObjects().reversed() {
            guard (obj["type"] as? String) == "input.tool_result",
                  (obj["tool_call_id"] as? String) == callID,
                  let content = obj["content"] as? String,
                  let cData = content.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: cData) as? [String: Any]
            else { continue }
            return parsed
        }
        return nil
    }

    func sendText(_ text: String) {
        let conn = lock.withLock { connection }
        guard let conn else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "ws-text", metadata: [metadata])
        conn.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
    }

    func stop() {
        let conn = lock.withLock { () -> NWConnection? in
            let current = connection
            connection = nil
            onText = nil
            return current
        }
        conn?.cancel()
        listener.cancel()
    }

    private func accept(_ conn: NWConnection) {
        lock.withLock { connection = conn }
        conn.start(queue: queue)
        receiveNext(on: conn)
    }

    private func receiveNext(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if wsMeta == nil || wsMeta?.opcode == .text, let text = String(data: data, encoding: .utf8) {
                    let handler = self.lock.withLock { () -> (@Sendable (String, LoopbackWebSocketServer) -> Void)? in
                        self.receivedTexts.append(text)
                        return self.onText
                    }
                    handler?(text, self)
                }
            }
            if error == nil {
                self.receiveNext(on: conn)
            }
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func markOnce() -> Bool {
        lock.withLock {
            if flag { return false }
            flag = true
            return true
        }
    }
}

private actor IntegrationDesktopState {
    private(set) var preparedApps: [String] = []
    private(set) var executedRequests: [String] = []
    private var slowEntered = false
    private var slowEnterWaiter: CheckedContinuation<Void, Never>?
    private var slowReleaseGate: CheckedContinuation<Void, Never>?

    func recordPrepared(app: String) { preparedApps.append(app) }
    func recordRequest(_ req: String) { executedRequests.append(req) }

    func enterSlowTask() async {
        slowEntered = true
        slowEnterWaiter?.resume()
        slowEnterWaiter = nil
        await withCheckedContinuation { slowReleaseGate = $0 }
    }

    func waitUntilSlowEntered() async {
        if slowEntered { return }
        await withCheckedContinuation { slowEnterWaiter = $0 }
    }

    func releaseSlowTask() {
        slowReleaseGate?.resume()
        slowReleaseGate = nil
    }
}

@Suite(.serialized) struct MiniCPMDuplexLoopbackIntegrationTests {
    /// 真实 WebSocket 联调 1：校验 `MiniCPMRealtimeProbe` 经真实 `URLSessionWebSocketTask` 握手、
    /// 发送 `session.init` 全双工声明并解码 `session.created` 非敏感能力项且零密钥泄露。
    @Test func probeAndSessionInitHandshakeOverRealWebSocket() async throws {
        let server = try await LoopbackWebSocketServer { text, srv in
            if text.contains("\"session.init\"") {
                srv.sendText(#"{"type":"session.queue_done"}"#)
                srv.sendText("""
                {"type":"session.created","session_id":"sess_ws_probe","config":{"fc_duplex":true,"generate_audio":true,"mode":"omni","max_slice_nums":2,"model":"MiniCPM-o-5.5","server_version":"5.5-loopback","supported_input_events":["input.tool_result","input.standalone_event"],"api_key":"never-leak-server-secret"}}
                """)
            }
        }
        defer { server.stop() }

        let config = MiniCPMRealtimeConfiguration(
            endpoint: server.endpointURL,
            mode: .omni,
            apiKey: Secret("loopback-secret-token"),
            systemPrompt: "Integration probe prompt.",
            tools: MiniCPMDesktopTools.declarations(for: .allEnabled),
            generateAudio: true,
            maxSliceNums: 2
        )

        // 不注入 mock open，完全走真实 URLSessionWebSocketTask！
        let diagnostic = await MiniCPMRealtimeProbe.test(configuration: config)
        #expect(diagnostic.ok == true)
        #expect(diagnostic.sessionID == "sess_ws_probe")
        #expect(diagnostic.capabilities?.fcDuplex == true)
        #expect(diagnostic.capabilities?.mode == "omni")
        #expect(diagnostic.capabilities?.maxSliceNums == 2)
        #expect(diagnostic.capabilities?.model == "MiniCPM-o-5.5")
        #expect(!diagnostic.message.contains("loopback-secret-token"))

        // 核验服务端真实收到的 session.init 结构。
        let initObj = try #require(server.receivedJSONObjects().first { ($0["type"] as? String) == "session.init" })
        let payload = try #require(initObj["payload"] as? [String: Any])
        #expect(payload["fc_duplex"] as? Bool == true)
        #expect(payload["generate_audio"] as? Bool == true)
        #expect(payload["max_slice_nums"] as? Int == 2)
        let system = try #require(payload["system"] as? [String: Any])
        let tools = try #require(system["tools"] as? [[String: Any]])
        let toolNames = tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(toolNames.contains(MiniCPMDesktopTools.prepareDesktop))
        #expect(toolNames.contains(MiniCPMDesktopTools.getTaskStatus))
        #expect(toolNames.contains(MiniCPMDesktopTools.controlTask))
        #expect(toolNames.contains(MiniCPMDesktopTools.performDesktopRequest))
    }

    /// 真实 WebSocket 联调 2：串联真实 `URLSessionWebSocketTask` + `MiniCPMRealtimeSession` +
    /// `MiniCPMDesktopToolExecutor` + `MiniCPMTaskRegistry` + `SafetyGate` + `ProactiveFeedbackCoordinator`，
    /// 端到端跑通 D0–D4 完整全双工交互与安全边界。
    @Test func fullDuplexOmniEndToEndIntegrationOverRealWebSocket() async throws {
        let server = try await LoopbackWebSocketServer { text, srv in
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String
            else { return }
            switch type {
            case "session.init":
                srv.sendText("""
                {"type":"session.created","session_id":"sess_ws_e2e","config":{"fc_duplex":true,"generate_audio":true,"mode":"omni","max_slice_nums":2,"model":"MiniCPM-o-5.5"}}
                """)
            case "input.append":
                let input = obj["input"] as? [String: Any]
                let inputID = input?["input_id"] as? String ?? "unit_000000"
                srv.sendText("""
                {"type":"response.unit.started","unit_index":0,"input_id":"\(inputID)","consumed_event_ids":["evt_boot_ack"]}
                """)
                srv.sendText(#"{"type":"response.unit.committed","unit_index":0}"#)
            case "input.tool_result":
                if let callID = obj["tool_call_id"] as? String {
                    srv.sendText("""
                    {"type":"response.unit.started","unit_index":1,"input_id":"unit_000001","tool_events":[{"tool_call_id":"\(callID)","status":"consumed"}],"standalone_events":[]}
                    """)
                }
            case "input.standalone_event":
                if let eventID = obj["event_id"] as? String {
                    srv.sendText("""
                    {"type":"response.unit.started","unit_index":2,"input_id":"unit_000002","tool_events":[],"standalone_events":[{"event_id":"\(eventID)","status":"consumed"}]}
                    """)
                    let pcm = MiniCPMPCM.encodeBase64([0.05, -0.05, 0.05, -0.05])
                    srv.sendText(#"{"type":"response.think.begin"}"#)
                    srv.sendText("""
                    {"type":"response.spoken.delta","steps":[{"kind":"text","text":"桌面已有同名文件，要保留两份吗？"}],"audio":"\(pcm)","sample_rate":24000}
                    """)
                    srv.sendText(#"{"type":"response.spoken.end","reason":"listen","full_text":"桌面已有同名文件，要保留两份吗？"}"#)
                }
            default:
                break
            }
        }
        defer { server.stop() }

        let registry = MiniCPMTaskRegistry()
        let state = IntegrationDesktopState()
        let executor = MiniCPMDesktopToolExecutor(
            atomic: .init(
                prepareDesktop: { req in
                    let resolvedBundleID: String? = switch req.target.lowercased() {
                    case "访达", "finder": "com.apple.finder"
                    case "预览", "preview": "com.apple.Preview"
                    case "终端", "terminal": "com.apple.Terminal"
                    default: nil
                    }
                    let step = ActionStep(
                        id: UUID(),
                        action: .openApplication(name: req.target),
                        rationale: "prepare_desktop",
                        origin: .planner
                    )
                    let eval = SafetyGate().evaluate(
                        step: step,
                        context: SafetyContext(target: TargetContext(), now: Date()),
                        taint: .clean,
                        bundleIdentifier: resolvedBundleID,
                        applicationDisplayName: req.target,
                        applicationNameFromUserRequest: true,
                        requestText: req.target
                    )
                    guard eval.verdict == .allow else {
                        return MiniCPMDesktopTools.encodeJSON(["status": "blocked"])
                    }
                    await state.recordPrepared(app: req.target)
                    return MiniCPMDesktopTools.encodeJSON(["status": "done", "app": req.target])
                },
                getTaskStatus: { tid in
                    let snap: MiniCPMTaskRegistry.TaskProgressSnapshot?
                    if let tid, !tid.isEmpty {
                        snap = await registry.progress(for: tid)
                    } else {
                        snap = await registry.latestProgress()
                    }
                    guard let snap else {
                        return MiniCPMDesktopTools.encodeJSON(["status": "idle"])
                    }
                    return MiniCPMDesktopTools.encodeJSON([
                        "status": snap.isTerminal ? "terminal" : (snap.isPaused ? "paused" : "in_progress"),
                        "task_id": snap.taskID,
                        "revision": snap.revision,
                        "verified_conditions": snap.verifiedConditions,
                    ])
                },
                controlTask: { req in
                    let targetID = req.taskID
                    let latest = await registry.latestProgress()?.taskID
                    let resolvedID = (targetID?.isEmpty == false ? targetID : latest)
                    switch req.action {
                    case .amend:
                        if let id = resolvedID,
                           let res = await registry.reviseGoal(taskID: id, newRemainingConditions: [req.detail ?? "amended"]) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "revision": res.revision])
                        }
                    case .appendConstraint:
                        if let id = resolvedID, let detail = req.detail,
                           let res = await registry.appendConstraint(taskID: id, constraint: detail) {
                            return MiniCPMDesktopTools.encodeJSON(["status": "done", "revision": res.revision])
                        }
                    case .cancel:
                        if let id = resolvedID {
                            _ = await registry.cancelTask(taskID: id)
                        }
                    default:
                        break
                    }
                    return MiniCPMDesktopTools.encodeJSON(["status": "done", "action": req.action.rawValue])
                }
            ),
            runRequestWithTaskID: { request, resumeTaskID in
                await state.recordRequest(request)
                let decision = await registry.begin(kind: .desktop, resumeTaskID: resumeTaskID)
                guard case let .startNew(taskID, token) = decision else {
                    return MiniCPMDesktopTools.encodeJSON(["status": "in_progress"])
                }
                _ = await registry.updateProgress(
                    taskID: taskID,
                    executionToken: token,
                    verifiedConditions: ["finder_opened", "folder_located"],
                    remainingConditions: ["find_x7_manual"]
                )
                if request.contains("X7") {
                    await state.enterSlowTask()
                    return MiniCPMDesktopTools.encodeJSON(["task_id": taskID, "status": "done", "result": "stale_x7"])
                }
                let payload = ["task_id": taskID, "status": "done", "result": "verified_x8_desktop"]
                _ = await registry.markTerminal(taskID: taskID, executionToken: token, payload: payload)
                return MiniCPMDesktopTools.encodeJSON(payload)
            }
        )

        let audioInput = FakeAudioInput(staysOpen: true)
        let audioOutput = FakeAudioOutput()
        let screen = FakeScreenSource(frames: [loopbackJPEGFrame()])
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .omni
        settings.endpoint = server.endpointURL
        settings.generateAudio = true
        settings.duplexFlags.earlyPrepareEnabled = true

        // 注意：未传 open 参数，完全使用生产级 URLSessionWebSocketTask！
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("loopback-e2e-secret"),
            dependencies: .init(
                audioInput: audioInput,
                audioOutput: audioOutput,
                screen: screen,
                tools: executor,
                frontAppID: { "com.apple.finder" }
            ),
            locale: "zh-CN",
            paceUnits: false
        )
        try await session.start()
        #expect(await session.sessionCapabilities?.fcDuplex == true)

        // 1. D0 音视输入：经真实 WebSocket 发 16,000 samples PCM + 1 帧 JPEG，校验服务端收到完整字节与 unitStarted 回执。
        try await waitUntil { !audioInput.recordedConfigurations().isEmpty }
        audioInput.deliver(loopbackPCMChunk(samples: 16_000, amplitude: 0))
        try await waitUntil {
            server.receivedJSONObjects().contains { ($0["type"] as? String) == "input.append" }
        }
        let appendObj = try #require(server.receivedJSONObjects().first { ($0["type"] as? String) == "input.append" })
        let appendInput = try #require(appendObj["input"] as? [String: Any])
        let audioB64 = try #require(appendInput["audio_base64"] as? String)
        let audioData = try #require(Data(base64Encoded: audioB64))
        #expect(audioData.count == 16_000 * 4)
        #expect((appendInput["video_frames"] as? [String])?.count == 1)
        try await waitUntil { await session.unmatchedAcknowledgementCount >= 1 }

        // 2. D1 边听边做 + 否定反例（真实 WebSocket 收发）。
        server.sendText(#"{"type":"response.tool_call.begin","tool_call_id":"tc_ws_prep"}"#)
        server.sendText(#"{"type":"response.tool_call.delta","tool_call_id":"tc_ws_prep","call":{"arguments":"{\"action\":\"open_app\""}}"#)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await state.preparedApps.isEmpty)

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_prep","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_prep")?["status"] as? String == "done" }
        #expect(await state.preparedApps == ["访达"])
        try await waitUntil { await session.acknowledgedToolResultIDs.contains("tc_ws_prep") }

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_neg","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\",\"utterance\":\"先别打开访达，我只想问问\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_neg")?["status"] as? String == "rejected" }
        #expect(await state.preparedApps == ["访达"])

        // 终端等高敏应用或未解析应用必须被 SafetyGate 拦回，绝不提前打开。
        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_terminal","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"终端\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_terminal")?["status"] as? String == "blocked" }
        #expect(await state.preparedApps == ["访达"])

        // 3. D2 慢任务运行中：并发 get_task_status + mute_speech + amend(X8) + append_constraint + 丢弃旧 X7 迟到回报。
        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_x7","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"找测试资料夹里的 X7 中文说明书\"}"}}"#)
        await state.waitUntilSlowEntered()

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_status","call":{"name":"get_task_status","arguments":"{}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_status")?["status"] as? String == "in_progress" }

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_mute","call":{"name":"control_task","arguments":"{\"action\":\"mute_speech\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_mute")?["task_preserved"] as? Bool == true }

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_amend","call":{"name":"control_task","arguments":"{\"action\":\"amend\",\"detail\":\"改找 X8 中文说明书\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_amend")?["status"] as? String == "done" }

        await state.releaseSlowTask()
        try await Task.sleep(for: .milliseconds(40))
        // 旧 X7 迟到结果不得发回服务端。
        #expect(server.toolResultJSON(for: "tc_ws_x7") == nil)

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_append","call":{"name":"control_task","arguments":"{\"action\":\"append_constraint\",\"detail\":\"文件名加版本号\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_append")?["recheck_completion_required"] as? Bool == true }

        // 4. D3 主动反馈冲突四态：经真实 WebSocket 发送 standalone_event -> 收到 ack + 播报 -> 仍未确认 -> 人工接管 -> 恢复后显式确认。
        let activeRev = await session.currentGoalRevision
        let conflict = ProactiveFeedbackEvent(
            taskID: "task_ws_c",
            revision: activeRev,
            seq: 1,
            kind: .fileConflict,
            factSummary: "duplicate_filename_on_desktop",
            boundTarget: "Desktop/X8_v2.pdf",
            boundAction: "keep_both"
        )
        let decision = await session.emitProactiveFeedback(conflict)
        #expect(decision == .sendNow(conflict))
        try await waitUntil {
            let st = await session.proactiveFeedbackState(for: conflict.eventID)
            return st?.sent == true && st?.serverConsumed == true && st?.spoken == true
        }
        #expect(await session.hasValidProactiveConfirmation(taskID: "task_ws_c", target: "Desktop/X8_v2.pdf", action: "keep_both") == false)

        // 人工接管拦截新写入，恢复后标记重读屏幕，确认绑定生效。
        await session.recordUserTakeover()
        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_ws_blocked_write","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"覆盖保存 X8\"}"}}"#)
        try await waitUntil { server.toolResultJSON(for: "tc_ws_blocked_write")?["user_interrupted"] as? String == "true" }

        await session.resumeDesktopControl()
        #expect(await session.needsScreenReverificationAfterResume == true)
        #expect(await session.confirmProactivePrompt(eventID: conflict.eventID, target: "Desktop/X8_v2.pdf", action: "keep_both") == true)
        #expect(await session.hasValidProactiveConfirmation(taskID: "task_ws_c", target: "Desktop/X8_v2.pdf", action: "keep_both") == true)

        await session.stop()
        try await waitUntil {
            server.receivedJSONObjects().contains { ($0["type"] as? String) == "session.close" }
        }
    }

    /// 真实 WebSocket 联调 3：一键关闭全部三项双工开关时，`session.init` 不暴露新工具且强行下发被安全拒回。
    @Test func featureFlagRollbackDisablesDuplexToolsOverRealWebSocket() async throws {
        let server = try await LoopbackWebSocketServer { text, srv in
            if text.contains("\"session.init\"") {
                srv.sendText(#"{"type":"session.created","session_id":"sess_ws_off"}"#)
            }
        }
        defer { server.stop() }

        let tools = MiniCPMDesktopToolExecutor(runRequest: { _ in #"{"status":"done"}"# })
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio
        settings.endpoint = server.endpointURL
        settings.generateAudio = false
        settings.duplexFlags = .allDisabled

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("loopback-off-secret"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: FakeAudioOutput(), tools: tools),
            locale: "zh-CN",
            paceUnits: false
        )
        try await session.start()

        let initObj = try #require(server.receivedJSONObjects().first { ($0["type"] as? String) == "session.init" })
        let payload = try #require(initObj["payload"] as? [String: Any])
        let system = try #require(payload["system"] as? [String: Any])
        let declared = (system["tools"] as? [[String: Any]])?.compactMap { ($0["function"] as? [String: Any])?["name"] as? String } ?? []
        #expect(!declared.contains(MiniCPMDesktopTools.prepareDesktop))
        #expect(!declared.contains(MiniCPMDesktopTools.controlTask))
        #expect(!declared.contains(MiniCPMDesktopTools.getTaskStatus))

        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_off_prep","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\"}"}}"#)
        server.sendText(#"{"type":"response.tool_call.done","tool_call_id":"tc_off_ctrl","call":{"name":"control_task","arguments":"{\"action\":\"pause\"}"}}"#)
        try await waitUntil {
            server.toolResultJSON(for: "tc_off_prep")?["status"] as? String == "disabled"
                && server.toolResultJSON(for: "tc_off_ctrl")?["status"] as? String == "disabled"
        }

        await session.stop()
    }

    /// 线上 MiniCPM-o 5.5 D0 非破坏性联调入口：仅在环境提供 `VERSAILLES_MINICPM_API_KEY` 时启用，
    /// 只做真实握手、读取 `session.created` 非敏感能力项并发送 1s 静音检查响应，绝不操作电脑或泄露密钥。
    @Test(.enabled(if: !(ProcessInfo.processInfo.environment["VERSAILLES_MINICPM_API_KEY"] ?? "").isEmpty))
    func liveMiniCPMD0HandshakeAndUnitConsumptionWhenKeyPresent() async throws {
        let key = try #require(ProcessInfo.processInfo.environment["VERSAILLES_MINICPM_API_KEY"])
        let config = MiniCPMRealtimeConfiguration(
            endpoint: MiniCPMRealtimeProtocol.officialEndpoint,
            mode: .audio,
            apiKey: Secret(key),
            systemPrompt: "D0 non-destructive connectivity check.",
            tools: MiniCPMDesktopTools.declarations(for: .allEnabled),
            generateAudio: false
        )
        let diagnostic = await MiniCPMRealtimeProbe.test(configuration: config)
        #expect(diagnostic.ok == true)
        #expect(!diagnostic.sessionID.isEmpty)
        #expect(!diagnostic.message.contains(key))
    }
}

private func loopbackPCMChunk(samples: Int, amplitude: Float) -> AudioChunk {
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

private func loopbackJPEGFrame() -> ScreenFrame {
    ScreenFrame(
        id: 1,
        display: DisplayID(rawValue: 1),
        capturedAt: Date(),
        frameInPoints: Rect(origin: Point(x: 0, y: 0), size: Size(width: 640, height: 480)),
        scale: 1,
        image: ImagePayload(data: Data([0xFF, 0xD8, 0xFF, 0xD9]), mimeType: "image/jpeg", pixelWidth: 640, pixelHeight: 480)
    )
}

private func waitUntil(
    timeout: Duration = .seconds(4),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(15))
    }
    Issue.record("timed out waiting for loopback integration condition")
}
