import AppKit
import Foundation
import os
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime

/// 端到端「客户随说随做 + 多轮口述改样式/公式 → 零依赖生成标准 `.xlsx` → WPS/系统表格立即打开」执行管线。
public enum SpreadsheetTaskPipeline: Sendable {
    public enum Status: Equatable, Sendable {
        case unmatched
        case planFailed
        case cancelled
        case failed
        case succeeded
    }

    public struct Outcome: Equatable, Sendable {
        public var status: Status
        public var fileURL: URL?
        public var revision: Int
        public var sheetCount: Int
        public var message: String

        public init(
            status: Status,
            fileURL: URL? = nil,
            revision: Int = 1,
            sheetCount: Int = 0,
            message: String
        ) {
            self.status = status
            self.fileURL = fileURL
            self.revision = revision
            self.sheetCount = sheetCount
            self.message = message
        }
    }

    /// 记录最近一次由管线生成的活跃工作簿，支持后续多轮自然语言增量修改（加框线、改颜色、加公式、增删行列等）。
    public struct ActiveSession: Equatable, Sendable {
        public var baseName: String
        public var fileURL: URL
        public var spec: SpreadsheetWorkbookSpec
        public var revision: Int
        public var updatedAt: Date
        public var preferredAppBundleID: String?
    }

    private static let sessionTTLSeconds: TimeInterval = 2 * 60 * 60
    private static let sessionState = OSAllocatedUnfairLock<ActiveSession?>(initialState: nil)

    public static func currentSession(now: Date = Date()) -> ActiveSession? {
        sessionState.withLock { state in
            guard let active = state else { return nil }
            if now.timeIntervalSince(active.updatedAt) > sessionTTLSeconds {
                state = nil
                return nil
            }
            return active
        }
    }

    public static func resetSessionForTesting() {
        sessionState.withLock { $0 = nil }
    }

    /// 供测试或外部恢复活跃工作簿上下文。
    public static func setActiveSessionForTesting(_ session: ActiveSession?) {
        sessionState.withLock { $0 = session }
    }

