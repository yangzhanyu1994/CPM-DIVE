import Foundation

/// 受控终端命令的三级安全判定结果。
public enum ShellCommandDecision: Equatable, Sendable {
    /// 只读查询、安全新建本地文件/文件夹、生成表格等可逆低风险命令：0 确认直接执行。
    case allow
    /// 涉及删除文件、网络外传、安装软件包或修改系统配置：必须经用户确认框放行。
    case confirm(reason: String)
    /// 涉及提权、窃取密钥/钥匙串/SSH、篡改 TCC 或毁灭性磁盘操作：永久硬拦截。
    case block(reason: String)
}

/// 可移植的终端命令安全策略审查器：
/// 所有由大模型生成的本机 Shell 命令在执行前都必须通过此策略判定，绝不放宽硬安全红线。
public enum ShellCommandPolicy: Sendable {
    /// 审查单条即将交给 `/bin/zsh -c` 执行的命令文本。
    public static func evaluate(_ command: String) -> ShellCommandDecision {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .block(reason: "空命令被拒绝。")
        }
        let lower = trimmed.lowercased()

        // 1. 永久硬拦截：提权、窃取凭据/敏感目录、篡改 TCC、毁灭性命令、持久化后门。
        let blockedPatterns: [(pattern: String, reason: String)] = [
            (#"(^|[;&|\s])(sudo|su|doas)(\s|$)"#, "禁止执行提权命令（sudo/su/doas）。"),
            (#"administrator\s+privileges"#, "禁止通过 AppleScript 请求管理员提权。"),
            (#"(~|\$home|/users/[^/\s]+)/\.ssh\b"#, "禁止访问 ~/.ssh 私钥目录。"),
            (#"/library/keychains|login\.keychain|security\s+(find-generic-password|find-internet-password|dump-keychain|export)"#, "禁止读取或导出 macOS 钥匙串凭据。"),
            (#"\btccutil\b|tcc\.db"#, "禁止修改系统 TCC 隐私权限数据库。"),
            (#"cookies\.sqlite|cookies(\s|$)|local\s+state|login\s+data"#, "禁止读取浏览器 Cookie 或密码数据库。"),
            (#"(^|[;&|\s])(printenv|env)(\s*[|;>&]|$)"#, "禁止转储环境变量（防止泄露密钥）。"),
            (#"/etc/shadow|/etc/sudoers"#, "禁止访问系统认证文件。"),
            (#"\brm\s+-[a-z]*r[a-z]*f[a-z]*\s+(/(\s|$)|~(\s|$)|\$home(\s|$)|/\*)"#, "禁止执行毁灭性递归删除命令。"),
            (#"\b(mkfs|diskutil\s+erase\w*|dd\s+if=|shutdown|reboot|halt)\b"#, "禁止执行磁盘格式化、关机或重启命令。"),
            (#"\b(launchctl\s+(load|bootstrap)|crontab)\b"#, "禁止修改系统后台持久化启动项。"),
            (#":\(\)\s*\{"#, "禁止执行 Fork 炸弹。"),
            (#"\b(curl|wget)\b[^|]*\|\s*(sh|bash|zsh)\b"#, "禁止直接下载并管道执行远程脚本。"),
        ]
        for rule in blockedPatterns {
            if lower.range(of: rule.pattern, options: .regularExpression) != nil {
                return .block(reason: rule.reason)
            }
        }

        // 2. 必须经用户确认框放行：文件删除、外发上传数据、装包、改系统设置、强杀进程。
        let confirmPatterns: [(pattern: String, reason: String)] = [
            (#"(^|[;&|\s])(?:rm|unlink|rmdir|srm|trash|/usr/bin/trash)(\s|$)|/\.trash\b"#, "此终端命令将删除或移除文件到废纸篓，需要你确认。"),
            (#"\bcurl\b[^;&|]*(\s-[a-z]*[dfx]|\s--data|\s--upload-file|\s-x\s*(post|put|delete))"#, "此终端命令会向外部网络发送数据，需要你确认。"),
            (#"(^|[;&|\s])(scp|sftp|rsync|nc|netcat|ftp)(\s|$)"#, "此终端命令涉及远程传输文件或网络连接，需要你确认。"),
            (#"\b(brew\s+(install|uninstall|upgrade)|pip3?\s+install|npm\s+install\s+-g|mas\s+install)\b"#, "此终端命令将安装或卸载软件/依赖包，需要你确认。"),
            (#"\b(defaults\s+write|defaults\s+delete|chmod|chown|killall|pkill|kill\s+-9)\b"#, "此终端命令会修改系统配置、权限或强制结束进程，需要你确认。"),
            (#"\bgit\s+(push|reset\s+--hard|clean\s+-f)\b"#, "此命令会推送远端或清理未跟踪更改，需要你确认。"),
        ]
        for rule in confirmPatterns {
            if lower.range(of: rule.pattern, options: .regularExpression) != nil {
                return .confirm(reason: rule.reason)
            }
        }

        // 3. 显式安全白名单：仅常用只读查询、安全建目录、本地表格生成或快捷指令可 0 确认直通；
        // 其余未列入白名单的任意写/执行命令均默认走确认框完整展示后放行，绝不默认裸奔放行。
        if isExplicitlyAllowedSafeCommand(trimmed) {
            return .allow
        }
        return .confirm(reason: "此终端命令不在默认只读/本地安全工具白名单中，请核对完整命令后确认执行。")
    }

    /// 校验命令（含 `&&` / `;` / `|` 分段）是否全部落在安全的只读查询或受控本地工具白名单内。
    private static func isExplicitlyAllowedSafeCommand(_ command: String) -> Bool {
        // 含子命令替换或反引号动态求值时，一律交给用户确认。
        if command.contains("`") || command.contains("$(") {
            return false
        }
        // 含写文件重定向（如 `>`、`>>`）时，仅允许重定向到用户主目录/桌面/文稿/下载/临时目录且非隐藏配置，否则确认。
        let segments = splitShellSegments(command)
        guard !segments.isEmpty else { return false }

        let readOnlyTools: Set<String> = [
            "ls", "pwd", "whoami", "id", "uname", "date", "cal", "uptime", "hostname",
            "sw_vers", "sysctl", "pmset", "vm_stat", "df", "du", "stat", "file", "wc",
            "head", "tail", "sort", "uniq", "cut", "tr", "grep", "egrep", "fgrep", "rg",
            "awk", "find", "mdfind", "mdls", "ps", "top", "ifconfig", "ipconfig",
            "networksetup", "scutil", "system_profiler", "diskutil", "echo", "printf",
            "cat", "which", "basename", "dirname", "realpath", "true", "false",
        ]

        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            guard let executable = leadingExecutable(of: trimmed) else { return false }

            if readOnlyTools.contains(executable) {
                // 禁止用只读工具重定向覆盖系统或隐藏配置目录。
                if containsUnsafeRedirection(lower) { return false }
                // diskutil 仅放行只读 info/list。
                if executable == "diskutil",
                   !lower.hasPrefix("diskutil list"),
                   !lower.hasPrefix("diskutil info") {
                    return false
                }
                continue
            }

            if executable == "mkdir" {
                if containsUnsafeRedirection(lower) || targetsProtectedSystemPath(lower) { return false }
                continue
            }

            if executable == "mv" {
                // 仅放行带 `-n`（绝不覆盖同名文件）、不带 `-f`、无重定向且不触碰系统目录或废纸篓的安全移动/重命名。
                let hasNoClobber = lower.range(of: #"\bmv\s+-[a-z]*n"#, options: .regularExpression) != nil
                let hasForce = lower.range(of: #"\bmv\s+-[a-z]*f"#, options: .regularExpression) != nil
                if hasNoClobber, !hasForce,
                   !containsUnsafeRedirection(lower),
                   !targetsProtectedSystemPath(lower),
                   !lower.contains(".trash") {
                    continue
                }
                return false
            }

            if executable == "cp" {
                // 仅放行带 `-n`（绝不覆盖同名文件）、不带 `-f`、无重定向且不触碰系统目录的安全复制。
                let hasNoClobber = lower.range(of: #"\bcp\s+-[a-z]*n"#, options: .regularExpression) != nil
                let hasForce = lower.range(of: #"\bcp\s+-[a-z]*f"#, options: .regularExpression) != nil
                if hasNoClobber, !hasForce,
                   !containsUnsafeRedirection(lower),
                   !targetsProtectedSystemPath(lower),
                   !lower.contains(".trash") {
                    continue
                }
                return false
            }

            if executable == "zip" || executable == "unzip" {
                // zip 打包与 unzip -n（不覆盖已有文件）在用户目录内属于安全可逆操作；禁止覆盖或触碰系统目录。
                if containsUnsafeRedirection(lower) || targetsProtectedSystemPath(lower) { return false }
                if executable == "unzip",
                   lower.range(of: #"\bunzip\s+-[a-z]*n"#, options: .regularExpression) == nil {
                    return false
                }
                continue
            }

            if executable == "open" {
                if lower.contains("-a terminal") || lower.contains("-a iterm") { return false }
                continue
            }

            if executable == "shortcuts" {
                if lower.hasPrefix("shortcuts run ") || lower.hasPrefix("shortcuts list") {
                    continue
                }
                return false
            }

            if executable == "python3" {
                // 允许纯本地无网络、无系统破坏、无外部子进程的轻量 python3 脚本（如生成桌面 Excel/CSV）。
                let riskyPython = [
                    "urllib", "requests", "http.client", "socket", "subprocess",
                    "os.system", "os.remove", "os.unlink", "shutil.rmtree", "eval(", "exec(",
                ]
                if riskyPython.contains(where: { lower.contains($0) }) || targetsProtectedSystemPath(lower) {
                    return false
                }
                continue
            }

            // 其余命令一律要求确认。
            return false
        }
        return true
    }

    private static func splitShellSegments(_ command: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if escaped {
                current.append(c)
                escaped = false
                i += 1
                continue
            }
            if c == "\\", !inSingle {
                escaped = true
                current.append(c)
                i += 1
                continue
            }
            if c == "'", !inDouble {
                inSingle.toggle()
                current.append(c)
                i += 1
                continue
            }
            if c == "\"", !inSingle {
                inDouble.toggle()
                current.append(c)
                i += 1
                continue
            }
            if !inSingle, !inDouble {
                if c == ";" || c == "\n" {
                    result.append(current)
                    current = ""
                    i += 1
                    continue
                }
                if c == "&", i + 1 < chars.count, chars[i + 1] == "&" {
                    result.append(current)
                    current = ""
                    i += 2
                    continue
                }
                if c == "|" {
                    result.append(current)
                    current = ""
                    i += (i + 1 < chars.count && chars[i + 1] == "|") ? 2 : 1
                    continue
                }
            }
            current.append(c)
            i += 1
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(current)
        }
        return result
    }

    private static func leadingExecutable(of segment: String) -> String? {
        let tokens = segment.split(whereSeparator: \.isWhitespace).map(String.init)
        for token in tokens {
            // 跳过段首的临时变量赋值（例如 LC_ALL=C ls）。
            if token.contains("="), !token.hasPrefix("="), !token.hasPrefix("-") {
                continue
            }
            let base = (token as NSString).lastPathComponent.lowercased()
            return base.isEmpty ? nil : base
        }
        return nil
    }

    private static func containsUnsafeRedirection(_ lowerSegment: String) -> Bool {
        // 允许 2>/dev/null 这类错误静默重定向，其余文件重定向统一确认。
        let cleaned = lowerSegment
            .replacingOccurrences(of: "2>/dev/null", with: "")
            .replacingOccurrences(of: "2>&1", with: "")
        return cleaned.contains(">")
    }

    private static func targetsProtectedSystemPath(_ lowerSegment: String) -> Bool {
        let protected = ["/system/", "/library/", "/etc/", "/usr/", "/bin/", "/sbin/", "/private/etc/"]
        return protected.contains(where: { lowerSegment.contains($0) })
    }
}
