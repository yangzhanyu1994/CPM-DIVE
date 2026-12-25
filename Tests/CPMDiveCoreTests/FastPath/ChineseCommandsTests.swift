import Foundation
import Testing
@testable import CPMDiveCore

struct ChineseCommandsTests {
    func decision(_ phrase: String) -> FastPathDecision {
        var config = FastPathConfig.default
        config.appAliases["计算器"] = "com.apple.calculator"
        config.appAliases["example"] = "example.app"
        let now = Date(timeIntervalSince1970: 100)
        let transcript = Transcript(id: UUID(), text: phrase, isFinal: true, locale: "zh-CN",
                                    startedAt: now, updatedAt: now, providerID: "keyboard")
        return FastPathEngine(config: config).evaluate(transcript: transcript, sessionOpen: true,
                                                       snapshot: nil, lastActionLine: nil)
    }

    @Test func chineseCommands() {
        for phrase in ["打开计算器", "请帮我打开计算器。", "启动 计算器"] {
            #expect(decision(phrase).actions == [.openApplication(name: "com.apple.calculator")])
        }
        #expect(decision("请打开 Example").actions == [.openApplication(name: "example.app")])
        #expect(decision("帮我打开谷歌浏览器").actions == [.openApplication(name: "Google Chrome")])
        #expect(decision("打开谷歌浏览器").actions == [.openApplication(name: "Google Chrome")])
        #expect(decision("打开系统设置").actions == [.openApplication(name: "System Settings")])
        #expect(decision("打开笔记").actions == [.openApplication(name: "Notes")])
        #expect(decision("打开WPS").actions == [.openApplication(name: "com.kingsoft.wpsoffice.mac.global")])
        #expect(decision("打开反重力").actions == [.openApplication(name: "com.google.antigravity")])
        #expect(decision("打开Anti-Gravity").actions == [.openApplication(name: "com.google.antigravity")])
        #expect(decision("切换到微信").actions == [.openApplication(name: "WeChat")])
        #expect(decision("打开终端").actions == [.openApplication(name: "Terminal")])
        #expect(decision("别打开谷歌浏览器").actions.isEmpty)
        #expect(decision("停一下").stop)
        #expect(decision("帮我刷新页面").actions == [.press(try! KeyCombo(key: "r", modifiers: [.command]))])
        #expect(decision("关闭当前标签页").actions == [.press(try! KeyCombo(key: "w", modifiers: [.command]))])
        let quitKey = try! KeyCombo(key: "q", modifiers: [.command])
        #expect(decision("关闭浏览器").actions == [.openApplication(name: "Google Chrome"), .press(quitKey)])
        #expect(decision("关闭谷歌浏览器").actions == [.openApplication(name: "Google Chrome"), .press(quitKey)])
        #expect(decision("退出WPS").actions == [.openApplication(name: "com.kingsoft.wpsoffice.mac.global"), .press(quitKey)])
        #expect(decision("别关闭浏览器").actions.isEmpty)
        #expect(decision("新建笔记").actions == [.press(try! KeyCombo(key: "n", modifiers: [.command]))])
        #expect(decision("新建表格").actions == [.press(try! KeyCombo(key: "n", modifiers: [.command]))])
        #expect(decision("最小化窗口").actions == [.press(try! KeyCombo(key: "m", modifiers: [.command]))])
        #expect(decision("进入全屏").actions == [.press(try! KeyCombo(key: "f", modifiers: [.control, .command]))])
        #expect(decision("向下滚动").actions == [.scroll(target: .focused, dx: 0, dy: -420)])
        #expect(decision("按左方向键").actions == [.press(try! KeyCombo(key: "left", modifiers: []))])
        #expect(decision("按下方向键").actions == [.press(try! KeyCombo(key: "down", modifiers: []))])
        #expect(decision("按一下下方向键").actions == [.press(try! KeyCombo(key: "down", modifiers: []))])
        #expect(decision("按向左方向键").actions == [.press(try! KeyCombo(key: "left", modifiers: []))])
        #expect(decision("按右箭头").actions == [.press(try! KeyCombo(key: "right", modifiers: []))])
        #expect(decision("向上移动").actions == [.press(try! KeyCombo(key: "up", modifiers: []))])
        #expect(decision("往右滑").actions == [.press(try! KeyCombo(key: "right", modifiers: []))])
        #expect(decision("按回车").actions == [.press(try! KeyCombo(key: "return", modifiers: []))])
        #expect(decision("按空格").actions == [.press(try! KeyCombo(key: "space", modifiers: []))])
        #expect(decision("别按左方向键").actions.isEmpty)
        #expect(decision("别按一下下方向键").actions.isEmpty)
        #expect(decision("按左方向键再付款").actions.isEmpty)
        #expect(decision("不要按回车").actions.isEmpty)
        let expectedDesktop: [Action] = [.openApplication(name: "dev.versailles.action.show-desktop")]
        #expect(decision("返回Mac桌面").actions == expectedDesktop)
        #expect(decision("帮我回到桌面").actions == expectedDesktop)
        #expect(decision("现在返回到桌面吧").actions == expectedDesktop)
        #expect(decision("show desktop").actions == expectedDesktop)
        for phrase in ["别打开计算器", "不要打开计算器", "打开计算器再付款", "输入停一下", "他说打开计算器",
                       "别关闭标签页", "不要复制", "输入刷新", "他说关闭窗口", "关闭标签页再付款",
                       "别返回桌面", "不要回到桌面"] {
            #expect(decision(phrase).actions.isEmpty)
            #expect(!decision(phrase).stop)
        }
        // Open follow-up window accepts Chinese requests and rejects brief small talk.
        #expect(OpenMicrophoneFilter.isForTheAssistant("打开WPS", route: .local))
        #expect(OpenMicrophoneFilter.isForTheAssistant("帮我润色一下这段话", route: .ignore))
        #expect(OpenMicrophoneFilter.isForTheAssistant("翻译成英文", route: .ignore))
        #expect(OpenMicrophoneFilter.isForTheAssistant("把上面那段内容整理成列表", route: .ignore))
        #expect(OpenMicrophoneFilter.isForTheAssistant("这里为什么打不开？", route: .ignore))
        #expect(!OpenMicrophoneFilter.isForTheAssistant("好的", route: .ignore))
        #expect(!OpenMicrophoneFilter.isForTheAssistant("今天天气真不错", route: .ignore))

        // Chinese web search & open shortcuts.
        #expect(decision("打开B站").actions == [.openURL(URL(string: "https://www.bilibili.com")!)])
        #expect(decision("打开知乎").actions == [.openURL(URL(string: "https://www.zhihu.com")!)])
        if case let .openURL(url)? = decision("百度一下 Swift 并发").actions.first {
            #expect(url.host == "www.baidu.com")
        } else {
            Issue.record("expected Baidu search URL")
        }
        if case let .openURL(url)? = decision("在知乎搜 人工智能").actions.first {
            #expect(url.host == "www.zhihu.com")
        } else {
            Issue.record("expected Zhihu search URL")
        }
        #expect(decision("别打开B站").actions.isEmpty)

        // Chinese voice confirmation approval and rejection.
        let highDelete = SafetyEvaluation(
            verdict: .confirm, risk: .high, reasons: [.permanentDelete], summary: "确认删除",
            requiresPhysicalConfirmation: false, voiceConfirmationAllowed: true, sessionRememberAllowed: false
        )
        #expect(ConfirmationResponseEvaluator.isApprovalText("确认删除", evaluation: highDelete, expectedTerms: ["apagar"]))
        #expect(!ConfirmationResponseEvaluator.isApprovalText("好的", evaluation: highDelete, expectedTerms: ["apagar"]))
        #expect(ConfirmationResponseEvaluator.isRejectionText("取消"))
        #expect(ConfirmationResponseEvaluator.isRejectionText("不要删除"))

        // 兼容模型可能输出的 right-click / double-click 简写，避免触发 unreadable step。
        #expect(Action(line: "right-click @e25") == .click(target: .element(ElementID(rawValue: "e25")), button: .right, count: 1))
        #expect(Action(line: "double-click @e25") == .click(target: .element(ElementID(rawValue: "e25")), button: .left, count: 2))
    }
}