    /// 判断自然语言请求是否属于「随说随做电子表格」或「多轮口述修改当前活跃表格」。
    public static func matches(_ request: String, now: Date = Date()) -> Bool {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard trimmed.count >= 4 else { return false }

        // 严格排除否定语境、高风险敏感词、文件复制/移动、网页写备忘录、显式终端命令与游戏。
        let negativePrefixes = ["不要", "别", "不用", "勿", "取消", "先别", "千万别"]
        if negativePrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
        let forbiddenCues = [
            "删除", "删掉", "清空", "废纸篓", "付款", "支付", "下单", "转账", "密码",
            "复制一份", "复制到", "拷贝到", "拷到", "移动到", "移到",
            "用终端", "终端执行", "终端运行", "命令行", "跑个脚本", "运行脚本", "快捷指令",
            "2048", "切水果", "切西瓜",
            "copy to", "move to", "delete", "remove", "pay", "password", "in terminal",
        ]
        if forbiddenCues.contains(where: { lower.contains($0) }) { return false }
        if WebResearchToNotesPipeline.matches(trimmed) { return false }

        // 若用户要求“先去打开/操作/问 ChatGPT/AI/网页完成某任务，再把结果整理成表格”，前置动作尚未执行、尚无结果，
        // 绝不抢跑凭空造表，应先放行给桌面循环去操作目标应用。
        let prerequisiteAppActionCues = [
            "打开gpt", "打开chatgpt", "打开 codex", "打开codex", "操作gpt", "操作chatgpt",
            "让gpt", "让chatgpt", "问gpt", "问chatgpt", "问一下gpt", "问一下chatgpt",
            "给gpt发", "给chatgpt发", "新建一个聊天", "新建聊天", "发给gpt", "发给chatgpt",
            "去官网", "打开官网", "上官网", "查官网", "去网上", "打开浏览器", "先去", "先查", "先搜",
            "open chatgpt", "ask chatgpt", "ask gpt", "go to website", "search online",
        ]
        if prerequisiteAppActionCues.contains(where: { lower.contains($0) }) {
            return false
        }

        // 1. 新建/制作任意电子表格。
        let tableNouns = [
            "表格", "excel", "xlsx", "电子表", "工作表", "排班表", "预算表", "统计表", "明细表",
            "成本表", "财务表", "工资表", "计划表", "成绩表", "报价表", "价格表", "选型表", "对比表", "参数表",
            "日程表", "对账表", "清单表", "支出表", "收入表", "销售表", "考勤表", "进度表", "登记表", "花名册",
            "spreadsheet", "worksheet",
        ]
        let createVerbs = [
            "做", "建", "生成", "创建", "画", "写", "整理成", "做成", "弄个", "弄一个", "搞个", "搞一个",
            "来个", "来一个", "出一个", "做一张", "建一张", "做一个", "做个", "新建",
            "制作", "填", "填入", "录入", "输入", "统计", "列出", "编制", "整理", "汇总", "设计",
            "排一个", "列一个", "列一下", "建表", "制表", "做表",
            "create", "make", "build", "generate", "fill", "enter", "prepare",
        ]
        if tableNouns.contains(where: { lower.contains($0) }),
           createVerbs.contains(where: { lower.contains($0) }) {
            return true
        }
        // “用WPS/打开WPS + 做一个XX表 / 录入销售数据 / 加上框线 / 新建WPS文件” 等表格创作与排版需求（排除 PPT/Word 演示文稿）。
        let nonSpreadsheetWPS = ["ppt", "演示", "幻灯片", "word", "docx", "文字文档", "pdf"]
        if (lower.contains("wps") || lower.contains("excel") || lower.contains("numbers")),
           !nonSpreadsheetWPS.contains(where: { lower.contains($0) }),
           (lower.contains("表") || lower.contains("sheet") || lower.contains("table")
            || lower.contains("文件") || lower.contains("内容") || lower.contains("结果") || lower.contains("回复")
            || lower.contains("数据") || lower.contains("销量") || lower.contains("框线") || lower.contains("公式") || lower.contains("清单")),
           createVerbs.contains(where: { lower.contains($0) }) {
            return true
        }

        // 2. 多轮口述增量修改最近刚创建/打开的活跃工作簿。
        guard currentSession(now: now) != nil else { return false }
        let unrelatedApps = [
            "打开浏览器", "打开chrome", "打开safari", "打开访达", "打开计算器", "打开微信", "打开备忘录",
            "打开设置", "系统设置", "发微信", "发消息", "发邮件", "写邮件", "记到备忘录", "存到备忘录",
            "查一下天气", "查天气", "搜一下", "搜索", "显示桌面", "桌面有什么",
            "调高音量", "调低音量", "静音", "音量", "亮度", "截图", "截屏", "锁屏", "关机", "重启",
            "播放", "暂停音乐", "下一首", "上一首",
        ]
        if unrelatedApps.contains(where: { lower.contains($0) }) { return false }

        let editSignals = [
            "框线", "边框", "外框", "内框", "表头", "单元格", "合并", "居中", "左对齐", "右对齐",
            "加粗", "斜体", "底色", "背景色", "背景", "标红", "标黄", "标绿", "标蓝", "高亮", "突出",
            "改颜色", "颜色", "配色", "字体", "字号", "美化", "排版",
            "列宽", "行高", "公式", "合计", "汇总", "求和", "总计", "平均", "筛选", "冻结",
            "工作表", "sheet", "加一列", "加一行", "添一列", "添一行", "增加一列", "增加一行",
            "加两列", "加两行", "加几列", "加几行", "一列", "一行", "两列", "两行",
            "删一列", "删一行", "去掉一列", "去掉一行", "表格", "这列", "这行", "第一列", "第二列", "第三列",
            "第一行", "第二行", "第三行", "最后一行", "最后一列", "千分位", "百分比", "货币", "人民币",
            "周六", "周日", "周末", "星期六", "星期日", "星期", "班次", "排班", "休息",
            "人名", "姓名", "名字", "备注", "序号", "数据", "内容", "刚才", "这张表", "这个表", "当前表", "原表",
            "border", "header", "formula", "merge", "bold", "column", "row", "sheet",
        ]
        let editVerbs = [
            "加", "改", "换", "设", "调", "删", "去", "补", "填", "合并", "居中", "加粗", "冻结", "筛选",
            "标", "变", "更新", "修改", "加上", "添加", "增加", "补充", "补上", "再加", "多加",
            "设置", "调整", "美化", "优化", "高亮", "突出", "涂", "放进", "写进", "把",
            "add", "set", "change", "update", "bold", "merge", "highlight", "rename",
        ]
        if editSignals.contains(where: { lower.contains($0) }),
           editVerbs.contains(where: { lower.contains($0) }) {
            return true
        }
        return false
    }

