import AppKit
import SwiftUI
import CPMDiveCore

/// 分步教学卡片数据：清晰呈现当前总目标、步骤号与操作引导语。
public struct WalkthroughBanner: Equatable, Sendable {
    public var goal: String
    public var step: Int
    public var guidance: String

    public init(goal: String, step: Int, guidance: String) {
        self.goal = goal
        self.step = step
        self.guidance = guidance
    }
}

/// 实时全双工协同浮条的操作回调集合（闭麦、文字直发、清除标注、分步下一步、挂断）。
public struct RealtimeCoPilotActions: Sendable {
    public var onToggleMute: @MainActor (Bool) -> Void
    public var onSendText: @MainActor (String) -> Void
    public var onClearAnnotations: @MainActor () -> Void
    public var onNextWalkthroughStep: @MainActor () -> Void
    public var onHangUp: @MainActor () -> Void

    public init(
        onToggleMute: @escaping @MainActor (Bool) -> Void,
        onSendText: @escaping @MainActor (String) -> Void,
        onClearAnnotations: @escaping @MainActor () -> Void,
        onNextWalkthroughStep: @escaping @MainActor () -> Void = {},
        onHangUp: @escaping @MainActor () -> Void
    ) {
        self.onToggleMute = onToggleMute
        self.onSendText = onSendText
        self.onClearAnnotations = onClearAnnotations
        self.onNextWalkthroughStep = onNextWalkthroughStep
        self.onHangUp = onHangUp
    }
}

/// Skydive 风格的顶部紧凑实时协同浮条：
/// - 平时非激活置顶悬浮在顶部状态胶囊下方（不抢焦点，鼠标点击直接操作闭麦/打字/清标注/挂断）；
/// - 点击「打字」或任意应用下按 `⌘D` 原地展开单行文字输入框，回车即发送给 MiniCPM-o 5.5，发完或按 Esc 自动把焦点还给原前台应用。
@MainActor
public final class RealtimeCoPilotBar {
    @MainActor @Observable
    final class BarState {
        var micMuted = false
        var typingMode = false
        var hasAnnotations = false
        var walkthrough: WalkthroughBanner?
        var draftText = ""
    }

    private final class CoPilotPanel: NSPanel {
        var acceptsKeyInput = false
        override var canBecomeKey: Bool { acceptsKeyInput }
        override var canBecomeMain: Bool { false }

        init() {
            super.init(
                contentRect: .zero,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: true
            )
            isReleasedWhenClosed = false
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            hidesOnDeactivate = false
            isMovable = false
            ignoresMouseEvents = false
            level = .screenSaver
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            animationBehavior = .none
        }
    }

    private final class ShortcutMonitorBox: @unchecked Sendable {
        var globalKeyMonitor: Any?
        var localKeyMonitor: Any?

        @MainActor func removeAll() {
            if let globalKeyMonitor {
                NSEvent.removeMonitor(globalKeyMonitor)
                self.globalKeyMonitor = nil
            }
            if let localKeyMonitor {
                NSEvent.removeMonitor(localKeyMonitor)
                self.localKeyMonitor = nil
            }
        }
    }

    private let panel = CoPilotPanel()
    private let state = BarState()
    private let monitors = ShortcutMonitorBox()
    private var actions: RealtimeCoPilotActions?
    private var previousFrontApp: NSRunningApplication?
    public private(set) var isVisible = false

    public init() {}

    deinit {
        Task { @MainActor [panel, monitors] in
            monitors.removeAll()
            panel.orderOut(nil)
            panel.contentView = nil
        }
    }

    public func show(actions: RealtimeCoPilotActions, micMuted: Bool = false, hasAnnotations: Bool = false) {
        self.actions = actions
        state.micMuted = micMuted
        state.hasAnnotations = hasAnnotations
        state.typingMode = false
        state.draftText = ""
        isVisible = true
        render()
        installCommandDMonitor()
    }

    public func hide() {
        monitors.removeAll()
        isVisible = false
        actions = nil
        state.typingMode = false
        state.walkthrough = nil
        state.draftText = ""
        panel.acceptsKeyInput = false
        panel.orderOut(nil)
        panel.contentView = nil
        restorePreviousAppIfNeeded()
    }

    public func update(micMuted: Bool? = nil, hasAnnotations: Bool? = nil, walkthrough: WalkthroughBanner?? = nil) {
        if let micMuted { state.micMuted = micMuted }
        if let hasAnnotations { state.hasAnnotations = hasAnnotations }
        if let walkthrough { state.walkthrough = walkthrough }
        if isVisible {
            layoutPanel()
        }
    }

    /// 切换文字输入模式（`⌘D` 或点击键盘按钮）。
    public func toggleTypingMode() {
        guard isVisible else { return }
        if state.typingMode {
            exitTypingMode(restoreFocus: true)
        } else {
            enterTypingMode()
        }
    }

