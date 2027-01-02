import AppKit
import Darwin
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
    public var cancelled: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool, cancelled: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.cancelled = cancelled
    }

    public var combinedOutput: String {
        let parts = [stdout, stderr].filter { !$0.isEmpty }
        return parts.joined(separator: "\n")
    }
}

/// 在严格剥离敏感环境变量、限时 15 秒、并发读取双路输出防死锁、取消即终止子进程并脱敏输出的前提下，通过 `/bin/zsh -c` 执行受控本机命令。
public enum LocalShellExecutor: Sendable {
    private final class ProcessCancellationBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<(process: Process?, cancelled: Bool)>(initialState: (nil, false))

        func attach(_ process: Process) -> Bool {
            lock.withLock { state in
                state.process = process
                return state.cancelled
            }
        }

        func cancel() {
            let proc = lock.withLock { state -> Process? in
                state.cancelled = true
                return state.process
            }
            if let proc {
                Self.terminateProcess(proc)
            }
        }

        var isCancelled: Bool { lock.withLock { $0.cancelled } }

        static func terminateProcess(_ process: Process) {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(300)) {
                if process.isRunning, pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }

    public static func run(
        command: String,
        timeoutSeconds: Double = 15,
        maxOutputCharacters: Int = 4_000
    ) async -> ShellExecutionResult {
        if Task.isCancelled {
            return ShellExecutionResult(exitCode: -1, stdout: "", stderr: "", timedOut: false, cancelled: true)
        }
        let box = ProcessCancellationBox()
        return await withTaskCancellationHandler {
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

                    if box.attach(process) {
                        continuation.resume(returning: ShellExecutionResult(
                            exitCode: -1, stdout: "", stderr: "", timedOut: false, cancelled: true
                        ))
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(returning: ShellExecutionResult(
                            exitCode: -1, stdout: "", stderr: "Failed to launch shell process", timedOut: false, cancelled: false
                        ))
                        return
                    }

                    if box.isCancelled {
                        ProcessCancellationBox.terminateProcess(process)
                    }

                    let timedOutLock = OSAllocatedUnfairLock(initialState: false)
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler {
                        timedOutLock.withLock { $0 = true }
                        ProcessCancellationBox.terminateProcess(process)
                    }
                    timer.resume()

                    // 并发流式读取 stdout 与 stderr 并限制缓存大小，彻底消除 64KB 管道死锁与大输出爆内存风险。
                    let readGroup = DispatchGroup()
                    let outStorage = OSAllocatedUnfairLock(initialState: Data())
                    let errStorage = OSAllocatedUnfairLock(initialState: Data())

                    readGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let data = readPipeCapped(outPipe.fileHandleForReading, maxBytes: 65_536)
                        outStorage.withLock { $0 = data }
                        readGroup.leave()
                    }

                    readGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let data = readPipeCapped(errPipe.fileHandleForReading, maxBytes: 32_768)
                        errStorage.withLock { $0 = data }
                        readGroup.leave()
                    }

                    process.waitUntilExit()
                    readGroup.wait()
                    timer.cancel()

                    let timedOut = timedOutLock.withLock { $0 }
                    let cancelled = box.isCancelled
                    let outData = outStorage.withLock { $0 }
                    let errData = errStorage.withLock { $0 }
                    let rawOut = String(decoding: outData, as: UTF8.self)
                    let rawErr = String(decoding: errData, as: UTF8.self)
                    let safeOut = truncate(Redactor.redact(rawOut).trimmingCharacters(in: .whitespacesAndNewlines), limit: maxOutputCharacters)
                    let safeErr = truncate(Redactor.redact(rawErr).trimmingCharacters(in: .whitespacesAndNewlines), limit: maxOutputCharacters / 2)

                    continuation.resume(returning: ShellExecutionResult(
                        exitCode: process.terminationStatus,
                        stdout: safeOut,
                        stderr: safeErr,
                        timedOut: timedOut,
                        cancelled: cancelled
                    ))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// 持续排空管道直至 EOF，但仅保留前 `maxBytes` 字节，防止子进程写满管道缓冲阻塞或耗尽内存。
    private static func readPipeCapped(_ handle: FileHandle, maxBytes: Int) -> Data {
        var buffer = Data()
        buffer.reserveCapacity(min(maxBytes, 8_192))
        while true {
            let chunk: Data
            do {
                guard let next = try handle.read(upToCount: 4_096), !next.isEmpty else { break }
                chunk = next
            } catch {
                break
            }
            if buffer.count < maxBytes {
                let remaining = maxBytes - buffer.count
                buffer.append(chunk.prefix(remaining))
            }
        }
        return buffer
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n…（输出已截断）"
    }
}

