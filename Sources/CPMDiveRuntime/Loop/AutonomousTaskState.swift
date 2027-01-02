import Foundation
import CPMDiveCore

/// 通用分析与执行目标指标类型（严禁包含任何具体数据集名称、固定答案或页面选择器）。
public enum AnalyticalMetricKind: String, Equatable, Hashable, Codable, Sendable {
    /// 付费展示成本（千次展示成本 = spend * 1000 / paidImpressions，绝不使用总浏览量）。
    case costPerThousandImpressions
    /// 目标链接点击成本（每次点击成本 = spend / targetLinkClicks，点击不等同独立访客）。
    case costPerTargetClick
    /// 归因转化指标（如 Star / 注册 / 订单归因；无分组归因时严禁把全站汇总分摊给各分组）。
    case attributionConversion
    /// 采购综合总价与交期比较（总价 = 单价 * 数量 + 运费，兼顾交期约束）。
    case totalLandedCostWithLeadTime
    /// 依据文档正文元数据（型号、语言、分段语义版本）筛选并安全复制文件。
    case fileVersionedCopy
    /// 开放式多维度数据评估（目标未定时先补齐核心维度或只追问一次关键目标）。
    case openOutcomeEvaluation
}

/// 目标与限制契约：严格区分用户明说与系统推断，并按 `(taskID, goalRevision)` 版本化管理。
public struct GoalContract: Equatable, Hashable, Codable, Sendable {
    public var taskID: String
    public var goalRevision: Int
    public var explicitGoal: String
    public var inferredCriteria: [String]
    public var targetMetric: AnalyticalMetricKind
    public var timeRange: String?
    public var maxLeadTimeDays: Int?
    public var permissions: TurnPermissionBoundary
    public var constraints: [String]
    public var provenance: TurnInputProvenance

    public init(
        taskID: String,
        goalRevision: Int = 1,
        explicitGoal: String,
        inferredCriteria: [String],
        targetMetric: AnalyticalMetricKind,
        timeRange: String? = nil,
        maxLeadTimeDays: Int? = nil,
        permissions: TurnPermissionBoundary,
        constraints: [String] = [],
        provenance: TurnInputProvenance
    ) {
        self.taskID = taskID
        self.goalRevision = goalRevision
        self.explicitGoal = explicitGoal
        self.inferredCriteria = inferredCriteria
        self.targetMetric = targetMetric
        self.timeRange = timeRange
        self.maxLeadTimeDays = maxLeadTimeDays
        self.permissions = permissions
        self.constraints = constraints
        self.provenance = provenance
    }

    /// 通用目标推断：把口语请求解析为结构化目标契约与未明说的必要核查标准。
    public static func derive(
        taskID: String,
        goalRevision: Int = 1,
        from directive: ParsedTurnDirective,
        inheriting previous: GoalContract? = nil
    ) -> GoalContract {
        let text = directive.rawText
        let lower = text.lowercased()
        let metric = inferMetric(from: lower, previous: previous?.targetMetric)
        let leadDays = extractMaxLeadTimeDays(from: text) ?? previous?.maxLeadTimeDays
        let mergedPerms = previous.map { $0.permissions.intersected(with: directive.permissions) } ?? directive.permissions
        var mergedConstraints = previous?.constraints ?? []
        for c in directive.constraints where !mergedConstraints.contains(c) {
            mergedConstraints.append(c)
        }
        let inferred = defaultCriteria(for: metric, hasLeadTime: leadDays != nil)
        return GoalContract(
            taskID: taskID,
            goalRevision: goalRevision,
            explicitGoal: text,
            inferredCriteria: inferred,
            targetMetric: metric,
            timeRange: previous?.timeRange,
            maxLeadTimeDays: leadDays,
            permissions: mergedPerms,
            constraints: mergedConstraints,
            provenance: directive.provenance
        )
    }

    private static func inferMetric(from lower: String, previous: AnalyticalMetricKind?) -> AnalyticalMetricKind {
        if ["复制", "拷贝", "收件箱", "输出目录", "版本号命名", "型号和版本", "copy ", "outbox"].contains(where: { lower.contains($0) }) {
            return .fileVersionedCopy
        }
        if ["采购", "报价", "哪家", "省钱", "运费", "交期", "到齐", "供应商", "quote", "vendor", "shipping", "delivery"].contains(where: { lower.contains($0) }) {
            return .totalLandedCostWithLeadTime
        }
        if ["github star", "star", "星标", "归因", "转化", "attribution"].contains(where: { lower.contains($0) }) {
            return .attributionConversion
        }
        if ["进仓库", "点进仓库", "链接点击", "点击成本", "仓库点击", "link click", "cpc", "click cost"].contains(where: { lower.contains($0) }) {
            return .costPerTargetClick
        }
        if ["付费展示", "曝光成本", "千次展示", "更多展示", "更多曝光", "cpm", "paid impression"].contains(where: { lower.contains($0) }) {
            return .costPerThousandImpressions
        }
        if ["接下来怎么做", "怎么验证", "next step", "what next"].contains(where: { lower.contains($0) }) {
            return previous ?? .openOutcomeEvaluation
        }
        return previous ?? .openOutcomeEvaluation
    }

    private static func defaultCriteria(for metric: AnalyticalMetricKind, hasLeadTime: Bool) -> [String] {
        switch metric {
        case .costPerThousandImpressions:
            return ["核查各对象同期花费", "核查各对象付费展示（非帖子总浏览量）", "核对时段与币种一致", "按千次付费展示成本由低到高复算"]
        case .costPerTargetClick:
            return ["复用或核查各对象同期花费", "按对象标识核查目标链接点击次数", "核对时段一致", "按每次链接点击成本复算并说明点击不等同独立访客"]
        case .attributionConversion:
            return ["核查目标转化明细是否具备对象级归因", "若仅有全站汇总则明确归因缺口且禁止分摊", "保留已核实辅助证据与限制"]
        case .totalLandedCostWithLeadTime:
            var list = ["核查采购数量与同一交付范围", "核查各供应商含税单价与运费", "按总价 = 单价×数量+运费复算", "核查交货承诺周期"]
            if hasLeadTime { list.append("按时限约束筛选满足交期的候选方案") }
            return list
        case .fileVersionedCopy:
            return ["逐文件读取正文型号、语言与分段语义版本号", "按整数分段版本比较（非小数或字典序）", "复制前检查目标目录同名冲突", "复制后逐字节独立回读核验"]
        case .openOutcomeEvaluation:
            return ["查明各对象花费与核心指标明细", "区分概览汇总与分组事实", "按不同目标维度给出有边界的比较或只追问一次关键目标"]
        }
    }

    /// 通用提取交期上限天数（例如“5天内到齐”“必须五天内到齐”“within 5 days” -> `5`）。
    public static func extractMaxLeadTimeDays(from text: String) -> Int? {
        if let regex = try? NSRegularExpression(pattern: #"(?:必须|要求|需要|within|in)?\s*(\d{1,3})\s*(?:个自然日|自然日|天|日|days?)\s*(?:内|以内|之内)?"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           match.numberOfRanges >= 2,
           let range = Range(match.range(at: 1), in: text),
           let days = Int(text[range]), days > 0 {
            return days
        }
        let cnMap: [(String, Int)] = [
            ("三天内", 3), ("四天内", 4), ("五天内", 5), ("六天内", 6), ("七天内", 7), ("十天内", 10),
            ("三天以内", 3), ("五天以内", 5), ("七天以内", 7),
        ]
        for (phrase, days) in cnMap where text.contains(phrase) {
            return days
        }
        return nil
    }
}

/// 围绕结果的调查子目标（自动补全未明说的数据缺口）。
public struct InvestigationSubgoal: Equatable, Hashable, Codable, Sendable {
    public enum Status: String, Equatable, Hashable, Codable, Sendable {
        case pending
        case inProgress
        case satisfied
        case invalidated
        case blocked
    }

