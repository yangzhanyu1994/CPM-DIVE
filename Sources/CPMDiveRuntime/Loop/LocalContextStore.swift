import Foundation
import CPMDiveCore
#if canImport(SQLite3)
import SQLite3
#endif

/// 单条热会话活动记录（默认保留 15 分钟内的脱敏操作摘要，用于跨轮次连贯上下文衔接）。
public struct LocalContextEpisode: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var goal: String
    public var appName: String
    public var windowTitle: String?
    public var steps: [String]

    public init(timestamp: Date, goal: String, appName: String, windowTitle: String? = nil, steps: [String]) {
        self.timestamp = timestamp
        self.goal = goal
        self.appName = appName
        self.windowTitle = windowTitle
        self.steps = steps
    }
}

/// 长期沉淀的脱敏成功路径（用户完成多步/配置/导航任务后自动写入本地库，下次 0ms 召回）。
public struct LocalContextProcedure: Codable, Equatable, Sendable {
    public var id: String
    public var goalSummary: String
    public var targetApp: String
    public var steps: [String]
    public var keywords: [String]
    public var successCount: Int
    public var updatedAt: Date

    public init(
        id: String,
        goalSummary: String,
        targetApp: String,
        steps: [String],
        keywords: [String],
        successCount: Int = 1,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.goalSummary = goalSummary
        self.targetApp = targetApp
        self.steps = steps
        self.keywords = keywords
        self.successCount = successCount
        self.updatedAt = updatedAt
    }
}

/// 零外部依赖的本地上下文与经验路径引擎：
/// - macOS 使用系统自带 SQLite3 + FTS5 全文检索（首次启动自动静默在 Application Support 建库，文件权限 0600）；
/// - 非 SQLite 平台自动降级为同契约原子 JSON 存储；
/// - 严格过滤密码管理器、支付/凭据与敏感词，绝不落盘任何隐私内容。
public final class LocalContextStore: @unchecked Sendable {
    /// P1 持久化显式授权开关（P0 默认关闭：仅保留本任务内存态，绝不默认写入本地 SQLite/JSON）。
    public static let persistenceEnvKey = "CPMDIVE_PERSISTENT_CONTEXT"
    public static let persistenceDefaultsKey = "cpmdive.persistentContext.enabled"

    public static func isPersistenceAuthorized(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        userDefaults: UserDefaults = .standard
    ) -> Bool {
        if let raw = environment[persistenceEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            return raw == "1" || raw == "true" || raw == "on" || raw == "yes"
        }
        if let stored = userDefaults.object(forKey: persistenceDefaultsKey) as? Bool {
            return stored
        }
        return false
    }

    /// 供桌面应用复用的默认上下文实例：P0 默认纯内存模式（零默认落盘），仅显式开启 P1 持久化授权时才建库落盘。
    public static let shared: LocalContextStore = {
        guard isPersistenceAuthorized() else {
            return LocalContextStore(storageURL: nil)
        }
        #if canImport(SQLite3)
        let file = PortableStorageDirectory.defaultVersaillesDirectory
            .appendingPathComponent("local-context.sqlite", isDirectory: false)
        #else
        let file = PortableStorageDirectory.defaultVersaillesDirectory
            .appendingPathComponent("local-context.json", isDirectory: false)
        #endif
        return LocalContextStore(storageURL: file)
    }()

    /// 热会话窗口：15 分钟内的近期操作自动作为上下文参考。
    public static let hotEpisodeWindow: TimeInterval = 15 * 60
    /// 最多保留的近期热记录数。
    public static let maxEpisodes = 20
    /// 最多保留的长期经验路径数。
    public static let maxProcedures = 120

    private let lock = NSLock()
    private let storageURL: URL?
    private let privacyRedactor: PrivacyRedactor
    private let respectPlanningToggle: Bool
    private var activeTaskID: String?
    private var episodes: [LocalContextEpisode] = []
    private var procedures: [LocalContextProcedure] = []
    #if canImport(SQLite3)
    private var db: OpaquePointer?
    private var ftsEnabled = false
    #endif

