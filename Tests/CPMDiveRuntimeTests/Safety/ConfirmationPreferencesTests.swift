import Foundation
import Testing
import CPMDiveCore
@testable import CPMDiveRuntime

/// The model behind the confirmation tab of Ajustes, its store, its texts, and the gate
/// reading it at every evaluation.
@Suite("ConfirmationPreferences", .serialized)
struct ConfirmationPreferencesTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "versailles.tests.confirmation.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    // MARK: Model and store

    @Test func defaultAsksOnlyBeforePermanentDeletionAndPasswordsOrInstallers() {
        #expect(ConfirmationPreferences.default.asksBefore == [.deletePermanently, .passwordManagersAndInstallers])
    }

    @Test func missingOrUnreadableValueReadsAsTheDefault() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsConfirmationPreferencesStore(defaults: defaults)
        #expect(store.load() == .default)
        defaults.set("not json", forKey: UserDefaultsConfirmationPreferencesStore.key)
        #expect(store.load() == .default)
        defaults.set(42, forKey: UserDefaultsConfirmationPreferencesStore.key)
        #expect(store.load() == .default)
        defaults.set(#"{"other":[]}"#, forKey: UserDefaultsConfirmationPreferencesStore.key)
        #expect(store.load() == .default)
    }

    @Test func savedPreferencesRoundTripAsJSONUnderTheAgreedKey() throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsConfirmationPreferencesStore(defaults: defaults)
        let chosen = ConfirmationPreferences(asksBefore: [.sendOrPublish, .terminalAndSystemSettings])
        store.save(chosen)
        #expect(UserDefaultsConfirmationPreferencesStore.key == "confirmationPreferences")
        let raw = try #require(defaults.string(forKey: "confirmationPreferences"))
        #expect(raw == #"{"asksBefore":["sendOrPublish","terminalAndSystemSettings"]}"#)
        #expect(store.load() == chosen)
        // Nothing asked is a valid choice, not "unreadable".
        store.save(ConfirmationPreferences(asksBefore: []))
        #expect(store.load().asksBefore.isEmpty)
    }

    @Test func aCategoryWrittenByANewerVersionIsSkippedNotFatal() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(#"{"asksBefore":["payOrBuy","somethingNew"]}"#, forKey: UserDefaultsConfirmationPreferencesStore.key)
        #expect(UserDefaultsConfirmationPreferencesStore(defaults: defaults).load().asksBefore == [.payOrBuy])
    }

    // MARK: Texts

    @Test func everyCategoryHasATitleAndAnExampleInBothLanguages() {
        for locale in OnboardingLocale.allCases {
            #expect(!ConfirmationPreferencesStrings.sectionTitle(locale: locale).isEmpty)
            #expect(!ConfirmationPreferencesStrings.sectionFooter(locale: locale).isEmpty)
            var titles = Set<String>()
            for category in ConfirmationCategory.allCases {
                let title = ConfirmationPreferencesStrings.title(category, locale: locale)
                #expect(!title.isEmpty && title.count <= 40, "\(category) \(locale)")
                #expect(!ConfirmationPreferencesStrings.example(category, locale: locale).isEmpty)
                titles.insert(title)
            }
            #expect(titles.count == ConfirmationCategory.allCases.count)
        }
    }

    // MARK: The gate reads the store at every evaluation

    @Test func aChangeAppliesToTheNextStepWithoutRestarting() async {
        let mail = AppRef(bundleID: "com.apple.mail", name: "Mail", pid: 501)
        let send = ScreenElement(id: ElementID(rawValue: "eSend"), role: .button, rawRole: "AXButton", title: "Enviar",
                                 frame: Rect(x: 0, y: 0, width: 80, height: 30), isEnabled: true, actions: ["AXPress"],
                                 app: mail)
        let store = InMemoryConfirmationPreferencesStore()
        let gate = SafetyStepGate(preferencesStore: store)
        let step = ActionStep(id: UUID(), action: .click(target: .element(send.id), button: .left, count: 1),
                              origin: .planner)
        let context = StepGateContext(
            snapshot: AccessibilitySnapshot(app: mail, windowTitle: "Nova mensagem", elements: [send], capturedAt: Date()),
            focusedApp: mail, screenTextInPrompt: true, sensitiveFlows: [.messaging],
            userRequestText: "responde pra Ana que eu topo"
        )
        guard case .allow = await gate.evaluate(step: step, context: context) else {
            Issue.record("the default does not ask before a send the person asked for")
            return
        }
        store.save(ConfirmationPreferences(asksBefore: [.sendOrPublish]))
        guard case .confirm = await gate.evaluate(step: step, context: context) else {
            Issue.record("after turning sendOrPublish on, the next step asks")
            return
        }
        // The same send, the person did not ask for it: asks whatever the preference.
        store.save(ConfirmationPreferences(asksBefore: []))
        var fromScreen = context
        fromScreen.userRequestText = "resume esse e-mail"
        guard case .confirm = await gate.evaluate(step: step, context: fromScreen) else {
            Issue.record("a send the person did not ask for still asks")
            return
        }
    }

    @Test func theWebPageSignalReachesTheGateAndMakesPersonalDataAsk() async {
        struct WebEnrichment: StepGateContextEnrichmentProvider {
            func enrichment(for step: ActionStep, snapshot: AccessibilitySnapshot?) async -> StepGateContextEnrichment {
                StepGateContextEnrichment(isWebPage: true)   // address unreadable: url stays nil
            }
        }
        let gate = FakeStepGate()
        let step = LoopTestFixtures.step(.press(try! KeyCombo(key: "w", modifiers: [.command])), risk: .medium)
        let coordinator = SessionCoordinator(
            dependencies: SessionCoordinator.Dependencies(
                router: FakeTurnRouter { _, _ in .local(steps: [step]) }, gate: gate, executor: FakeStepExecutor(),
                observer: FakeObserver(), voice: FakeVoiceIO(), overlay: LoopFakeOverlay(), journal: ActionJournal(),
                eventBus: EventBus(), gateContextEnrichmentProvider: WebEnrichment()
            ),
            configuration: SessionCoordinatorConfiguration(interruptedDisplayDuration: .milliseconds(50))
        )
        await coordinator.runTurn(transcript: LoopTestFixtures.transcript("fecha essa aba"))
        _ = await waitUntil(timeout: .seconds(5).ceilingOnCI) { await !gate.evaluatedContexts.isEmpty }
        let context = await gate.evaluatedContexts.first
        #expect(context?.isWebPage == true)
        #expect(context?.url == nil)
        await coordinator.stop()

        // The official gate, same signal, an app outside its own browser list: typed personal data asks.
        let shell = AppRef(bundleID: "com.example.webshell", name: "WebShell", pid: 502)
        let field = ScreenElement(id: ElementID(rawValue: "eF"), role: .textField, rawRole: "AXTextField", label: "Campo",
                                  frame: Rect(x: 0, y: 0, width: 200, height: 30), isEnabled: true, isFocused: true,
                                  app: shell)
        let typing = ActionStep(id: UUID(), action: .typeText(text: "maria.silva@example.com", into: nil), origin: .planner)
        let official = SafetyStepGate(preferencesStore: InMemoryConfirmationPreferencesStore())
        func gateContext(web: Bool) -> StepGateContext {
            StepGateContext(
                snapshot: AccessibilitySnapshot(app: shell, windowTitle: "Página", elements: [field], capturedAt: Date(),
                                                focusedElement: field.id),
                focusedApp: shell, screenTextInPrompt: true, userRequestText: "pesquisa receitas", isWebPage: web)
        }
        guard case .confirm = await official.evaluate(step: typing, context: gateContext(web: true)) else {
            Issue.record("personal data typed on a web page must ask")
            return
        }
        guard case .allow = await official.evaluate(step: typing, context: gateContext(web: false)) else {
            Issue.record("outside a web page the same field is not connected")
            return
        }
    }

    @Test func theCoordinatorHandsThePersonsWordsToTheGate() async {
        let gate = FakeStepGate()
        let step = LoopTestFixtures.step(.press(try! KeyCombo(key: "w", modifiers: [.command])), risk: .medium)
        let router = FakeTurnRouter { _, _ in .local(steps: [step]) }
        let harness = LoopTestHarness(router: router, gate: gate)
        await harness.coordinator.runTurn(transcript: LoopTestFixtures.transcript("fecha essa aba"))
        _ = await waitUntil(timeout: .seconds(5).ceilingOnCI) { await !gate.evaluatedContexts.isEmpty }
        #expect(await gate.evaluatedContexts.first?.userRequestText == "fecha essa aba")
        await harness.coordinator.stop()
    }
}