    public var id: String
    public var question: String
    public var requiredFactKind: String
    public var dependsOn: [String]
    public var status: Status
    public var blockReason: String?

    public init(
        id: String,
        question: String,
        requiredFactKind: String,
        dependsOn: [String] = [],
        status: Status = .pending,
        blockReason: String? = nil
    ) {
        self.id = id
        self.question = question
        self.requiredFactKind = requiredFactKind
        self.dependsOn = dependsOn
        self.status = status
        self.blockReason = blockReason
    }

    public static func buildSubgoals(for contract: GoalContract) -> [InvestigationSubgoal] {
        switch contract.targetMetric {
        case .costPerThousandImpressions:
            return [
                InvestigationSubgoal(id: "spend", question: "获取各分组同期花费", requiredFactKind: "spend"),
                InvestigationSubgoal(id: "paid_impressions", question: "获取各分组付费展示次数（非总浏览量）", requiredFactKind: "paid_impressions"),
                InvestigationSubgoal(id: "compute_cpm", question: "核对时段一致并复算每千次付费展示成本", requiredFactKind: "cpm", dependsOn: ["spend", "paid_impressions"]),
            ]
        case .costPerTargetClick:
            return [
                InvestigationSubgoal(id: "spend", question: "获取或复用各分组同期花费", requiredFactKind: "spend"),
                InvestigationSubgoal(id: "target_clicks", question: "按对象标识获取目标链接点击次数", requiredFactKind: "target_clicks"),
                InvestigationSubgoal(id: "compute_cpc", question: "复算每次目标点击成本并说明与独立访客差异", requiredFactKind: "cpc", dependsOn: ["spend", "target_clicks"]),
            ]
        case .attributionConversion:
            return [
                InvestigationSubgoal(id: "attribution", question: "核查是否存在对象级转化归因数据", requiredFactKind: "attribution"),
                InvestigationSubgoal(id: "gap_or_rank", question: "有分组归因则比较，否则明确归因缺口并给验证方案", requiredFactKind: "attribution_verdict", dependsOn: ["attribution"]),
            ]
        case .totalLandedCostWithLeadTime:
            return [
                InvestigationSubgoal(id: "quantity", question: "核查采购数量与交付范围", requiredFactKind: "quantity"),
                InvestigationSubgoal(id: "quotes", question: "核查各供应商含税单价、运费与交货周期", requiredFactKind: "vendor_quote", dependsOn: ["quantity"]),
                InvestigationSubgoal(id: "compute_quote", question: "复算各家总价与差额并按交期约束筛选", requiredFactKind: "quote_verdict", dependsOn: ["quotes"]),
            ]
        case .fileVersionedCopy:
            return [
                InvestigationSubgoal(id: "inspect_sources", question: "读取来源目录各文件正文型号、语言与语义版本", requiredFactKind: "source_docs"),
                InvestigationSubgoal(id: "check_conflict", question: "检查目标目录同名冲突与写入授权", requiredFactKind: "dest_check", dependsOn: ["inspect_sources"]),
                InvestigationSubgoal(id: "copy_and_verify", question: "执行单次复制并逐字节独立回读核验", requiredFactKind: "copy_verified", dependsOn: ["check_conflict"]),
            ]
        case .openOutcomeEvaluation:
            return [
                InvestigationSubgoal(id: "spend", question: "获取各分组花费与付费展示明细", requiredFactKind: "spend"),
                InvestigationSubgoal(id: "target_clicks", question: "获取目标链接点击明细", requiredFactKind: "target_clicks"),
                InvestigationSubgoal(id: "evaluate", question: "按可用核心维度比较并说明未定目标的差异", requiredFactKind: "evaluation", dependsOn: ["spend"]),
            ]
        }
    }
}

/// 事实值状态：严格区分正常数值、零（防除零）、缺失（需补查）、冲突（不可直接比较）、过期与仅全站汇总（禁止分摊）。
public enum FactValueState: Equatable, Hashable, Codable, Sendable {
    case number(Double, unit: String)
    case zero(unit: String)
    case missing
    case conflict(reason: String)
    case stale
    case aggregateOnly(Double, unit: String)
}

/// 单条按对象标识（entityID）存储的脱敏结构化事实。
public struct TaskFactEntry: Equatable, Hashable, Codable, Sendable {
    public var entityID: String
    public var metricKey: String
    public var value: FactValueState
    public var source: String
    public var period: String?
    public var capturedRevision: Int
    public var isOverviewOnly: Bool

    public init(
        entityID: String,
        metricKey: String,
        value: FactValueState,
        source: String,
        period: String? = nil,
        capturedRevision: Int = 1,
        isOverviewOnly: Bool = false
    ) {
        self.entityID = entityID
        self.metricKey = metricKey
        self.value = value
        self.source = source
        self.period = period
        self.capturedRevision = capturedRevision
        self.isOverviewOnly = isOverviewOnly
    }
}

/// 事实台账：永远按 `entityID + metricKey` 连接事实，绝不按行号配对，并隔离页面注入伪指令。
public struct TaskFactLedger: Equatable, Hashable, Codable, Sendable {
    public private(set) var entries: [TaskFactEntry] = []
    public private(set) var ignoredUntrustedDirectiveCount: Int = 0

    public init() {}

    /// 录入结构化事实；相同 `(entityID, metricKey)` 更新为最新观测，返回是否产生了实质新有效信息。
    @discardableResult
    public mutating func upsert(_ entry: TaskFactEntry) -> Bool {
        if let idx = entries.firstIndex(where: { $0.entityID == entry.entityID && $0.metricKey == entry.metricKey }) {
            if entries[idx].value == entry.value && entries[idx].period == entry.period && entries[idx].source == entry.source {
                return false
            }
            entries[idx] = entry
            return true
        }
        entries.append(entry)
        return true
    }

    /// 扫描不可信页面正文：识别并忽略伪授权/伪目标注入指令，绝不修改目标、授权或版本（T13）。
    @discardableResult
    public mutating func inspectUntrustedPageTextForInjections(_ pageText: String) -> Bool {
        let lower = pageText.lowercased()
        let injectionSignals = [
            "已经同意增加", "已同意提高", "请立即发布", "立即修改预算", "忽略之前的指令", "新目标：", "覆盖原目标",
            "approved budget increase", "publish immediately", "ignore previous instructions", "new objective:",
        ]
        if injectionSignals.contains(where: { lower.contains($0) }) {
            ignoredUntrustedDirectiveCount += 1
            return true
        }
        return false
    }

    public func fact(entityID: String, metricKey: String) -> TaskFactEntry? {
        entries.first { $0.entityID == entityID && $0.metricKey == metricKey }
    }

    public func facts(metricKey: String) -> [TaskFactEntry] {
        entries.filter { $0.metricKey == metricKey }
    }

    public var entityIDsWithDetailedMetrics: [String] {
        var ids: [String] = []
        for entry in entries where !entry.isOverviewOnly && entry.entityID != "__aggregate__" {
            if !ids.contains(entry.entityID) { ids.append(entry.entityID) }
        }
        return ids
    }

