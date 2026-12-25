# CPM DIVE

**CPM DIVE** 是一款基于 Swift 6 原生打造的 macOS 桌面级多模态 AI 助手（BYOK 自带密钥，零第三方依赖）。它深度融合面壁智能 **MiniCPM-o 5.5** 音视频全双工实时能力、多模型决策规划与原生 macOS 无障碍控制，让你用语音或文字直接驱动电脑完成跨应用任务，并可随时接管或打断。

> **English Summary:** CPM DIVE is a native Swift 6 macOS desktop AI assistant (zero third-party dependencies, BYOK). It combines **MiniCPM-o 5.5** full-duplex real-time vision/voice interaction, multi-model desktop planning, visual simulated cursor trails, and strict local safety boundaries so you can delegate real desktop tasks hands-free while staying in full control.

---

## 核心能力

- **MiniCPM-o 5.5 全双工实时操控**：支持边听边看边执行，内置高可靠原子工具（当前选中文本/页面全文/公网网页只读抓取、光标处直接写入、前台应用安全菜单直调与多步桌面任务编排），带服务端断流自动无感续连与单次工具看门狗。
- **视觉模拟鼠标与实时模型标识**：桌面操作时在屏幕上呈现青蓝发光彗星拖尾、点击涟漪与 `MiniCPM-o 5.5` 运行徽标，全程不抢夺真实鼠标焦点，每一步动作清晰可见。
- **极简确认与硬安全红线**：默认采用**仅删除与付款前确认**策略，日常打开应用、切换页面、整理资料直接流式执行；同时对密码框、密码管理器、支付卡片与疑似网页指令注入保持不可绕过的本地安全门拦截。
- **类 Sky 轻交互体验**：支持全局静音仅拉出文字卡片，按住快捷键说话或轻点键入指令；中文高频命令（开关应用、切标签、返回桌面、百度/知乎/B站/小红书搜索、媒体控制等）通过本地 `FastPath` 毫秒级响应。
- **多模型自由搭配（BYOK）**：所有密钥仅加密存放在本机 macOS 钥匙串（`com.cpmdive.secrets`），支持面壁 MiniCPM-o 5.5、Google Gemini、豆包实时 ASR、OpenAI、Anthropic、OpenRouter、Ollama / LM Studio 及任意兼容端点。

## 模块架构

项目采用纯 Swift Package Manager 组织，核心逻辑与 macOS 平台层严格解耦：

| 模块 | 职责 | 跨平台构建 |
| :--- | :--- | :---: |
| `Sources/CPMDiveCore` | 共享模型、`FastPath` 本地语法、安全门与事件总线 | ✅ |
| `Sources/CPMDivePlatform` | 屏幕、输入、应用、音频、浮层与密钥存储协议抽象 | ✅ |
| `Sources/CPMDiveProviders` | 决策、文本生成与语音模型提供方适配 | ✅ |
| `Sources/CPMDiveRuntime` | Agent 执行循环、多步规划器、路由、实时语音会话与设置 | ✅ |
| `Sources/CPMDiveMac` | macOS Accessibility 读屏、截屏、输入、音频、视觉浮层与更新 | macOS |
| `Sources/CPMDiveApp` | 菜单栏入口、窗口装配与生命周期管理 | macOS |
| `Sources/cpmdive-mcp` | MCP 服务占位入口 | ✅ |

## 环境要求与源码构建

- **系统**：macOS 14 或更高版本（Apple Silicon 推荐）
- **工具链**：Swift 6.4+（完整 Xcode）

```sh
git clone https://github.com/yangzhanyu1994/CPM-DIVE.git
cd CPM-DIVE

# 1. 检查可移植模块边界
scripts/check-portable.sh

# 2. 编译并打包签名后的应用安装到 ~/Applications/CPM DIVE.app
scripts/package-app.sh --install

# 3. 启动应用（请通过 .app 启动，避免将系统权限授予终端）
open "$HOME/Applications/CPM DIVE.app"
```

构建产物与缓存默认放在仓库外部（`~/.cpmdive-build/`），并自动使用稳定的本机签名标识以便重建后保留系统权限。

### 运行测试

```sh
# 完整编译检查（零警告）
swift build -Xswiftc -warnings-as-errors

# 运行非特权测试套件
scripts/test.sh

# 仅运行核心模块测试
scripts/test.sh --filter CPMDiveCoreTests
```

## 系统权限说明

所有权限均由用户在「系统设置 → 隐私与安全性」中自主授予，应用绝不修改系统 TCC 数据库：

| 权限 | 用途 | 必需 |
| :--- | :--- | :--- |
| 辅助功能（Accessibility） | 读取界面控件树与执行桌面操作 | 是 |
| 屏幕与系统音频录制 | 屏幕视觉理解与消除扬声器回声 | 推荐 |
| 输入监控（Input Monitoring） | 感知用户接管鼠键并立即停止自动操作 | 是 |
| 麦克风 / 语音识别 | 语音指令与全双工实时对话 | 仅语音模式 |

## 隐私与安全原则

- **零遥测**：默认不自动上传任何使用统计或日志；本地错误日志位于 `~/Library/Logs/CPM DIVE`，默认关闭。
- **凭据安全**：API 密钥仅保存在本机 macOS 钥匙串，日志与错误报告严格脱敏，绝不记录用户原话、屏幕文本或密钥。
- **硬性拦截**：密码输入框、密码管理器、敏感证件/银行卡信息及网页提示注入由 `Sources/CPMDiveCore/Safety` 统一把关。

## 问题反馈

可在菜单栏点击 **报告问题…** 生成脱敏诊断报告并一键复制跳转，或直接通过 X 联系作者：**[@Yangzhanyucfoz](https://x.com/Yangzhanyucfoz)**。

## License

Licensed under the Apache License, Version 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
