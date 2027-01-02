# CPM DIVE

**Talk to your Mac. Interrupt anytime. Take control with your mouse.**

CPM DIVE is an open-source Mac assistant powered by MiniCPM-o 5.5. It can see your screen, point out a button, or edit a spreadsheet while you talk.

**[Download for Mac ↗](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest)** · [简体中文](README.zh-CN.md) · [Setup](#quick-start-macos-14) · [How it works](docs/engineering.md)

![A spoken request changes all nine late shifts to time off in a WPS spreadsheet. Amber boxes mark late shifts and green boxes show the result.](docs/media/voice-roster.gif)

*One request, nine cells updated. Before and after frames from a Mac recording, with highlights added.*

**On your phone?** Tap **☆ Star** at the top of [this repository](https://github.com/yangzhanyu1994/CPM-DIVE) to find it again when you're back at your Mac.

## Try it on this page

With a live session running, ask **“Where do I download this app? Circle the link without clicking.”** You can follow the marker yourself. Press <kbd>Esc</kbd> to clear it.

- **Change your mind mid-task.** Say “Scroll down slowly,” then interrupt with “Stop there.” Move your mouse to take over.
- **Switch to text.** Press <kbd>⌘</kbd> + <kbd>D</kbd> during the call to type an exact name or URL. The conversation stays open.
- **Mute the mic.** Use the floating bar to keep the screen visible to the model while you type. You can also clear marks or end the call there.

[See what changed in v0.2.4](https://github.com/yangzhanyu1994/CPM-DIVE/releases/tag/v0.2.4) · [Watch the 18-second demo](#demo)

## Quick Start (macOS 14+)

The DMG is for **Apple silicon**. Bring a **MiniCPM-o 5.5 API key** for live voice and vision.

1. Open the [latest release](https://github.com/yangzhanyu1994/CPM-DIVE/releases/latest), download the `.dmg` under **Assets**, and drag `CPM DIVE.app` to Applications. The current build is locally signed and has no Apple notarization. A SHA-256 checksum is listed with the download.
2. In the menu bar, open **Settings**. Under **MiniCPM-o 5.5**, choose **Omni · voice and screen**, enter your key, select **Save**, then **Test connection**.
3. Allow **Accessibility** and **Input Monitoring** for desktop control and manual takeover. Live voice and vision also need **Microphone** and **Screen Recording**.
4. Press <kbd>Option</kbd> + <kbd>Shift</kbd> + <kbd>Space</kbd> to start a live session. Try “Open Calculator,” then “Multiply 1,550 by 300.”

**What leaves your Mac?** The key is stored in macOS Keychain. In Omni mode, the app sends microphone audio and screen images to your configured model endpoint. Use audio-only mode if you want to keep the screen out of the stream.

## Demo

Two spoken instructions open Calculator and produce **465,000**. Mandarin audio with English and Chinese subtitles.

https://github.com/user-attachments/assets/359900c3-9c1f-45ce-8e78-45a2910bd5c3

[Open the MP4](https://github.com/user-attachments/assets/359900c3-9c1f-45ce-8e78-45a2910bd5c3) · 18 seconds

## For developers

Native **Swift 6**, no third-party package dependencies. Follow a command from the [live session](Sources/CPMDiveRuntime/Voice/MiniCPMRealtimeSession.swift) through [tool dispatch](Sources/CPMDiveRuntime/Voice/RealtimeToolDispatcher.swift) to the [screen overlay](Sources/CPMDiveMac/Overlay/ScreenAnnotationOverlay.swift).

- [System architecture](docs/engineering.md#system-architecture) · [Build and test](docs/engineering.md#build-and-test) · [CI](https://github.com/yangzhanyu1994/CPM-DIVE/actions/workflows/ci.yml)
- [Contribute](CONTRIBUTING.md) · [Report an issue](https://github.com/yangzhanyu1994/CPM-DIVE/issues/new) · [@Yangzhanyucfoz](https://x.com/Yangzhanyucfoz)

## License

[Apache 2.0](LICENSE) · [Notices](NOTICE)
