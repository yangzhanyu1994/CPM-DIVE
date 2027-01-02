import Foundation
import os
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
@testable import CPMDiveMac

struct ShellTaskPipelineTests {
    @Test func matchesShellAndLocalUtilityRequestsWithoutShadowingWebResearch() {
        #expect(ShellTaskPipeline.matches("帮我新建一个Excel表格放桌面"))
        #expect(ShellTaskPipeline.matches("桌面上有什么文件"))
        #expect(ShellTaskPipeline.matches("查一下电量"))
        #expect(ShellTaskPipeline.matches("看下电脑内存占用情况"))
        #expect(ShellTaskPipeline.matches("查看后台进程和CPU占用"))
        #expect(ShellTaskPipeline.matches("硬盘还剩多少空间"))
        #expect(ShellTaskPipeline.matches("用终端帮我建个文件夹"))
        #expect(ShellTaskPipeline.matches("运行快捷指令早安模式"))
        #expect(ShellTaskPipeline.matches("把桌面上两份文件移动到文件夹"))
        #expect(ShellTaskPipeline.matches("把桌面的两个表格放进归档文件夹"))
        #expect(ShellTaskPipeline.matches("打开桌面上名为智能的文件夹，把里面的文件拖到桌面"))
        #expect(ShellTaskPipeline.matches("把智能文件夹里的文件全部移出来放到桌面"))
        #expect(ShellTaskPipeline.matches("打开下载文件夹"))
        #expect(ShellTaskPipeline.matches("把桌面上的旧报告重命名为2026年报"))
        #expect(ShellTaskPipeline.matches("把桌面上的智能文件夹打包压缩"))
        #expect(ShellTaskPipeline.matches("把桌面上的文件复制到备份文件夹"))

        #expect(!ShellTaskPipeline.matches("去Aqara官网产品里看下都有什么产品整理到备忘录"))
        #expect(!ShellTaskPipeline.matches("关闭浏览器"))
        #expect(!ShellTaskPipeline.matches("别新建文件夹"))
        #expect(!ShellTaskPipeline.matches("帮我一直玩2048"))
        #expect(!ShellTaskPipeline.matches("打开WPS做一个表格"))
        #expect(!ShellTaskPipeline.matches("在WPS里新建表格并加上框线"))
        #expect(!ShellTaskPipeline.matches("打开访达把资料夹里X7说明书复制到桌面"))
        #expect(!ShellTaskPipeline.matches("把GPT返回的结果整理成表格"))

        // 安全策略验证：mv -n / cp -Rn / zip / unzip -n 放行；不带 -n、带 -f 或移入废纸篓必须确认。
        #expect(ShellCommandPolicy.evaluate(#"mkdir -p "$HOME/Desktop/归档" && mv -n "$HOME/Desktop/a.xlsx" "$HOME/Desktop/b.xlsx" "$HOME/Desktop/归档/""#) == .allow)
        #expect(ShellCommandPolicy.evaluate(#"mv -n "$HOME/Desktop/智能/a.xlsx" "$HOME/Desktop/" && open "$HOME/Desktop/智能""#) == .allow)
        #expect(ShellCommandPolicy.evaluate(#"cp -Rn "$HOME/Desktop/智能" "$HOME/Desktop/智能_备份""#) == .allow)
        #expect(ShellCommandPolicy.evaluate(#"zip -r "$HOME/Desktop/智能.zip" "$HOME/Desktop/智能""#) == .allow)
        #expect(ShellCommandPolicy.evaluate(#"unzip -n "$HOME/Desktop/智能.zip" -d "$HOME/Desktop/解压""#) == .allow)
        if case .confirm = ShellCommandPolicy.evaluate(#"mv "$HOME/Desktop/a.xlsx" "$HOME/Desktop/归档/""#) {
            // expected
        } else {
            Issue.record("mv without -n must require confirmation")
        }
        if case .confirm = ShellCommandPolicy.evaluate(#"cp "$HOME/Desktop/a.xlsx" "$HOME/Desktop/归档/""#) {
            // expected
        } else {
            Issue.record("cp without -n must require confirmation")
        }
        if case .confirm = ShellCommandPolicy.evaluate(#"unzip "$HOME/Desktop/智能.zip" -d "$HOME/Desktop/解压""#) {
            // expected
        } else {
            Issue.record("unzip without -n must require confirmation")
        }
        if case .confirm = ShellCommandPolicy.evaluate(#"mv -nf "$HOME/Desktop/a.xlsx" "$HOME/Desktop/归档/""#) {
            // expected
        } else {
            Issue.record("mv -f must require confirmation")
        }
        if case .confirm = ShellCommandPolicy.evaluate(#"mv -n "$HOME/Desktop/a.xlsx" "$HOME/.Trash/""#) {
            // expected
        } else {
            Issue.record("mv to .Trash must require confirmation")
        }
    }

