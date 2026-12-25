import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CPMDiveCore

/// V3 bidirectional recognition, uncompressed JSON and raw little-endian PCM.
enum DoubaoWire {
    static func frame(_ payload: Data, setup: Bool = false, last: Bool = false) throws -> Data {
        guard let count = UInt32(exactly: payload.count) else { throw CPMDiveError.invalidInput("Audio frame too large") }
        var data = Data([0x11, setup ? 0x10 : (last ? 0x22 : 0x20), setup ? 0x10 : 0, 0])
        withUnsafeBytes(of: count.bigEndian) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    static func setup(id: UUID) throws -> Data {
        let payload: [String: Any] = [
            "user": ["uid": id.uuidString],
            "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1],
            "request": ["model_name": "bigmodel", "enable_itn": true, "enable_punc": true, "result_type": "full"]
        ]
        return try frame(JSONSerialization.data(withJSONObject: payload), setup: true)
    }

    static func decode(_ data: Data) throws -> (text: String, final: Bool) {
        let invalid = CPMDiveError.decoding("Invalid Doubao recognition response")
        guard data.count >= 8, data.count <= 2_097_152 else { throw invalid }
        let bytes = [UInt8](data)
        guard bytes[0] == 0x11 else { throw invalid }
        if bytes[1] >> 4 == 15 {
            let code = bytes.count >= 8 ? bytes[4..<8].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } : 0
            throw CPMDiveError.providerUnavailable("Doubao ASR rejected request (code \(code))")
        }
        guard bytes[1] & 0xfc == 0x90, bytes[2] == 0x10 else { throw invalid }
        let candidateOffsets = (bytes[1] & 3 != 0) ? [8, 4] : [4, 8]
        var payload: Data?
        for offset in candidateOffsets {
            guard bytes.count >= offset + 4 else { continue }
            let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            if size >= 0, bytes.count == offset + 4 + size {
                payload = Data(bytes[(offset + 4)..<(offset + 4 + size)])
                break
            }
        }
        guard let payload,
              let body = try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
        else { throw invalid }
        let final = bytes[1] & 2 != 0
        if let result = body["result"] as? [String: Any] {
            return (result["text"] as? String ?? "", final)
        }
        if let results = body["result"] as? [[String: Any]] {
            let text = results.compactMap { $0["text"] as? String }.joined()
            return (text, final)
        }
        if body["result"] == nil {
            return ("", final)
        }
        throw invalid
    }
}

protocol DoubaoSocket: Sendable {
    func sendFrame(_ data: Data) async throws
    func nextFrame() async throws -> Data
    func close()
}

extension URLSessionWebSocketTask: DoubaoSocket {
    func sendFrame(_ data: Data) async throws { try await send(.data(data)) }
    func nextFrame() async throws -> Data {
        guard case let .data(data) = try await receive() else { throw CPMDiveError.decoding("Expected binary audio response") }
        return data
    }
    func close() { cancel(with: .goingAway, reason: nil) }
}

public struct DoubaoASR: SpeechToTextProvider {
    public let id: ProviderID
    public let kind = ProviderKind.speechToText
    public let displayName: String
    public let capabilities: Set<Capability> = [.audioInput, .speechToText, .streamingSpeechToText]
    public static let resources = ["volc.seedasr.sauc.duration", "volc.bigasr.sauc.duration",
                                   "volc.seedasr.sauc.concurrent", "volc.bigasr.sauc.concurrent"]
    private let resource: String
    private let key: Secret

    public init(id: ProviderID, displayName: String, resource: String, key: Secret) {
        self.id = id
        self.displayName = displayName
        self.resource = resource
        self.key = key
    }

    public func supportedLocales() async -> [String] { ["zh-CN", "en-US"] }

