import Foundation
import Testing
import CPMDiveCore
import CPMDivePlatform
import CPMDiveProviders
import CPMDiveTestSupport
@testable import CPMDiveRuntime

@Suite struct MiniCPMRealtimeSettingsTests {
    @Test func defaultsAndRoundTrip() throws {
        let suite = "Versailles.minicpm.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let loaded = MiniCPMRealtimeSettings.load(from: defaults)
        #expect(loaded.enabled == false)
        #expect(loaded.mode == .omni)
        #expect(loaded.endpoint == MiniCPMRealtimeProtocol.officialEndpoint)
        #expect(loaded.maxSliceNums == 2)
        #expect(loaded.generateAudio == true)
        #expect(loaded.shortcut == MiniCPMRealtimeSettings.defaultShortcut)
        #expect(loaded.idleHangupSeconds == 60)

        var settings = loaded
        settings.enabled = true
        settings.mode = .audio
        settings.endpoint = "wss://minicpm.example.test/v1/realtime"
        settings.maxSliceNums = 4
        settings.generateAudio = false
        settings.shortcut = "Control+Option+Space"
        settings.idleHangupSeconds = 90
        settings.save(to: defaults)

        let again = MiniCPMRealtimeSettings.load(from: defaults)
        #expect(again.enabled == true)
        #expect(again.mode == .audio)
        #expect(again.endpoint == "wss://minicpm.example.test/v1/realtime")
        #expect(again.maxSliceNums == 4)
        #expect(again.generateAudio == false)
        #expect(again.shortcut == "Control+Option+Space")
        #expect(again.idleHangupSeconds == 90)
        #expect(MiniCPMRealtimeSettings(idleHangupSeconds: 1).idleHangupSeconds == 15)
        #expect(MiniCPMRealtimeSettings.secretRef.name == "provider.minicpm-realtime.apiKey")
    }

    @Test func diagnosticDoesNotNeedASecret() throws {
        let suite = "Versailles.minicpm.diag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        MiniCPMRealtimeSettings.saveDiagnostic("connected sess_fixture", to: defaults)
        #expect(MiniCPMRealtimeSettings.loadDiagnostic(from: defaults) == "connected sess_fixture")
        #expect(!MiniCPMRealtimeSettings.loadDiagnostic(from: defaults).contains("Bearer"))
    }

    @Test func generateAudioDisablesLocalTTS() {
        #expect(MiniCPMSpeechPolicy.localTTSAllowed(generateAudio: true) == false)
        #expect(MiniCPMSpeechPolicy.localTTSAllowed(generateAudio: false) == true)
        #expect(MiniCPMSpeechPolicy.sessionSilentMode(existingSilent: false, generateAudio: true) == true)
        #expect(MiniCPMSpeechPolicy.sessionSilentMode(existingSilent: true, generateAudio: false) == true)
        #expect(MiniCPMSpeechPolicy.sessionSilentMode(existingSilent: false, generateAudio: false) == false)
    }

    @Test func desktopToolReadsTheRequest() {
        #expect(MiniCPMDesktopTools.requestText(from: #"{"request":"open Calculator"}"#) == "open Calculator")
        #expect(MiniCPMDesktopTools.requestText(from: #"{"request":"  "}"#) == nil)
        #expect(MiniCPMDesktopTools.requestText(from: #"{"action":"open Calculator"}"#) == "open Calculator")
        #expect(MiniCPMDesktopTools.requestText(from: #"{"query":"打开计算器"}"#) == "打开计算器")
        #expect(MiniCPMDesktopTools.requestText(from: #"{"arguments":"{\"request\":\"open Calculator\"}"}"#) == "open Calculator")
        #expect(MiniCPMDesktopTools.declarations.first?.name == "perform_desktop_request")
        #expect(MiniCPMDesktopTools.isDesktopTool("run_desktop_action"))
    }

    @Test func desktopToolCallIsAddressedAndNotSetAside() {
        let words = "the weather today"
        let overheard = Transcript(
            id: UUID(), text: words, isFinal: true, locale: "en-US",
            startedAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
            providerID: MiniCPMDesktopTools.providerID
        )
        #expect(overheard.origin == .openMicrophone)
        let ignored = FastPathEngine().evaluate(
            transcript: overheard, sessionOpen: true, snapshot: nil, lastActionLine: nil)
        #expect(ignored.reason == .notAddressed)

        let addressed = MiniCPMDesktopTools.addressedTranscript(
            request: words, locale: "en-US", now: Date(timeIntervalSince1970: 0))
        #expect(addressed.origin == .shortcut)
        #expect(addressed.origin != .openMicrophone)
        #expect(addressed.isDeliberate)
        let taken = FastPathEngine().evaluate(
            transcript: addressed, sessionOpen: true, snapshot: nil, lastActionLine: nil)
        #expect(taken.reason != .notAddressed)
        #expect(taken.addressed)
    }

