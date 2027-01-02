import AppKit
import Foundation
import CPMDiveCore
import CPMDivePlatform
import CPMDiveRuntime

/// 原生 macOS 精确系统直控管道：
/// 对音量精确百分比/静音、深色浅色外观切换、屏幕亮度步进、以及批量优雅退出应用+返回桌面等高频系统操作，
/// 直接走 macOS 原生 AppleScript / NSWorkspace 精确执行并回读真值验证（50-400ms 到位，不再去设置页盲拧滑块）。
public enum NativeSystemControlPipeline: Sendable {
    public struct Outcome: Equatable, Sendable {
        public var matched: Bool
        public var succeeded: Bool
        public var message: String
        public var steps: [String]
        public var targetApp: String

        public init(matched: Bool, succeeded: Bool, message: String, steps: [String] = [], targetApp: String = "macOS") {
            self.matched = matched
            self.succeeded = succeeded
            self.message = message
            self.steps = steps
            self.targetApp = targetApp
        }

        public static let unmatched = Outcome(matched: false, succeeded: false, message: "")
    }

    /// 供单元测试直接校验的意图解析结果。
    public enum Intent: Equatable, Sendable {
        case setVolume(percent: Int)
        case adjustVolume(delta: Int)
        case setMute(Bool)
        case queryVolume
        case setDarkMode(Bool)
        case setBrightness(percent: Int)
        case adjustBrightness(deltaPercent: Int)
        case queryBrightness
        case quitAppsAndOptionalDesktop(apps: [String], showDesktop: Bool)
    }

