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
            (#"(^|[;&|\s])(rm|unlink|rmdir|srm|trash)(\s|$)|/\.trash\b"#, "此终端命令将删除或移除文件到废纸篓，需要你确认。"),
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

        return .allow
    }
}
