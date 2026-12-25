import Foundation
import Testing
@testable import CPMDiveMac

struct WebResearchToNotesPipelineTests {
    @Test func matchesWebResearchAndNotesRequestsWhileBlockingSensitiveOrNegative() {
        #expect(WebResearchToNotesPipeline.matches("去Aqara官网产品里看下都有什么产品整理到备忘录"))
        #expect(WebResearchToNotesPipeline.matches("整理整篇网页内容写进备忘录"))
        #expect(WebResearchToNotesPipeline.matches("总结一下这个官网的信息放到笔记里"))
        #expect(WebResearchToNotesPipeline.matches("Summarize this webpage products into Notes"))

        #expect(!WebResearchToNotesPipeline.matches("打开备忘录"))
        #expect(!WebResearchToNotesPipeline.matches("删除这条备忘录"))
        #expect(!WebResearchToNotesPipeline.matches("不要整理到备忘录"))
        #expect(!WebResearchToNotesPipeline.matches("帮我一直玩2048直到游戏结束"))
        #expect(!WebResearchToNotesPipeline.matches("把网页产品下单付款放到备忘录"))
    }

    @Test func detectsWhetherBrowserNeedsNavigationFirst() {
        let gamePage = PageContentSnapshot(
            app: "Google Chrome",
            title: "2048 Game",
            url: "https://play2048.co/",
            text: String(repeating: "2048 ", count: 40)
        )
        #expect(WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "去Aqara官网产品里看下都有什么产品整理到备忘录",
            currentPage: gamePage
        ))

        let aqaraPage = PageContentSnapshot(
            app: "Google Chrome",
            title: "Aqara 绿米产品中心",
            url: "https://www.aqara.cn/cn/products.html",
            text: String(repeating: "智能门锁 网关 传感器 ", count: 20)
        )
        #expect(!WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "去Aqara官网产品里看下都有什么产品整理到备忘录",
            currentPage: aqaraPage
        ))

        // 未点名特定品牌时，直接整理当前正在看的网页，无需先导航。
        #expect(!WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "整理整篇网页内容写进备忘录",
            currentPage: aqaraPage
        ))
        #expect(WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "整理整篇网页内容写进备忘录",
            currentPage: nil
        ))
    }

    @Test func extractsNavigationSubGoalAndMergesPageTextsWithoutDuplicates() {
        let nav = WebResearchToNotesPipeline.navigationSubRequest(from: "去Aqara官网产品里看下都有什么产品整理到备忘录")
        #expect(nav.contains("Aqara"))
        #expect(!nav.contains("备忘录"))

        let ax = "智能门锁\nAqara D200i\n网关 M3"
        let html = "智能门锁\nAqara D200i\n人体存在传感器 FP2\n智能窗帘电机 C3"
        let merged = WebResearchToNotesPipeline.mergePageTexts(axText: ax, htmlText: html, maxCharacters: 500)
        #expect(merged.contains("Aqara D200i"))
        #expect(merged.contains("网关 M3"))
        #expect(merged.contains("人体存在传感器 FP2"))
        #expect(merged.components(separatedBy: "Aqara D200i").count == 2)
    }

    @Test func notesWriteDeltaRejectsUnchangedExistingNoteAndProtectsModifiedClipboard() {
        // 回归 03a：原笔记已有 100 字，计划粘贴 3,000 字却毫无变化时，绝不能按原有长度误判成功。
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 100, afterLength: 100, expectedTextLength: 3_000))
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 100, afterLength: 150, expectedTextLength: 3_000))
        #expect(WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 100, afterLength: 3_100, expectedTextLength: 3_000))
        #expect(WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 0, afterLength: 12, expectedTextLength: 12))
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 0, afterLength: 5, expectedTextLength: 12))

        // 回归 03b：用户中途复制了新内容（changeCount 变化）时，绝不覆盖用户新剪贴板。
        #expect(WebResearchToNotesPipeline.shouldRestoreClipboard(currentChangeCount: 42, expectedPasteChangeCount: 42))
        #expect(!WebResearchToNotesPipeline.shouldRestoreClipboard(currentChangeCount: 43, expectedPasteChangeCount: 42))
    }
}