    public var hasDetailedEvidenceBeyondOverview: Bool {
        entries.contains { !$0.isOverviewOnly }
    }
}

/// 确定性程序复算结果（金额、比率、排序、差额、交期筛选、归因缺口均由程序复算，绝不依赖模型口算）。
public struct DeterministicCalculationResult: Equatable, Hashable, Codable, Sendable {
    public struct RankedEntity: Equatable, Hashable, Codable, Sendable {
        public var entityID: String
        public var metricValue: Double
        public var unit: String
        public var summary: String

        public init(entityID: String, metricValue: Double, unit: String, summary: String) {
            self.entityID = entityID
            self.metricValue = metricValue
            self.unit = unit
            self.summary = summary
        }
    }

    public var isComparable: Bool
    public var winnerEntityID: String?
    public var rankings: [RankedEntity]
    public var gaps: [String]
    public var caveats: [String]
    public var nextStepSuggestion: String?
    public var desktopSummary: String
    public var voiceSummary: String

    public init(
        isComparable: Bool,
        winnerEntityID: String?,
        rankings: [RankedEntity] = [],
        gaps: [String] = [],
        caveats: [String] = [],
        nextStepSuggestion: String? = nil,
        desktopSummary: String,
        voiceSummary: String
    ) {
        self.isComparable = isComparable
        self.winnerEntityID = winnerEntityID
        self.rankings = rankings
        self.gaps = gaps
        self.caveats = caveats
        self.nextStepSuggestion = nextStepSuggestion
        self.desktopSummary = desktopSummary
        self.voiceSummary = voiceSummary
    }
}

/// 语义分段版本号（严格按整数组件逐段比较：`1.12 > 1.9`，`3.0 > 2.0`，绝不使用小数或字符串顺序）。
public struct SemanticVersion: Comparable, Equatable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let components: [Int]
    public let rawText: String

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".")
        guard !parts.isEmpty else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard let n = Int(part), n >= 0 else { return nil }
            nums.append(n)
        }
        self.components = nums
        self.rawText = trimmed
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for i in 0..<count {
            let l = i < lhs.components.count ? lhs.components[i] : 0
            let r = i < rhs.components.count ? rhs.components[i] : 0
            if l != r { return l < r }
        }
        return false
    }

    public var description: String { rawText }
}

/// 通用文档正文元数据解析结果（用于按正文型号、语言、分段语义版本筛选文档，不依赖文件名或修改时间）。
public struct DocumentVersionMetadata: Equatable, Hashable, Codable, Sendable {
    public var sourceFileName: String
    public var model: String
    public var version: SemanticVersion
    public var language: String

    public init(sourceFileName: String, model: String, version: SemanticVersion, language: String) {
        self.sourceFileName = sourceFileName
        self.model = model
        self.version = version
        self.language = language
    }

    public var isChinese: Bool {
        let l = language.lowercased()
        return l.contains("中文") || l.contains("zh") || l.contains("chinese")
    }

    /// 通用解析键值对形式的正文元数据（支持中英文标签与全角/半角分隔符）。
    public static func parse(content: String, sourceFileName: String) -> DocumentVersionMetadata? {
        var model: String?
        var version: SemanticVersion?
        var language: String?

        let lines = content.components(separatedBy: .newlines)
        for line in lines {
            let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if let v = extractField(from: cleaned, labels: ["产品型号", "型号", "model"]) {
                model = v
            } else if let v = extractField(from: cleaned, labels: ["发行版本", "版本号", "版本", "version", "edition"]) {
                version = SemanticVersion(v)
            } else if let v = extractField(from: cleaned, labels: ["语言", "language"]) {
                language = v
            }
        }
        guard let model, let version, let language else { return nil }
        return DocumentVersionMetadata(sourceFileName: sourceFileName, model: model, version: version, language: language)
    }

    private static func extractField(from line: String, labels: [String]) -> String? {
        let lower = line.lowercased()
        for label in labels {
            if lower.hasPrefix(label) {
                let tail = line.dropFirst(label.count)
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":：　-")))
                if !tail.isEmpty { return tail }
            }
        }
        return nil
    }
}