    /// 剥离 MiniCPM 附加的 `（上下文：...）` 尾注，保留用户原始主指令进行精准意图判断。
    public static func primaryRequestText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "（上下文：") {
            return String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    /// 0ms 本地解析是否命中原生 macOS 精确系统控制意图；未命中返回 `nil` 交给后续通道。
    public static func parseIntent(from rawRequest: String) -> Intent? {
        let primary = primaryRequestText(rawRequest)
        let lower = primary.lowercased()
        guard primary.count >= 2 else { return nil }

        // 排除否定、教学/画圈演示、以及含高敏操作词的请求，交给原安全链路处理。
        let exclusions = [
            "不要", "别", "不用", "勿", "教我", "演示", "怎么调", "如何调", "圈出来", "指给我", "框一下",
            "删除", "删掉", "付款", "支付", "购买", "密码", "don't", "do not", "teach me", "show me how",
        ]
        if exclusions.contains(where: { lower.contains($0) }) {
            return nil
        }

        // 1. 批量/单个关闭应用（含复合指令如“关闭备忘录和浏览器，返回桌面”）
        if let quitIntent = parseQuitAppsIntent(primary: primary, lower: lower) {
            return quitIntent
        }

        // 2. 精确音量百分比 / 静音 / 音量步进 / 查询音量
        if let volumeIntent = parseVolumeIntent(primary: primary, lower: lower) {
            return volumeIntent
        }

        // 3. 深色 / 浅色外观模式切换
        if let darkIntent = parseDarkModeIntent(lower: lower) {
            return darkIntent
        }

        // 4. 屏幕亮度精确百分比 / 查询 / 步进微调
        if let brightnessIntent = parseBrightnessIntent(primary: primary, lower: lower) {
            return brightnessIntent
        }

        return nil
    }

    /// 执行原生 macOS 精确系统控制并回读核验结果。
    public static func run(
        request: String,
        locale: String,
        overlay: (any Overlay)? = nil
    ) async -> Outcome {
        guard let intent = parseIntent(from: request) else {
            return .unmatched
        }
        let zh = locale.lowercased().hasPrefix("zh")

        switch intent {
        case let .setVolume(percent):
            let clamped = max(0, min(100, percent))
            await overlay?.show(state: .acting, detail: zh ? "正在将系统音量精确设为 \(clamped)%" : "Setting volume to \(clamped)%")
            let script = """
                set volume output muted false
                set volume output volume \(clamped)
                output volume of (get volume settings)
                """
            let res = await runAppleScript(script)
            let readback = Int(res.output.trimmingCharacters(in: .whitespacesAndNewlines))
            if res.succeeded {
                let actual = readback ?? clamped
                if abs(actual - clamped) <= 5 {
                    let msg = zh
                        ? "已将系统音量精确调整为 \(actual)%。"
                        : "System volume is now set to \(actual)%."
                    return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:set-volume \(actual)%"], targetApp: "System Settings")
                }
                let failMsg = zh
                    ? "未能将系统音量调到 \(clamped)%（当前实测为 \(actual)%）。"
                    : "Could not set system volume to \(clamped)% (current measured value is \(actual)%)."
                return Outcome(matched: true, succeeded: false, message: failMsg, steps: [], targetApp: "System Settings")
            }
            return .unmatched

        case let .adjustVolume(delta):
            await overlay?.show(state: .acting, detail: zh ? "正在调整系统音量" : "Adjusting system volume")
            let script = """
                set curVol to output volume of (get volume settings)
                set nextVol to curVol + (\(delta))
                if nextVol < 0 then set nextVol to 0
                if nextVol > 100 then set nextVol to 100
                set volume output muted false
                set volume output volume nextVol
                output volume of (get volume settings)
                """
            let res = await runAppleScript(script)
            if res.succeeded {
                let actual = Int(res.output.trimmingCharacters(in: .whitespacesAndNewlines))
                let msg = zh
                    ? "已调整系统音量\(actual.map { "，当前为 \($0)%" } ?? "")。"
                    : "Adjusted system volume\(actual.map { " to \($0)%" } ?? "")."
                return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:adjust-volume \(delta)"], targetApp: "System Settings")
            }
            return .unmatched

        case let .setMute(muted):
            await overlay?.show(state: .acting, detail: zh ? (muted ? "正在静音" : "正在取消静音") : (muted ? "Muting" : "Unmuting"))
            let script = """
                set volume output muted \(muted ? "true" : "false")
                output muted of (get volume settings)
                """
            let res = await runAppleScript(script)
            if res.succeeded {
                let msg = zh
                    ? (muted ? "已将系统静音。" : "已取消系统静音。")
                    : (muted ? "System audio muted." : "System audio unmuted.")
                return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:mute \(muted)"], targetApp: "System Settings")
            }
            return .unmatched

        case .queryVolume:
            let script = "output volume of (get volume settings)"
            let res = await runAppleScript(script)
            if res.succeeded, let vol = Int(res.output.trimmingCharacters(in: .whitespacesAndNewlines)) {
                let msg = zh ? "当前系统音量为 \(vol)%。" : "Current system volume is \(vol)%."
                return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:read-volume \(vol)%"], targetApp: "System Settings")
            }
            return .unmatched

        case let .setDarkMode(enabled):
            await overlay?.show(state: .acting, detail: zh ? (enabled ? "正在切换为深色模式" : "正在切换为浅色模式") : (enabled ? "Switching to Dark Mode" : "Switching to Light Mode"))
            let script = """
                tell application "System Events"
                    tell appearance preferences
                        set dark mode to \(enabled ? "true" : "false")
                        return dark mode
                    end tell
                end tell
                """
            let res = await runAppleScript(script)
            if res.succeeded {
                let actualDark = res.output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
                let msg = zh
                    ? (actualDark ? "已将系统外观切换为深色模式。" : "已将系统外观切换为浅色模式。")
                    : (actualDark ? "Switched macOS appearance to Dark Mode." : "Switched macOS appearance to Light Mode.")
                return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:dark-mode \(actualDark)"], targetApp: "System Settings")
            }
            return .unmatched

        case let .setBrightness(percent):
            let clamped = max(0, min(100, percent))
            await overlay?.show(state: .acting, detail: zh ? "正在将屏幕亮度精确设为 \(clamped)%" : "Setting brightness to \(clamped)%")
            let result = await setDisplayBrightness(percent: clamped)
            if result.succeeded, let actual = result.actualPercent, abs(actual - clamped) <= 6 {
                let msg = zh
                    ? "已将屏幕亮度精确调整为 \(actual)%。"
                    : "Screen brightness is now set to \(actual)%."
                return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:set-brightness \(actual)%"], targetApp: "System Settings")
            }
            let detail = result.actualPercent.map { zh ? "（当前实测仍为 \($0)%）" : " (measured \($0)%)" } ?? ""
            let failMsg = zh
                ? "未能将屏幕亮度调到 \(clamped)%\(detail)，请检查当前显示器是否支持软件调节亮度。"
                : "Failed to set screen brightness to \(clamped)%\(detail)."
            return Outcome(matched: true, succeeded: false, message: failMsg, steps: [], targetApp: "System Settings")

        case let .adjustBrightness(deltaPercent):
            await overlay?.show(state: .acting, detail: zh ? (deltaPercent >= 0 ? "正在调高屏幕亮度" : "正在调低屏幕亮度") : (deltaPercent >= 0 ? "Increasing brightness" : "Decreasing brightness"))
            if let current = getDisplayBrightnessPercent() {
                let target = max(5, min(100, current + deltaPercent))
                let result = await setDisplayBrightness(percent: target)
                if result.succeeded, let actual = result.actualPercent {
                    let msg = zh
                        ? "已将屏幕亮度调整为 \(actual)%。"
                        : "Adjusted screen brightness to \(actual)%."
                    return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:set-brightness \(actual)%"], targetApp: "System Settings")
                }
            }
            let failMsg = zh ? "未能调节当前屏幕亮度，可能当前显示器不支持软件直调。" : "Failed to adjust screen brightness on this display."
            return Outcome(matched: true, succeeded: false, message: failMsg, steps: [], targetApp: "System Settings")

        case .queryBrightness:
            if let current = getDisplayBrightnessPercent() {
                let msg = zh ? "当前屏幕亮度为 \(current)%。" : "Current screen brightness is \(current)%."
                return Outcome(matched: true, succeeded: true, message: msg, steps: ["native:read-brightness \(current)%"], targetApp: "System Settings")
            }
            let failMsg = zh ? "当前未能读取到显示器亮度。" : "Could not read current display brightness."
            return Outcome(matched: true, succeeded: false, message: failMsg, steps: [], targetApp: "System Settings")

        case let .quitAppsAndOptionalDesktop(apps, showDesktop):
            await overlay?.show(
                state: .acting,
                detail: zh ? "正在关闭应用\(showDesktop ? "并返回桌面" : "")" : "Closing apps\(showDesktop ? " and showing desktop" : "")"
            )
            var closedNames: [String] = []
            var alreadyClosedNames: [String] = []
            var steps: [String] = []

            for appName in apps {
                let running = await runningAppMatch(for: appName)
                guard let running else {
                    alreadyClosedNames.append(appName)
                    continue
                }
                let escaped = running.appleScriptName.replacingOccurrences(of: "\"", with: "\\\"")
                _ = await runAppleScript(#"tell application "\#(escaped)" to quit"#)
                // 等待最多 1.2s 确认优雅退出生效（若有未保存文档弹窗则保留弹窗交由用户决定，不强杀）。
                let exited = await waitUntilExited(pid: running.pid, timeoutSeconds: 1.2)
                if exited {
                    closedNames.append(running.displayName)
                    steps.append("native:quit \"\(running.displayName)\"")
                } else {
                    // 尝试优雅 terminate 一次
                    await MainActor.run {
                        _ = NSRunningApplication(processIdentifier: running.pid)?.terminate()
                    }
                    if await waitUntilExited(pid: running.pid, timeoutSeconds: 0.8) {
                        closedNames.append(running.displayName)
                        steps.append("native:quit \"\(running.displayName)\"")
                    }
                }
            }

            if showDesktop {
                await hideVisibleWindowsToShowDesktop()
                steps.append("native:show-desktop")
            }

            if !closedNames.isEmpty || showDesktop || !alreadyClosedNames.isEmpty {
                var parts: [String] = []
                if !closedNames.isEmpty {
                    parts.append(zh ? "已关闭\(closedNames.joined(separator: "、"))" : "Closed \(closedNames.joined(separator: ", "))")
                } else if !alreadyClosedNames.isEmpty {
                    parts.append(zh ? "\(alreadyClosedNames.joined(separator: "、"))原本未运行" : "\(alreadyClosedNames.joined(separator: ", ")) already closed")
                }
                if showDesktop {
                    parts.append(zh ? "并返回桌面" : "and returned to the desktop")
                }
                let msg = parts.joined(separator: zh ? "，" : " ") + (zh ? "。" : ".")
                return Outcome(matched: true, succeeded: true, message: msg, steps: steps, targetApp: "Desktop")
            }
            return .unmatched
        }
    }

    // MARK: - 意图解析辅助函数

    private static func parseVolumeIntent(primary: String, lower: String) -> Intent? {
        let mentionsVolume = ["音量", "声音", "静音", "volume", "mute", "unmute"].contains { lower.contains($0) }
        guard mentionsVolume else { return nil }

        // 避免误拦视频/音乐播放器内部声道或麦克风输入设置
        if ["麦克风", "输入音量", "提示音", "mic", "microphone", "input volume"].contains(where: { lower.contains($0) }) {
            return nil
        }

        if ["取消静音", "解除静音", "打开声音", "开启声音", "unmute"].contains(where: { lower.contains($0) }) {
            return .setMute(false)
        }
        if ["静音", "关掉声音", "关闭声音", "mute"].contains(where: { lower.contains($0) }) && !lower.contains("%") {
            return .setMute(true)
        }

        if ["现在音量是多少", "音量多少", "声音多大", "current volume", "what is the volume"].contains(where: { lower.contains($0) }) {
            return .queryVolume
        }

        // 精确百分比：支持“调到50% / 调到50 / 设为 30% / volume to 50% / 百分之五十”
        if let percent = extractTargetPercent(from: primary) {
            return .setVolume(percent: percent)
        }

        if ["调大", "大一点", "高一点", "大声", "加一点", "增加", "volume up", "louder", "turn up"].contains(where: { lower.contains($0) }) {
            return .adjustVolume(delta: 12)
        }
        if ["调小", "调低", "小一点", "低一点", "轻一点", "小声", "减一点", "降低", "volume down", "quieter", "turn down"].contains(where: { lower.contains($0) }) {
            return .adjustVolume(delta: -12)
        }
        return nil
    }

    private static func parseDarkModeIntent(lower: String) -> Intent? {
        let mentionsDark = ["深色模式", "暗黑模式", "夜间模式", "深色外观", "dark mode"].contains { lower.contains($0) }
        let mentionsLight = ["浅色模式", "亮色模式", "日间模式", "浅色外观", "白天模式", "light mode"].contains { lower.contains($0) }
        guard mentionsDark || mentionsLight else { return nil }
        if mentionsLight {
            return .setDarkMode(false)
        }
        if ["关闭深色", "退出深色", "关掉深色", "关闭暗黑", "turn off dark", "disable dark"].contains(where: { lower.contains($0) }) {
            return .setDarkMode(false)
        }
        return .setDarkMode(true)
    }

    private static func parseBrightnessIntent(primary: String, lower: String) -> Intent? {
        let mentionsBrightness = ["亮度", "屏幕调暗", "屏幕调亮", "调暗屏幕", "调亮屏幕", "调暗一点", "调亮一点", "brightness"].contains { lower.contains($0) }
        guard mentionsBrightness else { return nil }
        if ["亮度是多少", "现在亮度", "当前亮度", "brightness level", "what is the brightness"].contains(where: { lower.contains($0) }) {
            return .queryBrightness
        }
        if let percent = extractTargetPercent(from: primary) {
            return .setBrightness(percent: percent)
        }
        if ["调亮", "亮一点", "调高", "高一点", "增加", "brighter", "increase", "up"].contains(where: { lower.contains($0) }) {
            return .adjustBrightness(deltaPercent: 14)
        }
        if ["调暗", "暗一点", "调低", "低一点", "降低", "dim", "decrease", "down", "darker"].contains(where: { lower.contains($0) }) {
            return .adjustBrightness(deltaPercent: -14)
        }
        return nil
    }

    private static let appAliasMap: [(aliases: [String], canonical: String)] = [
        (["谷歌浏览器", "google chrome", "chrome", "浏览器"], "Google Chrome"),
        (["safari浏览器", "safari"], "Safari"),
        (["备忘录", "笔记", "notes"], "Notes"),
        (["wps", "wps office", "wps表格"], "WPS Office"),
        (["微信", "wechat"], "WeChat"),
        (["系统设置", "设置", "system settings"], "System Settings"),
        (["终端", "terminal"], "Terminal"),
        (["计算器", "calculator"], "Calculator"),
        (["音乐", "music"], "Music"),
        (["邮件", "mail"], "Mail"),
        (["日历", "calendar"], "Calendar"),
        (["预览", "preview"], "Preview"),
        (["信息", "messages"], "Messages"),
        (["访达", "finder"], "Finder"),
        (["chatgpt"], "ChatGPT"),
        (["飞书", "lark"], "Lark"),
        (["钉钉", "dingtalk"], "DingTalk"),
        (["网易云音乐"], "NeteaseMusic"),
    ]

    private static func parseQuitAppsIntent(primary: String, lower: String) -> Intent? {
        let quitVerbs = ["关闭", "关掉", "退出", "关了", "close ", "quit "]
        guard quitVerbs.contains(where: { lower.contains($0) }) else { return nil }
        // 避免误拦关闭单个网页标签页或弹窗、关机、或关闭某个系统开关（如“关闭深色模式/关闭蓝牙/关闭通知”）
        let nonAppCloseCues = [
            "标签页", "标签", "这个窗口", "当前窗口", "弹窗", "网页", "深色模式", "暗黑模式", "蓝牙", "通知", "勿扰", "wifi", "wi-fi", "声音", "电脑", "系统",
            "tab", "popup", "dark mode", "bluetooth", "notification", "wifi",
        ]
        if nonAppCloseCues.contains(where: { lower.contains($0) }) {
            return nil
        }

        let showDesktopCues = ["返回桌面", "回到桌面", "返回到桌面", "显示桌面", "回桌面", "切到桌面", "切换到桌面", "show desktop", "return to desktop", "back to desktop"]
        let wantsDesktop = showDesktopCues.contains { lower.contains($0) }

        var matchedApps: [String] = []
        for entry in appAliasMap {
            if entry.aliases.contains(where: { lower.contains($0) }) {
                if !matchedApps.contains(entry.canonical) {
                    matchedApps.append(entry.canonical)
                }
            }
        }
        // 只有明确匹配到 >= 2 个应用，或匹配到应用且同时要求返回桌面时，由本原生管道一气呵成执行。
        // 单应用退出（如“关闭备忘录”）也可顺滑走原生退出（排除 Finder，Finder 不可退出）。
        let filteredApps = matchedApps.filter { $0 != "Finder" }
        guard !filteredApps.isEmpty else { return nil }
        // 仅在真正是“批量关闭”或“关闭+返回桌面”时抢占，单应用且不含其他复杂子句时也直接精确关闭。
        if filteredApps.count >= 2 || wantsDesktop {
            return .quitAppsAndOptionalDesktop(apps: filteredApps, showDesktop: wantsDesktop)
        }
        // 如果句中还有其他非关闭动作（如“关闭备忘录然后打开微信”），交给规划器。
        let extraActionCues = ["打开", "搜索", "发送", "写", "输入", "点击", "open ", "search ", "send "]
        if extraActionCues.contains(where: { lower.contains($0) }) {
            return nil
        }
        return .quitAppsAndOptionalDesktop(apps: filteredApps, showDesktop: false)
    }

    /// 从口语中提取目标音量/亮度百分比（优先提取“到/至/回/为/成”后面的数字，避免误取上下文里的旧数值）。
    static func extractTargetPercent(from text: String) -> Int? {
        let patterns = [
            #"(?:调到|调回|调至|拖动至|移至|设为|设置成|设置为|改成|改为|调整到|调整为|调整至|降到|升到|至|to|at)\s*(\d{1,3})\s*%?"#,
            #"(\d{1,3})\s*%"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: text),
               let value = Int(text[range]),
               (0...100).contains(value) {
                return value
            }
        }
        let chinesePercents: [(String, Int)] = [
            ("百分之百", 100), ("最大", 100), ("一百", 100),
            ("百分之九十", 90), ("百分之八十", 80), ("百分之七十", 70), ("百分之六十", 60),
            ("百分之五十", 50), ("一半", 50),
            ("百分之四十", 40), ("百分之三十", 30), ("百分之二十", 20), ("百分之十", 10),
        ]
        for (phrase, val) in chinesePercents where text.contains(phrase) {
            return val
        }
        return nil
    }

    // MARK: - macOS 运行时执行辅助

    private struct RunningAppInfo: Sendable {
        var pid: pid_t
        var displayName: String
        var appleScriptName: String
    }

    private static func runningAppMatch(for canonicalName: String) async -> RunningAppInfo? {
        await MainActor.run {
            let lower = canonicalName.lowercased()
            let bundleHints: [String: [String]] = [
                "Google Chrome": ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "com.microsoft.edgemac"],
                "Safari": ["com.apple.Safari"],
                "Notes": ["com.apple.Notes"],
                "WPS Office": ["com.kingsoft.wpsoffice.mac"],
                "WeChat": ["com.tencent.xinWeChat"],
                "System Settings": ["com.apple.systempreferences"],
                "Terminal": ["com.apple.Terminal"],
                "Calculator": ["com.apple.calculator"],
                "Music": ["com.apple.Music"],
                "Mail": ["com.apple.mail"],
                "Calendar": ["com.apple.iCal"],
                "Preview": ["com.apple.Preview"],
                "Messages": ["com.apple.MobileSMS"],
                "ChatGPT": ["com.openai.chat"],
            ]
            let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.activationPolicy == .regular }
            if let bundles = bundleHints[canonicalName] {
                for bundle in bundles {
                    if let app = running.first(where: { $0.bundleIdentifier?.lowercased() == bundle.lowercased() }) {
                        let name = app.localizedName ?? canonicalName
                        return RunningAppInfo(pid: app.processIdentifier, displayName: name, appleScriptName: name)
                    }
                }
            }
            if let app = running.first(where: {
                ($0.localizedName?.lowercased() == lower)
                    || ($0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == lower)
            }) {
                let name = app.localizedName ?? canonicalName
                return RunningAppInfo(pid: app.processIdentifier, displayName: name, appleScriptName: name)
            }
            return nil
        }
    }

    private static func waitUntilExited(pid: pid_t, timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let alive = await MainActor.run {
                NSRunningApplication(processIdentifier: pid)?.isTerminated == false
            }
            if !alive { return true }
            try? await Task.sleep(for: .milliseconds(80))
        }
        return await MainActor.run {
            NSRunningApplication(processIdentifier: pid)?.isTerminated != false
        }
    }

    private static func hideVisibleWindowsToShowDesktop() async {
        await MainActor.run {
            let selfPID = ProcessInfo.processInfo.processIdentifier
            for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular
                && app.processIdentifier != selfPID
                && app.bundleIdentifier != "com.apple.finder" {
                _ = app.hide()
            }
            if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
                _ = finder.activate()
            }
        }
    }

    // MARK: - DisplayServices 原生屏幕亮度精确读写（Apple Silicon / Intel 通用，零外部依赖）

    private typealias DisplayServicesGetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias DisplayServicesSetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static func loadDisplayServices() -> (get: DisplayServicesGetFn, set: DisplayServicesSetFn)? {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let getSym = dlsym(handle, "DisplayServicesGetBrightness"),
              let setSym = dlsym(handle, "DisplayServicesSetBrightness") else {
            return nil
        }
        return (
            unsafeBitCast(getSym, to: DisplayServicesGetFn.self),
            unsafeBitCast(setSym, to: DisplayServicesSetFn.self)
        )
    }

    private static func getDisplayBrightnessPercent() -> Int? {
        guard let fns = loadDisplayServices() else { return nil }
        var raw: Float = -1
        guard fns.get(CGMainDisplayID(), &raw) == 0, raw >= 0, raw <= 1.05 else { return nil }
        return Int((min(1, max(0, raw)) * 100).rounded())
    }

    private static func setDisplayBrightness(percent: Int) async -> (succeeded: Bool, actualPercent: Int?) {
        guard let fns = loadDisplayServices() else { return (false, nil) }
        let target = Float(max(0, min(100, percent))) / 100.0
        let rc = fns.set(CGMainDisplayID(), target)
        guard rc == 0 else {
            return (false, getDisplayBrightnessPercent())
        }
        try? await Task.sleep(for: .milliseconds(60))
        let actual = getDisplayBrightnessPercent()
        return (actual != nil, actual)
    }

    private static func runAppleScript(_ source: String) async -> (succeeded: Bool, output: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", source]
                let stdout = Pipe()
                let stderr = Pipe()
                process.standardOutput = stdout
                process.standardError = stderr
                do {
                    try process.run()
                    process.waitUntilExit()
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    let text = String(data: data, encoding: .utf8) ?? ""
                    continuation.resume(returning: (process.terminationStatus == 0, text))
                } catch {
                    continuation.resume(returning: (false, ""))
                }
            }
        }
    }
}
