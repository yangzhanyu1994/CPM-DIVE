# CPM DIVE internals

[English home](../README.md) · [中文首页](../README.zh-CN.md) · [中文架构与工程说明](#中文架构与工程说明) · [Build and test](#build-and-test)

## From a spoken request to a circle

Try asking “Where's the download link? Just circle it.” The distinction between pointing and acting runs through the code.

1. [MiniCPMRealtimeSession](../Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift) keeps the voice and screen session open. [RealtimeToolDispatcher](../Sources/CPMDiveRuntime/Voice/RealtimeToolDispatcher.swift) routes a request to `annotate_screen`.
2. [ScreenAnnotation](../Sources/CPMDiveRuntime/Voice/ScreenAnnotation.swift) describes the target. The Mac can locate a control using Accessibility data, on-device OCR or a visual bounding box.
3. [ScreenAnnotationOverlay](../Sources/CPMDiveMac/Overlay/ScreenAnnotationOverlay.swift) draws the mark in a non-activating overlay. The overlay lets clicks through. The user can dismiss marks with Esc, the [co-pilot bar](../Sources/CPMDiveMac/Overlay/RealtimeCoPilotBar.swift) or a voice command.

Read the [annotation tests](../Tests/CPMDiveRuntimeTests/Voice/ScreenAnnotationTests.swift) and [overlay tests](../Tests/CPMDiveMacTests/Overlay/ScreenAnnotationOverlayTests.swift) alongside the implementation.

## System Architecture

```mermaid
flowchart TB
    subgraph Input["Live Sensory Stream (Decoupled)"]
        MIC["16kHz PCM Mic Stream"]
        SCR["Single-Slot Async Screen Capture (JPEG + Seq + FrontApp)"]
    end

    subgraph Duplex["MiniCPM-o 5.5 Full-Duplex Core"]
        WS["MiniCPMRealtimeClient (WebSocket)"]
        SES["MiniCPMRealtimeSession (Noise Gate / Barge-in / 60s Idle Watchdog)"]
    end

    subgraph Exec["Non-Blocking Execution & Verification"]
        DISP["RealtimeToolDispatcher (Concurrent Tool Runtime)"]
        PRO["ProactiveFeedbackCoordinator (input.standalone_event + Ack)"]
        SAFE["Safety gate and target checks"]
        VER["GoalCompletionVerifier + LocalFileTaskVerifier"]
    end

    subgraph OS["Native macOS Surface"]
        AUD["EngineAudioOutput (Single-Track Anti-Overlap)"]
        COMET["Session Comet (120Hz CADisplayLink Trajectory Cursor)"]
        AX["Accessibility and input events"]
        TAKE["Input Monitoring (Instant Run-Generation Takeover)"]
    end

    MIC --> SES
    SCR -->|"Fail-closed freshness & app identity"| SES
    SES <-->|"input.append / tool_call / audio delta"| WS
    SES -->|"Hard-stop on barge-in"| AUD
    SES -->|"Non-blocking dispatch"| DISP
    DISP --> SAFE --> AX
    AX --> COMET
    AX --> VER --> PRO -->|"input.standalone_event"| WS
    TAKE -->|"Increment runGeneration & pause across reconnect"| SES
    TAKE -->|"Atomic cancel in-flight/queued actions"| DISP
```

## Engineering deep dive

### Voice and screen timing

[MiniCPMRealtimeClient](../Sources/CPMDiveProviders/Speech/MiniCPMRealtimeClient.swift) speaks the [WebSocket protocol](../Sources/CPMDiveProviders/Speech/MiniCPMRealtimeProtocol.swift). It handles session setup, audio and image input, tool results, capability checks and event acknowledgements.

The session sends 16 kHz PCM audio on a one-second cadence. A single-slot background task refreshes the JPEG independently. Frames carry a sequence number, capture time and foreground identity. The session checks the age and identity of a cached frame before reusing it. A slow capture therefore need not delay the next audio chunk.

### Interruptions and background work

- [EngineAudioOutput](../Sources/CPMDiveMac/Audio/EngineAudioOutput.swift) drains the previous playback queue before starting a new turn. Voice detection tracks ambient noise. When speech interrupts a reply, the session cuts playback and drops stale audio by generation.
- The session defers writes during `suspectedBargeIn` and guards against repeating a completed tool call in the same turn.
- The dispatcher runs desktop work off the WebSocket receive loop. [ProactiveFeedbackCoordinator](../Sources/CPMDiveRuntime/Voice/ProactiveFeedbackCoordinator.swift) combines progress, conflicts and verification results into `input.standalone_event` messages and tracks `consumed` acknowledgements.
- During a live call, ⌘D opens the typed prompt field. Sending a prompt or pressing Esc returns focus to the previous app.

### Taking over and checking results

The input monitor advances `runGeneration` when the user takes over. Queued actions from the old generation are cancelled. A reconnect preserves the pause until an explicit resume.

- [SafetyStepGate](../Sources/CPMDiveRuntime/Safety/SafetyStepGate.swift) applies [local safety rules](../Sources/CPMDiveCore/Safety) for sensitive fields, destructive actions and untrusted instructions in page content.
- [ElementIdentity](../Sources/CPMDivePlatform/ElementIdentity.swift) and [AXTextInserter](../Sources/CPMDiveMac/Input/AXTextInserter.swift) check the process, window, focused element and selection before insertion. Clipboard handling uses change counts to guard snapshot and restore.
- [GoalCompletionVerifier](../Sources/CPMDiveRuntime/Loop/GoalCompletionVerifier.swift) and [FileTaskVerification](../Sources/CPMDiveRuntime/Loop/FileTaskVerification.swift) check observable UI or filesystem results. The [web-to-Notes pipeline](../Sources/CPMDiveMac/AppShell/WebResearchToNotesPipeline.swift) includes a read-back check.

### Cursor and display

[Session Comet](../Sources/CPMDiveMac/Overlay/SessionComet.swift) draws the action path, click ripples and caret indicator in a click-through window. It follows actual action coordinates with a 320 ms trail. `CADisplayLink` synchronizes drawing to the display, including up to 120 Hz on ProMotion. The overlay accounts for multiple screens and Reduce Motion, and stops animating when idle.

### Modules

[Package.swift](../Package.swift) defines the Swift 6 targets. The [portable checks](../scripts/check-portable.sh) enforce the import boundaries and guard against unapproved traps. Linux CI exercises portable targets. The menu app and desktop integration need macOS.

| Module | Responsibility | macOS CI | Linux (`swift:6.4`) CI |
| :--- | :--- | :---: | :---: |
| `Sources/CPMDiveCore` | Domain models, `FastPath` local grammar, safety rules, event bus | ✅ | ✅ |
| `Sources/CPMDivePlatform` | Screen, input, app, audio, overlay, `ElementIdentity` & secret store protocols | ✅ | ✅ |
| `Sources/CPMDiveProviders` | MiniCPM-o 5.5 realtime client, planners (Gemini/DeepSeek/OpenAI/Anthropic/Ollama), ASR | ✅ | ✅ |
| `Sources/CPMDiveRuntime` | Agent loop, multi-step planner, completion/file verifiers, duplex session & settings | ✅ | ✅ |
| `Sources/cpmdive-mcp` | MCP executable entry point | ✅ | ✅ |
| `Sources/CPMDiveMac` | macOS Accessibility reader/inserter, single-track audio, `Session Comet`, pipelines | ✅ | macOS only |
| `Sources/CPMDiveApp` | Menu bar shell, global hotkeys, composition root | ✅ | macOS only |

## Build and test

Use macOS 14 or newer and a full Xcode installation with Swift 6.4 or newer. Run the packaged app so macOS attributes permissions to the app bundle.

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE

# 1. Verify portable module boundaries
scripts/check-portable.sh

# 2. Build, sign, and install to ~/Applications/CPM DIVE.app
scripts/package-app.sh --install
open "$HOME/Applications/CPM DIVE.app"

# 3. Strict zero-warning build & non-privileged tests
swift build --build-tests -Xswiftc -warnings-as-errors
scripts/test.sh
```

> Build artifacts and caches live outside the repo (`~/.cpmdive-build/`) with a stable local signing identity so reinstalls preserve Keychain secrets and macOS permissions.

The CI test wrapper excludes tests requiring a graphical desktop or special permissions. See [CONTRIBUTING.md](../CONTRIBUTING.md) for the contribution workflow.

## Permissions and data

Grant permissions in **System Settings → Privacy & Security**. Accessibility lets the app inspect controls and perform actions. Input Monitoring detects manual takeover. Omni sessions need microphone and screen access. Audio-only mode sends voice without the live screen stream.

The configured realtime endpoint receives session input. API keys are stored in macOS Keychain. Optional planning providers have their own settings. Before sharing a diagnostic report from **Report Issue…**, review it for personal data.

## 中文架构与工程说明

[返回中文首页](../README.zh-CN.md) · [架构图](#system-architecture) · [源码构建与测试](#源码构建与测试)

### 一句话怎样变成屏幕上的圈

说“帮我圈出下载链接，别点”，[实时会话](../Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift)接收请求，[工具调度器](../Sources/CPMDiveRuntime/Voice/RealtimeToolDispatcher.swift)处理 `annotate_screen` 调用。系统可以结合辅助功能控件树、设备上的文字识别和视觉坐标来定位目标。

[标注浮层](../Sources/CPMDiveMac/Overlay/ScreenAnnotationOverlay.swift)只负责画出标记，不抢焦点，鼠标点击可以穿透。按 Esc、切换应用或使用[实时对话浮条](../Sources/CPMDiveMac/Overlay/RealtimeCoPilotBar.swift)都能清除标记。通话中按 ⌘D 还可以直接输入指令。实现细节见[标注数据结构](../Sources/CPMDiveRuntime/Voice/ScreenAnnotation.swift)和[浮层测试](../Tests/CPMDiveMacTests/Overlay/ScreenAnnotationOverlayTests.swift)。

### 实时对话和任务执行

1. **语音与画面分开处理**。[实时客户端](../Sources/CPMDiveProviders/Speech/MiniCPMRealtimeClient.swift)通过 WebSocket 每秒发送一段 16 kHz PCM 音频。后台独立刷新屏幕 JPEG，缓存只保留一帧。复用前检查帧序号、采集时间和前台窗口，避免把上一页当作当前界面。
2. **随时打断**。[单轨播放](../Sources/CPMDiveMac/Audio/EngineAudioOutput.swift)在新一轮播报前清空旧队列。会话根据环境底噪判断用户是否开口，丢弃旧回合音频，在疑似打断期间暂缓写入，并避免在同一轮对话里重复执行已经完成的工具调用。
3. **执行过程可以继续说话**。桌面任务独立于 WebSocket 接收循环运行。[反馈协调器](../Sources/CPMDiveRuntime/Voice/ProactiveFeedbackCoordinator.swift)合并进度、冲突和验收结果，用 `input.standalone_event` 送回会话，跟踪服务端的 `consumed` 回执。
4. **人工接管**。捕获到手动接管时，系统更新 `runGeneration`，取消旧任务的排队操作。断线重连后保持暂停，直到用户明确要求继续。
5. **写入前后都要检查**。[本地安全规则](../Sources/CPMDiveCore/Safety)约束敏感输入和高风险操作。[写入模块](../Sources/CPMDiveMac/Input/AXTextInserter.swift)复核进程、窗口、焦点控件和选区，使用剪贴板版本号保护原始内容。执行后通过[任务验收](../Sources/CPMDiveRuntime/Loop/GoalCompletionVerifier.swift)和[文件验收](../Sources/CPMDiveRuntime/Loop/FileTaskVerification.swift)检查界面或文件的实际结果。
6. **光标跟随真实操作**。[Session Comet](../Sources/CPMDiveMac/Overlay/SessionComet.swift)使用 `CADisplayLink` 同步绘制轨迹、点击波纹和插入位置，拖尾时长为 320 毫秒。在 ProMotion 屏幕上最高支持 120 Hz，支持多屏和“减少动态效果”，空闲时停止动画。

实时语音和视觉使用 MiniCPM-o 5.5。规划与整理可以另行配置 Gemini、DeepSeek、OpenAI、Anthropic、OpenRouter、Ollama 或 LM Studio 等服务。跨应用示例见[网页写入备忘录及回读核验](../Sources/CPMDiveMac/AppShell/WebResearchToNotesPipeline.swift)。

### 源码构建与测试

需要 macOS 14 或更高版本，安装包含 Swift 6.4 或更新版本的完整 Xcode。请运行打包后的应用，让 macOS 把授权记录关联到正确的应用。

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE
scripts/check-portable.sh
scripts/package-app.sh --install
open "$HOME/Applications/CPM DIVE.app"
```

### 常用定向测试命令

```sh
# 完整严格编译（零警告）
swift build --build-tests -Xswiftc -warnings-as-errors

# 运行不依赖特殊权限的测试
scripts/test.sh

# 运行全双工会话 / 轨迹光标 / 网页写备忘录 / 完成验收定向测试
scripts/test.sh --filter "MiniCPMRealtimeSessionTests|CometPathTests|WebResearchToNotesPipelineTests|GoalCompletionVerifierTests"

# 在 macOS 图形桌面（Aqua 会话）单独验证真实浮层与动态光标窗口
swift test -Xswiftc -warnings-as-errors --filter DobraPanelTests
```

### 系统权限与隐私原则

可在“系统设置 → 隐私与安全性”中管理每项权限。

| 权限 | 用途 | 必需 |
| :--- | :--- | :--- |
| 辅助功能（Accessibility） | 读取控件树、定位真实光标位置与执行桌面操作 | 是 |
| 输入监控（Input Monitoring） | 感知用户手动接管，停止自动操作 | 是 |
| 屏幕与系统音频录制 | 实时屏幕视觉理解与消除扬声器回声 | 需要实时画面时 |
| 麦克风 / 语音识别 | 语音唤醒与全双工实时对话 | 使用语音时 |

- 默认不上传统计或日志。本地日志位于 `~/Library/Logs/CPM DIVE`，默认关闭。
- 密钥保存在 macOS 钥匙串中。日志和诊断报告会对敏感字段做脱敏处理。

全模态实时会话会向配置的模型服务发送语音和屏幕画面。仅语音模式不发送实时画面。可在菜单栏选择“报告问题”生成脱敏诊断报告，分享前请自行检查其中是否有个人信息。