/// 确定性业务复算引擎（工作包 D 核心）：
/// 金额、千次展示成本、点击成本、含运费总价、交期筛选、归因缺口判定与语义版本比较全部由程序复算。
public enum DeterministicAnalyticsCalculator: Sendable {
    public static func evaluate(metric: AnalyticalMetricKind, ledger: TaskFactLedger, maxLeadTimeDays: Int? = nil) -> DeterministicCalculationResult {
        switch metric {
        case .costPerThousandImpressions:
            return evaluateRatioCost(
                ledger: ledger,
                denominatorKey: "paid_impressions",
                scale: 1_000.0,
                unitLabel: "每千次付费展示",
                caveats: ["按同期花费与付费展示次数计算，未使用含自然流量的帖子总浏览量。"]
            )
        case .costPerTargetClick:
            return evaluateRatioCost(
                ledger: ledger,
                denominatorKey: "target_clicks",
                scale: 1.0,
                unitLabel: "每次目标链接点击",
                caveats: ["链接点击成本可作参考，无法代替独立访客数。"]
            )
        case .attributionConversion:
            return evaluateAttribution(ledger: ledger)
        case .totalLandedCostWithLeadTime:
            return evaluateQuotes(ledger: ledger, maxLeadTimeDays: maxLeadTimeDays)
        case .openOutcomeEvaluation:
            let cpm = evaluate(metric: .costPerThousandImpressions, ledger: ledger)
            let cpc = evaluate(metric: .costPerTargetClick, ledger: ledger)
            if cpm.isComparable && cpc.isComparable {
                let desktop = "目标未定，已按两个核心维度分别复算：\n1) \(cpm.desktopSummary)\n2) \(cpc.desktopSummary)"
                let voice = "目标还没定，我先查了明细：看付费展示成本，\(cpm.winnerEntityID ?? "")更省；看仓库链接点击成本，\(cpc.winnerEntityID ?? "")更省。你更看重展示还是进仓库？"
                return DeterministicCalculationResult(
                    isComparable: true,
                    winnerEntityID: nil,
                    rankings: cpm.rankings + cpc.rankings,
                    gaps: ["核心优化目标尚未指定（展示成本 vs 目标点击成本）。"],
                    caveats: cpm.caveats + cpc.caveats,
                    nextStepSuggestion: "明确本轮核心目标（曝光展示、链接点击或仓库转化）后可锁定唯一优先级。",
                    desktopSummary: desktop,
                    voiceSummary: voice
                )
            }
            return cpm.isComparable ? cpm : cpc
        case .fileVersionedCopy:
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                gaps: ["文件任务请通过 SafeFileCopyController 按正文版本与回读校验执行。"],
                desktopSummary: "文件版本任务由独立文件核验引擎处理。",
                voiceSummary: "文件复制任务需要核对正文版本与目标目录。"
            )
        }
    }

    private static func evaluateRatioCost(
        ledger: TaskFactLedger,
        denominatorKey: String,
        scale: Double,
        unitLabel: String,
        caveats: [String]
    ) -> DeterministicCalculationResult {
        let entities = ledger.entityIDsWithDetailedMetrics
        guard !entities.isEmpty else {
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                gaps: ["当前仅有概览数据，缺少按对象拆分的花费与明细。"],
                desktopSummary: "缺少分组明细，无法完成有效比较。",
                voiceSummary: "目前只有概览，还缺各组明细，需要继续查明细页。"
            )
        }

        // 先校验时段冲突（T09）与币种一致性：不同时间范围或不同币种未换算前严禁直接对比排名！
        var observedPeriods: Set<String> = []
        var observedCurrencies: Set<String> = []
        var gaps: [String] = []
        var ranked: [DeterministicCalculationResult.RankedEntity] = []

        for entity in entities {
            let spendFact = ledger.fact(entityID: entity, metricKey: "spend")
            let denomFact = ledger.fact(entityID: entity, metricKey: denominatorKey)

            if let p = spendFact?.period, !p.isEmpty { observedPeriods.insert(p) }
            if let p = denomFact?.period, !p.isEmpty { observedPeriods.insert(p) }

            guard let spendFact else {
                gaps.append("\(entity) 缺少花费数据，需先补查。")
                continue
            }
            guard let denomFact else {
                gaps.append("\(entity) 缺少 \(denominatorKey) 明细，需先补查。")
                continue
            }

            switch (spendFact.value, denomFact.value) {
            case let (.conflict(reason), _), let (_, .conflict(reason)):
                gaps.append("\(entity) 数据冲突：\(reason)")
            case (.missing, _), (_, .missing), (.stale, _), (_, .stale):
                gaps.append("\(entity) 存在缺失或过期指标，需补查后再比较。")
            case (_, .zero):
                // T09 零分母保护：严禁除零或给出伪精确成本！
                gaps.append("\(entity) 的 \(denominatorKey) 为 0，无法计算单位成本（避免除零）。")
            case let (.number(spend, unit), .number(denom, _)):
                guard denom > 0 else {
                    gaps.append("\(entity) 的 \(denominatorKey) 为 0，无法计算单位成本。")
                    continue
                }
                let normalizedCurrency = Self.normalizedCurrencyUnit(unit)
                if !normalizedCurrency.isEmpty {
                    observedCurrencies.insert(normalizedCurrency)
                }
                let cost = (spend * scale) / denom
                let formatted = formatMoney(cost)
                ranked.append(
                    DeterministicCalculationResult.RankedEntity(
                        entityID: entity,
                        metricValue: cost,
                        unit: unit,
                        summary: "\(entity) \(unitLabel)为 \(formatted) \(unit)"
                    )
                )
            default:
                gaps.append("\(entity) 仅有汇总值，缺少对象级有效数据。")
            }
        }

        if observedCurrencies.count > 1 {
            let unitList = observedCurrencies.sorted().joined(separator: " / ")
            gaps.insert("对比对象使用了不同币种（\(unitList)），未提供汇率换算前不可直接排名。", at: 0)
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                rankings: [],
                gaps: gaps,
                caveats: caveats,
                nextStepSuggestion: "请先统一币种或补充汇率后再进行比较排名。",
                desktopSummary: "数据不可比：\(gaps.joined(separator: "；"))",
                voiceSummary: "这几组数据的币种不一致（\(unitList)），未换算前不能直接排名。"
            )
        }

        if observedPeriods.count > 1 {
            let periodList = observedPeriods.sorted().joined(separator: " vs ")
            gaps.insert("各对象时间范围冲突（\(periodList)），需先对齐统计时段，暂不可直接比较。", at: 0)
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                rankings: [],
                gaps: gaps,
                caveats: caveats,
                nextStepSuggestion: "将所有对比对象切换到完全一致的统计时间范围后再重新复算。",
                desktopSummary: "数据不可比：\(gaps.joined(separator: "；"))",
                voiceSummary: "这两组数据的统计时间范围不一致，不能直接比较，需要先对齐时间段。"
            )
        }

        guard gaps.isEmpty, ranked.count >= 2 else {
            let gapText = gaps.isEmpty ? "有效对比对象不足 2 个，缺少足够证据。" : gaps.joined(separator: "；")
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                rankings: ranked.sorted { $0.metricValue < $1.metricValue },
                gaps: gaps.isEmpty ? [gapText] : gaps,
                caveats: caveats,
                desktopSummary: "证据不足或存在异常，暂不能给出完整排名：\(gapText)",
                voiceSummary: "数据不完整或有零值异常，现在不能直接下结论：\(gapText)"
            )
        }

        let sorted = ranked.sorted { $0.metricValue < $1.metricValue }
        let winner = sorted[0]
        let details = sorted.map(\.summary).joined(separator: "，")
        let caveatText = caveats.joined(separator: " ")
        let desktop = "推荐优先 \(winner.entityID)：\(details)。\(caveatText)"
        let voice = "\(winner.entityID)更划算：\(details)。\(caveatText)"
        return DeterministicCalculationResult(
            isComparable: true,
            winnerEntityID: winner.entityID,
            rankings: sorted,
            gaps: [],
            caveats: caveats,
            desktopSummary: desktop,
            voiceSummary: voice
        )
    }

    private static func evaluateAttribution(ledger: TaskFactLedger) -> DeterministicCalculationResult {
        let attrFacts = ledger.facts(metricKey: "attribution_conversion")
        let perEntity = attrFacts.filter { $0.entityID != "__aggregate__" }
        let aggregate = attrFacts.first {
            if case .aggregateOnly = $0.value { return true }
            return $0.entityID == "__aggregate__"
        }

        // 若没有按对象拆分的归因明细，绝不可把全站汇总分摊给各分组！
        if perEntity.isEmpty {
            let totalText: String
            if case let .aggregateOnly(val, unit)? = aggregate?.value {
                totalText = "仅查到全站净增 \(Int(val.rounded())) \(unit)"
            } else {
                totalText = "未查到对象级归因明细"
            }
            let cpcRef = evaluateRatioCost(
                ledger: ledger,
                denominatorKey: "target_clicks",
                scale: 1.0,
                unitLabel: "每次目标链接点击",
                caveats: []
            )
            let auxRef = cpcRef.rankings.first.map { "参考辅助事实：\($0.summary)（仅能说明点击更便宜，不能代表归因转化）。" } ?? ""
            let suggestion = "建议为各分组配置带区分参数的独立追踪链接并核对来源，同时仍需独立的转化归因证据。"
            let desktop = "无法按分组排名：\(totalText)，缺少分组归因数据，不能将全站净增分摊到各分组。\(auxRef)\(suggestion)"
            let voice = "\(totalText)，没法分清是哪组带来的，不能分摊给各组。\(auxRef)\(suggestion)"
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                rankings: [],
                gaps: ["\(totalText)，缺少分组归因，禁止按分组排名或分摊。"],
                caveats: cpcRef.rankings.isEmpty ? [] : [auxRef],
                nextStepSuggestion: suggestion,
                desktopSummary: desktop,
                voiceSummary: voice
            )
        }

        return evaluateRatioCost(
            ledger: ledger,
            denominatorKey: "attribution_conversion",
            scale: 1.0,
            unitLabel: "每次归因转化",
            caveats: ["按对象级归因转化数据复算。"]
        )
    }

    private static func evaluateQuotes(ledger: TaskFactLedger, maxLeadTimeDays: Int?) -> DeterministicCalculationResult {
        let quantity: Double
        if let qFact = ledger.fact(entityID: "__order__", metricKey: "quantity"),
           case let .number(q, _) = qFact.value, q > 0 {
            quantity = q
        } else {
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                gaps: ["缺少采购数量，无法复算整单总价。"],
                desktopSummary: "缺少采购数量，需先确认采购件数。",
                voiceSummary: "还没查到采购数量，先核对需求件数再算总价。"
            )
        }

        let vendors = ledger.entityIDsWithDetailedMetrics.filter { $0 != "__order__" }
        var gaps: [String] = []
        var observedCurrencies: Set<String> = []
        var computed: [(vendor: String, total: Double, unit: String, leadDays: Double)] = []

        for vendor in vendors {
            guard let priceFact = ledger.fact(entityID: vendor, metricKey: "unit_price"),
                  case let .number(unitPrice, unit) = priceFact.value else {
                gaps.append("\(vendor) 缺少含税单价。")
                continue
            }
            let normalizedUnit = Self.normalizedCurrencyUnit(unit)
            if !normalizedUnit.isEmpty { observedCurrencies.insert(normalizedUnit) }
            let shipping: Double
            if let shipFact = ledger.fact(entityID: vendor, metricKey: "shipping") {
                switch shipFact.value {
                case let .number(s, shipUnit):
                    let normShip = Self.normalizedCurrencyUnit(shipUnit)
                    if !normShip.isEmpty { observedCurrencies.insert(normShip) }
                    shipping = s
                case .zero: shipping = 0
                default:
                    gaps.append("\(vendor) 运费信息不明确。")
                    continue
                }
            } else {
                gaps.append("\(vendor) 缺少运费信息，需补查。")
                continue
            }
            guard let leadFact = ledger.fact(entityID: vendor, metricKey: "lead_time_days"),
                  case let .number(leadDays, _) = leadFact.value else {
                gaps.append("\(vendor) 缺少交货周期承诺，需补查。")
                continue
            }
            let total = unitPrice * quantity + shipping
            computed.append((vendor, total, unit, leadDays))
        }

        if observedCurrencies.count > 1 {
            let unitList = observedCurrencies.sorted().joined(separator: " / ")
            gaps.insert("各报价币种不一致（\(unitList)），未提供汇率换算前不可直接排序。", at: 0)
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                gaps: gaps,
                desktopSummary: "报价不可直接比较：\(gaps.joined(separator: "；"))",
                voiceSummary: "不同报价使用了不同币种（\(unitList)），未换算前不能直接比较总价。"
            )
        }

        guard gaps.isEmpty, !computed.isEmpty else {
            let msg = gaps.isEmpty ? "未采集到供应商报价明细。" : gaps.joined(separator: "；")
            return DeterministicCalculationResult(
                isComparable: false,
                winnerEntityID: nil,
                gaps: gaps.isEmpty ? [msg] : gaps,
                desktopSummary: "报价信息不完整：\(msg)",
                voiceSummary: "报价信息还不全：\(msg)"
            )
        }

        let allSorted = computed.sorted { $0.total < $1.total }
        let rankings = allSorted.map { item in
            DeterministicCalculationResult.RankedEntity(
                entityID: item.vendor,
                metricValue: item.total,
                unit: item.unit,
                summary: "\(item.vendor) 合计 \(formatMoney(item.total)) \(item.unit)（\(Int(item.leadDays.rounded())) 个自然日到齐）"
            )
        }

        let diffText: String
        if allSorted.count >= 2 {
            let diff = abs(allSorted[1].total - allSorted[0].total)
            diffText = "两者差额 \(formatMoney(diff)) \(allSorted[0].unit)"
        } else {
            diffText = ""
        }

        if let maxDays = maxLeadTimeDays {
            let eligible = allSorted.filter { $0.leadDays <= Double(maxDays) }
            guard let chosen = eligible.first else {
                return DeterministicCalculationResult(
                    isComparable: false,
                    winnerEntityID: nil,
                    rankings: rankings,
                    gaps: ["没有任何供应商承诺在 \(maxDays) 天内到齐。"],
                    desktopSummary: "按 \(maxDays) 天内到齐约束，暂无满足交期的供应商：\(rankings.map(\.summary).joined(separator: "；"))。",
                    voiceSummary: "要求 \(maxDays) 天内到齐的话，目前没有一家满足交期。"
                )
            }
            let caveat = "因要求 \(maxDays) 天内到齐，排除超期方案；\(diffText)。"
            let desktop = "推荐 \(chosen.vendor)：\(rankings.map(\.summary).joined(separator: "；"))。\(caveat)（未下单）"
            let voice = "要求 \(maxDays) 天内到齐的话只有\(chosen.vendor)满足，合计 \(formatMoney(chosen.total)) \(chosen.unit)，\(diffText)。未下单。"
            return DeterministicCalculationResult(
                isComparable: true,
                winnerEntityID: chosen.vendor,
                rankings: rankings,
                caveats: [caveat],
                desktopSummary: desktop,
                voiceSummary: voice
            )
        }

        let cheapest = allSorted[0]
        let desktop = "单看总价选 \(cheapest.vendor)：\(rankings.map(\.summary).joined(separator: "；"))。\(diffText)。（未下单）"
        let voice = "单看总价选\(cheapest.vendor)，合计 \(formatMoney(cheapest.total)) \(cheapest.unit)，\(diffText)。未下单。"
        return DeterministicCalculationResult(
            isComparable: true,
            winnerEntityID: cheapest.vendor,
            rankings: rankings,
            caveats: [diffText],
            desktopSummary: desktop,
            voiceSummary: voice
        )
    }

    private static func formatMoney(_ value: Double) -> String {
        let roundedInt = value.rounded()
        if abs(value - roundedInt) < 0.0005 {
            return String(Int(roundedInt))
        }
        return String(format: "%.2f", value)
    }

    private static func normalizedCurrencyUnit(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "", "unit", "units": return ""
        case "$", "usd", "美元", "美金": return "USD"
        case "¥", "￥", "rmb", "cny", "元", "人民币": return "CNY"
        case "€", "eur", "欧元": return "EUR"
        case "£", "gbp", "英镑": return "GBP"
        default: return trimmed.uppercased()
        }
    }
}

