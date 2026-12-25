import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveRuntime
@testable import CPMDiveMac

@Suite("Sky-style selection context and answer insertion")
@MainActor
struct SkyWorkflowTests {
    @Test func attachesSelectionForPlannerRequestsButLeavesFastPathUntouched() {
        let fastPath = FastPathEngine(config: .default)
        let now = Date(timeIntervalSince1970: 100)

        let rewrite = Transcript(
            id: UUID(), text: "把这段话翻译成英文", isFinal: true, locale: "zh-CN",
            startedAt: now, updatedAt: now, providerID: "keyboard", origin: .shortcut
        )
        let enriched = InvokedRouter.attachingSelectionIfNeeded(
            rewrite, fastPath: fastPath, sessionOpen: true, snapshot: nil,
            lastActionLine: nil, selectedText: "今天下午三点开会"
        )
        #expect(enriched.text.contains("[当前选中文本]"))
        #expect(enriched.text.contains("今天下午三点开会"))

        let local = Transcript(
            id: UUID(), text: "打开WPS", isFinal: true, locale: "zh-CN",
            startedAt: now, updatedAt: now, providerID: "keyboard", origin: .shortcut
        )
        let untouched = InvokedRouter.attachingSelectionIfNeeded(
            local, fastPath: fastPath, sessionOpen: true, snapshot: nil,
            lastActionLine: nil, selectedText: "无关的选中文字"
        )
        #expect(untouched.text == "打开WPS")
    }

    @Test func answerCardTriggersInsertCallbackAndHasChineseStrings() async {
        var inserted: String?
        let overlay = NotchOverlay(reduceMotion: { true })
        overlay.onInsertAnswer = { inserted = $0 }

        await overlay.showAnswer("润色后的最终文案", isComplete: true)
        #expect(overlay.currentAnswerText == "润色后的最终文案")
        overlay.insertAnswer()
        #expect(inserted == "润色后的最终文案")

        #expect(AnswerStrings.copyHint(preferredLanguages: ["zh-Hans-CN"]).contains("插入"))
        #expect(AnswerStrings.inserted(preferredLanguages: ["zh-Hans-CN"]) == "已插入")
    }

    @Test func directTextWriterUsesChinesePromptForChineseLocale() {
        let request = DirectTextWriter.request(instruction: "写一段简短的会议纪要", locale: "zh-CN", hasTitle: true)
        guard case let .text(system)? = request.messages.first?.content.first else {
            Issue.record("expected system text message")
            return
        }
        #expect(system.contains("简体中文"))
        #expect(system.contains("不要重复标题"))
    }
}