/// A stored list whose names are all unknown is not "ask about nothing".
@Suite("ConfirmationPreferences unknown names")
struct ConfirmationPreferencesUnknownNamesTests {
    @Test func onlyUnknownNamesReadAsTheDefault() throws {
        let decode = { (json: String) in
            try JSONDecoder().decode(ConfirmationPreferences.self, from: Data(json.utf8))
        }
        #expect(try decode(#"{"asksBefore":["permanentDelete"]}"#) == .default)
        #expect(try decode(#"{"asksBefore":["permanentDelete","sendOrPublish"]}"#).asksBefore == [.sendOrPublish])
        #expect(try decode(#"{"asksBefore":[]}"#).asksBefore.isEmpty)
    }
}

/// Rodada 4: a "sim" or "não" to a confirmation is not a new request; the turn's next steps keep the
/// person's original words.
@Suite("Request text across a voice confirmation")
struct RequestTextAcrossConfirmationTests {
    private func run(reply: String) async -> [String?] {
        let first = LoopTestFixtures.step(.click(target: .element(ElementID(rawValue: "e3")), button: .left, count: 1),
                                          risk: .medium)
        let second = LoopTestFixtures.step(.press(try! KeyCombo(key: "w", modifiers: [.command])), risk: .medium)
        let gate = FakeStepGate { step, _ in
            guard step.id == first.id else { return .allow }
            return .confirm(
                request: ConfirmationRequest(id: UUID(), summary: "Confirmar?", risk: .medium, step: step,
                                             expiresAt: Date().addingTimeInterval(5)),
                voiceConfirmationAllowed: true)
        }
        let router = FakeTurnRouter { _, _ in .local(steps: [first, second]) }
        let harness = LoopTestHarness(router: router, gate: gate, overlay: LoopFakeOverlay(confirmationBehavior: .hang))
        let turn = Task { await harness.coordinator.runTurn(transcript: LoopTestFixtures.transcript("responde a Ana e fecha a aba")) }
        _ = await waitUntil { await harness.coordinator.hasPendingConfirmation }
        var answer = LoopTestFixtures.transcript(reply)
        answer.origin = .shortcut
        await harness.coordinator.handleTranscript(answer)
        await turn.value
        if reply == "sim" { _ = await waitUntil(timeout: .seconds(5).ceilingOnCI) { await gate.evaluatedContexts.count >= 2 } }
        let texts = await gate.evaluatedContexts.map(\.userRequestText)
        await harness.coordinator.stop()
        return texts
    }

