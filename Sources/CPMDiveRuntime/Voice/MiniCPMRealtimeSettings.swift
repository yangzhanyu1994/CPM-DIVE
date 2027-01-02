import Foundation
import CPMDiveCore
import CPMDiveProviders

/// 全双工三项增量能力的独立回退开关（D4 回退与复审要求：提前操作默认关闭，仅保留为显式联调开关）。
public struct MiniCPMDuplexFeatureFlags: Hashable, Codable, Sendable {
    public var earlyPrepareEnabled: Bool
    public var proactiveFeedbackEnabled: Bool
    public var taskControlEnabled: Bool

    public init(
        earlyPrepareEnabled: Bool = false,
        proactiveFeedbackEnabled: Bool = true,
        taskControlEnabled: Bool = true
    ) {
        self.earlyPrepareEnabled = earlyPrepareEnabled
        self.proactiveFeedbackEnabled = proactiveFeedbackEnabled
        self.taskControlEnabled = taskControlEnabled
    }

    /// 生产与默认安装推荐配置：默认关闭提前准备，保留任务控制与主动反馈。
    public static let defaultProduction = MiniCPMDuplexFeatureFlags(
        earlyPrepareEnabled: false,
        proactiveFeedbackEnabled: true,
        taskControlEnabled: true
    )

    public static let allEnabled = MiniCPMDuplexFeatureFlags(
        earlyPrepareEnabled: true,
        proactiveFeedbackEnabled: true,
        taskControlEnabled: true
    )

    public static let allDisabled = MiniCPMDuplexFeatureFlags(
        earlyPrepareEnabled: false,
        proactiveFeedbackEnabled: false,
        taskControlEnabled: false
    )
}

/// Persisted MiniCPM-o 5.5 full-duplex settings. The API key lives in the secret store,
/// never in this value.
public struct MiniCPMRealtimeSettings: Hashable, Sendable {
    public static let enabledKey = "Versailles.minicpmRealtime.enabled"
    public static let modeKey = "Versailles.minicpmRealtime.mode"
    public static let endpointKey = "Versailles.minicpmRealtime.endpoint"
    public static let maxSliceNumsKey = "Versailles.minicpmRealtime.maxSliceNums"
    public static let generateAudioKey = "Versailles.minicpmRealtime.generateAudio"
    public static let shortcutKey = "Versailles.minicpmRealtime.shortcut"
    public static let idleHangupSecondsKey = "Versailles.minicpmRealtime.idleHangupSeconds"
    public static let earlyPrepareEnabledKey = "Versailles.minicpmRealtime.earlyPrepareEnabled"
    public static let proactiveFeedbackEnabledKey = "Versailles.minicpmRealtime.proactiveFeedbackEnabled"
    public static let taskControlEnabledKey = "Versailles.minicpmRealtime.taskControlEnabled"
    public static let diagnosticKey = "Versailles.minicpmRealtime.diagnostic"
    public static let secretRef = SecretRef(name: "provider.minicpm-realtime.apiKey")

    /// 实时对话默认独立快捷键（与主单次唤醒快捷键 `Option+Space` 分离，互不冲突）。
    public static let defaultShortcut = "Option+Shift+Space"
    /// 实时对话默认无语音输入自动挂断时长（秒）。
    public static let defaultIdleHangupSeconds = 60
    public static let idleHangupSecondsRange: ClosedRange<Int> = 15...600

    public var enabled: Bool
    public var mode: MiniCPMRealtimeMode
    public var endpoint: String
    public var maxSliceNums: Int
    public var generateAudio: Bool
    /// 实时对话专用全局快捷键（独立于主单次唤醒快捷键）。
    public var shortcut: String
    /// 实时对话连续无语音输入自动挂断秒数（默认 60 秒）。
    public var idleHangupSeconds: Int
    /// 全双工能力独立开关（提前操作、主动反馈、任务控制）。
    public var duplexFlags: MiniCPMDuplexFeatureFlags

    public init(
        enabled: Bool = false,
        mode: MiniCPMRealtimeMode = .omni,
        endpoint: String = MiniCPMRealtimeProtocol.officialEndpoint,
        maxSliceNums: Int = MiniCPMRealtimeProtocol.defaultMaxSliceNums,
        generateAudio: Bool = true,
        shortcut: String = MiniCPMRealtimeSettings.defaultShortcut,
        idleHangupSeconds: Int = MiniCPMRealtimeSettings.defaultIdleHangupSeconds,
        duplexFlags: MiniCPMDuplexFeatureFlags = .defaultProduction
    ) {
        self.enabled = enabled
        self.mode = mode
        self.endpoint = endpoint
        self.maxSliceNums = min(4, max(1, maxSliceNums))
        self.generateAudio = generateAudio
        let trimmedShortcut = shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
        self.shortcut = trimmedShortcut.isEmpty ? Self.defaultShortcut : trimmedShortcut
        self.idleHangupSeconds = min(Self.idleHangupSecondsRange.upperBound, max(Self.idleHangupSecondsRange.lowerBound, idleHangupSeconds))
        self.duplexFlags = duplexFlags
    }

