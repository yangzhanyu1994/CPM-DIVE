import AppKit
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

    @Test func notesWriteDeltaRejectsTruncatedWriteSwitchedNoteAndProtectsModifiedClipboard() {
        // 回归 03a & 第三轮 03：3,000 字少写 750 字（实写 2,250 字）与只写 200 字都必须拒绝。
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 100, afterLength: 100, expectedTextLength: 3_000))
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 100, afterLength: 300, expectedTextLength: 3_000))
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 0, afterLength: 2_250, expectedTextLength: 3_000))
        #expect(WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 0, afterLength: 2_900, expectedTextLength: 3_000))
        #expect(WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 0, afterLength: 12, expectedTextLength: 12))
        #expect(!WebResearchToNotesPipeline.verifyNotesWriteDelta(beforeLength: 0, afterLength: 5, expectedTextLength: 12))

        // 第三轮 P1·03：新建前已有旧笔记，新建失败后仍停在旧非空笔记（或未聚焦）→ 必须返回 false（发送 0 次粘贴）。
        let existingOldNote = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "旧工作笔记", elementHash: 111, textLength: 120, prefixSnippet: "旧内容", fullText: "旧内容，绝对不能覆盖", isFocused: true
        )
        #expect(!WebResearchToNotesPipeline.verifyCreatedNewNote(before: existingOldNote, after: existingOldNote))
        let unfocusedBlank = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "新建备忘录", elementHash: 222, textLength: 0, prefixSnippet: "", fullText: "", isFocused: false
        )
        #expect(!WebResearchToNotesPipeline.verifyCreatedNewNote(before: existingOldNote, after: unfocusedBlank))
        let focusedBlank = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "新建备忘录", elementHash: 222, textLength: 0, prefixSnippet: "", fullText: "", isFocused: true
        )
        #expect(WebResearchToNotesPipeline.verifyCreatedNewNote(before: existingOldNote, after: focusedBlank))

        // 第三轮 P1·03：粘贴后换到另一条长笔记、少 750 字、等长错误内容都不能报成功；允许首行导致标题变化。
        let expectedLong = "Aqara 绿米产品全景整理\n" + String(repeating: "智能门锁D200i 网关M3 传感器FP2 ", count: 140) + "\n整理完毕尾标_END"
        let switchedOtherLongNote = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "另一条长笔记", elementHash: 999, textLength: expectedLong.count, prefixSnippet: "别的内容", fullText: expectedLong, isFocused: true
        )
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(expectedText: expectedLong, beforeIdentity: focusedBlank, afterIdentity: switchedOtherLongNote))

        let equalLengthWrongContent = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "新建备忘录", elementHash: 222, textLength: expectedLong.count, prefixSnippet: "完全错误", fullText: String(repeating: "错", count: expectedLong.count), isFocused: true
        )
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(expectedText: expectedLong, beforeIdentity: focusedBlank, afterIdentity: equalLengthWrongContent))

        let truncatedBy750 = String(expectedLong.prefix(max(0, expectedLong.count - 750)))
        let truncatedAfter = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "Aqara 绿米产品全景整理", elementHash: 222, textLength: truncatedBy750.count, prefixSnippet: "Aqara", fullText: truncatedBy750, isFocused: true
        )
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(expectedText: expectedLong, beforeIdentity: focusedBlank, afterIdentity: truncatedAfter))

        let validAfterWithTitleChange = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "Aqara 绿米产品全景整理", elementHash: 222, textLength: expectedLong.count, prefixSnippet: "Aqara", fullText: expectedLong, isFocused: true
        )
        #expect(WebResearchToNotesPipeline.verifyPastedNoteContent(expectedText: expectedLong, beforeIdentity: focusedBlank, afterIdentity: validAfterWithTitleChange))

        // 第二轮 03：同一应用内切换到另一条笔记或另一窗口时，目标身份不匹配，绝不得粘贴。
        let noteA = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "新建备忘录", elementHash: 111, textLength: 0, prefixSnippet: ""
        )
        let noteB = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 123, windowTitle: "工作周报", elementHash: 222, textLength: 85, prefixSnippet: "本周工作进度"
        )
        #expect(WebResearchToNotesPipeline.matchesSameNotesTarget(expected: noteA, current: noteA))
        #expect(!WebResearchToNotesPipeline.matchesSameNotesTarget(expected: noteA, current: noteB))

        // 回归 03b：用户中途复制了新内容（changeCount 变化）时，绝不覆盖用户新剪贴板。
        #expect(WebResearchToNotesPipeline.shouldRestoreClipboard(currentChangeCount: 42, expectedPasteChangeCount: 42))
        #expect(!WebResearchToNotesPipeline.shouldRestoreClipboard(currentChangeCount: 43, expectedPasteChangeCount: 42))
    }

    @MainActor
    @Test func losslessClipboardSnapshotPreservesEmptyAndImageDataAndDirectInsertHandlesEqualLengthReplace() {
        // 第三轮 P2·03：原剪贴板为空或为图片（PNG 二进制）时，无损快照必须完整还原不丢失。
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. 空剪贴板场景：写临时文本后还原为空。
        pb.clearContents()
        let emptySnap = AXTextInserter.ClipboardSnapshot.capture(from: pb)
        pb.clearContents()
        pb.setString("temporary", forType: .string)
        emptySnap.restore(to: pb)
        #expect((pb.pasteboardItems ?? []).isEmpty)

        // 2. 图片（PNG）剪贴板场景：写临时文本后还原图片字节。
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        pb.clearContents()
        let imgItem = NSPasteboardItem()
        imgItem.setData(fakePNG, forType: .png)
        pb.writeObjects([imgItem])
        let imgSnap = AXTextInserter.ClipboardSnapshot.capture(from: pb)
        pb.clearContents()
        pb.setString("temporary", forType: .string)
        imgSnap.restore(to: pb)
        #expect(pb.data(forType: .png) == fakePNG)

        // 3. 直接写入等长替换（"abc" -> "xyz"）不得误报失败；无变化判失败。
        #expect(AXTextInserter.verifyDirectValueChange(before: "abc", after: "xyz", insertedText: "xyz") == .inserted)
        #expect(AXTextInserter.verifyDirectValueChange(before: "abc", after: "abc", insertedText: "xyz") == .failed)
    }
}
