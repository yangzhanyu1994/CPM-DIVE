import Foundation
import Testing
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

        #expect(!ShellTaskPipeline.matches("去Aqara官网产品里看下都有什么产品整理到备忘录"))
        #expect(!ShellTaskPipeline.matches("关闭浏览器"))
        #expect(!ShellTaskPipeline.matches("别新建文件夹"))
        #expect(!ShellTaskPipeline.matches("帮我一直玩2048"))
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
                command: "python3 -c 'import time, sys\nfor i in range(100):\n print(i, flush=True)\n time.sleep(0.1)'",
                timeoutSeconds: 15
            )
        }
        try? await Task.sleep(for: .milliseconds(250))
        task.cancel()
        let result = await task.value
        let elapsed = ContinuousClock.now - started
        #expect(result.cancelled)
        #expect(!result.timedOut)
        #expect(elapsed < .seconds(4))
    }
}