/// 端到端「自然语言任务 → 强模型生成精准 macOS 终端命令 → ShellCommandPolicy 三级审核（按需弹确认框）→ 执行并返回结果」闭环。
public enum ShellTaskPipeline: Sendable {
    /// 明确区分未匹配、规划失败、被拦截、已取消、超时、已启动后执行失败与成功，确保只有未匹配才交由下一路径，杜绝重复执行。
    public enum Status: Equatable, Sendable {
        case unmatched
        case planFailed
        case blocked
        case cancelled
        case timedOut
        case failed
        case succeeded
    }

    public struct Outcome: Equatable, Sendable {
        public var status: Status
        public var succeeded: Bool
        public var blocked: Bool
        public var command: String?
        public var message: String

        public init(status: Status, command: String?, message: String) {
            self.status = status
            self.succeeded = (status == .succeeded)
            self.blocked = (status == .blocked || status == .cancelled)
            self.command = command
            self.message = message
        }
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
        // 若用户明确要求打开或在 WPS / Excel / Numbers 界面内操作且未要求终端/脚本，则交由桌面规划器直接操作该应用。
        let guiSpreadsheetAppCues = [
            "打开wps", "打开 wps", "在wps", "在 wps", "用wps", "用 wps", "wps里", "wps中",
            "打开numbers", "打开 numbers", "在numbers", "在 numbers",
            "打开excel", "打开 excel", "在excel", "在 excel",
        ]
        let wantsGuiSpreadsheetApp = guiSpreadsheetAppCues.contains(where: { lower.contains($0) })
        let localFileCreate = [
            "新建excel", "建一个excel", "做一个excel", "做个excel", "生成excel", "新建一个excel",
            "新建表格", "做个表格", "建一个表格", "生成表格", "生成csv", "新建csv",
            "新建文件夹", "创建文件夹", "建个文件夹", "建一个文件夹",
            "create excel", "make an excel", "create folder", "make a folder",
        ]
        if !wantsGuiSpreadsheetApp, localFileCreate.contains(where: { lower.contains($0) }) { return true }

        // 3. 通用本机文件与文件夹操作引擎（查询、搜索、打开文件夹、全向移动/拖出/移入、安全复制、重命名、压缩解压、批量整理）。
        // 显式排除要求操作访达 GUI、办公软件、浏览器、聊天软件或游戏等跨应用交互请求。
        let localFileOps = [
            "桌面有什么文件", "桌面上有什么", "桌面上有哪些", "桌面有哪些文件", "看看桌面有什么",
            "下载目录有什么", "下载文件夹有什么", "文稿里有什么", "文件夹里有什么", "文件夹里面有什么",
            "查找文件", "找一下文件", "搜一下文件", "搜一下电脑里的文件", "批量改名", "批量重命名",
            "整理桌面文件", "按类型整理桌面", "归档桌面", "归类桌面",
        ]
        if localFileOps.contains(where: { lower.contains($0) }) { return true }

        let excludedGuiApps = [
            "访达", "finder", "chatgpt", "gpt", "浏览器", "chrome", "safari",
            "备忘录", "微信", "2048", "切水果", "说明书",
        ]
        // 仅在“打开/使用 WPS/Excel/Numbers 制表或编辑内容”时排除，不误杀“把桌面上 Excel 文件移到回收站/删除/移动/重命名”。
        let excludedSpreadsheetEditing = wantsGuiSpreadsheetApp
        if !excludedGuiApps.contains(where: { lower.contains($0) }), !excludedSpreadsheetEditing {
            let fileSystemObjects = [
                "文件夹", "目录", "文件", "桌面", "下载", "文稿", "压缩包", "表格", "excel", "xlsx", "pdf",
                "folder", "directory", "file", "desktop", "downloads", "documents",
            ]
            let fileSystemActions = [
                // 双向移动/拖出/拖入/挪动/归类（支持 桌面↔文件夹、子文件夹↔桌面、下载↔桌面 等任意方向）
                "移动", "移到", "移出", "移进", "移入", "移至", "挪到", "挪出", "挪进",
                "拖到", "拖出", "拖回", "拖进", "拉到", "拉出", "拉回", "放到", "放进", "拿出", "拿出来",
                "归档", "归类", "整理到", "整理进", "全部移", "全都移",
                // 删除 / 移到废纸篓或回收站（仍经 ShellCommandPolicy 强制弹确认框，绝不绕过安全确认）
                "删除", "删掉", "丢进", "扔到", "扔进", "废纸篓", "回收站", "垃圾桶",
                // 安全复制、重命名、打包压缩、解压、打开文件夹、统计列表
                "复制", "拷贝", "备份到", "重命名", "改名", "压缩", "打包", "解压",
                "move ", "drag ", "rename", "zip ", "unzip ", "archive", "delete", "trash", "remove",
            ]
            let hasFSObject = fileSystemObjects.contains(where: { lower.contains($0) })
            let hasFSAction = fileSystemActions.contains(where: { lower.contains($0) })
            // 明确操作某个本地文件夹（如“打开桌面上叫智能的文件夹”）或执行上述通用文件操作
            let opensLocalFolder = (lower.contains("打开") || lower.contains("open "))
                && (lower.contains("文件夹") || lower.contains("目录") || lower.contains("folder"))
            if (hasFSObject && hasFSAction) || opensLocalFolder {
                // 至少要带一个明确本机文件/目录上下文（桌面/下载/文稿/文件夹/目录/压缩包），防止误拦截普通网页/文本复制。
                let groundedLocalScope = ["桌面", "下载", "文稿", "文件夹", "目录", "压缩包", "desktop", "downloads", "documents", "folder", "directory"]
                if groundedLocalScope.contains(where: { lower.contains($0) }) {
                    return true
                }
            }
        }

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

