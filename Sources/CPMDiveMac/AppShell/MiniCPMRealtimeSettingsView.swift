import SwiftUI
import CPMDiveCore
import CPMDiveProviders
import CPMDiveRuntime

/// Settings for MiniCPM-o 5.5 full-duplex voice. Shown on the Voice tab after setup.
struct MiniCPMRealtimeSettingsView: View {
    let model: ShellModel
    @State private var draft = MiniCPMRealtimeSettings.load()
    @State private var key = ""
    @State private var shortcutRecorder: ShortcutRecorder

    /// 仅更新草稿中的实时快捷键字段，绝不覆盖用户尚未保存的自动挂断时长/模式等其他草稿改动（第六轮 P2-5）。
    static func mergeSavedShortcut(into draft: inout MiniCPMRealtimeSettings, savedShortcut: String) {
        draft.shortcut = savedShortcut
    }

    init(model: ShellModel) {
        self.model = model
        _shortcutRecorder = State(initialValue: ShortcutRecorder(
            suspend: { model.suspendRealtimeShortcut() },
            resume: { try model.resumeRealtimeShortcut() },
            apply: { value in
                try await model.applyRealtimeShortcut(value)
            }
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(appText("MiniCPM-o 5.5 · conversa em tempo real",
                         "MiniCPM-o 5.5 · realtime conversation",
                         chinese: "MiniCPM-o 5.5 · 全双工实时对话"))
                .font(.headline)
            Text(appText("O atalho principal executa uma tarefa única e encerra. A conversa em tempo real usa seu próprio atalho, continua ouvindo após cada tarefa e encerra automaticamente após ficar sem voz.",
                         "The main shortcut runs a single task and stops. Realtime conversation uses its own shortcut, stays listening after each task, and hangs up automatically after silence.",
                         chinese: "主快捷键仅执行单次唤醒任务，完成后即结束；实时对话使用下方独立快捷键（默认 ⌥⇧Space），执行完继续等候指令，默认 60 秒无语音输入自动挂断。"))
                .font(.callout)
                .foregroundStyle(Color.setupSecondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(appText("Atalho da conversa em tempo real", "Realtime conversation shortcut", chinese: "实时对话独立快捷键"))
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 8)
                    Label(
                        ShortcutRules.written(draft.shortcut),
                        systemImage: model.realtimeShortcutRegistered ? "checkmark.circle.fill" : "keyboard"
                    )
                    .font(.callout.monospaced())
                }
                HStack(spacing: 8) {
                    Button(shortcutRecorder.isRecording
                           ? appText("Pressione o novo atalho… (Esc cancela)", "Press new shortcut… (Esc cancels)", chinese: "请按下新的实时对话快捷键…（Esc 取消）")
                           : appText("Alterar atalho em tempo real", "Change realtime shortcut", chinese: "修改实时对话快捷键")) {
                        if shortcutRecorder.isRecording {
                            shortcutRecorder.cancel()
                        } else {
                            shortcutRecorder.start()
                        }
                    }
                    .disabled(!model.ready || model.busy)
                    .onDisappear { shortcutRecorder.cancel() }
                }
                if let warning = shortcutRecorder.editorWarning {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Stepper(value: $draft.idleHangupSeconds, in: MiniCPMRealtimeSettings.idleHangupSecondsRange, step: 15) {
                Text(appText("Encerrar sem voz após: \(draft.idleHangupSeconds) s",
                             "Auto hang-up after silence: \(draft.idleHangupSeconds) s",
                             chinese: "无语音自动挂断时长：\(draft.idleHangupSeconds) 秒"))
            }

            Picker(appText("Modo", "Mode", chinese: "模式"), selection: $draft.mode) {
                Text(appText("Omni · voz e tela", "Omni · voice and screen", chinese: "全模态 · 语音和画面")).tag(MiniCPMRealtimeMode.omni)
                Text(appText("Áudio · só voz", "Audio · voice only", chinese: "音频 · 仅语音")).tag(MiniCPMRealtimeMode.audio)
            }
            .pickerStyle(.segmented)

            TextField(appText("Endereço do WebSocket", "WebSocket endpoint", chinese: "WebSocket 地址"),
                      text: $draft.endpoint)
            Text(appText("Padrão oficial: wss://api.modelbest.cn/v1/realtime. Um servidor próprio pode usar outro endereço.",
                         "Official default: wss://api.modelbest.cn/v1/realtime. A self-hosted server may use another address.",
                         chinese: "官方默认地址：wss://api.modelbest.cn/v1/realtime。自部署服务可填写其他地址。"))
                .font(.caption)
                .foregroundStyle(Color.setupSecondary)

            Stepper(value: $draft.maxSliceNums, in: 1...4) {
                Text(appText("Fatias da imagem: \(draft.maxSliceNums)",
                             "Image slices: \(draft.maxSliceNums)",
                             chinese: "画面切片数：\(draft.maxSliceNums)"))
            }
            .disabled(draft.mode != .omni)

            Toggle(appText("O modelo gera a voz", "The model generates speech", chinese: "由模型直接生成语音"),
                   isOn: $draft.generateAudio)
                .disabled(model.silent)
            if model.silent {
                Text(appText("O modo silencioso está ligado acima: as respostas aparecem só em texto.",
                             "Silent mode is on above: replies appear as text only.",
                             chinese: "上方已开启静音模式：回复将仅以文字卡片展示，不会朗读。"))
                    .font(.caption)
                    .foregroundStyle(Color.setupSecondary)
            }

            SecureField(model.minicpmHasKey
                        ? appText("Nova chave de API", "New API key", chinese: "新 API 密钥")
                        : appText("Chave de API", "API key", chinese: "API 密钥"),
                        text: $key)
                .privacySensitive()
            Text(appText("A chave fica nas Chaves do macOS. Deixe em branco para manter a atual.",
                         "The key is kept in the macOS keychain. Leave this blank to keep the current one.",
                         chinese: "密钥保存在 macOS 钥匙串中。留空可保留当前密钥。"))
                .font(.caption)
                .foregroundStyle(Color.setupSecondary)

            HStack {
                Button(appText("Salvar", "Save", chinese: "保存")) {
                    model.perform { await model.saveMiniCPM(draft, key: key); key = "" }
                }
                .buttonStyle(SetupButtonStyle(prominent: true))
                Button(appText("Testar conexão", "Test connection", chinese: "测试连接")) {
                    model.perform {
                        await model.saveMiniCPM(draft, key: key)
                        key = ""
                        await model.testMiniCPM()
                    }
                }
                .disabled(model.minicpmTesting || model.busy)
                if model.minicpmHasKey {
                    Button(appText("Apagar chave", "Clear key", chinese: "清除密钥")) {
                        model.perform { await model.clearMiniCPMKey() }
                    }
                }
            }
            if !model.minicpmDiagnostic.isEmpty {
                Text(verbatim: model.minicpmDiagnostic)
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
        .onAppear {
            draft = model.minicpmSettings
        }
        .onChange(of: model.minicpmSettings.shortcut) { _, newShortcut in
            Self.mergeSavedShortcut(into: &draft, savedShortcut: newShortcut)
        }
    }
}
