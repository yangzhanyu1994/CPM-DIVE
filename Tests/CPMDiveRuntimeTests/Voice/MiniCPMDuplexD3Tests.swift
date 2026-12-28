import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class D3Socket: MiniCPMRealtimeSocket, @unchecked Sendable {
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

private actor D3NoopTools: MiniCPMToolExecuting {
    func execute(_ call: MiniCPMToolCall) async -> String {
        MiniCPMDesktopTools.encodeJSON(["status": "done"])
    }
}

/// 模拟首次快速返回、后续每次慢截图（如 400ms）的屏幕源，验证 D3.2 音视解耦不拖住音频流。
private final class SlowCaptureScreen: ScreenSource, @unchecked Sendable {
    private let lock = NSLock()
    private var captureCount = 0
    private let slowDelay: Duration

    init(slowDelay: Duration) {
        self.slowDelay = slowDelay
    }

    func displays() async throws -> [DisplayInfo] { [] }
    func capture(_ configuration: CaptureConfiguration) async throws -> ScreenFrame {
        let index = lock.withLock {
            captureCount += 1
            return captureCount
        }
        if index > 1 {
            try await Task.sleep(for: slowDelay)
        }
        return ScreenFrame(
            id: UInt64(index),
            display: DisplayID(rawValue: 1),
            capturedAt: Date(),
            frameInPoints: Rect(origin: Point(x: 0, y: 0), size: Size(width: 640, height: 480)),
            scale: 1,
            image: ImagePayload(data: Data([0xFF, 0xD8, 0xFF, 0xD9]), mimeType: "image/jpeg", pixelWidth: 640, pixelHeight: 480)
        )
    }

    func frames(_ config: CaptureConfiguration) -> AsyncThrowingStream<ScreenFrame, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func setActivity(_ level: CaptureActivity) async {}
}

@Suite(.serialized) struct MiniCPMDuplexD3Tests {
    @Test func proactiveFeedbackTracksFourDistinctStatesDeduplicatesMergesAndRejectsStaleConfirmations() async throws {
        var coordinator = ProactiveFeedbackCoordinator()

        // 1. 普通滚动静默不发声。
        let scroll = ProactiveFeedbackEvent(taskID: "t1", revision: 1, seq: 1, kind: .routineUI, factSummary: "scrolled")
        #expect(coordinator.submit(scroll, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .suppressedRoutineUI)

        // 2. 用户说话时：延后阶段完成并合并旧进度，说完后只发最新一条。
        let stage1 = ProactiveFeedbackEvent(taskID: "t1", revision: 1, seq: 2, kind: .stageCompleted, factSummary: "found_folder")
        let stage2 = ProactiveFeedbackEvent(taskID: "t1", revision: 1, seq: 3, kind: .stageCompleted, factSummary: "found_chinese_manual")
        #expect(coordinator.submit(stage1, proactiveEnabled: true, userSpeaking: true, routineSpeechSuppressed: false) == .deferredWhileUserSpeaking(eventID: "t1:r1:s2"))
        #expect(coordinator.submit(stage2, proactiveEnabled: true, userSpeaking: true, routineSpeechSuppressed: false) == .deferredWhileUserSpeaking(eventID: "t1:r1:s3"))
        let drained = coordinator.drainDeferredEvents(proactiveEnabled: true, routineSpeechSuppressed: false)
        #expect(drained.map(\.eventID) == ["t1:r1:s3"])
        #expect(coordinator.metrics.mergedStageCount == 1)

        // 3. 乱序与重复事件一律丢弃。
        let duplicate = ProactiveFeedbackEvent(taskID: "t1", revision: 1, seq: 3, kind: .stageCompleted, factSummary: "dup")
        let outOfOrder = ProactiveFeedbackEvent(taskID: "t1", revision: 1, seq: 2, kind: .stageCompleted, factSummary: "late")
        #expect(coordinator.submit(duplicate, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .droppedDuplicateOrOutOfOrder)
        #expect(coordinator.submit(outOfOrder, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .droppedDuplicateOrOutOfOrder)

        // 4. 文件冲突只提问一次，并独立跟踪四态：sent / serverConsumed / spoken / userConfirmed。
        let conflict = ProactiveFeedbackEvent(
            taskID: "t1",
            revision: 1,
            seq: 4,
            kind: .fileConflict,
            factSummary: "duplicate_filename_on_desktop",
            boundTarget: "X7_manual.pdf",
            boundAction: "keep_both"
        )
        #expect(coordinator.submit(conflict, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .sendNow(conflict))
        let conflictDup = ProactiveFeedbackEvent(
            taskID: "t1",
            revision: 1,
            seq: 5,
            kind: .fileConflict,
            factSummary: "duplicate_filename_on_desktop",
            boundTarget: "X7_manual.pdf",
            boundAction: "keep_both"
        )
        #expect(coordinator.submit(conflictDup, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .droppedDuplicateConflictPrompt)

        // 服务端回执和播报绝不等于用户确认！
        coordinator.markServerConsumed(eventID: conflict.eventID, consumed: true)
        coordinator.markNextEventSpoken() // stage2
        coordinator.markNextEventSpoken() // conflict
        let stateBeforeConfirm = try #require(coordinator.deliveryState(for: conflict.eventID))
        #expect(stateBeforeConfirm.sent == true)
        #expect(stateBeforeConfirm.serverConsumed == true)
        #expect(stateBeforeConfirm.spoken == true)
        #expect(stateBeforeConfirm.userConfirmed == false)
        #expect(!coordinator.hasValidUserConfirmation(taskID: "t1", revision: 1, target: "X7_manual.pdf", action: "keep_both"))

        // 仅当目标、动作与当前版本完全匹配时确认才生效。
        let wrongTargetConfirmed = coordinator.recordUserConfirmation(
            eventID: conflict.eventID,
            activeRevision: 1,
            target: "X8_manual.pdf",
            action: "keep_both"
        )
        #expect(!wrongTargetConfirmed)
        let exactTargetConfirmed = coordinator.recordUserConfirmation(
            eventID: conflict.eventID,
            activeRevision: 1,
            target: "X7_manual.pdf",
            action: "keep_both"
        )
        #expect(exactTargetConfirmed)
        #expect(coordinator.hasValidUserConfirmation(taskID: "t1", revision: 1, target: "X7_manual.pdf", action: "keep_both"))

        // 5. 改口升级到 revision 2 后，revision 1 的旧确认立刻失效！
        coordinator.invalidatePriorRevisions(taskID: "t1", activeRevision: 2)
        #expect(!coordinator.hasValidUserConfirmation(taskID: "t1", revision: 1, target: "X7_manual.pdf", action: "keep_both"))
        #expect(!coordinator.hasValidUserConfirmation(taskID: "t1", revision: 2, target: "X7_manual.pdf", action: "keep_both"))

        // 6. 终态同一版本只报一次；区分分段暂停与仍在执行。
        let terminal = ProactiveFeedbackEvent(taskID: "t1", revision: 2, seq: 1, kind: .verifiedTerminal, factSummary: "saved_x8_desktop")
        #expect(coordinator.submit(terminal, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .sendNow(terminal))
        let terminalDup = ProactiveFeedbackEvent(taskID: "t1", revision: 2, seq: 2, kind: .verifiedTerminal, factSummary: "saved_x8_desktop")
        #expect(coordinator.submit(terminalDup, proactiveEnabled: true, userSpeaking: false, routineSpeechSuppressed: false) == .droppedDuplicateTerminalReport)

        #expect(MiniCPMResumeEligibility.pausedSegmentResumable.allowsModelResumeWithTaskID == true)
        #expect(MiniCPMResumeEligibility.inProgressDoNotRetry.allowsModelResumeWithTaskID == false)
    }

    @Test func slowScreenCaptureDoesNotBlockAudioUnitsAndStandaloneEventsDoNotExtendIdleTimeout() async throws {
        let socket = D3Socket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_d3_decoupled"}"#)
        let audioInput = FakeAudioInput(staysOpen: true)
        let screen = SlowCaptureScreen(slowDelay: .milliseconds(450))
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .omni
        settings.generateAudio = false

        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(
                audioInput: audioInput,
                audioOutput: FakeAudioOutput(),
                screen: screen,
                tools: D3NoopTools(),
                frontAppID: { "com.apple.finder" },
                frameMaxAge: .seconds(5),
                frameCaptureBudget: .milliseconds(40)
            ),
            locale: "zh-CN",
            paceUnits: false,
            idleTimeout: .milliseconds(500),
            idleCheckInterval: .milliseconds(30),
            open: { _ in socket }
        )
        let eventsTask = Task<[MiniCPMRealtimeSessionEvent], Never> {
            var list: [MiniCPMRealtimeSessionEvent] = []
            let stream = await session.events
            for await event in stream {
                list.append(event)
                if case .closed = event { break }
            }
            return list
        }
        try await session.start()
        try await waitUntil { !audioInput.recordedConfigurations().isEmpty }

        // 第 1 个单元快速拿首帧；第 2 个单元遇到 450ms 慢截图，但因解耦预算仅 40ms，
        // 应在远低于 450ms 内复用合规旧帧把第 2 个音频单元发出去！
        let started = ContinuousClock.now
        audioInput.deliver(pcmChunk(samples: 16_000, amplitude: 0))
        try await waitUntil { socket.sent().filter { $0.contains("input.append") }.count >= 1 }
        audioInput.deliver(pcmChunk(samples: 16_000, amplitude: 0))
        try await waitUntil { socket.sent().filter { $0.contains("input.append") }.count >= 2 }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .milliseconds(300))

        // 注入主动事件并确认回执：验证 standalone_event 发出且收到回执，但不续命空闲自动挂断。
        let event = ProactiveFeedbackEvent(
            taskID: "task_d3",
            revision: 1,
            seq: 1,
            kind: .stageCompleted,
            factSummary: "checked_manuals"
        )
        _ = await session.emitProactiveFeedback(event)
        try await waitUntil { socket.sent().contains { $0.contains("input.standalone_event") && $0.contains("task_d3:r1:s1") } }
        socket.enqueue(#"{"type":"input.standalone_event.ack","event_id":"task_d3:r1:s1","consumed":true}"#)
        try await waitUntil {
            await session.proactiveFeedbackState(for: "task_d3:r1:s1")?.serverConsumed == true
        }

        // 持续无用户说话，应正常触发 idleTimedOut，绝不因主动事件被虚假续命。
        let collected = await eventsTask.value
        #expect(collected.contains {
            if case .idleTimedOut = $0 { return true }
            return false
        })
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
    Issue.record("timed out waiting for D3 condition")
}