    /// 执行完整的动态制表 / 多轮改表闭环。
    public static func run(
        request: String,
        generator: any GeneratorProvider,
        overlay: any Overlay,
        locale: String,
        outputDirectory: URL? = nil,
        isExecutionStillAuthorized: (@Sendable () async -> Bool)? = nil,
        readSourceContext: (@Sendable (String) async -> String?)? = nil,
        openFile: (@Sendable (URL, String?) async -> Bool)? = nil
    ) async -> Outcome {
        let zh = locale.lowercased().hasPrefix("zh")
        guard matches(request) else {
            return Outcome(status: .unmatched, message: "")
        }
        func isStillAuthorized() async -> Bool {
            guard !Task.isCancelled else { return false }
            return await isExecutionStillAuthorized?() ?? true
        }
        guard await isStillAuthorized() else {
            return Outcome(status: .cancelled, message: zh ? "已取消制作表格。" : "Spreadsheet generation cancelled.")
        }

        let active = currentSession()
        let isIncrementalEdit = shouldTreatAsIncrementalEdit(request: request, active: active)
        let requiresFactSource = !isIncrementalEdit && isExternalFactCatalogRequest(request)
        let requiresSourceContext = needsForegroundSourceContext(request) || requiresFactSource

        var sourceContent: String?
        var missingPriceInSource = false
        if requiresSourceContext {
            await overlay.show(
                state: .thinking,
                detail: zh ? "CPM DIVE · 正在读取页面/对话中的真实内容…" : "Reading source content from screen…"
            )
            let reader = readSourceContext ?? { req in
                await collectLiveSourceContext(for: req)
            }
            let rawSource = await reader(request)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard rawSource.count >= 10 else {
                let msg: String
                if requiresFactSource {
                    msg = zh
                        ? "未读取到相关官网或页面中的真实产品与价格资料；为避免凭空编造价格与型号，请先打开对应页面或让我先去官网查证后再制表。"
                        : "No real product or pricing source was found on screen; refusing to invent prices. Open the official page first."
                } else {
                    msg = zh
                        ? "未能读取到当前窗口或 ChatGPT 返回的真实内容，请先切换到结果页面或选中要整理的文本后再试（未凭空生成表格）。"
                        : "Could not read real content from the active window or ChatGPT. Switch to the result or select the text first."
                }
                ShortcutTrace.log("spreadsheet-pipeline source missing; refused fabricated table", level: .warning)
                await overlay.showAnswer(msg, isComplete: true)
                return Outcome(status: .failed, message: msg)
            }
            // 对话窗口最新结果通常位于末尾，超长时优先保留后半段最新回复内容。
            let clippedSource = rawSource.count > 10_000 ? String(rawSource.suffix(10_000)) : rawSource
            sourceContent = clippedSource
            if requestMentionsPricing(request), !sourceContainsExplicitPrices(clippedSource) {
                missingPriceInSource = true
                ShortcutTrace.log("spreadsheet-pipeline source has no explicit prices; enforcing unverified price markers")
            }
        }

        await overlay.show(
            state: .thinking,
            detail: zh
                ? (isIncrementalEdit ? "CPM DIVE · 正在按你的要求修改表格与样式…" : "CPM DIVE · 正在整理内容并设计表格样式…")
                : (isIncrementalEdit ? "Updating spreadsheet…" : "Designing spreadsheet…")
        )

        guard let planned = try? await planWorkbook(
            request: request,
            existing: isIncrementalEdit ? active?.spec : nil,
            sourceContent: sourceContent,
            missingPriceInSource: missingPriceInSource,
            generator: generator
        ), !planned.sheets.isEmpty else {
            guard await isStillAuthorized() else {
                return Outcome(status: .cancelled, message: zh ? "已取消制作表格。" : "Spreadsheet generation cancelled.")
            }
            return Outcome(
                status: .planFailed,
                message: zh ? "未能生成有效的表格结构，将改用桌面操作继续。" : "Could not generate spreadsheet structure."
            )
        }

        guard await isStillAuthorized() else {
            return Outcome(status: .cancelled, message: zh ? "已取消制作表格。" : "Spreadsheet generation cancelled.")
        }

        let targetDir = outputDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        let preferredBundle = resolvePreferredAppBundleID(request: request, previous: isIncrementalEdit ? active?.preferredAppBundleID : nil)
        let nextRevision: Int
        let baseName: String
        let targetURL: URL
        if isIncrementalEdit, let active {
            nextRevision = active.revision + 1
            baseName = active.baseName
            // 使用修订后缀写入新文件，确保 WPS/Excel 直接弹开并展示最新样式，且保留前一版不丢数据。
            targetURL = uniqueOutputURL(in: active.fileURL.deletingLastPathComponent(), baseName: "\(baseName)_v\(nextRevision)")
        } else {
            nextRevision = 1
            baseName = planned.safeFileBaseName
            targetURL = uniqueOutputURL(in: targetDir, baseName: baseName)
        }

        await overlay.show(
            state: .acting,
            detail: zh ? "CPM DIVE · 正在生成 \(targetURL.lastPathComponent)…" : "Writing \(targetURL.lastPathComponent)…"
        )

        do {
            try XLSXWorkbookWriter.write(planned, to: targetURL)
        } catch {
            let msg = zh ? "写入表格文件失败，请检查桌面写入权限。" : "Failed to write spreadsheet file."
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(status: .failed, message: msg)
        }

        guard await isStillAuthorized() else {
            return Outcome(status: .cancelled, fileURL: targetURL, revision: nextRevision, sheetCount: planned.sheets.count, message: zh ? "已取消打开表格。" : "Cancelled before opening spreadsheet.")
        }

        let opener = openFile ?? { url, bundleID in
            await openInPreferredSpreadsheetApp(url: url, preferredBundleID: bundleID)
        }
        let opened = await opener(targetURL, preferredBundle)

        sessionState.withLock { state in
            state = ActiveSession(
                baseName: baseName,
                fileURL: targetURL,
                spec: planned,
                revision: nextRevision,
                updatedAt: Date(),
                preferredAppBundleID: preferredBundle
            )
        }

        let sheetDesc = planned.sheets.map { "\($0.name)(\($0.rows.count)行)" }.joined(separator: "、")
        let summaryTail = planned.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let actionWord = isIncrementalEdit ? "已按要求更新表格" : "已生成表格"
        let openHint = opened ? "并已在表格软件中打开" : "（已保存到桌面）"
        let message: String
        if zh {
            let extra = summaryTail.isEmpty ? "" : "（\(summaryTail)）"
            let priceNote = missingPriceInSource ? " 注意：当前来源页面未标注具体售价，价格列已标为「页面未标注（待核实）」，未做估算。" : ""
            message = "\(actionWord)「\(targetURL.lastPathComponent)」\(openHint)，包含：\(sheetDesc)\(extra)。\(priceNote)你可以继续口述调整任意单元格内容、公式或样式。"
        } else {
            let priceNote = missingPriceInSource ? " Note: the source page did not list prices, so price cells were marked unverified instead of estimated." : ""
            message = "Created \(targetURL.lastPathComponent) with \(planned.sheets.count) sheet(s).\(priceNote) You can keep asking for style, formula, or data edits."
        }
        ShortcutTrace.log("spreadsheet-pipeline ok rev=\(nextRevision) sheets=\(planned.sheets.count) opened=\(opened)")
        await overlay.showAnswer(message, isComplete: true)
        return Outcome(
            status: .succeeded,
            fileURL: targetURL,
            revision: nextRevision,
            sheetCount: planned.sheets.count,
            message: message
        )
    }

