import Foundation
import Testing
import CPMDiveCore
import CPMDiveMac
import CPMDiveRuntime

@Suite("Native system control, compound fast-path guard, and web search answer", .timeLimit(.minutes(2)))
struct NativeSystemAndSearchPipelineTests {
    @Test func commandGrammarDoesNotHijackCompoundQuitAndShowDesktop() {
        let grammar = CommandGrammar()
        let compound = grammar.parse(
            normalized: "关闭备忘录和浏览器，返回桌面",
            originalRemainder: "关闭备忘录和浏览器，返回桌面",
            snapshot: nil,
            lastActionLine: nil
        )
        if case .local = compound {
            Issue.record("复合关闭+返回桌面绝不能被单步 show-desktop 截胡：\(compound)")
        }

        let pureDesktop = grammar.parse(
            normalized: "返回桌面",
            originalRemainder: "返回桌面",
            snapshot: nil,
            lastActionLine: nil
        )
        #expect(pureDesktop == .local([.openApplication(name: "dev.versailles.action.show-desktop")]))
    }

    @Test func nativeSystemControlParsesExactVolumeDarkModeAndCompoundQuit() {
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "把声音精确调到50%（上下文：当前音量显示为60%，需要调整到50%）")
                == .setVolume(percent: 50)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "把声音也调低一点，调到50%")
                == .setVolume(percent: 50)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "帮我把电脑切换到深色模式")
                == .setDarkMode(true)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "再改回浅色模式")
                == .setDarkMode(false)
        )
        let quitIntent = NativeSystemControlPipeline.parseIntent(from: "关闭备忘录和浏览器，返回桌面")
        if case let .quitAppsAndOptionalDesktop(apps, showDesktop)? = quitIntent {
            #expect(showDesktop)
            #expect(Set(apps) == Set(["Google Chrome", "Notes"]))
        } else {
            Issue.record("期望解析为批量退出备忘录和浏览器并返回桌面，实际：\(String(describing: quitIntent))")
        }

        #expect(
            NativeSystemControlPipeline.parseIntent(from: "把屏幕亮度调到90%")
                == .setBrightness(percent: 90)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "打开系统设置，进入显示器页面，将屏幕亮度调整到30%")
                == .setBrightness(percent: 30)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "将屏幕亮度调回百分之五十（上下文：当前在系统设置显示器页面，亮度滑块已调至30%，需调回50%）")
                == .setBrightness(percent: 50)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "将屏幕亮度滑块从当前位置向右拖动至50%位置（上下文：当前在系统设置显示器页面，亮度滑块当前在30%位置，需调至50%）")
                == .setBrightness(percent: 50)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "把屏幕亮度调暗一点")
                == .adjustBrightness(deltaPercent: -14)
        )
        #expect(
            NativeSystemControlPipeline.parseIntent(from: "现在亮度是多少")
                == .queryBrightness
        )
        // 百分比数值设定进入通用链路时也必须走 valueReadback 核验，杜绝没调成却报完成。
        #expect(TaskExecutionSpec.resolve(for: "把屏幕亮度调到90%").stopCondition == .valueReadback(expectedValue: "90"))
        // 教学演示与否定语境不得被原生直控抢占。
        #expect(NativeSystemControlPipeline.parseIntent(from: "教我怎么调整屏幕亮度") == nil)
        #expect(NativeSystemControlPipeline.parseIntent(from: "别关闭浏览器") == nil)
    }

    @Test func webSearchAnswerMatchesQuestionQueriesAndSkipsNotesWrite() {
        let q = WebSearchAnswerPipeline.extractSearchQuestion(from: "搜索面壁智能的开源模型有哪些")
        #expect(q == "面壁智能的开源模型有哪些")

        #expect(WebSearchAnswerPipeline.extractSearchQuestion(from: "搜索面壁智能开源模型并整理写到备忘录") == nil)
        #expect(WebSearchAnswerPipeline.extractSearchQuestion(from: "帮我点击搜索按钮") == nil)
    }

    @Test func plannerUsesLowEffortToAvoidEightSecondTimeout() {
        let builder = PlannerPromptBuilder()
        let req = builder.makeRequest(
            transcript: MiniCPMDesktopTools.addressedTranscript(request: "帮我调整一下系统深色模式配置", locale: "zh-CN"),
            snapshot: AccessibilitySnapshot(
                app: AppRef(bundleID: "com.apple.systempreferences", name: "System Settings", pid: 1),
                elements: [],
                capturedAt: Date()
            ),
            canTurnThinkingOff: true
        )
        #expect(req.thinking == nil)
        #expect(req.reasoningEffort == "low")
    }
}
