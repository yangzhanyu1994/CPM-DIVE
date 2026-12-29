# CPM DIVE

[![CI](https://github.com/yangzhanyu1994/CPM-DIVE/actions/workflows/ci.yml/badge.svg)](https://github.com/yangzhanyu1994/CPM-DIVE/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/yangzhanyu1994/CPM-DIVE?label=macOS%20DMG)](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple)](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](Package.swift)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

> **English** | [中文说明](#中文说明)

**CPM DIVE** is a native **Swift 6** macOS desktop AI agent (**zero third-party dependencies**, **BYOK**) powered by **MiniCPM-o 5.5** full-duplex real-time vision and voice. Instead of turn-based `ASR → LLM → TTS` walkie-talkie pipelines, it sees your live screen, talks naturally, executes real macOS Accessibility actions, stops the instant you speak over it, and yields control the moment you touch your mouse.

### Download & Quick Start (macOS 14+)

1. **Download the latest `.dmg`**: [**CPM-DIVE v0.2.0 (macOS Release)**](https://github.com/yangzhanyu1994/CPM-DIVE/releases/tag/v0.2.0) — drag `CPM DIVE.app` into `/Applications` (or `~/Applications`) and launch it.
2. **Add your API key (BYOK)**: Open Settings from the menu bar and enter your **MiniCPM-o 5.5** API key (plus any optional planner provider such as Gemini, DeepSeek, OpenAI, Anthropic, or Ollama). All keys are stored exclusively in your local **macOS Keychain**.
3. **Grant macOS permissions** when prompted (Accessibility & Input Monitoring; Screen Recording & Microphone for live omni vision/voice), then press **`Option + Shift + Space`** to start a full-duplex live desktop session.

### Key Highlights

- **Native Full-Duplex Vision + Voice (`MiniCPM-o 5.5`)**: Watches your live screen while talking and running desktop tools in parallel, with instant voice barge-in, reconnect recovery, and noise-adaptive 60s idle auto-hangup.
- **120Hz Real Trajectory Cursor (`Session Comet`)**: Refresh-synced (`CADisplayLink`) click-through visual cursor that traces real Accessibility/screen coordinates with zero focus stealing and zero idle timers.
- **Instant Hardware-Level Takeover & Safety Rails**: Touching your mouse or keyboard immediately increments the run generation, cancels in-flight/queued actions, and pauses until resumed. Hard local blocks guard password fields, payment pages, clipboard integrity, and destructive actions (delete/clear/pay require explicit confirmation).
- **Pure Swift 6, Zero External Dependencies**: Clean portable core (`CPMDiveCore`, `CPMDivePlatform`, `CPMDiveProviders`, `CPMDiveRuntime`, `cpmdive-mcp` build & test on both macOS and Linux) with native macOS AppKit/AX execution.

### Build from Source

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE
scripts/package-app.sh --install
open "$HOME/Applications/CPM DIVE.app"
```

---

## 中文说明

**CPM DIVE** 是一款基于 Swift 6 原生打造的 macOS 桌面级多模态 AI 助手（BYOK 自带密钥，零第三方依赖）。它深度融合面壁智能 **MiniCPM-o 5.5** 音视频全双工实时交互、多模型桌面规划、真实轨迹动态光标与原生 macOS 无障碍/终端执行能力，让你用语音或文字直接委托跨应用任务，并随时一键接管或打断。

---

## 核心能力

### 1. 双模式快捷唤醒与全双工实时对话
- **单次任务唤醒（主快捷键）**：按下主快捷键说话或输入文字，完成当前任务后自动收起结束，不长驻录音。
- **MiniCPM-o 5.5 实时对话（独立快捷键，默认 `Option+Shift+Space`）**：全双工边听、边看屏幕、边执行桌面动作；内置自适应环境底噪识别，连续 **60 秒** 无真实用户语音时自动挂断省电，同时保护长耗时工具执行不被误挂断。
- **实时播报与任务防复读**：实时语音播报与桌面执行并行不冲突；支持断流无感续连、连续工具链无闪断衔接，以及同一语音轮次内已完成工具的串行防复读护栏（避免模型重复写入或反复点击）。

### 2. 真实轨迹动态光标（Session Comet）
- **全局唯一、点击穿透**：整个任务周期复用同一支非激活浮层光标，绝不抢夺焦点、绝不弹出双光标或遗留空窗。
- **屏幕刷新率同步**：基于 macOS 原生 `CADisplayLink`（适配 60 Hz / 120 Hz ProMotion 与 Retina 屏），空闲、暂停与纯监听状态下零动画定时器、零额外功耗。
- **忠实呈现真实操作轨迹**：
  - 点击、拖拽、滚屏、网页阅读与光标输入均跟随真实 AX/屏幕坐标，移动时划出蓝紫色 320 ms 发光拖尾，点击时绽放扩散波纹，输入态显示闪烁插入点竖条并自动避让正文与屏幕边缘。
  - 思考等待时稳停于真实操作点并展示克制的呼吸微光，不做无意义的原地转圈或假轨迹。
  - 切换前台应用后先停靠顶部状态条等待新目标；正常完成时平滑飞回顶部淡出，用户停止、人工接管或切回纯监听时立即消失。
  - 完整适配多显示器（含左侧副屏零坐标边界）与 macOS「减少动态效果」辅助功能设置。

### 3. 完整任务闭环与跨应用流水线
- **网页调研与 Apple 备忘录直写**：支持在前台可见浏览器中自动同源滚动采集长网页并做安全公开正文补采，整理后自动唤起 Apple 备忘录（含主窗口重建、三栏正文区精准定位、空白新笔记智能复用、多策略 AX 正文读取）、无损保护原剪贴板完成一次性粘贴，并通过回读全文核验写入结果。
- **多步任务进度清单与完成验收**：内置任务进度清单与确定性/视觉双层完成验收器（`GoalCompletionVerifier`），防止任务未做完提前误报完成，同时避免在已打开的浏览器内重复多开标签页。
- **原子工具与本地能力**：提供选中文本/页面全文读取、光标处安全直写、前台应用安全菜单直调、受控本地终端命令执行，以及高频中文口令的本地 `FastPath` 毫秒级响应。

### 4. 极简确认与不可绕过的本地安全边界
- **极简确认策略**：默认仅在**删除、清空、付款**等高风险操作前弹出物理确认框，日常打开应用、浏览网页、整理资料流式完成。
- **用户接管即时生效**：鼠标/键盘人工接管或点击停止后，任务代次立即递增，中断进行中与排队中的操作、即时停止滚轮分片与备忘录粘贴，并在显式恢复前保持暂停。
- **防误写与剪贴板保护**：写入前基于双 AX 句柄（前台进程、窗口句柄、聚焦输入框句柄与选区位置）原子复核，同一应用内切换输入框立即中止绝不误写；写入前无损快照并校验剪贴板版本，拒绝覆盖不可完整备份的剪贴板格式。
- **敏感区域硬拦截**：对密码输入框、密码管理器、支付敏感页与疑似网页提示注入保持本地硬性拦截。

### 5. 多模型自由搭配（BYOK）
所有 API 密钥仅加密保存于本机 macOS 钥匙串（`com.cpmdive.secrets`），支持自由组合：
- **实时多模态**：面壁智能 MiniCPM-o 5.5（Omni 音视频 / Audio 语音）
- **决策规划与整理**：Google Gemini、DeepSeek、OpenAI、Anthropic、OpenRouter、Ollama / LM Studio 及兼容端点
- **语音转写**：豆包实时 ASR、Apple 本地语音识别

---

## 模块架构

项目采用纯 Swift Package Manager 组织，核心可移植逻辑与 macOS 平台实现严格分层：

| 模块 | 职责 | 跨平台构建 |
| :--- | :--- | :---: |
| `Sources/CPMDiveCore` | 共享领域模型、`FastPath` 本地语法、安全策略与事件总线 | ✅ |
| `Sources/CPMDivePlatform` | 屏幕、输入、应用、音频、浮层、元素身份校验与密钥存储协议 | ✅ |
| `Sources/CPMDiveProviders` | 决策、文本生成、实时多模态与语音模型提供方适配 | ✅ |
| `Sources/CPMDiveRuntime` | Agent 执行循环、多步规划器、完成验收器、实时语音会话与设置 | ✅ |
| `Sources/CPMDiveMac` | macOS Accessibility 读屏/页内采集、安全文本写入、动态光标与浮层、更新 | macOS |
| `Sources/CPMDiveApp` | 菜单栏入口、全局快捷键、窗口装配与任务流水线编排 | macOS |
| `Sources/cpmdive-mcp` | MCP 服务入口 | ✅ |

---

## 环境要求与源码构建

- **系统**：macOS 14 或更高版本（推荐 Apple Silicon）
- **工具链**：Swift 6.4+（完整 Xcode）

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE

# 1. 检查可移植模块边界
scripts/check-portable.sh

# 2. 编译、签名并安装到 ~/Applications/CPM DIVE.app
scripts/package-app.sh --install

# 3. 启动应用（请通过 .app 启动，避免将系统权限授予终端）
open "$HOME/Applications/CPM DIVE.app"
```

构建产物与缓存默认放在仓库外（`~/.cpmdive-build/`），并使用稳定的本机签名标识，重建覆盖安装后自动交接钥匙串密钥并保留系统授权。

### 运行测试

```sh
# 完整严格编译（零警告）
swift build -Xswiftc -warnings-as-errors

# 运行常规自动化测试（CI 同款）
scripts/test.sh

# 运行核心模块 / 光标轨迹 / 实时会话 / 网页写备忘录定向测试
scripts/test.sh --filter "CometPathTests|WebResearchToNotesPipelineTests|MiniCPMRealtimeSessionTests|GoalCompletionVerifierTests"

# 在 macOS 图形桌面（Aqua 会话）单独验证真实浮层与动态光标窗口测试
swift test -Xswiftc -warnings-as-errors --filter DobraPanelTests
```

---

## 系统权限说明

所有权限均由用户在「系统设置 → 隐私与安全性」中自主授予，应用绝不修改系统 TCC 数据库：

| 权限 | 用途 | 必需 |
| :--- | :--- | :--- |
| 辅助功能（Accessibility） | 读取控件树、定位真实光标位置与执行桌面操作 | 是 |
| 屏幕与系统音频录制 | 屏幕视觉理解与消除扬声器回声 | 推荐 |
| 输入监控（Input Monitoring） | 感知用户接管鼠键并立即停止自动操作 | 是 |
| 麦克风 / 语音识别 | 语音唤醒与全双工实时对话 | 仅语音模式 |

## 隐私与安全原则

- **零遥测**：默认不自动上传任何使用统计或日志；本地错误日志位于 `~/Library/Logs/CPM DIVE`，默认关闭。
- **凭据隔离**：API 密钥仅保存在本机 macOS 钥匙串，统一日志与诊断报告严格脱敏，绝不记录用户原话、屏幕敏感内容或密钥。
- **可审计**：所有安全门规则集中于 `Sources/CPMDiveCore/Safety` 与 `Sources/CPMDivePlatform/ElementIdentity.swift`。

## 问题反馈

可在菜单栏点击 **报告问题…** 生成脱敏诊断报告并一键复制跳转，或直接通过 X 联系作者：**[@Yangzhanyucfoz](https://x.com/Yangzhanyucfoz)**。

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