    @Test func apiKeyIsStoredBySecretRefNeverInDefaults() async throws {
        let suite = "Versailles.minicpm.key.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = MiniCPMRealtimeSettings()
        settings.enabled = true
        settings.save(to: defaults)
        let store = InMemorySecretStore()
        try await store.setSecret(Secret("fixture-minicpm-key"), for: MiniCPMRealtimeSettings.secretRef)
        #expect(try await store.secret(for: MiniCPMRealtimeSettings.secretRef)?.reveal() == "fixture-minicpm-key")
        let dumped = defaults.dictionaryRepresentation().values.compactMap { $0 as? String }.joined()
        #expect(!dumped.contains("fixture-minicpm-key"))
    }

    @Test func atomicToolsDeclarationsParsingAndSensitiveMenuGuard() {
        let names = MiniCPMDesktopTools.declarations.map(\.name)
        #expect(names == [
            "perform_desktop_request",
            "read_selected_text",
            "insert_text_at_cursor",
            "press_front_app_menu",
            "annotate_screen",
        ])

        #expect(MiniCPMDesktopTools.insertText(from: #"{"text":"  第一行\n第二行  "}"#) == "  第一行\n第二行  ")
        #expect(MiniCPMDesktopTools.insertText(from: #"{"text":"   "}"#) == nil)
        #expect(MiniCPMDesktopTools.menuTitles(from: #"{"title":"新建","titles":["新建","New"]}"#) == ["新建", "New"])

        let insertCall = MiniCPMToolCall(id: "c1", name: "insert_text_at_cursor", argumentsJSON: #"{"text":"你好"}"#)
        let requestCall = MiniCPMToolCall(id: "c2", name: "perform_desktop_request", argumentsJSON: #"{"request":"你好"}"#)
        #expect(MiniCPMDesktopTools.deduplicationKey(for: insertCall) != MiniCPMDesktopTools.deduplicationKey(for: requestCall))

        for sensitive in ["删除", "移到废纸篓", "清倒废纸篓…", "立即付款", "购买专业版", "拷贝密码", "退出登录", "Delete Note", "Move to Trash", "Empty Trash...", "Checkout", "Sign Out"] {
            #expect(MiniCPMDesktopTools.isSensitiveMenuTitle(sensitive), "Expected sensitive: \(sensitive)")
        }
        for safe in ["新建", "保存", "导出为 PDF…", "进入全屏", "关闭标签页", "查找", "Save", "New Tab", "Enter Full Screen"] {
            #expect(!MiniCPMDesktopTools.isSensitiveMenuTitle(safe), "Expected safe: \(safe)")
        }
    }

    @Test func atomicToolExecutorRoutesAndBlocksSensitiveMenus() async {
        final class Counter: @unchecked Sendable {
            var pressed = false
            var inserted: String?
        }
        let counter = Counter()
        let executor = MiniCPMDesktopToolExecutor(
            atomic: .init(
                readSelectedText: { MiniCPMDesktopTools.encodeJSON(["status": "done", "text": "原文"]) },
                insertTextAtCursor: { text in
                    counter.inserted = text
                    return MiniCPMDesktopTools.encodeJSON(["status": "done", "inserted": true])
                },
                listFrontAppMenus: { MiniCPMDesktopTools.encodeJSON(["status": "done", "menus": [["menu": "文件", "items": ["新建", "保存"]]]]) },
                pressFrontAppMenu: { _ in
                    counter.pressed = true
                    return MiniCPMDesktopTools.encodeJSON(["status": "done"])
                }
            ),
            runRequest: { _ in MiniCPMDesktopTools.encodeJSON(["status": "done"]) }
        )

        let selected = await executor.execute(MiniCPMToolCall(id: "t1", name: "read_selected_text", argumentsJSON: "{}"))
        #expect(selected.contains("原文"))

        let inserted = await executor.execute(MiniCPMToolCall(id: "t2", name: "insert_text_at_cursor", argumentsJSON: #"{"text":"润色后的内容"}"#))
        #expect(inserted.contains(#""status":"done""#))
        #expect(counter.inserted == "润色后的内容")

        let menus = await executor.execute(MiniCPMToolCall(id: "t3", name: "list_front_app_menus", argumentsJSON: "{}"))
        #expect(menus.contains("新建"))

        let blocked = await executor.execute(MiniCPMToolCall(id: "t4", name: "press_front_app_menu", argumentsJSON: #"{"title":"移到废纸篓"}"#))
        #expect(blocked.contains(#""status":"blocked""#))
        #expect(!counter.pressed)

        let safePress = await executor.execute(MiniCPMToolCall(id: "t5", name: "press_front_app_menu", argumentsJSON: #"{"title":"保存"}"#))
        #expect(safePress.contains(#""status":"done""#))
        #expect(counter.pressed)

        // 复审安全硬约束：任何带 errorMessage 的工具调用（即便参数合法）均零执行、仅返回脱敏错误。
        let blockedWithError = await executor.execute(MiniCPMToolCall(
            id: "t6", name: "perform_desktop_request",
            argumentsJSON: #"{"request":"打开WPS"}"#, errorMessage: "minor_warning"
        ))
        #expect(blockedWithError.contains(#""status":"error""#))
        #expect(blockedWithError.contains("tool_call_parse_error"))

        let unrecoverable = await executor.execute(MiniCPMToolCall(
            id: "t7", name: "", argumentsJSON: "{}", errorMessage: "parse_error"
        ))
        #expect(unrecoverable.contains(#""status":"error""#))
        #expect(unrecoverable.contains("tool_call_parse_error"))
    }

    @Test func pageReadRoutingComplexThinkingAndWorkingMemory() async throws {
        #expect(MiniCPMDesktopTools.readScope(from: #"{"scope":"page"}"#) == "page")
        #expect(MiniCPMDesktopTools.readScope(from: #"{"scope":"https://www.aqara.cn"}"#) == "https://www.aqara.cn")
        #expect(MiniCPMDesktopTools.readScope(from: #"{}"#) == "selection")

        let executor = MiniCPMDesktopToolExecutor(
            atomic: .init(
                readSelectedText: { #"{"status":"done","text":"选中内容"}"# },
                readPageContent: { scope in #"{"status":"done","scope":"\#(scope)","text":"Aqara 智能门锁 D200i"}"# }
            ),
            runRequest: { _ in #"{"status":"done"}"# }
        )
        let sel = await executor.execute(MiniCPMToolCall(id: "r1", name: "read_selected_text", argumentsJSON: #"{"scope":"selection"}"#))
        #expect(sel.contains("选中内容"))
        let page = await executor.execute(MiniCPMToolCall(id: "r2", name: "read_selected_text", argumentsJSON: #"{"scope":"page"}"#))
        #expect(page.contains("Aqara 智能门锁 D200i"))
        let url = await executor.execute(MiniCPMToolCall(id: "r3", name: "read_selected_text", argumentsJSON: #"{"scope":"https://www.aqara.cn"}"#))
        #expect(url.contains("https://www.aqara.cn"))
        let browser = await executor.execute(MiniCPMToolCall(id: "r4", name: "read_selected_text", argumentsJSON: #"{"scope":"browser"}"#))
        #expect(browser.contains("\"scope\":\"browser\""))
        let scrollRead = await executor.execute(MiniCPMToolCall(id: "r5", name: "read_selected_text", argumentsJSON: #"{"scope":"scroll_read"}"#))
        #expect(scrollRead.contains("\"scope\":\"scroll_read\""))

        // 复杂多步整理任务开启深度思考；简单单步命令保持关闭思考。
        #expect(PlannerPromptBuilder.isComplexMultiStepRequest("打开谷歌浏览器打开Aqara官网去产品列表看一下都有什么产品整理好放到我的备忘录里"))
        #expect(PlannerPromptBuilder.deservesThinking("打开谷歌浏览器打开Aqara官网去产品列表看一下都有什么产品整理好放到我的备忘录里"))
        #expect(!PlannerPromptBuilder.isComplexMultiStepRequest("打开WPS"))
        #expect(!PlannerPromptBuilder.isComplexMultiStepRequest("返回桌面"))

        // 工作记忆摘录排除密码框和密码管理器。
        let chrome = AppRef(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 100)
        let safeSnap = AccessibilitySnapshot(
            app: chrome,
            windowTitle: "Aqara 产品中心",
            elements: [
                ScreenElement(id: ElementID(rawValue: "e1"), role: .staticText, rawRole: "AXStaticText", title: "智能门锁 D200i", label: nil, value: nil, frame: nil, isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome),
                ScreenElement(id: ElementID(rawValue: "e2"), role: .textField, rawRole: "AXTextField", subrole: "AXSecureTextField", title: "密码", label: nil, value: "secret123", frame: nil, isEnabled: true, isFocused: false, isSelected: false, actions: [], depth: 1, app: chrome),
            ],
            capturedAt: Date(), truncated: false, focusedElement: nil
        )
        let excerpt = SessionCoordinator.extractScreenMemoryExcerpt(from: safeSnap) ?? ""
        #expect(excerpt.contains("Aqara 产品中心"))
        #expect(excerpt.contains("智能门锁 D200i"))
        #expect(!excerpt.contains("secret123"))

        let pm = AppRef(bundleID: "com.1password.1password", name: "1Password", pid: 200)
        let pmSnap = AccessibilitySnapshot(app: pm, windowTitle: "Vault", elements: safeSnap.elements, capturedAt: Date(), truncated: false, focusedElement: nil)
        #expect(SessionCoordinator.extractScreenMemoryExcerpt(from: pmSnap) == nil)

        // Notes 删除指引与 AXCustomAction 清洗。
        #expect(PlannerPromptBuilder.cleanActionName("Name:删除\nTarget:0x60000123\nSelector:deleteNotes:") == "删除")
        #expect(PlannerPromptBuilder.cleanActionName("AXPress") == "AXPress")
        let notesApp = AppRef(bundleID: "com.apple.Notes", name: "备忘录", pid: 300)
        #expect(PlannerPromptBuilder.notesDeleteHint(app: notesApp, requestText: "删除这条备忘录")?.contains("element-action") == true)
        let finderApp = AppRef(bundleID: "com.apple.finder", name: "访达", pid: 400)
        #expect(PlannerPromptBuilder.notesDeleteHint(app: finderApp, requestText: "把桌面右边三个文件拖到回收站")?.contains("cmd+delete") == true)
        #expect(PlannerPromptBuilder.notesDeleteHint(app: chrome, requestText: "删除这条备忘录") == nil)

        // 校验思考档位：简单首轮保持关闭思考，后续重规划轮次/删除/复杂任务显式提升为 low 或 medium。
        let builder = PlannerPromptBuilder()
        let simpleReq = builder.makeRequest(
            transcript: MiniCPMDesktopTools.addressedTranscript(request: "点一下登录", locale: "zh-CN"),
            snapshot: safeSnap, canTurnThinkingOff: true
        )
        #expect(simpleReq.thinking == .off)
        #expect(simpleReq.reasoningEffort == nil)

        let complexReq = builder.makeRequest(
            transcript: MiniCPMDesktopTools.addressedTranscript(request: "打开谷歌浏览器打开Aqara官网整理产品列表放到备忘录", locale: "zh-CN"),
            snapshot: safeSnap, canTurnThinkingOff: true
        )
        #expect(complexReq.thinking == nil)
        // 统一采用低延迟 low 档思考，避免 gemini-3.6-flash 在 medium 档触发首字超时降级盲点。
        #expect(complexReq.reasoningEffort == "low")

        let retryReq = builder.makeRequest(
            transcript: MiniCPMDesktopTools.addressedTranscript(request: "点一下按钮", locale: "zh-CN"),
            snapshot: safeSnap, note: "previous step did not change screen", canTurnThinkingOff: true
        )
        #expect(retryReq.thinking == nil)
        #expect(retryReq.reasoningEffort == "low")

        // 持续直到目标完成/游戏循环识别、思考档位与重复按键放行（画面仍变化时放行，画面卡死时仍拦截）。
        #expect(PlannerPromptBuilder.isContinuousUntilGoalRequest("帮我一直玩2048直到游戏结束"))
        #expect(PlannerPromptBuilder.isContinuousUntilGoalRequest("play 2048 until game over"))
        #expect(!PlannerPromptBuilder.isContinuousUntilGoalRequest("打开谷歌浏览器"))
        #expect(PlannerPromptBuilder.deservesThinking("帮我一直玩2048直到游戏结束"))

        let down = try #require(Action(line: "press down"))
        let changingWorked = [0, 1, 2].map {
            RepeatedStepGuard.Worked(action: down, scene: StepScene(), changedScreen: true, round: $0)
        }
        #expect(!RepeatedStepGuard.onlyRepeatsAKey(changingWorked, round: 2, request: "帮我一直玩2048直到游戏结束"))

        let stuckWorked = [0, 1, 2].map {
            RepeatedStepGuard.Worked(action: down, scene: StepScene(), changedScreen: false, round: $0)
        }
        #expect(RepeatedStepGuard.onlyRepeatsAKey(stuckWorked, round: 2, request: "帮我一直玩2048直到游戏结束"))
    }
}
