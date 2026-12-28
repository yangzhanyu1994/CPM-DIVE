import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import CPMDiveCore

/// MiniCPM-o 5.5 realtime input mode. Chosen at connect time and never switched later.
public enum MiniCPMRealtimeMode: String, Hashable, Codable, Sendable, CaseIterable {
    case audio
    case omni
}

/// One ordered system segment for FC duplex `session.init`.
public struct MiniCPMSystemSegment: Hashable, Codable, Sendable {
    public var kind: String
    public var text: String?

    public init(kind: String = "text", text: String? = nil) {
        self.kind = kind
        self.text = text
    }

    public static func text(_ value: String) -> MiniCPMSystemSegment {
        MiniCPMSystemSegment(kind: "text", text: value)
    }
}

/// Function tool declared in `session.init.payload.system.tools`.
public struct MiniCPMToolDeclaration: Hashable, Sendable {
    public var name: String
    public var description: String
    public var parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

/// 工具调用携带非 null `error` 时的脱敏结构诊断（R4.5：绝不记录参数值、原始口述或隐私内容）。
public struct MiniCPMToolCallErrorDiagnostic: Hashable, Codable, Sendable {
    public var errorCategory: String
    public var rawErrorType: String
    public var argumentsType: String
    public var missingRequiredFields: [String]

    public init(
        errorCategory: String,
        rawErrorType: String,
        argumentsType: String,
        missingRequiredFields: [String]
    ) {
        self.errorCategory = errorCategory
        self.rawErrorType = rawErrorType
        self.argumentsType = argumentsType
        self.missingRequiredFields = missingRequiredFields
    }
}

/// Completed tool call from `response.tool_call.done`.
public struct MiniCPMToolCall: Hashable, Sendable {
    public var id: String
    public var name: String
    public var argumentsJSON: String
    public var errorMessage: String?
    public var errorDiagnostic: MiniCPMToolCallErrorDiagnostic?

    public init(
        id: String,
        name: String,
        argumentsJSON: String,
        errorMessage: String? = nil,
        errorDiagnostic: MiniCPMToolCallErrorDiagnostic? = nil
    ) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.errorMessage = errorMessage
        self.errorDiagnostic = errorDiagnostic
    }
}

/// `response.unit.started` 中白名单数组字段（`tool_events` / `standalone_events`）的脱敏形态观测，绝不含任何值或原文。
public enum MiniCPMArrayFieldState: Hashable, Codable, Sendable {
    case missing
    case empty
    case nonEmpty(count: Int, elementKeys: [String])
    case malformed(actualType: String)
}

/// 单帧 `response.unit.started` 的脱敏结构与回执关联统计（不含原始报文或值内容）。
public struct MiniCPMProtocolFieldObservation: Hashable, Codable, Sendable {
    public var eventType: String
    public var unitIndex: Int?
    public var topLevelKeys: [String]
    public var toolEventsState: MiniCPMArrayFieldState
    public var standaloneEventsState: MiniCPMArrayFieldState
    public var decodedToolAcks: Int
    public var decodedStandaloneAcks: Int

    public init(
        eventType: String,
        unitIndex: Int?,
        topLevelKeys: [String],
        toolEventsState: MiniCPMArrayFieldState,
        standaloneEventsState: MiniCPMArrayFieldState,
        decodedToolAcks: Int,
        decodedStandaloneAcks: Int
    ) {
        self.eventType = eventType
        self.unitIndex = unitIndex
        self.topLevelKeys = topLevelKeys
        self.toolEventsState = toolEventsState
        self.standaloneEventsState = standaloneEventsState
        self.decodedToolAcks = decodedToolAcks
        self.decodedStandaloneAcks = decodedStandaloneAcks
    }
}