    @Test func afterSimTheNextStepKeepsTheOriginalRequest() async {
        let texts = await run(reply: "sim")
        #expect(texts.count == 2)
        #expect(texts.allSatisfy { $0 == "responde a Ana e fecha a aba" }, "\(texts)")
    }

    @Test func afterNaoNoStepIsJudgedWithTheReply() async {
        // A declined step drops the steps that depend on it (política §6.2), so here nothing else reaches the
        // gate; what does is still judged with the person's words, never with "não".
        let texts = await run(reply: "não")
        #expect(!texts.isEmpty)
        #expect(texts.allSatisfy { $0 == "responde a Ana e fecha a aba" }, "\(texts)")
    }
}

@Suite("Streamlined delete-and-payment-only confirmation mode")
struct DeleteAndPaymentOnlyConfirmationTests {
    @Test func allowsOrdinaryClicksKeysAndSettingsWhileConfirmingDeleteAndPayAndBlockingPasswords() async throws {
        let store = InMemoryConfirmationPreferencesStore(.deleteAndPaymentOnly)
        let gate = SafetyStepGate(preferencesStore: store)
        let editor = AppRef(bundleID: "com.anysphere.sand", name: "Cursor", pid: 700)
        let settings = AppRef(bundleID: "com.apple.systempreferences", name: "System Settings", pid: 701)
        let mail = AppRef(bundleID: "com.apple.mail", name: "Mail", pid: 702)
        let shop = AppRef(bundleID: "com.apple.Safari", name: "Safari", pid: 703)

        // Unknown-target point click inside an IDE with screen read contamination runs directly.
        let pointClick = ActionStep(id: UUID(), action: .click(target: .point(Point(x: 120, y: 200)), button: .left, count: 1), origin: .planner)
        let pointDecision = await gate.evaluate(step: pointClick, context: StepGateContext(
            snapshot: AccessibilitySnapshot(app: editor, windowTitle: "Workspace", elements: [], capturedAt: Date()),
            focusedApp: editor, screenTextInPrompt: true, userRequestText: "点一下运行按钮"
        ))
        guard case .allow = pointDecision else {
            Issue.record("expected ordinary point click to be allowed in delete-and-payment-only mode, got \(pointDecision)")
            return
        }

        // System Settings click runs directly.
        let toggle = ScreenElement(id: ElementID(rawValue: "eToggle"), role: .button, rawRole: "AXButton", title: "Wi-Fi",
                                   frame: Rect(x: 0, y: 0, width: 80, height: 30), isEnabled: true, actions: ["AXPress"], app: settings)
        let settingsDecision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .click(target: .element(toggle.id), button: .left, count: 1), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: settings, windowTitle: "Network", elements: [toggle], capturedAt: Date()),
                focusedApp: settings, screenTextInPrompt: true, userRequestText: "打开无线局域网"
            )
        )
        guard case .allow = settingsDecision else {
            Issue.record("expected System Settings click to be allowed, got \(settingsDecision)")
            return
        }

        // Closing a window (Cmd+W) is not deletion and runs directly.
        let closeTab = ActionStep(id: UUID(), action: .press(try KeyCombo(key: "w", modifiers: [.command])), origin: .planner)
        let closeDecision = await gate.evaluate(step: closeTab, context: StepGateContext(
            snapshot: AccessibilitySnapshot(app: editor, windowTitle: "Workspace", elements: [], capturedAt: Date()),
            focusedApp: editor, screenTextInPrompt: true, userRequestText: "关闭当前标签页"
        ))
        guard case .allow = closeDecision else {
            Issue.record("expected Cmd+W to be allowed, got \(closeDecision)")
            return
        }

        // Deletion still asks for confirmation.
        let deleteButton = ScreenElement(id: ElementID(rawValue: "eDel"), role: .button, rawRole: "AXButton", title: "Delete",
                                         frame: Rect(x: 0, y: 0, width: 80, height: 30), isEnabled: true, actions: ["AXPress"], app: mail)
        let deleteDecision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .click(target: .element(deleteButton.id), button: .left, count: 1), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: mail, windowTitle: "Inbox", elements: [deleteButton], capturedAt: Date()),
                focusedApp: mail, screenTextInPrompt: true, userRequestText: "删除这封邮件"
            )
        )
        guard case .confirm = deleteDecision else {
            Issue.record("expected deletion to require confirmation, got \(deleteDecision)")
            return
        }

        // Payment still asks for confirmation.
        let payButton = ScreenElement(id: ElementID(rawValue: "ePay"), role: .button, rawRole: "AXButton", title: "Pay Now",
                                      frame: Rect(x: 0, y: 0, width: 100, height: 32), isEnabled: true, actions: ["AXPress"], app: shop)
        let payDecision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .click(target: .element(payButton.id), button: .left, count: 1), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: shop, windowTitle: "Checkout", elements: [payButton], capturedAt: Date()),
                focusedApp: shop, screenTextInPrompt: true, sensitiveFlows: [.checkout], userRequestText: "付款"
            )
        )
        guard case .confirm = payDecision else {
            Issue.record("expected payment to require confirmation, got \(payDecision)")
            return
        }

        // Password field stays hard-blocked.
        let password = ScreenElement(id: ElementID(rawValue: "ePwd"), role: .textField, rawRole: "AXTextField",
                                     subrole: "AXSecureTextField", label: "Password",
                                     frame: Rect(x: 0, y: 0, width: 200, height: 30),
                                     isEnabled: true, isFocused: true, app: shop)
        let pwdDecision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .typeText(text: "hunter2", into: nil), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: shop, windowTitle: "Login", elements: [password], capturedAt: Date(), focusedElement: password.id),
                focusedApp: shop, screenTextInPrompt: true, userRequestText: "输入密码"
            )
        )
        guard case .block = pwdDecision else {
            Issue.record("expected password field to stay blocked, got \(pwdDecision)")
            return
        }
    }

    @Test func chineseIntentAllowsRequestedSendInStandardMode() async {
        let store = InMemoryConfirmationPreferencesStore(.init(asksBefore: []))
        let gate = SafetyStepGate(preferencesStore: store)
        let mail = AppRef(bundleID: "com.apple.mail", name: "Mail", pid: 710)
        let send = ScreenElement(id: ElementID(rawValue: "eSendCN"), role: .button, rawRole: "AXButton", title: "Send",
                                 frame: Rect(x: 0, y: 0, width: 80, height: 30), isEnabled: true, actions: ["AXPress"], app: mail)
        let decision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .click(target: .element(send.id), button: .left, count: 1), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: mail, windowTitle: "New Message", elements: [send], capturedAt: Date()),
                focusedApp: mail, screenTextInPrompt: true, sensitiveFlows: [.messaging], userRequestText: "帮我发送这封邮件"
            )
        )
        guard case .allow = decision else {
            Issue.record("expected Chinese send intent to be recognized, got \(decision)")
            return
        }
    }

    @Test func chineseButtonLabelsTriggerPaymentAndDeleteConfirmationAndChineseSmallTalkClockWakeWork() async {
        let store = InMemoryConfirmationPreferencesStore(.deleteAndPaymentOnly)
        let gate = SafetyStepGate(preferencesStore: store)
        let app = AppRef(bundleID: "com.example.shop", name: "Shop", pid: 720)
        let payBtn = ScreenElement(id: ElementID(rawValue: "ePayCN"), role: .button, rawRole: "AXButton", title: "立即付款",
                                   frame: Rect(x: 0, y: 0, width: 100, height: 32), isEnabled: true, actions: ["AXPress"], app: app)
        let payDecision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .click(target: .element(payBtn.id), button: .left, count: 1), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: app, windowTitle: "订单", elements: [payBtn], capturedAt: Date()),
                focusedApp: app, screenTextInPrompt: true, userRequestText: "立即付款"
            )
        )
        guard case .confirm = payDecision else {
            Issue.record("expected Chinese payment button '立即付款' to require confirmation, got \(payDecision)")
            return
        }

        let delBtn = ScreenElement(id: ElementID(rawValue: "eDelCN"), role: .button, rawRole: "AXButton", title: "永久删除",
                                   frame: Rect(x: 0, y: 0, width: 100, height: 32), isEnabled: true, actions: ["AXPress"], app: app)
        let delDecision = await gate.evaluate(
            step: ActionStep(id: UUID(), action: .click(target: .element(delBtn.id), button: .left, count: 1), origin: .planner),
            context: StepGateContext(
                snapshot: AccessibilitySnapshot(app: app, windowTitle: "管理", elements: [delBtn], capturedAt: Date()),
                focusedApp: app, screenTextInPrompt: true, userRequestText: "永久删除"
            )
        )
        guard case .confirm = delDecision else {
            Issue.record("expected Chinese permanent delete button '永久删除' to require confirmation, got \(delDecision)")
            return
        }

        // Chinese wake phrases with >= 2 CJK characters are accepted.
        #expect(WakeSettings.problem(with: "凡尔赛") == nil)
        #expect(WakeSettings.problem(with: "小凡") == nil)
        #expect(WakeSettings.suggestedPhrases(preferredLanguages: ["zh-Hans-CN"]).contains("你好 Versailles"))

        // Chinese small talk & clock questions work locally.
        let talk = SmallTalk.read("你好")
        #expect(talk?.chinese == true)
        #expect(talk?.reply(0).contains("你好") == true)
        let clock = SpokenClock(preferredLanguages: { ["zh-Hans-CN"] })
        let dateReply = await clock.answer("今天几号", locale: "zh-CN")
        #expect(dateReply?.contains("年") == true && dateReply?.contains("月") == true)
    }
}
