import Foundation
import CPMDiveCore

/// 单步动作携带的预期结果与副作用属性，用于在执行循环与执行器之间按效果决策下一步。
public struct ActionExpectation: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case readOnlyNavigation
        case targetAreaReady
        case valueChange
        case mutatingSaveOrDownload
    }

    public var kind: Kind
    /// 是否有外部副作用（下载/保存/写入/提交）。
    public var hasSideEffect: Bool
    /// 预期出现在目标区域或回读中的关键标识（如目标标题、版本号、文件名或数值）。
    public var expectedMarker: String?
    /// 最近一个已验证里程碑标识（发现误入错误页面/文件时回退至此重新选候选）。
    public var lastVerifiedCheckpoint: String?

    public init(
        kind: Kind,
        hasSideEffect: Bool,
        expectedMarker: String? = nil,
        lastVerifiedCheckpoint: String? = nil
    ) {
        self.kind = kind
        self.hasSideEffect = hasSideEffect
        self.expectedMarker = expectedMarker
        self.lastVerifiedCheckpoint = lastVerifiedCheckpoint
    }
}

/// 动作执行后结合界面观测与授权状态收集到的客观信号。
public struct PostActionObservation: Equatable, Sendable {
    public var isAuthorized: Bool
    public var identityValid: Bool
    public var safetyBlocked: Bool
    public var executionTimedOut: Bool
    public var effectConfirmed: Bool
    /// 明确证明上次动作未产生任何副作用（例如动作前身份校验失败被拦截，或系统确认未发出事件）。
    public var provedNoEffect: Bool
    public var pageStillLoading: Bool
    /// 仅出现无关动画（广告/轮播）而目标区域未变。
    public var onlyUnrelatedAnimation: Bool
    /// 落地页面或文件与目标不匹配。
    public var wrongTargetMatched: Bool
    /// 针对只读步骤已尝试过的无进展次数（0 = 首次无进展，1 = 重定位后仍无进展，>= 2 = 换方法后仍无进展）。
    public var readOnlyNoProgressAttempts: Int
    /// 针对加载中已重读次数与上限。
    public var loadingRecheckAttempts: Int
    public var maxLoadingRechecks: Int

    public init(
        isAuthorized: Bool = true,
        identityValid: Bool = true,
        safetyBlocked: Bool = false,
        executionTimedOut: Bool = false,
        effectConfirmed: Bool = false,
        provedNoEffect: Bool = false,
        pageStillLoading: Bool = false,
        onlyUnrelatedAnimation: Bool = false,
        wrongTargetMatched: Bool = false,
        readOnlyNoProgressAttempts: Int = 0,
        loadingRecheckAttempts: Int = 0,
        maxLoadingRechecks: Int = 3
    ) {
        self.isAuthorized = isAuthorized
        self.identityValid = identityValid
        self.safetyBlocked = safetyBlocked
        self.executionTimedOut = executionTimedOut
        self.effectConfirmed = effectConfirmed
        self.provedNoEffect = provedNoEffect
        self.pageStillLoading = pageStillLoading
        self.onlyUnrelatedAnimation = onlyUnrelatedAnimation
        self.wrongTargetMatched = wrongTargetMatched
        self.readOnlyNoProgressAttempts = readOnlyNoProgressAttempts
        self.loadingRecheckAttempts = loadingRecheckAttempts
        self.maxLoadingRechecks = max(1, maxLoadingRechecks)
    }
}

/// 按动作效果推导出的下一步唯一确定性指令。
public enum NextStepDecision: Equatable, Sendable {
    /// 效果已证实，继续下一步。
    case proceed
    /// 页面仍在加载：等待目标区域相关变化并限时重读（忽略无关广告动画）。
    case waitForTargetAreaAndReread(remainingAttempts: Int)
    /// 只读步骤无进展第 1 次：重新定位目标再试。
    case relocateOnce
    /// 只读步骤无进展第 2 次：换一种操作方法再试。
    case switchMethodOnce
    /// 副作用操作已发出但超时（含 AX 超时）：只读核对实际结果，绝不直接再点/再保存一次。
    case readOnlyVerifySideEffect(message: String)
    /// 命中错误页面或错误文件：回退到最近已验证步骤重新选择候选。
    case rollbackToVerifiedCheckpoint(checkpoint: String, message: String)
    /// 仅证明上次确实未产生效果时，允许安全重试一次。
    case retryUnappliedStep
    /// 停止并向用户说明原因（安全拦截、取消、不确定状态或耗尽有限重试）。
    case pauseAndReport(reason: String)
}

