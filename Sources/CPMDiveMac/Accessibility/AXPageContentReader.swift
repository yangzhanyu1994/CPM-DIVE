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
    /// 稳定页面身份（由进程、窗口/文档元素哈希与规范化 URL 组成），用于防滚动期间同浏览器切标签页混入异源正文。
    public var pageIdentity: String?
    /// 可信的可见文本区屏幕坐标（左上角 y 向下全局坐标系）；无法可靠读出时为 `nil`，绝不伪造坐标。
    public var visibleRegionCenter: Point?

    public init(
        app: String,
        title: String,
        url: String? = nil,
        text: String,
        pageIdentity: String? = nil,
        visibleRegionCenter: Point? = nil
    ) {
        self.app = app
        self.title = title
        self.url = url
        self.text = text
        self.pageIdentity = pageIdentity
        self.visibleRegionCenter = visibleRegionCenter
    }
}

/// 读取当前前台或后台浏览器页面的完整可见正文，并提供自动翻屏拼接与带 SSRF 防护的只读 HTTPS 网页正文抓取。
public enum AXPageContentReader: Sendable {
    /// 支持后台直读的常见 macOS 浏览器 Bundle ID（按常用优先级排序）。
    private static let browserBundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.apple.Safari",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser",
        "com.brave.Browser",
        "org.mozilla.firefox",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
    ]

    /// 判断 Bundle ID 是否为已知浏览器。
    public static func isBrowserBundleID(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return browserBundleIDs.contains(bundleID)
    }

    /// 读取前台外部应用（优先 `AXWebArea`，否则焦点窗口）的标题、URL 与去重正文文本。
    /// 自动跳过自身进程、密码管理器与安全密码输入框，受严格时间与字符上限约束，绝不写内容进日志。
    public static func readFrontPage(
        maxCharacters: Int = 14_000,
        timeoutSeconds: Double = 1.1
    ) -> PageContentSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return readPage(from: front, maxCharacters: maxCharacters, timeoutSeconds: timeoutSeconds)
    }

    /// 读取当前前台或后台运行中的浏览器网页正文（用于已切换至备忘录/文档后仍需直接回读浏览器网页的场景）。
    public static func readActiveBrowserPage(
        maxCharacters: Int = 14_000,
        timeoutSeconds: Double = 1.1
    ) -> PageContentSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ownPID,
           isBrowserBundleID(front.bundleIdentifier),
           let snap = readPage(from: front, maxCharacters: maxCharacters, timeoutSeconds: timeoutSeconds) {
            return snap
        }
        let runningBrowsers = NSWorkspace.shared.runningApplications.filter { app in
            app.processIdentifier != ownPID
                && !app.isTerminated
                && !app.isHidden
                && isBrowserBundleID(app.bundleIdentifier)
        }
        for browser in runningBrowsers {
            if let snap = readPage(from: browser, maxCharacters: maxCharacters, timeoutSeconds: timeoutSeconds),
               snap.url != nil || snap.text.count >= 40 {
                return snap
            }
        }
        return nil
    }

    /// 读取指定 Bundle ID 集合对应的前台或后台运行应用窗口正文（如直接回读 ChatGPT/Codex 对话结果）。
    public static func readPage(
        forBundleIdentifiers bundleIDs: Set<String>,
        maxCharacters: Int = 14_000,
        timeoutSeconds: Double = 1.4
    ) -> PageContentSnapshot? {
        guard AXIsProcessTrusted(), !bundleIDs.isEmpty else { return nil }
        let normalized = Set(bundleIDs.map { $0.lowercased() })
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ownPID,
           let id = front.bundleIdentifier?.lowercased(),
           normalized.contains(id),
           let snap = readPage(from: front, maxCharacters: maxCharacters, timeoutSeconds: timeoutSeconds) {
            return snap
        }
        let matching = NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != ownPID, !app.isTerminated, !app.isHidden,
                  let id = app.bundleIdentifier?.lowercased() else { return false }
            return normalized.contains(id)
        }
        for app in matching {
            if let snap = readPage(from: app, maxCharacters: maxCharacters, timeoutSeconds: timeoutSeconds),
               snap.text.count >= 20 {
                return snap
            }
        }
        return nil
    }

    /// 规范化 URL（去掉 fragment 与尾部斜杠差异、小写 scheme/host），用于比对同一页面与来源一致性。
    public static func normalizedURLString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var comps = URLComponents(string: trimmed) else { return nil }
        comps.scheme = comps.scheme?.lowercased()
        comps.host = comps.host?.lowercased()
        comps.fragment = nil
        if comps.path.count > 1, comps.path.hasSuffix("/") {
            comps.path.removeLast()
        }
        return comps.string
    }

    /// 校验两个快照是否严格来自同一页面/标签页：若存在明确页面身份或 URL，必须完全一致；
    /// 若双方均缺少稳定身份且标题变化，同样判定已切页（fail-closed）。
    public static func samePageIdentity(_ lhs: PageContentSnapshot, _ rhs: PageContentSnapshot) -> Bool {
        if let idA = lhs.pageIdentity, let idB = rhs.pageIdentity {
            return idA == idB
        }
        let urlA = normalizedURLString(lhs.url)
        let urlB = normalizedURLString(rhs.url)
        if urlA != nil || urlB != nil {
            return urlA != nil && urlA == urlB
        }
        return !lhs.title.isEmpty && lhs.title == rhs.title && lhs.app == rhs.app
    }

    /// 校验两个 URL 是否属于同一主域来源（例如防止 `aqara.cn` 补采重定向到第三方域名后被当作同源合并）。
    public static func sameOriginHost(urlA: String?, urlB: String?) -> Bool {
        guard let rawA = urlA, let rawB = urlB,
              let hostA = URL(string: rawA)?.host?.lowercased(),
              let hostB = URL(string: rawB)?.host?.lowercased(),
              !hostA.isEmpty, !hostB.isEmpty else {
            return false
        }
        if hostA == hostB { return true }
        let bareA = hostA.hasPrefix("www.") ? String(hostA.dropFirst(4)) : hostA
        let bareB = hostB.hasPrefix("www.") ? String(hostB.dropFirst(4)) : hostB
        if bareA == bareB { return true }
        return bareA.hasSuffix("." + bareB) || bareB.hasSuffix("." + bareA)
    }

    /// 共用的公开 HTML 补采择优合并（第六轮 P2-3）：
    /// 供实时 `browser` / `scroll_read` / 普通读页与备忘录管道共同复用。
    /// 仅当补采结果的最终 URL 与原页面同源（`sameOriginHost`）且内容确实更优时才采用，
    /// 跨站重定向时安全保留已核实的原 `base` 正文，绝不把异源正文张冠李戴为原网址！
    public static func mergeVerifiedFetchedHTML(
        base: PageContentSnapshot,
        fetched: PageContentSnapshot?
    ) -> (snapshot: PageContentSnapshot, usedHTML: Bool) {
        guard let fetched,
              let baseURL = base.url,
              sameOriginHost(urlA: baseURL, urlB: fetched.url),
              shouldPreferFetchedHTML(axText: base.text, fetchedText: fetched.text) else {
            return (base, false)
        }
        let merged = PageContentSnapshot(
            app: base.app,
            title: base.title.isEmpty ? fetched.title : base.title,
            url: fetched.url ?? baseURL,
            text: fetched.text,
            pageIdentity: base.pageIdentity,
            visibleRegionCenter: base.visibleRegionCenter
        )
        return (merged, true)
    }

    /// 可测试的滚屏拼接核心：
    /// 1. 若传入 `expectedPage`（初读/导航确认的锚点页），在**第一次滚动前**即核实 `samePageIdentity(expectedPage, initial)`，
    ///    一旦在切前台或等待期间已变成页面 B，立即返回 `nil` 且对页面 B 发送 **0 次滚动**！
    /// 2. 每次滚动后继续核实仍停在同一页面/标签页，切换则立即丢弃混合结果返回 `nil`。
    public static func collectScrolledSnapshots(
        initial: PageContentSnapshot,
        expectedPage: PageContentSnapshot? = nil,
        maxCharacters: Int = 14_000,
        maxScrollSteps: Int = 4,
        scrollAndRead: @Sendable () async -> PageContentSnapshot?
    ) async -> PageContentSnapshot? {
        if let expectedPage, !samePageIdentity(expectedPage, initial) {
            return nil
        }
        var mergedLines: [String] = []
        var seen: Set<String> = []
        var totalChars = 0

        func appendLines(from text: String) -> Int {
            var addedChars = 0
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, seen.insert(line).inserted else { continue }
                if totalChars + line.count + 1 > maxCharacters {
                    let remain = max(0, maxCharacters - totalChars)
                    if remain > 12 {
                        mergedLines.append(String(line.prefix(remain)))
                        totalChars += remain
                        addedChars += remain
                    }
                    break
                }
                mergedLines.append(line)
                totalChars += line.count + 1
                addedChars += line.count + 1
            }
            return addedChars
        }

        guard !Task.isCancelled else { return nil }
        _ = appendLines(from: initial.text)
        guard maxScrollSteps > 0, totalChars < maxCharacters else {
            return PageContentSnapshot(
                app: initial.app,
                title: initial.title,
                url: initial.url,
                text: mergedLines.joined(separator: "\n"),
                pageIdentity: initial.pageIdentity,
                visibleRegionCenter: initial.visibleRegionCenter
            )
        }

        let anchor = expectedPage ?? initial
        var lastRegion = initial.visibleRegionCenter
        var stalledSteps = 0
        for _ in 0..<maxScrollSteps {
            guard !Task.isCancelled else { return nil }
            if totalChars >= maxCharacters { break }
            guard let next = await scrollAndRead(), !Task.isCancelled else {
                // 滚动期间应用切换、窗口失效或无法读取页面，按无法确认同源丢弃混合结果。
                return nil
            }
            guard samePageIdentity(anchor, next) else {
                // 同一浏览器内切换了标签页或跳转到另一 URL，立即中止并丢弃结果，绝不混入异源页面内容！
                return nil
            }
            lastRegion = next.visibleRegionCenter
            let added = appendLines(from: next.text)
            if added < 40 {
                stalledSteps += 1
                if stalledSteps >= 2 { break }
            } else {
                stalledSteps = 0
            }
        }

        return PageContentSnapshot(
            app: initial.app,
            title: initial.title,
            url: initial.url,
            text: mergedLines.joined(separator: "\n"),
            pageIdentity: initial.pageIdentity,
            visibleRegionCenter: lastRegion
        )
    }

    /// 针对动态/懒加载长网页，在前台正文区域自动平滑向下翻屏多屏并去重拼接正文文本。
    /// 若提供 `expectedPage`，在发出任何滚轮事件前先核实前台仍为该锚点页，不匹配立即返回 `nil`（0 次滚动）。
    /// 若提供 `onScrollPoint`，每次真正发送滚轮前汇报实际滚动屏幕坐标以驱动可见光标跟随。
    public static func readFrontPageWithScrolling(
        maxCharacters: Int = 14_000,
        maxScrollSteps: Int = 4,
        stepWaitMilliseconds: Int = 380,
        expectedPage: PageContentSnapshot? = nil,
        onReadingPoint: (@Sendable (Point) async -> Void)? = nil,
        isAuthorized: (@Sendable () async -> Bool)? = nil,
        onScrollPoint: (@Sendable (Point) async -> Void)? = nil
    ) async -> PageContentSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        let bundleID = front.bundleIdentifier
        let appName = front.localizedName ?? bundleID ?? ""
        if KnownApplications.isPasswordManager(bundleID, name: appName) { return nil }

        guard let initial = readPage(from: front, maxCharacters: maxCharacters, timeoutSeconds: 1.0) else {
            return nil
        }
        if let expectedPage, !samePageIdentity(expectedPage, initial) {
            return nil
        }
        let targetPID = front.processIdentifier
        let anchor = expectedPage ?? initial
        if let point = initial.visibleRegionCenter, !Task.isCancelled {
            await onReadingPoint?(point)
        }
        guard !Task.isCancelled else { return nil }
        guard maxScrollSteps > 0 else { return initial }
        // Readers without usable bounds may still supply text, but never receive a wheel event.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else { return nil }
        guard let (currentPage, _) = scrollTarget(for: front) else { return Task.isCancelled ? nil : initial }
        guard samePageIdentity(anchor, currentPage) else { return nil }
        return await collectScrolledSnapshots(
            initial: initial, expectedPage: anchor, maxCharacters: maxCharacters, maxScrollSteps: maxScrollSteps
        ) {
            guard !Task.isCancelled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
                  let (before, proposed) = scrollTarget(for: front),
                  samePageIdentity(anchor, before) else { return nil }
            let posted = await performScrollStep(
                anchor: anchor, proposed: proposed, onScrollPoint: onScrollPoint,
                isAuthorized: isAuthorized,
                resolve: { scrollTarget(for: front) },
                post: { point in
                    await postSmoothDownScroll(
                        at: point,
                        totalDeltaY: -720,
                        targetPID: targetPID,
                        isAuthorized: isAuthorized
                    )
                }
            )
            guard posted else { return nil }
            let waited = await waitCancellable(
                totalMilliseconds: stepWaitMilliseconds,
                sliceMilliseconds: 40,
                isAuthorized: isAuthorized
            )
            guard waited else { return nil }
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
                  let next = readPage(from: front, maxCharacters: maxCharacters, timeoutSeconds: 0.9),
                  samePageIdentity(anchor, next) else { return nil }
            if let point = next.visibleRegionCenter, !Task.isCancelled {
                await onReadingPoint?(point)
            }
            return Task.isCancelled ? nil : next
        }
    }

    /// 将滚屏后的整段阻塞等待拆分为可取消的小段（默认 40ms/段），在取消或接管时立刻退出而不白等整段耗时。
    static func waitCancellable(
        totalMilliseconds: Int,
        sliceMilliseconds: Int = 40,
        isAuthorized: (@Sendable () async -> Bool)? = nil,
        sleepSlice: (@Sendable (Int) async throws -> Void)? = nil
    ) async -> Bool {
        guard totalMilliseconds > 0 else { return !Task.isCancelled }
        let slice = max(5, sliceMilliseconds)
        var remaining = totalMilliseconds
        while remaining > 0 {
            if Task.isCancelled { return false }
            if let isAuthorized, !(await isAuthorized()) { return false }
            let chunk = min(slice, remaining)
            do {
                if let sleepSlice {
                    try await sleepSlice(chunk)
                } else {
                    try await Task.sleep(for: .milliseconds(chunk))
                }
            } catch {
                return false
            }
            remaining -= chunk
        }
        if Task.isCancelled { return false }
        if let isAuthorized, !(await isAuthorized()) { return false }
        return true
    }

    // All suspending work precedes the final identity and geometry check.
    static func performScrollStep(
        anchor: PageContentSnapshot, proposed: CGPoint,
        onScrollPoint: (@Sendable (Point) async -> Void)?,
        isAuthorized: (@Sendable () async -> Bool)?,
        resolve: @Sendable () -> (PageContentSnapshot, CGPoint)?,
        post: @Sendable (CGPoint) async -> Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        await onScrollPoint?(Point(x: proposed.x, y: proposed.y))
        guard !Task.isCancelled else { return false }
        if let isAuthorized, !(await isAuthorized()) { return false }
        guard !Task.isCancelled, let (page, point) = resolve(),
              samePageIdentity(anchor, page), point == proposed, !Task.isCancelled else { return false }
        return await post(point)
    }

    /// 只读抓取公开 HTTPS 网页并清洗为紧凑正文（无 Cookie/凭据、严格拦截内网与环回地址）。
    public static func fetchPublicWebPage(
        urlString: String,
        maxCharacters: Int = 14_000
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
            let limitedData = data.prefix(1_024_000)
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

    /// 将原始 HTML 清洗为紧凑可读正文与标题：优先提取 `<article>` / `<main>` 主正文块，剥离导航、页眉、页脚与脚本。
    public static func extractPlainText(fromHTML html: String, maxCharacters: Int = 14_000) -> (title: String, text: String) {
        let title = firstRegexCapture(in: html, pattern: #"(?is)<title[^>]*>(.*?)</title>"#)
            .map(decodeHTMLEntities)
            .map { $0.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? ""

        // 先尝试提取 <article> 或 <main> 主正文，避免导航和推荐栏挤占字符预算。
        let primarySource: String = {
            for containerPattern in [
                #"(?is)<article\b[^>]*>(.*?)</article>"#,
                #"(?is)<main\b[^>]*>(.*?)</main>"#,
            ] {
                if let candidate = firstRegexCapture(in: html, pattern: containerPattern) {
                    let text = cleanHTMLFragment(candidate, stripChromeTags: false, maxCharacters: maxCharacters)
                    if text.count >= 200 {
                        return candidate
                    }
                }
            }
            return html
        }()

        let bodyText = cleanHTMLFragment(
            primarySource,
            stripChromeTags: primarySource.count == html.count,
            maxCharacters: maxCharacters
        )
        return (title, bodyText)
    }

    /// 判断 HTTP 抓取结果是否明显优于 AX 文本（更长且未落入登录墙/人机校验拦截页）。
    public static func shouldPreferFetchedHTML(axText: String, fetchedText: String) -> Bool {
        guard !fetchedText.isEmpty else { return false }
        let lower = fetchedText.lowercased()
        let loginWallHints = [
            "请先登录", "扫码登录", "登录/注册", "sign in to continue", "log in to continue",
            "verify you are human", "just a moment", "enable javascript", "access denied",
        ]
        if fetchedText.count < 800, loginWallHints.contains(where: { lower.contains($0) }) {
            return false
        }
        if axText.count < 250 {
            return fetchedText.count > axText.count
        }
        return fetchedText.count >= axText.count + 240
    }

    // MARK: - Private AX traversal & HTML cleaning

    private static func readPage(
        from app: NSRunningApplication,
        maxCharacters: Int,
        timeoutSeconds: Double
    ) -> PageContentSnapshot? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int((timeoutSeconds * 1000).rounded())))
        guard let context = pageContext(for: app, deadline: deadline) else { return nil }
        var snapshot = context.page
        var regionCenter: Point?
        let collected = collectVisibleText(from: context.root, maxCharacters: maxCharacters, deadline: deadline,
                                           viewport: context.viewport, regionCenter: &regionCenter)
        snapshot.text = Redactor.redact(collected)
        guard !snapshot.text.isEmpty || snapshot.url != nil else { return nil }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            snapshot.visibleRegionCenter = regionCenter
        }
        return snapshot
    }

    // Resolve identity and geometry from the very same window and document. The
    // pre-event check never walks the text tree or waits on a UI callback.
    private static func pageContext(
        for app: NSRunningApplication, deadline: ContinuousClock.Instant, requireFocus: Bool = false
    ) -> (page: PageContentSnapshot, root: AXUIElement, viewport: CGRect?)? {
        guard !Task.isCancelled else { return nil }
        let bundleID = app.bundleIdentifier
        let appName = app.localizedName ?? bundleID ?? ""
        if KnownApplications.isPasswordManager(bundleID, name: appName) { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.14)

        guard let focusedWindow = elementAttribute(appElement, kAXFocusedWindowAttribute as String)
                ?? (requireFocus ? nil : elementsAttribute(appElement, kAXWindowsAttribute as String).first) else {
            return nil
        }

        let windowTitle = stringAttribute(focusedWindow, kAXTitleAttribute as String) ?? ""
        let webArea = findWebArea(in: focusedWindow, deadline: deadline)
        let root = webArea ?? focusedWindow
        let pageTitle = (webArea.flatMap { stringAttribute($0, kAXTitleAttribute as String) })
            .flatMap { $0.isEmpty ? nil : $0 } ?? windowTitle
        let pageURL = webArea.flatMap { urlAttribute($0) }
            ?? stringAttribute(focusedWindow, kAXDocumentAttribute as String).flatMap { $0.hasPrefix("http") ? $0 : nil }

        let viewport = frameAttribute(focusedWindow).flatMap { window in
            frameAttribute(root).map { window.intersection($0) }
        }
        let redactedTitle = Redactor.redact(pageTitle)
        let normURL = normalizedURLString(pageURL) ?? ""
        let docHash = webArea.map { CFHash($0) } ?? 0
        let winHash = CFHash(focusedWindow)
        let identity = "pid:\(app.processIdentifier)#win:\(winHash)#doc:\(docHash)#url:\(normURL)#title:\(redactedTitle)"
        let page = PageContentSnapshot(app: appName, title: redactedTitle, url: pageURL, text: "", pageIdentity: identity)
        return (page, root, viewport)
    }

    private static func scrollTarget(for app: NSRunningApplication) -> (PageContentSnapshot, CGPoint)? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(400))
        guard let context = pageContext(for: app, deadline: deadline, requireFocus: true), let frame = context.viewport,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              !frame.isEmpty, frame.width > 80, frame.height > 80,
              frame.midX.isFinite, frame.midY.isFinite else { return nil }
        return (context.page, CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.56))
    }

    /// 逐片派发平滑滚轮并在每片前重检取消/授权状态，用户接管后立即中止后续滚轮，不阻塞并发线程池。
    static func dispatchScrollChunks(
        _ chunks: [(dx: Int32, dy: Int32)],
        delayMilliseconds: Int = 18,
        stillAuthorized: @Sendable () async -> Bool,
        emit: @Sendable (Int32, Int32) -> Bool
    ) async -> Bool {
        for (index, step) in chunks.enumerated() {
            guard !Task.isCancelled, await stillAuthorized() else { return false }
            guard emit(step.dx, step.dy) else { return false }
            if index + 1 < chunks.count, delayMilliseconds > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMilliseconds)) } catch { return false }
            }
        }
        guard !Task.isCancelled else { return false }
        return await stillAuthorized()
    }

    private static func postSmoothDownScroll(
        at point: CGPoint,
        totalDeltaY: Int32,
        targetPID: pid_t,
        isAuthorized: (@Sendable () async -> Bool)?
    ) async -> Bool {
        let chunks = CGInputMapping.scrollStepDeltas(dx: 0, dy: Double(totalDeltaY))
        return await dispatchScrollChunks(
            chunks,
            stillAuthorized: {
                guard !Task.isCancelled else { return false }
                if let isAuthorized, !(await isAuthorized()) { return false }
                return await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
                }
            },
            emit: { dx, dy in
                guard !Task.isCancelled,
                      let source = CGEventSource(stateID: .combinedSessionState),
                      let event = CGEvent(
                          scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                          wheel1: dy, wheel2: dx, wheel3: 0
                      ) else { return false }
                event.location = point
                event.setIntegerValueField(.eventSourceUserData, value: CGInputMapping.defaultAgentEventTag)
                event.post(tap: .cghidEventTap)
                return true
            }
        )
    }

    // No window-center approximation when AX cannot identify visible text.
    static func readingPoint(textFrame: CGRect, viewport: CGRect) -> Point? {
        guard textFrame.width > 0, textFrame.height > 0, !viewport.isEmpty,
              textFrame.width.isFinite, textFrame.height.isFinite,
              textFrame.minX.isFinite, textFrame.minY.isFinite else { return nil }
        let visible = textFrame.intersection(viewport)
        guard visible.width >= 4, visible.height >= 4, !visible.isNull else { return nil }
        return Point(x: visible.midX, y: visible.midY)
    }

    private static func findWebArea(in window: AXUIElement, deadline: ContinuousClock.Instant) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        while !queue.isEmpty, visited < 120, ContinuousClock.now < deadline {
            let (node, depth) = queue.removeFirst()
            visited += 1
            if stringAttribute(node, kAXRoleAttribute as String) == "AXWebArea" {
                return node
            }
            guard depth < 8 else { continue }
            for child in elementsAttribute(node, kAXChildrenAttribute as String).prefix(24) {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    /// 深度优先（DFS）正文提取：跳过菜单栏/工具栏/标签栏/导航栏噪声，按阅读顺序直达深层段落文本。
    private static func collectVisibleText(
        from root: AXUIElement,
        maxCharacters: Int,
        deadline: ContinuousClock.Instant,
        viewport: CGRect?,
        regionCenter: inout Point?
    ) -> String {
        var remainingFrameQueries = 12
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var lines: [String] = []
        var seen: Set<String> = []
        var visited = 0
        var totalChars = 0

        let skipRoles: Set<String> = [
            "AXMenuBar", "AXMenu", "AXToolbar", "AXTabGroup", "AXScrollBar", "AXPopUpButton", "AXSecureTextField",
        ]
        let skipSubroles: Set<String> = [
            kAXSecureTextFieldSubrole as String, "AXLandmarkNavigation", "AXLandmarkBanner", "AXLandmarkContentInfo",
        ]
        let textRoles: Set<String> = [
            "AXStaticText", "AXHeading", "AXLink", "AXTextArea", "AXCell", "AXRow", "AXButton",
        ]

        while !Task.isCancelled, let (node, depth) = stack.popLast(), visited < 6_000, totalChars < maxCharacters, ContinuousClock.now < deadline {
            visited += 1
            let subrole = stringAttribute(node, kAXSubroleAttribute as String)
            if let subrole, skipSubroles.contains(subrole) { continue }
            let role = stringAttribute(node, kAXRoleAttribute as String) ?? ""
            if skipRoles.contains(role) { continue }

            if textRoles.contains(role) {
                // 正文优先读 Value（AXStaticText / AXTextArea 正文通常在 AXValue），再读 Title 与 Description。
                let candidates = [
                    stringAttribute(node, kAXValueAttribute as String),
                    stringAttribute(node, kAXTitleAttribute as String),
                    stringAttribute(node, kAXDescriptionAttribute as String),
                ]
                for candidate in candidates {
                    guard let raw = candidate else { continue }
                    let cleaned = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard cleaned.count >= 2, seen.insert(cleaned).inserted else { continue }
                    if regionCenter == nil, remainingFrameQueries > 0, let viewport,
                       role == "AXStaticText" || role == "AXHeading" || role == "AXLink" || role == "AXTextArea" {
                        remainingFrameQueries -= 1
                        if let frame = frameAttribute(node) {
                            regionCenter = readingPoint(textFrame: frame, viewport: viewport)
                        }
                    }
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

            guard depth < 28 else { continue }
            let children = elementsAttribute(node, kAXChildrenAttribute as String).prefix(120)
            // 倒序入栈以保持从上到下、从左到右的自然阅读顺序。
            for child in children.reversed() {
                stack.append((child, depth + 1))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func cleanHTMLFragment(_ fragment: String, stripChromeTags: Bool, maxCharacters: Int) -> String {
        var cleaned = fragment
        var stripPatterns = [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?is)<svg\b[^>]*>.*?</svg>"#,
            #"(?is)<!--.*?-->"#,
        ]
        if stripChromeTags {
            stripPatterns.append(contentsOf: [
                #"(?is)<nav\b[^>]*>.*?</nav>"#,
                #"(?is)<header\b[^>]*>.*?</header>"#,
                #"(?is)<footer\b[^>]*>.*?</footer>"#,
                #"(?is)<aside\b[^>]*>.*?</aside>"#,
            ])
        }
        for pattern in stripPatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        cleaned = cleaned.replacingOccurrences(
            of: #"(?i)</?(p|div|li|tr|h[1-6]|br|section|article|header|footer|nav|dd|dt|blockquote|pre)\b[^>]*>"#,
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

    private static func frameAttribute(_ element: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, 0.05)
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posRef, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeDowncast(sizeRef, to: AXValue.self), .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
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
        var result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&ldquo;", with: "“")
            .replacingOccurrences(of: "&rdquo;", with: "”")
            .replacingOccurrences(of: "&mdash;", with: "—")
            .replacingOccurrences(of: "&ndash;", with: "–")
            .replacingOccurrences(of: "&hellip;", with: "…")
        // 解码常见十进制/十六进制数字字符实体（如 &#8217; / &#x2014;）。
        if let regex = try? NSRegularExpression(pattern: #"&#(?:(\d+)|x([0-9a-fA-F]+));"#) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let codePoint: UInt32?
                if match.range(at: 1).location != NSNotFound {
                    codePoint = UInt32(ns.substring(with: match.range(at: 1)), radix: 10)
                } else if match.range(at: 2).location != NSNotFound {
                    codePoint = UInt32(ns.substring(with: match.range(at: 2)), radix: 16)
                } else {
                    codePoint = nil
                }
                if let cp = codePoint, let scalar = UnicodeScalar(cp), let swiftRange = Range(match.range, in: result) {
                    result.replaceSubrange(swiftRange, with: String(scalar))
                }
            }
        }
        return result
    }
}
