import AppKit
import Foundation
import os
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveRuntime

/// 受控终端单次执行结果（输出已经过脱敏和截断）。
public struct ShellExecutionResult: Equatable, Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool

    public var combinedOutput: String {
        let parts = [stdout, stderr].filter { !$0.isEmpty }
        return parts.joined(separator: "\n")
    }
}

/// 在严格剥离敏感环境变量、限时 15 秒并脱敏输出的前提下，通过 `/bin/zsh -c` 执行受控本机命令。
public enum LocalShellExecutor: Sendable {
    public static func run(
        command: String,
        timeoutSeconds: Double = 15,
        maxOutputCharacters: Int = 4_000
    ) async -> ShellExecutionResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-c", command]
                process.currentDirectoryURL = URL.homeDirectory

                // 仅保留安全的最小运行环境变量，剥离一切 API Key / Token 环境变量。
                let home = URL.homeDirectory.path
                process.environment = [
                    "HOME": home,
                    "USER": NSUserName(),
                    "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                    "LANG": "zh_CN.UTF-8",
                    "LC_ALL": "zh_CN.UTF-8",
                ]

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: ShellExecutionResult(
                        exitCode: -1, stdout: "", stderr: "Failed to launch shell process", timedOut: false
                    ))
                    return
                }

                let timedOutLock = OSAllocatedUnfairLock(initialState: false)
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    timedOutLock.withLock { $0 = true }
                    if process.isRunning { process.terminate() }
                }
                timer.resume()

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timer.cancel()

                let timedOut = timedOutLock.withLock { $0 }
                let rawOut = String(data: outData.prefix(65_536), encoding: .utf8) ?? ""
                let rawErr = String(data: errData.prefix(32_768), encoding: .utf8) ?? ""
                let safeOut = truncate(Redactor.redact(rawOut).trimmingCharacters(in: .whitespacesAndNewlines), limit: maxOutputCharacters)
                let safeErr = truncate(Redactor.redact(rawErr).trimmingCharacters(in: .whitespacesAndNewlines), limit: maxOutputCharacters / 2)

                continuation.resume(returning: ShellExecutionResult(
                    exitCode: process.terminationStatus,
                    stdout: safeOut,
                    stderr: safeErr,
                    timedOut: timedOut
                ))
            }
        }
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n…（输出已截断）"
    }
}

/// 端到端「自然语言任务 → 强模型生成精准 macOS 终端命令 → ShellCommandPolicy 三级审核（按需弹确认框）→ 执行并返回结果」闭环。
public enum ShellTaskPipeline: Sendable {
    public struct Outcome: Equatable, Sendable {
        public var succeeded: Bool
        public var blocked: Bool
        public var command: String?
        public var message: String
    }

