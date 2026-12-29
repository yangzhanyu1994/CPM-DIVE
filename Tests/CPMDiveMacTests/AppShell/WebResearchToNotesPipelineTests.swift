import AppKit
import Foundation
import os
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime
@testable import CPMDiveMac

@Suite(.serialized)
struct WebResearchToNotesPipelineTests {
    @Test func scrollRevalidatesPageGeometryAndAuthorizationAfterPointerCallback() async {
        let page = PageContentSnapshot(app: "Browser", title: "A", text: "one", pageIdentity: "tab1")
        let other = PageContentSnapshot(app: "Browser", title: "A", text: "two", pageIdentity: "tab2")
        let point = CGPoint(x: 120, y: 210)
        let forbidden: @Sendable (CGPoint) -> Bool = { _ in
            Issue.record("Unexpected scroll event")
            return true
        }
        let cancelled = Task {
            await AXPageContentReader.performScrollStep(
                anchor: page, proposed: point,
                onScrollPoint: { _ in withUnsafeCurrentTask { task in task?.cancel() } },
                isAuthorized: nil, resolve: { (page, point) }, post: forbidden
            )
        }
        #expect(await cancelled.value == false)
        let switched = await AXPageContentReader.performScrollStep(
            anchor: page, proposed: point, onScrollPoint: { _ in await Task.yield() },
            isAuthorized: { true }, resolve: { (other, point) }, post: forbidden
        )
        let moved = await AXPageContentReader.performScrollStep(
            anchor: page, proposed: point, onScrollPoint: nil,
            isAuthorized: nil, resolve: { (page, .zero) }, post: forbidden
        )
        let revoked = await AXPageContentReader.performScrollStep(
            anchor: page, proposed: point, onScrollPoint: nil,
            isAuthorized: { false }, resolve: { (page, point) }, post: forbidden
        )
        #expect(!switched && !moved && !revoked)
        let valid = await AXPageContentReader.performScrollStep(
            anchor: page, proposed: point, onScrollPoint: nil,
            isAuthorized: { true }, resolve: { (page, point) }, post: { $0 == point }
        )
        #expect(valid)
    }

