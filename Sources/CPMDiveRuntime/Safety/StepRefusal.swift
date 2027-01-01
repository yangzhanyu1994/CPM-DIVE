import CPMDiveCore
import CPMDivePlatform

/// Why a step cannot be carried out, known from the approval alone and before anyone is asked.
///
/// The executor refuses the same cases on its own, against the live screen. This exists so that a person is
/// never asked to confirm something that is then refused.
struct StepRefusal: Equatable, Sendable {
    /// For the journal and the planner.
    let reason: String
    /// For the person, in their language.
    let userMessage: String

    /// 前台应用是否暴露了可读的无障碍控件树。
    /// 自绘 UI（如网易云音乐、Steam CEF）返回空元素列表或仅剩空壳 AXWindow 时视为不可读。
    static func isAccessibilityReadable(in snapshot: AccessibilitySnapshot?) -> Bool {
        guard let snapshot else { return true }
        return snapshot.elements.contains { $0.rawRole != "AXWindow" && $0.role != .window }
    }

    /// - Parameters:
    ///   - target: the element approved for the step; nil when none is known.
    ///   - application: the application in front when the step was checked.
    ///   - accessibilityReadable: whether the front application exposed any readable controls to Accessibility.
    static func check(
        _ action: Action,
        target: ScreenElement?,
        application: AppRef?,
        accessibilityReadable: Bool = true
    ) -> StepRefusal? {
        if case let .typeText(text, _) = action, ControlCharacterPolicy.containsForbidden(text) {
            return StepRefusal(
                reason: ActionExecutor.controlCharacterReason,
                userMessage: ControlCharacterPolicy.refusal
            )
        }
        // B: text, or a paste, needs an application to check against the one in front.
        if let target, target.app == nil {
            switch action {
            case .typeText:
                return StepRefusal(
                    reason: noApplicationReason,
                    userMessage: appText("Não sei de qual app é esse campo, então não digitei nada.", "I don't know which app this field belongs to, so I didn't type anything.", chinese: "无法识别该输入框所属应用，未执行输入。")
                )
            case let .press(combo) where combo.isPaste:
                return StepRefusal(
                    reason: noApplicationReason,
                    userMessage: appText("Não sei de qual app é esse campo, então não colei nada.", "I don't know which app this field belongs to, so I didn't paste anything.", chinese: "无法识别该输入框所属应用，未执行粘贴。")
                )
            default:
                break
            }
        }
        switch action {
        case let .press(combo) where combo.targetsFrontApplication:
            guard application == nil else { return nil }
            return StepRefusal(
                reason: "No application known to be in front",
                userMessage: appText("Não sei qual app está na frente, então não usei o atalho.", "I don't know which app is in front, so I didn't use the shortcut.", chinese: "未识别到当前前台应用，未发送快捷键。")
            )
        case let .press(combo):
            guard target == nil else { return nil }
            if !accessibilityReadable {
                return inaccessibleApp(combo.isPaste
                    ? appText("Este app não informa os campos de texto ao sistema, então não consigo confirmar onde colar.", "This app doesn't expose its controls to macOS Accessibility, so I can't verify where to paste.", chinese: "该应用未向系统暴露输入控件信息，无法确认粘贴位置。")
                    : appText("Este app não informa os controles ao sistema, então não consigo confirmar qual campo receberia essa tecla.", "This app doesn't expose its controls to macOS Accessibility, so I can't confirm which field would receive that key.", chinese: "该应用未向系统暴露控件信息，无法确认按键目标。"))
            }
            return unknownFocus(combo.isPaste
                ? appText("Não sei em qual campo colar. Clique no campo e peça de novo.", "I don't know which field to paste into. Click the field and ask again.", chinese: "无法确定粘贴目标，请先点击输入框后再试。")
                : appText("Não sei qual campo receberia essa tecla. Clique no campo e peça de novo.", "I don't know which field would get that key. Click the field and ask again.", chinese: "无法确定按键焦点，请先点击输入框后再试。"))
        case .typeText(_, .some(.point)):
            guard target == nil else { return nil }
            // 自绘 UI 应用完全未暴露 AX 控件树且已明确锁定前台应用时，允许走坐标点击降级输入。
            if !accessibilityReadable, application != nil { return nil }
            return StepRefusal(
                reason: "No element found at the point to type into",
                userMessage: appText("Não encontrei um campo nesse ponto, então não digitei nada.", "I couldn't find a field at that point, so I didn't type anything.", chinese: "该位置未找到输入框，未执行输入。")
            )
        case .typeText(_, .none), .typeText(_, .some(.focused)):
            guard target == nil else { return nil }
            if !accessibilityReadable {
                return inaccessibleApp(appText("Este app não informa os campos de texto ao sistema, então não consigo localizar onde digitar.", "This app doesn't expose its input controls to macOS Accessibility, so I can't locate where to type.", chinese: "该应用未向系统暴露输入控件信息，无法自动定位输入位置。"))
            }
            return unknownFocus(appText("Não sei em qual campo digitar. Clique no campo e peça de novo.", "I don't know which field to type in. Click the field and ask again.", chinese: "无法确定要输入的位置，请先点击输入框后再试。"))
        case .scroll(.focused, _, _):
            // The area chosen for it (`ScrollAreaChooser`); nil only with no window to scroll.
            guard target == nil else { return nil }
            return StepRefusal(reason: "Nothing to scroll in front", userMessage: appText("Não achei o que rolar aqui.", "I couldn't find anything to scroll here.", chinese: "当前画面没有可滚动的区域。"))
        case .click(.focused, _, _):
            guard let target else {
                if !accessibilityReadable {
                    return inaccessibleApp(appText("Este app não informa os controles ao sistema, então não sei qual controle está em foco.", "This app doesn't expose its controls to macOS Accessibility, so I can't tell which control is focused.", chinese: "该应用未向系统暴露控件信息，无法识别当前聚焦控件。"))
                }
                return unknownFocus(appText("Não sei qual controle está em foco, então não fiz nada.", "I don't know which control is focused, so I didn't do anything.", chinese: "未识别到当前聚焦控件，未执行点击。"))
            }
            return target.refusesClicks ? disabled(target) : nil
        case .click(.element, _, _), .scroll(.element, _, _):
            return target.flatMap { $0.refusesClicks ? disabled($0) : nil }
        case .typeText(_, .some(.element)), .setValue:
            return target.flatMap(disabled)
        default:
            return nil
        }
    }