    /// `storageURL == nil` 时运行在纯内存模式（P0 默认零落盘及测试隔离）。
    /// `respectPlanningToggle == true` 时，关闭 `AutonomousPlanningSettings` 总开关将直接禁用读写。
    public init(
        storageURL: URL?,
        privacyRedactor: PrivacyRedactor = PrivacyRedactor(),
        respectPlanningToggle: Bool = true
    ) {
        self.storageURL = storageURL
        self.privacyRedactor = privacyRedactor
        self.respectPlanningToggle = respectPlanningToggle
        if let storageURL,
           FileManager.default.fileExists(atPath: storageURL.path)
            || !respectPlanningToggle
            || AutonomousPlanningSettings.isEnabled() {
            openOrLoadStorage(at: storageURL)
        }
    }

    /// 切换到新任务时清空上一任务的内存级热上下文，杜绝跨任务串数据（T20 任务隔离）。
    public func beginTask(_ taskID: String) {
        let trimmed = taskID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            if activeTaskID != nil && activeTaskID != trimmed && storageURL == nil {
                episodes.removeAll(keepingCapacity: false)
                procedures.removeAll(keepingCapacity: false)
            }
            activeTaskID = trimmed
        }
    }

    deinit {
        #if canImport(SQLite3)
        if let db {
            sqlite3_close(db)
        }
        #endif
    }

    /// 供诊断确认本地数据库文件是否已就绪（测试及运行期可用）。
    public var isSQLiteBacked: Bool {
        #if canImport(SQLite3)
        return lock.withLock { db != nil }
        #else
        return false
        #endif
    }

    /// 记录一次已核验成功的任务回合，自动脱敏并同时更新热会话流与长期经验路径库。
    /// 若新规划总开关关闭（`AutonomousPlanningSettings.isEnabled() == false`），直接零写入返回。
    public func recordCompletedTurn(
        goal: String,
        appName: String?,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        steps: [String],
        taskID: String? = nil,
        now: Date = Date()
    ) {
        if respectPlanningToggle && !AutonomousPlanningSettings.isEnabled() {
            return
        }
        if let taskID {
            beginTask(taskID)
        }
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedGoal.count >= 2, !steps.isEmpty else { return }
        guard !Self.isSensitiveSurfaceOrText(goal: trimmedGoal, appName: appName, bundleID: bundleID, steps: steps) else {
            return
        }

        let safeGoal = String(redact(trimmedGoal).prefix(100))
        let safeApp = String(redact(appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Desktop").prefix(48))
        let safeWindow: String? = windowTitle
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : String(redact($0).prefix(60)) }
        let safeSteps = Array(
            steps
                .map { String(redact($0).prefix(80)) }
                .filter { !$0.isEmpty }
                .prefix(6)
        )
        guard !safeSteps.isEmpty else { return }

        let episode = LocalContextEpisode(
            timestamp: now,
            goal: safeGoal,
            appName: safeApp,
            windowTitle: safeWindow,
            steps: safeSteps
        )

        // 仅当包含有复用价值的导航/配置/多步路径时写入长期经验库，避免纯单次点击或闲聊污染索引。
        let shouldLearn = safeSteps.count >= 2
            || safeSteps.contains(where: { $0.hasPrefix("open ") || $0.hasPrefix("open-url ") })
            || Self.looksLikeConfigurationOrNavigationGoal(safeGoal)

        let learned: LocalContextProcedure?
        if shouldLearn {
            let tokens = Self.searchTokens(from: "\(safeGoal) \(safeApp)")
            let canonicalID = Self.procedureID(goal: safeGoal, targetApp: safeApp)
            learned = LocalContextProcedure(
                id: canonicalID,
                goalSummary: safeGoal,
                targetApp: safeApp,
                steps: safeSteps,
                keywords: tokens,
                successCount: 1,
                updatedAt: now
            )
        } else {
            learned = nil
        }

        lock.withLock {
            ensureStorageReadyLocked()
            if let last = episodes.last, last.goal == episode.goal, last.appName == episode.appName {
                episodes[episodes.count - 1] = episode
            } else {
                episodes.append(episode)
                if episodes.count > Self.maxEpisodes {
                    episodes.removeFirst(episodes.count - Self.maxEpisodes)
                }
            }
            if var candidate = learned {
                if let idx = procedures.firstIndex(where: { $0.id == candidate.id }) {
                    candidate.successCount = procedures[idx].successCount + 1
                    procedures[idx] = candidate
                } else {
                    procedures.append(candidate)
                    if procedures.count > Self.maxProcedures {
                        procedures.sort {
                            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                            return $0.successCount > $1.successCount
                        }
                        procedures = Array(procedures.prefix(Self.maxProcedures))
                    }
                }
                persistProcedureLocked(candidate)
            }
            persistEpisodeLocked(episode)
        }
    }

    /// 检索最相关的历史成功路径（优先使用 SQLite FTS5 全文匹配，辅以词项重叠与成功次数排序）。
    public func matchingProcedures(for request: String, limit: Int = 2) -> [LocalContextProcedure] {
        let tokens = Self.searchTokens(from: request)
        guard !tokens.isEmpty, limit > 0 else { return [] }

        return lock.withLock {
            #if canImport(SQLite3)
            if db != nil, ftsEnabled {
                let ftsHits = queryProceduresFTSLocked(tokens: tokens, limit: max(limit * 3, 6))
                if !ftsHits.isEmpty {
                    return Array(rankProcedures(ftsHits, queryTokens: Set(tokens)).prefix(limit))
                }
            }
            #endif
            return Array(rankProcedures(procedures, queryTokens: Set(tokens)).prefix(limit))
        }
    }

    /// 返回仍在热窗口（15 分钟）内的最近活动记录（最新在后）。
    public func recentEpisodes(now: Date = Date(), limit: Int = 2) -> [LocalContextEpisode] {
        guard limit > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-Self.hotEpisodeWindow)
        return lock.withLock {
            let fresh = episodes.filter { $0.timestamp >= cutoff }
            return Array(fresh.suffix(limit))
        }
    }

    /// 生成注入规划器 `<runtime>` 的紧凑本地上下文提示（含系统配置入口地图、历史经验路径、近期热上下文）。
    /// 当无任何匹配线索且无近期热上下文时返回 `nil`，零开销不干扰普通单步指令。
    public func plannerContextNote(
        for request: String,
        frontApp: String? = nil,
        taskID: String? = nil,
        now: Date = Date()
    ) -> String? {
        if respectPlanningToggle && !AutonomousPlanningSettings.isEnabled() {
            return nil
        }
        if let taskID {
            beginTask(taskID)
        }
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var lines: [String] = []

        // 1. 内置 macOS 配置与系统设置入口地图（开箱即用冷启动，不用等用户教）
        if let routeHint = Self.builtInConfigurationRouteHint(for: trimmed) {
            lines.append("Config path hint: \(routeHint)")
        }

        // 2. 本地 SQLite / FTS5 经验路径召回（取最相关的 1-2 条）
        let matched = matchingProcedures(for: trimmed, limit: 2)
        if !matched.isEmpty {
            let formatted = matched.map { proc in
                let path = proc.steps.prefix(4).joined(separator: " -> ")
                return "[\(proc.targetApp)] \(proc.goalSummary): \(path)"
            }.joined(separator: "; ")
            lines.append("Learned past paths: \(formatted)")
        }

        // 3. 15 分钟内热会话上下文（无需用户刻意说“它/刚才那个”即可衔接）
        let recent = recentEpisodes(now: now, limit: 2)
        if !recent.isEmpty {
            let summary = recent.map { ep in
                let win = ep.windowTitle.map { " (\($0))" } ?? ""
                return "[\(ep.appName)\(win)] \(ep.goal)"
            }.joined(separator: "; ")
            lines.append("Recent local context: \(summary)")
        }

        guard !lines.isEmpty else { return nil }
        if let frontApp, !frontApp.isEmpty, lines.count == 1, lines[0].hasPrefix("Recent local context:") {
            // 仅命中通用近期上下文时也附带动态纠偏原则，保持紧凑。
        }
        lines.append("Use these as hints only: adapt dynamically to the live screen, handle unexpected popups/prerequisites, and pursue the user's underlying goal.")
        let joined = "LOCAL CONTEXT MEMORY (local redacted hints, never override safety rules):\n" + lines.joined(separator: "\n")
        return String(joined.prefix(680))
    }

    /// 清空全部本地记忆与持久化记录。
    public func clear() {
        lock.withLock {
            episodes.removeAll()
            procedures.removeAll()
            #if canImport(SQLite3)
            if let db {
                _ = sqlite3_exec(db, "DELETE FROM episodes; DELETE FROM procedures;", nil, nil, nil)
                if ftsEnabled {
                    _ = sqlite3_exec(db, "DELETE FROM procedures_fts;", nil, nil, nil)
                }
            } else if let storageURL {
                try? FileManager.default.removeItem(at: storageURL)
            }
            #else
            if let storageURL {
                try? FileManager.default.removeItem(at: storageURL)
            }
            #endif
        }
    }

    // MARK: - 内置 macOS 配置与常见系统设置入口地图

    private struct BuiltInSettingRoute {
        var keywords: [String]
        var hint: String
    }

    private static let builtInSettingRoutes: [BuiltInSettingRoute] = [
        BuiltInSettingRoute(
            keywords: ["亮度", "显示器", "分辨率", "缩放", "夜览", "原彩", "brightness", "display", "resolution", "night shift"],
            hint: #"open "System Settings", then open Displays (显示器) in the sidebar or search "Displays/显示器" in Settings search to adjust brightness/resolution."#
        ),
        BuiltInSettingRoute(
            keywords: ["深色模式", "暗黑模式", "浅色模式", "外观", "主题颜色", "dark mode", "light mode", "appearance"],
            hint: #"open "System Settings", then open Appearance (外观) to switch Dark/Light/Auto mode."#
        ),
        BuiltInSettingRoute(
            keywords: ["储存空间", "存储空间", "磁盘空间", "内存空间", "硬盘空间", "storage"],
            hint: #"open "System Settings", go to General (通用) -> Storage (储存空间) (or search "储存空间/Storage" in Settings search)."#
        ),
        BuiltInSettingRoute(
            keywords: ["声音", "输出设备", "输入设备", "麦克风音量", "提示音", "sound", "audio output", "microphone input"],
            hint: #"open "System Settings", then open Sound (声音) to configure output/input device or alert volume."#
        ),
        BuiltInSettingRoute(
            keywords: ["网络", "wifi", "wi-fi", "无线网", "代理", "vpn", "dns", "network", "proxy"],
            hint: #"open "System Settings", then open Wi-Fi or Network (网络) to configure connections, DNS, or proxy."#
        ),
        BuiltInSettingRoute(
            keywords: ["蓝牙", "耳机连接", "bluetooth"],
            hint: #"open "System Settings", then open Bluetooth (蓝牙) to toggle or connect devices."#
        ),
        BuiltInSettingRoute(
            keywords: ["通知", "勿扰", "专注模式", "消息提醒", "notifications", "do not disturb", "focus mode"],
            hint: #"open "System Settings", then open Notifications (通知) or Focus (专注模式) to adjust alerts."#
        ),
        BuiltInSettingRoute(
            keywords: ["触控板", "触摸板", "轻点来点按", "自然滚动", "鼠标速度", "trackpad", "mouse speed", "natural scrolling"],
            hint: #"open "System Settings", then open Trackpad (触控板) or Mouse (鼠标) to adjust tracking, tap-to-click, or scroll direction."#
        ),
        BuiltInSettingRoute(
            keywords: ["键盘", "输入法", "快捷键", "按键重复", "keyboard", "input source", "shortcuts"],
            hint: #"open "System Settings", then open Keyboard (键盘) to adjust input sources, key repeat, or shortcuts."#
        ),
        BuiltInSettingRoute(
            keywords: ["电池", "低电量", "省电", "充电", "battery", "low power"],
            hint: #"open "System Settings", then open Battery (电池) to check battery health or toggle Low Power Mode."#
        ),
        BuiltInSettingRoute(
            keywords: ["隐私", "安全性", "辅助功能", "屏幕录制", "权限", "accessibility", "privacy", "screen recording", "permissions"],
            hint: #"open "System Settings", then open Privacy & Security (隐私与安全性) -> Accessibility/Screen Recording as requested."#
        ),
        BuiltInSettingRoute(
            keywords: ["程序坞", "dock", "自动隐藏", "桌面与程序坞", "台前调度", "stage manager"],
            hint: #"open "System Settings", then open Desktop & Dock (桌面与程序坞) to configure Dock size, auto-hide, or Stage Manager."#
        ),
        BuiltInSettingRoute(
            keywords: ["默认浏览器", "default browser", "default web browser"],
            hint: #"open "System Settings", then open Desktop & Dock (桌面与程序坞) and locate Default web browser (默认网页浏览器)."#
        ),
        BuiltInSettingRoute(
            keywords: ["锁屏", "屏保", "屏幕保护", "休眠", "息屏", "lock screen", "screen saver", "sleep"],
            hint: #"open "System Settings", then open Lock Screen (锁定屏幕) to configure display sleep or lock timing."#
        ),
        BuiltInSettingRoute(
            keywords: ["软件更新", "系统更新", "系统版本", "语言与地区", "software update", "language & region"],
            hint: #"open "System Settings", then open General (通用) -> Software Update / Language & Region / About."#
        ),
    ]

    /// 针对配置/系统设置类请求提供开箱即用的路径线索。
    public static func builtInConfigurationRouteHint(for request: String) -> String? {
        let lower = request.lowercased()
        // 纯音量快通道（如“音量大一点 / aumenta o volume”）不需要绕去系统设置。
        let quickVolumeOnly = ["调大音量", "调小音量", "音量大一点", "音量小一点", "静音", "volume up", "volume down", "aumenta o volume", "abaixa o volume"]
        if quickVolumeOnly.contains(where: { lower.contains($0) }) && !lower.contains("设置") && !lower.contains("输出") && !lower.contains("设备") {
            return nil
        }
        for route in builtInSettingRoutes {
            if route.keywords.contains(where: { lower.contains($0) }) {
                return route.hint
            }
        }
        if looksLikeConfigurationOrNavigationGoal(lower),
           ["设置", "配置", "偏好设置", "system settings", "preferences", "configure"].contains(where: { lower.contains($0) }) {
            return #"If this is a macOS or app preference not visible here, open "System Settings" (or press cmd+comma inside the target app) and use its search bar to reach the exact control."#
        }
        return nil
    }

    /// 判断请求是否偏向配置调整或跨级导航（需要自主规划与经验沉淀）。
    static func looksLikeConfigurationOrNavigationGoal(_ text: String) -> Bool {
        let lower = text.lowercased()
        let cues = [
            "调整", "修改", "更改", "配置", "设置", "切换", "开启", "关掉", "关闭", "启用", "禁用", "改一下", "调一下", "调暗", "调亮",
            "深色模式", "暗黑模式", "浅色模式", "储存空间", "存储空间", "触控板", "偏好设置", "系统设置", "辅助功能", "隐私", "勿扰", "默认浏览器",
            "adjust ", "configure ", "change setting", "change the setting", "system settings", "preferences", "dark mode", "light mode",
            "turn on ", "turn off ", "enable ", "disable ",
        ]
        return cues.contains { lower.contains($0) }
    }

    // MARK: - 词项切分与相关性排序（中英双语零依赖）

    static func searchTokens(from text: String) -> [String] {
        let lower = text.lowercased()
        var tokens: [String] = []
        var seen: Set<String> = []
        func add(_ token: String) {
            guard token.count >= 2, seen.insert(token).inserted else { return }
            tokens.append(token)
        }

        // 1. 英文/数字词项
        let asciiWords = lower.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        let stopWords: Set<String> = ["the", "and", "for", "with", "that", "this", "from", "into", "please", "help", "can", "you"]
        for word in asciiWords where !stopWords.contains(word) {
            add(word)
        }

        // 2. 中文字符连续段 -> 提取双字 bigram + 关键短词，保证 SQLite FTS5 与内存排序都能精准召回中文意图
        var cjkRun: [Character] = []
        func flushCJK() {
            defer { cjkRun.removeAll(keepingCapacity: true) }
            guard !cjkRun.isEmpty else { return }
            if cjkRun.count >= 2 {
                for i in 0..<(cjkRun.count - 1) {
                    let bigram = String([cjkRun[i], cjkRun[i + 1]])
                    if !cjkStopBigrams.contains(bigram) {
                        add(bigram)
                    }
                }
            }
            if cjkRun.count >= 2 && cjkRun.count <= 6 {
                add(String(cjkRun))
            }
        }
        for ch in lower {
            let isCJK = ch.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            if isCJK {
                cjkRun.append(ch)
            } else {
                flushCJK()
            }
        }
        flushCJK()
        return Array(tokens.prefix(32))
    }

    private static let cjkStopBigrams: Set<String> = [
        "帮我", "一下", "一个", "这个", "那个", "然后", "就是", "可以", "我想", "给我", "现在", "怎么",
    ]

    private func rankProcedures(_ candidates: [LocalContextProcedure], queryTokens: Set<String>) -> [LocalContextProcedure] {
        guard !queryTokens.isEmpty else { return [] }
        let scored: [(LocalContextProcedure, Double)] = candidates.compactMap { proc in
            let docTokens = Set(proc.keywords.isEmpty ? Self.searchTokens(from: "\(proc.goalSummary) \(proc.targetApp)") : proc.keywords)
            let overlap = queryTokens.intersection(docTokens).count
            guard overlap > 0 else { return nil }
            let recall = Double(overlap) / Double(max(1, queryTokens.count))
            let precision = Double(overlap) / Double(max(1, docTokens.count))
            let boost = min(0.3, Double(proc.successCount - 1) * 0.08)
            let score = recall * 0.7 + precision * 0.3 + boost
            // 至少命中 2 个词项或覆盖 >= 40% 查询词，避免单字偶合误召回。
            guard overlap >= 2 || recall >= 0.4 else { return nil }
            return (proc, score)
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.updatedAt > rhs.0.updatedAt
            }
            .map(\.0)
    }

    // MARK: - 脱敏与隐私红线

    private func redact(_ text: String) -> String {
        privacyRedactor.redactText(text).text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isSensitiveSurfaceOrText(
        goal: String,
        appName: String?,
        bundleID: String?,
        steps: [String]
    ) -> Bool {
        if KnownApplications.isPasswordManager(bundleID, name: appName ?? "") {
            return true
        }
        let combined = ([goal, appName ?? ""] + steps).joined(separator: " ").lowercased()
        let forbidden = [
            "密码", "口令", "验证码", "银行卡", "信用卡", "转账", "付款", "支付", "结账", "api key", "apikey", "secret",
            "password", "passcode", "passkey", "otp", "token", "keychain", "credit card", "cvv", "checkout", "⟦secure⟧",
        ]
        return forbidden.contains { combined.contains($0) }
    }

    private static func procedureID(goal: String, targetApp: String) -> String {
        let tokens = searchTokens(from: goal).prefix(6).joined(separator: "_")
        let appSlug = targetApp.lowercased().filter { $0.isLetter || $0.isNumber || $0.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) }
        return "\(appSlug.isEmpty ? "app" : appSlug)::\(tokens.isEmpty ? String(goal.prefix(24)) : tokens)"
    }

    // MARK: - 持久化层（macOS 原生 SQLite3 + FTS5；非 SQLite 平台原子 JSON）

    private struct DiskSnapshot: Codable {
        var episodes: [LocalContextEpisode]
        var procedures: [LocalContextProcedure]
    }

    private func ensureStorageReadyLocked() {
        guard let storageURL else { return }
        #if canImport(SQLite3)
        if db != nil { return }
        #endif
        if !FileManager.default.fileExists(atPath: storageURL.path) {
            openOrLoadStorage(at: storageURL)
        }
    }

    private func openOrLoadStorage(at url: URL) {
        let directory = url.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        #if canImport(SQLite3)
        if openSQLite(at: url) {
            loadFromSQLiteLocked()
            return
        }
        #endif
        loadFromJSONFallback(at: url)
    }

    private func persistEpisodeLocked(_ episode: LocalContextEpisode) {
        #if canImport(SQLite3)
        if db != nil {
            insertEpisodeSQLiteLocked(episode)
            return
        }
        #endif
        persistJSONFallbackLocked()
    }

    private func persistProcedureLocked(_ procedure: LocalContextProcedure) {
        #if canImport(SQLite3)
        if db != nil {
            upsertProcedureSQLiteLocked(procedure)
            return
        }
        #endif
        persistJSONFallbackLocked()
    }

    private func loadFromJSONFallback(at url: URL) {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(DiskSnapshot.self, from: data) else {
            return
        }
        episodes = Array(snapshot.episodes.suffix(Self.maxEpisodes))
        procedures = Array(snapshot.procedures.prefix(Self.maxProcedures))
    }

    private func persistJSONFallbackLocked() {
        guard let storageURL else { return }
        let snapshot = DiskSnapshot(episodes: episodes, procedures: procedures)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? SecureFileStorage.writeAtomically(data, to: storageURL, errorLabel: "local-context")
    }

    #if canImport(SQLite3)
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func openSQLite(at url: URL) -> Bool {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        db = handle
        // 收紧数据库文件权限为 0600，仅当前用户可读写。
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        let schemaSQL = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS episodes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                timestamp REAL NOT NULL,
                goal TEXT NOT NULL,
                app_name TEXT NOT NULL,
                window_title TEXT,
                steps_json TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS procedures (
                id TEXT PRIMARY KEY,
                goal_summary TEXT NOT NULL,
                target_app TEXT NOT NULL,
                steps_json TEXT NOT NULL,
                keywords_text TEXT NOT NULL,
                success_count INTEGER NOT NULL,
                updated_at REAL NOT NULL
            );
            """
        guard sqlite3_exec(handle, schemaSQL, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            db = nil
            return false
        }
        let ftsSQL = """
            CREATE VIRTUAL TABLE IF NOT EXISTS procedures_fts USING fts5(
                id UNINDEXED,
                goal_summary,
                target_app,
                keywords_text,
                steps_text
            );
            """
        ftsEnabled = sqlite3_exec(handle, ftsSQL, nil, nil, nil) == SQLITE_OK
        return true
    }

    private func loadFromSQLiteLocked() {
        guard let db else { return }
        episodes.removeAll()
        procedures.removeAll()

        var epStmt: OpaquePointer?
        let epSQL = "SELECT timestamp, goal, app_name, window_title, steps_json FROM episodes ORDER BY timestamp DESC LIMIT ?;"
        if sqlite3_prepare_v2(db, epSQL, -1, &epStmt, nil) == SQLITE_OK {
            sqlite3_bind_int(epStmt, 1, Int32(Self.maxEpisodes))
            while sqlite3_step(epStmt) == SQLITE_ROW {
                let ts = Date(timeIntervalSince1970: sqlite3_column_double(epStmt, 0))
                let goal = columnText(epStmt, 1) ?? ""
                let app = columnText(epStmt, 2) ?? ""
                let win = columnText(epStmt, 3)
                let stepsJSON = columnText(epStmt, 4) ?? "[]"
                let steps = (try? JSONDecoder().decode([String].self, from: Data(stepsJSON.utf8))) ?? []
                episodes.append(LocalContextEpisode(timestamp: ts, goal: goal, appName: app, windowTitle: win, steps: steps))
            }
            episodes.reverse()
        }
        sqlite3_finalize(epStmt)

        var procStmt: OpaquePointer?
        let procSQL = "SELECT id, goal_summary, target_app, steps_json, keywords_text, success_count, updated_at FROM procedures ORDER BY updated_at DESC LIMIT ?;"
        if sqlite3_prepare_v2(db, procSQL, -1, &procStmt, nil) == SQLITE_OK {
            sqlite3_bind_int(procStmt, 1, Int32(Self.maxProcedures))
            while sqlite3_step(procStmt) == SQLITE_ROW {
                if let proc = decodeProcedureRow(procStmt) {
                    procedures.append(proc)
                }
            }
        }
        sqlite3_finalize(procStmt)
    }

    private func insertEpisodeSQLiteLocked(_ episode: LocalContextEpisode) {
        guard let db else { return }
        let stepsJSON = (try? String(data: JSONEncoder().encode(episode.steps), encoding: .utf8)) ?? "[]"
        // 相邻同目标同应用的活动就地去重，避免近期上下文重复占满 2 个槽位。
        var delDupStmt: OpaquePointer?
        let delDupSQL = """
            DELETE FROM episodes
            WHERE id = (SELECT id FROM episodes ORDER BY timestamp DESC LIMIT 1)
              AND goal = ? AND app_name = ?;
            """
        if sqlite3_prepare_v2(db, delDupSQL, -1, &delDupStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delDupStmt, 1, episode.goal, -1, Self.sqliteTransient)
            sqlite3_bind_text(delDupStmt, 2, episode.appName, -1, Self.sqliteTransient)
            _ = sqlite3_step(delDupStmt)
        }
        sqlite3_finalize(delDupStmt)

        var stmt: OpaquePointer?
        let sql = "INSERT INTO episodes (timestamp, goal, app_name, window_title, steps_json) VALUES (?, ?, ?, ?, ?);"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, episode.timestamp.timeIntervalSince1970)
            sqlite3_bind_text(stmt, 2, episode.goal, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 3, episode.appName, -1, Self.sqliteTransient)
            if let win = episode.windowTitle {
                sqlite3_bind_text(stmt, 4, win, -1, Self.sqliteTransient)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_text(stmt, 5, stepsJSON, -1, Self.sqliteTransient)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        let trimSQL = "DELETE FROM episodes WHERE id NOT IN (SELECT id FROM episodes ORDER BY timestamp DESC LIMIT \(Self.maxEpisodes));"
        _ = sqlite3_exec(db, trimSQL, nil, nil, nil)
    }

    private func upsertProcedureSQLiteLocked(_ procedure: LocalContextProcedure) {
        guard let db else { return }
        let stepsJSON = (try? String(data: JSONEncoder().encode(procedure.steps), encoding: .utf8)) ?? "[]"
        let keywordsText = procedure.keywords.joined(separator: " ")
        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO procedures (id, goal_summary, target_app, steps_json, keywords_text, success_count, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                goal_summary=excluded.goal_summary,
                target_app=excluded.target_app,
                steps_json=excluded.steps_json,
                keywords_text=excluded.keywords_text,
                success_count=excluded.success_count,
                updated_at=excluded.updated_at;
            """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, procedure.id, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 2, procedure.goalSummary, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 3, procedure.targetApp, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 4, stepsJSON, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 5, keywordsText, -1, Self.sqliteTransient)
            sqlite3_bind_int(stmt, 6, Int32(procedure.successCount))
            sqlite3_bind_double(stmt, 7, procedure.updatedAt.timeIntervalSince1970)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        if ftsEnabled {
            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM procedures_fts WHERE id = ?;", -1, &delStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(delStmt, 1, procedure.id, -1, Self.sqliteTransient)
                _ = sqlite3_step(delStmt)
            }
            sqlite3_finalize(delStmt)

            var insStmt: OpaquePointer?
            let insSQL = "INSERT INTO procedures_fts (id, goal_summary, target_app, keywords_text, steps_text) VALUES (?, ?, ?, ?, ?);"
            if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK {
                sqlite3_bind_text(insStmt, 1, procedure.id, -1, Self.sqliteTransient)
                sqlite3_bind_text(insStmt, 2, procedure.goalSummary, -1, Self.sqliteTransient)
                sqlite3_bind_text(insStmt, 3, procedure.targetApp, -1, Self.sqliteTransient)
                sqlite3_bind_text(insStmt, 4, keywordsText, -1, Self.sqliteTransient)
                sqlite3_bind_text(insStmt, 5, procedure.steps.joined(separator: " "), -1, Self.sqliteTransient)
                _ = sqlite3_step(insStmt)
            }
            sqlite3_finalize(insStmt)
        }
    }

    private func queryProceduresFTSLocked(tokens: [String], limit: Int) -> [LocalContextProcedure] {
        guard let db else { return [] }
        let safeTerms = tokens
            .map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { !$0.isEmpty }
            .prefix(8)
        guard !safeTerms.isEmpty else { return [] }
        let matchQuery = safeTerms.map { "\"\($0)\"" }.joined(separator: " OR ")

        var stmt: OpaquePointer?
        let sql = """
            SELECT p.id, p.goal_summary, p.target_app, p.steps_json, p.keywords_text, p.success_count, p.updated_at
            FROM procedures_fts f
            JOIN procedures p ON p.id = f.id
            WHERE procedures_fts MATCH ?
            ORDER BY bm25(procedures_fts), p.success_count DESC, p.updated_at DESC
            LIMIT ?;
            """
        var results: [LocalContextProcedure] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, matchQuery, -1, Self.sqliteTransient)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let proc = decodeProcedureRow(stmt) {
                    results.append(proc)
                }
            }
        }
        sqlite3_finalize(stmt)
        return results
    }

    private func decodeProcedureRow(_ stmt: OpaquePointer?) -> LocalContextProcedure? {
        guard let id = columnText(stmt, 0),
              let goal = columnText(stmt, 1),
              let app = columnText(stmt, 2) else { return nil }
        let stepsJSON = columnText(stmt, 3) ?? "[]"
        let steps = (try? JSONDecoder().decode([String].self, from: Data(stepsJSON.utf8))) ?? []
        let keywordsText = columnText(stmt, 4) ?? ""
        let keywords = keywordsText.split(separator: " ").map(String.init)
        let count = Int(sqlite3_column_int(stmt, 5))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        return LocalContextProcedure(
            id: id,
            goalSummary: goal,
            targetApp: app,
            steps: steps,
            keywords: keywords,
            successCount: max(1, count),
            updatedAt: updatedAt
        )
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }
    #endif
}
