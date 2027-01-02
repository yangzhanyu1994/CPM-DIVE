import Foundation
import os
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime
@testable import CPMDiveMac

@Suite(.serialized)
struct SpreadsheetTaskPipelineTests {
    @Test func writerProducesValidXLSXWithBordersFormulasMergesAndMultiSheet() throws {
        let spec = SpreadsheetWorkbookSpec(
            title: "季度营收../统计",
            summary: "带框线与合计公式的季度表",
            sheets: [
                SpreadsheetSheetSpec(
                    name: "营收汇总:Q1",
                    rows: [
                        [.string("2026 Q1 门店营收汇总")],
                        [.string("门店"), .string("1月"), .string("2月"), .string("合计")],
                        [.string("北京朝阳店"), .number(128000), .number(142500), .string("=SUM(B3:C3)")],
                        [.string("上海静安店"), .number(156000), .number(168900), .string("=SUM(B4:C4)")],
                        [.string("总计"), .string("=SUM(B3:B4)"), .string("=SUM(C3:C4)"), .string("=SUM(D3:D4)")],
                    ],
                    merges: ["A1:D1"],
                    freezeHeader: true,
                    autoFilter: true,
                    headerRowIndex: 2,
                    defaultGridBorder: .thin,
                    defaultBorderColor: "#404040",
                    outerBorderStyle: .medium,
                    styleRules: [
                        SpreadsheetStyleRule(
                            range: "A1:D1",
                            fontSize: 15,
                            bold: true,
                            fontColor: "#FFFFFF",
                            fillColor: "#1F4E78",
                            horizontalAlign: .center
                        ),
                        SpreadsheetStyleRule(
                            range: "B3:D5",
                            numberFormat: "¥#,##0.00"
                        ),
                        SpreadsheetStyleRule(
                            range: "A5:D5",
                            bold: true,
                            fillColor: "#F2F2F2"
                        ),
                    ]
                ),
                SpreadsheetSheetSpec(
                    name: "备注说明",
                    rows: [
                        [.string("说明项"), .string("内容")],
                        [.string("口径"), .string("含税实收金额 & 线上外卖")],
                    ]
                ),
            ]
        )

        #expect(!spec.safeFileBaseName.contains(".."))
        #expect(!spec.safeFileBaseName.contains("/"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-xlsx-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let outURL = tempDir.appendingPathComponent("\(spec.safeFileBaseName).xlsx")
        try XLSXWorkbookWriter.write(spec, to: outURL)

        // 用 Python 标准库 zipfile 校验 ZIP CRC-32、OOXML 文件清单、边框、公式、合并与 XML 转义。
        let verifyScript = """
        import sys, zipfile
        with zipfile.ZipFile(sys.argv[1], 'r') as z:
            assert z.testzip() is None, 'CRC check failed'
            names = set(z.namelist())
            for req in ['[Content_Types].xml', '_rels/.rels', 'xl/workbook.xml', 'xl/_rels/workbook.xml.rels', 'xl/styles.xml', 'xl/worksheets/sheet1.xml', 'xl/worksheets/sheet2.xml']:
                assert req in names, f'missing {req}'
            styles = z.read('xl/styles.xml').decode('utf-8')
            assert 'style="thin"' in styles
            assert 'style="medium"' in styles
            assert 'FF1F4E78' in styles
            assert 'FFF2F2F2' in styles
            assert '¥#,##0.00' in styles
            sheet1 = z.read('xl/worksheets/sheet1.xml').decode('utf-8')
            assert '<f>SUM(B3:C3)</f>' in sheet1
            assert '<mergeCell ref="A1:D1"/>' in sheet1
            assert 'state="frozen"' in sheet1
            assert '<autoFilter ref="A2:D5"/>' in sheet1
            sheet2 = z.read('xl/worksheets/sheet2.xml').decode('utf-8')
            assert '含税实收金额 &amp; 线上外卖' in sheet2
        print('XLSX_OK')
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", verifyScript, outURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(proc.terminationStatus == 0, "python3 zipfile verification failed: \(out)")
        #expect(out.contains("XLSX_OK"))
    }

    @Test func matchesCreateAndIncrementalEditsWithoutShadowingFileCopyOrShell() {
        SpreadsheetTaskPipeline.resetSessionForTesting()
        defer { SpreadsheetTaskPipeline.resetSessionForTesting() }

        #expect(SpreadsheetTaskPipeline.matches("打开WPS做一个表格"))
        #expect(SpreadsheetTaskPipeline.matches("帮我用WPS做一个带框线的月度排班表"))
        #expect(SpreadsheetTaskPipeline.matches("新建一个Excel销售统计表"))
        #expect(SpreadsheetTaskPipeline.matches("帮我做一张奶茶店成本预算表"))
        #expect(SpreadsheetTaskPipeline.matches("打开WPS表格录入苹果香蕉橙子的销售数据并统计周总计和总金额"))
        #expect(SpreadsheetTaskPipeline.matches("用WPS整理一张本周销量数据表并加细黑框线"))

        // 未有活跃表时，单独一句“把框线加上”不抢占通用桌面；安全/复制/终端/游戏/备忘录绝不误拦。
        #expect(!SpreadsheetTaskPipeline.matches("打开访达，把测试资料夹里X7的最新版中文说明书复制一份到测试桌面，保留原名"))
        #expect(!SpreadsheetTaskPipeline.matches("不要新建表格"))
        #expect(!SpreadsheetTaskPipeline.matches("用终端帮我建个文件夹"))
        #expect(!SpreadsheetTaskPipeline.matches("去Aqara官网整理产品到备忘录"))
        #expect(!SpreadsheetTaskPipeline.matches("帮我一直玩2048"))
        #expect(!SpreadsheetTaskPipeline.matches("给表格把单元格框线加上"))

        // 创建活跃表后，后续多轮口述改样式/加框线/加公式自动命中。
        SpreadsheetTaskPipeline.setActiveSessionForTesting(.init(
            baseName: "销售表",
            fileURL: URL(fileURLWithPath: "/tmp/销售表.xlsx"),
            spec: SpreadsheetWorkbookSpec(title: "销售表", sheets: [SpreadsheetSheetSpec(name: "Sheet1", rows: [[.string("A")]])]),
            revision: 1,
            updatedAt: Date(),
            preferredAppBundleID: nil
        ))
        #expect(SpreadsheetTaskPipeline.matches("给表格把单元格框线加上"))
        #expect(SpreadsheetTaskPipeline.matches("把表头底色改成深绿色并居中加粗"))
        #expect(SpreadsheetTaskPipeline.matches("再加一列合计公式"))
        #expect(!SpreadsheetTaskPipeline.matches("打开浏览器查一下天气"))
    }

    @Test func runsTwoTurnCreateThenIncrementalStyleEditAndHonorsCancellation() async throws {
        SpreadsheetTaskPipeline.resetSessionForTesting()
        defer { SpreadsheetTaskPipeline.resetSessionForTesting() }

        final class SequencedGenerator: GeneratorProvider, @unchecked Sendable {
            let id = ProviderID(rawValue: "test-sheet-gen")
            let kind = ProviderKind.generator
            let displayName = "Sequenced"
            let capabilities: Set<Capability> = []
            private let lock = OSAllocatedUnfairLock(initialState: (replies: [String](), prompts: [String]()))

            init(replies: [String]) {
                lock.withLock { $0.replies = replies }
            }

            var recordedPrompts: [String] {
                lock.withLock { $0.prompts }
            }

            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let userText = request.messages.last?.content.compactMap { part -> String? in
                    if case let .text(t) = part { return t } else { return nil }
                }.joined() ?? ""
                let reply = lock.withLock { state -> String in
                    state.prompts.append(userText)
                    return state.replies.isEmpty ? "" : state.replies.removeFirst()
                }
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(reply))
                    continuation.finish()
                }
            }
        }

        actor SilentOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let r1 = """
        ```json
        {
          "title": "销售日报",
          "summary": "创建销售日报含合计公式",
          "sheets": [
            {
              "name": "日报",
              "rows": [["商品", "销量", "单价", "金额"], ["拿铁", 20, 28, "=B2*C2"]],
              "defaultGridBorder": "thin"
            }
          ]
        }
        ```
        """
        let r2 = """
        {
          "title": "销售日报",
          "summary": "外框加粗并改表头为深绿",
          "sheets": [
            {
              "name": "日报",
              "rows": [["商品", "销量", "单价", "金额"], ["拿铁", 20, 28, "=B2*C2"], ["美式", 15, 22, "=B3*C3"], ["总计", "=SUM(B2:B3)", "", "=SUM(D2:D3)"]],
              "defaultGridBorder": "thin",
              "outerBorderStyle": "medium",
              "styleRules": [{"range": "A1:D1", "fillColor": "#1E6B3B", "fontColor": "#FFFFFF", "bold": true}]
            }
          ]
        }
        """

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-sheet-pipe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gen = SequencedGenerator(replies: [r1, r2])
        let openedURLs = OSAllocatedUnfairLock<[URL]>(initialState: [])

        // 第 1 轮：随说随建。
        let out1 = await SpreadsheetTaskPipeline.run(
            request: "用WPS做一个销售日报表格",
            generator: gen,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            openFile: { url, _ in
                openedURLs.withLock { $0.append(url) }
                return true
            }
        )
        #expect(out1.status == .succeeded)
        #expect(out1.revision == 1)
        #expect(out1.fileURL?.lastPathComponent == "销售日报.xlsx")
        #expect(out1.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)

        // 第 2 轮：多轮口述修改样式与数据，自动带上上一轮 JSON，产出 _v2.xlsx 且保留 v1。
        let out2 = await SpreadsheetTaskPipeline.run(
            request: "给表格加上粗外框，表头改成深绿色，再加一行美式和总计",
            generator: gen,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            openFile: { url, _ in
                openedURLs.withLock { $0.append(url) }
                return true
            }
        )
        #expect(out2.status == .succeeded)
        #expect(out2.revision == 2)
        #expect(out2.fileURL?.lastPathComponent == "销售日报_v2.xlsx")
        #expect(gen.recordedPrompts.count == 2)
        #expect(gen.recordedPrompts[1].contains("EXISTING_WORKBOOK_JSON"))
        #expect(openedURLs.withLock { $0.count } == 2)

        // 取消门禁：未授权时零写入直接取消。
        let outCancel = await SpreadsheetTaskPipeline.run(
            request: "把表头改成蓝色",
            generator: gen,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            isExecutionStillAuthorized: { false },
            openFile: { _, _ in true }
        )
        #expect(outCancel.status == .cancelled)
    }

    @Test func toleratesCommonModelJSONVariantsAndFallsBackToSecondGeneratorOnFailure() async throws {
        SpreadsheetTaskPipeline.resetSessionForTesting()
        defer { SpreadsheetTaskPipeline.resetSessionForTesting() }

        // 1. 宽容解码：solid/middle/centre/数组型 columnWidths/字符串 fontSize 及夹杂单条坏 styleRule 均不得导致 planFailed。
        let variantJSON = """
        {
          "title": "水果周销量",
          "summary": "宽容解析测试",
          "sheets": [
            {
              "name": "销售",
              "rows": [["商品", "单价", "销量", "总金额"], ["苹果", 5, 10, "=B2*C2"]],
              "defaultGridBorder": "solid",
              "outerBorderStyle": "bold",
              "columnWidths": [16, 10, 10, 14],
              "styleRules": [
                {"range": "A1:D1", "fontSize": "13", "bold": 1, "horizontalAlign": "centre", "verticalAlign": "middle", "fillColor": "#1F4E78", "fontColor": "#FFFFFF", "borderStyle": "solid",},
                {"bad": "entry_without_range"},
              ],
            },
          ],
        }
        """
        let parsed = try #require(SpreadsheetTaskPipeline.parseWorkbookSpec(variantJSON))
        #expect(parsed.sheets.count == 1)
        #expect(parsed.sheets[0].defaultGridBorder == .thin)
        #expect(parsed.sheets[0].outerBorderStyle == .medium)
        #expect(parsed.sheets[0].columnWidths["1"] == 16)
        #expect(parsed.sheets[0].styleRules.count == 1)
        #expect(parsed.sheets[0].styleRules[0].horizontalAlign == .center)
        #expect(parsed.sheets[0].styleRules[0].verticalAlign == .center)
        #expect(parsed.sheets[0].styleRules[0].fontSize == 13)
        #expect(parsed.sheets[0].styleRules[0].bold == true)

        // 2. 主模型超时/报错时，自动切换到 GeneratorFallback 中的第二个模型并成功写出 .xlsx。
        struct FailingGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "deepseek")
            let kind = ProviderKind.generator
            let displayName = "SlowPrimary"
            let capabilities: Set<Capability> = []
            let capturedRequest = OSAllocatedUnfairLock<GenerationRequest?>(initialState: nil)
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                capturedRequest.withLock { $0 = request }
                return AsyncThrowingStream { continuation in
                    continuation.finish(throwing: CPMDiveError.timeout)
                }
            }
        }
        struct BackupGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "backup-gemini")
            let kind = ProviderKind.generator
            let displayName = "BackupGemini"
            let capabilities: Set<Capability> = []
            let reply: String
            let capturedRequest = OSAllocatedUnfairLock<GenerationRequest?>(initialState: nil)
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                capturedRequest.withLock { $0 = request }
                let text = reply
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(text))
                    continuation.finish()
                }
            }
        }
        actor SilentOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let primary = FailingGenerator()
        let backup = BackupGenerator(reply: variantJSON)
        let fallback = try #require(GeneratorFallback.make([primary, backup]))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-sheet-fallback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let outcome = await SpreadsheetTaskPipeline.run(
            request: "打开WPS表格录入苹果销售数据并加上框线",
            generator: fallback,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            openFile: { _, _ in true }
        )
        #expect(outcome.status == .succeeded)
        #expect(outcome.fileURL?.lastPathComponent == "水果周销量.xlsx")
        #expect(outcome.fileURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        #expect(primary.capturedRequest.withLock { $0 }?.reasoningEffort == "none")
        let sentReq = backup.capturedRequest.withLock { $0 }
        #expect(sentReq?.reasoningEffort == nil)
        #expect((sentReq?.maxOutputTokens ?? 0) >= 8_192)
    }

    @Test func retriesCompactJSONOnTruncationAndPreservesActiveRosterAcrossNaturalFollowUpEdits() async throws {
        SpreadsheetTaskPipeline.resetSessionForTesting()
        defer { SpreadsheetTaskPipeline.resetSessionForTesting() }

        let activeSpec = SpreadsheetWorkbookSpec(
            title: "五人三班排班表",
            summary: "5人周一至周五排班",
            sheets: [
                SpreadsheetSheetSpec(
                    name: "排班表",
                    rows: [
                        [.string("姓名"), .string("周一"), .string("周二")],
                        [.string("张三"), .string("早班"), .string("中班")],
                    ]
                )
            ]
        )
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-sheet-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let v1URL = tempDir.appendingPathComponent("五人三班排班表.xlsx")
        SpreadsheetTaskPipeline.setActiveSessionForTesting(
            SpreadsheetTaskPipeline.ActiveSession(
                baseName: "五人三班排班表",
                fileURL: v1URL,
                spec: activeSpec,
                revision: 1,
                updatedAt: Date(),
                preferredAppBundleID: nil
            )
        )

        // 自然口语增量改表必须命中且走增量修改，绝不另起新表；日常非表格指令绝不误拦。
        #expect(SpreadsheetTaskPipeline.matches("给排班表添加周六日"))
        #expect(SpreadsheetTaskPipeline.matches("把张三名字改成王小明"))
        #expect(SpreadsheetTaskPipeline.matches("把休息两个字标红"))
        #expect(!SpreadsheetTaskPipeline.matches("调高音量"))
        #expect(!SpreadsheetTaskPipeline.matches("帮我发微信给张三"))

        let active = SpreadsheetTaskPipeline.currentSession()
        #expect(SpreadsheetTaskPipeline.shouldTreatAsIncrementalEdit(request: "给排班表添加周六日", active: active))
        #expect(SpreadsheetTaskPipeline.shouldTreatAsIncrementalEdit(request: "把张三名字改成王小明", active: active))
        #expect(!SpreadsheetTaskPipeline.shouldTreatAsIncrementalEdit(request: "帮我做个一周水果销售表", active: active))

        // 首次输出被截断（json_truncated），管线应向同一模型自动发起紧凑重试并成功产出 _v2.xlsx。
        struct TruncateThenSucceedGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "deepseek")
            let kind = ProviderKind.generator
            let displayName = "DeepSeek"
            let capabilities: Set<Capability> = []
            let calls = OSAllocatedUnfairLock<Int>(initialState: 0)
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let n = calls.withLock { count -> Int in
                    count += 1
                    return count
                }
                let text: String = if n == 1 {
                    #"{"title":"五人三班排班表","sheets":[{"name":"排班表","rows":[["姓名","周一","周六"]"#
                } else {
                    #"{"title":"五人三班排班表","summary":"已补周六日","sheets":[{"name":"排班表","rows":[["姓名","周一","周六","周日"],["张三","早班","早班","休息"]],"defaultGridBorder":"thin"}]}"#
                }
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(text))
                    continuation.finish()
                }
            }
        }
        actor SilentOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let gen = TruncateThenSucceedGenerator()
        let outcome = await SpreadsheetTaskPipeline.run(
            request: "给排班表添加周六日",
            generator: gen,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            openFile: { _, _ in true }
        )
        #expect(outcome.status == .succeeded)
        #expect(outcome.revision == 2)
        #expect(outcome.fileURL?.lastPathComponent == "五人三班排班表_v2.xlsx")
        #expect(gen.calls.withLock { $0 } == 2)
    }

    @Test func groundsSpreadsheetInForegroundGPTContentAndRefusesFabricationWhenSourceMissing() async throws {
        SpreadsheetTaskPipeline.resetSessionForTesting()
        defer { SpreadsheetTaskPipeline.resetSessionForTesting() }

        // 1. 含前置“打开/操作/问 GPT”动作的复合指令必须放行，绝不抢跑造假表。
        #expect(!SpreadsheetTaskPipeline.matches("操作GPT完成任务并把结果整理成表格"))
        #expect(!SpreadsheetTaskPipeline.matches("打开ChatGPT问一下各型号价格然后做成表格"))
        // 已有结果、明确要求整理 GPT 返回内容成表或新建 WPS 文件 -> 命中且标记必须读取真实源文本。
        #expect(SpreadsheetTaskPipeline.matches("把GPT返回的结果整理成表格"))
        #expect(SpreadsheetTaskPipeline.matches("整理GPT内容新建一个WPS文件"))
        #expect(!SpreadsheetTaskPipeline.matches("用WPS新建一个PPT演示文稿"))
        #expect(SpreadsheetTaskPipeline.needsForegroundSourceContext("把GPT返回的结果整理成表格"))
        #expect(SpreadsheetTaskPipeline.needsForegroundSourceContext("整理GPT内容新建一个WPS文件"))

        struct CapturingGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "gemini")
            let kind = ProviderKind.generator
            let displayName = "Gemini"
            let capabilities: Set<Capability> = []
            let prompts = OSAllocatedUnfairLock<[String]>(initialState: [])
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let userText = request.messages.last?.content.compactMap { part -> String? in
                    if case let .text(t) = part { return t }
                    return nil
                }.joined() ?? ""
                prompts.withLock { $0.append(userText) }
                let reply = #"{"title":"GPT竞品对比","summary":"来自GPT真实回复","sheets":[{"name":"对比","rows":[["型号","价格"],["H1",299],["M200",499]],"defaultGridBorder":"thin"}]}"#
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(reply))
                    continuation.finish()
                }
            }
        }
        actor SilentOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-sheet-gpt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 2. 读不到真实源文本时坚决拒绝凭空造表（0 次模型调用、0 文件写入）。
        let genEmpty = CapturingGenerator()
        let refused = await SpreadsheetTaskPipeline.run(
            request: "把GPT返回的结果整理成表格",
            generator: genEmpty,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            readSourceContext: { _ in nil },
            openFile: { _, _ in true }
        )
        #expect(refused.status == .failed)
        #expect(genEmpty.prompts.withLock { $0.isEmpty })

        // 3. 读到 ChatGPT 真实回复后，将 SOURCE_CONTENT 喂给模型并生成基于真实数据的表格。
        let genReal = CapturingGenerator()
        let ok = await SpreadsheetTaskPipeline.run(
            request: "把GPT返回的结果整理成表格",
            generator: genReal,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            readSourceContext: { _ in "ChatGPT 回复：智能家居核心型号 H1 价格 299 元，网关 M200 价格 499 元。" },
            openFile: { _, _ in true }
        )
        #expect(ok.status == .succeeded)
        #expect(ok.fileURL?.lastPathComponent == "GPT竞品对比.xlsx")
        let captured = try #require(genReal.prompts.withLock { $0.first })
        #expect(captured.contains("SOURCE_CONTENT"))
        #expect(captured.contains("网关 M200 价格 499 元"))
    }

    @Test func refusesInventingCatalogPricesWithoutSourceAndFlagsMissingPricesInSource() async throws {
        SpreadsheetTaskPipeline.resetSessionForTesting()
        defer { SpreadsheetTaskPipeline.resetSessionForTesting() }

        // 带“去官网/先查”前置动作时不抢跑，交给桌面循环先打开官网核实。
        #expect(!SpreadsheetTaskPipeline.matches("去官网查一下Aqara智能开关和价格，整理成表格"))
        #expect(SpreadsheetTaskPipeline.isExternalFactCatalogRequest("帮我整理Aqara智能家居配件选型表，包含型号和价格"))
        #expect(!SpreadsheetTaskPipeline.isExternalFactCatalogRequest("帮我做一个月度排班表"))
        #expect(!SpreadsheetTaskPipeline.sourceContainsExplicitPrices("Aqara 智能开关 E1、D1、H1 Pro、Z1 Pro 产品中心"))
        #expect(SpreadsheetTaskPipeline.sourceContainsExplicitPrices("Aqara 开关 H1 Pro 官方零售价 ¥299"))

        struct PriceCheckGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "gemini")
            let kind = ProviderKind.generator
            let displayName = "Gemini"
            let capabilities: Set<Capability> = []
            let prompts = OSAllocatedUnfairLock<[String]>(initialState: [])
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let userText = request.messages.last?.content.compactMap { part -> String? in
                    if case let .text(t) = part { return t }
                    return nil
                }.joined() ?? ""
                prompts.withLock { $0.append(userText) }
                let reply = #"{"title":"Aqara开关选型表","summary":"官网页未标售价，已标记待核实","sheets":[{"name":"开关","rows":[["型号","价格"],["智能开关 Z1 Pro","页面未标注（待核实）"]],"defaultGridBorder":"thin"}]}"#
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(reply))
                    continuation.finish()
                }
            }
        }
        actor SilentOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-sheet-catalog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. 外部商品选型/价格表读不到真实页面时，直接拒绝凭空编造价格（0 次模型调用）。
        let genEmpty = PriceCheckGenerator()
        let refused = await SpreadsheetTaskPipeline.run(
            request: "帮我整理一份Aqara智能家居配件选型表，列出型号和价格",
            generator: genEmpty,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            readSourceContext: { _ in nil },
            openFile: { _, _ in true }
        )
        #expect(refused.status == .failed)
        #expect(refused.message.contains("避免凭空编造价格"))
        #expect(genEmpty.prompts.withLock { $0.isEmpty })

        // 2. 来源页面仅有型号无标价时，自动注入防估价警示并在结果文案中明确提醒。
        let genNoPrice = PriceCheckGenerator()
        let ok = await SpreadsheetTaskPipeline.run(
            request: "帮我整理当前页面的Aqara智能开关选型表和价格",
            generator: genNoPrice,
            overlay: SilentOverlay(),
            locale: "zh-CN",
            outputDirectory: tempDir,
            readSourceContext: { _ in "Aqara 官网产品中心：智能墙壁开关 Z1 Pro、妙控开关 S1E、卡农开关 E1。" },
            openFile: { _, _ in true }
        )
        #expect(ok.status == .succeeded)
        #expect(ok.message.contains("页面未标注（待核实）"))
        let prompt = try #require(genNoPrice.prompts.withLock { $0.first })
        #expect(prompt.contains("CRITICAL_PRICE_WARNING"))
    }
}