/// 部分完成时给用户的结构化交代：已完成项、缺失项与需要用户做的最小动作。
public struct PartialCompletionReport: Equatable, Sendable {
    public var completedItems: [String]
    public var missingItems: [String]
    public var minimalUserAction: String

    public init(completedItems: [String], missingItems: [String], minimalUserAction: String) {
        self.completedItems = completedItems
        self.missingItems = missingItems
        self.minimalUserAction = minimalUserAction
    }

    public func formattedMessage(chinese: Bool = true) -> String {
        let doneText = completedItems.isEmpty ? (chinese ? "无" : "none") : completedItems.joined(separator: "、")
        let missingText = missingItems.isEmpty ? (chinese ? "无" : "none") : missingItems.joined(separator: "、")
        if chinese {
            return "已完成：\(doneText)；缺失：\(missingText)；请你协助：\(minimalUserAction)"
        }
        return "Completed: \(doneText); Missing: \(missingText); Next minimal action: \(minimalUserAction)"
    }
}

/// 按效果决定下一步的核心策略（06.1 / 06.2）：
/// 1. 确定性证据优先，模型判断绝不能推翻明确失败、超时不明或安全拦截；
/// 2. 只有明确证明上次未产生效果时才允许重试，AX 超时或保存超时绝不直接再点一次。
public enum ActionEffectPolicy: Sendable {
    public static func decideNextStep(
        expectation: ActionExpectation,
        observation: PostActionObservation
    ) -> NextStepDecision {
        // 1. 最高优先级：安全拦截或授权撤销，立刻停止。
        if observation.safetyBlocked {
            return .pauseAndReport(reason: appText(
                "Bloqueado por regra de segurança.",
                "Blocked by safety policy.",
                chinese: "操作已被安全规则拦截，已停止执行。"
            ))
        }
        if !observation.isAuthorized {
            return .pauseAndReport(reason: appText(
                "Execução cancelada ou sem autorização.",
                "Execution is no longer authorized.",
                chinese: "执行授权已撤销或任务已停止，不再继续操作。"
            ))
        }

        // 2. 副作用操作或 AX 超时：绝不能直接再点/再保存一次，只能只读核对结果。
        if observation.executionTimedOut {
            if expectation.hasSideEffect || !observation.provedNoEffect {
                return .readOnlyVerifySideEffect(message: appText(
                    "A ação expirou; verifique o resultado apenas por leitura sem repetir.",
                    "Action timed out; verify outcome read-only without repeating the click or save.",
                    chinese: "操作已发出但响应超时，先只读核对实际结果，禁止直接再次点击或第二次保存。"
                ))
            }
            return .retryUnappliedStep
        }

        // 3. 落地到错误页面或错误文件 -> 回到最近已验证步骤重新选候选。
        if observation.wrongTargetMatched {
            let cp = expectation.lastVerifiedCheckpoint ?? "last_verified_step"
            return .rollbackToVerifiedCheckpoint(
                checkpoint: cp,
                message: appText(
                    "Página ou arquivo incorreto; voltando ao último passo verificado.",
                    "Wrong page or file; rolling back to the last verified step.",
                    chinese: "检测到进入错误页面或文件，已回到最近已验证步骤（\(cp)）重新选择候选。"
                )
            )
        }

        // 4. 动作前或动作后目标身份失效且证明未产生效果 -> 可重新定位或安全重试。
        if !observation.identityValid {
            if observation.provedNoEffect && !expectation.hasSideEffect {
                return .relocateOnce
            }
            return .pauseAndReport(reason: appText(
                "Identidade do alvo mudou antes de confirmar o efeito.",
                "Target identity changed before confirming the effect.",
                chinese: "目标界面身份已变化且无法确认是否产生副作用，已暂停操作。"
            ))
        }

        // 5. 页面加载中（忽略无关广告动画）：限时等待并重读目标区域。
        if observation.pageStillLoading {
            let remaining = observation.maxLoadingRechecks - observation.loadingRecheckAttempts
            if remaining > 0 {
                return .waitForTargetAreaAndReread(remainingAttempts: remaining)
            }
            return .pauseAndReport(reason: appText(
                "A página continuou carregando além do limite.",
                "Page remained loading past the bounded wait.",
                chinese: "目标区域在限时等待后仍未就绪，已暂停并保留当前状态。"
            ))
        }

        // 6. 已证实达成预期效果。
        if observation.effectConfirmed {
            return .proceed
        }

        // 7. 未见进展：区分副作用与只读步骤。
        if expectation.hasSideEffect {
            if observation.provedNoEffect {
                return .retryUnappliedStep
            }
            return .readOnlyVerifySideEffect(message: appText(
                "Não foi possível confirmar o efeito da escrita; verifique antes de continuar.",
                "Could not confirm write side effect; verify read-only before continuing.",
                chinese: "写入或保存结果尚不明确，请先只读核对结果，不得重复提交。"
            ))
        }

        // 只读步骤无进展（含仅见无关广告动画）：试一次重新定位 -> 再换一次方法 -> 仍无进展在有限次数内退出。
        switch observation.readOnlyNoProgressAttempts {
        case 0:
            return .relocateOnce
        case 1:
            return .switchMethodOnce
        default:
            return .pauseAndReport(reason: appText(
                "Sem progresso após reposicionar e trocar o método.",
                "No progress after relocating and trying an alternative method.",
                chinese: "只读步骤在重新定位并更换方法后仍无进展，已在有限次数内安全暂停。"
            ))
        }
    }