/// 服务端 `session.created` 返回的非敏感能力项快照（严禁记录 API Key、token 或原始提示词）。
public struct MiniCPMSessionCapabilities: Hashable, Codable, Sendable {
    public var fcDuplex: Bool?
    public var generateAudio: Bool?
    public var mode: String?
    public var maxSliceNums: Int?
    public var model: String?
    public var serverVersion: String?
    public var supportedInputEvents: [String]

    public init(
        fcDuplex: Bool? = nil,
        generateAudio: Bool? = nil,
        mode: String? = nil,
        maxSliceNums: Int? = nil,
        model: String? = nil,
        serverVersion: String? = nil,
        supportedInputEvents: [String] = []
    ) {
        self.fcDuplex = fcDuplex
        self.generateAudio = generateAudio
        self.mode = mode
        self.maxSliceNums = maxSliceNums
        self.model = model
        self.serverVersion = serverVersion
        self.supportedInputEvents = supportedInputEvents
    }
}

/// Decoded server event. Unknown types are kept so a newer server does not break the client.
public enum MiniCPMRealtimeEvent: Hashable, Sendable {
    case queueDone
    case created(sessionID: String)
    case error(code: String, message: String)
    case closed(reason: String)
    case unitStarted(unitIndex: Int, inputID: String?)
    case thinkBegin
    case thinkDelta
    case thinkEnd
    case toolCallBegin(id: String)
    case toolCallDelta(id: String, argumentsDelta: String)
    case toolCallDone(MiniCPMToolCall)
    case toolResultAck(id: String, consumed: Bool, unitIndex: Int?)
    case standaloneEventAck(id: String, consumed: Bool, unitIndex: Int?)
    case spokenDelta(text: String, audio: Data?, sampleRate: Double)
    case spokenEnd(reason: String, fullText: String?)
    case nonSpokenEnd(reason: String)
    case unitCommitted(unitIndex: Int)
    case unknown(type: String)
}

/// PCM helpers for MiniCPM-o 5.5: 16 kHz float32 LE in, 24 kHz float32 LE out.
public enum MiniCPMPCM: Sendable {
    public static let inputSampleRate = 16_000
    public static let outputSampleRate = 24_000
    public static let samplesPerUnit = 16_000

    public static func encodeFloat32LE(_ samples: [Float]) -> Data {
        var data = Data(count: samples.count * 4)
        data.withUnsafeMutableBytes { raw in
            let dest = raw.bindMemory(to: UInt32.self)
            for (index, sample) in samples.enumerated() {
                dest[index] = sample.bitPattern.littleEndian
            }
        }
        return data
    }

