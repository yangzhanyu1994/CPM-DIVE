import Foundation
import Testing
import CPMDiveCore
@testable import CPMDiveRuntime

struct GoalCompletionVerifierTests {
    private func entry(_ line: String, outcome: ActionOutcome = .success, targetName: String? = nil) -> JournalEntry {
        var item = JournalEntry(
            id: UUID(),
            stepID: UUID(),
            origin: .planner,
            risk: .low,
            redactedLine: line,
            outcome: outcome,
            effectApplied: outcome == .success,
            duration: .milliseconds(50),
            recordedAt: Date(),
            undoStrategy: .none(reason: "test")
        )
        if let targetName {
            item.scene = StepScene(targetRole: .button, targetName: targetName, windowTitle: nil)
        }
        return item
    }

    @Test func checklistBuildsForMultiStepRequestsAndTracksProgress() {
        #expect(GoalChecklist.build(for: "打开计算器") == nil)
        #expect(GoalChecklist.build(for: "刷新") == nil)

        var list = try! #require(GoalChecklist.build(for: "打开WPS新建一个表格并填入数据"))
        #expect(list.items.count == 3)
        #expect(list.overlaySummary().contains("进度 0/3"))

        list.update(history: [entry("open \"WPS\"")], snapshot: nil)
        #expect(list.overlaySummary().contains("进度 1/3"))
        #expect(list.overlaySummary().contains("✓打开目标页面/应用"))
        #expect(list.plannerNote()?.contains("Remaining subgoals") == true)

        list.update(history: [
            entry("open \"WPS\""),
            entry("press cmd+n"),
            entry("type [12 chars]"),
        ], snapshot: nil)
        #expect(list.remainingItems.isEmpty)
        #expect(list.overlaySummary().contains("进度 3/3"))
        #expect(list.plannerNote() == nil)
    }

    @Test func verifierCatchesPrematureDoneAndExternalLoginBlocker() {
        let wps = AppRef(bundleID: "com.kingsoft.wpsoffice.mac.global", name: "WPS Office", pid: 401)
        let loginSnap = AccessibilitySnapshot(
            app: wps,
            windowTitle: "WPS 账号登录",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e1"), role: .textField, rawRole: "AXSecureTextField",
                    subrole: "AXSecureTextField", title: "密码", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: wps
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let blocked = GoalCompletionVerifier.verifyDeterministic(
            request: "打开WPS新建一个表格",
            checklist: GoalChecklist.build(for: "打开WPS新建一个表格"),
            history: [entry("open \"WPS\"")],
            snapshot: loginSnap,
            lastScreenChanged: true
        )
        if case let .blocked(reason) = blocked {
            #expect(reason.contains("登录"))
        } else {
            Issue.record("Expected blocked on WPS login window, got \(blocked)")
        }

        // 未真正写入备忘录却提前 done 必须被拦截。
        var notesChecklist = GoalChecklist.build(for: "去Aqara官网看产品整理到备忘录")
        notesChecklist?.update(history: [entry("open \"Chrome\""), entry("click @e12")], snapshot: nil)
        let premature = GoalCompletionVerifier.verifyDeterministic(
            request: "去Aqara官网看产品整理到备忘录",
            checklist: notesChecklist,
            history: [entry("open \"Chrome\""), entry("click @e12")],
            snapshot: nil,
            lastScreenChanged: true
        )
        if case let .incomplete(missing) = premature {
            #expect(missing.contains("写入"))
        } else {
            Issue.record("Expected incomplete when nothing was written, got \(premature)")
        }

        // 2048 画面仍在变化且未出现 Game Over 时拦下过早的 done。
        let gameIncomplete = GoalCompletionVerifier.verifyDeterministic(
            request: "帮我一直玩2048直到游戏结束",
            checklist: GoalChecklist.build(for: "帮我一直玩2048直到游戏结束"),
            history: [entry("press down")],
            snapshot: nil,
            lastScreenChanged: true
        )
        if case .incomplete = gameIncomplete {
            // expected
        } else {
            Issue.record("Expected incomplete while 2048 is still moving, got \(gameIncomplete)")
        }

        // 屏幕出现 Game Over 时放行。
        let chrome = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 500)
        let gameOverSnap = AccessibilitySnapshot(
            app: chrome,
            windowTitle: "2048",
            elements: [
                ScreenElement(
                    id: ElementID(rawValue: "e9"), role: .staticText, rawRole: "AXStaticText",
                    title: "Game Over!", label: nil, value: nil, frame: nil,
                    isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome
                ),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let gameDone = GoalCompletionVerifier.verifyDeterministic(
            request: "帮我一直玩2048直到游戏结束",
            checklist: GoalChecklist.build(for: "帮我一直玩2048直到游戏结束"),
            history: [entry("press down")],
            snapshot: gameOverSnap,
            lastScreenChanged: false
        )
        #expect(gameDone == .verified)
    }

    @Test func parsesModelVerdictStrictly() {
        #expect(GoalCompletionVerifier.parseModelVerdict("VERIFIED") == .verified)
        #expect(GoalCompletionVerifier.parseModelVerdict("INCOMPLETE: 还未把产品清单粘贴进备忘录") == .incomplete(missing: "还未把产品清单粘贴进备忘录"))
        #expect(GoalCompletionVerifier.parseModelVerdict("BLOCKED: 卡在微信扫码登录弹窗") == .blocked(reason: "卡在微信扫码登录弹窗"))
    }
}