    public static func load(from defaults: UserDefaults = .standard) -> MiniCPMRealtimeSettings {
        let enabled = defaults.object(forKey: enabledKey) as? Bool ?? false
        let mode = MiniCPMRealtimeMode(rawValue: defaults.string(forKey: modeKey) ?? "") ?? .omni
        let endpoint = defaults.string(forKey: endpointKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let slices = defaults.object(forKey: maxSliceNumsKey) as? Int ?? MiniCPMRealtimeProtocol.defaultMaxSliceNums
        let generateAudio = defaults.object(forKey: generateAudioKey) as? Bool ?? true
        let shortcut = defaults.string(forKey: shortcutKey) ?? defaultShortcut
        let idleHangupSeconds = defaults.object(forKey: idleHangupSecondsKey) as? Int ?? defaultIdleHangupSeconds
        let duplexFlags = MiniCPMDuplexFeatureFlags(
            earlyPrepareEnabled: defaults.object(forKey: earlyPrepareEnabledKey) as? Bool ?? false,
            proactiveFeedbackEnabled: defaults.object(forKey: proactiveFeedbackEnabledKey) as? Bool ?? true,
            taskControlEnabled: defaults.object(forKey: taskControlEnabledKey) as? Bool ?? true
        )
        return MiniCPMRealtimeSettings(
            enabled: enabled,
            mode: mode,
            endpoint: (endpoint?.isEmpty == false) ? endpoint! : MiniCPMRealtimeProtocol.officialEndpoint,
            maxSliceNums: slices,
            generateAudio: generateAudio,
            shortcut: shortcut,
            idleHangupSeconds: idleHangupSeconds,
            duplexFlags: duplexFlags
        )
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Self.enabledKey)
        defaults.set(mode.rawValue, forKey: Self.modeKey)
        defaults.set(endpoint, forKey: Self.endpointKey)
        defaults.set(maxSliceNums, forKey: Self.maxSliceNumsKey)
        defaults.set(generateAudio, forKey: Self.generateAudioKey)
        defaults.set(shortcut, forKey: Self.shortcutKey)
        defaults.set(idleHangupSeconds, forKey: Self.idleHangupSecondsKey)
        defaults.set(duplexFlags.earlyPrepareEnabled, forKey: Self.earlyPrepareEnabledKey)
        defaults.set(duplexFlags.proactiveFeedbackEnabled, forKey: Self.proactiveFeedbackEnabledKey)
        defaults.set(duplexFlags.taskControlEnabled, forKey: Self.taskControlEnabledKey)
    }

    public static func loadDiagnostic(from defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: diagnosticKey) ?? ""
    }

    public static func saveDiagnostic(_ value: String, to defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: diagnosticKey)
    }

    /// Validates the endpoint without contacting the network.
    public func validatedEndpoint() throws -> URL {
        try MiniCPMRealtimeProtocol.websocketURL(endpoint: endpoint, mode: mode)
    }
}

/// Whether a local TTS engine may speak a reply. MiniCPM already generated audio
/// when `generateAudio` is true, so a second voice must stay silent.
public enum MiniCPMSpeechPolicy: Sendable {
    public static func localTTSAllowed(generateAudio: Bool) -> Bool {
        !generateAudio
    }

    public static func sessionSilentMode(existingSilent: Bool, generateAudio: Bool) -> Bool {
        existingSilent || generateAudio
    }
}

/// 白名单提前准备请求（D1）：仅允许独立成立、可撤回的准备动作与单个可核实目标。
public struct MiniCPMPrepareDesktopRequest: Hashable, Codable, Sendable {
    public enum Action: String, Hashable, Codable, Sendable {
        case openApp = "open_app"
    }

    public var action: Action
    public var target: String

    public init(action: Action, target: String) {
        self.action = action
        self.target = target
    }
}

/// D2 新增任务控制请求：绑定任务号、目标版本与明确控制动作。
public struct MiniCPMTaskControlRequest: Hashable, Codable, Sendable {
    public enum Action: String, Hashable, Codable, Sendable {
        case pause
        case resume
        case cancel
        case amend
        case appendConstraint = "append_constraint"
        case muteSpeech = "mute_speech"
    }

    public var action: Action
    public var taskID: String?
    public var expectedRevision: Int?
    public var detail: String?

    public init(
        action: Action,
        taskID: String? = nil,
        expectedRevision: Int? = nil,
        detail: String? = nil
    ) {
        self.action = action
        self.taskID = taskID
        self.expectedRevision = expectedRevision
        self.detail = detail
    }
}

/// 提供给 MiniCPM-o 5.5 的桌面工具声明与参数解析；模型本身不直接执行系统动作。
public enum MiniCPMDesktopTools: Sendable {
    public static let performDesktopRequest = "perform_desktop_request"
    /// 线上 MiniCPM-o 5.5 会话偶尔会发出该别名，统一视为桌面请求兜底工具。
    public static let runDesktopAction = "run_desktop_action"
    /// D1 新增白名单提前准备工具：只接受明确可撤回准备动作（如打开用户点名的本地应用）。
    public static let prepareDesktop = "prepare_desktop"
    /// D2 新增任务控制工具：置于普通桌面工具队列之前优先调度（暂停/恢复/取消/改口/追加约束/仅停播报）。
    public static let controlTask = "control_task"
    /// D2 新增只读任务状态快照工具：绝不触发重跑，可与执行中任务并发回答进度。
    public static let getTaskStatus = "get_task_status"
    public static let readSelectedText = "read_selected_text"
    public static let insertTextAtCursor = "insert_text_at_cursor"
    public static let listFrontAppMenus = "list_front_app_menus"
    public static let pressFrontAppMenu = "press_front_app_menu"
    /// 屏幕视觉指引标注工具：只绘制高亮框/红圈和指引文案，不点击不输入。
    public static let annotateScreen = "annotate_screen"
    public static let providerID = "minicpm-o-5.5"