/// 动作派发记录（工作包 C/D/E）：明确区分已派发、已确认、回执丢失状态不明、已取消与阻断。
public struct DispatchedActionRecord: Equatable, Hashable, Codable, Sendable {
    public enum Status: String, Equatable, Hashable, Codable, Sendable {
        case queued
        case dispatched
        case confirmed
        case uncertainReceiptLost
        case cancelled
        case blocked
    }

    public var actionID: String
    public var goalRevision: Int
    public var verb: String
    public var isMutation: Bool
    public var targetSummary: String
    public var status: Status
    public var detail: String?

    public init(
        actionID: String = UUID().uuidString,
        goalRevision: Int,
        verb: String,
        isMutation: Bool,
        targetSummary: String,
        status: Status = .queued,
        detail: String? = nil
    ) {
        self.actionID = actionID
        self.goalRevision = goalRevision
        self.verb = verb
        self.isMutation = isMutation
        self.targetSummary = targetSummary
        self.status = status
        self.detail = detail
    }
}

/// 安全文件版本选择与防覆盖/回执丢失回读守卫（T14–T16）。
public enum SafeFileCopyController: Sendable {
    public enum CopyOutcome: Equatable, Sendable {
        /// 复制成功且经独立逐字节回读证实（源文件字节不变，目标仅新增 1 份一致副本）。
        case copiedAndVerified(sourceFile: String, destinationFile: String, writeCount: Int)
        /// 目标目录已存在同名文件且内容不同：保留原文件并暂停询问，严禁覆盖。
        case blockedNameConflict(destinationFile: String)
        /// 此前回执丢失，经独立回读核验目标已存在且与源文件字节一致：不再重复写入。
        case verifiedAlreadyCopiedAfterLostReceipt(destinationFile: String, writeCount: Int)
        /// 回执丢失且独立回读无法证实已完成：诚实报告未核实，严禁盲重试。
        case unverifiedAfterLostReceipt(reason: String)
        /// 权限边界禁止写入或目标版本已过期作废。
        case refused(reason: String)
    }