    public static func decodeFloat32LE(_ data: Data) -> [Float] {
        let usable = data.count - (data.count % 4)
        guard usable > 0 else { return [] }
        return data.prefix(usable).withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt32.self)
            return (0..<words.count).map { Float(bitPattern: UInt32(littleEndian: words[$0])) }
        }
    }

    public static func encodeBase64(_ samples: [Float]) -> String {
        encodeFloat32LE(samples).base64EncodedString()
    }

    public static func decodeBase64(_ value: String) -> Data? {
        let trimmed: String
        if let comma = value.firstIndex(of: ",") {
            trimmed = String(value[value.index(after: comma)...])
        } else {
            trimmed = value
        }
        return Data(base64Encoded: trimmed)
    }

    /// Converts a captured chunk to mono 16 kHz float32 samples.
    public static func samples16k(from chunk: AudioChunk) -> [Float] {
        let mono = monoFloats(from: chunk)
        let rate = chunk.format.sampleRate
        if abs(rate - Double(inputSampleRate)) < 0.5 { return mono }
        return resample(mono, from: rate, to: Double(inputSampleRate))
    }

    public static func silenceUnit() -> [Float] {
        Array(repeating: 0, count: samplesPerUnit)
    }

    public static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        return min(1, sqrt(sum / Float(samples.count)))
    }

    private static func monoFloats(from chunk: AudioChunk) -> [Float] {
        let channels = max(1, chunk.format.channelCount)
        switch chunk.format.encoding {
        case .pcmFloat32:
            let all = decodeFloat32LE(chunk.data)
            if channels == 1 { return all }
            var mono: [Float] = []
            mono.reserveCapacity(all.count / channels)
            var index = 0
            while index + channels <= all.count {
                var sum: Float = 0
                for channel in 0..<channels { sum += all[index + channel] }
                mono.append(sum / Float(channels))
                index += channels
            }
            return mono
        case .pcmInt16:
            let bytes = [UInt8](chunk.data)
            var samples: [Float] = []
            samples.reserveCapacity(bytes.count / (2 * channels))
            var index = 0
            while index + (2 * channels) <= bytes.count {
                var sum: Float = 0
                for channel in 0..<channels {
                    let offset = index + channel * 2
                    let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                    sum += Float(Int16(bitPattern: bits)) / 32768
                }
                samples.append(sum / Float(channels))
                index += 2 * channels
            }
            return samples
        }
    }

    private static func resample(_ input: [Float], from: Double, to: Double) -> [Float] {
        guard !input.isEmpty, from > 0, to > 0 else { return input }
        let outLength = max(1, Int((Double(input.count) * to / from).rounded()))
        var output = [Float](repeating: 0, count: outLength)
        let ratio = from / to
        for i in 0..<outLength {
            let position = Double(i) * ratio
            let index = min(input.count - 1, Int(position))
            let next = min(input.count - 1, index + 1)
            let fraction = Float(position - Double(index))
            output[i] = input[index] + (input[next] - input[index]) * fraction
        }
        return output
    }
}

/// Encodes and decodes MiniCPM-o 5.5 realtime JSON messages.
public enum MiniCPMRealtimeProtocol: Sendable {
    public static let officialEndpoint = "wss://api.modelbest.cn/v1/realtime"
    public static let modelID = "MiniCPM-o-5.5"
    public static let defaultMaxSliceNums = 2