    private func enterTypingMode() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousFrontApp = front
        }
        state.typingMode = true
        panel.acceptsKeyInput = true
        layoutPanel()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func exitTypingMode(restoreFocus: Bool) {
        state.typingMode = false
        state.draftText = ""
        panel.acceptsKeyInput = false
        panel.resignKey()
        layoutPanel()
        if restoreFocus {
            restorePreviousAppIfNeeded()
        }
    }

    private func restorePreviousAppIfNeeded() {
        if let app = previousFrontApp, !app.isTerminated {
            app.activate()
        }
        previousFrontApp = nil
    }

    private func submitDraft() {
        let trimmed = state.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            exitTypingMode(restoreFocus: true)
            return
        }
        let callback = actions?.onSendText
        exitTypingMode(restoreFocus: true)
        callback?(trimmed)
    }

    private func render() {
        let root = RealtimeCoPilotBarView(
            state: state,
            onToggleMute: { [weak self] in
                guard let self else { return }
                self.state.micMuted.toggle()
                self.actions?.onToggleMute(self.state.micMuted)
            },
            onToggleTyping: { [weak self] in
                self?.toggleTypingMode()
            },
            onSubmitText: { [weak self] in
                self?.submitDraft()
            },
            onCancelTyping: { [weak self] in
                self?.exitTypingMode(restoreFocus: true)
            },
            onClearAnnotations: { [weak self] in
                self?.actions?.onClearAnnotations()
            },
            onNextWalkthroughStep: { [weak self] in
                self?.actions?.onNextWalkthroughStep()
            },
            onHangUp: { [weak self] in
                self?.actions?.onHangUp()
            }
        )
        let host = NSHostingView(rootView: root)
        panel.contentView = host
        layoutPanel()
        panel.orderFrontRegardless()
    }

    private func layoutPanel() {
        guard let layout = DobraLayout.current else { return }
        let baseWidth: CGFloat = 216
            + (state.hasAnnotations ? 70 : 0)
            + (state.walkthrough != nil ? 96 : 0)
        let width: CGFloat = (state.typingMode || state.walkthrough != nil) ? max(396, baseWidth) : baseWidth
        let height: CGFloat = 34
            + (state.walkthrough != nil ? 50 : 0)
            + (state.typingMode ? 44 : 0)
        // 放在顶部胶囊正下方，保留安全间距且不遮挡胶囊本身。
        let topY = layout.anchor.y - 52
        let minScreenY = (NSScreen.main ?? NSScreen.screens.first)?.frame.minY ?? 0
        let frame = CGRect(
            x: layout.anchor.x - width / 2,
            y: max(minScreenY + 12, topY - height),
            width: width,
            height: height
        )
        panel.setFrame(frame, display: true)
        panel.contentView?.frame = CGRect(origin: .zero, size: frame.size)
        if state.typingMode {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// 实时会话期间监听 `⌘D`（与 Skydive 一致），随时在语音与打字间无缝切换。
    private func installCommandDMonitor() {
        monitors.removeAll()
        monitors.globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Self.isToggleTypingShortcut(event) else { return }
            Task { @MainActor in self?.toggleTypingMode() }
        }
        monitors.localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Self.isToggleTypingShortcut(event) {
                Task { @MainActor in self?.toggleTypingMode() }
                return nil
            }
            if event.keyCode == 53, self?.state.typingMode == true {
                Task { @MainActor in self?.exitTypingMode(restoreFocus: true) }
                return nil
            }
            return event
        }
    }

    /// 纯函数判定 `⌘D` 快捷键（keyCode 2 + 仅 Command 修饰键）。
    static func isToggleTypingShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return event.keyCode == 2 && flags == .command
    }
}

private struct RealtimeCoPilotBarView: View {
    @Bindable var state: RealtimeCoPilotBar.BarState
    let onToggleMute: () -> Void
    let onToggleTyping: () -> Void
    let onSubmitText: () -> Void
    let onCancelTyping: () -> Void
    let onClearAnnotations: () -> Void
    let onNextWalkthroughStep: () -> Void
    let onHangUp: () -> Void

    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 6) {
            // 第一行：极简协同微控条
            HStack(spacing: 6) {
                Button(action: onToggleMute) {
                    HStack(spacing: 4) {
                        Image(systemName: state.micMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(state.micMuted ? "已闭麦" : "麦克风")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(state.micMuted ? Color.orange : Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(state.micMuted ? Color.orange.opacity(0.18) : Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .help("闭麦/开麦（保持画面在线）")

                Button(action: onToggleTyping) {
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 11, weight: .semibold))
                        Text("打字 ⌘D")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(state.typingMode ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(state.typingMode ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .help("切换文字输入（⌘D）")

                if let banner = state.walkthrough {
                    Button(action: onNextWalkthroughStep) {
                        HStack(spacing: 3) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("第\(banner.step)步·下一步")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                    }
                    .buttonStyle(.plain)
                    .help("已操作完当前步，立即让 MiniCPM-o 5.5 指引下一步")
                }

                if state.hasAnnotations {
                    Button(action: onClearAnnotations) {
                        HStack(spacing: 3) {
                            Image(systemName: "eraser.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("清标注")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color(red: 1.0, green: 0.30, blue: 0.25))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.red.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .help("清除屏幕上的高亮圈（Esc）")
                }

                Button(action: onHangUp) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.red.opacity(0.85)))
                }
                .buttonStyle(.plain)
                .help("结束实时对话")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.18), radius: 8, y: 2)

            // 教学步骤指引卡：分步教学激活时清晰展示当前目标与操作引导
            if let banner = state.walkthrough {
                HStack(spacing: 8) {
                    Text("第 \(banner.step) 步")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(red: 1.0, green: 0.25, blue: 0.22), in: Capsule())
                    VStack(alignment: .leading, spacing: 1) {
                        Text("教学：\(banner.goal)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(banner.guidance)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("下一步", action: onNextWalkthroughStep)
                        .font(.system(size: 11, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color(red: 1.0, green: 0.25, blue: 0.22).opacity(0.42), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.20), radius: 8, y: 3)
            }

            // 第二行：⌘D 展开的单行文字直发框
            if state.typingMode {
                HStack(spacing: 8) {
                    TextField("输入指令发给 MiniCPM-o 5.5…（回车发送，Esc 收起）", text: $state.draftText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($inputFocused)
                        .onSubmit(onSubmitText)
                        .onExitCommand(perform: onCancelTyping)
                    Button(action: onSubmitText) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(state.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(state.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                .onAppear {
                    inputFocused = true
                }
            }
        }
        .padding(.horizontal, 4)
    }
}