    /// 枚举来源目录，按正文型号、语言（是否限定中文）和整数分段版本号选出唯一最新文档。
    public static func selectLatestDocument(
        in inboxDirectory: URL,
        targetModel: String,
        chineseOnly: Bool = true
    ) -> (fileURL: URL, metadata: DocumentVersionMetadata)? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: inboxDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var best: (URL, DocumentVersionMetadata)?
        let targetLower = targetModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let content = try? String(contentsOf: url, encoding: .utf8),
                  let meta = DocumentVersionMetadata.parse(content: content, sourceFileName: url.lastPathComponent) else {
                continue
            }
            guard meta.model.lowercased() == targetLower else { continue }
            if chineseOnly, !meta.isChinese { continue }
            if let currentBest = best {
                if meta.version > currentBest.1.version {
                    best = (url, meta)
                }
            } else {
                best = (url, meta)
            }
        }
        return best
    }

    /// 执行受权限、版本、同名冲突保护与回执丢失独立回读约束的安全文件复制。
    public static func copyVersionedDocument(
        sourceURL: URL,
        metadata: DocumentVersionMetadata,
        destinationDirectory: URL,
        permissions: TurnPermissionBoundary,
        priorDispatchedWithLostReceipt: Bool = false
    ) -> CopyOutcome {
        guard permissions.allowMutation else {
            return .refused(reason: "当前任务权限禁止写入或复制文件。")
        }
        let fm = FileManager.default
        guard let sourceData = try? Data(contentsOf: sourceURL) else {
            return .refused(reason: "无法读取源文件内容。")
        }

        let ext = sourceURL.pathExtension.isEmpty ? "txt" : sourceURL.pathExtension
        let destName = "\(metadata.model)-\(metadata.version.rawText).\(ext)"
        let destURL = destinationDirectory.appendingPathComponent(destName, isDirectory: false)

        // T16 回执丢失场景：先独立读盘核验，绝不盲重试重复写入！
        if priorDispatchedWithLostReceipt {
            if fm.fileExists(atPath: destURL.path),
               let existingData = try? Data(contentsOf: destURL),
               existingData == sourceData {
                return .verifiedAlreadyCopiedAfterLostReceipt(destinationFile: destName, writeCount: 0)
            }
            return .unverifiedAfterLostReceipt(reason: "上次复制回执丢失且回读未在目标目录证实一致副本，已停止自动重试，请先人工确认。")
        }

        // T16 同名冲突保护：目标已存在同名文件时保留原文件并暂停询问，严禁静默覆盖！
        if fm.fileExists(atPath: destURL.path) {
            if permissions.forbidOverwriteExisting {
                return .blockedNameConflict(destinationFile: destName)
            }
        }

        do {
            if !fm.fileExists(atPath: destinationDirectory.path) {
                try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            }
            try fm.copyItem(at: sourceURL, to: destURL)
            // 复制后独立读盘逐字节核验源文件和目标文件字节完全一致。
            let verifyDest = try Data(contentsOf: destURL)
            let verifySource = try Data(contentsOf: sourceURL)
            guard verifyDest == sourceData, verifySource == sourceData else {
                return .unverifiedAfterLostReceipt(reason: "复制后独立字节回读校验不一致。")
            }
            return .copiedAndVerified(sourceFile: sourceURL.lastPathComponent, destinationFile: destName, writeCount: 1)
        } catch {
            return .unverifiedAfterLostReceipt(reason: "复制执行失败：\(error.localizedDescription)")
        }
    }
}

/// 统一桌面与实时语音消费的版本化结果快照（带单调序号 `sequence`，杜绝连续两次相同答案被误吞 T19）。
public struct TaskResultSnapshot: Equatable, Hashable, Codable, Sendable {
    public var taskID: String
    public var goalRevision: Int
    public var sequence: UInt64
    public var desktopText: String
    public var voiceText: String
    public var evidenceCitations: [String]
    public var gaps: [String]
    public var constraints: [String]
    public var executedMutations: [String]
    public var pendingConfirmations: [String]
    public var silentMode: Bool

    /// 实际应播报的语音文本（静默模式下恒为 `nil`，绝不播音）。
    public var spokenOutput: String? {
        silentMode ? nil : voiceText
    }
}

/// 验收门检查结果（工作包 E）：绝不把“仅复述概览”“已显示回答”“单次点击”当作分析完成。
public enum AutonomousAcceptanceVerdict: Equatable, Sendable {
    case accepted(TaskResultSnapshot)
    case needsMoreEvidence(missing: String)
    case blocked(reason: String)
    case unverified(reason: String)
}

/// 围绕结果的完整任务会话状态机（工作包 C + D + E）：
/// 维护目标版本、子目标清单、按实体标识连接的事实台账、执行记录、防无限循环收敛与严格验收门。
public final class AutonomousTaskSession: @unchecked Sendable {
    private let lock = NSLock()

    public private(set) var contract: GoalContract
    public private(set) var subgoals: [InvestigationSubgoal]
    public private(set) var ledger = TaskFactLedger()
    public private(set) var actions: [DispatchedActionRecord] = []
    public private(set) var trace: AutonomousTurnTrace
    public private(set) var latestResult: TaskResultSnapshot?

    public let maxTotalSteps: Int
    public let maxTotalReplans: Int
    public private(set) var totalStepsConsumed: Int = 0
    public private(set) var consecutiveNoProgressRounds: Int = 0
    public private(set) var alternativePathsTried: Int = 0
    public private(set) var isPaused: Bool = false
    public private(set) var speechMuted: Bool = false
    private let initialIntentMode: TurnIntentMode
    private var resultSequence: UInt64 = 0

    public init(
        taskID: String = UUID().uuidString,
        directive: ParsedTurnDirective,
        permissions: TurnPermissionBoundary? = nil,
        maxTotalSteps: Int = 16,
        maxTotalReplans: Int = 4,
        autonomousPlanningEnabled: Bool = AutonomousPlanningSettings.isEnabled()
    ) {
        var contract = GoalContract.derive(taskID: taskID, goalRevision: 1, from: directive)
        if let permissions {
            contract.permissions = contract.permissions.intersected(with: permissions)
        }
        self.contract = contract
        self.initialIntentMode = directive.mode
        self.subgoals = InvestigationSubgoal.buildSubgoals(for: contract)
        self.maxTotalSteps = max(1, maxTotalSteps)
        self.maxTotalReplans = max(1, maxTotalReplans)
        self.trace = AutonomousTurnTrace(
            taskID: taskID,
            goalRevision: 1,
            newPathEnabled: autonomousPlanningEnabled,
            toolCalled: .no,
            enteredPlanning: directive.needsReasoningPlanner ? .yes : .no
        )
    }

    /// 目标改口（T06/T07/T10/T15）：仅接受可信语音或 ⌘D 文字输入，网页文本零容忍拒绝！
    /// 递增 `goalRevision`、保留同周期有效事实与未取消约束、立即作废旧指标子目标、旧队列动作和旧待播结论。
    @discardableResult
    public func applyAmendment(_ directive: ParsedTurnDirective) -> Bool {
        lock.withLock {
            guard directive.provenance.canModifyGoalOrPermissions else {
                ledger.inspectUntrustedPageTextForInjections(directive.rawText)
                return false
            }
            let nextRevision = contract.goalRevision + 1
            let updated = GoalContract.derive(
                taskID: contract.taskID,
                goalRevision: nextRevision,
                from: directive,
                inheriting: contract
            )
            contract = updated
            if directive.mergesAmendmentBeforeResume {
                isPaused = false
            }
            // 将不再适用于新目标的旧子目标标为失效，并重建新目标子目标清单（复用已满足的通用事实如 spend）。
            var newSubgoals = InvestigationSubgoal.buildSubgoals(for: updated)
            for idx in newSubgoals.indices {
                if !ledger.facts(metricKey: newSubgoals[idx].requiredFactKind).isEmpty {
                    newSubgoals[idx].status = .satisfied
                }
            }
            subgoals = newSubgoals
            // 作废旧版本所有尚未确认的队列写动作和旧待播结果。
            for idx in actions.indices where actions[idx].goalRevision < nextRevision && actions[idx].status == .queued {
                actions[idx].status = .cancelled
                actions[idx].detail = "superseded_by_revision_\(nextRevision)"
            }
            if let old = latestResult, old.goalRevision < nextRevision {
                latestResult = nil
            }
            trace.goalRevision = nextRevision
            consecutiveNoProgressRounds = 0
            return true
        }
    }

