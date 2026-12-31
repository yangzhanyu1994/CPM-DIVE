# CPM DIVE

[![CI](https://github.com/yangzhanyu1994/CPM-DIVE/actions/workflows/ci.yml/badge.svg)](https://github.com/yangzhanyu1994/CPM-DIVE/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/yangzhanyu1994/CPM-DIVE?label=macOS%20DMG)](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple)](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)
[![Swift](https://img.shields.io/badge/Swift-6%20Strict%20Concurrency-F05138?logo=swift&logoColor=white)](Package.swift)
[![Dependencies](https://img.shields.io/badge/External%20Dependencies-0-2ea44f)](Package.swift)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

> **English** | [中文架构与工程说明](#中文架构与工程说明)

**CPM DIVE** is a native **Swift 6** macOS computer-use runtime (**zero third-party dependencies**, **BYOK**) engineered to unlock **MiniCPM-o 5.5**'s native full-duplex vision + voice capabilities at the OS level.

Most voice/vision desktop agents still wrap turn-based `ASR → LLM → TTS` pipelines around periodic screenshots. **CPM DIVE** treats **MiniCPM-o 5.5** as a **real-time sensory & scheduling cortex** wired directly into macOS Accessibility, backed by non-blocking background tool execution, proactive event injection (`input.standalone_event`), hardware-level human takeover, and deterministic post-action verification.

## Try It in 30 Seconds

**[⬇ Download CPM-DIVE v0.2.2 (.dmg)](https://github.com/yangzhanyu1994/CPM-DIVE/releases/tag/v0.2.2)** — macOS 14+, signed, zero third-party dependencies, BYOK.

1. Drag `CPM DIVE.app` to `/Applications` and open it.
2. In **Settings**, add your **MiniCPM-o 5.5** API key (stored only in local macOS Keychain).
3. Grant Accessibility & Input Monitoring (plus Screen Recording & Microphone for live vision/voice), then press **`Option + Shift + Space`** and just talk — you can interrupt it mid-sentence, and touching your mouse instantly takes control back.

Prefer building from source? See [Quick Start](#quick-start-macos-14) below.

---

## Demo

Two voice commands open Calculator on macOS and compute **1,550 × 300 = 465,000**.

“帮我打开计算器。” “帮我算一下，1,550 乘以 300。”

https://github.com/user-attachments/assets/359900c3-9c1f-45ce-8e78-45a2910bd5c3

[Open MP4 · 打开原声视频](https://github.com/user-attachments/assets/359900c3-9c1f-45ce-8e78-45a2910bd5c3) · 18 s · Mandarin audio · 中英双语字幕

## System Architecture

```mermaid
flowchart LR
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
        SAFE["SafetyStepGate + Dual-AX Identity + Clipboard Snapshot"]
        VER["GoalCompletionVerifier + LocalFileTaskVerifier"]
    end

    subgraph OS["Native macOS Surface"]
        AUD["EngineAudioOutput (Single-Track Anti-Overlap)"]
        COMET["Session Comet (120Hz CADisplayLink Trajectory Cursor)"]
        AX["AXUIElement / CGEvent / Sandboxed Pipelines"]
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

---

## Why This Is Not Another Stitched Wrapper

| Dimension | Typical Stitched Voice Agent (`ASR → LLM → TTS`) | CPM DIVE on MiniCPM-o 5.5 |
| :--- | :--- | :--- |
| **Interaction Loop** | Turn-based walkie-talkie: speak → wait → transcribe → think → synthesize | Native **1s full-duplex WebSocket stream** (`16kHz PCM` + screen JPEG in, native voice out) |
| **Audio / Vision Coupling** | Slow screen capture blocks the whole turn | **Single-slot async frame refresh** decoupled from 1s audio cadence, with fail-closed freshness & frontmost-app identity checks |
| **Barge-In Semantics** | Audio overlaps or stale queued actions still fire | Adaptive noise-floor barge-in, **single-track audio hard-stop**, stale chunk drop, and **`suspectedBargeIn` write deferral** |
| **Long-Running Tasks** | Voice session freezes until tool finishes | **Non-blocking `RealtimeToolDispatcher`** runs desktop workflows concurrently while you keep talking; progress/conflicts flow back via **`input.standalone_event`** |
| **Human Takeover** | Fighting the mouse against the agent | Hardware Input Monitoring increments **`runGeneration`**, atomically cancels in-flight/queued steps, and **persists pause across WebSocket reconnects** until explicit `control_task(resume)` |
| **Completion Trust** | Trusts model saying "Done" after opening an app | Independent **`GoalCompletionVerifier`** & **`LocalFileTaskVerifier`** verify real UI/file state before reporting completion |
| **Runtime Footprint** | Electron + Python + heavy SDK dependency trees | **Pure Swift 6**, **0 external dependencies**, `-warnings-as-errors`, portable core tested on **macOS (6,202 tests)** and **Linux (3,280+ tests)** |

---

## Engineering Deep Dive

### 1. Decoupled Full-Duplex Wire & Fail-Closed Frame Freshness
- **Protocol & Transport** ([`MiniCPMRealtimeClient.swift`](Sources/CPMDiveProviders/Speech/MiniCPMRealtimeClient.swift), [`MiniCPMRealtimeProtocol.swift`](Sources/CPMDiveProviders/Speech/MiniCPMRealtimeProtocol.swift)): Direct WebSocket integration for `session.init`, `input.append` (audio + JPEG), `tool_result`, `input.standalone_event`, capability inspection, and consumed-ack tracking.
- **Audio/Vision Decoupling** ([`MiniCPMRealtimeSession.swift`](Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift)): Screen capture runs in a single-slot background refresh task so slow captures never stall the 1-second audio cadence. Every frame is stamped with a monotonic sequence number (`seq`), capture timestamp, and frontmost app/window identity — freshly captured frames pass immediately (including desktop/no-window state), while fallback cache reuse enforces strict TTL and foreground identity checks (fail-closed).

### 2. True Voice Barge-In, Single-Track Audio & Anti-Repeat Guard
- **Single-Track Playback** ([`EngineAudioOutput.swift`](Sources/CPMDiveMac/Audio/EngineAudioOutput.swift)): Every new playback turn hard-stops and drains previous `AVAudioPlayerNode` buffers before scheduling audio, eliminating dual-track voice overlap during rapid turns or interruptions.
- **Adaptive Barge-In & Write Deferral** ([`MiniCPMRealtimeSession.swift`](Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift)): Tracks ambient noise floor dynamically; when user speech crosses the barge-in threshold, playback cuts immediately, stale audio chunks drop by generation, and mutating tool calls enter `suspectedBargeIn` deferral instead of firing blindly.
- **Same-Turn Deduplication**: Completed desktop tool calls within the same spoken turn are guarded against serial duplicate invocation when the model wraps up speech.

### 3. Non-Blocking Execution & Proactive `input.standalone_event`
- **Concurrent Tool Runtime** ([`RealtimeToolDispatcher.swift`](Sources/CPMDiveRuntime/Voice/RealtimeToolDispatcher.swift)): Heavy desktop actions execute off the WebSocket receive loop, so users can ask status questions, amend constraints mid-flight, or interrupt at any time.
- **Proactive Model Injection** ([`ProactiveFeedbackCoordinator.swift`](Sources/CPMDiveRuntime/Voice/ProactiveFeedbackCoordinator.swift)): Stage completions, conflicts, and verification findings are deduplicated/coalesced and pushed back into the live session via `input.standalone_event` with server `consumed` ack tracking — letting o5.5 speak up proactively with grounded facts.

### 4. Deterministic Local Safety Rails & Independent Verification
- **Generation-Stamped Takeover**: Touching the mouse or keyboard increments the task generation immediately, cancelling queued writes, menu actions, scroll chunks, and notes paste operations. Takeover pause survives server disconnect/reconnect and only lifts on explicit `control_task(resume)`.
- **Dual-AX Target Identity & Clipboard Preservation** ([`ElementIdentity.swift`](Sources/CPMDivePlatform/ElementIdentity.swift), [`AXTextInserter.swift`](Sources/CPMDiveMac/Input/AXTextInserter.swift)): Before typing or pasting, CPM DIVE re-verifies foreground PID, window handle, focused AX element, and selection range atomically; if focus drifted inside the same app, writing aborts. Clipboards are snapshotted with change-count validation and restored losslessly (refusing to overwrite unbackupable pasteboard types).
- **Hard Local Blocks** ([`Sources/CPMDiveCore/Safety`](Sources/CPMDiveCore/Safety)): Password fields (`AXSecureTextField`), password managers, payment/identity data, and suspected web prompt injection are blocked locally; destructive actions (`delete`, `clear`, `pay`) require explicit physical confirmation.
- **Independent Completion Verification** ([`GoalCompletionVerifier.swift`](Sources/CPMDiveRuntime/Loop/GoalCompletionVerifier.swift), [`FileTaskVerification.swift`](Sources/CPMDiveRuntime/Loop/FileTaskVerification.swift)): File copies, browser-to-Notes writes, and multi-step goals are checked against actual filesystem/UI state rather than trusting a model's premature `done`.

### 5. 120Hz `CADisplayLink` Real Trajectory Cursor (`Session Comet`)
- Single global click-through overlay cursor synchronized with `CADisplayLink` (60Hz / 120Hz ProMotion + Retina + multi-display negative origin coordinates).
- Traces real Accessibility/screen action coordinates (320ms comet trail, click ripples, caret indicator) with **zero focus stealing** and **zero timers while idle/listening**, respecting macOS Reduce Motion.

### 6. Pure Swift 6 & Cross-Platform Portable Core
The codebase enforces strict platform separation checked in CI by [`scripts/check-portable.sh`](scripts/check-portable.sh) (zero Apple-only imports or unallowlisted traps in portable modules):

| Module | Responsibility | macOS CI | Linux (`swift:6.4`) CI |
| :--- | :--- | :---: | :---: |
| `Sources/CPMDiveCore` | Domain models, `FastPath` local grammar, safety rules, event bus | ✅ | ✅ |
| `Sources/CPMDivePlatform` | Screen, input, app, audio, overlay, `ElementIdentity` & secret store protocols | ✅ | ✅ |
| `Sources/CPMDiveProviders` | MiniCPM-o 5.5 realtime client, planners (Gemini/DeepSeek/OpenAI/Anthropic/Ollama), ASR | ✅ | ✅ |
| `Sources/CPMDiveRuntime` | Agent loop, multi-step planner, completion/file verifiers, duplex session & settings | ✅ | ✅ |
| `Sources/cpmdive-mcp` | MCP server entrypoint | ✅ | ✅ |
| `Sources/CPMDiveMac` | macOS Accessibility reader/inserter, single-track audio, `Session Comet`, pipelines | ✅ | macOS only |
| `Sources/CPMDiveApp` | Menu bar shell, global hotkeys, composition root | ✅ | macOS only |

---

## Quick Start (macOS 14+)

### Option 1: Install Signed `.dmg`
1. Download [**CPM-DIVE v0.2.2 (`CPM-DIVE-0.2.2.dmg`)**](https://github.com/yangzhanyu1994/CPM-DIVE/releases/tag/v0.2.2) and drag `CPM DIVE.app` to `/Applications` (or `~/Applications`).
2. Open **Settings** from the menu bar and add your **MiniCPM-o 5.5** API key (plus any optional planner provider: Gemini, DeepSeek, OpenAI, Anthropic, OpenRouter, Ollama / LM Studio). All secrets live solely in local **macOS Keychain** (`com.cpmdive.secrets`).
3. Grant macOS permissions when prompted (**Accessibility** & **Input Monitoring**; **Screen Recording** & **Microphone** for live omni vision/voice), then press **`Option + Shift + Space`** to start a full-duplex session.

### Option 2: Build & Test from Source
Requires **macOS 14+** (Apple Silicon recommended) and **Swift 6.4+ / Xcode**.

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE

# 1. Verify portable module boundaries
scripts/check-portable.sh

# 2. Build, sign, and install to ~/Applications/CPM DIVE.app
scripts/package-app.sh --install
open "$HOME/Applications/CPM DIVE.app"

# 3. Strict zero-warning build & CI-equivalent test suite
swift build --build-tests -Xswiftc -warnings-as-errors
scripts/test.sh
```

> Build artifacts and caches live outside the repo (`~/.cpmdive-build/`) with a stable local signing identity so reinstalls preserve Keychain secrets and macOS permissions.

---

## 中文架构与工程说明

[观看 18 秒语音操作演示](#demo)

**CPM DIVE** 是一款基于 **Swift 6** 原生开发的 macOS 桌面级全双工多模态 AI 助手（**零第三方依赖**、**BYOK 本地钥匙串**）。

它不是把大模型包在 `ASR → LLM → TTS` 串行对讲壳子里的聊天软件，而是把面壁智能 **MiniCPM-o 5.5** 作为 macOS 的**全双工实时视听前脑与调度中枢**，外接原生 Accessibility 执行、硬件级人工接管与确定性结果验收器：

### 核心工程设计
1. **原生 1 秒音视解耦全双工流**（[`MiniCPMRealtimeClient.swift`](Sources/CPMDiveProviders/Speech/MiniCPMRealtimeClient.swift) / [`MiniCPMRealtimeSession.swift`](Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift)）：
   - 通过官方 WebSocket 协议以 `16kHz PCM` 音频单元 + 实时屏幕 JPEG 帧持续推流，并直接播放原生语音流；
   - 独立单槽位异步抓屏与音频节拍彻底解耦，慢截图不卡语音；帧缓存严格校验单调序号 `seq`、TTL 与前台窗口身份（fail-closed），避免对着旧画面误操作；内置自适应底噪识别与 **60 秒空闲自动挂断**（长耗时工具执行期间保护不断连）。
2. **真·实时打断（Barge-in）与单轨抗叠音**（[`EngineAudioOutput.swift`](Sources/CPMDiveMac/Audio/EngineAudioOutput.swift)）：
   - 端侧实时追踪环境底噪，用户随时开口即可毫秒级硬停当前播报轨道、清空旧回合音频分片，并对疑似打断期的写类工具自动延迟拦截；同时对同一语音轮次内已完成的工具做串行防复读去重。
3. **非阻塞并发控机 + `input.standalone_event` 主动开口汇报**（[`RealtimeToolDispatcher.swift`](Sources/CPMDiveRuntime/Voice/RealtimeToolDispatcher.swift) / [`ProactiveFeedbackCoordinator.swift`](Sources/CPMDiveRuntime/Voice/ProactiveFeedbackCoordinator.swift)）：
   - 耗时桌面任务在后台并发运行，完全不阻塞全双工语音流；阶段完成、冲突或验收结果经去重合并后通过 `input.standalone_event` 回灌并校验服务端 `consumed` 回执，由模型用自然口语主动播报。
4. **硬件级人工接管与不可绕过的本地安全边界**（[`Sources/CPMDiveCore/Safety`](Sources/CPMDiveCore/Safety) / [`ElementIdentity.swift`](Sources/CPMDivePlatform/ElementIdentity.swift)）：
   - **碰鼠标即接管**：Input Monitoring 捕获用户鼠键操作后瞬间递增 `runGeneration`，原子取消在途与排队动作，并在断线重连后继续保持暂停，直到显式 `control_task(resume)`；
   - **写入前双 AX 复核 + 剪贴板无损保护**：写入前原子核对前台 PID、窗口句柄、聚焦输入框与选区，焦点漂移立即中止；粘贴前做剪贴板版本快照并无损恢复；
   - **独立完成验收**：[`GoalCompletionVerifier.swift`](Sources/CPMDiveRuntime/Loop/GoalCompletionVerifier.swift) 与 [`FileTaskVerification.swift`](Sources/CPMDiveRuntime/Loop/FileTaskVerification.swift) 核验真实文件/备忘录/页面结果，拒绝模型口头提前报 `done`；密码框、支付页、网页提示注入本地硬拦截，删除/清空/付款须物理确认。
5. **120Hz `CADisplayLink` 真实轨迹动态光标（Session Comet）**：
   - 全局唯一、点击穿透、绝不抢焦点；紧随真实 AX/屏幕坐标绘制 320ms 发光拖尾与点击波纹，空闲与纯监听时零定时器、零额外功耗，完整适配多屏负坐标与「减少动态效果」。
6. **跨应用流水线与多模型自由搭配（BYOK）**：
   - 支持长网页同源滚动采集直写 Apple 备忘录并全文回读核验、受控本地终端命令执行与高频本地 `FastPath`；
   - 密钥仅存本机 macOS 钥匙串（`com.cpmdive.secrets`）：实时多模态接入 **MiniCPM-o 5.5**（Omni 音视频 / Audio 语音），规划与整理支持 **Gemini、DeepSeek、OpenAI、Anthropic、OpenRouter、Ollama / LM Studio**，语音转写支持豆包实时 ASR 与 Apple 本地语音识别。

### 常用定向测试命令

```sh
# 完整严格编译（零警告）
swift build --build-tests -Xswiftc -warnings-as-errors

# 运行 CI 同款测试集
scripts/test.sh

# 运行全双工会话 / 轨迹光标 / 网页写备忘录 / 完成验收定向测试
scripts/test.sh --filter "MiniCPMRealtimeSessionTests|CometPathTests|WebResearchToNotesPipelineTests|GoalCompletionVerifierTests"

# 在 macOS 图形桌面（Aqua 会话）单独验证真实浮层与动态光标窗口
swift test -Xswiftc -warnings-as-errors --filter DobraPanelTests
```

### 系统权限与隐私原则

所有权限均由用户在「系统设置 → 隐私与安全性」自主授予，应用绝不修改系统 TCC 数据库：

| 权限 | 用途 | 必需 |
| :--- | :--- | :--- |
| 辅助功能（Accessibility） | 读取控件树、定位真实光标位置与执行桌面操作 | 是 |
| 输入监控（Input Monitoring） | 感知用户鼠键接管并立即递增代次停止自动操作 | 是 |
| 屏幕与系统音频录制 | 实时屏幕视觉理解与消除扬声器回声 | 推荐 |
| 麦克风 / 语音识别 | 语音唤醒与全双工实时对话 | 仅语音模式 |

- **零遥测**：默认不上传任何统计或日志；本地日志位于 `~/Library/Logs/CPM DIVE`，默认关闭。
- **凭据与日志脱敏**：密钥仅存本地钥匙串，统一日志与诊断报告严格脱敏，绝不记录用户原话、敏感屏幕内容或密钥。

## Feedback & Contact

Open **Report Issue…** from the menu bar to generate a redacted diagnostic report, or reach the author on X: **[@Yangzhanyucfoz](https://x.com/Yangzhanyucfoz)**.

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
