import AppKit
import ApplicationServices
import Foundation
import CPMDiveCore

/// 前台页面或公网网页的脱敏文本快照，用于让模型直接读取完整页面内容而非依赖低分辨率截屏猜小字。
public struct PageContentSnapshot: Equatable, Sendable {
    public var app: String
    public var title: String
    public var url: String?
    public var text: String

    public init(app: String, title: String, url: String? = nil, text: String) {
        self.app = app
        self.title = title
        self.url = url
        self.text = text
    }
}

/// 读取当前前台浏览器/应用页面的完整可见文本，并提供带 SSRF 防护的只读 HTTPS 网页文本抓取兜底。
public enum AXPageContentReader: Sendable {
    /// 读取前台外部应用（优先 `AXWebArea`，否则焦点窗口）的标题、URL 与去重正文文本。
    /// 自动跳过自身进程、密码管理器与安全密码输入框，受严格时间与字符上限约束，绝不写内容进日志。
    public static func readFrontPage(
        maxCharacters: Int = 6_000,
        timeoutSeconds: Double = 0.65
    ) -> PageContentSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        let bundleID = front.bundleIdentifier
        let appName = front.localizedName ?? bundleID ?? ""
        if KnownApplications.isPasswordManager(bundleID, name: appName) { return nil }

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int((timeoutSeconds * 1000).rounded())))
        let appElement = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.12)

        guard let focusedWindow = elementAttribute(appElement, kAXFocusedWindowAttribute as String)
                ?? elementsAttribute(appElement, kAXWindowsAttribute as String).first else {
            return nil
        }

        let windowTitle = stringAttribute(focusedWindow, kAXTitleAttribute as String) ?? ""
        let webArea = findWebArea(in: focusedWindow, deadline: deadline)
        let root = webArea ?? focusedWindow
        let pageTitle = (webArea.flatMap { stringAttribute($0, kAXTitleAttribute as String) })
            .flatMap { $0.isEmpty ? nil : $0 } ?? windowTitle
        let pageURL = webArea.flatMap { urlAttribute($0) }
            ?? stringAttribute(focusedWindow, kAXDocumentAttribute as String).flatMap { $0.hasPrefix("http") ? $0 : nil }

        let collected = collectVisibleText(from: root, maxCharacters: maxCharacters, deadline: deadline)
        let redactedText = Redactor.redact(collected)
        let redactedTitle = Redactor.redact(pageTitle)
        guard !redactedText.isEmpty || pageURL != nil else { return nil }
        return PageContentSnapshot(
            app: appName,
            title: redactedTitle,
            url: pageURL,
            text: redactedText
        )
    }

    /// 只读抓取公开 HTTPS 网页并清洗为纯文本（无 Cookie/凭据、严格拦截内网与环回地址）。
    public static func fetchPublicWebPage(
        urlString: String,
        maxCharacters: Int = 5_000
    ) async -> PageContentSnapshot? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), isSafePublicHTTPSURL(url) else { return nil }

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "GET"
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            if let finalURL = http.url, !isSafePublicHTTPSURL(finalURL) { return nil }
            let limitedData = data.prefix(512_000)
            let html = String(data: limitedData, encoding: .utf8)
                ?? String(data: limitedData, encoding: .isoLatin1)
                ?? ""
            guard !html.isEmpty else { return nil }
            let extracted = extractPlainText(fromHTML: html, maxCharacters: maxCharacters)
            guard !extracted.text.isEmpty else { return nil }
            return PageContentSnapshot(
                app: "Web",
                title: Redactor.redact(extracted.title),
                url: (http.url ?? url).absoluteString,
                text: Redactor.redact(extracted.text)
            )
        } catch {
            return nil
        }
    }

    /// 校验 URL 为允许只读抓取的公开 HTTPS 地址，拦截内网段、环回地址、本地域名与非 HTTPS 协议。
    public static func isSafePublicHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".internal") || host.hasSuffix(".localhost") {
            return false
        }
        if host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("[::1]") {
            return false
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
            let a = octets[0], b = octets[1]
            if a == 0 || a == 10 || a == 127 { return false }
            if a == 169 && b == 254 { return false }
            if a == 172 && (16...31).contains(b) { return false }
            if a == 192 && b == 168 { return false }
            if a == 100 && (64...127).contains(b) { return false }
        }
        return true
    }

    /// 将原始 HTML 清洗为紧凑可读正文与标题（移除脚本、样式、SVG 与多余空白）。
    public static func extractPlainText(fromHTML html: String, maxCharacters: Int = 5_000) -> (title: String, text: String) {
        let title = firstRegexCapture(in: html, pattern: #"(?is)<title[^>]*>(.*?)</title>"#)
            .map(decodeHTMLEntities)
            .map { $0.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? ""

        var cleaned = html
        for stripPattern in [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?is)<svg\b[^>]*>.*?</svg>"#,
            #"(?is)<!--.*?-->"#,
        ] {
            cleaned = cleaned.replacingOccurrences(of: stripPattern, with: " ", options: .regularExpression)
        }
        cleaned = cleaned.replacingOccurrences(
            of: #"(?i)</?(p|div|li|tr|h[1-6]|br|section|article|header|footer|nav|dd|dt)\b[^>]*>"#,
            with: "\n",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(of: #"(?s)<[^>]+>"#, with: " ", options: .regularExpression)
        cleaned = decodeHTMLEntities(cleaned)

        var lines: [String] = []
        var seen: Set<String> = []
        var totalChars = 0
        for rawLine in cleaned.components(separatedBy: .newlines) {
            let line = rawLine.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, seen.insert(line).inserted else { continue }
            if totalChars + line.count + 1 > maxCharacters {
                let remaining = max(0, maxCharacters - totalChars)
                if remaining > 12 { lines.append(String(line.prefix(remaining))) }
                break
            }
            lines.append(line)
            totalChars += line.count + 1
        }
        return (title, lines.joined(separator: "\n"))
    }

    // MARK: - Private AX traversal

    private static func findWebArea(in window: AXUIElement, deadline: ContinuousClock.Instant) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 80, ContinuousClock.now < deadline {
            let (node, depth) = queue.removeFirst()
            visited += 1
            if stringAttribute(node, kAXRoleAttribute as String) == "AXWebArea" {
                return node
            }
            guard depth < 6 else { continue }
            for child in elementsAttribute(node, kAXChildrenAttribute as String).prefix(20) {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    private static func collectVisibleText(
        from root: AXUIElement,
        maxCharacters: Int,
        deadline: ContinuousClock.Instant
    ) -> String {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var lines: [String] = []
        var seen: Set<String> = []
        var visited = 0
        var totalChars = 0

        let textRoles: Set<String> = [
            "AXStaticText", "AXLink", "AXHeading", "AXButton", "AXCell", "AXRow", "AXTextArea", "AXMenuItem", "AXTab",
        ]

        while !queue.isEmpty, visited < 2_000, totalChars < maxCharacters, ContinuousClock.now < deadline {
            let (node, depth) = queue.removeFirst()
            visited += 1
            let subrole = stringAttribute(node, kAXSubroleAttribute as String)
            if subrole == (kAXSecureTextFieldSubrole as String) { continue }
            let role = stringAttribute(node, kAXRoleAttribute as String) ?? ""
            if role == "AXSecureTextField" { continue }

            if textRoles.contains(role) {
                let candidates = [
                    stringAttribute(node, kAXTitleAttribute as String),
                    stringAttribute(node, kAXValueAttribute as String),
                    stringAttribute(node, kAXDescriptionAttribute as String),
                ]
                for candidate in candidates {
                    guard let raw = candidate else { continue }
                    let cleaned = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard cleaned.count >= 2, seen.insert(cleaned).inserted else { continue }
                    if totalChars + cleaned.count + 1 > maxCharacters {
                        let remain = max(0, maxCharacters - totalChars)
                        if remain > 12 { lines.append(String(cleaned.prefix(remain))) }
                        return lines.joined(separator: "\n")
                    }
                    lines.append(cleaned)
                    totalChars += cleaned.count + 1
                    break
                }
            }

            guard depth < 16 else { continue }
            for child in elementsAttribute(node, kAXChildrenAttribute as String).prefix(80) {
                queue.append((child, depth + 1))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, 0.06)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func elementsAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        AXUIElementSetMessagingTimeout(element, 0.06)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let array = value as? [AnyObject] else {
            return []
        }
        return array.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? unsafeDowncast(item, to: AXUIElement.self) : nil
        }
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.04)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func urlAttribute(_ element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.05)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &value) == .success else { return nil }
        if let url = value as? URL { return url.absoluteString }
        if let str = value as? String, !str.isEmpty { return str }
        return nil
    }

    private static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}