    @Test func midScrollTakeoverStopsRemainingScrollChunksAndUnauthorizedNotesWriteCancelsImmediately() async {
        let chunks: [(dx: Int32, dy: Int32)] = [(0, -120), (0, -120), (0, -120), (0, -120)]
        let lock = OSAllocatedUnfairLock(initialState: 0)
        let aborted = await AXPageContentReader.dispatchScrollChunks(
            chunks,
            delayMilliseconds: 1,
            stillAuthorized: { lock.withLock { $0 < 2 } },
            emit: { _, _ in
                lock.withLock { $0 += 1 }
                return true
            }
        )
        #expect(!aborted)
        #expect(lock.withLock { $0 } == 2)

        let notesResult = await WebResearchToNotesPipeline.writeToAppleNotes(
            "整理好的测试内容",
            isAuthorized: { false }
        )
        if case .cancelled = notesResult {
        } else {
            Issue.record("Expected .cancelled when isAuthorized returns false, got \(notesResult)")
        }

        // 已有可读空白新笔记（新建菜单置灰时）允许直接复用；非空旧笔记或不可读笔记绝不复用。
        let blankNote = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 100, windowTitle: "备忘录", elementHash: 1, textLength: 0,
            prefixSnippet: "", fullText: "  \n", isFocused: false, valueReadable: true
        )
        let nonEmptyNote = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 100, windowTitle: "备忘录", elementHash: 2, textLength: 5,
            prefixSnippet: "旧笔记正文", fullText: "旧笔记正文", isFocused: true, valueReadable: true
        )
        let unreadableNote = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 100, windowTitle: "备忘录", elementHash: 3, textLength: 0,
            prefixSnippet: "", fullText: "", isFocused: true, valueReadable: false
        )
        #expect(WebResearchToNotesPipeline.canReuseBlankExistingNote(before: blankNote))
        #expect(!WebResearchToNotesPipeline.canReuseBlankExistingNote(before: nonEmptyNote))
        #expect(!WebResearchToNotesPipeline.canReuseBlankExistingNote(before: unreadableNote))
        #expect(!WebResearchToNotesPipeline.canReuseBlankExistingNote(before: nil))

        // 三栏备忘录中优先挑选面积最大的正文编辑框，过滤搜索框/窄列表项。
        let bestIdx = WebResearchToNotesPipeline.bestNotesBodyCandidateIndex(frames: [
            CGRect(x: 10, y: 10, width: 120, height: 28),
            CGRect(x: 220, y: 80, width: 240, height: 120),
            CGRect(x: 480, y: 80, width: 680, height: 620),
        ])
        #expect(bestIdx == 2)
    }

    @Test func readingUsesClippedTextAndDiscardsStaleAnchor() async {
        let viewport = CGRect(x: -800, y: 100, width: 600, height: 500)
        let text = CGRect(x: -550, y: 90, width: 200, height: 30)
        let point = AXPageContentReader.readingPoint(textFrame: text, viewport: viewport)
        #expect(point == Point(x: -450, y: 110))
        let absent = AXPageContentReader.readingPoint(textFrame: text.offsetBy(dx: 0, dy: -90), viewport: viewport)
        #expect(absent == nil)
        let first = PageContentSnapshot(app: "Browser", title: "A", text: "one", visibleRegionCenter: point)
        let next = PageContentSnapshot(app: "Browser", title: "A", text: "two")
        let result = await AXPageContentReader.collectScrolledSnapshots(initial: first, maxScrollSteps: 1) { next }
        #expect(result?.text == "one\ntwo")
        #expect(result?.visibleRegionCenter == nil)
    }

    @Test func insertingRequiresSameFieldWindowAndSelectionUntilCommit() {
        func allowed(cancelled: Bool = false, app: Bool = true, window: Bool = true,
                     field: Bool = true, selection: Bool = true, secure: Bool = false) -> Bool {
            AXTextInserter.acceptsFocus(isCancelled: cancelled, sameApp: app, sameWindow: window,
                                        sameField: field, sameSelection: selection, secure: secure)
        }
        #expect(allowed())
        #expect(!allowed(cancelled: true))
        #expect(!allowed(app: false))
        #expect(!allowed(window: false))
        #expect(!allowed(field: false))
        #expect(!allowed(selection: false))
        #expect(!allowed(secure: true))
    }

    @MainActor @Test func rejectedWriteLeavesPrivatePasteboardUntouched() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        #expect(board.setString("old", forType: .string))
        let version = board.changeCount
        let result = AXTextInserter.ClipboardSnapshot.prepareTemporaryWrite("new", on: board, validate: { false })
        #expect(result == nil)
        #expect(board.changeCount == version)
        #expect(board.string(forType: .string) == "old")
    }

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
        // PR02 回归：单字“录”“记”不得将只读备忘录请求误判为写入；单次入口与实时入口路由完全一致。
        #expect(!WebResearchToNotesPipeline.matches("总结备忘录里的内容"))
        #expect(!WebResearchToNotesPipeline.matches("概括笔记里的重点内容"))
        #expect(DedicatedTaskRouter.classify(request: "总结备忘录里的内容", hasTextGenerator: true) == .desktop)
        #expect(DedicatedTaskRouter.classify(request: "向下滚动，直到看到退货政策", hasTextGenerator: true) == .desktop)
        #expect(DedicatedTaskRouter.classify(request: "将图片宽度改为 2048 像素", hasTextGenerator: true) == .desktop)
        #expect(DedicatedTaskRouter.classify(request: "整理整篇网页内容写进备忘录", hasTextGenerator: true) == .webResearch)
        #expect(DedicatedTaskRouter.classify(request: "把选中文本存入备忘录", hasTextGenerator: true) == .webResearch)
    }

    @Test func selectionToNotesUsesOnlySelectionAndNeverFallsBackToFullPage() async {
        // 02.3 回归：“把选中文本存入备忘录”来源只能是选区；无法读取就提示用户，绝不改用整页；读到选区则仅写一条。
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _v = 0
            var value: Int { lock.withLock { _v } }
            func inc() { lock.withLock { _v += 1 } }
        }
        final class UnusedGen: GeneratorProvider, @unchecked Sendable {
            let id = ProviderID(rawValue: "test-selection-gen")
            let kind = ProviderKind.generator
            let displayName = "UnusedGen"
            let capabilities: Set<Capability> = []
            let calls = Counter()
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                calls.inc()
                return AsyncThrowingStream { $0.finish() }
            }
        }
        let fullPage = PageContentSnapshot(
            app: "Google Chrome",
            title: "整页内容不应被使用",
            url: "https://example.org/full-page",
            text: "FULL_PAGE_MUST_NEVER_BE_USED " + String(repeating: "无关整页内容 ", count: 30)
        )
        let browserReads = Counter()
        let scrollReads = Counter()
        let htmlFetches = Counter()
        let writes = Counter()
        let gen = UnusedGen()

        // 场景 1：选区为空/不可读 -> 返回失败提示用户，0 次整页读取、0 次模型、0 次写入。
        let emptySelection = await WebResearchToNotesPipeline.run(
            request: "把选中文本存入备忘录",
            generator: gen,
            locale: "zh-CN",
            readSelectedText: { nil },
            readActiveBrowser: { browserReads.inc(); return fullPage },
            scrollCollectPage: { _ in scrollReads.inc(); return fullPage },
            fetchPublicWeb: { _ in htmlFetches.inc(); return fullPage },
            writeNotes: { _ in writes.inc(); return .written(actualChars: 10) }
        )
        #expect(emptySelection.status == .failed)
        #expect(
            emptySelection.message.contains("选中")
            || emptySelection.message.lowercased().contains("selected")
            || emptySelection.message.lowercased().contains("selecionado")
        )
        #expect(browserReads.value == 0)
        #expect(scrollReads.value == 0)
        #expect(htmlFetches.value == 0)
        #expect(gen.calls.value == 0)
        #expect(writes.value == 0)

        // 场景 2：选区可读 -> 仅写入选区内容一次，同样 0 次整页读取。
        final class WrittenBox: @unchecked Sendable {
            private let lock = NSLock()
            var texts: [String] = []
            func append(_ t: String) { lock.withLock { texts.append(t) } }
        }
        let writtenBox = WrittenBox()
        let okSelection = await WebResearchToNotesPipeline.run(
            request: "把选中文本存入备忘录",
            generator: gen,
            locale: "zh-CN",
            readSelectedText: { "退货期限为签收后 30 天内" },
            readActiveBrowser: { browserReads.inc(); return fullPage },
            scrollCollectPage: { _ in scrollReads.inc(); return fullPage },
            fetchPublicWeb: { _ in htmlFetches.inc(); return fullPage },
            writeNotes: { text in
                writes.inc()
                writtenBox.append(text)
                return .written(actualChars: text.count)
            }
        )
        #expect(okSelection.status == .succeeded)
        #expect(browserReads.value == 0)
        #expect(scrollReads.value == 0)
        #expect(htmlFetches.value == 0)
        #expect(writes.value == 1)
        #expect(writtenBox.texts == ["退货期限为签收后 30 天内"])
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

        // 第四轮 P2·06：结合原选区和完整预期文本比对，拒绝仅前 24 字匹配但中段截断或重复粘贴。
        let longInsert = "Aqara 智能门锁 D200i 人脸识别全自动推拉锁支持 Apple HomeKit 与 Matter 协议"
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "前缀 [占位符] 后缀",
            selectedText: "[占位符]",
            after: "前缀 \(longInsert) 后缀",
            insertedText: longInsert
        ) == .inserted)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "前缀 [占位符] 后缀",
            selectedText: "[占位符]",
            after: "前缀 \(String(longInsert.prefix(24))) 后缀",
            insertedText: longInsert
        ) == .unverified)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "前缀 [占位符] 后缀",
            selectedText: "[占位符]",
            after: "前缀 \(longInsert)\(longInsert) 后缀",
            insertedText: longInsert
        ) == .unverified)
        #expect(AXTextInserter.ClipboardSnapshot(items: [], isComplete: false).isComplete == false)
    }

    @Test func pasteGuardBlocksUnfocusedUnreadableValueAndCancellation() {
        // 第四轮 P1·02：模拟初始聚焦后失焦、AXValue 不可读、点击停止（取消）三个场景，断言粘贴事件数严格为 0。
        let target = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 555, windowTitle: "新建备忘录", elementHash: 0xAA01, textLength: 0, prefixSnippet: "", fullText: "", isFocused: true, valueReadable: true
        )

        var pasteEvents = 0
        func tryPaste(
            isCancelled: Bool,
            current: WebResearchToNotesPipeline.NotesBodyIdentity?,
            actualFocusedHash: UInt?
        ) {
            if WebResearchToNotesPipeline.canSendPasteToNotes(
                isCancelled: isCancelled,
                expectedPID: 555,
                frontPID: 555,
                expectedChangeCount: 10,
                currentChangeCount: 10,
                expectedTarget: target,
                currentIdentity: current,
                actualFocusedElementHash: actualFocusedHash
            ) {
                pasteEvents += 1
            }
        }

        // 1. 初始聚焦随后失焦（例如同一窗口内切到搜索框，正文哈希与内容未变但 isFocused=false 或系统焦点为搜索框哈希）。
        let unfocusedBody = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 555, windowTitle: "新建备忘录", elementHash: 0xAA01, textLength: 0, prefixSnippet: "", fullText: "", isFocused: false, valueReadable: true
        )
        tryPaste(isCancelled: false, current: unfocusedBody, actualFocusedHash: 0xBB99)
        tryPaste(isCancelled: false, current: target, actualFocusedHash: 0xBB99)

        // 2. AXValue 不可读：不能把读取失败伪装成空白新笔记，也不能允许粘贴。
        let unreadableBody = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 555, windowTitle: "新建备忘录", elementHash: 0xAA01, textLength: 0, prefixSnippet: "", fullText: "", isFocused: true, valueReadable: false
        )
        #expect(!WebResearchToNotesPipeline.verifyCreatedNewNote(before: nil, after: unreadableBody))
        #expect(!WebResearchToNotesPipeline.verifyCreatedNewNote(before: unreadableBody, after: target))
        tryPaste(isCancelled: false, current: unreadableBody, actualFocusedHash: 0xAA01)

        // 3. 点击停止触发取消：即使焦点仍在目标正文上也不得发送粘贴。
        tryPaste(isCancelled: true, current: target, actualFocusedHash: 0xAA01)

        #expect(pasteEvents == 0)

        // 全部条件满足时允许发送 1 次粘贴。
        tryPaste(isCancelled: false, current: target, actualFocusedHash: 0xAA01)
        #expect(pasteEvents == 1)
    }

    @Test func pastedContentVerificationRejectsMidBodyReplacementDeletionAndDuplicatePaste() {
        // 第四轮 P2·06：针对空白新笔记，独立覆盖报告中指出的全部三例中段篡改/删除/重复粘贴场景，必须全部拒绝！
        let head = String(repeating: "首", count: 32)
        let tail = String(repeating: "尾", count: 32)
        let middle = String(repeating: "正", count: 2_936)
        let expected3000 = head + middle + tail
        let blankBefore = WebResearchToNotesPipeline.NotesBodyIdentity(
            pid: 777, windowTitle: "新建备忘录", elementHash: 0xCC01, textLength: 0, prefixSnippet: "", fullText: "", isFocused: true, valueReadable: true
        )

        // 1. 保留首尾各 32 字，中间 2,936 字全部替换 -> 必须拒绝。
        let midReplaced = head + String(repeating: "错", count: 2_936) + tail
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(
            expectedText: expected3000,
            beforeIdentity: blankBefore,
            afterIdentity: .init(pid: 777, windowTitle: "标题", elementHash: 0xCC01, textLength: midReplaced.count, prefixSnippet: head, fullText: midReplaced, isFocused: true, valueReadable: true)
        ))

        // 2. 从中间删除 150 字，保留 2,850 字 -> 必须拒绝。
        let midDeleted = head + String(repeating: "正", count: 2_786) + tail
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(
            expectedText: expected3000,
            beforeIdentity: blankBefore,
            afterIdentity: .init(pid: 777, windowTitle: "标题", elementHash: 0xCC01, textLength: midDeleted.count, prefixSnippet: head, fullText: midDeleted, isFocused: true, valueReadable: true)
        ))

        // 3. 完整重复粘贴两次得到 6,000 字 -> 必须拒绝。
        let duplicated6000 = expected3000 + "\n" + expected3000
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(
            expectedText: expected3000,
            beforeIdentity: blankBefore,
            afterIdentity: .init(pid: 777, windowTitle: "标题", elementHash: 0xCC01, textLength: duplicated6000.count, prefixSnippet: head, fullText: duplicated6000, isFocused: true, valueReadable: true)
        ))

        // 4. AXValue 不可读 -> 必须拒绝。
        #expect(!WebResearchToNotesPipeline.verifyPastedNoteContent(
            expectedText: expected3000,
            beforeIdentity: blankBefore,
            afterIdentity: .init(pid: 777, windowTitle: "标题", elementHash: 0xCC01, textLength: expected3000.count, prefixSnippet: head, fullText: expected3000, isFocused: true, valueReadable: false)
        ))

        // 5. 规范化全文严格一致（允许换行符规范化）-> 通过。
        #expect(WebResearchToNotesPipeline.verifyPastedNoteContent(
            expectedText: expected3000,
            beforeIdentity: blankBefore,
            afterIdentity: .init(pid: 777, windowTitle: "标题", elementHash: 0xCC01, textLength: expected3000.count, prefixSnippet: head, fullText: expected3000, isFocused: true, valueReadable: true)
        ))
    }

    @Test func navigationFailureTimeoutAndWrongLandingAbortWithoutCallingModelOrNotes() async {
        // 第四轮 P1·03：用无关页面模拟导航失败、超时、取消和错误跳转，断言模型请求与笔记写入均为 0；
        // 同时保留“整理当前页”无需指定站点的正常直通路径。
        final class CountingGenerator: GeneratorProvider, @unchecked Sendable {
            let id = ProviderID(rawValue: "test-counting")
            let kind = ProviderKind.generator
            let displayName = "Counting"
            let capabilities: Set<Capability> = []
            private let lock = NSLock()
            private var _calls = 0
            var calls: Int { lock.withLock { _calls } }
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                lock.withLock { _calls += 1 }
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta("整理结果：测试产品清单详情内容"))
                    continuation.yield(.finished(GenerationUsage(model: "test", total: .zero)))
                    continuation.finish()
                }
            }
        }
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            var value: Int { lock.withLock { _value } }
            func increment() { lock.withLock { _value += 1 } }
        }

        let unrelatedPage = PageContentSnapshot(
            app: "Google Chrome",
            title: "2048 Classic Game",
            url: "https://play2048.co/",
            text: String(repeating: "2048 game board score high score ", count: 15)
        )
        let generator = CountingGenerator()
        let writeCount = Counter()

        // 1. 导航失败 -> 0 模型请求、0 笔记写入。
        let failOutcome = await WebResearchToNotesPipeline.run(
            request: "去Aqara官网看看产品整理到备忘录（场景1）",
            generator: generator,
            locale: "zh-CN",
            navigateToTargetPage: { _ in .failed("页面打开失败") },
            readActiveBrowser: { unrelatedPage },
            writeNotes: { _ in writeCount.increment(); return .written(actualChars: 20) }
        )
        #expect(failOutcome.status == .failed)

        // 2. 导航超时 -> 0 模型请求、0 笔记写入。
        let timeoutOutcome = await WebResearchToNotesPipeline.run(
            request: "去Aqara官网看看产品整理到备忘录（场景2）",
            generator: generator,
            locale: "zh-CN",
            navigateToTargetPage: { _ in .timedOut },
            readActiveBrowser: { unrelatedPage },
            writeNotes: { _ in writeCount.increment(); return .written(actualChars: 20) }
        )
        #expect(timeoutOutcome.status == .failed)

        // 3. 导航取消 -> 0 模型请求、0 笔记写入。
        let cancelOutcome = await WebResearchToNotesPipeline.run(
            request: "去Aqara官网看看产品整理到备忘录（场景3）",
            generator: generator,
            locale: "zh-CN",
            navigateToTargetPage: { _ in .cancelled },
            readActiveBrowser: { unrelatedPage },
            writeNotes: { _ in writeCount.increment(); return .written(actualChars: 20) }
        )
        #expect(cancelOutcome.status == .cancelled)

        // 4. 导航返回成功但实际错误跳转到另一个无关站点 -> 二次来源校验拦下，0 模型请求、0 笔记写入。
        let wrongLanding = PageContentSnapshot(
            app: "Google Chrome",
            title: "Weather Forecast",
            url: "https://weather.example.com/",
            text: String(repeating: "sunny rainy forecast temperature ", count: 15)
        )
        let readCalls = Counter()
        let wrongOutcome = await WebResearchToNotesPipeline.run(
            request: "去Aqara官网看看产品整理到备忘录（场景4）",
            generator: generator,
            locale: "zh-CN",
            navigateToTargetPage: { _ in .succeeded },
            readActiveBrowser: {
                readCalls.increment()
                return readCalls.value == 1 ? unrelatedPage : wrongLanding
            },
            writeNotes: { _ in writeCount.increment(); return .written(actualChars: 20) }
        )
        #expect(wrongOutcome.status == .failed)

        #expect(generator.calls == 0)
        #expect(writeCount.value == 0)

        // 5. 保留“整理当前页”无需指定站点的正常路径 -> 直接采集、调用 1 次模型、写入 1 次备忘录。
        let currentPageOutcome = await WebResearchToNotesPipeline.run(
            request: "整理当前网页正文内容写进备忘录",
            generator: generator,
            locale: "zh-CN",
            navigateToTargetPage: { _ in Issue.record("Should not navigate for current page request"); return .failed("unexpected") },
            readActiveBrowser: { unrelatedPage },
            writeNotes: { text in writeCount.increment(); return .written(actualChars: text.count) }
        )
        #expect(currentPageOutcome.status == .succeeded)
        #expect(generator.calls == 1)
        #expect(writeCount.value == 1)
    }

    @Test func scrollTabSwitchAndCrossOriginRedirectNeverLeakIntoModelOrNotes() async {
        // 第五轮 P1·01：同一浏览器进程内滚动采集时从页面 A 切换到页面 B（含唯一标记文本），
        // 断言 B 的内容绝不进入模型输入、不写笔记；另测补采重定向到第三方站点时不合并异源正文。
        final class CapturingGenerator: GeneratorProvider, @unchecked Sendable {
            let id = ProviderID(rawValue: "test-capturing")
            let kind = ProviderKind.generator
            let displayName = "Capturing"
            let capabilities: Set<Capability> = []
            private let lock = NSLock()
            private var _prompts: [String] = []
            var prompts: [String] { lock.withLock { _prompts } }
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let joined = request.messages.flatMap(\.content).compactMap { part -> String? in
                    if case let .text(t) = part { return t }
                    return nil
                }.joined(separator: "\n")
                lock.withLock { _prompts.append(joined) }
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta("Aqara 整理完成测试笔记"))
                    continuation.yield(.finished(GenerationUsage(model: "test", total: .zero)))
                    continuation.finish()
                }
            }
        }
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _v = 0
            var value: Int { lock.withLock { _v } }
            func inc() { lock.withLock { _v += 1 } }
        }

        let pageA = PageContentSnapshot(
            app: "Google Chrome",
            title: "Aqara 产品中心",
            url: "https://www.aqara.cn/cn/products.html",
            text: String(repeating: "Aqara 智能门锁 D200i 网关 M3 ", count: 10),
            pageIdentity: "pid:900#win:1#doc:100#url:https://www.aqara.cn/cn/products.html"
        )
        let pageB = PageContentSnapshot(
            app: "Google Chrome",
            title: "内部财务报表",
            url: "https://intra.company.example/finance",
            text: "SECRET_WORK_TAB_B_ONLY 机密财务数据 999999",
            pageIdentity: "pid:900#win:1#doc:200#url:https://intra.company.example/finance"
        )

        let gen1 = CapturingGenerator()
        let writeCount1 = Counter()
        let tabSwitchOutcome = await WebResearchToNotesPipeline.run(
            request: "去Aqara官网整理产品列表写进备忘录（切标签页测试）",
            generator: gen1,
            locale: "zh-CN",
            readActiveBrowser: { pageA },
            scrollCollectPage: { initial in
                await AXPageContentReader.collectScrolledSnapshots(initial: initial, maxScrollSteps: 2) {
                    // 滚动第一步后同一浏览器进程切到标签页 B
                    pageB
                }
            },
            writeNotes: { _ in writeCount1.inc(); return .written(actualChars: 10) }
        )
        #expect(tabSwitchOutcome.status == .unverified)
        #expect(gen1.prompts.isEmpty)
        #expect(writeCount1.value == 0)

        // 场景 2：页面 A 采集正常，但公开网页补采重定向到第三方站点（异源），断言异源文本不被合并给模型！
        let gen2 = CapturingGenerator()
        let writeCount2 = Counter()
        let redirectOutcome = await WebResearchToNotesPipeline.run(
            request: "去Aqara官网整理产品列表写进备忘录（异源补采测试）",
            generator: gen2,
            locale: "zh-CN",
            readActiveBrowser: { pageA },
            scrollCollectPage: { initial in initial },
            fetchPublicWeb: { _ in
                PageContentSnapshot(
                    app: "Web",
                    title: "第三方广告跳转页",
                    url: "https://thirdparty-ads.example.com/promo",
                    text: "CROSS_ORIGIN_REDIRECT_PAYLOAD " + String(repeating: "无关第三方内容 ", count: 60)
                )
            },
            writeNotes: { text in writeCount2.inc(); return .written(actualChars: text.count) }
        )
        #expect(redirectOutcome.status == .succeeded)
        #expect(gen2.prompts.count == 1)
        #expect(!gen2.prompts[0].contains("CROSS_ORIGIN_REDIRECT_PAYLOAD"))
        #expect(writeCount2.value == 1)
    }

    @Test func searchResultsNeverCountAsOfficialSiteAndCurrentPageWithEnglishTopicSkipsNavigation() {
        // 第五轮 P2·04：搜索结果页绝不当作官网；“整理当前网页关于 Matter...”绝不误触发导航。
        let searchResultPage = PageContentSnapshot(
            app: "Google Chrome",
            title: "Aqara 官网 - 搜索结果",
            url: "https://www.google.com/search?q=Aqara%E5%AE%98%E7%BD%91",
            text: String(repeating: "Aqara 绿米官网 搜索结果 ", count: 15)
        )
        #expect(WebResearchToNotesPipeline.isSearchEngineResultPage(searchResultPage))
        #expect(WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "去 Aqara 官网看看产品整理到备忘录",
            currentPage: searchResultPage
        ))

        let plainArticle = PageContentSnapshot(
            app: "Google Chrome",
            title: "智能家居年度回顾",
            url: "https://blog.example.org/smart-home-2026",
            text: String(repeating: "本文介绍了智能家居生态与 Matter 协议演进 ", count: 15)
        )
        #expect(!WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "整理当前网页关于 Matter 的内容写进备忘录",
            currentPage: plainArticle
        ))
    }

    @MainActor
    @Test func incompleteClipboardIsProtectedAndDirectSelectionChecksExactPosition() {
        // 第五轮 P2·05：模拟含不可读取格式的剪贴板，共用 prepareTemporaryWrite 必须拒绝清空并保持原内容不变！
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("原用户不可丢失内容", forType: .string)
        let incompleteSnap = AXTextInserter.ClipboardSnapshot(items: [], isComplete: false)
        let prep = AXTextInserter.ClipboardSnapshot.prepareTemporaryWrite("临时笔记", on: pb, overrideSnapshot: incompleteSnap)
        #expect(prep == nil)
        #expect(pb.string(forType: .string) == "原用户不可丢失内容")

        // 第五轮 P2·07：原文“甲乙丙”，选中“乙”替换为“新”：
        // 错位回读“新乙丙”必须返回 .unverified，仅正确回读“甲新丙”返回 .inserted；有歧义（“乙乙丙”无选区位置）返回 .unverified。
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "甲乙丙",
            selectedRange: NSRange(location: 1, length: 1),
            selectedText: "乙",
            after: "新乙丙",
            insertedText: "新"
        ) == .unverified)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "甲乙丙",
            selectedRange: NSRange(location: 1, length: 1),
            selectedText: "乙",
            after: "甲新丙",
            insertedText: "新"
        ) == .inserted)
        // 第六轮 P2·06：含 CRLF 的原文 "甲\r\n乙丙"，选中原始 UTF-16 坐标 (3, 1) 的 "乙" 替换为 "新"：
        // 必须先按原始坐标替换再统一换行规范 -> "甲\n新丙" 通过，"甲\n乙新" 拒绝！
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "甲\r\n乙丙",
            selectedRange: NSRange(location: 3, length: 1),
            selectedText: "乙",
            after: "甲\n新丙",
            insertedText: "新"
        ) == .inserted)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "甲\r\n乙丙",
            selectedRange: NSRange(location: 3, length: 1),
            selectedText: "乙",
            after: "甲\n乙新",
            insertedText: "新"
        ) == .unverified)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "甲乙丙",
            selectedText: "乙",
            after: "新乙丙",
            insertedText: "新"
        ) == .unverified)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "甲乙丙",
            selectedText: "乙",
            after: "甲新丙",
            insertedText: "新"
        ) == .inserted)
        #expect(AXTextInserter.verifyDirectValueChange(
            before: "乙乙丙",
            selectedText: "乙",
            after: "新乙丙",
            insertedText: "新"
        ) == .unverified)
    }

    @Test func currentPageAnchorRejectsSwitchedTabBeforeFirstScrollWithZeroModelWriteAndScroll() async {
        // 第六轮 P1·01：初读返回页面 A，切前台后第一次采集直接返回稳定的页面 B；
        // 请求“整理当前网页正文到备忘录”，断言返回 .unverified，且对 B 的滚动、模型请求、笔记写入严格均为 0！
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _v = 0
            var value: Int { lock.withLock { _v } }
            func inc() { lock.withLock { _v += 1 } }
        }
        final class CountingGen: GeneratorProvider, @unchecked Sendable {
            let id = ProviderID(rawValue: "test-anchor-gen")
            let kind = ProviderKind.generator
            let displayName = "CountingGen"
            let capabilities: Set<Capability> = []
            let calls = Counter()
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                calls.inc()
                return AsyncThrowingStream { $0.finish() }
            }
        }
        let pageA = PageContentSnapshot(
            app: "Google Chrome",
            title: "文章 A",
            url: "https://news.example.org/article-a",
            text: String(repeating: "页面 A 原始正文内容 ", count: 12),
            pageIdentity: "pid:500#win:1#doc:10#url:https://news.example.org/article-a"
        )
        let pageB = PageContentSnapshot(
            app: "Google Chrome",
            title: "私人账单 B",
            url: "https://bank.example.net/private-b",
            text: String(repeating: "页面 B 敏感账单内容 ", count: 12),
            pageIdentity: "pid:500#win:1#doc:20#url:https://bank.example.net/private-b"
        )
        let gen = CountingGen()
        let writeCalls = Counter()
        let scrollEventsOnB = Counter()

        let outcome = await WebResearchToNotesPipeline.run(
            request: "整理当前网页正文到备忘录",
            generator: gen,
            locale: "zh-CN",
            readActiveBrowser: { pageA },
            scrollCollectPage: { anchoredA in
                // 模拟切前台后第一次读取就已经变成了稳定的页面 B，传入 anchoredA 作为 expectedPage！
                await AXPageContentReader.collectScrolledSnapshots(
                    initial: pageB,
                    expectedPage: anchoredA,
                    maxScrollSteps: 3
                ) {
                    scrollEventsOnB.inc()
                    return pageB
                }
            },
            writeNotes: { _ in writeCalls.inc(); return .written(actualChars: 10) }
        )
        #expect(outcome.status == .unverified)
        #expect(scrollEventsOnB.value == 0)
        #expect(gen.calls.value == 0)
        #expect(writeCalls.value == 0)
    }

    @Test func stopBeforeCancelRegistrationPreventsShellModelAndNotesExecution() async {
        // 第六轮 P1·02：在取得任务代次后、登记取消前触发停止并完成清理，再释放网页与终端任务；
        // 断言终端命令执行、模型请求、备忘录写入调用数均为 0，且登记表保持为空！
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _v = 0
            var value: Int { lock.withLock { _v } }
            func inc() { lock.withLock { _v += 1 } }
        }
        final class CountingGen: GeneratorProvider, @unchecked Sendable {
            let id = ProviderID(rawValue: "test-stop-race-gen")
            let kind = ProviderKind.generator
            let displayName = "CountingGen"
            let capabilities: Set<Capability> = []
            let calls = Counter()
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                calls.inc()
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(#"{"summary":"列桌面","command":"ls $HOME/Desktop"}"#))
                    continuation.finish()
                }
            }
        }
        actor NoopOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let registry = MiniCPMTaskRegistry()
        guard case let .startNew(webID, webTok) = await registry.begin(kind: .webResearch, resumeTaskID: nil),
              case let .startNew(shellID, shellTok) = await registry.begin(kind: .shell, resumeTaskID: nil) else {
            Issue.record("Expected startNew for web and shell tasks")
            return
        }

        // 在 attachCancel 之前用户就点击了停止并完成清理！
        await registry.cancelAllActive()
        #expect(await registry.activeCancelHandlerCount == 0)

        let gen = CountingGen()
        let writeCalls = Counter()
        let shellExecCalls = Counter()
        let page = PageContentSnapshot(
            app: "Google Chrome",
            title: "当前文章",
            url: "https://example.org/doc",
            text: String(repeating: "文章测试正文 ", count: 20),
            pageIdentity: "pid:1#win:1#doc:1#url:https://example.org/doc"
        )

        let webOutcome = await WebResearchToNotesPipeline.run(
            request: "整理当前网页写进备忘录（停止竞态测试）",
            generator: gen,
            locale: "zh-CN",
            readActiveBrowser: { page },
            isExecutionStillAuthorized: { await registry.isActive(taskID: webID, executionToken: webTok) },
            writeNotes: { _ in writeCalls.inc(); return .written(actualChars: 10) }
        )
        let shellOutcome = await ShellTaskPipeline.run(
            request: "帮我看看桌面上有哪些文件",
            generator: gen,
            overlay: NoopOverlay(),
            locale: "zh-CN",
            isExecutionStillAuthorized: { await registry.isActive(taskID: shellID, executionToken: shellTok) },
            executeCommand: { _, _ in
                shellExecCalls.inc()
                return ShellExecutionResult(exitCode: 0, stdout: "a.txt", stderr: "", timedOut: false, cancelled: false)
            }
        )

        #expect(webOutcome.status == .cancelled)
        #expect(shellOutcome.status == .cancelled)
        #expect(gen.calls.value == 0)
        #expect(writeCalls.value == 0)
        #expect(shellExecCalls.value == 0)
        #expect(await registry.activeCancelHandlerCount == 0)
    }

    @Test func sharedOriginMergeBlocksCrossOriginRedirectAcrossRealtimeReadersAndStrictBrandDomain() {
        // 第六轮 P2·03：实时 browser / scroll_read / front_app 共用的同源补采校验必须拒绝跨站重定向的更长正文，
        // 同时品牌官网核验拒绝仅含品牌子串的第三方域名（如 evil-aqara-blog.example.com）。
        let crossOriginFetched = PageContentSnapshot(
            app: "Web",
            title: "跨站广告",
            url: "https://ads.thirdparty.example/hijack",
            text: "CROSS_ORIGIN_BODY_NEVER_USE " + String(repeating: "很长的跨站重定向内容 ", count: 80)
        )
        let bases = [
            PageContentSnapshot(app: "Google Chrome", title: "browser", url: "https://www.aqara.cn/products", text: "Aqara 原页正文（browser）"),
            PageContentSnapshot(app: "Google Chrome", title: "scroll_read", url: "https://www.aqara.cn/products", text: "Aqara 原页正文（scroll_read）"),
            PageContentSnapshot(app: "Google Chrome", title: "front_app", url: "https://www.aqara.cn/products", text: "Aqara 原页正文（front_app）"),
        ]
        for base in bases {
            let result = AXPageContentReader.mergeVerifiedFetchedHTML(base: base, fetched: crossOriginFetched)
            #expect(result.usedHTML == false)
            #expect(result.snapshot.text == base.text)
            #expect(!result.snapshot.text.contains("CROSS_ORIGIN_BODY_NEVER_USE"))
        }

        // 含 aqara 子串的无关域名绝不能当作 Aqara 官网；真实官方主域才放行。
        let fakeBrandDomain = PageContentSnapshot(
            app: "Google Chrome",
            title: "Aqara 评测博客",
            url: "https://evil-aqara-blog.example.com/review",
            text: String(repeating: "测评文章 ", count: 20)
        )
        #expect(WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "去 Aqara 官网看看产品整理到备忘录",
            currentPage: fakeBrandDomain
        ))
        let realOfficialDomain = PageContentSnapshot(
            app: "Google Chrome",
            title: "产品中心",
            url: "https://www.aqara.cn/cn/products.html",
            text: String(repeating: "智能门锁 网关 ", count: 20)
        )
        #expect(!WebResearchToNotesPipeline.needsBrowserNavigationFirst(
            request: "去 Aqara 官网看看产品整理到备忘录",
            currentPage: realOfficialDomain
        ))
    }

    @MainActor
    @Test func recordingRealtimeShortcutPreservesUnsavedIdleHangupDraftAndOpenWindowStaysClosed() {
        // 第六轮 P2·05：先改挂断时长为 90 秒（未保存）再录制新快捷键，90 秒草稿必须完整保留！
        var draft = MiniCPMRealtimeSettings(shortcut: "Option+Shift+Space", idleHangupSeconds: 90)
        MiniCPMRealtimeSettingsView.mergeSavedShortcut(into: &draft, savedShortcut: "Control+Option+Space")
        #expect(draft.shortcut == "Control+Option+Space")
        #expect(draft.idleHangupSeconds == 90)

        // 第六轮 P2·04：实时通话停止/自动挂断传 madeRequest: false，绝不再开免唤醒追问窗口。
        #expect(OpenWindowAfter.follows(madeRequest: false, isTest: false, endedByThePerson: false) == false)
        #expect(OpenWindowAfter.follows(madeRequest: true, isTest: false, endedByThePerson: true) == false)
    }

    @Test func pr08ChunkedPasteReadbackAndScrollWaitStopImmediatelyOnReadyOrCancel() async {
        // 1. 粘贴回读：第 1 段（20ms）已读到预期内容 -> 立即返回 .inserted，不再空等剩余 60ms。
        var sleptSlices = 0
        let fast = AXTextInserter.pollPasteReadback(
            totalBudgetMilliseconds: 80,
            sliceMilliseconds: 20,
            isCancelled: { false },
            sleepSlice: { _ in sleptSlices += 1 },
            readValue: { "hello" },
            evaluate: { $0 == "hello" ? .inserted : .unverified }
        )
        #expect(fast.result == .inserted)
        #expect(fast.slicesWaited == 1)
        #expect(sleptSlices == 1)

        // 2. 粘贴回读：中途失焦/取消 -> 立即停止，不跑满 4 段。
        var cancelSlices = 0
        let cancelled = AXTextInserter.pollPasteReadback(
            totalBudgetMilliseconds: 80,
            sliceMilliseconds: 20,
            isCancelled: { cancelSlices >= 1 },
            sleepSlice: { _ in cancelSlices += 1 },
            readValue: { "old" },
            evaluate: { _ in .unverified }
        )
        #expect(cancelled.result == .failed)
        #expect(cancelSlices == 1)

        // 3. 滚屏后可取消小段等待：撤销授权在第 2 段即退出，不白等整段 380ms。
        let lock = OSAllocatedUnfairLock(initialState: 0)
        let ok = await AXPageContentReader.waitCancellable(
            totalMilliseconds: 380,
            sliceMilliseconds: 40,
            isAuthorized: { lock.withLock { $0 < 2 } },
            sleepSlice: { _ in lock.withLock { $0 += 1 } }
        )
        #expect(ok == false)
        #expect(lock.withLock { $0 } == 2)
    }
}