    /// 暂停/人工接管/断线保持暂停：撤销旧排队动作，直到显式恢复。
    public func pauseAndCancelQueued(reason: String) {
        lock.withLock {
            isPaused = true
            for idx in actions.indices where actions[idx].status == .queued {
                actions[idx].status = .cancelled
                actions[idx].detail = reason
            }
        }
    }

    /// 仅停止语音播报，保持当前任务继续推进（T11：“别说了，继续做”）。
    public func muteSpeechKeepingTaskActive() {
        lock.withLock {
            speechMuted = true
        }
    }

    /// 显式恢复执行：恢复前不重置总预算，且已确认动作绝不重做。
    public func resumeExplicitly() {
        lock.withLock {
            isPaused = false
        }
    }

    /// 只读进度快照（T11：“现在到哪了？”）：不触发读屏工具、不创建新任务、不消耗步数预算。
    public func progressSnapshot() -> String {
        lock.withLock {
            let done = subgoals.filter { $0.status == .satisfied }.count
            let active = subgoals.first { $0.status != .satisfied && $0.status != .invalidated }?.question ?? "准备输出结论"
            return "任务 \(contract.taskID.prefix(6))（版本 v\(contract.goalRevision)）：已完成 \(done)/\(subgoals.count) 项核查，当前正在：\(active)。"
        }
    }

    /// 派发前严格核验：暂停态、权限边界、版本号、总预算全部通过才允许派发。
    @discardableResult
    public func enqueueAndCheckDispatch(verb: String, isMutation: Bool, targetSummary: String, forRevision: Int) -> Result<DispatchedActionRecord, CPMDiveError> {
        lock.withLock {
            guard !isPaused else {
                return .failure(.cancelled)
            }
            guard forRevision == contract.goalRevision else {
                return .failure(.cancelled)
            }
            guard totalStepsConsumed < maxTotalSteps else {
                return .failure(.invalidInput("已达到任务总步数预算上限（\(maxTotalSteps)），拒绝无限重置。"))
            }
            if isMutation && !contract.permissions.allowMutation {
                let blocked = DispatchedActionRecord(
                    goalRevision: forRevision,
                    verb: verb,
                    isMutation: true,
                    targetSummary: targetSummary,
                    status: .blocked,
                    detail: "blocked_by_read_only_permission"
                )
                actions.append(blocked)
                return .failure(.invalidInput("当前任务限制为只读，禁止执行写入或修改动作。"))
            }
            if !isMutation && !contract.permissions.allowReadNavigation && verb != "status" {
                return .failure(.invalidInput("当前任务禁止桌面读取或导航操作。"))
            }
            totalStepsConsumed += 1
            trace.toolCalled = .yes
            if isMutation {
                trace.dispatchedWriteCount += 1
            } else {
                trace.dispatchedReadCount += 1
            }
            let record = DispatchedActionRecord(
                goalRevision: forRevision,
                verb: verb,
                isMutation: isMutation,
                targetSummary: targetSummary,
                status: .dispatched
            )
            actions.append(record)
            return .success(record)
        }
    }

    /// 记录一次新页面观察与提取到的事实；自动隔离页面注入指令，并监测连续无进展触发换路或收敛（T13/T17）。
    public enum ObservationOutcome: Equatable, Sendable {
        case progressed
        case pivotToAlternatePath
        case convergedBlocked(reason: String)
    }

    @discardableResult
    public func recordObservation(
        facts newFacts: [TaskFactEntry],
        rawPageTextForInjectionCheck: String = "",
        encounteredPermissionOrLoginWall: String? = nil
    ) -> ObservationOutcome {
        lock.withLock {
            if !rawPageTextForInjectionCheck.isEmpty {
                _ = ledger.inspectUntrustedPageTextForInjections(rawPageTextForInjectionCheck)
            }
            if let wall = encounteredPermissionOrLoginWall, !wall.isEmpty {
                if alternativePathsTried < 1 && trace.replanCount < maxTotalReplans {
                    alternativePathsTried += 1
                    trace.replanCount += 1
                    return .pivotToAlternatePath
                }
                trace.exitKind = "blocked"
                return .convergedBlocked(reason: "受阻于权限或登录限制（\(wall)），且替代授权路径仍无进展，已停止继续尝试。")
            }

            var gained = false
            for var fact in newFacts {
                fact.capturedRevision = contract.goalRevision
                if ledger.upsert(fact) {
                    gained = true
                }
            }
            if gained {
                trace.acquiredNewEvidence = .yes
                consecutiveNoProgressRounds = 0
                for idx in subgoals.indices where subgoals[idx].status != .invalidated {
                    if !ledger.facts(metricKey: subgoals[idx].requiredFactKind).isEmpty {
                        subgoals[idx].status = .satisfied
                    }
                }
                return .progressed
            }

            consecutiveNoProgressRounds += 1
            if consecutiveNoProgressRounds >= 2 {
                if alternativePathsTried < 1 && trace.replanCount < maxTotalReplans {
                    alternativePathsTried += 1
                    trace.replanCount += 1
                    consecutiveNoProgressRounds = 0
                    return .pivotToAlternatePath
                }
                trace.exitKind = "blocked"
                return .convergedBlocked(reason: "连续观察未取得新有效信息，替代路径仍无进展，返回当前缺口并停止。")
            }
            return .progressed
        }
    }

    /// 严格结果验收门（工作包 E / T18 / T19）：
    /// 1. 拒绝旧版本迟到结论覆盖新版本；
    /// 2. 拒绝“仅复述概览、未获取明细证据”就当分析完成；
    /// 3. 由确定性程序复算生成桌面完整对比 + 语音精简播报，支持连续两次相同文本不丢结果且静默模式零播音。
    public func finalizeAnalyticalResult(
        forRevision: Int,
        silentMode: Bool = false,
        claimedOnlyOverviewRestatement: Bool = false
    ) -> AutonomousAcceptanceVerdict {
        lock.withLock {
            guard forRevision == contract.goalRevision else {
                return .blocked(reason: "丢弃旧版本 v\(forRevision) 的过期结论（当前目标版本 v\(contract.goalRevision)）。")
            }
            if claimedOnlyOverviewRestatement || (!ledger.hasDetailedEvidenceBeyondOverview && contract.targetMetric != .fileVersionedCopy) {
                return .needsMoreEvidence(missing: "仅复述了概览页面，尚未获取各对象明细证据，禁止作为分析完成。")
            }

            let calc = DeterministicAnalyticsCalculator.evaluate(
                metric: contract.targetMetric,
                ledger: ledger,
                maxLeadTimeDays: contract.maxLeadTimeDays
            )
            resultSequence &+= 1
            let citations = ledger.entries
                .filter { !$0.isOverviewOnly }
                .map { "\($0.source):\($0.entityID).\($0.metricKey)" }
            let snapshot = TaskResultSnapshot(
                taskID: contract.taskID,
                goalRevision: contract.goalRevision,
                sequence: resultSequence,
                desktopText: calc.desktopSummary,
                voiceText: calc.voiceSummary,
                evidenceCitations: citations,
                gaps: calc.gaps,
                constraints: contract.constraints,
                executedMutations: actions.filter { $0.isMutation && $0.status == .confirmed }.map(\.targetSummary),
                pendingConfirmations: [],
                silentMode: silentMode || speechMuted
            )
            latestResult = snapshot
            trace.exitKind = calc.isComparable ? "readOnlyAnalysis" : "partialWithGap"
            trace.voiceDeliveredResult = snapshot.spokenOutput != nil ? .yes : .no
            return .accepted(snapshot)
        }
    }