    /// 执行完整的受控终端闭环（支持注入 `executeCommand` 与 `isExecutionStillAuthorized` 以便测试并防止停止后误执行）。
    public static func run(
        request: String,
        generator: any GeneratorProvider,
        overlay: any Overlay,
        locale: String,
        isExecutionStillAuthorized: (@Sendable () async -> Bool)? = nil,
        executeCommand: @Sendable (String, Double) async -> ShellExecutionResult = { command, timeout in
            await LocalShellExecutor.run(command: command, timeoutSeconds: timeout)
        }
    ) async -> Outcome {
        let zh = locale.lowercased().hasPrefix("zh")
        guard matches(request) else {
            return Outcome(status: .unmatched, command: nil, message: "")
        }
        func isStillAuthorized() async -> Bool {
            guard !Task.isCancelled else { return false }
            return await isExecutionStillAuthorized?() ?? true
        }
        guard await isStillAuthorized() else {
            return Outcome(status: .cancelled, command: nil, message: zh ? "已取消执行该终端命令。" : "Shell command cancelled.")
        }
        await overlay.show(state: .thinking, detail: zh ? "CPM DIVE · 生成本机终端命令…" : "Generating safe shell command…")

        // 1. 让强文本模型把用户需求翻译为单条干净、可执行的 macOS zsh 命令。
        guard let planned = try? await generateShellCommand(request: request, generator: generator) else {
            guard await isStillAuthorized() else {
                return Outcome(status: .cancelled, command: nil, message: zh ? "已取消执行该终端命令。" : "Shell command cancelled.")
            }
            let msg = zh ? "未能生成可执行的终端命令，未重复执行。" : "Could not plan a shell command."
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(status: .planFailed, command: nil, message: msg)
        }

        // 2. 通过 ShellCommandPolicy 严格三级审查。
        switch ShellCommandPolicy.evaluate(planned.command) {
        case let .block(reason):
            ShortcutTrace.log("shell-pipeline blocked reason=\(reason)")
            await overlay.showAnswer(reason, isComplete: true)
            return Outcome(status: .blocked, command: planned.command, message: reason)

        case let .confirm(reason):
            ShortcutTrace.log("shell-pipeline requesting confirmation")
            let step = ActionStep(
                id: UUID(),
                action: .openApplication(name: "Terminal"),
                rationale: planned.summary,
                risk: .high,
                origin: .planner
            )
            // 完整展示将要执行的命令内容，绝不截断隐藏尾部参数。
            let confirmation = ConfirmationRequest(
                id: UUID(),
                summary: zh
                    ? "即将执行终端命令（\(planned.summary)）：\(reason)\n完整命令：\(planned.command)"
                    : "Confirm shell command (\(planned.summary)): \(reason)\nCommand: \(planned.command)",
                risk: .high,
                step: step,
                expiresAt: Date().addingTimeInterval(25)
            )
            let approved = await overlay.requestConfirmation(confirmation)
            guard approved else {
                let msg = zh ? "已取消执行该终端命令。" : "Shell command cancelled."
                await overlay.showAnswer(msg, isComplete: true)
                return Outcome(status: .cancelled, command: planned.command, message: msg)
            }

        case .allow:
            break
        }

        // 3. 在安全沙箱环境中执行命令前再次核对执行资格，杜绝停止后发生真实文件/终端副作用！
        guard await isStillAuthorized() else {
            return Outcome(status: .cancelled, command: planned.command, message: zh ? "已取消执行该终端命令。" : "Shell command cancelled.")
        }
        // 对废纸篓/删除命令记录执行前真实存在的目标路径，防止 `mv -n ~/.Trash` 同名静默跳过却返回 exit=0 谎报成功。
        let preExistingTrashTargets = existingTrashTargets(in: planned.command)
        await overlay.show(state: .acting, detail: zh ? "CPM DIVE · 终端执行中：\(planned.summary)" : "Running: \(planned.summary)")
        let result = await executeCommand(planned.command, 15)
        ShortcutTrace.log("shell-pipeline exit=\(result.exitCode) timedOut=\(result.timedOut) cancelled=\(result.cancelled) outChars=\(result.stdout.count) errChars=\(result.stderr.count)")

        if result.cancelled {
            let msg = zh ? "终端命令已取消并停止（未重复执行）。" : "Shell command cancelled and stopped."
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(status: .cancelled, command: planned.command, message: msg)
        }

        if result.timedOut {
            let msg = zh ? "终端命令执行超过 15 秒已中止（可能已有部分结果，未自动重试）。" : "Shell command timed out after 15s and was not retried."
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(status: .timedOut, command: planned.command, message: msg)
        }

        if result.exitCode != 0 {
            let errDetail = result.stderr.isEmpty ? "exit \(result.exitCode)" : String(result.stderr.prefix(180))
            let msg = zh ? "终端命令执行失败（\(errDetail)），未自动重试。" : "Shell command failed (\(errDetail)) and was not retried."
            await overlay.showAnswer(msg, isComplete: true)
            return Outcome(status: .failed, command: planned.command, message: msg)
        }

        if !preExistingTrashTargets.isEmpty {
            let stillPresent = preExistingTrashTargets.filter { FileManager.default.fileExists(atPath: $0.path) }
            if !stillPresent.isEmpty {
                let names = stillPresent.map(\.lastPathComponent).joined(separator: "、")
                let msg = zh
                    ? "未能将「\(names)」移入废纸篓（文件仍在原位置），未报完成。"
                    : "Failed to move \(names) to Trash (still present at original path)."
                ShortcutTrace.log("shell-pipeline post-check failed: trash target still exists count=\(stillPresent.count)", level: .warning)
                await overlay.showAnswer(msg, isComplete: true)
                return Outcome(status: .failed, command: planned.command, message: msg)
            }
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
        return Outcome(status: .succeeded, command: planned.command, message: finalMessage)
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
        - Moving files or folders to Trash / 回收站 / 废纸篓 (deleting files safely):
          * ALWAYS use `/usr/bin/trash -s -v "<exact_path>"` (pass ALL target paths from LOCAL_DIRECTORY_LISTING in ONE command).
          * NEVER use `mv -n ... ~/.Trash/` (macOS TCC blocks `~/.Trash` or silently skips duplicate filenames with exit 0) and NEVER use `rm`.
        - Moving / dragging / renaming files or folders (in ANY direction: Desktop -> folder, folder -> Desktop, Downloads -> Desktop, etc.):
          * ALWAYS use `mv -n` (never overwrite existing files; NEVER use `mv -f`).
          * Move ALL matching files in ONE single command using exact paths from LOCAL_DIRECTORY_LISTING (create target folder with `mkdir -p` first if needed).
          * Never rely on fragile unquoted globs when exact file names are listed in LOCAL_DIRECTORY_LISTING; quote every path containing spaces or non-ASCII characters.
          * If the user asked to open a folder (or to see the result in Finder), also append `open "<folder_path>"` (and echo moved file names cleanly).
        - Copying files safely: ALWAYS use `cp -Rn` (never overwrite).
        - Archiving / extracting: use `zip -r` or `unzip -n` (never overwrite).
        - Creating an Excel/spreadsheet file without opening slow login dialogs: use python3 to write a clean .xlsx on $HOME/Desktop and run `open "<filepath>"`.
        - Keep commands concise, deterministic, and single-shot.
        Output STRICT JSON only (no markdown fences):
        {"summary":"10字以内中文简述","command":"exact zsh command"}
        """
        let listing = localDirectoryListingContext(for: request)
        let userContent = listing.isEmpty ? request : "\(listing)\n\nUSER_REQUEST:\n\(request)"
        let isDeepSeek = generator.id.rawValue.lowercased().contains("deepseek")
        let req = GenerationRequest(
            messages: [
                ChatMessage(role: .system, content: [.text(system)]),
                ChatMessage(role: .user, content: [.text(userContent)]),
            ],
            maxOutputTokens: 600,
            temperature: 0.1,
            reasoningEffort: isDeepSeek ? "none" : "low"
        )
        var raw = ""
        for try await event in generator.generate(req) {
            if case let .textDelta(delta) = event { raw += delta }
        }
        return parsePlannedCommand(raw)
    }

    /// 提取废纸篓/删除命令中在执行前真实存在的本地源文件路径，用于执行后核实文件确实离开原位置。
    static func existingTrashTargets(in command: String) -> [URL] {
        let lower = command.lowercased()
        guard lower.contains("trash") || lower.contains(".trash") else { return [] }
        let home = URL.homeDirectory.path
        let pattern = #""((?:\$HOME|~|/Users/[^"]+)/(?:Desktop|Downloads|Documents)/[^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = command as NSString
        var urls: [URL] = []
        var seen: Set<String> = []
        for match in regex.matches(in: command, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges > 1 {
            var path = ns.substring(with: match.range(at: 1))
            if path.hasPrefix("$HOME/") {
                path = home + String(path.dropFirst("$HOME".count))
            } else if path.hasPrefix("~/") {
                path = home + String(path.dropFirst(1))
            }
            guard !path.lowercased().contains("/.trash"), seen.insert(path).inserted else { continue }
            if FileManager.default.fileExists(atPath: path) {
                urls.append(URL(fileURLWithPath: path))
            }
        }
        return urls
    }

    /// 采集桌面/下载/文稿目录的 2 层真实文件与子文件夹清单（不读文件内容、跳过隐藏文件），
    /// 优先展开名称出现在用户请求中的子文件夹，供命令生成精准处理跨文件夹移动、拖出、重命名与压缩等通用文件操作。
    private static func localDirectoryListingContext(for request: String) -> String {
        let lower = request.lowercased()
        var targets: [(label: String, url: URL)] = []
        let home = URL.homeDirectory
        let mentionsDesktop = lower.contains("桌面") || lower.contains("desktop")
        let mentionsDownloads = lower.contains("下载") || lower.contains("downloads")
        let mentionsDocuments = lower.contains("文稿") || lower.contains("documents")
        let mentionsGenericFolderOrFile = lower.contains("文件夹") || lower.contains("目录") || lower.contains("folder") || lower.contains("文件")
        if mentionsDesktop || (!mentionsDownloads && !mentionsDocuments && mentionsGenericFolderOrFile) {
            targets.append(("$HOME/Desktop", home.appendingPathComponent("Desktop", isDirectory: true)))
        }
        if mentionsDownloads {
            targets.append(("$HOME/Downloads", home.appendingPathComponent("Downloads", isDirectory: true)))
        }
        if mentionsDocuments {
            targets.append(("$HOME/Documents", home.appendingPathComponent("Documents", isDirectory: true)))
        }
        guard !targets.isEmpty else { return "" }
        let fm = FileManager.default
        var lines: [String] = ["LOCAL_DIRECTORY_LISTING (exact names on disk, 2 levels):"]
        for (label, dir) in targets {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let sorted = items.sorted { lhs, rhs in
                let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d1 > d2
            }
            lines.append("\(label):")
            var expandedDirs = 0
            // 名称被用户请求点名的子文件夹优先展开，其余按最近修改时间展开（最多 12 个子目录，每目录最多 25 项）。
            let orderedForListing = sorted.sorted { lhs, rhs in
                let m1 = lower.contains(lhs.lastPathComponent.lowercased())
                let m2 = lower.contains(rhs.lastPathComponent.lowercased())
                if m1 != m2 { return m1 }
                return false
            }
            for item in orderedForListing.prefix(60) {
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let name = item.lastPathComponent
                if isDir {
                    lines.append("  [DIR] \(name)/")
                    if expandedDirs < 12,
                       let subItems = try? fm.contentsOfDirectory(
                           at: item,
                           includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                           options: [.skipsHiddenFiles]
                       ) {
                        expandedDirs += 1
                        let sortedSub = subItems.sorted { lhs, rhs in
                            let d1 = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                            let d2 = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                            return d1 > d2
                        }
                        if sortedSub.isEmpty {
                            lines.append("    (empty)")
                        } else {
                            for sub in sortedSub.prefix(25) {
                                let subIsDir = (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                                lines.append("    - \(subIsDir ? "[DIR]" : "[FILE]") \(sub.lastPathComponent)")
                            }
                            if sortedSub.count > 25 {
                                lines.append("    - ... (+\(sortedSub.count - 25) more)")
                            }
                        }
                    }
                } else {
                    lines.append("  [FILE] \(name)")
                }
            }
        }
        return lines.count > 1 ? lines.joined(separator: "\n") : ""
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
