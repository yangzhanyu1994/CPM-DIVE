# CPM DIVE

**开口让 Mac 动手，随时打断，动一下鼠标就能接管。**

CPM DIVE 是一款基于 MiniCPM-o 5.5 的开源 Mac 助手。它能看懂你正在操作的界面，帮你圈出按钮，也能按你的口头要求修改表格。

**[下载 Mac 版 ↗](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)** · [English](README.md) · [安装与设置](#安装与设置) · [工程原理](docs/engineering.md#中文架构与工程说明)

![说一句“晚班都休息”，WPS 排班表里的 9 个晚班就改成了休息。橙框标出晚班，绿框标出修改结果。](docs/media/voice-roster.gif)

*一句话，改了 9 个班次。画面取自 Mac 实拍的修改前后两帧，彩框为后期标注。*

**正在用手机看？** 点一下[仓库顶部](https://github.com/yangzhanyu1994/CPM-DIVE)的 **☆ Star**，回到 Mac 上就能从 GitHub 的 Stars 列表里找到它。

## 在这个页面上试试

打开实时对话，说一句 **“这个项目在哪下载？圈出来就好，别点。”** 看到标记后，你可以自己点链接，按 <kbd>Esc</kbd> 也能清除标记。

- **边看边改主意。** 先说“慢慢往下滑”，再随时打断它说“停在这里”。想自己操作，动一下鼠标就能接管。
- **说不清的内容可以打字。** 通话中按 <kbd>⌘</kbd> + <kbd>D</kbd>，直接输入网址、文件名或指令，发送后继续说。
- **不便说话时可以静音。** 点悬浮条上的麦克风，保留画面，用文字继续对话。悬浮条还可以清除标记或挂断。

[查看 v0.2.4 更新说明](https://github.com/yangzhanyu1994/CPM-DIVE/releases/tag/v0.2.4) · [看 18 秒原声演示](#原声演示)

## 安装与设置

安装包适用于 **Apple 芯片的 Mac，macOS 14 或更高版本**。使用实时语音和画面需要自备 **MiniCPM-o 5.5 API 密钥**。

1. 打开[最新发布页](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)，在 **Assets** 下载 `.dmg`，将 `CPM DIVE.app` 拖入“应用程序”。当前安装包使用本地签名，尚未经 Apple 公证，下载页附有 SHA-256 校验值。
2. 从菜单栏打开**设置**，在 **MiniCPM-o 5.5** 中选择**全模态 · 语音和画面**，输入密钥，点**保存**，再点**测试连接**。
3. 按提示授权**辅助功能**和**输入监控**，用于操作界面和感知手动接管。实时语音和画面还需要**麦克风**与**屏幕录制**权限。
4. 按 <kbd>Option</kbd> + <kbd>Shift</kbd> + <kbd>空格</kbd> 启动实时对话。试着说“帮我打开计算器”，接着说“算一下 1550 乘以 300”。

**哪些数据会发出去？** 密钥保存在 macOS 钥匙串里。全模态对话会将麦克风音频和屏幕画面发给你配置的模型服务。只想用语音时，可切换到“音频 · 仅语音”模式。

## 原声演示

两句语音指令，打开计算器，算出 **465,000**。普通话原声，配中英字幕。

https://github.com/user-attachments/assets/359900c3-9c1f-45ce-8e78-45a2910bd5c3

[单独打开视频](https://github.com/user-attachments/assets/359900c3-9c1f-45ce-8e78-45a2910bd5c3) · 18 秒

## 给开发者

原生 **Swift 6**，无第三方包依赖。想知道一句话怎样变成屏幕上的标记，可以顺着[实时会话](Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift)、[工具调度](Sources/CPMDiveRuntime/Voice/RealtimeToolDispatcher.swift)和[标注浮层](Sources/CPMDiveMac/Overlay/ScreenAnnotationOverlay.swift)读源码。

- [架构与工程说明](docs/engineering.md#中文架构与工程说明) · [源码构建与测试](docs/engineering.md#源码构建与测试) · [持续集成](https://github.com/yangzhanyu1994/CPM-DIVE/actions/workflows/ci.yml)
- [参与贡献](CONTRIBUTING.md) · [提交问题](https://github.com/yangzhanyu1994/CPM-DIVE/issues/new) · [联系作者](https://x.com/Yangzhanyucfoz)

## 许可证

[Apache 2.0](LICENSE) · [声明](NOTICE)
