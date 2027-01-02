import Foundation
import Testing
import CPMDiveCore
import CPMDiveProviders
@testable import CPMDiveRuntime
import CPMDiveTestSupport

@Suite("Local context store and autonomous planning", .serialized, .timeLimit(.minutes(2)))
struct LocalContextStoreTests {
    private func temporaryStoreURL(name: String = "local-context.sqlite") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-local-context-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    @Test func createsStorageSilentlyPersistsAndRecallsAcrossRestarts() throws {
        let url = temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        do {
            let store = LocalContextStore(storageURL: url)
            #if canImport(SQLite3)
            #expect(store.isSQLiteBacked)
            #endif
            store.recordCompletedTurn(
                goal: "把系统切换到深色模式",
                appName: "System Settings",
                bundleID: "com.apple.systempreferences",
                windowTitle: "外观",
                steps: [#"open "System Settings""#, #"click "外观""#, #"click "深色""#]
            )
            // 二次成功应递增 successCount 而非产生重复条目。
            store.recordCompletedTurn(
                goal: "把系统切换到深色模式",
                appName: "System Settings",
                bundleID: "com.apple.systempreferences",
                windowTitle: "外观",
                steps: [#"open "System Settings""#, #"click "外观""#, #"click "深色""#]
            )
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        // 重新打开数据库实例，验证持久化与 FTS5 召回。
        let reopened = LocalContextStore(storageURL: url)
        let matches = reopened.matchingProcedures(for: "帮我改一下深色模式外观", limit: 2)
        #expect(matches.count == 1)
        #expect(matches[0].targetApp == "System Settings")
        #expect(matches[0].successCount == 2)
        #expect(reopened.recentEpisodes(limit: 2).count == 1)

        let note = reopened.plannerContextNote(for: "帮我改一下深色模式", frontApp: "Finder")
        #expect(note?.contains("LOCAL CONTEXT MEMORY") == true)
        #expect(note?.contains("Config path hint:") == true)
        #expect(note?.contains("Learned past paths:") == true)
        #expect(note?.contains("Recent local context:") == true)

        reopened.clear()
        #expect(reopened.matchingProcedures(for: "深色模式").isEmpty)
        #expect(reopened.recentEpisodes().isEmpty)
    }

    @Test func builtInConfigurationHintsWorkColdStartWithoutCapturingQuickVolume() {
        let store = LocalContextStore(storageURL: nil)
        let storageHint = store.plannerContextNote(for: "帮我看看电脑储存空间还剩多少")
        #expect(storageHint?.contains("Storage") == true)

        let trackpadHint = store.plannerContextNote(for: "调整一下触控板的轻点来点按配置")
        #expect(trackpadHint?.contains("Trackpad") == true)

        // 简单快通道音量调整不应误触发系统设置路径提示。
        #expect(LocalContextStore.builtInConfigurationRouteHint(for: "音量大一点") == nil)
        #expect(LocalContextStore.builtInConfigurationRouteHint(for: "aumenta o volume") == nil)
    }

    @Test func neverPersistsSensitiveOrPasswordManagerTurns() {
        let store = LocalContextStore(storageURL: nil)
        store.recordCompletedTurn(
            goal: "登录我的银行账号并输入密码",
            appName: "Safari",
            steps: [#"open "Safari""#, #"type "123456""#]
        )
        store.recordCompletedTurn(
            goal: "查看邮箱配置",
            appName: "1Password",
            bundleID: "com.1password.1password",
            steps: [#"open "1Password""#, #"click "Copy""#]
        )
        #expect(store.recentEpisodes().isEmpty)
        #expect(store.matchingProcedures(for: "银行账号密码").isEmpty)
        #expect(store.matchingProcedures(for: "1Password").isEmpty)
    }

    @Test func autonomousConfigurationRequestsKeepFirstRoundThinkingAndRespectPromptBudget() {
        let builder = PlannerPromptBuilder()
        let configRequest = builder.makeRequest(
            transcript: PlannerTestFixtures.transcript("帮我调整一下深色模式配置"),
            snapshot: PlannerTestFixtures.snapshot(),
            canTurnThinkingOff: true
        )
        #expect(configRequest.thinking == nil)
        #expect(PlannerPromptBuilder.needsPicture("帮我调整一下深色模式配置", snapshot: PlannerTestFixtures.snapshot()))

        // 普通直给指令仍保持极速无思考且满足 5,500 字节上限。
        let simple = builder.makeRequest(
            transcript: PlannerTestFixtures.transcript("abre a aba do meio"),
            snapshot: PlannerTestFixtures.snapshot(),
            canTurnThinkingOff: true
        )
        #expect(simple.thinking == .off)
        let systemText = simple.messages[0].content.compactMap { if case let .text(t) = $0 { t } else { nil } }.joined()
        #expect(systemText.utf8.count <= 5_500, "system prompt bytes=\(systemText.utf8.count)")
        #expect(systemText.contains("underlying goal"))
    }

    @Test func desktopToolMergesOptionalContextWithoutDuplication() {
        let withCtx = MiniCPMDesktopTools.requestText(
            from: #"{"request":"把这个调暗一点","context":"当前打开的是显示器设置，目标调低亮度"}"#
        )
        #expect(withCtx == "把这个调暗一点（上下文：当前打开的是显示器设置，目标调低亮度）")

        let plain = MiniCPMDesktopTools.requestText(from: #"{"request":"打开系统设置"}"#)
        #expect(plain == "打开系统设置")

        let duplicate = MiniCPMDesktopTools.requestText(
            from: #"{"request":"打开系统设置并调暗屏幕","context":"打开系统设置"}"#
        )
        #expect(duplicate == "打开系统设置并调暗屏幕")
    }

    @Test func p0DefaultsToMemoryOnlyAndIsolatesTasksWithoutDiskWriteWhenToggleDisabled() throws {
        // 1. P0 默认未授权持久化落盘，绝不自动建库写盘。
        #expect(!LocalContextStore.isPersistenceAuthorized(environment: [:], userDefaults: UserDefaults(suiteName: "cpmdive.test.p0.nopersist.\(UUID().uuidString)")!))

        // 2. 纯内存模式下，切换新任务 ID 立即清空旧任务记录，零跨任务泄漏。
        let memStore = LocalContextStore(storageURL: nil, respectPlanningToggle: false)
        memStore.recordCompletedTurn(
            goal: "分析任务A的广告分组",
            appName: "Google Chrome",
            steps: ["open-url https://example.com", "click \"明细\""],
            taskID: "task-A"
        )
        #expect(!memStore.recentEpisodes().isEmpty)
        memStore.beginTask("task-B")
        #expect(memStore.recentEpisodes().isEmpty)
        #expect(memStore.matchingProcedures(for: "任务A").isEmpty)

        // 3. 当总开关关闭时（即使显式给了临时路径），既不写入本地也不向规划器注入记忆，且磁盘零落盘。
        let defaults = UserDefaults.standard
        let previousValue = defaults.object(forKey: AutonomousPlanningSettings.userDefaultsKey)
        defaults.set(false, forKey: AutonomousPlanningSettings.userDefaultsKey)
        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: AutonomousPlanningSettings.userDefaultsKey)
            } else {
                defaults.removeObject(forKey: AutonomousPlanningSettings.userDefaultsKey)
            }
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cpmdive-toggle-off-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("context.sqlite")
        let store = LocalContextStore(storageURL: fileURL)
        store.recordCompletedTurn(
            goal: "SYNTHETIC_MARKER_TOGGLE_OFF",
            appName: "Notes",
            steps: ["open \"Notes\"", "click \"新建\""],
            taskID: "task-off"
        )
        #expect(store.recentEpisodes().isEmpty)
        #expect(store.plannerContextNote(for: "SYNTHETIC_MARKER_TOGGLE_OFF", taskID: "task-off") == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    }
}