    /// 判断自然语言请求是否更适合直接走本机终端/脚本秒杀（如创建 Excel/CSV/文件夹、查本机文件、查系统状态、跑快捷指令或显式终端命令）。
    /// 严禁拦截网页整理到备忘录、普通开关软件或游戏控制。
    public static func matches(_ request: String) -> Bool {
        let lower = request.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard lower.count >= 4 else { return false }
        let negative = ["不要", "别", "不用", "勿", "取消"]
        if negative.contains(where: { lower.hasPrefix($0) }) { return false }
        if WebResearchToNotesPipeline.matches(request) { return false }

        // 1. 显式要求用终端 / 命令行 / 脚本 / 快捷指令。
        let explicitShell = [
            "用终端", "终端执行", "终端运行", "终端帮我", "命令行", "跑个脚本", "运行脚本", "执行命令",
            "运行命令", "shell", "快捷指令", "run command", "run shell", "in terminal",
        ]
        if explicitShell.contains(where: { lower.contains($0) }) { return true }

        // 2. 创建本地表格/文件/文件夹（直接用 python3/zsh 生成标准 .xlsx/.csv 并打开，彻底避开 WPS 登录窗）。
        let localFileCreate = [
            "新建excel", "建一个excel", "做一个excel", "做个excel", "生成excel", "新建一个excel",
            "新建表格", "做个表格", "建一个表格", "生成表格", "生成csv", "新建csv",
            "新建文件夹", "创建文件夹", "建个文件夹", "建一个文件夹",
            "create excel", "make an excel", "create folder", "make a folder",
        ]
        if localFileCreate.contains(where: { lower.contains($0) }) { return true }

        // 3. 本机文件目录查询、搜索与批量整理。
        let localFileOps = [
            "桌面有什么文件", "桌面上有什么", "桌面上有哪些", "桌面有哪些文件", "看看桌面有什么",
            "下载目录有什么", "下载文件夹有什么", "文稿里有什么",
            "查找文件", "找一下文件", "搜一下文件", "搜一下电脑里的文件", "批量改名", "批量重命名",
            "整理桌面文件", "按类型整理桌面", "归档桌面", "归类桌面",
        ]
        if localFileOps.contains(where: { lower.contains($0) }) { return true }

        // 4. 本机系统状态/硬件/进程查询（组合语义匹配，避免绕去开“活动监视器”）。
        let systemTargets = [
            "电量", "电池", "磁盘", "硬盘", "存储空间", "内存", "cpu", "ip地址", "本机ip", "当前ip",
            "wifi", "wi-fi", "后台程序", "后台进程", "运行了哪些程序", "开了哪些软件", "系统版本", "电脑配置",
            "battery", "disk space", "memory usage", "cpu usage", "my ip",
        ]
        let queryVerbs = ["查", "看", "检测", "多少", "什么", "哪些", "占用", "剩余", "状态", "情况", "check", "show", "what", "how much"]
        if systemTargets.contains(where: { lower.contains($0) }),
           queryVerbs.contains(where: { lower.contains($0) }) || lower.count <= 10 {
            return true
        }

        return false
    }

    /// 执行完整的受控终端闭环。
    public static func run(
        request: String,
        generator: any GeneratorProvider,
        overlay: any Overlay,
        locale: String
    ) async -> Outcome {
        let zh = locale.lowercased().hasPrefix("zh")
        await overlay.show(state: .thinking, detail: zh ? "CPM DIVE · 生成本机终端命令…" : "Generating safe shell command…")

        // 1. 让强文本模型把用户需求翻译为单条干净、可执行的 macOS zsh 命令。
        guard let planned = try? await generateShellCommand(request: request, generator: generator) else {
            return Outcome(succeeded: false, blocked: false, command: nil,
                           message: zh ? "未能生成可执行的终端命令。" : "Could not plan a shell command.")
        }

        // 2. 通过 ShellCommandPolicy 严格三级审查。
        switch ShellCommandPolicy.evaluate(planned.command) {
        case let .block(reason):
            ShortcutTrace.log("shell-pipeline blocked reason=\(reason)")
            await overlay.showAnswer(reason, isComplete: true)
            return Outcome(succeeded: false, blocked: true, command: planned.command, message: reason)

        case let .confirm(reason):
            ShortcutTrace.log("shell-pipeline requesting confirmation")
            let step = ActionStep(
                id: UUID(),
                action: .openApplication(name: "Terminal"),
                rationale: planned.summary,
                risk: .high,
                origin: .planner
            )
            let confirmation = ConfirmationRequest(
                id: UUID(),
                summary: zh
                    ? "即将执行终端命令（\(planned.summary)）：\(reason)\n命令：\(String(planned.command.prefix(160)))"
                    : "Confirm shell command (\(planned.summary)): \(reason)\n\(String(planned.command.prefix(160)))",
                risk: .high,
                step: step,
                expiresAt: Date().addingTimeInterval(20)
            )
            let approved = await overlay.requestConfirmation(confirmation)
            guard approved else {
                let msg = zh ? "已取消执行该终端命令。" : "Shell command cancelled."
                await overlay.showAnswer(msg, isComplete: true)
                return Outcome(succeeded: false, blocked: true, command: planned.command, message: msg)
            }

        case .allow:
            break
        }

        // 3. 在安全沙箱环境中执行命令。
        await overlay.show(state: .acting, detail: zh ? "CPM DIVE · 终端执行中：\(planned.summary)" : "Running: \(planned.summary)")
        let result = await LocalShellExecutor.run(command: planned.command, timeoutSeconds: 15)
        ShortcutTrace.log("shell-pipeline exit=\(result.exitCode) timedOut=\(result.timedOut) outChars=\(result.stdout.count) errChars=\(result.stderr.count)")

        if result.timedOut {
            let msg = zh ? "终端命令执行超过 15 秒已自动中止。" : "Shell command timed out after 15s."
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(succeeded: false, blocked: false, command: planned.command, message: msg)
        }

        if result.exitCode != 0 {
            let errDetail = result.stderr.isEmpty ? "exit \(result.exitCode)" : String(result.stderr.prefix(180))
            let msg = zh ? "终端命令执行失败：\(errDetail)" : "Shell command failed: \(errDetail)"
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(succeeded: false, blocked: false, command: planned.command, message: msg)
        }

        // 4. 整理清晰直观的中文结果反馈给用户。
        let outputPreview = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalMessage: String
        if outputPreview.isEmpty {
            finalMessage = zh ? "已完成：\(planned.summary)。" : "Done: \(planned.summary)."
        } else if outputPreview.count <= 420 {
            finalMessage = zh ? "已完成（\(planned.summary)）：\n\(outputPreview)" : "Done (\(planned.summary)):\n\(outputPreview)"
        } else {
            finalMessage = (try? await summarizeOutput(request: request, output: outputPreview, generator: generator, zh: zh))
                ?? (zh ? "已完成（\(planned.summary)）：\n\(String(outputPreview.prefix(420)))…" : String(outputPreview.prefix(420)))
        }
        await overlay.showAnswer(finalMessage, isComplete: true)
        return Outcome(succeeded: true, blocked: false, command: planned.command, message: finalMessage)
    }