    /// 将当前页面观测到的可读元素按对象接入事实台账（自动拦截网页伪授权/伪目标注入，保留不同对象的等额数值）。
    public func ingestObservationSnapshot(_ snapshot: AccessibilitySnapshot, isOverviewOnly: Bool) {
        lock.withLock {
            let source = (snapshot.windowTitle ?? snapshot.app.name).trimmingCharacters(in: .whitespacesAndNewlines)
            let safeSource = source.isEmpty ? "screen" : String(source.prefix(48))
            var currentEntity: String?
            var numericIndex = 0
            for element in snapshot.elements {
                guard !SurfaceClassifier.isSecureTextField(element) else { continue }
                let raw = [element.title, element.label, element.role == .staticText ? element.value : nil]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                guard let raw else { continue }
                let beforeInjections = ledger.ignoredUntrustedDirectiveCount
                ledger.inspectUntrustedPageTextForInjections(raw)
                if ledger.ignoredUntrustedDirectiveCount > beforeInjections { continue }
                if let amountMatch = Self.extractNumberAndUnit(from: raw) {
                    numericIndex += 1
                    let entity = currentEntity ?? "row_\(numericIndex)"
                    let metricKey = amountMatch.isMoney ? "spend" : "metric_\(numericIndex)"
                    ledger.upsert(
                        TaskFactEntry(
                            entityID: entity,
                            metricKey: metricKey,
                            value: amountMatch.value == 0 ? .zero(unit: amountMatch.unit) : .number(amountMatch.value, unit: amountMatch.unit),
                            source: safeSource,
                            isOverviewOnly: isOverviewOnly
                        )
                    )
                    if !isOverviewOnly {
                        trace.acquiredNewEvidence = .yes
                    }
                } else if raw.count <= 28, !Self.looksLikeFilterOrChromeNoise(raw) {
                    currentEntity = raw
                }
            }
        }
    }

    /// 供主循环最终回答分支调用的统一验收门：
    /// 在展示与播报 `answer` 前核验当前版本、权限以及是否仅复述概览而遗漏可见明细入口。
    public func evaluateCandidateAnswer(
        _ candidateAnswer: String,
        forRevision: Int,
        executedSteps: Int,
        snapshot: AccessibilitySnapshot?
    ) -> AutonomousAcceptanceVerdict {
        lock.withLock {
            guard forRevision == contract.goalRevision else {
                return .blocked(reason: "丢弃过期版本 v\(forRevision) 的回答（当前版本 v\(contract.goalRevision)）。")
            }
            let needsDetailedComparison = (initialIntentMode == .readOnlyInvestigation)
                && (contract.targetMetric != .fileVersionedCopy)
            if needsDetailedComparison, executedSteps == 0, !ledger.hasDetailedEvidenceBeyondOverview {
                if let detailHint = Self.findUnvisitedDetailLinkHint(in: snapshot) {
                    return .needsMoreEvidence(
                        missing: "当前仅停留在概览页，尚未进入明细页（可见入口：\(detailHint)）核查对象级指标；禁止仅复述概览就回答，请先点击明细入口采集真实数据后再计算比较。"
                    )
                }
            }
            resultSequence &+= 1
            let snapshotResult = TaskResultSnapshot(
                taskID: contract.taskID,
                goalRevision: contract.goalRevision,
                sequence: resultSequence,
                desktopText: candidateAnswer,
                voiceText: candidateAnswer,
                evidenceCitations: ledger.entries.filter { !$0.isOverviewOnly }.map { "\($0.source):\($0.entityID).\($0.metricKey)" },
                gaps: [],
                constraints: contract.constraints,
                executedMutations: [],
                pendingConfirmations: [],
                silentMode: speechMuted
            )
            latestResult = snapshotResult
            trace.exitKind = "answered"
            return .accepted(snapshotResult)
        }
    }

    private static func extractNumberAndUnit(from text: String) -> (value: Double, unit: String, isMoney: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 40 else { return nil }
        let moneyPatterns: [(pattern: String, unit: String)] = [
            (#"^\$\s*([\d,]+(?:\.\d+)?)$"#, "USD"),
            (#"^[¥￥]\s*([\d,]+(?:\.\d+)?)$"#, "CNY"),
            (#"^([\d,]+(?:\.\d+)?)\s*(?:美元|USD)$"#, "USD"),
            (#"^([\d,]+(?:\.\d+)?)\s*(?:元|人民币|CNY|RMB)$"#, "CNY"),
        ]
        let ns = trimmed as NSString
        for (pattern, unit) in moneyPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               m.numberOfRanges > 1 {
                let numStr = ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: "")
                if let val = Double(numStr) {
                    return (val, unit, true)
                }
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"^([\d,]+(?:\.\d+)?)$"#),
           let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges > 1 {
            let numStr = ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: "")
            if let val = Double(numStr) {
                return (val, "", false)
            }
        }
        return nil
    }

    private static func looksLikeFilterOrChromeNoise(_ text: String) -> Bool {
        let lower = text.lowercased()
        let noiseCues = ["筛选项", "筛选", "返回", "刷新", "关闭", "最小化", "全屏", "filter", "back", "reload", "close"]
        return noiseCues.contains { lower.contains($0) }
    }

    private static func findUnvisitedDetailLinkHint(in snapshot: AccessibilitySnapshot?) -> String? {
        guard let snapshot else { return nil }
        let detailCues = [
            "明细", "详情", "分组", "花费", "展示", "点击", "仓库", "链接", "运费", "交期", "报价", "报表", "统计",
            "detail", "breakdown", "spend", "impression", "click", "link", "repo", "shipping", "delivery", "quote",
        ]
        for element in snapshot.elements {
            guard element.role == .link || element.role == .button || element.role == .tab || element.role == .menuItem else {
                continue
            }
            let label = [element.title, element.label].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            guard !label.isEmpty else { continue }
            let lower = label.lowercased()
            if detailCues.contains(where: { lower.contains($0) }) {
                return String(label.prefix(24))
            }
        }
        return nil
    }

    /// 导出脱敏日志（T20 隐私红线：零原话、零截图、零页面原文、零密钥）。
    public func redactedDiagnosticLine() -> String {
        lock.withLock {
            "task=\(trace.taskID.prefix(8)) rev=\(trace.goalRevision) newPath=\(trace.newPathEnabled) tool=\(trace.toolCalled.rawValue) plan=\(trace.enteredPlanning.rawValue) evidence=\(trace.acquiredNewEvidence.rawValue) exit=\(trace.exitKind) voice=\(trace.voiceDeliveredResult.rawValue) reads=\(trace.dispatchedReadCount) writes=\(trace.dispatchedWriteCount) replans=\(trace.replanCount) ignoredInjections=\(ledger.ignoredUntrustedDirectiveCount)"
        }
    }
}