    /// 判断请求是否要求基于屏幕/ChatGPT/网页/选区中的已有真实内容来整理表格（此类请求严禁凭空编造数据）。
    static func needsForegroundSourceContext(_ request: String) -> Bool {
        let lower = request.lowercased()
        let cues = [
            "gpt", "chatgpt", "codex", "claude", "gemini", "deepseek",
            "返回", "回复", "回答", "结果", "输出", "上面", "页面", "网页", "屏幕",
            "选中", "选区", "这段", "这些内容", "聊天", "对话", "窗口", "文章", "资料",
            "它说", "它给", "刚才说", "刚生成", "把内容", "里的内容", "里面的内容",
            "from screen", "from page", "from chatgpt", "selected", "response", "reply", "result",
        ]
        return cues.contains(where: { lower.contains($0) })
    }

    /// 识别涉及真实外部商品/型号/报价/选型参数的制表请求：必须基于真实页面或文档核验，严禁凭训练记忆瞎编价格与型号。
    static func isExternalFactCatalogRequest(_ request: String) -> Bool {
        let lower = request.lowercased()
        let templateOrUserProvidedCues = [
            "模板", "示例", "样表", "排班", "考勤", "花名册", "值日", "日程", "课程表", "成绩表",
            "template", "sample", "schedule", "roster",
        ]
        if templateOrUserProvidedCues.contains(where: { lower.contains($0) }) {
            return false
        }
        // 用户自己口述带多组具体数字（如“拿铁20杯28元、美式15杯22元”）时属于自带数据，不拦。
        let numberMatches = lower.matches(of: /\d+(?:\.\d+)?/).count
        if numberMatches >= 3 && !lower.contains("官网") && !lower.contains("型号") && !lower.contains("竞品") {
            return false
        }
        let catalogFactCues = [
            "官网", "型号", "选型", "配件", "智能家居", "智能开关", "竞品", "报价单", "价格表", "参数对比",
            "产品清单", "产品信息", "产品价格", "商品清单", "商品价格", "在售", "售价", "官方价",
            "catalog", "pricing", "product list", "specs", "models",
        ]
        if catalogFactCues.contains(where: { lower.contains($0) }) {
            return true
        }
        let mentionsProductOrBrand = ["产品", "商品", "开关", "设备", "机型", "品牌", "aqara", "小米", "米家", "华为", "苹果"]
            .contains { lower.contains($0) }
        let mentionsFactAttribute = ["价格", "报价", "参数", "规格", "对比", "汇总", "整理", "清单", "选型"]
            .contains { lower.contains($0) }
        return mentionsProductOrBrand && mentionsFactAttribute
    }