    /// 融合确定性证据与模型验收结论：确定性失败、未核实或安全拦截拥有最终权威，模型不得推翻。
    public static func reconcile(
        deterministic: CompletionVerdict,
        modelVerdict: CompletionVerdict?,
        safetyBlocked: Bool = false
    ) -> CompletionVerdict {
        if safetyBlocked {
            return .blocked(reason: appText(
                "Bloqueado por regra de segurança.",
                "Blocked by safety policy.",
                chinese: "步骤被安全规则拦截，模型判断不得放行完成。"
            ))
        }
        switch deterministic {
        case .blocked, .incomplete, .unverified:
            return deterministic
        case .verified:
            return modelVerdict ?? .verified
        }
    }
}

/// 专用流程退出后是否允许回退到通用循环的边界判定（06.3）：
/// - 前置条件不满足且尚未产生效果 -> 允许转回通用循环；
/// - 已写入或提交 -> 先只读核对结果，不盲切通道；
/// - 安全拦截、用户拒绝或停止 -> 严格禁止切换通道继续执行。
public enum DedicatedPipelineExitDecision: Equatable, Sendable {
    case fallbackToGeneralLoop
    case verifyExistingSideEffectFirst
    case stopAndReport(SessionTurnOutcome)
}

public enum DedicatedPipelineExitPolicy: Sendable {
    public static func decide(
        outcome: SessionTurnOutcome,
        preconditionUnmet: Bool,
        sideEffectDispatchedOrWritten: Bool
    ) -> DedicatedPipelineExitDecision {
        // 安全拦截、取消或已完成：严禁切换通道继续执行。
        switch outcome {
        case .blocked, .cancelled, .completed, .answered, .asked:
            return .stopAndReport(outcome)
        case .unverified:
            return .verifyExistingSideEffectFirst
        case .failed, .stepLimitReached, .noAction:
            if sideEffectDispatchedOrWritten {
                return .verifyExistingSideEffectFirst
            }
            if preconditionUnmet {
                return .fallbackToGeneralLoop
            }
            return .stopAndReport(outcome)
        }
    }
}
