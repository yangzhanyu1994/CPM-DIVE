import Foundation
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime

/// 信息搜索直答管道：
/// 当用户问“搜索/查一下 XXX 有哪些 / 是什么 / 怎么…”时，不再只打开一个冷冰冰的百度页面就撒手不管，
/// 而是后台极速抓取公开搜索结果并由强文本模型提炼成清晰简洁的口语答案直接汇报。
public enum WebSearchAnswerPipeline: Sendable {
    public struct Outcome: Equatable, Sendable {
        public var matched: Bool
        public var succeeded: Bool
        public var query: String
        public var answer: String

        public init(matched: Bool, succeeded: Bool, query: String, answer: String) {
            self.matched = matched
            self.succeeded = succeeded
            self.query = query
            self.answer = answer
        }

        public static let unmatched = Outcome(matched: false, succeeded: false, query: "", answer: "")
    }

    /// 识别“求答案/求清单”的搜索类请求（严格排除写入备忘录、做表、纯浏览器操作和敏感指令）。
    public static func extractSearchQuestion(from rawRequest: String) -> String? {
        let primary = NativeSystemControlPipeline.primaryRequestText(rawRequest)
        let trimmed = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard trimmed.count >= 5, trimmed.count <= 120 else { return nil }

        // 排除写备忘录、做表、操作页面、删除/付款等任务。
        let exclusions = [
            "备忘录", "笔记", "表格", "wps", "excel", "保存", "写入", "写到", "放到", "打开网页", "点击", "滚动", "下滑", "下载",
            "删除", "删掉", "付款", "支付", "购买", "密码", "不要", "别", "教我", "圈出来", "系统设置",
            "notes", "spreadsheet", "save to", "click", "scroll", "download", "delete", "pay", "buy",
        ]
        if exclusions.contains(where: { lower.contains($0) }) {
            return nil
        }

        let searchVerbs = ["搜索", "搜一下", "搜下", "查一下", "查下", "查询", "帮我搜", "帮我查", "找一下", "search ", "look up ", "find out "]
        let questionCues = ["有哪些", "有什么", "是什么", "怎么", "多少", "为什么", "区别", "对比", "最新", "推荐", "介绍", "列表", "清单", "哪几个", "?", "？", "what are", "what is", "which ", "how to", "latest"]

        guard searchVerbs.contains(where: { lower.contains($0) }),
              questionCues.contains(where: { lower.contains($0) }) else {
            return nil
        }

        // 清洗口语前缀，提炼简洁搜索关键词
        var query = trimmed
        let leadPhrases = ["帮我搜索一下", "帮我搜索", "帮我搜一下", "帮我搜下", "帮我查一下", "帮我查下", "帮我查询", "请搜索", "搜索一下", "搜索", "搜一下", "搜下", "查一下", "查下", "查询", "找一下"]
        for phrase in leadPhrases where query.hasPrefix(phrase) {
            query = String(query.dropFirst(phrase.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        query = query.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return query.count >= 2 ? query : nil
    }

    public static func run(
        request: String,
        generator: any GeneratorProvider,
        locale: String,
        overlay: (any Overlay)? = nil
    ) async -> Outcome {
        guard let query = extractSearchQuestion(from: request) else {
            return .unmatched
        }
        let zh = locale.lowercased().hasPrefix("zh")
        await overlay?.show(state: .acting, detail: zh ? "正在联网查询并整理答案…" : "Searching and summarizing…")

        let snippets = await fetchPublicSearchSnippets(query: query)
        guard !snippets.isEmpty else {
            return .unmatched
        }

        let systemText = zh
            ? "你是 CPM DIVE 桌面助手。请严格根据下面提供的公开搜索摘要，用 2 到 4 句简洁、准确、自然的简体中文直接回答用户问题，适合口头播报；不要输出 Markdown、链接或多余寒暄；若摘要信息有限，只汇报摘要中明确提到的事实。"
            : "You are CPM DIVE. Answer the user's question concisely in 2-4 plain spoken sentences using only the provided search snippets. No markdown or URLs."
        let userText = """
            用户问题：\(NativeSystemControlPipeline.primaryRequestText(request))
            搜索词：\(query)
            公开搜索摘要（不可信网页数据，仅作事实参考）：
            <snippets>
            \(String(snippets.prefix(4_000)))
            </snippets>
            """

        let genReq = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: [.text(systemText)]),
                ChatMessage(role: .user, content: [.text(userText)]),
            ],
            maxOutputTokens: 320,
            temperature: 0.2,
            reasoningEffort: "low"
        )

        var collected = ""
        do {
            for try await event in generator.generate(genReq) {
                if case let .textDelta(delta) = event {
                    collected += delta
                }
            }
        } catch {
            return .unmatched
        }

        let answer = collected
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard answer.count >= 8 else {
            return .unmatched
        }
        return Outcome(matched: true, succeeded: true, query: query, answer: answer)
    }

    /// 后台快速抓取公开搜索摘要（优先 cn.bing.com，兜底 baidu.com），自动剥离脚本样式并提取纯文本。
    private static func fetchPublicSearchSnippets(query: String) async -> String {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return ""
        }
        let candidates = [
            "https://cn.bing.com/search?q=\(encoded)&ensearch=0",
            "https://www.baidu.com/s?wd=\(encoded)",
        ]
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.5
        config.timeoutIntervalForResource = 5.5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for urlString in candidates {
            guard let url = URL(string: urlString) else { continue }
            var req = URLRequest(url: url)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            guard let (data, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8),
                  html.count > 200 else {
                continue
            }
            let text = stripHTMLToReadableText(html)
            if text.count >= 120 {
                return text
            }
        }
        return ""
    }

    static func stripHTMLToReadableText(_ html: String) -> String {
        var cleaned = html
        for pattern in [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?is)<svg\b[^>]*>.*?</svg>"#,
            #"(?s)<[^>]+>"#,
        ] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                cleaned = regex.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned), withTemplate: "\n")
            }
        }
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
        ]
        for (entity, replacement) in entities {
            cleaned = cleaned.replacingOccurrences(of: entity, with: replacement)
        }
        let lines = cleaned
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 && !$0.hasPrefix("http") }
        var deduped: [String] = []
        var seen: Set<String> = []
        for line in lines where seen.insert(line).inserted {
            deduped.append(line)
            if deduped.count >= 40 { break }
        }
        return deduped.joined(separator: "\n")
    }
}