    /// 判断制表请求是否要求包含价格/报价/金额列。
    static func requestMentionsPricing(_ request: String) -> Bool {
        let lower = request.lowercased()
        let cues = ["价格", "报价", "售价", "单价", "多少钱", "预算", "选型", "配件", "price", "pricing", "cost", "quote"]
        return cues.contains(where: { lower.contains($0) })
    }

    /// 检查来源正文是否实际包含显式标价（用于拦截“官网产品中心无价格却被模型脑补估算价”）。
    static func sourceContainsExplicitPrices(_ source: String) -> Bool {
        guard !source.isEmpty else { return false }
        let patterns = [
            #"[¥￥$€£]\s*\d+(?:,\d{3})*(?:\.\d+)?"#,
            #"\d+(?:,\d{3})*(?:\.\d+)?\s*(?:元|块|rmb|cny|usd)"#,
            #"(?:rmb|cny|usd|价格|售价|报价|参考价|到手价|零售价)\s*[:：]?\s*\d+(?:\.\d+)?"#,
        ]
        for pattern in patterns {
            if source.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    /// 采集当前真实源文本：选区优先；提及 GPT/ChatGPT 时优先读 ChatGPT/Codex 窗口（兼容前台已切走）；否则读前台或浏览器正文。
    private static func collectLiveSourceContext(for request: String) async -> String? {
        if let selected = AXTextInserter.readSelectedTextInFrontApp()?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           selected.count >= 10 {
            ShortcutTrace.log("spreadsheet-pipeline source=selection chars=\(selected.count)")
            return selected
        }
        let lower = request.lowercased()
        let mentionsGPT = lower.contains("gpt") || lower.contains("codex")
        if mentionsGPT {
            if let snap = AXPageContentReader.readPage(
                forBundleIdentifiers: ["com.openai.codex", "com.openai.chat"],
                maxCharacters: 14_000,
                timeoutSeconds: 1.5
            ), !snap.text.isEmpty {
                ShortcutTrace.log("spreadsheet-pipeline source=chatgpt-window chars=\(snap.text.count)")
                return snap.text
            }
        }
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
        let isSpreadsheetFront = frontBundle == "com.kingsoft.wpsoffice.mac.global"
            || frontBundle == "com.kingsoft.wpsoffice.mac"
            || frontBundle == "com.microsoft.excel"
            || frontBundle == "com.apple.iwork.numbers"
        if !isSpreadsheetFront,
           let frontSnap = AXPageContentReader.readFrontPage(maxCharacters: 14_000, timeoutSeconds: 1.4),
           frontSnap.text.count >= 20 {
            ShortcutTrace.log("spreadsheet-pipeline source=front-page chars=\(frontSnap.text.count)")
            return frontSnap.text
        }
        if let browserSnap = AXPageContentReader.readActiveBrowserPage(maxCharacters: 14_000, timeoutSeconds: 1.4),
           browserSnap.text.count >= 20 {
            ShortcutTrace.log("spreadsheet-pipeline source=browser-page chars=\(browserSnap.text.count)")
            return browserSnap.text
        }
        return nil
    }

    /// 区分“在现有活跃表上继续改”还是“另起一张全新表格”。
    static func shouldTreatAsIncrementalEdit(request: String, active: ActiveSession?) -> Bool {
        guard let active else { return false }
        let lower = request.lowercased()
        let freshNewCues = [
            "新建一个", "重新做一个", "另建一个", "另做一张", "再做一个新", "新做一张", "建一张新",
            "做个新的", "做一张新的", "重开一个", "create a new", "make a new", "brand new",
        ]
        if freshNewCues.contains(where: { lower.contains($0) }) {
            return false
        }
        // 若用户明确说“打开WPS做一个XX表”（且不包含“把/原表/刚才/加上/添加/修改”等增量语境），优先视为新表。
        let explicitCreateBrandNew =
            (lower.contains("打开wps") || lower.contains("用wps") || lower.contains("帮我做个") || lower.contains("帮我做一个"))
            && (lower.contains("做一个") || lower.contains("做个") || lower.contains("建一个") || lower.contains("新建"))
            && !["刚才", "原表", "这个表", "这张表", "当前表", "基础上", "加上", "添加", "补充", "改成", "改为", "修改"].contains(where: { lower.contains($0) })
        if explicitCreateBrandNew {
            // 若新表主题明显不同于当前活跃表标题（如从排班表切到销售表），视为全新表格。
            let currentTitle = active.baseName.lowercased()
            let themeKeywords = ["排班", "销售", "预算", "工资", "考勤", "财务", "成本", "成绩", "报价", "日程", "对账", "支出", "收入", "进度", "花名册"]
            let currentThemes = themeKeywords.filter { currentTitle.contains($0) }
            let requestThemes = themeKeywords.filter { lower.contains($0) }
            if !requestThemes.isEmpty, currentThemes.isEmpty || requestThemes.allSatisfy({ !currentThemes.contains($0) }) {
                return false
            }
            if requestThemes.isEmpty {
                return false
            }
        }
        let editSignals = [
            "框线", "边框", "外框", "表头", "单元格", "合并", "居中", "对齐", "加粗", "底色", "背景色", "背景",
            "标红", "标黄", "标绿", "标蓝", "高亮", "突出", "颜色", "配色", "字体", "字号", "美化", "排版",
            "列宽", "行高", "公式", "合计", "汇总", "求和", "筛选", "冻结", "工作表", "sheet",
            "加一列", "加一行", "加两列", "加两行", "添一列", "添一行", "增加一列", "增加一行",
            "删一列", "删一行", "去掉一列", "去掉一行",
            "改成", "改为", "换成", "改回", "加上", "添加", "增加", "补充", "补上", "再加", "多加",
            "调整", "修改", "更新", "这列", "这行", "刚才", "这个表", "这张表", "当前表", "原表",
            "周六", "周日", "周末", "星期六", "星期日", "备注", "序号", "人名", "姓名", "名字", "休息",
        ]
        return editSignals.contains(where: { lower.contains($0) })
    }

    private static func resolvePreferredAppBundleID(request: String, previous: String?) -> String? {
        let lower = request.lowercased()
        if lower.contains("wps") { return installedWPSBundleID() }
        if lower.contains("numbers") { return "com.apple.iWork.Numbers" }
        if lower.contains("microsoft excel") || lower.contains("微软excel") { return "com.microsoft.Excel" }
        if let previous { return previous }
        // 若本机已安装 WPS，默认优先用 WPS 打开以贴合用户当前工作流。
        return installedWPSBundleID()
    }

    private static func installedWPSBundleID() -> String? {
        let candidates = ["com.kingsoft.wpsoffice.mac.global", "com.kingsoft.wpsoffice.mac"]
        for id in candidates where NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil {
            return id
        }
        return nil
    }

    private static func uniqueOutputURL(in dir: URL, baseName: String) -> URL {
        let fm = FileManager.default
        let first = dir.appendingPathComponent("\(baseName).xlsx")
        if !fm.fileExists(atPath: first.path) { return first }
        for idx in 2...99 {
            let candidate = dir.appendingPathComponent("\(baseName)_\(idx).xlsx")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent("\(baseName)_\(Int(Date().timeIntervalSince1970)).xlsx")
    }

    private static func openInPreferredSpreadsheetApp(url: URL, preferredBundleID: String?) async -> Bool {
        await MainActor.run {
            let workspace = NSWorkspace.shared
            if let bundleID = preferredBundleID,
               let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                workspace.open([url], withApplicationAt: appURL, configuration: config, completionHandler: nil)
                return true
            }
            return workspace.open(url)
        }
    }

    /// 让强文本模型将客户口述（或增量修改请求 + 当前工作簿 JSON / 真实页面源文本）编译为完整 `SpreadsheetWorkbookSpec`。
    static func planWorkbook(
        request: String,
        existing: SpreadsheetWorkbookSpec?,
        sourceContent: String? = nil,
        missingPriceInSource: Bool = false,
        generator: any GeneratorProvider
    ) async throws -> SpreadsheetWorkbookSpec? {
        let system = """
        You are CPM DIVE's spreadsheet architect. Convert the user's request into a complete, clean, presentation-ready Excel (.xlsx) JSON specification.
        Return STRICT JSON ONLY (no markdown fences, no commentary) matching this exact schema:
        {
          "title": "简短中文文件名（不含扩展名）",
          "summary": "15字以内说明本次创建或修改内容",
          "sheets": [
            {
              "name": "工作表名",
              "rows": [
                ["标题或表头", ...],
                ["数据", 100, "=SUM(B2:B4)"]
              ],
              "merges": ["A1:E1"],
              "freezeHeader": true,
              "autoFilter": false,
              "headerRowIndex": 1,
              "defaultGridBorder": "thin",
              "defaultBorderColor": "#595959",
              "outerBorderStyle": "medium",
              "columnWidths": {},
              "rowHeights": {},
              "styleRules": [
                {
                  "range": "A1:E1",
                  "fontSize": 14,
                  "bold": true,
                  "fontColor": "#FFFFFF",
                  "fillColor": "#1F4E78",
                  "horizontalAlign": "center",
                  "verticalAlign": "center",
                  "wrapText": true,
                  "borderStyle": "thin",
                  "borderColor": "#595959",
                  "outerBorderStyle": "medium",
                  "numberFormat": "#,##0.00"
                }
              ]
            }
          ]
        }

        Rules:
        - Output COMPACT single-line minified JSON (no indentation/pretty-printing) so large edits never truncate.
        - Keep styleRules compact: MERGE cells into rectangular ranges (e.g. "A2:H2", "G3:H10"), MAX 10 styleRules per sheet, NEVER emit one styleRule per cell, and OMIT null/default fields.
        - Use real Excel formulas (English uppercase starting with "=", e.g. "=SUM(B2:B6)", "=AVERAGE(C2:C6)", "=B2*C2") when numeric data exists. Never write pseudo-formulas.
        - Unless the user explicitly asks for no borders, always set "defaultGridBorder": "thin" so every cell has crisp visible grid borders in WPS/Excel; use "outerBorderStyle": "medium" for clean report framing when appropriate.
        - If row 1 is a merged title banner (e.g. merges ["A1:E1"]), put column headers on row 2 and set "headerRowIndex": 2, and style row 1 with larger bold font (14–16pt).
        - For totals/summary rows, add a styleRule with bold: true and light accent fillColor (e.g. "#F2F2F2" or "#D9E1F2").
        - For money/amount columns use numberFormat "#,##0.00" or "¥#,##0.00"; for percentages use "0.0%".
        - Valid border styles: "none", "thin", "medium", "thick", "dashed", "dotted", "double".
        - Valid alignments: horizontalAlign ("left"|"center"|"right"), verticalAlign ("top"|"center"|"bottom").
        - When EXISTING_WORKBOOK_JSON is provided, PRESERVE all existing names, rows, formulas, and untouched sheets verbatim — apply ONLY the user's requested incremental edits cleanly.
        - STRICT FACT INTEGRITY: When SOURCE_CONTENT is provided, extract ONLY real facts, product names, models, specs, and prices explicitly present in SOURCE_CONTENT (focusing on the latest assistant reply if it is a chat transcript). NEVER estimate, guess, or recall from memory any price, model, or specification not written in SOURCE_CONTENT. If a requested price or spec is missing from SOURCE_CONTENT, write "页面未标注（待核实）" in that cell and mention missing prices in "summary".
        """

        var promptSections: [String] = []
        if let existing,
           let encoded = try? JSONEncoder().encode(existing),
           let jsonText = String(data: encoded, encoding: .utf8) {
            promptSections.append("EXISTING_WORKBOOK_JSON:\n\(jsonText)")
        }
        if let sourceContent, !sourceContent.isEmpty {
            promptSections.append("SOURCE_CONTENT:\n\(sourceContent)")
        }
        if missingPriceInSource {
            promptSections.append("CRITICAL_PRICE_WARNING: SOURCE_CONTENT contains NO explicit prices. Do NOT invent or estimate any numbers for price/quote/cost columns; fill every missing price cell with \"页面未标注（待核实）\" and note this in summary.")
        }
        if promptSections.isEmpty {
            promptSections.append(request)
        } else {
            promptSections.append("USER_REQUEST:\n\(request)")
        }
        let userPrompt = promptSections.joined(separator: "\n\n")

        // GeneratorFallback 在首字超时时不自动切换备选模型；这里显式按优先级逐个尝试（带 12s 首字超时守护）。
        // 对 DeepSeek 显式传 reasoningEffort="none" 关闭耗时思考链，1-3 秒直出完整 JSON 且不挤占输出 token；
        // 对 Gemini 等其余模型保持 nil，允许按原生 effortLadder 自动回退。
        let candidates = (generator as? GeneratorFallback)?.generators ?? [generator]
        for (idx, candidate) in candidates.enumerated() {
            if Task.isCancelled { return nil }
            let isDeepSeek = candidate.id.rawValue.lowercased().contains("deepseek")
            let candidateReq = GenerationRequest(
                messages: [
                    ChatMessage(role: .system, content: [.text(system)]),
                    ChatMessage(role: .user, content: [.text(userPrompt)]),
                ],
                maxOutputTokens: 8_192,
                temperature: 0.15,
                reasoningEffort: isDeepSeek ? "none" : nil
            )
            let attempt = await collectTextWithFirstByteTimeout(
                generator: candidate,
                request: candidateReq,
                firstTextTimeout: .seconds(12),
                totalTimeout: .seconds(35)
            )
            if let parsed = parseWorkbookSpec(attempt.text), !parsed.sheets.isEmpty {
                ShortcutTrace.log("spreadsheet-pipeline plan ok provider=\(candidate.id.rawValue) attempt=\(idx + 1)/\(candidates.count) rawChars=\(attempt.text.count) sheets=\(parsed.sheets.count)")
                return parsed
            }
            let parseDiag = diagnoseJSONFailure(attempt.text)
            let reason = attempt.failureReason ?? parseDiag
            ShortcutTrace.log(
                "spreadsheet-pipeline plan retry provider=\(candidate.id.rawValue) attempt=\(idx + 1)/\(candidates.count) reason=\(reason) rawChars=\(attempt.text.count)",
                level: .warning
            )
            // 若模型因样式展开过长导致 JSON 截断，立即以极简合并规则向同一模型补跑 1 次，避免跌回低效 GUI 盲点。
            if reason == "json_truncated", !Task.isCancelled {
                let compactRetryPrompt = """
                \(userPrompt)

                CRITICAL: Your previous JSON output was truncated because it was too verbose.
                Regenerate STRICT MINIFIED single-line JSON with NO whitespace indentation, at most 6 merged-range styleRules per sheet (never per-cell rules), and omit all null/default fields.
                """
                let retryReq = GenerationRequest(
                    messages: [
                        ChatMessage(role: .system, content: [.text(system)]),
                        ChatMessage(role: .user, content: [.text(compactRetryPrompt)]),
                    ],
                    maxOutputTokens: 8_192,
                    temperature: 0.1,
                    reasoningEffort: isDeepSeek ? "none" : nil
                )
                let retryAttempt = await collectTextWithFirstByteTimeout(
                    generator: candidate,
                    request: retryReq,
                    firstTextTimeout: .seconds(12),
                    totalTimeout: .seconds(30)
                )
                if let parsed = parseWorkbookSpec(retryAttempt.text), !parsed.sheets.isEmpty {
                    ShortcutTrace.log("spreadsheet-pipeline plan ok-compact-retry provider=\(candidate.id.rawValue) rawChars=\(retryAttempt.text.count) sheets=\(parsed.sheets.count)")
                    return parsed
                }
                ShortcutTrace.log(
                    "spreadsheet-pipeline plan compact-retry failed provider=\(candidate.id.rawValue) reason=\(retryAttempt.failureReason ?? diagnoseJSONFailure(retryAttempt.text)) rawChars=\(retryAttempt.text.count)",
                    level: .warning
                )
            }
        }
        return nil
    }

    private static func collectTextWithFirstByteTimeout(
        generator: any GeneratorProvider,
        request: GenerationRequest,
        firstTextTimeout: Duration,
        totalTimeout: Duration
    ) async -> (text: String, failureReason: String?) {
        final class StateBox: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<(text: String, gotFirst: Bool, reason: String?)>(
                initialState: ("", false, nil)
            )
            func append(_ delta: String) {
                lock.withLock {
                    if !delta.isEmpty { $0.gotFirst = true }
                    $0.text += delta
                }
            }
            var gotFirst: Bool { lock.withLock { $0.gotFirst } }
            func setReasonIfEmpty(_ reason: String) {
                lock.withLock {
                    if $0.reason == nil { $0.reason = reason }
                }
            }
            func snapshot() -> (String, String?) {
                lock.withLock { ($0.text, $0.reason) }
            }
        }

        let box = StateBox()
        let streamTask = Task {
            do {
                for try await event in generator.generate(request) {
                    if Task.isCancelled { break }
                    if case let .textDelta(delta) = event {
                        box.append(delta)
                    }
                }
            } catch {
                if case let CPMDiveError.http(status, _) = error {
                    box.setReasonIfEmpty("http_\(status)")
                } else {
                    box.setReasonIfEmpty(ShortcutTrace.describe(error))
                }
            }
        }
        let firstByteGuard = Task {
            try? await Task.sleep(for: firstTextTimeout)
            guard !Task.isCancelled else { return }
            if !box.gotFirst {
                box.setReasonIfEmpty("timeout-firstText")
                streamTask.cancel()
            }
        }
        let totalGuard = Task {
            try? await Task.sleep(for: totalTimeout)
            guard !Task.isCancelled else { return }
            box.setReasonIfEmpty("timeout-total")
            streamTask.cancel()
        }
        await streamTask.value
        firstByteGuard.cancel()
        totalGuard.cancel()
        let (text, reason) = box.snapshot()
        return (text, reason)
    }

    /// 容错解析模型输出的 JSON（兼容偶发 Markdown 围栏、尾部逗号与前后空白）。
    public static func parseWorkbookSpec(_ raw: String) -> SpreadsheetWorkbookSpec? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^```(?:json)?\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}"),
              start <= end else { return nil }
        let slice = String(cleaned[start...end])
        if let data = slice.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(SpreadsheetWorkbookSpec.self, from: data) {
            return decoded
        }
        // 二次容错：移除对象/数组末尾多余逗号（常见 LLM 输出瑕疵）。
        let sanitized = slice.replacingOccurrences(
            of: #",\s*([}\]])"#,
            with: "$1",
            options: .regularExpression
        )
        guard let data = sanitized.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(SpreadsheetWorkbookSpec.self, from: data)
    }

    private static func diagnoseJSONFailure(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "empty_output" }
        guard trimmed.contains("{") else { return "no_json_object" }
        let opens = trimmed.filter { $0 == "{" }.count
        let closes = trimmed.filter { $0 == "}" }.count
        if opens > closes { return "json_truncated" }
        return "json_parse"
    }
}