    private static func generateShellCommand(
        request: String,
        generator: any GeneratorProvider
    ) async throws -> (summary: String, command: String)? {
        let system = """
        You are a macOS zsh command generator for CPM DIVE.
        Convert the user's request into ONE safe, self-contained macOS zsh command (no sudo, no reading ~/.ssh or Keychains or env secrets).
        Guidelines:
        - Use $HOME/Desktop, $HOME/Downloads, $HOME/Documents for user folders.
        - To create an Excel/spreadsheet file without opening slow login dialogs: use python3 to write a clean UTF-8-BOM .csv (or .xlsx if openpyxl is installed, else .csv) on $HOME/Desktop and run `open "<filepath>"` so the user sees it immediately.
        - Keep commands concise, deterministic, and single-shot.
        Output STRICT JSON only (no markdown fences):
        {"summary":"10字以内中文简述","command":"exact zsh command"}
        """
        let req = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: [.text(system)]),
                ChatMessage(role: .user, content: [.text(request)]),
            ],
            maxOutputTokens: 450,
            temperature: 0.1,
            reasoningEffort: "low"
        )
        var raw = ""
        for try await event in generator.generate(req) {
            if case let .textDelta(delta) = event { raw += delta }
        }
        return parsePlannedCommand(raw)
    }

    /// 解析模型返回的 JSON 命令计划（兼容偶发 Markdown 围栏）。
    public static func parsePlannedCommand(_ raw: String) -> (summary: String, command: String)? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^```(?:json)?\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*```$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}"),
              start <= end else { return nil }
        let jsonSlice = String(cleaned[start...end])
        guard let data = jsonSlice.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = (obj["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !command.isEmpty else { return nil }
        let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (summary?.isEmpty == false ? summary! : "终端执行", command)
    }

    private static func summarizeOutput(
        request: String,
        output: String,
        generator: any GeneratorProvider,
        zh: Bool
    ) async throws -> String {
        let sys = zh
            ? "请根据终端命令输出，用简洁清晰的中文直接回答用户需求（不超过 350 字，保留关键文件名、数值与结果）。"
            : "Summarize this shell output concisely to answer the user's request."
        let req = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: [.text(sys)]),
                ChatMessage(role: .user, content: [.text("需求：\(request)\n\n<output>\n\(output)\n</output>")]),
            ],
            maxOutputTokens: 400,
            temperature: 0.2
        )
        var text = ""
        for try await event in generator.generate(req) {
            if case let .textDelta(delta) = event { text += delta }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
