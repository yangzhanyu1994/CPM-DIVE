import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class D1Socket: MiniCPMRealtimeSocket, @unchecked Sendable {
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
    func toolResultContent(for callID: String) -> String? {
        for raw in sent().reversed() {
            guard let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["type"] as? String) == "input.tool_result",
                  (object["tool_call_id"] as? String) == callID,
                  let content = object["content"] as? String
            else { continue }
            return content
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

private actor D1Recorder: MiniCPMToolExecuting {
    private(set) var executed: [MiniCPMToolCall] = []

    func execute(_ call: MiniCPMToolCall) async -> String {
        executed.append(call)
        return MiniCPMDesktopTools.encodeJSON(["status": "done", "tool": call.name])
    }
}

@Suite(.serialized) struct MiniCPMDuplexD1Tests {
    @Test func prepareDesktopWhitelistAllowsOpenAppAndRejectsUnsafeOrHesitantInputs() {
        // 明确独立动作通过白名单校验。
        let ok = MiniCPMDesktopTools.parsePrepareDesktop(
            from: #"{"action":"open_app","target":"访达"}"#
        )
        #expect(ok == MiniCPMPrepareDesktopRequest(action: .openApp, target: "访达"))

        // 禁止非白名单动作（下载/搜索/输入/保存/发送/覆盖）。
        for bad in [
            #"{"action":"download","target":"manual.pdf"}"#,
            #"{"action":"submit_search","target":"X7"}"#,
            #"{"action":"save_file","target":"桌面"}"#,
            #"{"action":"open_app","target":"https://example.com"}"#,
            #"{"action":"open_app","target":"下载说明书"}"#,
            #"{"action":"open_app","target":"访达","utterance":"我想整理资料，可能要用访达"}"#,
            #"{"action":"open_app","target":"访达","utterance":"先别打开访达，我只想问问"}"#,
        ] {
            #expect(MiniCPMDesktopTools.parsePrepareDesktop(from: bad) == nil, "Should reject: \(bad)")
        }

        // 开关控制工具声明可见性。
        let withEarly = MiniCPMDesktopTools.declarations(for: .allEnabled).map(\.name)
        #expect(withEarly.contains(MiniCPMDesktopTools.prepareDesktop))
        let withoutEarly = MiniCPMDesktopTools.declarations(for: MiniCPMDuplexFeatureFlags(earlyPrepareEnabled: false)).map(\.name)
        #expect(!withoutEarly.contains(MiniCPMDesktopTools.prepareDesktop))
    }

    @Test func prepareDesktopRejectsParseErrorAndRespectsFeatureSwitchAndTakeover() async throws {
        // 1. 解析错误绝不恢复执行（D1.2）。
        let executorCalls = D1Recorder()
        let executor = MiniCPMDesktopToolExecutor(
            atomic: .init(prepareDesktop: { req in
                await executorCalls.execute(MiniCPMToolCall(id: "inner", name: "prepare_desktop", argumentsJSON: req.target))
            }),
            runRequest: { _ in #"{"status":"done"}"# }
        )
        let errored = await executor.execute(MiniCPMToolCall(
            id: "tc_err",
            name: MiniCPMDesktopTools.prepareDesktop,
            argumentsJSON: #"{"action":"open_app","target":"访达"}"#,
            errorMessage: "truncated json"
        ))
        #expect(errored.contains("\"status\":\"error\"") && errored.contains("tool_call_parse_error"))
        #expect(await executorCalls.executed.isEmpty)

        // 2. 关闭提前操作开关时拒绝 prepare_desktop，同时保留正常 perform_desktop_request。
        let socket = D1Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_d1_off"}"#)
        let tools = D1Recorder()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio
        settings.duplexFlags.earlyPrepareEnabled = false

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: FakeAudioInput(staysOpen: true), audioOutput: FakeAudioOutput(), tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_prep_off","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\"}"}}"#)
        try await waitUntil {
            socket.toolResultContent(for: "tc_prep_off")?.contains("early_prepare_disabled") == true
        }
        #expect(await tools.executed.isEmpty)

        // 完整任务仍正常执行。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_full_ok","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达查看测试资料夹\"}"}}"#)
        try await waitUntil {
            socket.toolResultContent(for: "tc_full_ok")?.contains("\"status\":\"done\"") == true
        }
        #expect(await tools.executed.count == 1)
        await session.stop()
    }

    @Test func earlyPrepareRunsOnValidDoneAndNeverRunsWhenUserTookOver() async throws {
        let socket = D1Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_d1_on"}"#)
        let tools = D1Recorder()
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

        // begin + delta 仅计时，绝不触发。
        socket.enqueue(#"{"type":"response.tool_call.begin","tool_call_id":"tc_p1"}"#)
        socket.enqueue(#"{"type":"response.tool_call.delta","tool_call_id":"tc_p1","call":{"arguments":"{\"action\":\"open_app\""}}"#)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await tools.executed.isEmpty)

        // 收到无错误且参数合法的 done 时执行准备，并记录 firstVisibleAction 时间点。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_p1","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"访达\"}"}}"#)
        try await waitUntil {
            socket.toolResultContent(for: "tc_p1")?.contains("\"status\":\"done\"") == true
        }
        #expect(await tools.executed.count == 1)
        let timeline = await session.duplexTimelineSnapshot
        #expect(timeline.contains { $0.kind == .firstVisibleAction && $0.anonymousID == "tc_p1" })

        // 用户人工接管后，后续 prepare_desktop 不得执行或抢焦点。
        await session.recordUserTakeover()
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_p2","call":{"name":"prepare_desktop","arguments":"{\"action\":\"open_app\",\"target\":\"预览\"}"}}"#)
        try await waitUntil {
            socket.toolResultContent(for: "tc_p2")?.contains("user_interrupted") == true
        }
        #expect(await tools.executed.count == 1)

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
    Issue.record("timed out waiting for D1 condition")
}