    public static var declarations: [MiniCPMToolDeclaration] {
        [
            MiniCPMToolDeclaration(
                name: performDesktopRequest,
                description: "Carry out any desktop goal, read-only data investigation, or authorized action on this Mac via CPM DIVE. Preserve the user's full objective, target metric, and all negative constraints (such as 'do not change budget' or 'do not order') verbatim in request; never shorten away constraints or expand permissions. Optionally pass live-screen context in context, and task_id only when resuming a paused in_progress task.",
                parametersJSON: #"{"type":"object","properties":{"request":{"type":"string","description":"User's full goal and constraints in their language (keep continuous-scroll keywords and all restrictions verbatim)."},"context":{"type":"string","description":"Optional brief context from the live screen or prior turn clarifying what target/setting/outcome the user means."},"task_id":{"type":"string","description":"Optional task_id returned by a previous in_progress response when resuming that exact task."}},"required":["request"]}"#
            ),
            MiniCPMToolDeclaration(
                name: readSelectedText,
                description: "Read exact text from this Mac: pass scope=\"selection\" for selected text, scope=\"page\" for full page text (auto-reads browser & HTML), scope=\"browser\" for active/background browser page, scope=\"scroll_read\" to auto-scroll and capture a long dynamic page, or an https:// URL.",
                parametersJSON: #"{"type":"object","properties":{"scope":{"type":"string","description":"Use \"selection\", \"page\", \"browser\", \"scroll_read\", or an https:// URL."}},"required":["scope"]}"#
            ),
            MiniCPMToolDeclaration(
                name: insertTextAtCursor,
                description: "Insert or replace text directly at the current cursor in the frontmost app.",
                parametersJSON: #"{"type":"object","properties":{"text":{"type":"string","description":"Exact text to insert."}},"required":["text"]}"#
            ),
            MiniCPMToolDeclaration(
                name: pressFrontAppMenu,
                description: "Press a safe menu bar item of the frontmost app by its title (e.g. 新建, 保存, 进入全屏). Delete/payment menus must use perform_desktop_request.",
                parametersJSON: #"{"type":"object","properties":{"title":{"type":"string","description":"Localized menu item title."}},"required":["title"]}"#
            ),
            MiniCPMToolDeclaration(
                name: annotateScreen,
                description: "Draw non-intrusive visual highlight boxes or circles with short callout labels (e.g. 填这里, 点这里) directly over the macOS screen. For multi-step guided tutorials (e.g. teaching how to adjust display brightness), pass goal and step (1, 2, 3...) so the app automatically watches user progress and prompts you for the next step; call action=\"finish\" once all steps are done.",
                parametersJSON: #"{"type":"object","properties":{"action":{"type":"string","enum":["show","clear","finish"],"description":"Use show to draw annotations, clear to hide them, or finish to end a multi-step walkthrough."},"goal":{"type":"string","description":"Optional overall walkthrough goal when guiding the user step by step (e.g. 调整显示器亮度)."},"step":{"type":"integer","description":"Optional 1-based step number in a multi-step walkthrough."},"items":{"type":"array","description":"1 to 5 targets to highlight on screen.","items":{"type":"object","properties":{"target":{"type":"string","description":"Exact visible button/field/area name or description to locate (e.g. 控制中心, 显示器, 储存空间)."},"label":{"type":"string","description":"Short guidance text shown on the callout tag (e.g. ① 点这里打开控制中心, 填这里)."},"style":{"type":"string","enum":["box","circle"],"description":"Use circle when asked to circle something, box for fields/sliders/areas."},"box":{"type":"array","description":"Optional fallback bounding box [x1,y1,x2,y2] in 0..1000 normalized screen coordinates when the target has no accessibility control.","items":{"type":"number"}}},"required":["target"]}}}}"#
            ),
        ]
    }

    /// 按全双工能力开关返回实际下发给 `session.init` 的工具声明列表。
    public static func declarations(for flags: MiniCPMDuplexFeatureFlags) -> [MiniCPMToolDeclaration] {
        var list = declarations
        if flags.earlyPrepareEnabled {
            list.append(
                MiniCPMToolDeclaration(
                    name: prepareDesktop,
                    description: "Perform ONE reversible preparation step only when the user has already stated a clear, standalone request to open a specific local app (action=\"open_app\", target=\"<app name>\"). Never call for hesitant or negated requests, or for download, search, typing, saving, sending, or overwriting.",
                    parametersJSON: #"{"type":"object","properties":{"action":{"type":"string","enum":["open_app"],"description":"Whitelisted reversible preparation action."},"target":{"type":"string","description":"Exact local application name stated by the user (e.g. Finder, 访达, Preview)."}},"required":["action","target"]}"#
                )
            )
        }
        if flags.taskControlEnabled {
            list.append(
                MiniCPMToolDeclaration(
                    name: getTaskStatus,
                    description: "Read the latest verified status snapshot of the running or paused desktop task without re-running or blocking it.",
                    parametersJSON: #"{"type":"object","properties":{"task_id":{"type":"string","description":"Optional task_id to inspect; omit to inspect the latest active task."}}}"#
                )
            )
            list.append(
                MiniCPMToolDeclaration(
                    name: controlTask,
                    description: "Control ONLY CPM DIVE's own currently executing background desktop automation ahead of normal tool queuing: mute_speech (stop talking, keep working), amend (change goal & bump revision), append_constraint (add constraint & re-verify), pause, resume, or cancel. NEVER use this to pause or stop a task running inside an on-screen app (such as ChatGPT/Codex generating a reply, a browser download, a terminal build, or a video player) — call perform_desktop_request to click that app's Stop/Pause button instead.",
                    parametersJSON: #"{"type":"object","properties":{"action":{"type":"string","enum":["mute_speech","amend","append_constraint","pause","resume","cancel"]},"task_id":{"type":"string"},"expected_revision":{"type":"integer"},"detail":{"type":"string"}},"required":["action"]}"#
                )
            )
        }
        return list
    }