    /// N6: the query saw an element at a point of the action, but the reading handed to the planner cut it
    /// away, so nothing about it (role, state, owner's field type) was checked. The click or drag is not sent.
    /// Typing at a point is already refused for want of a known element.
    static func unseenElement(at action: Action) -> StepRefusal? {
        let reason = "An element at the point is not part of the reading"
        switch action {
        case .click(.point, _, _):
            return StepRefusal(
                reason: reason,
                userMessage: appText("Há algo nesse ponto que não consigo ler, então não cliquei.", "There's something at that point I can't read, so I didn't click.", chinese: "该位置内容无法读取，未执行点击。")
            )
        case .drag:
            return StepRefusal(
                reason: reason,
                userMessage: appText("Há algo nesse ponto que não consigo ler, então não arrastei.", "There's something at that point I can't read, so I didn't drag.", chinese: "该位置内容无法读取，未执行拖动。")
            )
        default:
            return nil
        }
    }

    private static let noApplicationReason = "No application known for the approved field"

    private static func unknownFocus(_ userMessage: String) -> StepRefusal {
        StepRefusal(reason: "No focused element available", userMessage: userMessage)
    }

    private static func inaccessibleApp(_ userMessage: String) -> StepRefusal {
        StepRefusal(reason: "Front application does not expose accessibility controls", userMessage: userMessage)
    }

    private static func disabled(_ target: ScreenElement) -> StepRefusal? {
        guard !target.isEnabled else { return nil }
        return StepRefusal(
            reason: "Element is disabled: \(target.id.rawValue)",
            userMessage: appText("Esse controle está desativado agora, então não fiz nada.", "That control is turned off right now, so I didn't do anything.", chinese: "该控件当前不可用，未执行操作。")
        )
    }
}

extension KeyCombo {
    var isPaste: Bool { key == "v" && modifiers.contains(.command) }

    /// A shortcut such as Cmd+W is handled by the application in front, wherever its focus is. Shift and
    /// Option alone compose characters, and a paste writes text, so those are aimed at the focused field. A
    /// deleting key (Cmd+Delete moves the selected file to the Trash) acts on what has the focus, so it goes only to
    /// the element approved to take it, checked live (`DeletingKeyGuard`). A media key acts on whatever plays and
    /// never on a field, so it needs no focused element either.
    var targetsFrontApplication: Bool {
        !isPaste && !DeletingKeyGuard.deletes(self)
            && (!modifiers.isDisjoint(with: [.command, .control]) || KeyName(rawValue: key)?.isSystemKey == true)
    }
}
