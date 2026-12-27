import Foundation
import Testing
@testable import CPMDiveMac
import CPMDiveRuntime

struct FruitSlicerFastPathPipelineTests {
    /// 生成纯色 BGRA8 测试画布（默认暖木纹底色，模拟切水果背景）。
    private func blankCanvas(width: Int, height: Int, r: UInt8 = 128, g: UInt8 = 92, b: UInt8 = 58) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let o = i * 4
            buf[o] = b
            buf[o + 1] = g
            buf[o + 2] = r
            buf[o + 3] = 255
        }
        return buf
    }

    /// 在 BGRA8 画布上绘制实心圆（用于模拟飞行的水果或黑色炸弹）。
    private func drawCircle(
        into buf: inout [UInt8],
        width: Int,
        height: Int,
        cx: Int,
        cy: Int,
        radius: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8
    ) {
        let r2 = radius * radius
        for y in max(0, cy - radius)...min(height - 1, cy + radius) {
            for x in max(0, cx - radius)...min(width - 1, cx + radius) {
                let dx = x - cx
                let dy = y - cy
                if dx * dx + dy * dy <= r2 {
                    let o = (y * width + x) * 4
                    buf[o] = b
                    buf[o + 1] = g
                    buf[o + 2] = r
                    buf[o + 3] = 255
                }
            }
        }
    }

    @Test func matchesFruitSlicerRequestsAndExcludesNonPlayIntents() {
        #expect(FruitSlicerFastPathPipeline.matches("帮我玩切水果"))
        #expect(FruitSlicerFastPathPipeline.matches("帮我切西瓜"))
        #expect(FruitSlicerFastPathPipeline.matches("打开网页玩切水果小游戏"))
        #expect(FruitSlicerFastPathPipeline.matches("来一局水果忍者"))
        #expect(FruitSlicerFastPathPipeline.matches("play fruit ninja for me"))

        #expect(!FruitSlicerFastPathPipeline.matches("玩一局2048小游戏"))
        #expect(!FruitSlicerFastPathPipeline.matches("关闭切水果网页"))
        #expect(!FruitSlicerFastPathPipeline.matches("水果忍者攻略是什么"))
        #expect(!FruitSlicerFastPathPipeline.matches("卸载切水果"))
        // 内部仅导航子任务绝不能再次命中快通道造成递归双开。
        #expect(!FruitSlicerFastPathPipeline.matches("仅打开切水果网页小游戏并点击开始按钮进入游戏画布，进入后立即停止、不要玩。"))
        #expect(!FruitSlicerFastPathPipeline.matches("Open the Fruit Ninja web game and click Start, then stop immediately and do not play."))
    }

    @Test func detectsMovingFruitAndAppliesVelocityLeadPrediction() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker(config: .init(leadSeconds: 0.06, slashHalfLength: 0.09, bombSafetyMargin: 0.06))

        // 第 0 帧：纯背景建立基线。
        let bg = blankCanvas(width: w, height: h)
        let f0 = tracker.processFrame(bgra: bg, width: w, height: h, timestamp: 0.0)
        #expect(f0.slash == nil)

        // 第 1 帧：红色西瓜出现在 (48, 70)。
        var frame1 = bg
        drawCircle(into: &frame1, width: w, height: h, cx: 48, cy: 70, radius: 6, r: 235, g: 40, b: 40)
        let f1 = tracker.processFrame(bgra: frame1, width: w, height: h, timestamp: 0.033)
        #expect(f1.fruits.count == 1)
        #expect(f1.bombs.isEmpty)

        // 第 2 帧：33ms 后西瓜向右上方飞到 (64, 54)（vx > 0, vy < 0）。
        var frame2 = bg
        drawCircle(into: &frame2, width: w, height: h, cx: 64, cy: 54, radius: 6, r: 235, g: 40, b: 40)
        let f2 = tracker.processFrame(bgra: frame2, width: w, height: h, timestamp: 0.066)
        #expect(f2.fruits.count == 1)
        let slash = try! #require(f2.slash)
        let midX = (slash.startX + slash.endX) * 0.5
        let midY = (slash.startY + slash.endY) * 0.5
        let rawX = Double(64) / Double(w)
        let rawY = Double(54) / Double(h)
        // 预测挥刀中心必须超前于当前坐标（更靠右、更靠上），抵消物理延迟。
        #expect(midX > rawX + 0.03)
        #expect(midY < rawY - 0.03)
    }

    @Test func avoidsBombSafetyRadiusWhenPlanningSlash() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker(config: .init(leadSeconds: 0.0, slashHalfLength: 0.09, bombSafetyMargin: 0.11))

        // 背景较亮，确保黑色炸弹与背景有明显帧差。
        let bg = blankCanvas(width: w, height: h, r: 170, g: 135, b: 95)
        _ = tracker.processFrame(bgra: bg, width: w, height: h, timestamp: 0.0)

        // 两帧连续移动的水果与炸弹（相距较近，测试绕切或避让）。
        var frame1 = bg
        drawCircle(into: &frame1, width: w, height: h, cx: 66, cy: 56, radius: 6, r: 245, g: 195, b: 20)
        drawCircle(into: &frame1, width: w, height: h, cx: 92, cy: 56, radius: 6, r: 25, g: 25, b: 28)
        _ = tracker.processFrame(bgra: frame1, width: w, height: h, timestamp: 0.033)

        var frame2 = bg
        drawCircle(into: &frame2, width: w, height: h, cx: 70, cy: 50, radius: 6, r: 245, g: 195, b: 20)
        drawCircle(into: &frame2, width: w, height: h, cx: 96, cy: 50, radius: 6, r: 25, g: 25, b: 28)
        let f2 = tracker.processFrame(bgra: frame2, width: w, height: h, timestamp: 0.066)
        #expect(f2.fruits.count == 1)
        #expect(f2.bombs.count == 1)

        if let slash = f2.slash {
            let bomb = f2.bombs[0]
            let dist = FruitMotionTracker.distancePointToSegment(
                px: bomb.x, py: bomb.y,
                ax: slash.startX, ay: slash.startY,
                bx: slash.endX, by: slash.endY
            )
            #expect(dist >= bomb.radius + tracker.config.bombSafetyMargin - 1e-6)
        }
    }

    @Test func ignoresWhiteBladeTrailAndDoesNotSlashBombWithRedCrossOrSpark() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker()
        let bg = blankCanvas(width: w, height: h, r: 145, g: 105, b: 68)
        _ = tracker.processFrame(bgra: bg, width: w, height: h, timestamp: 0.0)

        // 1. 模拟游戏自己画出的细长亮白色刀光轨迹：绝不能被当成水果自激挥刀。
        var trail1 = bg
        for step in 0..<36 {
            drawCircle(into: &trail1, width: w, height: h, cx: 30 + step * 2, cy: 70 - step, radius: 2, r: 248, g: 248, b: 250)
        }
        _ = tracker.processFrame(bgra: trail1, width: w, height: h, timestamp: 0.033)

        var trail2 = bg
        for step in 0..<36 {
            drawCircle(into: &trail2, width: w, height: h, cx: 34 + step * 2, cy: 66 - step, radius: 2, r: 248, g: 248, b: 250)
        }
        let fTrail = tracker.processFrame(bgra: trail2, width: w, height: h, timestamp: 0.066)
        #expect(fTrail.fruits.isEmpty)
        #expect(fTrail.slash == nil)

        // 2. 模拟带红色 X 标志与顶部橙色燃烧火花的深灰金属炸弹（luma ~72）：绝不能把红叉/火花当水果切！
        var bomb1 = bg
        drawCircle(into: &bomb1, width: w, height: h, cx: 80, cy: 65, radius: 8, r: 72, g: 72, b: 75)
        drawCircle(into: &bomb1, width: w, height: h, cx: 80, cy: 65, radius: 3, r: 230, g: 35, b: 35)
        drawCircle(into: &bomb1, width: w, height: h, cx: 84, cy: 55, radius: 3, r: 250, g: 160, b: 20)
        _ = tracker.processFrame(bgra: bomb1, width: w, height: h, timestamp: 0.100)

        var bomb2 = bg
        drawCircle(into: &bomb2, width: w, height: h, cx: 86, cy: 52, radius: 8, r: 72, g: 72, b: 75)
        drawCircle(into: &bomb2, width: w, height: h, cx: 86, cy: 52, radius: 3, r: 230, g: 35, b: 35)
        drawCircle(into: &bomb2, width: w, height: h, cx: 90, cy: 42, radius: 3, r: 250, g: 160, b: 20)
        let fBomb = tracker.processFrame(bgra: bomb2, width: w, height: h, timestamp: 0.133)
        #expect(!fBomb.bombs.isEmpty)
        #expect(fBomb.fruits.isEmpty)
        #expect(fBomb.slash == nil)
    }

    @Test func suppressesReSlashingFragmentsOnRecentBladePath() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker()
        let bg = blankCanvas(width: w, height: h)
        _ = tracker.processFrame(bgra: bg, width: w, height: h, timestamp: 0.0)

        var f1 = bg
        drawCircle(into: &f1, width: w, height: h, cx: 70, cy: 60, radius: 6, r: 235, g: 45, b: 45)
        _ = tracker.processFrame(bgra: f1, width: w, height: h, timestamp: 0.033)

        var f2 = bg
        drawCircle(into: &f2, width: w, height: h, cx: 78, cy: 52, radius: 6, r: 235, g: 45, b: 45)
        let r2 = tracker.processFrame(bgra: f2, width: w, height: h, timestamp: 0.066)
        let firstSlash = try! #require(r2.slash)
        tracker.recordExecutedSlash(firstSlash, at: 0.066)

        // 刚挥刀 33ms 后，原刀路附近的切开半块水果绝不应立即被再次追砍。
        var f3 = bg
        drawCircle(into: &f3, width: w, height: h, cx: 82, cy: 49, radius: 5, r: 235, g: 45, b: 45)
        let r3 = tracker.processFrame(bgra: f3, width: w, height: h, timestamp: 0.099)
        #expect(r3.slash == nil)
    }

    @Test func ignoresStaticHUDAndSceneFlashTransitions() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker()

        // 静态带亮黄色 HUD 分数牌的背景，连续两帧完全静止时绝不应触发任何挥刀。
        var staticFrame = blankCanvas(width: w, height: h)
        drawCircle(into: &staticFrame, width: w, height: h, cx: 20, cy: 14, radius: 5, r: 250, g: 220, b: 30)
        _ = tracker.processFrame(bgra: staticFrame, width: w, height: h, timestamp: 0.0)
        let f1 = tracker.processFrame(bgra: staticFrame, width: w, height: h, timestamp: 0.033)
        #expect(f1.fruits.isEmpty)
        #expect(f1.slash == nil)

        // 全屏突然闪白（切场/结束动画），必须识别为 skippedAsFlash 且绝不误挥刀。
        let flashFrame = blankCanvas(width: w, height: h, r: 250, g: 250, b: 250)
        let f2 = tracker.processFrame(bgra: flashFrame, width: w, height: h, timestamp: 0.066)
        #expect(f2.skippedAsFlash == true)
        #expect(f2.slash == nil)
    }

    @Test func skipsInitialNavigationWhenAlreadyOnFruitGameTab() {
        // 即便已在 Poki Fruit Ninja 页面，用户说“帮我玩一局/帮我切水果”时仍需先看一眼屏幕点开始或划开 RETRY 水果。
        #expect(FruitSlicerFastPathPipeline.needsInitialNavigation(
            request: "帮我切水果",
            frontWindowTitle: "Fruit Ninja - 免费在线玩! | Poki - Google Chrome",
            frontBundleID: "com.google.Chrome"
        ))
        // 仅当明确说“继续切/直接切”且已在非搜索游戏页时，才跳过看图直接续接 30fps。
        #expect(!FruitSlicerFastPathPipeline.needsInitialNavigation(
            request: "继续切水果",
            frontWindowTitle: "Fruit Ninja - 免费在线玩! | Poki - Google Chrome",
            frontBundleID: "com.google.Chrome"
        ))
        // 即使标题里带“切水果”，只要是 Google/百度搜索结果页，绝不能跳过导航。
        #expect(FruitSlicerFastPathPipeline.needsInitialNavigation(
            request: "继续切水果",
            frontWindowTitle: "切水果小游戏 - Google 搜索 - Google Chrome",
            frontBundleID: "com.google.Chrome"
        ))
        #expect(FruitSlicerFastPathPipeline.needsInitialNavigation(
            request: "帮我切水果",
            frontWindowTitle: "切水果_百度搜索 - Google Chrome",
            frontBundleID: "com.google.Chrome"
        ))
    }

    @Test func navigationGoalNeverTriggersContinuousGameVerifierOrSelfRecursion() {
        let zhGoal = FruitSlicerFastPathPipeline.buildNavigationGoal(request: "用谷歌浏览器玩一局切水果", chinese: true)
        let enGoal = FruitSlicerFastPathPipeline.buildNavigationGoal(request: "play a round of fruit ninja", chinese: false)

        // 导航开局指令绝不能命中持续游戏验收门、多步 Checklist（否则划完开始水果输出 done 会被误驳回）或递归再进快通道。
        #expect(!PlannerPromptBuilder.isContinuousUntilGoalRequest(zhGoal))
        #expect(!PlannerPromptBuilder.isContinuousUntilGoalRequest(enGoal))
        #expect(!PlannerPromptBuilder.isComplexMultiStepRequest(zhGoal))
        #expect(!PlannerPromptBuilder.isComplexMultiStepRequest(enGoal))
        #expect(GoalChecklist.build(for: zhGoal) == nil)
        #expect(GoalChecklist.build(for: enGoal) == nil)
        #expect(!FruitSlicerFastPathPipeline.matches(zhGoal))
        #expect(!FruitSlicerFastPathPipeline.matches(enGoal))

        // 真实用户说“玩一局切水果 / 玩一局2048”仍应正常识别为持续游戏需求。
        #expect(PlannerPromptBuilder.isContinuousUntilGoalRequest("玩一局2048"))
        #expect(PlannerPromptBuilder.isContinuousUntilGoalRequest("玩一局切水果"))
    }

    @Test func detectsSlowApexSolidBlackBombOnDarkWoodAndBlocksRedCrossAndSpark() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker()

        // 模拟 Poki 深棕色木纹背景（R=85, G=52, B=30）
        let bg = blankCanvas(width: w, height: h, r: 85, g: 52, b: 30)
        _ = tracker.processFrame(bgra: bg, width: w, height: h, timestamp: 0.0)

        // 第 1 帧：大颗实心黑炸弹（R=22, G=22, B=24）带鲜红 X 与亮橙火花
        var f1 = bg
        drawCircle(into: &f1, width: w, height: h, cx: 80, cy: 48, radius: 9, r: 22, g: 22, b: 24)
        drawCircle(into: &f1, width: w, height: h, cx: 80, cy: 48, radius: 4, r: 220, g: 25, b: 25)
        drawCircle(into: &f1, width: w, height: h, cx: 87, cy: 38, radius: 3, r: 255, g: 185, b: 35)
        _ = tracker.processFrame(bgra: f1, width: w, height: h, timestamp: 0.033)

        // 第 2 帧：炸弹飞到抛物线顶点几乎悬停（仅移动 1px，黑球内部帧差为 0），仅火花跳动
        var f2 = bg
        drawCircle(into: &f2, width: w, height: h, cx: 81, cy: 48, radius: 9, r: 22, g: 22, b: 24)
        drawCircle(into: &f2, width: w, height: h, cx: 81, cy: 48, radius: 4, r: 230, g: 30, b: 30)
        drawCircle(into: &f2, width: w, height: h, cx: 89, cy: 36, radius: 3, r: 255, g: 210, b: 45)
        let r2 = tracker.processFrame(bgra: f2, width: w, height: h, timestamp: 0.066)

        #expect(!r2.bombs.isEmpty)
        #expect(r2.fruits.isEmpty)
        #expect(r2.slash == nil)
    }

    @Test func predictsFastApproachingBombAndPreservesShortTermMemoryOnDroppedFrame() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker()

        let bg = blankCanvas(width: w, height: h, r: 100, g: 68, b: 42)
        _ = tracker.processFrame(bgra: bg, width: w, height: h, timestamp: 0.0)

        // 水果位于 (80, 42) 缓慢右移；炸弹位于 (80, 74) 正高速向上直冲水果（每 33ms 向上 14px，66ms 后直撞水果）
        var f1 = bg
        drawCircle(into: &f1, width: w, height: h, cx: 78, cy: 42, radius: 6, r: 60, g: 220, b: 70)
        drawCircle(into: &f1, width: w, height: h, cx: 80, cy: 74, radius: 7, r: 24, g: 24, b: 26)
        _ = tracker.processFrame(bgra: f1, width: w, height: h, timestamp: 0.033)

        var f2 = bg
        drawCircle(into: &f2, width: w, height: h, cx: 80, cy: 42, radius: 6, r: 60, g: 220, b: 70)
        drawCircle(into: &f2, width: w, height: h, cx: 80, cy: 60, radius: 7, r: 24, g: 24, b: 26)
        let r2 = tracker.processFrame(bgra: f2, width: w, height: h, timestamp: 0.066)
        // 炸弹未来 50ms 位置已在 (80, 39) 直穿水果中心，必须放弃挥刀！
        #expect(r2.slash == nil)

        // 第 3 帧：模拟炸弹在深木纹上漏检 1 帧（画布只剩水果），短期 220ms 记忆仍应拦住撞向炸弹轨迹的刀！
        var f3 = bg
        drawCircle(into: &f3, width: w, height: h, cx: 82, cy: 42, radius: 6, r: 60, g: 220, b: 70)
        let r3 = tracker.processFrame(bgra: f3, width: w, height: h, timestamp: 0.099)
        #expect(r3.slash == nil)
    }

    @Test func staticDarkShadowDoesNotBecomePersistentPhantomBomb() {
        let w = 160
        let h = 100
        var tracker = FruitMotionTracker()

        // 第 0 帧：较亮背景（模拟刚切场或开局亮木纹）
        let brightBg = blankCanvas(width: w, height: h, r: 130, g: 95, b: 62)
        _ = tracker.processFrame(bgra: brightBg, width: w, height: h, timestamp: 0.0)

        // 随后出现一块静止的深色 UI 图标阴影（从不移动），20 帧内它应快速被背景吸收，绝不能常驻成幽灵假炸弹。
        var frameWithDarkUI = brightBg
        drawCircle(into: &frameWithDarkUI, width: w, height: h, cx: 135, cy: 18, radius: 7, r: 30, g: 28, b: 26)
        var lastAnalysis = tracker.processFrame(bgra: frameWithDarkUI, width: w, height: h, timestamp: 0.033)
        for step in 2...20 {
            lastAnalysis = tracker.processFrame(bgra: frameWithDarkUI, width: w, height: h, timestamp: Double(step) * 0.033)
        }
        #expect(lastAnalysis.bombs.isEmpty)
    }
}
