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

    /// 供单元测试与运行期统一使用的退出/显示桌面执行器，便于模拟取消与验证零误派发。
    public struct QuitExecutor: Sendable {
        public var findRunningApp: @Sendable (String) async -> RunningAppHandle?
        public var quitGracefully: @Sendable (RunningAppHandle) async -> Bool
        public var retryTerminate: @Sendable (RunningAppHandle) async -> Bool
        public var showDesktop: @Sendable () async -> Void

        public init(
            findRunningApp: @escaping @Sendable (String) async -> RunningAppHandle?,
            quitGracefully: @escaping @Sendable (RunningAppHandle) async -> Bool,
            retryTerminate: @escaping @Sendable (RunningAppHandle) async -> Bool,
            showDesktop: @escaping @Sendable () async -> Void
        ) {
            self.findRunningApp = findRunningApp
            self.quitGracefully = quitGracefully
            self.retryTerminate = retryTerminate
            self.showDesktop = showDesktop
        }
    }

    public struct RunningAppHandle: Equatable, Sendable {
        public var pid: pid_t
        public var displayName: String
        public var appleScriptName: String

        public init(pid: pid_t, displayName: String, appleScriptName: String) {
            self.pid = pid
            self.displayName = displayName
            self.appleScriptName = appleScriptName
        }
    }

    /// 0ms 本地解析是否命中原生 macOS 精确系统控制意图；未命中返回 `nil` 交给后续通道。
    public static func parseIntent(from rawRequest: String) -> Intent? {
        let primary = primaryRequestText(rawRequest)
        let lower = primary.lowercased()
        guard primary.count >= 2 else { return nil }

        // 排除否定、教学/画圈演示、纯知识问句、以及含高敏操作词的请求，交给原安全链路或问答处理。
        let exclusions = [
            "不要", "别", "不用", "勿", "教我", "演示", "怎么调", "如何调", "圈出来", "指给我", "框一下",
            "删除", "删掉", "付款", "支付", "购买", "密码", "don't", "do not", "teach me", "show me how",
        ]
        if exclusions.contains(where: { lower.contains($0) }) {
            return nil
        }
        let knowledgeQuestionCues = [
            "有什么优点", "有什么缺点", "有什么好处", "有什么区别", "什么意思", "怎么理解", "原理是什么",
            "为什么", "好不好", "怎么样", "介绍一下", "解释一下", "是不是",
            "what are the", "pros and cons", "advantages", "benefits", "difference between", "explain ", "why ",
        ]
        if knowledgeQuestionCues.contains(where: { lower.contains($0) }) {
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
        overlay: (any Overlay)? = nil,
        isExecutionStillAuthorized: (@Sendable () async -> Bool)? = nil,
        quitExecutor: QuitExecutor? = nil
    ) async -> Outcome {
        guard let intent = parseIntent(from: request) else {
            return .unmatched
        }
        func stillAuthorized() async -> Bool {
            guard !Task.isCancelled else { return false }
            return await isExecutionStillAuthorized?() ?? true
        }
        guard await stillAuthorized() else {
            return Outcome(matched: true, succeeded: false, message: locale.lowercased().hasPrefix("zh") ? "已取消执行。" : "Cancelled.", steps: [], targetApp: "macOS")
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
            let exec = quitExecutor ?? Self.liveQuitExecutor()
            var closedNames: [String] = []
            var alreadyClosedNames: [String] = []
            var steps: [String] = []

            for appName in apps {
                guard await stillAuthorized() else {
                    let msg = zh ? "已按停止指令中止剩余应用关闭操作。" : "Stopped before closing remaining apps."
                    return Outcome(matched: true, succeeded: false, message: msg, steps: steps, targetApp: "Desktop")
                }
                let running = await exec.findRunningApp(appName)
                guard let running else {
                    alreadyClosedNames.append(appName)
                    continue
                }
                guard await stillAuthorized() else {
                    let msg = zh ? "已按停止指令中止剩余应用关闭操作。" : "Stopped before closing remaining apps."
                    return Outcome(matched: true, succeeded: false, message: msg, steps: steps, targetApp: "Desktop")
                }
                let exited = await exec.quitGracefully(running)
                if exited {
                    closedNames.append(running.displayName)
                    steps.append("native:quit \"\(running.displayName)\"")
                } else {
                    guard await stillAuthorized() else {
                        let msg = zh ? "已按停止指令中止剩余应用关闭与重试操作。" : "Stopped before retry terminate."
                        return Outcome(matched: true, succeeded: false, message: msg, steps: steps, targetApp: "Desktop")
                    }
                    if await exec.retryTerminate(running) {
                        closedNames.append(running.displayName)
                        steps.append("native:quit \"\(running.displayName)\"")
                    }
                }
            }

            if showDesktop {
                guard await stillAuthorized() else {
                    let msg = zh ? "已按停止指令中止返回桌面操作。" : "Stopped before showing desktop."
                    return Outcome(matched: true, succeeded: false, message: msg, steps: steps, targetApp: "Desktop")
                }
                await exec.showDesktop()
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
        if lower.contains("?") || lower.contains("？") {
            return nil
        }
        let mentionsDark = ["深色模式", "暗黑模式", "夜间模式", "深色外观", "dark mode"].contains { lower.contains($0) }
        let mentionsLight = ["浅色模式", "亮色模式", "日间模式", "浅色外观", "白天模式", "light mode"].contains { lower.contains($0) }
        guard mentionsDark || mentionsLight else { return nil }
        // 必须包含明确的切换/开启/关闭动作词，绝不把问句或讨论误判为切换外观。
        let actionVerbs = [
            "切换", "切到", "切成", "切回", "改成", "改为", "改回", "调成", "调回", "设为", "设置成", "设置为", "换成", "换回", "恢复",
            "开启", "打开", "启用", "关闭", "退出", "关掉", "使用", "用",
            "switch", "enable", "disable", "turn on", "turn off", "set ", "toggle", "use ",
        ]
        guard actionVerbs.contains(where: { lower.contains($0) }) else { return nil }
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

    /// 按最长别名优先匹配的规范应用表：同一位置先匹配最长专名并消费文本，避免“Safari浏览器”误中“浏览器”、“网易云音乐”误中“音乐”。
    private static let appAliasEntries: [(alias: String, canonical: String)] = {
        let raw: [(aliases: [String], canonical: String)] = [
            (["google chrome", "谷歌浏览器", "chrome"], "Google Chrome"),
            (["safari浏览器", "safari"], "Safari"),
            (["microsoft edge", "edge浏览器", "edge"], "Microsoft Edge"),
            (["arc浏览器", "arc"], "Arc"),
            (["firefox浏览器", "火狐浏览器", "firefox"], "Firefox"),
            (["浏览器"], "Google Chrome"),
            (["网易云音乐", "neteasemusic"], "NeteaseMusic"),
            (["apple music", "音乐", "music"], "Music"),
            (["系统设置", "system settings", "设置"], "System Settings"),
            (["wps office", "wps表格", "wps"], "WPS Office"),
            (["备忘录", "笔记", "notes"], "Notes"),
            (["微信", "wechat"], "WeChat"),
            (["终端", "terminal"], "Terminal"),
            (["计算器", "calculator"], "Calculator"),
            (["邮件", "mail"], "Mail"),
            (["日历", "calendar"], "Calendar"),
            (["预览", "preview"], "Preview"),
            (["信息", "messages"], "Messages"),
            (["访达", "finder"], "Finder"),
            (["chatgpt"], "ChatGPT"),
            (["飞书", "lark"], "Lark"),
            (["钉钉", "dingtalk"], "DingTalk"),
        ]
        return raw.flatMap { entry in
            entry.aliases.map { (alias: $0.lowercased(), canonical: entry.canonical) }
        }.sorted { lhs, rhs in
            if lhs.alias.count != rhs.alias.count {
                return lhs.alias.count > rhs.alias.count
            }
            return lhs.alias < rhs.alias
        }
    }()

    private static func parseQuitAppsIntent(primary: String, lower: String) -> Intent? {
        if lower.contains("?") || lower.contains("？") {
            return nil
        }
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
        // 先检查是否包含任何非退出/非返回桌面的混合动作（如“关闭备忘录然后打开微信”）：
        // 一旦存在混合动作，绝不能按批量退出抢占，必须交给多步规划器！
        let extraActionCues = [
            "打开", "启动", "切到", "切换到", "进入", "搜索", "搜一下", "发送", "发给", "写", "输入", "点击",
            "查看", "看看", "整理", "复制", "移动", "调到", "调整", "设置", "新建", "创建",
            "open ", "launch ", "switch to ", "search ", "send ", "write ", "type ", "click ", "copy ", "move ",
        ]
        // 仅允许“切到桌面/切换到桌面”作为返回桌面意图，其余“切到/打开…”均视为混合动作。
        let showDesktopCues = ["返回桌面", "回到桌面", "返回到桌面", "显示桌面", "回桌面", "切到桌面", "切换到桌面", "show desktop", "return to desktop", "back to desktop"]
        let wantsDesktop = showDesktopCues.contains { lower.contains($0) }
        var strippedForActionCheck = lower
        for desktopCue in showDesktopCues {
            strippedForActionCheck = strippedForActionCheck.replacingOccurrences(of: desktopCue, with: " ")
        }
        // 去掉“系统设置”免得误撞 extraActionCues 里的“设置”。
        strippedForActionCheck = strippedForActionCheck.replacingOccurrences(of: "系统设置", with: " ")
        if extraActionCues.contains(where: { strippedForActionCheck.contains($0) }) {
            return nil
        }

        // 最长别名消耗扫描：按出现顺序记录已消费区间，防止短词（如“浏览器”“音乐”）二次命中长专名子串。
        var remaining = lower
        var hits: [(position: String.Index, canonical: String)] = []
        for item in appAliasEntries {
            if let range = remaining.range(of: item.alias) {
                // 英文短词（如 arc / mail）前后若是字母则跳过，避免误中单词子串。
                if item.alias.allSatisfy(\.isASCII) {
                    let beforeOK = range.lowerBound == remaining.startIndex
                        || !remaining[remaining.index(before: range.lowerBound)].isLetter
                    let afterOK = range.upperBound == remaining.endIndex
                        || !remaining[range.upperBound].isLetter
                    guard beforeOK && afterOK else { continue }
                }
                if !hits.contains(where: { $0.canonical == item.canonical }) {
                    hits.append((position: range.lowerBound, canonical: item.canonical))
                }
                let mask = String(repeating: " ", count: remaining[range].count)
                remaining.replaceSubrange(range, with: mask)
            }
        }
        let matchedApps = hits
            .sorted { $0.position < $1.position }
            .map(\.canonical)
            .filter { $0 != "Finder" }
        guard !matchedApps.isEmpty else { return nil }
        return .quitAppsAndOptionalDesktop(apps: matchedApps, showDesktop: wantsDesktop)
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

    private static func liveQuitExecutor() -> QuitExecutor {
        QuitExecutor(
            findRunningApp: { appName in
                await runningAppMatch(for: appName)
            },
            quitGracefully: { running in
                let escaped = running.appleScriptName.replacingOccurrences(of: "\"", with: "\\\"")
                _ = await runAppleScript(#"tell application "\#(escaped)" to quit"#)
                return await waitUntilExited(pid: running.pid, timeoutSeconds: 1.2)
            },
            retryTerminate: { running in
                await MainActor.run {
                    _ = NSRunningApplication(processIdentifier: running.pid)?.terminate()
                }
                return await waitUntilExited(pid: running.pid, timeoutSeconds: 0.8)
            },
            showDesktop: {
                await hideVisibleWindowsToShowDesktop()
            }
        )
    }

    private static func runningAppMatch(for canonicalName: String) async -> RunningAppHandle? {
        await MainActor.run {
            let lower = canonicalName.lowercased()
            // 每个规范应用严格映射到其唯一官方 Bundle ID（绝不允许 Chrome 模糊匹配 Safari/Arc/Edge）。
            let bundleHints: [String: [String]] = [
                "Google Chrome": ["com.google.Chrome"],
                "Safari": ["com.apple.Safari"],
                "Microsoft Edge": ["com.microsoft.edgemac"],
                "Arc": ["company.thebrowser.Browser"],
                "Firefox": ["org.mozilla.firefox"],
                "Notes": ["com.apple.Notes"],
                "WPS Office": ["com.kingsoft.wpsoffice.mac.global", "com.kingsoft.wpsoffice.mac"],
                "WeChat": ["com.tencent.xinWeChat"],
                "System Settings": ["com.apple.systempreferences"],
                "Terminal": ["com.apple.Terminal"],
                "Calculator": ["com.apple.calculator"],
                "Music": ["com.apple.Music"],
                "NeteaseMusic": ["com.netease.163music"],
                "Mail": ["com.apple.mail"],
                "Calendar": ["com.apple.iCal"],
                "Preview": ["com.apple.Preview"],
                "Messages": ["com.apple.MobileSMS"],
                "ChatGPT": ["com.openai.chat"],
                "Lark": ["com.electron.lark", "com.bytedance.feishu"],
                "DingTalk": ["com.alibaba.DingTalkMac"],
            ]
            let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.activationPolicy == .regular }
            if let bundles = bundleHints[canonicalName] {
                for bundle in bundles {
                    if let app = running.first(where: { $0.bundleIdentifier?.lowercased() == bundle.lowercased() }) {
                        let name = app.localizedName ?? canonicalName
                        return RunningAppHandle(pid: app.processIdentifier, displayName: name, appleScriptName: name)
                    }
                }
                return nil
            }
            if let app = running.first(where: {
                ($0.localizedName?.lowercased() == lower)
                    || ($0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == lower)
            }) {
                let name = app.localizedName ?? canonicalName
                return RunningAppHandle(pid: app.processIdentifier, displayName: name, appleScriptName: name)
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