    func request(id: UUID) throws -> URLRequest {
        guard Self.resources.contains(resource),
              let url = URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")
        else { throw CPMDiveError.invalidInput("Invalid Doubao ASR resource") }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(key.reveal().trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-Api-Key")
        request.setValue(resource, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(id.uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")
        return request
    }

    public func makeSession(locale: String, format: AudioFormat) async throws -> any SpeechToTextSession {
        guard format == AudioFormat(sampleRate: 16000, channelCount: 1, encoding: .pcmInt16) else {
            throw CPMDiveError.unsupported("Doubao ASR requires 16 kHz mono PCM16")
        }
        return DoubaoSession(provider: id.rawValue, locale: locale, format: format) { id in
            let socket = URLSession.shared.webSocketTask(with: try request(id: id))
            socket.maximumMessageSize = 2_097_152
            socket.resume()
            return socket
        }
    }
}

actor DoubaoSession: SpeechToTextSession {
    nonisolated let transcripts: AsyncThrowingStream<Transcript, Error>
    private let continuation: AsyncThrowingStream<Transcript, Error>.Continuation
    private let open: @Sendable (UUID) throws -> any DoubaoSocket
    private let provider: String
    private let locale: String
    private let format: AudioFormat
    private var socket: (any DoubaoSocket)?
    private var receiver: Task<Void, Never>?
    private var utterance = UUID()
    private var started = Date()
    private var pending = Data()
    private var closed = false
    private var finishing = false
    private var sending = false

    init(provider: String, locale: String, format: AudioFormat,
         open: @escaping @Sendable (UUID) throws -> any DoubaoSocket) {
        self.provider = provider
        self.locale = locale
        self.format = format
        self.open = open
        (transcripts, continuation) = AsyncThrowingStream.makeStream()
    }

    deinit {
        receiver?.cancel()
        socket?.close()
        continuation.finish()
    }

    func append(_ chunk: AudioChunk) async throws {
        guard !closed, !finishing else { throw CPMDiveError.cancelled }
        guard chunk.format == format, chunk.data.count.isMultiple(of: 2) else {
            throw CPMDiveError.invalidInput("Unexpected audio format")
        }
        guard !chunk.data.isEmpty else { return }
        pending.append(chunk.data)
        // Actor reentrancy: if a previous append is still awaiting WebSocket handshake or frame send,
        // buffer this chunk and let the active flush drain it instead of cancelling the whole session.
        guard !sending else { return }
        try await flushPending()
    }

    func finishInput() async throws {
        guard !closed, !finishing else { return }
        finishing = true
        guard !sending else { return }
        try await flushPending()
    }

    private func flushPending() async throws {
        sending = true
        defer { sending = false }
        do {
            if socket == nil {
                guard !pending.isEmpty || !finishing else { return }
                started = Date()
                let id = UUID()
                utterance = id
                let connection = try open(id)
                socket = connection
                try await connection.sendFrame(DoubaoWire.setup(id: id))
                guard !closed else { throw CancellationError() }
                receiver = Task { [weak self] in
                    do {
                        while !Task.isCancelled {
                            let result = try DoubaoWire.decode(await connection.nextFrame())
                            await self?.publish(result, id: id)
                            if result.final { return }
                        }
                    } catch {
                        await self?.failed(id: id, error: error)
                    }
                }
            }
            // Keep one sample for the last packet even at exact chunk boundaries; 3200 bytes = 100 ms @ 16 kHz.
            while !closed, pending.count > 3200, let socket {
                let frame = try DoubaoWire.frame(pending.prefix(3200))
                pending.removeFirst(3200)
                try await socket.sendFrame(frame)
            }
            if !closed, finishing, let socket {
                let tail = pending
                pending.removeAll()
                try await socket.sendFrame(try DoubaoWire.frame(tail, last: true))
            }
        } catch {
            let mapped = Self.mapError(error)
            failed(id: utterance, error: mapped)
            throw mapped
        }
    }

    private func publish(_ result: (text: String, final: Bool), id: UUID) {
        guard !closed, id == utterance, socket != nil else { return }
        if result.final {
            // Before the user finishes speaking, ignore premature empty final ACKs from the server
            // so short utterances are not truncated to empty transcripts.
            if !finishing && result.text.isEmpty { return }
            socket?.close()
            socket = nil
            finishing = false
            receiver = nil
        }
        guard result.final || !result.text.isEmpty else { return }
        continuation.yield(Transcript(id: id, text: result.text, isFinal: result.final, locale: locale,
                                      startedAt: started, updatedAt: Date(), providerID: provider))
    }

    private func failed(id: UUID, error: Error) {
        guard id == utterance, !closed else { return }
        end(Self.mapError(error))
    }

    private static func mapError(_ error: Error) -> Error {
        if let vError = error as? CPMDiveError { return vError }
        let nsError = error as NSError
        return CPMDiveError.network("Doubao ASR stream unavailable (\(nsError.domain) \(nsError.code))")
    }

    func cancel() { end(nil) }

    private func end(_ error: Error?) {
        closed = true
        receiver?.cancel()
        receiver = nil
        socket?.close()
        socket = nil
        pending.removeAll()
        continuation.finish(throwing: error)
    }
}
