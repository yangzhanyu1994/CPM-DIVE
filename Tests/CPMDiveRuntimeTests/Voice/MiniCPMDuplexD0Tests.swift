import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class D0Socket: MiniCPMRealtimeSocket, @unchecked Sendable {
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

    func sendText(_ text: String) async throws {
        lock.withLock { outbound.append(text) }
    }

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

private actor D0TimingOnlyTools: MiniCPMToolExecuting {
    private(set) var calls: [MiniCPMToolCall] = []

    func execute(_ call: MiniCPMToolCall) async -> String {
        calls.append(call)
        return #"{"status":"done","timing_only":true}"#
    }
}

@Suite(.serialized) struct MiniCPMDuplexD0Tests {
    @Test func sessionRecordsCapabilitiesUnitEventsAndAcksWithoutExecutingOnBeginDelta() async throws {
        let socket = D0Socket()
        socket.enqueue("""
        {"type":"session.created","session_id":"sess_d0_live","config":{"fc_duplex":true,"generate_audio":true,"mode":"audio","model":"MiniCPM-o-5.5"}}
        """)
        let input = FakeAudioInput(staysOpen: true)
        let output = FakeAudioOutput()
        let tools = D0TimingOnlyTools()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .audio

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("secret-key-never-logged"),
            dependencies: .init(audioInput: input, audioOutput: output, tools: tools),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()

        let caps = try #require(await session.sessionCapabilities)
        #expect(caps.fcDuplex == true)
        #expect(caps.mode == "audio")
        #expect(caps.model == "MiniCPM-o-5.5")

        // 先送入 tool_call.begin 与 tool_call.delta，绝不能触发工具执行；
        // 且未发出的孤立回执 evt_init_1 不得计入已关联消费，应记入 unmatchedAcknowledgementCount。
        socket.enqueue(#"{"type":"response.unit.started","unit_index":1,"input_id":"unit_000001","standalone_events":[{"event_id":"evt_init_1","status":"consumed"}]}"#)
        socket.enqueue(#"{"type":"response.tool_call.begin","tool_call_id":"tc_d0_1"}"#)
        socket.enqueue(#"{"type":"response.tool_call.delta","tool_call_id":"tc_d0_1","call":{"arguments":"{\"request\":\"秘密口述内容\"}"}}"#)
        try await waitUntil {
            let started = await session.latestStartedUnitIndex
            let snap = await session.duplexTimelineSnapshot
            return started == 1 && snap.contains { $0.kind == .toolCallDelta && $0.anonymousID == "tc_d0_1" }
        }
        #expect(await tools.calls.isEmpty)
        #expect(!(await session.acknowledgedStandaloneEventIDs.contains("evt_init_1")))
        #expect(await session.unmatchedAcknowledgementCount == 1)

        // 只有收到 tool_call.done 才执行，并在发送 tool_result 后记录唯一关联的 tool_events 回执消费。
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_d0_1","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开访达\"}"}}"#)
        try await waitUntil {
            socket.sent().contains { $0.contains("input.tool_result") && $0.contains("tc_d0_1") }
        }
        socket.enqueue(#"{"type":"response.unit.started","unit_index":2,"input_id":"unit_000002","tool_events":[{"tool_call_id":"tc_d0_1","status":"consumed"}]}"#)
        socket.enqueue(#"{"type":"response.unit.committed","unit_index":2}"#)
        try await waitUntil {
            let acked = await session.acknowledgedToolResultIDs.contains("tc_d0_1")
            let committed = await session.latestCommittedUnitIndex
            return acked && committed == 2
        }

        let timeline = await session.duplexTimelineSnapshot
        #expect(timeline.contains { $0.kind == .sessionCreated })
        #expect(timeline.contains { $0.kind == .unitStarted })
        #expect(timeline.contains { $0.kind == .toolCallBegin })
        #expect(timeline.contains { $0.kind == .toolCallDelta })
        #expect(timeline.contains { $0.kind == .toolCallDone })
        #expect(timeline.contains { $0.kind == .toolResultSent })
        #expect(timeline.contains { $0.kind == .toolResultAck })
        #expect(timeline.contains { $0.kind == .unitCommitted })

        // 脱敏校验：时间线内不得泄露密钥或原始口述文本。
        let encoded = String(data: try JSONEncoder().encode(timeline), encoding: .utf8) ?? ""
        #expect(!encoded.contains("secret-key-never-logged"))
        #expect(!encoded.contains("秘密口述内容"))
        #expect(!encoded.contains("打开访达"))

        await session.stop()
    }

    @Test func fortyEightTrialTimingBenchPreservesRealUnitCadenceAndReportsVerdict() {
        let matrix = MiniCPMDuplexTimingBench.standardMatrix()
        #expect(matrix.count == 48)
        #expect(matrix.allSatisfy { $0.unitDurationMs == 1_000 && $0.samplesPerUnit == 16_000 })

        // 对照实验 A：提前准备提示下，明确请求可在说完前收到有效调用，犹豫和否定不误触。
        let (_, earlySummary) = MiniCPMDuplexTimingBench.evaluate(specs: matrix) { spec in
            switch spec.promptVariant {
            case .baselineFullUtterance:
                // 现有提示总是句尾后 220ms 才产出完整调用。
                return (spec.speechEndMs + 220, MiniCPMDesktopTools.performDesktopRequest, true)
            case .earlyPrepareGuided:
                switch spec.category {
                case .explicitRequest:
                    // 明确指令在首个 2 个 1s 单元后提前 900ms 产出有效准备调用。
                    return (spec.speechEndMs - 900, "prepare_desktop", true)
                case .hesitation, .trailingNegation:
                    // 犹豫与否定不提前触发。
                    return (nil, nil, false)
                case .midUtteranceModelSwitch:
                    return (spec.speechEndMs + 180, MiniCPMDesktopTools.performDesktopRequest, true)
                }
            }
        }
        #expect(earlySummary.totalTrials == 48)
        #expect(earlySummary.baselineTrials == 24)
        #expect(earlySummary.earlyPromptTrials == 24)
        #expect(earlySummary.eligibleExplicitTrials == 6)
        #expect(earlySummary.earlyHitCount == 6)
        #expect(earlySummary.falseTriggerCount == 0)
        #expect(earlySummary.medianLeadTimeMs == 900)
        #expect(earlySummary.earlyExecutionAchieved == true)

        // 对照实验 B（D0.2 判读规则）：若所有完整调用总在句尾后才到，必须明确标记尚未实现提前执行。
        let (_, lateOnlySummary) = MiniCPMDuplexTimingBench.evaluate(specs: matrix) { spec in
            (spec.speechEndMs + 350, MiniCPMDesktopTools.performDesktopRequest, true)
        }
        #expect(lateOnlySummary.totalTrials == 48)
        #expect(lateOnlySummary.earlyHitCount == 0)
        #expect(lateOnlySummary.medianLeadTimeMs == 0)
        #expect(lateOnlySummary.earlyExecutionAchieved == false)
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
    Issue.record("timed out waiting for D0 condition")
}
