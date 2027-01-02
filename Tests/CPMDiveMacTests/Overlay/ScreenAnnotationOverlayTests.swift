import CoreGraphics
import Testing
import CPMDiveCore
@testable import CPMDiveMac
import CPMDiveRuntime

@Suite("ScreenAnnotationOverlay click dismissal")
struct ScreenAnnotationOverlayTests {
    @Test func visionBoundingBoxConvertsBottomLeftNormalizedCoordsToTopLeftScreenPoints() {
        let display = Rect(x: 0, y: 0, width: 1440, height: 900)
        // Vision 原点在左下角：y=0.7..0.8 表示距离屏幕顶部 20%..30%（即 y=180..270）。
        let rect = ScreenTextOCR.screenRect(
            fromVisionBoundingBox: CGRect(x: 0.25, y: 0.70, width: 0.10, height: 0.10),
            in: display
        )
        #expect(abs(rect.minX - 360) < 0.01)
        #expect(abs(rect.minY - 180) < 0.01)
        #expect(abs(rect.size.width - 144) < 0.01)
        #expect(abs(rect.size.height - 90) < 0.01)
    }

    @Test @MainActor func clickingInsideAnnotationRemovesOnlyThatItem() {
        let first = ScreenAnnotation(
            rect: Rect(x: 100, y: 100, width: 200, height: 40),
            label: "填这里",
            style: .box,
            badge: "1"
        )
        let second = ScreenAnnotation(
            rect: Rect(x: 500, y: 400, width: 120, height: 36),
            label: "点提交",
            style: .circle,
            badge: "2"
        )

        // 点在空白处，两个标注都保留。
        let untouched = ScreenAnnotationOverlay.remainingAnnotations(
            afterClickAt: Point(x: 20, y: 20),
            in: [first, second]
        )
        #expect(untouched.count == 2)

        // 点在第一个框内，只消掉第一个，保留第二个继续指引，且分步教学回调能拿到被点目标。
        let partitioned = ScreenAnnotationOverlay.partitionAnnotations(
            afterClickAt: Point(x: 150, y: 120),
            in: [first, second]
        )
        #expect(partitioned.clicked == [first])
        #expect(partitioned.remaining == [second])

        // 点在第二个框边缘容差内（14pt 内），全部消除。
        let afterSecond = ScreenAnnotationOverlay.remainingAnnotations(
            afterClickAt: Point(x: 492, y: 410),
            in: partitioned.remaining
        )
        #expect(afterSecond.isEmpty)
    }
}