    @Test func parsesPlannedCommandWithOrWithoutCodeFence() {
        let raw = """
        ```json
        {"summary":"查看桌面文件","command":"ls -la ~/Desktop"}
        ```
        """
        let parsed = ShellTaskPipeline.parsePlannedCommand(raw)
        #expect(parsed?.summary == "查看桌面文件")
        #expect(parsed?.command == "ls -la ~/Desktop")
    }

    @Test func localShellExecutorRunsSafeCommandWithStrippedSecrets() async {
        let result = await LocalShellExecutor.run(command: "echo 'CPM_DIVE_SHELL_OK' && echo \"ENV=${OPENAI_API_KEY:-empty}\" && echo 'token=sk-test1234567890123456789012345'")
        #expect(result.exitCode == 0)
        #expect(!result.timedOut)
        #expect(result.stdout.contains("CPM_DIVE_SHELL_OK"))
        #expect(result.stdout.contains("ENV=empty"))
        #expect(!result.stdout.contains("sk-test1234567890123456789012345"))
    }

    @Test func localShellExecutorDrainsHeavyDualStreamsWithoutDeadlockAndStopsOnCancel() async {
        // 回归 04a：同时向 stdout 与 stderr 各输出 >128KB 数据，不得触发 64KB 管道死锁。
        let heavy = await LocalShellExecutor.run(
            command: "python3 -c 'import sys; sys.stderr.write(\"E\"*140000); sys.stderr.flush(); sys.stdout.write(\"O\"*140000); sys.stdout.flush()'",
            timeoutSeconds: 8
        )
        #expect(!heavy.timedOut)
        #expect(!heavy.cancelled)
        #expect(heavy.exitCode == 0)
        #expect(heavy.stdout.contains("OOOO"))
        #expect(heavy.stderr.contains("EEEE"))

        // 回归 04b：持续输出的测试进程在任务取消后立即终止并返回 cancelled，无阻塞等待超时。
        let started = ContinuousClock.now
        let task = Task {
            await LocalShellExecutor.run(
                command: "python3 -c 'import time, sys\nfor i in range(250):\n print(i, flush=True)\n time.sleep(0.1)'",
                timeoutSeconds: 25
            )
        }
        try? await Task.sleep(for: .milliseconds(250))
        task.cancel()
        let result = await task.value
        let elapsed = ContinuousClock.now - started
        #expect(result.cancelled)
        #expect(!result.timedOut)
        // 远小于 25s 脚本与超时上限，同时允许 CI 高并发 VM 下的 python3 冷启动调度余量。
        #expect(elapsed < .seconds(12))
    }

