import Foundation
import CPMDiveCore

/// 活跃期观察帧合并器（08.1）：
/// - 按变化取最新画面，自动合并并丢弃过期帧，保留超时重读提示；
/// - 关闭优化开关（`coalescingEnabled == false`）时可立即回退为按需透传；
/// - 停止/空闲调用 `reset()` 后清空全部缓存，保证空闲期零持有、零轮询。
public struct ObservationFrameCoalescer: Sendable {
    public struct FrameRecord: Equatable, Sendable {
        public var frameID: UInt64
        public var capturedAtMs: Int
        public var changeRatio: Double
        public var payloadBytes: Int

        public init(frameID: UInt64, capturedAtMs: Int, changeRatio: Double, payloadBytes: Int) {
            self.frameID = frameID
            self.capturedAtMs = capturedAtMs
            self.changeRatio = changeRatio
            self.payloadBytes = payloadBytes
        }
    }

    public enum IngestOutcome: Equatable, Sendable {
        /// 采纳最新帧并汇报本次合并丢弃的过期帧数。
        case acceptedLatest(FrameRecord, droppedStaleCount: Int)
        /// 画面无显著变化且未到超时重读上限：复用最近帧以省去重复编码/模型调用。
        case reusedRecent(FrameRecord)
        /// 超过最大静音重读周期，强制触发超时重读。
        case forcedTimeoutReread(FrameRecord)
    }

    public var coalescingEnabled: Bool
    public var maxFrameAgeMs: Int
    public var minimumChangeRatio: Double
    public var rereadTimeoutMs: Int

    public private(set) var latestAccepted: FrameRecord?
    public private(set) var droppedFrameCount: Int = 0
    public private(set) var acceptedFrameCount: Int = 0

    public init(
        coalescingEnabled: Bool = true,
        maxFrameAgeMs: Int = 500,
        minimumChangeRatio: Double = 0.01,
        rereadTimeoutMs: Int = 1_500
    ) {
        self.coalescingEnabled = coalescingEnabled
        self.maxFrameAgeMs = max(50, maxFrameAgeMs)
        self.minimumChangeRatio = max(0, minimumChangeRatio)
        self.rereadTimeoutMs = max(200, rereadTimeoutMs)
    }

    /// 接收一批按时间排序的候选帧：合并过期帧，仅在有实质变化或达到超时重读周期时输出最新帧。
    public mutating func ingest(batch: [FrameRecord], nowMs: Int) -> IngestOutcome? {
        guard !batch.isEmpty else { return nil }
        guard coalescingEnabled else {
            let newest = batch.last!
            latestAccepted = newest
            acceptedFrameCount += 1
            return .acceptedLatest(newest, droppedStaleCount: max(0, batch.count - 1))
        }
        let fresh = batch.filter { nowMs - $0.capturedAtMs <= maxFrameAgeMs }
        let dropped = max(0, batch.count - (fresh.isEmpty ? 1 : 1))
        let newest = fresh.last ?? batch.last!
        droppedFrameCount += dropped

        if let prev = latestAccepted {
            let elapsed = nowMs - prev.capturedAtMs
            if elapsed >= rereadTimeoutMs {
                latestAccepted = newest
                acceptedFrameCount += 1
                return .forcedTimeoutReread(newest)
            }
            if newest.changeRatio < minimumChangeRatio {
                return .reusedRecent(prev)
            }
        }
        latestAccepted = newest
        acceptedFrameCount += 1
        return .acceptedLatest(newest, droppedStaleCount: dropped)
    }

    /// 停止或转为空闲时释放全部缓存帧状态。
    public mutating func reset() {
        latestAccepted = nil
        droppedFrameCount = 0
        acceptedFrameCount = 0
    }
}

/// 实时会话状态查询与执行分离限流器（08.1）：
/// 在同一 `taskID` 无新进展时限制高频重复状态轮询，有新进展时立刻恢复；开关关闭时可一键回退原策略。
public struct RealtimeStatusPollLimiter: Equatable, Sendable {
    public var enabled: Bool
    public var maxConsecutiveNoProgressPolls: Int
    public private(set) var trackedTaskID: String?
    public private(set) var lastObservedRevision: Int = 0
    public private(set) var lastObservedStepCount: Int = 0
    public private(set) var consecutiveNoProgressPolls: Int = 0

    public init(enabled: Bool = true, maxConsecutiveNoProgressPolls: Int = 3) {
        self.enabled = enabled
        self.maxConsecutiveNoProgressPolls = max(1, maxConsecutiveNoProgressPolls)
    }

    public enum PollVerdict: Equatable, Sendable {
        case allowQuery(pollNumber: Int)
        case throttleWaitForChange(backoffMs: Int)
    }

    public mutating func recordStatusQuery(taskID: String, revision: Int, stepCount: Int) -> PollVerdict {
        guard enabled else { return .allowQuery(pollNumber: 1) }
        if trackedTaskID != taskID || revision != lastObservedRevision || stepCount != lastObservedStepCount {
            trackedTaskID = taskID
            lastObservedRevision = revision
            lastObservedStepCount = stepCount
            consecutiveNoProgressPolls = 1
            return .allowQuery(pollNumber: 1)
        }
        consecutiveNoProgressPolls += 1
        if consecutiveNoProgressPolls > maxConsecutiveNoProgressPolls {
            let extra = min(4, consecutiveNoProgressPolls - maxConsecutiveNoProgressPolls)
            return .throttleWaitForChange(backoffMs: 250 * extra)
        }
        return .allowQuery(pollNumber: consecutiveNoProgressPolls)
    }

    public mutating func reset() {
        trackedTaskID = nil
        lastObservedRevision = 0
        lastObservedStepCount = 0
        consecutiveNoProgressPolls = 0
    }
}
