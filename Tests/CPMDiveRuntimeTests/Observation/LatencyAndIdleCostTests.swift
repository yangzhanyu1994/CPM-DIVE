import Foundation
import Testing
@testable import CPMDiveRuntime

@Suite("LatencyAndIdleCost")
struct LatencyAndIdleCostTests {
    @Test func frameCoalescerDropsStaleFramesPreservesTimeoutRereadAndResetsWhenIdle() {
        var coalescer = ObservationFrameCoalescer(
            coalescingEnabled: true,
            maxFrameAgeMs: 200,
            minimumChangeRatio: 0.02,
            rereadTimeoutMs: 1_000
        )
        let batch1: [ObservationFrameCoalescer.FrameRecord] = [
            .init(frameID: 1, capturedAtMs: 100, changeRatio: 0.5, payloadBytes: 10_000),
            .init(frameID: 2, capturedAtMs: 350, changeRatio: 0.4, payloadBytes: 10_000),
            .init(frameID: 3, capturedAtMs: 490, changeRatio: 0.3, payloadBytes: 10_000),
        ]
        // 合并过期帧，仅采纳最新帧 frameID=3。
        let first = coalescer.ingest(batch: batch1, nowMs: 500)
        #expect(first == .acceptedLatest(batch1[2], droppedStaleCount: 2))
        #expect(coalescer.droppedFrameCount == 2)

        // 无显著变化且未到超时重读周期 -> 复用最近帧，零冗余重编码。
        let staticFrame = ObservationFrameCoalescer.FrameRecord(frameID: 4, capturedAtMs: 700, changeRatio: 0.002, payloadBytes: 10_000)
        #expect(coalescer.ingest(batch: [staticFrame], nowMs: 710) == .reusedRecent(batch1[2]))

        // 达到超时重读周期（1500 - 490 >= 1000ms）-> 保留超时重读。
        let rereadFrame = ObservationFrameCoalescer.FrameRecord(frameID: 5, capturedAtMs: 1_500, changeRatio: 0.001, payloadBytes: 10_000)
        #expect(coalescer.ingest(batch: [rereadFrame], nowMs: 1_510) == .forcedTimeoutReread(rereadFrame))

        // 停止/转为空闲时彻底释放帧缓存与计数。
        coalescer.reset()
        #expect(coalescer.latestAccepted == nil)
        #expect(coalescer.droppedFrameCount == 0)
        #expect(coalescer.acceptedFrameCount == 0)

        // 回退开关：关闭合并后直接按需透传。
        var fallback = ObservationFrameCoalescer(coalescingEnabled: false)
        #expect(fallback.ingest(batch: [rereadFrame], nowMs: 1_510) == .acceptedLatest(rereadFrame, droppedStaleCount: 0))
    }

    @Test func statusPollLimiterThrottlesNoProgressQueriesAndUnlocksOnProgress() {
        var limiter = RealtimeStatusPollLimiter(enabled: true, maxConsecutiveNoProgressPolls: 2)
        #expect(limiter.recordStatusQuery(taskID: "t1", revision: 1, stepCount: 1) == .allowQuery(pollNumber: 1))
        #expect(limiter.recordStatusQuery(taskID: "t1", revision: 1, stepCount: 1) == .allowQuery(pollNumber: 2))
        // 第 3 次无新进展触发限流退避，沿用同一任务。
        if case let .throttleWaitForChange(backoffMs) = limiter.recordStatusQuery(taskID: "t1", revision: 1, stepCount: 1) {
            #expect(backoffMs >= 250)
        } else {
            Issue.record("Expected throttleWaitForChange on repeated no-progress poll")
        }
        // 出现新进展（stepCount 递增）后立即解除限流。
        #expect(limiter.recordStatusQuery(taskID: "t1", revision: 1, stepCount: 2) == .allowQuery(pollNumber: 1))
        // 停止会话重置状态。
        limiter.reset()
        #expect(limiter.trackedTaskID == nil)
        #expect(limiter.consecutiveNoProgressPolls == 0)
    }
}