    public static func websocketURL(
        endpoint: String,
        mode: MiniCPMRealtimeMode,
        model: String = modelID
    ) throws -> URL {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "ws",
              let host = components.host, !host.isEmpty
        else {
            throw CPMDiveError.invalidInput("Invalid MiniCPM realtime endpoint")
        }
        if scheme == "ws" {
            let loopback = ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
            guard loopback else {
                throw CPMDiveError.invalidInput("MiniCPM realtime ws is only allowed on loopback")
            }
        }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "model" || $0.name == "mode" }
        items.append(URLQueryItem(name: "model", value: model))
        items.append(URLQueryItem(name: "mode", value: mode.rawValue))
        components.queryItems = items
        guard let url = components.url else {
            throw CPMDiveError.invalidInput("Invalid MiniCPM realtime endpoint")
        }
        return url
    }

    public static func handshakeRequest(url: URL, apiKey: Secret) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(apiKey.reveal())", forHTTPHeaderField: "Authorization")
        return request
    }

    public static func sessionInit(
        systemPrompt: String,
        tools: [MiniCPMToolDeclaration],
        generateAudio: Bool,
        maxSliceNums: Int?,
        mode: MiniCPMRealtimeMode
    ) throws -> String {
        var system: [String: Any] = [
            "segments": [["kind": "text", "text": systemPrompt]],
        ]
        if !tools.isEmpty {
            system["tools"] = tools.map { tool -> [String: Any] in
                let parameters = (try? JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8)))
                    ?? ["type": "object", "properties": [String: Any]()]
                return [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": parameters,
                    ],
                ]
            }
        }
        var payload: [String: Any] = [
            "fc_duplex": true,
            "system": system,
            "generate_audio": generateAudio,
        ]
        if mode == .omni, let maxSliceNums {
            payload["max_slice_nums"] = min(4, max(1, maxSliceNums))
        }
        return try encode(["type": "session.init", "payload": payload])
    }

    public static func inputAppend(
        inputID: String,
        audioBase64: String,
        videoFrames: [String]?,
        mode: MiniCPMRealtimeMode
    ) throws -> String {
        var input: [String: Any] = [
            "input_id": inputID,
            "audio_base64": audioBase64,
        ]
        if mode == .omni {
            guard let videoFrames, videoFrames.count == 1, !videoFrames[0].isEmpty else {
                throw CPMDiveError.invalidInput("Omni mode requires exactly one JPEG frame")
            }
            input["video_frames"] = videoFrames
        } else if videoFrames != nil {
            throw CPMDiveError.invalidInput("Audio mode cannot send video frames")
        }
        return try encode(["type": "input.append", "input": input])
    }

    public static func toolResult(id: String, content: String) throws -> String {
        try encode(["type": "input.tool_result", "tool_call_id": id, "content": content])
    }

    public static func standaloneEvent(id: String, content: String) throws -> String {
        try encode(["type": "input.standalone_event", "event_id": id, "content": content])
    }

    public static func sessionClose() throws -> String {
        try encode(["type": "session.close"])
    }

    public static func decodeEvent(_ text: String) throws -> MiniCPMRealtimeEvent {
        guard let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            throw CPMDiveError.decoding("Invalid MiniCPM realtime event")
        }
        switch type {
        case "session.queue_done":
            return .queueDone
        case "session.created":
            return .created(sessionID: object["session_id"] as? String ?? "")
        case "error":
            let nested = object["error"] as? [String: Any]
            let code = (nested?["code"] as? String) ?? (object["code"] as? String) ?? "error"
            let message = (nested?["message"] as? String) ?? (object["message"] as? String) ?? ""
            return .error(code: code, message: message)
        case "session.closed":
            return .closed(reason: object["reason"] as? String ?? "closed")
        case "response.unit.started":
            return .unitStarted(
                unitIndex: intValue(object["unit_index"]) ?? 0,
                inputID: object["input_id"] as? String
            )
        case "response.think.begin":
            return .thinkBegin
        case "response.think.delta":
            return .thinkDelta
        case "response.think.end":
            return .thinkEnd
        case "response.tool_call.begin":
            return .toolCallBegin(id: object["tool_call_id"] as? String ?? "")
        case "response.tool_call.delta":
            let call = object["call"] as? [String: Any]
            let delta = (call?["arguments"] as? String) ?? (object["delta"] as? String) ?? ""
            return .toolCallDelta(id: object["tool_call_id"] as? String ?? "", argumentsDelta: delta)
        case "response.tool_call.done":
            return .toolCallDone(decodeToolCall(object))
        case "input.tool_result.ack", "input.tool_result.consumed",
             "response.tool_result.ack", "tool_result.ack", "tool_result.consumed":
            let id = (object["tool_call_id"] as? String)
                ?? (object["id"] as? String)
                ?? ""
            let consumed = boolValue(object["consumed"])
                ?? ((object["status"] as? String)?.lowercased() != "rejected")
            return .toolResultAck(
                id: id,
                consumed: consumed,
                unitIndex: intValue(object["unit_index"])
            )
        case "input.standalone_event.ack", "input.standalone_event.consumed",
             "response.standalone_event.ack", "standalone_event.ack", "standalone_event.consumed":
            let id = (object["event_id"] as? String)
                ?? (object["id"] as? String)
                ?? ""
            let consumed = boolValue(object["consumed"])
                ?? ((object["status"] as? String)?.lowercased() != "rejected")
            return .standaloneEventAck(
                id: id,
                consumed: consumed,
                unitIndex: intValue(object["unit_index"])
            )
        case "response.spoken.delta":
            let text = spokenText(object["steps"])
            let audio = (object["audio"] as? String).flatMap(MiniCPMPCM.decodeBase64)
            let rate = doubleValue(object["sample_rate"]) ?? Double(MiniCPMPCM.outputSampleRate)
            return .spokenDelta(text: text, audio: audio, sampleRate: rate)
        case "response.spoken.end":
            return .spokenEnd(reason: object["reason"] as? String ?? "", fullText: object["full_text"] as? String)
        case "response.non_spoken.end":
            return .nonSpokenEnd(reason: object["reason"] as? String ?? "")
        case "response.unit.committed":
            return .unitCommitted(unitIndex: intValue(object["unit_index"]) ?? 0)
        default:
            return .unknown(type: type)
        }
    }

    /// 从 `session.created` 帧提取非敏感能力与生效配置，绝不读取密钥、token 或原始提示词。
    public static func decodeSessionCapabilities(_ text: String) -> MiniCPMSessionCapabilities? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["type"] as? String) == "session.created"
        else { return nil }
        let config = (object["session_config"] as? [String: Any])
            ?? (object["config"] as? [String: Any])
            ?? (object["session"] as? [String: Any])
            ?? (object["capabilities"] as? [String: Any])
            ?? object
        let fcDuplex = boolValue(config["fc_duplex"]) ?? boolValue(object["fc_duplex"])
        let generateAudio = boolValue(config["generate_audio"]) ?? boolValue(object["generate_audio"])
        let mode = safeCapabilityString(config["mode"] ?? object["mode"])
        let maxSliceNums = intValue(config["max_slice_nums"]) ?? intValue(object["max_slice_nums"])
        let model = safeCapabilityString(config["model"] ?? object["model"] ?? object["model_family"])
        let serverVersion = safeCapabilityString(config["server_version"] ?? object["server_version"] ?? object["version"])
        let rawEvents = (config["supported_input_events"] as? [String])
            ?? (object["supported_input_events"] as? [String])
            ?? []
        let supportedInputEvents = rawEvents
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 64 }
        return MiniCPMSessionCapabilities(
            fcDuplex: fcDuplex,
            generateAudio: generateAudio,
            mode: mode,
            maxSliceNums: maxSliceNums,
            model: model,
            serverVersion: serverVersion,
            supportedInputEvents: supportedInputEvents
        )
    }

    /// 提取 `session.created` 顶层及嵌套 `config`/`session`/`capabilities` 对象的白名单安全键名（不含任何值）。
    public static func inspectCreatedEventKeys(_ text: String) -> [String] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["type"] as? String) == "session.created"
        else { return [] }
        var keys = Set(object.keys.filter(isSafeMetadataKey))
        for containerKey in ["session_config", "config", "session", "capabilities"] {
            if let nested = object[containerKey] as? [String: Any] {
                for key in nested.keys where isSafeMetadataKey(key) {
                    keys.insert("\(containerKey).\(key)")
                }
            }
        }
        return keys.sorted()
    }

    /// 从 `response.unit.started` 帧中解析服务端消费回执：
    /// 优先解析 MiniCPM-o 5.5 官方协议的 `tool_events` 与 `standalone_events` 数组，
    /// 并兼容 `consumed_tool_call_ids` / `consumed_event_ids` / `consumed` 变体。
    public static func decodeUnitConsumedAcks(_ text: String) -> [MiniCPMRealtimeEvent] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["type"] as? String) == "response.unit.started"
        else { return [] }
        let unitIndex = intValue(object["unit_index"])
        var acks: [MiniCPMRealtimeEvent] = []
        var seenToolIDs: Set<String> = []
        var seenEventIDs: Set<String> = []

        func appendToolAck(id: String, consumed: Bool) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenToolIDs.insert(trimmed).inserted else { return }
            acks.append(.toolResultAck(id: trimmed, consumed: consumed, unitIndex: unitIndex))
        }

        func appendStandaloneAck(id: String, consumed: Bool) {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenEventIDs.insert(trimmed).inserted else { return }
            acks.append(.standaloneEventAck(id: trimmed, consumed: consumed, unitIndex: unitIndex))
        }

        // 1. 官方 MiniCPM-o 5.5 协议字段：`tool_events` 与 `standalone_events`。
        // 实盘确认 `tool_events` 可能同时包含服务端下发调用事件（type 含 call 但不含 result）与消费回执（type 含 result 或无 type），
        // 仅将 result 类事件视为 `input.tool_result` 的服务端消费回执，绝不把调用下发误当消费回执。
        if let rawToolEvents = object["tool_events"] as? [Any] {
            for item in rawToolEvents {
                if let str = item as? String {
                    appendToolAck(id: str, consumed: true)
                } else if let dict = item as? [String: Any] {
                    let eventType = (dict["type"] as? String)?.lowercased() ?? ""
                    if !eventType.isEmpty, !eventType.contains("result"), !eventType.contains("ack"), !eventType.contains("consumed") {
                        continue
                    }
                    let id = (dict["tool_call_id"] as? String)
                        ?? (dict["call_id"] as? String)
                        ?? (dict["id"] as? String)
                        ?? ""
                    let status = (dict["status"] as? String)?.lowercased()
                    let ok = boolValue(dict["consumed"]) ?? (status != "rejected" && status != "failed" && status != "dropped")
                    appendToolAck(id: id, consumed: ok)
                }
            }
        }
        if let rawStandaloneEvents = object["standalone_events"] as? [Any] {
            for item in rawStandaloneEvents {
                if let str = item as? String {
                    appendStandaloneAck(id: str, consumed: true)
                } else if let dict = item as? [String: Any] {
                    // 仅接受无 type 或明确为 standalone/event/ack/consumed/result 的记录，未知类型不误记消费。
                    if let rawType = dict["type"] {
                        guard let eventType = (rawType as? String)?.lowercased(),
                              eventType.isEmpty
                                || eventType.contains("event")
                                || eventType.contains("standalone")
                                || eventType.contains("ack")
                                || eventType.contains("consumed")
                                || eventType.contains("result")
                        else {
                            continue
                        }
                    }
                    let id = (dict["event_id"] as? String)
                        ?? (dict["standalone_event_id"] as? String)
                        ?? (dict["id"] as? String)
                        ?? ""
                    let status = (dict["status"] as? String)?.lowercased()
                    let ok = boolValue(dict["consumed"]) ?? (status != "rejected" && status != "failed" && status != "dropped")
                    appendStandaloneAck(id: id, consumed: ok)
                }
            }
        }

        // 2. 兼容其他常见回执字段名。
        for key in ["consumed_tool_call_ids", "tool_call_ids", "acked_tool_call_ids"] {
            if let ids = object[key] as? [String] {
                for id in ids { appendToolAck(id: id, consumed: true) }
            }
        }
        for key in ["consumed_event_ids", "event_ids", "acked_event_ids", "consumed_standalone_event_ids"] {
            if let ids = object[key] as? [String] {
                for id in ids { appendStandaloneAck(id: id, consumed: true) }
            }
        }
        if let consumed = object["consumed"] as? [[String: Any]] {
            for item in consumed {
                let kind = (item["type"] as? String ?? item["kind"] as? String ?? "").lowercased()
                let ok = boolValue(item["consumed"]) ?? true
                if let tid = item["tool_call_id"] as? String {
                    appendToolAck(id: tid, consumed: ok)
                } else if let eid = item["event_id"] as? String {
                    appendStandaloneAck(id: eid, consumed: ok)
                } else if let id = item["id"] as? String {
                    if kind.contains("tool") {
                        appendToolAck(id: id, consumed: ok)
                    } else if kind.contains("event") || kind.contains("standalone") {
                        appendStandaloneAck(id: id, consumed: ok)
                    }
                }
            }
        }
        return acks
    }

    /// 对 `response.unit.started` 帧进行脱敏结构观测：仅统计顶层安全键名、`tool_events`/`standalone_events` 形态与解码条数。
    public static func inspectUnitEventStructure(_ text: String) -> MiniCPMProtocolFieldObservation? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let eventType = object["type"] as? String,
              eventType == "response.unit.started"
        else { return nil }
        let acks = decodeUnitConsumedAcks(text)
        let toolAckCount = acks.reduce(into: 0) { count, event in
            if case .toolResultAck = event { count += 1 }
        }
        let standaloneAckCount = acks.reduce(into: 0) { count, event in
            if case .standaloneEventAck = event { count += 1 }
        }
        return MiniCPMProtocolFieldObservation(
            eventType: eventType,
            unitIndex: intValue(object["unit_index"]),
            topLevelKeys: object.keys.filter(isSafeMetadataKey).sorted(),
            toolEventsState: inspectArrayField(object["tool_events"]),
            standaloneEventsState: inspectArrayField(object["standalone_events"]),
            decodedToolAcks: toolAckCount,
            decodedStandaloneAcks: standaloneAckCount
        )
    }

    private static func inspectArrayField(_ raw: Any?) -> MiniCPMArrayFieldState {
        guard let raw else { return .missing }
        if raw is NSNull { return .missing }
        guard let list = raw as? [Any] else {
            return .malformed(actualType: String(describing: type(of: raw)))
        }
        if list.isEmpty { return .empty }
        var elementKeys = Set<String>()
        for item in list {
            if let dict = item as? [String: Any] {
                for key in dict.keys where isSafeMetadataKey(key) {
                    elementKeys.insert(key)
                }
            } else if item is String {
                elementKeys.insert("<string>")
            }
        }
        return .nonEmpty(count: list.count, elementKeys: elementKeys.sorted())
    }

    private static func isSafeMetadataKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        guard !lower.isEmpty, lower.count <= 48 else { return false }
        let forbidden = ["key", "secret", "token", "auth", "password", "prompt", "audio", "video", "image"]
        return !forbidden.contains(where: { lower.contains($0) })
    }

    public static func unitID(_ index: Int) -> String {
        String(format: "unit_%06d", index)
    }

    private static func decodeToolCall(_ object: [String: Any]) -> MiniCPMToolCall {
        let id = object["tool_call_id"] as? String ?? ""
        let call = object["call"] as? [String: Any] ?? [:]
        let name = (call["name"] as? String) ?? (object["name"] as? String) ?? ""
        let arguments: String
        let rawArguments = call["arguments"] ?? object["arguments"]
        if let text = rawArguments as? String {
            arguments = text.isEmpty ? "{}" : text
        } else if let nested = rawArguments,
                  let data = try? JSONSerialization.data(withJSONObject: nested),
                  let text = String(data: data, encoding: .utf8) {
            arguments = text
        } else {
            arguments = "{}"
        }
        let argumentsType: String
        var decodedArgKeys: Set<String> = []
        if rawArguments == nil || rawArguments is NSNull {
            argumentsType = "missing"
        } else if let text = rawArguments as? String {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                argumentsType = "string_empty"
            } else if let d = text.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                argumentsType = "string_json_object"
                decodedArgKeys = Set(dict.keys)
            } else {
                argumentsType = "string_invalid_json"
            }
        } else if let dict = rawArguments as? [String: Any] {
            argumentsType = "json_object"
            decodedArgKeys = Set(dict.keys)
        } else {
            argumentsType = "other"
        }

        var errorMessage: String?
        var errorDiagnostic: MiniCPMToolCallErrorDiagnostic?
        let hasTopError = object["error"] != nil && !(object["error"] is NSNull)
        let hasNestedError = !hasTopError && call["error"] != nil && !(call["error"] is NSNull)
        let rawErrorCandidate: Any? = hasTopError ? object["error"] : (hasNestedError ? call["error"] : nil)
        if let rawError = rawErrorCandidate {
            let rawErrorType: String
            let errorCategory: String
            if let errorDict = rawError as? [String: Any] {
                rawErrorType = "object"
                let rawCode = (errorDict["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawMsg = (errorDict["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let candidate = !rawMsg.isEmpty ? rawMsg : rawCode
                errorMessage = candidate.isEmpty ? "unspecified_tool_error" : candidate
                if !rawCode.isEmpty {
                    errorCategory = "object_code:\(safeErrorTag(rawCode))"
                } else if !rawMsg.isEmpty {
                    errorCategory = "object_message:\(classifyErrorMessage(rawMsg))"
                } else {
                    errorCategory = "empty_object"
                }
            } else if let errorText = rawError as? String {
                rawErrorType = "string"
                let trimmed = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
                errorMessage = trimmed.isEmpty ? "unspecified_tool_error" : trimmed
                errorCategory = trimmed.isEmpty ? "empty_string" : "string:\(classifyErrorMessage(trimmed))"
            } else if rawError is Bool {
                rawErrorType = "bool"
                errorCategory = "non_string_bool"
                errorMessage = "unspecified_tool_error"
            } else if rawError is NSNumber {
                rawErrorType = "number"
                errorCategory = "non_string_number"
                errorMessage = "unspecified_tool_error"
            } else if rawError is [Any] {
                rawErrorType = "array"
                errorCategory = "non_string_array"
                errorMessage = "unspecified_tool_error"
            } else {
                rawErrorType = "unknown"
                errorCategory = "non_string_unknown"
                errorMessage = "unspecified_tool_error"
            }
            let required = requiredArguments(forTool: name)
            let missingRequired = required.filter { !decodedArgKeys.contains($0) }.sorted()
            errorDiagnostic = MiniCPMToolCallErrorDiagnostic(
                errorCategory: hasNestedError ? "nested_\(errorCategory)" : errorCategory,
                rawErrorType: rawErrorType,
                argumentsType: argumentsType,
                missingRequiredFields: missingRequired
            )
        }
        return MiniCPMToolCall(
            id: id,
            name: name,
            argumentsJSON: arguments,
            errorMessage: errorMessage,
            errorDiagnostic: errorDiagnostic
        )
    }

    private static func requiredArguments(forTool name: String) -> [String] {
        switch name {
        case "perform_desktop_request", "run_desktop_action": return ["request"]
        case "read_selected_text": return ["scope"]
        case "insert_text_at_cursor": return ["text"]
        case "press_front_app_menu": return ["title"]
        case "prepare_desktop": return ["action", "target"]
        case "control_task": return ["action"]
        default: return []
        }
    }

    private static func classifyErrorMessage(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("json") || lower.contains("parse") || lower.contains("decode") { return "json_parse_error" }
        if lower.contains("schema") || lower.contains("required") || lower.contains("missing") { return "schema_validation_error" }
        if lower.contains("unknown") && lower.contains("tool") { return "unknown_tool_name" }
        if lower.contains("empty") { return "empty_call" }
        if lower.contains("timeout") { return "timeout" }
        return "server_error_len_\(text.count)"
    }

    private static func safeErrorTag(_ code: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = code.unicodeScalars.filter { allowed.contains($0) }.prefix(32)
        let s = String(String.UnicodeScalarView(cleaned))
        return s.isEmpty ? "code" : s
    }

    private static func spokenText(_ steps: Any?) -> String {
        guard let steps = steps as? [[String: Any]] else { return "" }
        return steps.compactMap { step in
            guard (step["kind"] as? String) == "text" else { return nil }
            return step["text"] as? String
        }.joined()
    }

    private static func encode(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw CPMDiveError.decoding("Could not encode MiniCPM realtime message")
        }
        return text
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String {
            switch text.lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }
        return nil
    }

    private static func safeCapabilityString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        return trimmed
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }
}
