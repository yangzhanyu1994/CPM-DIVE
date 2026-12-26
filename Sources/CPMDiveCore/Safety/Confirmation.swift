import Foundation

/// Creates confirmation requests with a deterministic timeout and a payload-free summary.
public struct ConfirmationRequestFactory: Sendable {
    public var timeout: Duration

    public init(timeout: Duration) {
        self.timeout = timeout
    }

    /// Builds the request for one step and evaluation. Calling code creates it only for `.confirm` verdicts.
    public func makeRequest(
        step: ActionStep,
        evaluation: SafetyEvaluation,
        now: Date,
        id: UUID = UUID()
    ) -> ConfirmationRequest {
        ConfirmationRequest(
            id: id,
            summary: evaluation.summary,
            risk: evaluation.risk,
            step: step,
            expiresAt: now.addingTimeInterval(timeout.safetyTimeInterval)
        )
    }
}

/// Interprets textual approval or rejection. It does not authenticate the voice channel by itself.
public enum ConfirmationResponseEvaluator {
    private static let approvalPhrases: Set<String> = [
        "sim", "pode", "pode sim", "sim pode", "confirma", "confirmo", "confirmado", "aprovo", "aprovado",
        "autorizo", "autorizado", "yes", "yes confirm", "confirm", "confirmed", "approve", "approved",
        "allow", "allowed", "go ahead", "proceed",
        "是", "是的", "好", "好的", "可以", "行", "确认", "确定", "同意", "允许", "批准", "执行", "继续",
    ]

    private static let rejectionPhrases: Set<String> = [
        "nao", "não", "nao pode", "não pode", "cancela", "cancelar", "cancele", "recuso", "recusar",
        "para", "pare", "parar", "interrompe", "interrompa", "no", "do not", "don't", "cancel", "stop", "reject", "rejected",
        "不", "不是", "不要", "别", "不用", "不行", "取消", "算了", "拒绝", "停止", "停下", "否",
    ]

    /// Returns whether normalized text is an eligible approval for this evaluation.
    ///
    /// High-risk voice approval is parameterized: the text must repeat every critical term supplied
    /// by trusted caller code. Without those terms the evaluator fails closed for high risk.
    public static func isApprovalText(
        _ normalized: String,
        evaluation: SafetyEvaluation,
        expectedTerms: [String]
    ) -> Bool {
        let text = sayingTheTerms(normalized, expectedTerms)
        guard !text.isEmpty, evaluation.voiceConfirmationAllowed, !evaluation.requiresPhysicalConfirmation else { return false }
        guard !isRejectionText(text) else { return false }

        if evaluation.risk == .high {
            let terms = expectedTerms.map { SafetyTextAnalysis.normalized($0) }.filter { !$0.isEmpty }
            guard !terms.isEmpty else { return false }
            guard terms.allSatisfy({ text.contains($0) }) else { return false }
            return containsApprovalIntent(text)
        }

        return containsApprovalIntent(text)
    }

    /// `text` with every form or synonym of a critical term's verb written as the term: "pode mandar" says "enviar" as well
    /// as "pode enviar" does.
    public static func sayingTheTerms(_ text: String, _ terms: [String]) -> String {
        let families = terms.compactMap { term -> (term: String, verbs: Set<String>, chinese: [String])? in
            switch SafetyTextAnalysis.normalized(term) {
            case "enviar": (term, ActionVerbs.send.union(ActionVerbs.forward), ["发送", "发出去", "发出", "发布", "回复", "转发", "提交"])
            case "pagar": (term, ActionVerbs.pay, ["付款", "支付", "购买", "下单", "转账", "结算", "订阅", "买"])
            case "apagar": (term, ActionVerbs.delete.union(ActionVerbs.empty), ["删除", "删掉", "清除", "清空", "抹掉", "移到废纸篓"])
            case "fechar": (term, ActionVerbs.close.union(ActionVerbs.quit), ["关闭", "关掉", "退出"])
            case "comando": (term, ActionVerbs.install, ["命令", "执行", "安装", "运行"])
            case "compartilhar": (term, ["share", "compartilhar"], ["分享", "共享", "允许", "授权"])
            default: nil
            }
        }
        let normalized = SafetyTextAnalysis.normalized(text)
        var words = normalized.split(separator: " ").map { word -> String in
            let token = String(word)
            if let family = families.first(where: { $0.verbs.contains(token) || $0.chinese.contains(token) }) {
                return family.term
            }
            return token
        }
        for family in families where family.chinese.contains(where: { normalized.contains($0) }) {
            if !words.contains(family.term) { words.append(family.term) }
        }
        return words.joined(separator: " ")
    }

    /// Returns whether normalized text is a safe rejection, cancellation or stop command.
    public static func isRejectionText(_ normalized: String) -> Bool {
        let text = SafetyTextAnalysis.normalized(normalized)
        guard !text.isEmpty else { return false }
        if rejectionPhrases.contains(text) { return true }
        let chineseRejections = ["不要", "别", "取消", "算了", "不行", "拒绝", "不用", "停止", "不确认", "不同意", "不删", "不付"]
        if chineseRejections.contains(where: { text.contains($0) }) { return true }
        let tokens = wordTokens(text)
        let exactRejectionTokens: Set<String> = [
            "nao", "no", "cancela", "cancelar", "cancele", "cancel", "recuso", "recusar",
            "interrompe", "interrompa", "stop", "reject", "rejected",
        ]
        if tokens.contains(where: { exactRejectionTokens.contains($0) }) { return true }
        let startsWithStopCommand = tokens.first == "para" || tokens.first == "pare" || tokens.first == "parar"
            || tokens.first == "nao" || tokens.first == "no"
        return startsWithStopCommand || text.contains(" do not ") || text.contains(" don't ")
    }

    private static func containsApprovalIntent(_ text: String) -> Bool {
        if approvalPhrases.contains(text) { return true }
        let chineseApprovals = ["确认", "确定", "好的", "是的", "可以", "同意", "允许", "批准", "执行", "继续", "好吧", "行"]
        if chineseApprovals.contains(where: { text.contains($0) }) { return true }
        let tokens = wordTokens(text)
        let approvalTokens: Set<String> = [
            "sim", "pode", "confirma", "confirmo", "confirmado", "aprovo", "aprovado",
            "autorizo", "autorizado", "yes", "confirm", "confirmed", "approve", "approved", "allow", "allowed",
        ]
        return tokens.contains(where: { approvalTokens.contains($0) })
            || text.contains("go ahead")
    }

    private static func wordTokens(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}