    @Test func timedOutShellCommandRunsOnceAndShowsFullConfirmationWithoutTruncation() async {
        // 第二轮回归 04：模拟首次执行产生部分结果后超时，底层执行器仅被调用 1 次且返回 .timedOut（不穿透重跑）；
        // 且超过 1,200 字的确认命令完整呈现尾部内容。
        struct StaticCommandGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "test-shell-gen")
            let kind = ProviderKind.generator
            let displayName = "Static"
            let capabilities: Set<Capability> = []
            let jsonReply: String
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let reply = jsonReply
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(reply))
                    continuation.finish()
                }
            }
        }
        actor CapturingOverlay: Overlay {
            private(set) var lastConfirmationSummary: String?
            var approveConfirmation = true
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool {
                lastConfirmationSummary = request.summary
                return approveConfirmation
            }
            func hide() async {}
        }

        let execCount = OSAllocatedUnfairLock(initialState: 0)
        let overlay = CapturingOverlay()
        let timeoutGen = StaticCommandGenerator(jsonReply: #"{"summary":"查桌面","command":"ls -la ~/Desktop"}"#)
        let timeoutOutcome = await ShellTaskPipeline.run(
            request: "桌面上有什么文件",
            generator: timeoutGen,
            overlay: overlay,
            locale: "zh-CN",
            executeCommand: { _, _ in
                execCount.withLock { $0 += 1 }
                return ShellExecutionResult(exitCode: -1, stdout: "partial", stderr: "", timedOut: true, cancelled: false)
            }
        )
        #expect(timeoutOutcome.status == .timedOut)
        #expect(execCount.withLock { $0 } == 1)

        // 超过 1,200 字的需确认命令必须完整展示尾部标记，绝不截断。
        let tailMarker = "TAIL_VERIFICATION_MARKER_2026"
        let longCmd = "echo '" + String(repeating: "a", count: 1_400) + "' > ~/Desktop/\(tailMarker).txt"
        let longGen = StaticCommandGenerator(jsonReply: #"{"summary":"写入长命令","command":"\#(longCmd)"}"#)
        let confirmOverlay = CapturingOverlay()
        let confirmOutcome = await ShellTaskPipeline.run(
            request: "用终端执行这条长命令",
            generator: longGen,
            overlay: confirmOverlay,
            locale: "zh-CN",
            executeCommand: { _, _ in
                ShellExecutionResult(exitCode: 0, stdout: "ok", stderr: "", timedOut: false, cancelled: false)
            }
        )
        #expect(confirmOutcome.status == .succeeded)
        let shown = await confirmOverlay.lastConfirmationSummary
        #expect(shown?.contains(tailMarker) == true)
    }

    @Test func matchesDesktopExcelTrashRequestsRequiresConfirmAndFailsIfFileStaysInPlace() async throws {
        // 1. 提到 Excel/WPS 文件名时，删除或移到回收站仍命中本地文件通道，且 `/usr/bin/trash` 强制走确认框。
        #expect(ShellTaskPipeline.matches("把桌面上那个Excel文件移动到回收站"))
        #expect(ShellTaskPipeline.matches("删除桌面上的Aqara智能家居配件选型表.xlsx"))
        if case .confirm = ShellCommandPolicy.evaluate(#"/usr/bin/trash -s -v "$HOME/Desktop/Aqara.xlsx""#) {
            // expected
        } else {
            Issue.record("Expected /usr/bin/trash to require confirmation")
        }

        // 2. 模拟 `mv -n ~/.Trash` 同名静默跳过返回 exit=0 但源文件仍在原位：后置核验必须拒报成功。
        let tempFile = URL.homeDirectory
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent(".cpmdive-trash-verify-\(UUID().uuidString).tmp")
        try Data("x".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        struct TrashCmdGenerator: GeneratorProvider {
            let id = ProviderID(rawValue: "test-trash-gen")
            let kind = ProviderKind.generator
            let displayName = "Static"
            let capabilities: Set<Capability> = []
            let cmd: String
            func generate(_ request: GenerationRequest) -> AsyncThrowingStream<GenerationEvent, Error> {
                let c = cmd
                return AsyncThrowingStream { continuation in
                    continuation.yield(.textDelta(#"{"summary":"移入废纸篓","command":"\#(c)"}"#))
                    continuation.finish()
                }
            }
        }
        actor ApproveOverlay: Overlay {
            func show(state: AgentState, detail: String?) async {}
            func highlight(_ rect: Rect, style: HighlightStyle) async {}
            func showPointerIntent(at point: Point) async {}
            func requestConfirmation(_ request: ConfirmationRequest) async -> Bool { true }
            func hide() async {}
        }

        let cmd = #"/usr/bin/trash -s -v "$HOME/Desktop/\#(tempFile.lastPathComponent)""#
        let escapedCmd = cmd.replacingOccurrences(of: "\"", with: "\\\"")
        let outcome = await ShellTaskPipeline.run(
            request: "把桌面上的这个文件移到回收站",
            generator: TrashCmdGenerator(cmd: escapedCmd),
            overlay: ApproveOverlay(),
            locale: "zh-CN",
            executeCommand: { _, _ in
                // 故意不删除文件，模拟静默跳过却返回 exit=0。
                ShellExecutionResult(exitCode: 0, stdout: "", stderr: "", timedOut: false, cancelled: false)
            }
        )
        #expect(outcome.status == .failed)
        #expect(outcome.message.contains("仍在原位置"))
    }
}