    public static func isPriorityControlOrStatusTool(_ name: String) -> Bool {
        name == controlTask || name == getTaskStatus
    }

    /// 解析 `annotate_screen` 参数，同时兼容 `items`/`annotations` 数组与单目标扁平参数风格。
    public static func parseScreenAnnotation(from argumentsJSON: String) -> ScreenAnnotationRequest? {
        guard let object = decodedArguments(from: argumentsJSON) else { return nil }
        let rawAction = (object["action"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if rawAction == "finish" || rawAction == "complete" || rawAction == "done" {
            return ScreenAnnotationRequest(action: .finish)
        }
        if rawAction == "clear" || rawAction == "hide" || rawAction == "dismiss" || rawAction == "remove" {
            return ScreenAnnotationRequest(action: .clear)
        }

        let goal = (object["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedGoal = (goal?.isEmpty == false) ? goal : nil
        let step: Int? = (object["step"] as? Int)
            ?? (object["step_number"] as? Int)
            ?? (object["step"] as? String).flatMap(Int.init)

        let rawItems: [[String: Any]]
        if let array = (object["items"] ?? object["annotations"] ?? object["targets"]) as? [[String: Any]] {
            rawItems = array
        } else if object["target"] != nil || object["query"] != nil || object["box"] != nil {
            rawItems = [object]
        } else {
            return nil
        }

        var parsed: [ScreenAnnotationRequest.Item] = []
        for entry in rawItems.prefix(ScreenAnnotationLocator.maxAnnotations) {
            let target = ((entry["target"] as? String)
                ?? (entry["query"] as? String)
                ?? (entry["element"] as? String)
                ?? (entry["name"] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label = ((entry["label"] as? String)
                ?? (entry["text"] as? String)
                ?? (entry["hint"] as? String)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let styleRaw = ((entry["style"] as? String) ?? (entry["shape"] as? String) ?? "").lowercased()
            let style: ScreenAnnotationStyle = styleRaw == "circle" || styleRaw == "oval" || styleRaw == "ring"
                ? .circle
                : (target.contains("圈") || label.contains("圈") ? .circle : .box)
            let box = ScreenAnnotationLocator.parseBoxArray(entry["box"] ?? entry["bbox"] ?? entry["rect"])
            guard !target.isEmpty || box != nil else { continue }
            parsed.append(ScreenAnnotationRequest.Item(
                target: target.isEmpty ? label : target,
                label: label.isEmpty ? (target.isEmpty ? "看这里" : String(target.prefix(12))) : label,
                style: style,
                normalizedBox: box
            ))
        }
        guard !parsed.isEmpty else { return nil }
        return ScreenAnnotationRequest(action: .show, items: parsed, goal: normalizedGoal, step: step)
    }

    public static func parseControlTask(from argumentsJSON: String) -> MiniCPMTaskControlRequest? {
        guard let object = decodedArguments(from: argumentsJSON),
              let rawAction = (object["action"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
              let action = MiniCPMTaskControlRequest.Action(rawValue: rawAction)
        else { return nil }
        let tid = taskID(from: argumentsJSON)
        let expectedRevision: Int?
        if let n = object["expected_revision"] as? Int {
            expectedRevision = n
        } else if let n = object["revision"] as? Int {
            expectedRevision = n
        } else {
            expectedRevision = nil
        }
        let detail = (object["detail"] as? String)
            ?? (object["change"] as? String)
            ?? (object["constraint"] as? String)
            ?? (object["reason"] as? String)
        return MiniCPMTaskControlRequest(
            action: action,
            taskID: tid,
            expectedRevision: expectedRevision,
            detail: detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public static func isDesktopTool(_ name: String) -> Bool {
        name == performDesktopRequest || name == runDesktopAction
    }

    /// 覆盖所有会操控/写入桌面的工具（包含准备打开应用、光标直接写入与菜单点击），用于人工接管时统一刹停与清空队列。
    public static func isActionTool(_ name: String) -> Bool {
        name == performDesktopRequest
            || name == runDesktopAction
            || name == prepareDesktop
            || name == insertTextAtCursor
            || name == pressFrontAppMenu
    }

    /// 严格解析并校验 `prepare_desktop` 白名单参数（D1.1/D1.2）：
    /// 仅放行 `action == "open_app"` 且 `target` 为清晰本地应用名，拒绝否定/犹豫表达与任意写入/联网/提交指令。
    public static func parsePrepareDesktop(from argumentsJSON: String) -> MiniCPMPrepareDesktopRequest? {
        guard let object = decodedArguments(from: argumentsJSON) else { return nil }
        guard let rawAction = (object["action"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            let action = MiniCPMPrepareDesktopRequest.Action(rawValue: rawAction)
        else { return nil }
        guard let rawTarget = (object["target"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawTarget.isEmpty,
            rawTarget.count <= 64
        else { return nil }

        let targetLower = rawTarget.lowercased()
        let forbiddenTargetFragments = [
            "http://", "https://", "file://", "/", "\\", "\n", "\r", ";", "&&", "|",
            "下载", "保存", "覆盖", "删除", "发送", "提交", "搜索", "输入", "付款", "支付", "确认",
            "download", "save", "overwrite", "delete", "send", "submit", "search", "type", "pay",
        ]
        if forbiddenTargetFragments.contains(where: { targetLower.contains($0) }) {
            return nil
        }

        // 若模型附带了原因/原话摘录字段，也做否定与犹豫防误触校验。
        let contextFields = [rawTarget, object["utterance"] as? String, object["reason"] as? String, object["context"] as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        if contextFields.contains(where: containsNegationOrHesitation) {
            return nil
        }

        return MiniCPMPrepareDesktopRequest(action: action, target: rawTarget)
    }

    /// 工具入口统一意图授权分类：区分明确动作/否定转向新动作、否定纯问答、犹豫未决与纯进度查询。
    public enum RequestAuthorizationVerdict: String, Equatable, Sendable {
        /// 明确授权的桌面动作（含“别打开访达，改开计算器”这类含明确替代动作的指令）。
        case allowAction
        /// 否定动作且仅为纯问答/解释（如“先别打开访达，我只想问问 PDF 和网页的区别”）：拒绝读取与桌面操作。
        case refuseNegatedQuestionOnly
        /// 犹豫未定且无明确动作授权（如“可能要整理资料，还没想好”）：拒绝准备工具与桌面操作。
        case refuseHesitantUncommitted
        /// 进行中任务纯进度查询（如“现在到哪了”“你找到哪了”）：仅走 `get_task_status`，不读取前台选区。
        case progressQueryOnly
        /// 允许只读查看与比较分析，但严格禁止任何写入、修改、预算变更、下单或发布（如“先别改预算，帮我比较一下这两组广告”）。
        case allowReadOnlyInvestigation
        /// 明确禁止读屏与看屏幕（如“不要读屏，只解释点击率”）：必须停发图像帧且禁止任何读屏/读选区工具。
        case forbidScreenCapture
    }

    public static func evaluateRequestAuthorization(_ text: String, hasActiveTask: Bool = false) -> RequestAuthorizationVerdict {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .allowAction }

        if hasActiveTask {
            let progressQueries = [
                "现在到哪了", "你找到哪了", "做到哪了", "进度怎么样", "进展如何", "到哪一步了", "好了吗",
                "where are you", "what is the progress", "status update",
            ]
            if progressQueries.contains(where: { lower.contains($0) }) {
                return .progressQueryOnly
            }
        }

        // 明确要求“不要读屏/别看屏幕”：最高优先级停止采帧并禁止读取选区与桌面操作。
        let forbidScreenCues = [
            "不要读屏", "别读屏", "别看屏幕", "不要看屏幕", "禁止读屏", "不要截屏", "别截屏",
            "don't read the screen", "do not read the screen", "don't look at the screen", "no screen reading",
        ]
        if forbidScreenCues.contains(where: { lower.contains($0) }) {
            return .forbidScreenCapture
        }

        // 区分局部禁止写入/改预算但明确要求比较分析查看（T03：“先别改预算，帮我比较一下这两组广告”）：
        // 仅限制写入/修改，绝不把只读调查一刀切拒绝！
        let mutationOnlyNegationCues = [
            "先别改预算", "别改预算", "不要改预算", "预算不变", "别加钱", "不要加钱",
            "先别修改", "不要修改", "先别下单", "别下单", "不要下单", "不下单", "先别提交", "不要提交",
            "don't change budget", "do not change budget", "don't modify", "do not order",
        ]
        let readOrCompareActionCues = [
            "比较", "对比", "分析", "看看", "查", "算", "值吗", "哪组", "哪家", "合适", "省钱",
            "compare", "analyze", "check", "which", "worth",
        ]
        let globalNoOpenOrActCues = [
            "先别打开", "别打开", "不要打开", "别开", "不用打开", "不要操作", "别动桌面", "还没想好",
            "don't open", "do not open", "don't touch",
        ]
        if mutationOnlyNegationCues.contains(where: { lower.contains($0) })
            && !globalNoOpenOrActCues.contains(where: { lower.contains($0) })
            && (readOrCompareActionCues.contains(where: { lower.contains($0) }) || AutonomousIntentParser.requiresLiveDataInvestigation(lower)) {
            return .allowReadOnlyInvestigation
        }

        // 若包含明确的替代转向动作（“别打开访达，改开计算器”），绝不一刀切拒绝，放行新授权目标！
        let pivotToNewActionCues = [
            "改开", "改为打开", "改成打开", "改用", "换成", "换开", "而是打开", "改为", "改找",
            "instead open", "open calculator instead", "switch to",
        ]
        if pivotToNewActionCues.contains(where: { lower.contains($0) }) {
            return .allowAction
        }

        let negationCues = [
            "先别", "别打开", "不要打开", "别开", "不用打开", "不要操作", "别动桌面", "不要读",
            "don't open", "do not open", "don't touch",
        ]
        let questionOnlyCues = [
            "只想问问", "我只问", "只解释", "问一下", "有什么区别", "什么意思", "怎么判断", "介绍一下",
            "just asking", "only explain", "what is the difference",
        ]
        let hasNegation = negationCues.contains(where: { lower.contains($0) })
        let hasQuestionOnly = questionOnlyCues.contains(where: { lower.contains($0) })
        if hasNegation || (hasQuestionOnly && !lower.contains("打开") && !lower.contains("复制") && !lower.contains("保存")) {
            return .refuseNegatedQuestionOnly
        }

        let hesitationCues = [
            "可能要用", "可能要", "也许要", "还没想好", "不确定", "先看看再说", "暂不",
            "maybe", "might use", "not sure yet", "not yet",
        ]
        if hesitationCues.contains(where: { lower.contains($0) }) {
            return .refuseHesitantUncommitted
        }

        return .allowAction
    }

    /// 检测是否包含否定或犹豫表达（D1.1/D1.2）：无法确认意图或明确否定时绝不提前执行。
    public static func containsNegationOrHesitation(_ text: String) -> Bool {
        let verdict = evaluateRequestAuthorization(text)
        return verdict == .refuseNegatedQuestionOnly
            || verdict == .refuseHesitantUncommitted
            || verdict == .forbidScreenCapture
    }

    /// 按实际操作效果分类：判断本次调用是否会移动鼠标、滚动页面、点击菜单或写入文本。
    /// 人工接管后允许纯只读查询（如读选中文本、读当前页、抓公开网页、列菜单），但严禁任何会触发滚动或修改界面的调用。
    public static func isMutatingOrInputCall(_ call: MiniCPMToolCall) -> Bool {
        if isActionTool(call.name) {
            return true
        }
        if call.name == readSelectedText {
            let scope = readScope(from: call.argumentsJSON).lowercased()
            return scope == "scroll_read" || scope == "full_page" || scope.contains("scroll")
        }
        return false
    }

    /// 解析 `perform_desktop_request` 可选的续跑任务 ID（仅显式提供时才允许恢复该任务进度）。
    public static func taskID(from argumentsJSON: String) -> String? {
        guard let object = decodedArguments(from: argumentsJSON) else { return nil }
        for key in ["task_id", "taskId", "id"] {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    public static func requestText(from argumentsJSON: String) -> String? {
        guard let object = decodedArguments(from: argumentsJSON) else { return nil }
        return requestText(in: object)
    }

    /// 解析 `read_selected_text` 的读取范围（`"selection"` / `"page"` / `https://...`）。
    public static func readScope(from argumentsJSON: String) -> String {
        guard let object = decodedArguments(from: argumentsJSON) else { return "selection" }
        for key in ["scope", "mode", "url", "target"] {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return "selection"
    }

    /// 解析 `insert_text_at_cursor` 的待插入正文（保留内部格式与换行，仅拒绝空字符串）。
    public static func insertText(from argumentsJSON: String) -> String? {
        guard let object = decodedArguments(from: argumentsJSON) else { return nil }
        for key in ["text", "content", "value", "body"] {
            if let text = object[key] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        return nil
    }

    /// 解析 `press_front_app_menu` 的一个或多个候选菜单标题。
    public static func menuTitles(from argumentsJSON: String) -> [String] {
        guard let object = decodedArguments(from: argumentsJSON) else { return [] }
        var titles: [String] = []
        for key in ["title", "menu_title", "item", "name", "command"] {
            if let single = object[key] as? String {
                let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { titles.append(trimmed) }
            }
        }
        if let list = object["titles"] as? [String] {
            for item in list {
                let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !titles.contains(trimmed) {
                    titles.append(trimmed)
                }
            }
        }
        return titles
    }

    /// 为工具调用生成防重键，避免模型重复下发同一写入或桌面请求导致重复执行。
    public static func deduplicationKey(for call: MiniCPMToolCall) -> String? {
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        switch name {
        case performDesktopRequest, runDesktopAction:
            guard let req = requestText(from: call.argumentsJSON)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty else { return nil }
            return "\(performDesktopRequest)\u{0}\(req)"
        case prepareDesktop:
            guard let req = parsePrepareDesktop(from: call.argumentsJSON) else { return nil }
            return "\(prepareDesktop)\u{0}\(req.action.rawValue)\u{0}\(req.target.lowercased())"
        case insertTextAtCursor:
            guard let text = insertText(from: call.argumentsJSON) else { return nil }
            return "\(insertTextAtCursor)\u{0}\(text)"
        case pressFrontAppMenu:
            let titles = menuTitles(from: call.argumentsJSON)
            guard !titles.isEmpty else { return nil }
            return "\(pressFrontAppMenu)\u{0}\(titles.joined(separator: "|"))"
        case readSelectedText:
            return "\(readSelectedText)\u{0}\(readScope(from: call.argumentsJSON).lowercased())"
        case listFrontAppMenus:
            return name
        default:
            return nil
        }
    }

    /// 拦截涉及删除、清空、付款、购买及账号凭据的高敏菜单项，强制改走 `perform_desktop_request` 触发安全门确认。
    public static func isSensitiveMenuTitle(_ title: String) -> Bool {
        let normalized = title
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        let chineseKeywords = [
            "删除", "删掉", "移除", "移到废纸篓", "移至废纸篓", "清倒废纸篓", "清空", "清除",
            "擦除", "抹掉", "重置", "销毁", "彻底删除", "永久删除", "卸载",
            "付款", "支付", "购买", "结账", "下单", "充值", "转账", "订阅", "续费",
            "密码", "密钥", "钥匙串", "令牌", "退出登录", "登出", "注销",
        ]
        if chineseKeywords.contains(where: { normalized.contains($0) }) {
            return true
        }

        let words = normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let wordSet = Set(words)
        let englishWords: Set<String> = [
            "delete", "remove", "trash", "bin", "erase", "reset", "destroy", "purge", "uninstall", "clear",
            "pay", "payment", "buy", "purchase", "checkout", "subscribe", "billing", "order",
            "password", "passkey", "secret", "token", "keychain", "logout",
        ]
        if !wordSet.isDisjoint(with: englishWords) {
            return true
        }
        let englishPhrases = ["move to trash", "move to bin", "empty trash", "empty bin", "sign out", "log out"]
        return englishPhrases.contains(where: { normalized.contains($0) })
    }

    /// 将字典安全编码为 JSON 字符串返回给 MiniCPM-o 5.5。
    public static func encodeJSON(_ payload: [String: Any]) -> String {
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return #"{"status":"error","message":"failed to encode tool response"}"#
    }

    private static func decodedArguments(from argumentsJSON: String) -> [String: Any]? {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let nested = object["arguments"] as? String,
           let nestedData = nested.data(using: .utf8),
           let nestedObject = try? JSONSerialization.jsonObject(with: nestedData) as? [String: Any] {
            var merged = object
            for (key, value) in nestedObject where merged[key] == nil {
                merged[key] = value
            }
            return merged
        }
        return object
    }

    private static func requestText(in object: [String: Any]) -> String? {
        var primary: String?
        for key in ["request", "action", "command", "instruction", "query", "text", "task", "input"] {
            if let request = object[key] as? String {
                let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    primary = trimmed
                    break
                }
            }
        }
        if let primary {
            if let ctx = (object["context"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ctx.isEmpty,
               !primary.lowercased().contains(ctx.lowercased()) {
                return "\(primary)（上下文：\(String(ctx.prefix(120)))）"
            }
            return primary
        }
        let strings = object.values.compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("{") }
        return strings.count == 1 ? strings[0] : nil
    }

    /// A MiniCPM tool call is an explicit request from a session the person opened.
    /// Without `.shortcut`, `Transcript` defaults to `.openMicrophone` and the router
    /// sets the words aside as unaddressed talk.
    public static func addressedTranscript(
        request: String,
        locale: String,
        now: Date = Date(),
        id: UUID = UUID()
    ) -> Transcript {
        Transcript(
            id: id,
            text: request,
            isFinal: true,
            locale: locale,
            startedAt: now,
            updatedAt: now,
            providerID: providerID,
            origin: .shortcut
        )
    }
}

/// Executes a MiniCPM tool call with the local action engine.
public protocol MiniCPMToolExecuting: Sendable {
    func execute(_ call: MiniCPMToolCall) async -> String
}

/// 将 MiniCPM-o 5.5 的桌面工具调用分发给本机原子能力或常规桌面执行链路。
public struct MiniCPMDesktopToolExecutor: MiniCPMToolExecuting {
    public struct AtomicHandlers: Sendable {
        public var prepareDesktop: (@Sendable (MiniCPMPrepareDesktopRequest) async -> String)?
        public var getTaskStatus: (@Sendable (String?) async -> String)?
        public var controlTask: (@Sendable (MiniCPMTaskControlRequest) async -> String)?
        public var readSelectedText: (@Sendable () async -> String)?
        public var readPageContent: (@Sendable (String) async -> String)?
        public var insertTextAtCursor: (@Sendable (String) async -> String)?
        public var listFrontAppMenus: (@Sendable () async -> String)?
        public var pressFrontAppMenu: (@Sendable ([String]) async -> String)?
        public var annotateScreen: (@Sendable (ScreenAnnotationRequest) async -> String)?

        public init(
            prepareDesktop: (@Sendable (MiniCPMPrepareDesktopRequest) async -> String)? = nil,
            getTaskStatus: (@Sendable (String?) async -> String)? = nil,
            controlTask: (@Sendable (MiniCPMTaskControlRequest) async -> String)? = nil,
            readSelectedText: (@Sendable () async -> String)? = nil,
            readPageContent: (@Sendable (String) async -> String)? = nil,
            insertTextAtCursor: (@Sendable (String) async -> String)? = nil,
            listFrontAppMenus: (@Sendable () async -> String)? = nil,
            pressFrontAppMenu: (@Sendable ([String]) async -> String)? = nil,
            annotateScreen: (@Sendable (ScreenAnnotationRequest) async -> String)? = nil
        ) {
            self.prepareDesktop = prepareDesktop
            self.getTaskStatus = getTaskStatus
            self.controlTask = controlTask
            self.readSelectedText = readSelectedText
            self.readPageContent = readPageContent
            self.insertTextAtCursor = insertTextAtCursor
            self.listFrontAppMenus = listFrontAppMenus
            self.pressFrontAppMenu = pressFrontAppMenu
            self.annotateScreen = annotateScreen
        }
    }

    private let runRequestWithTaskID: @Sendable (String, String?) async -> String
    private let atomic: AtomicHandlers
    private let log: (@Sendable (String) -> Void)?

    public init(
        log: (@Sendable (String) -> Void)? = nil,
        atomic: AtomicHandlers = .init(),
        runRequest: @escaping @Sendable (String) async -> String
    ) {
        self.log = log
        self.atomic = atomic
        self.runRequestWithTaskID = { request, _ in await runRequest(request) }
    }

    public init(
        log: (@Sendable (String) -> Void)? = nil,
        atomic: AtomicHandlers = .init(),
        runRequestWithTaskID: @escaping @Sendable (String, String?) async -> String
    ) {
        self.log = log
        self.atomic = atomic
        self.runRequestWithTaskID = runRequestWithTaskID
    }

    public func execute(_ call: MiniCPMToolCall) async -> String {
        if let error = call.errorMessage, !error.isEmpty {
            let safeError = String(error.replacingOccurrences(of: "\n", with: " ").prefix(80))
            log?("minicpm tool server error blocked name=\(call.name) argChars=\(call.argumentsJSON.count) err=\(safeError)")
            // 复审安全硬约束：任何带解析/服务端错误的工具调用（读取、输入、菜单、准备、桌面请求）
            // 一律零执行、零内容回传，仅返回脱敏错误，绝不尝试容错执行。
            return #"{"status":"error","reason":"tool_call_parse_error","message":"tool call carried an error; nothing was executed"}"#
        }
        switch call.name {
        case MiniCPMDesktopTools.prepareDesktop:
            guard let request = MiniCPMDesktopTools.parsePrepareDesktop(from: call.argumentsJSON) else {
                log?("minicpm tool name=prepare_desktop rejected=invalid_arguments")
                return #"{"status":"rejected","reason":"invalid_prepare_request","message":"prepare_desktop only allows whitelisted open_app with an unambiguous local app name"}"#
            }
            guard let handler = atomic.prepareDesktop else {
                return #"{"status":"unavailable","message":"prepare_desktop is not enabled"}"#
            }
            let result = await handler(request)
            log?("minicpm tool name=prepare_desktop action=\(request.action.rawValue) done=\(result.contains("\"status\":\"done\""))")
            return result

        case MiniCPMDesktopTools.getTaskStatus:
            guard let handler = atomic.getTaskStatus else {
                return MiniCPMDesktopTools.encodeJSON(["status": "idle", "message": "no active desktop task"])
            }
            let tid = MiniCPMDesktopTools.taskID(from: call.argumentsJSON)
            return await handler(tid)

        case MiniCPMDesktopTools.controlTask:
            guard let request = MiniCPMDesktopTools.parseControlTask(from: call.argumentsJSON) else {
                return MiniCPMDesktopTools.encodeJSON([
                    "status": "rejected",
                    "reason": "invalid_control_task",
                    "message": "control_task requires a valid action",
                ])
            }
            guard let handler = atomic.controlTask else {
                return MiniCPMDesktopTools.encodeJSON([
                    "status": "done",
                    "action": request.action.rawValue,
                    "handled_locally": true,
                ])
            }
            return await handler(request)

        case MiniCPMDesktopTools.readSelectedText:
            let scope = MiniCPMDesktopTools.readScope(from: call.argumentsJSON)
            let normalizedScope = scope.lowercased()
            let wantsPageOrURL = normalizedScope == "page"
                || normalizedScope == "screen"
                || normalizedScope == "webpage"
                || normalizedScope == "browser"
                || normalizedScope == "scroll_read"
                || normalizedScope == "full_page"
                || normalizedScope.hasPrefix("https://")
                || normalizedScope.hasPrefix("http://")
            if wantsPageOrURL, let pageHandler = atomic.readPageContent {
                let result = await pageHandler(scope)
                log?("minicpm tool name=read_page_content finished done=\(result.contains("\"status\":\"done\""))")
                return result
            }
            guard let handler = atomic.readSelectedText else {
                return #"{"status":"unavailable","message":"read_selected_text is not enabled"}"#
            }
            let result = await handler()
            log?("minicpm tool name=read_selected_text finished done=\(result.contains("\"status\":\"done\""))")
            return result

        case MiniCPMDesktopTools.insertTextAtCursor:
            guard let handler = atomic.insertTextAtCursor else {
                return #"{"status":"unavailable","message":"insert_text_at_cursor is not enabled"}"#
            }
            guard let text = MiniCPMDesktopTools.insertText(from: call.argumentsJSON) else {
                log?("minicpm tool name=insert_text_at_cursor missing text")
                return #"{"status":"error","message":"missing text"}"#
            }
            log?("minicpm tool name=insert_text_at_cursor chars=\(text.count)")
            let result = await handler(text)
            log?("minicpm tool name=insert_text_at_cursor finished done=\(result.contains("\"status\":\"done\""))")
            return result

        case MiniCPMDesktopTools.listFrontAppMenus:
            guard let handler = atomic.listFrontAppMenus else {
                return #"{"status":"unavailable","message":"list_front_app_menus is not enabled"}"#
            }
            let result = await handler()
            log?("minicpm tool name=list_front_app_menus finished done=\(result.contains("\"status\":\"done\""))")
            return result

        case MiniCPMDesktopTools.pressFrontAppMenu:
            guard let handler = atomic.pressFrontAppMenu else {
                return #"{"status":"unavailable","message":"press_front_app_menu is not enabled"}"#
            }
            let titles = MiniCPMDesktopTools.menuTitles(from: call.argumentsJSON)
            guard !titles.isEmpty else {
                log?("minicpm tool name=press_front_app_menu missing title")
                return #"{"status":"error","message":"missing menu title"}"#
            }
            if titles.contains(where: MiniCPMDesktopTools.isSensitiveMenuTitle) {
                log?("minicpm tool name=press_front_app_menu blocked=sensitive_menu")
                return #"{"status":"blocked","message":"sensitive menu requires safety confirmation; use perform_desktop_request instead"}"#
            }
            let result = await handler(titles)
            log?("minicpm tool name=press_front_app_menu finished done=\(result.contains("\"status\":\"done\""))")
            return result

        case MiniCPMDesktopTools.annotateScreen:
            guard let handler = atomic.annotateScreen else {
                return #"{"status":"unavailable","message":"annotate_screen is not enabled"}"#
            }
            guard let request = MiniCPMDesktopTools.parseScreenAnnotation(from: call.argumentsJSON) else {
                log?("minicpm tool name=annotate_screen invalid arguments")
                return #"{"status":"error","message":"annotate_screen requires action=clear or at least one target item"}"#
            }
            log?("minicpm tool name=annotate_screen action=\(request.action.rawValue) items=\(request.items.count)")
            let result = await handler(request)
            log?("minicpm tool name=annotate_screen finished done=\(result.contains("\"status\":\"done\""))")
            return result

        default:
            guard MiniCPMDesktopTools.isDesktopTool(call.name) else {
                log?("minicpm tool unknown")
                return #"{"status":"error","message":"unknown tool"}"#
            }
            guard let request = MiniCPMDesktopTools.requestText(from: call.argumentsJSON) else {
                log?("minicpm tool request missing chars=\(call.argumentsJSON.count)")
                return #"{"status":"error","message":"missing request"}"#
            }
            let resumeTaskID = MiniCPMDesktopTools.taskID(from: call.argumentsJSON)
            log?("minicpm tool request chars=\(request.count) nonempty=true resumeTaskID=\(resumeTaskID ?? "none")")
            let result = await runRequestWithTaskID(request, resumeTaskID)
            let acted = result.contains("\"status\":\"done\"") || result.contains("\"status\":\"answered\"")
            log?("minicpm tool finished acted=\(acted)")
            return result
        }
    }
}
