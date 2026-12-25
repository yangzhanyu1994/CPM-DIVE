import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

private final class SessionSocket: MiniCPMRealtimeSocket, @unchecked Sendable {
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

private actor RecordingTools: MiniCPMToolExecuting {
    private(set) var calls: [MiniCPMToolCall] = []
    func execute(_ call: MiniCPMToolCall) async -> String {
        calls.append(call)
        return #"{"status":"ok","action":"opened"}"#
    }
}

@Suite struct MiniCPMRealtimeSessionTests {
    @Test func omniSessionSendsAudioAndOneJPEGThenReturnsToolResult() async throws {
        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_omni"}"#)
        let input = FakeAudioInput(staysOpen: true)
        let output = FakeAudioOutput()
        let screen = FakeScreenSource(frames: [jpegFrame()])
        let tools = RecordingTools()
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.mode = .omni
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: input, audioOutput: output, screen: screen, tools: tools),
            locale: "en-US",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !input.recordedConfigurations().isEmpty }
        try await waitUntil {
            input.deliver(pcmChunk(samples: 16_000, amplitude: 0))
            return socket.sent().contains { $0.contains("input.append") }
        }

        let append = try #require(socket.sent().first { $0.contains("input.append") })
        let object = try #require(JSONSerialization.jsonObject(with: Data(append.utf8)) as? [String: Any])
        let payload = try #require(object["input"] as? [String: Any])
        #expect(payload["audio_base64"] is String)
        #expect((payload["video_frames"] as? [String])?.count == 1)

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_desk","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"open Calculator\"}"}}"#)
        try await waitUntil { socket.sent().contains { $0.contains("input.tool_result") && $0.contains("tc_desk") } }
        let recorded = await tools.calls
        #expect(recorded.count == 1)
        #expect(recorded.first?.name == "perform_desktop_request")
        await session.stop()
    }

    @Test func audioModeDoesNotSendFrames() async throws {
        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_audio"}"#)
        let input = FakeAudioInput(staysOpen: true)
        var settings = MiniCPMRealtimeSettings()
        settings.mode = .audio
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(
                audioInput: input,
                audioOutput: FakeAudioOutput(),
                tools: RecordingTools()
            ),
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !input.recordedConfigurations().isEmpty }
        try await waitUntil {
            input.deliver(pcmChunk(samples: 16_000, amplitude: 0))
            return socket.sent().contains { $0.contains("input.append") }
        }
        let append = try #require(socket.sent().first { $0.contains("input.append") })
        #expect(!append.contains("video_frames"))
        await session.stop()
    }

    @Test func bargeInStopsPlaybackAndGenerateAudioSkipsLocalTTS() async throws {
        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_barge"}"#)
        let input = FakeAudioInput(staysOpen: true)
        let output = FakeAudioOutput()
        var settings = MiniCPMRealtimeSettings()
        settings.mode = .audio
        settings.generateAudio = true
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: input, audioOutput: output, tools: RecordingTools()),
            paceUnits: false,
            bargeInThreshold: 0.05,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !input.recordedConfigurations().isEmpty }
        #expect(await session.localTTSAllowed == false)

        let spoken = MiniCPMPCM.encodeBase64(Array(repeating: Float(0.1), count: 240))
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"Hi"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        try await waitUntil { output.playCount() >= 1 }

        let appendsBefore = socket.sent().filter { $0.contains("input.append") }.count
        input.deliver(pcmChunk(samples: 1_600, amplitude: 0.4))
        input.deliver(pcmChunk(samples: 16_000, amplitude: 0))
        try await waitUntil {
            socket.sent().filter { $0.contains("input.append") }.count > appendsBefore
        }
        #expect(output.stopCount() == 0)
        #expect(await session.isPlaying == true)

        for _ in 0..<3 {
            input.deliver(pcmChunk(samples: 1_600, amplitude: 0.4))
        }
        try await waitUntil { output.stopCount() >= 1 }
        #expect(await session.isPlaying == false)
        #expect(output.playCount() == 1)

        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":" still going"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        let appendsAfterBarge = socket.sent().filter { $0.contains("input.append") }.count
        input.deliver(pcmChunk(samples: 16_000, amplitude: 0))
        try await waitUntil {
            socket.sent().filter { $0.contains("input.append") }.count > appendsAfterBarge
        }
        #expect(output.playCount() == 1)
        #expect(await session.isPlaying == false)

        socket.enqueue(#"{"type":"response.think.begin"}"#)
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"Opening Chrome"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        try await waitUntil { output.playCount() >= 2 }
        #expect(await session.isPlaying == true)
        await session.stop()
    }

    @Test func spokenEndFinishesPlaybackStreamSoNextVoiceDoesNotFalseBargeIn() async throws {
        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_end"}"#)
        let input = FakeAudioInput(staysOpen: true)
        let output = FakeAudioOutput()
        var settings = MiniCPMRealtimeSettings()
        settings.mode = .audio
        settings.generateAudio = true
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: input, audioOutput: output, tools: RecordingTools()),
            paceUnits: false,
            bargeInThreshold: 0.05,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !input.recordedConfigurations().isEmpty }

        let spoken = MiniCPMPCM.encodeBase64(Array(repeating: Float(0.1), count: 240))
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"Done"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        try await waitUntil { output.playCount() == 1 }
        socket.enqueue(#"{"type":"response.spoken.end","reason":"listen","full_text":"Done"}"#)
        try await waitUntil { await session.isPlaying == false }

        // Speaking after playback ended naturally must not trigger barge-in stop or drop the next reply.
        for _ in 0..<4 {
            input.deliver(pcmChunk(samples: 1_600, amplitude: 0.4))
        }
        let appendsBefore = socket.sent().filter { $0.contains("input.append") }.count
        input.deliver(pcmChunk(samples: 16_000, amplitude: 0))
        try await waitUntil { socket.sent().filter { $0.contains("input.append") }.count > appendsBefore }
        #expect(output.stopCount() == 0)

        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"Next"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        try await waitUntil { output.playCount() == 2 }
        await session.stop()
    }

    @Test func slowDesktopToolDoesNotBlockInboundRealtimeEvents() async throws {
        actor GateTool: MiniCPMToolExecuting {
            private var release: CheckedContinuation<Void, Never>?
            private var started = false
            func execute(_ call: MiniCPMToolCall) async -> String {
                started = true
                await withCheckedContinuation { release = $0 }
                return #"{"status":"done","result":"ok"}"#
            }
            func hasStarted() -> Bool { started }
            func finish() { release?.resume(); release = nil }
        }

        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_async_tool"}"#)
        let input = FakeAudioInput(staysOpen: true)
        let output = FakeAudioOutput()
        let tools = GateTool()
        var settings = MiniCPMRealtimeSettings()
        settings.mode = .audio
        settings.generateAudio = true
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: input, audioOutput: output, tools: tools),
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !input.recordedConfigurations().isEmpty }

        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_slow","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开计算器\"}"}}"#)
        try await waitUntil { await tools.hasStarted() }

        // A duplicate tool call while the first one is still running reports in_progress without interrupting.
        socket.enqueue(#"{"type":"response.tool_call.done","tool_call_id":"tc_dup","call":{"name":"perform_desktop_request","arguments":"{\"request\":\"打开计算器\"}"}}"#)
        try await waitUntil {
            socket.sent().contains { $0.contains("tc_dup") && $0.contains("in_progress") }
        }

        // While the tool is still running, inbound spoken audio must still be consumed and played.
        let spoken = MiniCPMPCM.encodeBase64(Array(repeating: Float(0.1), count: 240))
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"正在处理"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        try await waitUntil { output.playCount() == 1 }

        await tools.finish()
        try await waitUntil { socket.sent().contains { $0.contains("input.tool_result") && $0.contains("tc_slow") } }
        await session.stop()
    }

    @Test func mutedSessionPlaysNoAudioAndStreamsAnswerCardToOverlay() async throws {
        actor RecordingOverlay: Overlay {
            private(set) var answers: [(text: String, complete: Bool)] = []
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { false }
            func showAnswer(_ text: String, isComplete: Bool) async {
                answers.append((text, isComplete))
            }
            func hide() async {}
        }

        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_quiet"}"#)
        let input = FakeAudioInput(staysOpen: true)
        let output = FakeAudioOutput()
        let overlay = RecordingOverlay()
        var settings = MiniCPMRealtimeSettings()
        settings.mode = .audio
        settings.generateAudio = false
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: input, audioOutput: output, tools: RecordingTools(), overlay: overlay),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        try await session.start()
        try await waitUntil { !input.recordedConfigurations().isEmpty }

        // Even if a server still sends audio bytes, muted mode must never play them and must stream text to showAnswer.
        let spoken = MiniCPMPCM.encodeBase64(Array(repeating: Float(0.2), count: 240))
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"你好，"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        socket.enqueue("""
        {"type":"response.spoken.delta","steps":[{"kind":"text","text":"这是文字回复。"}],"audio":"\(spoken)","sample_rate":24000}
        """)
        socket.enqueue(#"{"type":"response.spoken.end","reason":"listen","full_text":"你好，这是文字回复。"}"#)
        try await waitUntil {
            await overlay.answers.contains { $0.complete && $0.text == "你好，这是文字回复。" }
        }
        #expect(output.playCount() == 0)
        #expect(await session.isPlaying == false)
        await session.stop()
    }

    @Test func serverClosedEmitsReconnectEventAndOverlayShowsModelBadge() async throws {
        actor DetailOverlay: Overlay {
            private(set) var details: [String] = []
            func show(state: AgentState, detail: String?) async {
                if let detail { details.append(detail) }
            }
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { false }
            func hide() async {}
        }

        let socket = SessionSocket()
        socket.enqueue(#"{"type":"session.created","session_id":"sess_close"}"#)
        let input = FakeAudioInput(staysOpen: true)
        let overlay = DetailOverlay()
        var settings = MiniCPMRealtimeSettings()
        settings.mode = .audio
        settings.generateAudio = false
        let session = MiniCPMRealtimeSession(
            settings: settings,
            apiKey: Secret("fixture-key"),
            dependencies: .init(audioInput: input, audioOutput: FakeAudioOutput(), tools: RecordingTools(), overlay: overlay),
            locale: "zh-CN",
            paceUnits: false,
            open: { _ in socket }
        )
        let eventCollector = Task<[MiniCPMRealtimeSessionEvent], Never> {
            var collected: [MiniCPMRealtimeSessionEvent] = []
            let stream = await session.events
            for await event in stream {
                collected.append(event)
                if event == .closed { break }
            }
            return collected
        }
        try await session.start()
        try await waitUntil { await overlay.details.contains { $0.contains("MiniCPM-o 5.5") } }
        socket.enqueue(#"{"type":"session.closed","reason":"max_duration"}"#)
        let events = await eventCollector.value
        #expect(events.contains(.serverClosed(reason: "max_duration")))
        #expect(events.contains(.closed))
    }
}

private func pcmChunk(samples: Int, amplitude: Float) -> AudioChunk {
    var data = Data()
    let value = Int16((max(-1, min(1, amplitude)) * 32767).rounded())
    for _ in 0..<samples {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    return AudioChunk(
        format: AudioFormat(sampleRate: 16_000, channelCount: 1, encoding: .pcmInt16),
        data: data,
        hostTimeNanos: 0
    )
}

private func jpegFrame() -> ScreenFrame {
    // Minimal JPEG SOI/EOI so the payload is non-empty fixture bytes, not a real capture.
    let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
    return ScreenFrame(
        id: 1,
        display: DisplayID(rawValue: 1),
        capturedAt: Date(timeIntervalSince1970: 0),
        frameInPoints: Rect(origin: Point(x: 0, y: 0), size: Size(width: 640, height: 480)),
        scale: 1,
        image: ImagePayload(data: jpeg, mimeType: "image/jpeg", pixelWidth: 640, pixelHeight: 480)
    )
}

private func waitUntil(_ predicate: @escaping () async -> Bool) async throws {
    for _ in 0..<20_000 {
        if await predicate() { return }
        await Task.yield()
    }
    Issue.record("condition not reached")
}
