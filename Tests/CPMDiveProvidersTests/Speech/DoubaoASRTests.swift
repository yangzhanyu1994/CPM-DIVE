import Foundation
import Testing
import CPMDiveCore
@testable import CPMDiveProviders

private final class DoubaoFixture: DoubaoSocket, Sendable {
    let incoming = AsyncStream<Data>.makeStream()
    let outgoing = AsyncStream<Data>.makeStream()

    func sendFrame(_ data: Data) async throws { outgoing.continuation.yield(data) }
    func nextFrame() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw CancellationError() }
        return data
    }
    func close() {
        incoming.continuation.finish()
        outgoing.continuation.finish()
    }
}

struct DoubaoASRTests {
    private func reply(_ text: String, final: Bool) throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: ["result": ["text": text]])
        var frame = try DoubaoWire.frame(json, setup: true)
        frame[1] = final ? 0x93 : 0x91
        frame.insert(contentsOf: final ? [255, 255, 255, 255] : [0, 0, 0, 1], at: 4)
        return frame
    }

    @Test func rejectsMalformedMessages() throws {
        let valid = try reply("测试", final: true)
        for n in 0..<valid.count {
            #expect(throws: CPMDiveError.self) { _ = try DoubaoWire.decode(valid.prefix(n)) }
        }
        var compressed = valid
        compressed[2] = 0x11
        #expect(throws: CPMDiveError.self) { _ = try DoubaoWire.decode(compressed) }
    }

    @Test func acceptsEmptyInitialResultAckWithoutFailing() throws {
        // Bigmodel async servers send an initial ACK packet whose `result` object is empty before speech arrives.
        let json = try JSONSerialization.data(withJSONObject: ["audio_info": ["duration": 0], "result": [String: Any]()])
        var frame = try DoubaoWire.frame(json, setup: true)
        frame[1] = 0x91
        frame.insert(contentsOf: [0, 0, 0, 1], at: 4)
        let decoded = try DoubaoWire.decode(frame)
        #expect(decoded.text.isEmpty)
        #expect(decoded.final == false)
    }

    @Test func partialFinalAndCancel() async throws {
        let socket = DoubaoFixture()
        let format = AudioFormat(sampleRate: 16000, channelCount: 1, encoding: .pcmInt16)
        let session = DoubaoSession(provider: "fixture", locale: "zh-CN", format: format) { _ in socket }
        var sent = socket.outgoing.stream.makeAsyncIterator()
        var updates = session.transcripts.makeAsyncIterator()
        try await session.append(AudioChunk(format: format, data: Data(repeating: 0, count: 6450), hostTimeNanos: 0))
        let setup = await sent.next()
        #expect(setup?[1] == 0x10)
        let audio1 = await sent.next()
        #expect(audio1?.count == 3208)
        let audio2 = await sent.next()
        #expect(audio2?.count == 3208)
        socket.incoming.continuation.yield(try reply("打开", final: false))
        let partial = try await updates.next()
        #expect(partial?.isFinal == false)
        try await session.finishInput()
        let last = await sent.next()
        #expect(last?[1] == 0x22)
        #expect(last?.count == 58)
        socket.incoming.continuation.yield(try reply("打开计算器", final: true))
        let final = try await updates.next()
        #expect(final?.id == partial?.id)
        #expect(final?.isFinal == true)
        #expect(final?.text == "打开计算器")
        await session.cancel()
        let ended = try await updates.next()
        #expect(ended == nil)
    }

    @Test func concurrentAppendDuringHandshakeBuffersInsteadOfCancelling() async throws {
        final class SlowFirstSendSocket: DoubaoSocket, @unchecked Sendable {
            private let lock = NSLock()
            private var firstBlocked = false
            private var releaseFirst: CheckedContinuation<Void, Never>?
            private var frames: [Data] = []
            let incoming = AsyncStream<Data>.makeStream()

            func sendFrame(_ data: Data) async throws {
                let shouldWait: Bool = lock.withLock {
                    if !firstBlocked {
                        firstBlocked = true
                        return true
                    }
                    frames.append(data)
                    return false
                }
                if shouldWait {
                    await withCheckedContinuation { continuation in
                        lock.withLock { releaseFirst = continuation }
                    }
                    lock.withLock { frames.insert(data, at: 0) }
                }
            }

            func unblockFirst() {
                let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    defer { releaseFirst = nil }
                    return releaseFirst
                }
                continuation?.resume()
            }

            func isWaiting() -> Bool { lock.withLock { releaseFirst != nil } }
            func sentFrames() -> [Data] { lock.withLock { frames } }

            func nextFrame() async throws -> Data {
                var iterator = incoming.stream.makeAsyncIterator()
                guard let data = await iterator.next() else { throw CancellationError() }
                return data
            }

            func close() { incoming.continuation.finish() }
        }

        let socket = SlowFirstSendSocket()
        let format = AudioFormat(sampleRate: 16000, channelCount: 1, encoding: .pcmInt16)
        let session = DoubaoSession(provider: "fixture", locale: "zh-CN", format: format) { _ in socket }

        let first = Task {
            try await session.append(AudioChunk(format: format, data: Data(repeating: 1, count: 3200), hostTimeNanos: 0))
        }
        while !socket.isWaiting() { await Task.yield() }

        // While the first append is suspended in WebSocket handshake, a second chunk and finishInput arrive.
        try await session.append(AudioChunk(format: format, data: Data(repeating: 2, count: 3300), hostTimeNanos: 1))
        try await session.finishInput()

        socket.unblockFirst()
        try await first.value

        let sent = socket.sentFrames()
        #expect(sent.count == 4) // setup + two 3200-byte audio frames + 100-byte final audio frame
        #expect(sent[0][1] == 0x10)
        #expect(sent[1][1] == 0x20)
        #expect(sent[2][1] == 0x20)
        #expect(sent[3][1] == 0x22)
        await session.cancel()
    }
}
