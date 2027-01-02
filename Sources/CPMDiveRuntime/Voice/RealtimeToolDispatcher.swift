import Foundation
import CPMDiveCore

/// 实时会话中触发目标变更的输入来源可信度。
public enum TrustedUserInputSource: String, Equatable, Hashable, Codable, Sendable {
    /// 经麦克风语音活动门限确认的真实用户人声。
    case trustedVoice
    /// 经由本地 UI 显式提交的用户文本指令。
    case trustedText
    /// 语音通道无法确认发言来源（如来源不明的声道或未关联到用户说话事件）。
    case unverifiedVoice
    /// 来自网页正文、页面弹窗或外部不可信文本（严禁更改任务目标）。
    case untrustedPageContent
}

/// 实时调度中对新指令意图的分类。
public enum RealtimeDirectiveKind: String, Equatable, Hashable, Codable, Sendable {
    /// 立即停止/暂停（“先停一下”“停”“暂停”“取消这个任务”）。
    case pauseOrStop
    /// 仅停止语音播报但保留当前任务继续执行（“别说了，继续做”“安静点，继续”）。
    case muteSpeechOnly
    /// 改口/追加或修正条件（“改存到桌面”“只要中文版”“换成 X8”“再加上版本号”）。
    case amendment
    /// 同一句内同时要求继续并修改目标或约束（“继续，改成看 GitHub Star，预算不变”）：必须先合并改口升级版本再继续。
    case resumeAndAmend
    /// 仅查询当前任务进度（“现在到哪了？”）：只读状态快照，不中断原任务、不读前台选区。
    case progressQuery
    /// 核对现状并继续当前任务（“继续”“接着”）。
    case continueExisting
    /// 显式切换为全新任务（“换个任务”“新任务”）。
    case switchNewTask
    /// 普通新请求。
    case normalRequest
    /// 与进行中任务关系不明，需先请用户明确。
    case ambiguous
}

/// 实时工具调度的纯函数分类器：区分停止、仅闭嘴继续、改口、继续、换任务与关系不明指令。
public enum RealtimeDirectiveClassifier: Sendable {
    public static func classify(_ rawText: String, hasActiveTask: Bool) -> RealtimeDirectiveKind {
        let lower = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .ambiguous }

        // D2.1：先区分“打断播报但继续做”和“停止桌面操作”。
        let muteSpeechCues = [
            "别说了", "闭嘴", "安静点", "不用说了", "别念了", "停止播报", "别播报",
            "stop talking", "be quiet", "mute speech", "shut up",
        ]
        if muteSpeechCues.contains(where: { lower.contains($0) }) {
            return .muteSpeechOnly
        }

        let stopCues = [
            "先停一下", "停一下", "停止", "先停", "别动", "暂停", "取消任务", "取消这个任务", "停下来",
            "stop now", "hold on", "pause task", "cancel task",
        ]
        if lower == "停" || lower == "stop" || lower == "pause" || stopCues.contains(where: { lower.contains($0) }) {
            return .pauseOrStop
        }

        let switchCues = [
            "换个任务", "换一个任务", "新任务", "做另一个", "别做这个了", "改做别的",
            "switch task", "new task", "different task",
        ]
        if switchCues.contains(where: { lower.contains($0) }) {
            return .switchNewTask
        }

        let progressCues = [
            "现在到哪了", "你找到哪了", "做到哪了", "进度怎么样", "进展如何", "到哪一步了", "好了吗",
            "where are you", "what is the progress", "status update",
        ]
        if hasActiveTask && progressCues.contains(where: { lower.contains($0) }) {
            return .progressQuery
        }

        let continueCues = [
            "继续", "接着", "往下做", "继续吧", "继续执行", "continue", "resume", "keep going",
        ]
        let amendmentCues = [
            "只要", "改存到", "改为", "改成", "改看", "换到", "换成", "改到", "改找", "不要英文", "改成中文", "只要中文",
            "存到桌面", "放到桌面", "改名为", "改成桌面", "而是", "改为存", "再加上", "追加", "把版本号加进",
            "预算不变", "别加钱", "不要加钱", "必须", "天内到齐", "内到齐", "希望大家", "其他不变",
            "only chinese", "instead", "save to desktop", "change to", "make it ", "also add", "switch to ",
        ]
        let startsWithContinue = continueCues.contains(where: { lower == $0 || lower.hasPrefix($0) })
        let hasAmendment = amendmentCues.contains(where: { lower.contains($0) })

        // 修复 P0 关键优先级：当“继续”与改口/新约束出现在同一句（如“继续，改成看 GitHub Star，预算不变”）时，
        // 绝不可被纯 continue 吞掉改口，必须先合并目标与约束升级 revision 再继续。
        if startsWithContinue && hasAmendment {
            return .resumeAndAmend
        }
        if startsWithContinue {
            return .continueExisting
        }
        if hasActiveTask && hasAmendment {
            return .amendment
        }

        if hasActiveTask {
            // 简短指代且未指明目标/关系的模糊表达，先问清再执行冲突写入。
            let ambiguousCues = ["那个", "这个吧", "换一下", "弄那个", "do that", "that one"]
            if lower.count <= 8 && ambiguousCues.contains(where: { lower.contains($0) }) {
                return .ambiguous
            }
        }
        return .normalRequest
    }
}
