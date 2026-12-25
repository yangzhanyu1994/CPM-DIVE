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
}
