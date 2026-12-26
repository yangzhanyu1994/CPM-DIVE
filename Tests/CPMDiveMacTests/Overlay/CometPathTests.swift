import Foundation
import Testing
@testable import CPMDiveMac

struct CometPathTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func reaimUsesTheCurrentTipAndLandsExactly() {
        let first = CometPath(start: CGPoint(x: 720, y: 800), target: CGPoint(x: 300, y: 200),
                              began: 0, screen: screen)
        let tip = first.tip(at: 0.15, thinkingSince: nil)
        #expect(tip != first.start && tip != first.target)
        let next = CometPath(start: tip, target: CGPoint(x: 1300, y: 650), began: 0.15, screen: screen)
        #expect(next.tip(at: 0.15, thinkingSince: nil) == tip)
        #expect(next.tip(at: 2, thinkingSince: nil) == next.target)
    }

    @Test func guideTimingAndZeroDurationAreRespected() {
        let end = CGPoint(x: 1100, y: 420)
        var path = CometPath(start: CGPoint(x: 30, y: 50), target: end, began: 0, screen: screen)
        path.guidedDuration = 0.12
        #expect(path.tip(at: 0.06, thinkingSince: nil) != end)
        #expect(path.tip(at: 0.12, thinkingSince: nil) == end)
        path.guidedDuration = 0
        #expect(path.tip(at: 0, thinkingSince: nil) == end)
    }

    @Test func flightAlongSecondaryDisplayEdgeStaysInside() {
        let left = CGRect(x: -1600, y: -200, width: 1600, height: 900)
        let path = CometPath(start: CGPoint(x: -1590, y: 699), target: CGPoint(x: -10, y: 699),
                             began: 0, screen: left)
        for frame in 0...60 {
            #expect(left.contains(path.tip(at: Double(frame) / 60, thinkingSince: nil)))
        }
    }

    @Test func orbitDoesNotCrossTheZeroCoordinateSeam() {
        let screen = CGRect(x: -1600, y: -200, width: 1600, height: 900)
        let point = CGPoint(x: -18, y: 108)
        let path = CometPath(start: point, target: point, began: 0, screen: screen)
        let peak = path.tip(at: 0.9, thinkingSince: 0)
        #expect(peak.x < 0)
        #expect(screen.contains(peak))
    }

    @Test func thinkingIsLocalAndStaysOnScreen() {
        let target = CGPoint(x: 1437, y: 4)
        let path = CometPath(start: target, target: target, began: 0, screen: screen)
        // 到达目标后思考态稳停于真实落点（不原地画八字制造假拖尾），且始终位于屏内。
        #expect(path.tip(at: 0.9, thinkingSince: 0) == target)
        for frame in 0...240 {
            let tip = path.tip(at: Double(frame) / 60, thinkingSince: 0)
            #expect(screen.contains(tip))
        }
    }

    @MainActor
    @Test func concurrentPauseLeasesStayHiddenUntilLastReleaseAndAreIdempotent() {
        let initial = SessionComet.pauseCountForTesting
        let p1 = CometPause()
        let p2 = CometPause()
        let p3 = CometPause()
        #expect(SessionComet.pauseCountForTesting == initial + 3)

        p1.release()
        #expect(SessionComet.pauseCountForTesting == initial + 2)
        // 重复 release 必须幂等，绝不导致引用计数下溢。
        p1.release()
        #expect(SessionComet.pauseCountForTesting == initial + 2)

        p2.release()
        #expect(SessionComet.pauseCountForTesting == initial + 1)

        p3.release()
        #expect(SessionComet.pauseCountForTesting == initial)
    }
}
