import Foundation

/// The sentence the person reads when the safety gate refuses a step outright.
///
/// `SafetyEvaluation.summary` stays a technical label for the journal and the confirmation (`Bloquear clicar em
/// Versailles`). It says what the gate did, not why, and means nothing to someone who only asked to open an app.
/// This says what happened and, when the person can do something about it, what.
public enum SafetyBlockMessage {
    public static func message(
        for evaluation: SafetyEvaluation, step: ActionStep, applicationDisplayName: String? = nil,
        preferredLanguages languages: [String] = Locale.preferredLanguages
    ) -> String {
        let reasons = Set(evaluation.reasons)
        if reasons.contains(.controlCharacter) {
            return ControlCharacterPolicy.refusal(in: languages)
        }
        if reasons.contains(.selfApproval) {
            return ownWindowRefusal(step.action, languages)
        }
        if reasons.contains(.permissionDialog) {
            return localizedText(
                "O macOS está mostrando um pedido de permissão do sistema. Responda a ele e peça de novo.",
                "macOS is showing a system permission request. Answer it, then ask me again.", languages,
                chinese: "macOS 正在显示系统权限请求。请先处理该弹窗，然后再试一次。")
        }
        if reasons.contains(.paymentOrIdentityData) {
            return paymentOrIdentityDataRefusal(in: languages)
        }
        if reasons.contains(.suspiciousScreenText) {
            return SuspiciousScreenTextPolicy.refusal(in: languages)
        }
        if !reasons.isDisjoint(with: [.secureField, .secretPayload, .secretExfiltration, .clipboardSecret]) {
            return localizedText(
                "Não posso digitar em campos de senha nem usar dados secretos.",
                "I can't type in password fields or use secret data.", languages,
                chinese: "出于安全考虑，不能在密码框中输入内容或使用敏感密钥数据。")
        }
        if reasons.contains(.dangerousURLScheme) {
            return localizedText(
                "Não abro esse tipo de link, por segurança.",
                "For your safety, I don't open that kind of link.", languages,
                chinese: "出于安全考虑，不会打开此类危险链接。")
        }
        if !reasons.isDisjoint(with: [.catastrophicDestruction, .securityTampering]) {
            return localizedText(
                "Não faço isso: pode danificar o computador ou as proteções dele.",
                "I won't do that: it could damage the computer or its protections.", languages,
                chinese: "无法执行该操作：可能会损坏电脑或绕过系统安全保护。")
        }
        if reasons.contains(.unknownTarget) {
            return localizedText(
                "Não consegui saber em que app essa ação ia acontecer, então não fiz.",
                "I couldn't tell which app this would happen in, so I didn't do it.", languages,
                chinese: "无法确认该操作对应的目标应用，已取消执行。")
        }
        let action = SafetyTextAnalysis.actionDescription(
            step.action, applicationDisplayName: applicationDisplayName, preferredLanguages: languages)
        return localizedText(
            "Não posso \(action): a segurança do CPM DIVE bloqueou essa ação.",
            "I can't \(action): CPM DIVE blocked that action for safety.", languages,
            chinese: "无法\(action)：CPM DIVE 安全保护已拦截该操作。")
    }

    /// Spoken when the agent would type or paste a card number, security code, card expiry, CPF, CNPJ, RG,
    /// passport or bank account (IBAN).
    public static var paymentOrIdentityDataRefusal: String { paymentOrIdentityDataRefusal(in: Locale.preferredLanguages) }

    package static func paymentOrIdentityDataRefusal(in languages: [String]) -> String {
        localizedText(
            "Dados de cartão, CPF, CNPJ, RG, passaporte e conta bancária eu não preencho, por segurança. Essa parte fica com você.",
            "For your security, I don't fill in card, CPF, CNPJ, ID, passport, or bank account details. That part is up to you.",
            languages,
            chinese: "出于安全考虑，不会自动填写银行卡、证件号、护照或银行账户信息，这部分请自行输入。")
    }

    private static func ownWindowRefusal(_ action: Action, _ languages: [String]) -> String {
        let (portuguese, english, chinese) = switch action {
        case .click: ("clicar na janela", "click in", "点击")
        case .typeText, .setValue: ("digitar na janela", "type in", "在窗口中输入")
        case .press: ("usar o teclado na janela", "use the keyboard in", "向窗口发送按键")
        case .drag: ("arrastar na janela", "drag in", "拖动")
        case .scroll: ("rolar a janela", "scroll", "滚动")
        case .performElementAction: ("mexer em um controle da janela", "use a control in", "操作控件")
        default: ("agir na janela", "act in", "操作")
        }
        return localizedText(
            "Não posso \(portuguese) do próprio CPM DIVE.", "I can't \(english) CPM DIVE's own window.", languages,
            chinese: "不能\(chinese) CPM DIVE 自身窗口。")
    }
}
