import Foundation
import CPMDiveCore

/// 文件任务操作类型：复制、移动、重命名与导出各自对应不同的动作后独立核验规则。
public enum FileTaskOperation: String, Equatable, Hashable, Codable, Sendable {
    case copy
    case move
    case rename
    case export
}

/// 文件任务目的地类型（脱敏表示，绝不在日志中泄露个人主目录绝对路径）。
public enum FileTaskDestination: Equatable, Hashable, Codable, Sendable {
    case desktop
    case documents
    case downloads
    case explicitRelative(String)
    case unspecified

    public var redactedLabel: String {
        switch self {
        case .desktop: return "desktop"
        case .documents: return "documents"
        case .downloads: return "downloads"
        case .explicitRelative: return "explicit_dir"
        case .unspecified: return "unspecified"
        }
    }
}

/// 从用户指令提取并跨改口保留的结构化文件任务目标（P0 目标保留）。
public struct FileTaskSpec: Equatable, Hashable, Codable, Sendable {
    public var operation: FileTaskOperation
    public var modelTag: String?
    public var languageHint: String?
    public var requireLatestVersion: Bool
    public var requireVersionInFilename: Bool
    public var destination: FileTaskDestination
    public var sourceDirectoryHint: String?
    public var expectedExtension: String?

    public init(
        operation: FileTaskOperation,
        modelTag: String? = nil,
        languageHint: String? = nil,
        requireLatestVersion: Bool = false,
        requireVersionInFilename: Bool = false,
        destination: FileTaskDestination = .unspecified,
        sourceDirectoryHint: String? = nil,
        expectedExtension: String? = nil
    ) {
        self.operation = operation
        self.modelTag = modelTag
        self.languageHint = languageHint
        self.requireLatestVersion = requireLatestVersion
        self.requireVersionInFilename = requireVersionInFilename
        self.destination = destination
        self.sourceDirectoryHint = sourceDirectoryHint
        self.expectedExtension = expectedExtension
    }

    /// 从自然语言请求提取结构化文件任务要素；不涉及文件复制/移动/重命名/导出时返回 nil。
    public static func parse(from rawRequest: String) -> FileTaskSpec? {
        let trimmed = rawRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // 排除写备忘录/笔记类纯文本编辑任务，避免与文档写入核验冲突。
        let notesTargets = ["写进备忘录", "写到备忘录", "整理到备忘录", "写入备忘录", "存入备忘录", "into notes"]
        if notesTargets.contains(where: { lower.contains($0) }) && !lower.contains("文件") && !lower.contains("pdf") {
            return nil
        }

        let operation: FileTaskOperation?
        if containsAny(lower, ["复制", "拷贝", "拷一份", "复制一份", "copy ", "duplicate "]) {
            operation = .copy
        } else if containsAny(lower, ["导出", "另存为", "export ", "save as"]) {
            operation = .export
        } else if containsAny(lower, ["重命名", "改名为", "改名", "rename "]) {
            operation = .rename
        } else if containsAny(lower, ["移动到", "移到", "移至", "搬到", "move to"])
            && !containsAny(lower, ["废纸篓", "回收站", "trash", "bin"]) {
            operation = .move
        } else {
            operation = nil
        }
        guard let operation else { return nil }

        let destination = parseDestination(lower)
        let modelTag = extractModelTag(from: trimmed)
        let languageHint = parseLanguageHint(lower)
        let requireLatest = containsAny(lower, ["最新", "新版", "latest", "newest"])
        let requireVersionInName = containsAny(lower, ["版本号加进文件名", "加进文件名", "加上版本号", "再加上版本号", "带版本号", "include version"])
        let sourceHint = parseSourceHint(trimmed)
        let expectedExt: String? = lower.contains("pdf") ? "pdf" : nil

        return FileTaskSpec(
            operation: operation,
            modelTag: modelTag,
            languageHint: languageHint,
            requireLatestVersion: requireLatest,
            requireVersionInFilename: requireVersionInName,
            destination: destination,
            sourceDirectoryHint: sourceHint,
            expectedExtension: expectedExt
        )
    }

    /// 用户改口或追加条件（如“改找 X8”“再加上版本号”“存到桌面”）时保留所有未被覆写的既有约束。
    public func revising(with amendment: String) -> FileTaskSpec {
        let lower = amendment.lowercased()
        var copy = self
        if let newModel = Self.extractModelTag(from: amendment) {
            copy.modelTag = newModel
        }
        if let newLang = Self.parseLanguageHint(lower) {
            copy.languageHint = newLang
        }
        let newDest = Self.parseDestination(lower)
        if newDest != .unspecified {
            copy.destination = newDest
        }
        if Self.containsAny(lower, ["最新", "新版", "latest", "newest"]) {
            copy.requireLatestVersion = true
        }
        if Self.containsAny(lower, ["版本号加进文件名", "加进文件名", "加上版本号", "再加上版本号", "带版本号", "版本号", "include version"]) {
            copy.requireVersionInFilename = true
        }
        if let newSource = Self.parseSourceHint(amendment) {
            copy.sourceDirectoryHint = newSource
        }
        return copy
    }

    private static func parseDestination(_ lower: String) -> FileTaskDestination {
        if containsAny(lower, ["到桌面", "存桌面", "放桌面", "在桌面", "桌面", "to desktop", "on desktop", "desktop"]) {
            return .desktop
        }
        if containsAny(lower, ["文档目录", "到文档", "文稿", "documents"]) {
            return .documents
        }
        if containsAny(lower, ["下载目录", "到下载", "downloads"]) {
            return .downloads
        }
        return .unspecified
    }

    private static func parseLanguageHint(_ lower: String) -> String? {
        if containsAny(lower, ["中文", "简体", "汉语", "chinese", "zh"]) {
            return "zh"
        }
        if containsAny(lower, ["英文", "英语", "english"]) {
            return "en"
        }
        return nil
    }

    /// 通用提取用户指令中提及的源目录名称提示（严禁硬编码具体样本路径或测试目录名）。
    private static func parseSourceHint(_ text: String) -> String? {
        // 1. 优先匹配显式引号/书名号包裹的目录名（如「产品文档库」/“测试资料夹”）。
        if let quotedRegex = try? NSRegularExpression(pattern: #"[「“\"《]([^「」“”\"《》]{2,40})[」”\"》]\s*(?:文件夹|资料夹|目录|folder|directory)?"#, options: [.caseInsensitive]) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = quotedRegex.firstMatch(in: text, range: range),
               let r = Range(match.range(at: 1), in: text) {
                let candidate = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty { return candidate }
            }
        }
        // 2. 匹配中文“把/从/在 <目录名>(文件夹|资料夹|文档库|目录)”的通用表达（使用 ICU 标准 \p{Han}）。
        if let zhRegex = try? NSRegularExpression(pattern: #"(?:从|在|把|打开|进入)\s*([A-Za-z0-9_\-\p{Han}]{1,32}?(?:资料夹|文件夹|文档库|目录))"#) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = zhRegex.firstMatch(in: text, range: range),
               let r = Range(match.range(at: 1), in: text) {
                return String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // 3. 匹配英文 "from/in <name> folder/directory"。
        if let enRegex = try? NSRegularExpression(pattern: #"(?:from|in)\s+(?:the\s+)?([A-Za-z0-9_\-]{2,32})\s+(?:folder|directory)"#, options: [.caseInsensitive]) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = enRegex.firstMatch(in: text, range: range),
               let r = Range(match.range(at: 1), in: text) {
                return String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// 提取型号标签（如 X7、X8、M3、D200i），兼容中文无空格紧密拼接（如“里X7最新版”），正确处理“先别拷 X7，改找 X8”等改口句式。
    private static func extractModelTag(from text: String) -> String? {
        // 使用 ASCII 字母/数字负向环视代替 \b，避免 ICU 将汉字视为 \w 导致“里X7最”匹配失败。
        guard let regex = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9])([A-Za-z]{1,2}\d{1,4}[A-Za-z]?)(?![A-Za-z0-9])"#) else {
            return nil
        }
        // 1. 若句中出现明确改口转向词（改找/改成/改为/换成/换找），优先从转向词之后提取新目标型号。
        for pivot in ["改找", "改为", "改成", "换成", "换找", "change to", "switch to", "instead of"] {
            if let pivotRange = text.range(of: pivot, options: [.caseInsensitive, .backwards]) {
                let tail = String(text[pivotRange.upperBound...])
                if let tag = firstNonNegatedModelTag(in: tail, regex: regex) {
                    return tag
                }
            }
        }
        // 2. 否则跳过前面紧邻否定词（别/不要/不用/不是）的旧型号，取最后一个有效型号。
        return lastNonNegatedModelTag(in: text, regex: regex)
    }

    private static func firstNonNegatedModelTag(in text: String, regex: NSRegularExpression) -> String? {
        nonNegatedModelTags(in: text, regex: regex).first
    }

    private static func lastNonNegatedModelTag(in text: String, regex: NSRegularExpression) -> String? {
        nonNegatedModelTags(in: text, regex: regex).last
    }

    private static func nonNegatedModelTags(in text: String, regex: NSRegularExpression) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        let negationPrefixes = ["别", "不要", "不用", "不是", "勿", "not ", "don't ", "skip "]
        var tags: [String] = []
        for match in matches {
            guard let swiftRange = Range(match.range(at: 1), in: text) else { continue }
            let token = String(text[swiftRange])
            let lower = token.lowercased()
            // 排除版本号本身（如 v1 / v2）作为型号名。
            if lower.hasPrefix("v") && lower.dropFirst().allSatisfy(\.isNumber) {
                continue
            }
            // 检查紧邻其前 6 个字符内是否包含否定词（且中间没有逗号/句号分句）。
            let prefixStart = text.index(swiftRange.lowerBound, offsetBy: -6, limitedBy: text.startIndex) ?? text.startIndex
            let before = String(text[prefixStart..<swiftRange.lowerBound]).lowercased()
            let clauseTail = before.split(whereSeparator: { "，,。；;！？!?".contains($0) }).last.map(String.init) ?? before
            if negationPrefixes.contains(where: { clauseTail.contains($0) }) {
                continue
            }
            tags.append(token.uppercased())
        }
        return tags
    }

    private static func containsAny(_ text: String, _ keywords: [String]) -> Bool {
        keywords.contains { text.contains($0) }
    }
}

/// 单个文件的脱敏元数据与内容指纹（64-bit FNV-1a，纯便携零平台依赖）。
public struct FileEntrySnapshot: Equatable, Hashable, Codable, Sendable {
    public var fileName: String
    public var byteSize: Int64
    public var contentFingerprint: UInt64

    public init(fileName: String, byteSize: Int64, contentFingerprint: UInt64) {
        self.fileName = fileName
        self.byteSize = byteSize
        self.contentFingerprint = contentFingerprint
    }
}

/// 目录稳定身份标识（基于文件系统设备号与 inode，拒绝符号链接伪造目录身份）。
public struct FileDirectoryIdentity: Equatable, Hashable, Codable, Sendable {
    public var deviceID: UInt64
    public var inode: UInt64

    public init(deviceID: UInt64, inode: UInt64) {
        self.deviceID = deviceID
        self.inode = inode
    }

    public static func inspect(_ url: URL, fileManager fm: FileManager = .default) -> FileDirectoryIdentity? {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeDirectory,
              let dev = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
              let ino = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return FileDirectoryIdentity(deviceID: dev, inode: ino)
    }

    public static func isIndependentRegularFile(_ url: URL, fileManager fm: FileManager = .default) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular
        else { return false }
        let linkCount = (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1
        return linkCount == 1
    }
}

/// R5.1 唯一写入编号防重账本：写入一旦发出，即使超时、重连、换模型或改口也不得自动获得第二次写入机会。
public actor FileWriteLedger {
    public enum WriteState: String, Equatable, Codable, Sendable {
        case dispatched
        case confirmed
        case uncertain
    }

    public struct Record: Equatable, Codable, Sendable {
        public var writeID: String
        public var taskID: String
        public var revision: Int
        public var state: WriteState
    }

    private var records: [String: Record] = [:]

    public init() {}

    /// 原子尝试登记一次写入；若同 writeKey 已经发出/确认/结果不明，直接返回既有记录禁止二次派发。
    public func acquireWrite(key: String, writeID: String, taskID: String, revision: Int) -> (acquired: Bool, record: Record) {
        if let existing = records[key] {
            return (false, existing)
        }
        let fresh = Record(writeID: writeID, taskID: taskID, revision: revision, state: .dispatched)
        records[key] = fresh
        return (true, fresh)
    }

    public func updateState(key: String, state: WriteState) {
        if var existing = records[key] {
            existing.state = state
            records[key] = existing
        }
    }

    public func state(for key: String) -> WriteState? {
        records[key]?.state
    }
}

/// 同名文件冲突的显式授权决议（仅当前版本明确确认才可另存，默认严格禁止覆盖）。
public enum FileConflictResolution: Equatable, Sendable {
    case forbidOverwrite
    case keepBoth(newFileName: String)
    case refuse
    case cancel
}

/// 动作前采集的目标目录与源目录基线状态。
public struct FileDirectoryBaseline: Equatable, Sendable {
    public var destinationLabel: String
    public var destinationURL: URL?
    public var destinationIdentity: FileDirectoryIdentity?
    public var destinationExists: Bool
    public var destinationReadable: Bool
    public var destinationWritable: Bool
    public var existingFiles: [String: FileEntrySnapshot]
    public var sourceDirectoryURL: URL?
    public var sourceDirectoryIdentity: FileDirectoryIdentity?
    public var sourceBaselineFiles: [String: FileEntrySnapshot]
    public var matchingSourceCandidates: [FileEntrySnapshot]
    public var ambiguousSourceCandidateCount: Int
    public var preExistingConflicts: [String]

    public init(
        destinationLabel: String,
        destinationURL: URL?,
        destinationIdentity: FileDirectoryIdentity? = nil,
        destinationExists: Bool,
        destinationReadable: Bool,
        destinationWritable: Bool,
        existingFiles: [String: FileEntrySnapshot],
        sourceDirectoryURL: URL? = nil,
        sourceDirectoryIdentity: FileDirectoryIdentity? = nil,
        sourceBaselineFiles: [String: FileEntrySnapshot] = [:],
        matchingSourceCandidates: [FileEntrySnapshot] = [],
        ambiguousSourceCandidateCount: Int = 0,
        preExistingConflicts: [String] = []
    ) {
        self.destinationLabel = destinationLabel
        self.destinationURL = destinationURL
        self.destinationIdentity = destinationIdentity
        self.destinationExists = destinationExists
        self.destinationReadable = destinationReadable
        self.destinationWritable = destinationWritable
        self.existingFiles = existingFiles
        self.sourceDirectoryURL = sourceDirectoryURL
        self.sourceDirectoryIdentity = sourceDirectoryIdentity
        self.sourceBaselineFiles = sourceBaselineFiles
        self.matchingSourceCandidates = matchingSourceCandidates
        self.ambiguousSourceCandidateCount = ambiguousSourceCandidateCount
        self.preExistingConflicts = preExistingConflicts
    }
}

/// 单次文件核验尝试的脱敏记录（R4.1/R5.2 统一原点逐次核验轨迹，绝不含绝对路径或文件内容）。
public struct FileTaskVerificationAttemptRecord: Equatable, Hashable, Codable, Sendable {
    public var attemptIndex: Int
    public var trigger: String
    public var startedRelativeMs: Int
    public var finishedRelativeMs: Int
    public var status: String
    public var newCopyCount: Int
    public var unexpectedExtraCount: Int
    public var missingConditions: [String]
    public var fileFirstReadableRelativeMs: Int?
    public var fileStableRelativeMs: Int?
    public var runID: String?
    public var taskID: String?
    public var revision: Int?
    public var callID: String?
    public var executionRoute: String?

    public init(
        attemptIndex: Int,
        trigger: String,
        startedRelativeMs: Int,
        finishedRelativeMs: Int,
        status: String,
        newCopyCount: Int,
        unexpectedExtraCount: Int,
        missingConditions: [String],
        fileFirstReadableRelativeMs: Int? = nil,
        fileStableRelativeMs: Int? = nil,
        runID: String? = nil,
        taskID: String? = nil,
        revision: Int? = nil,
        callID: String? = nil,
        executionRoute: String? = nil
    ) {
        self.attemptIndex = attemptIndex
        self.trigger = trigger
        self.startedRelativeMs = startedRelativeMs
        self.finishedRelativeMs = finishedRelativeMs
        self.status = status
        self.newCopyCount = newCopyCount
        self.unexpectedExtraCount = unexpectedExtraCount
        self.missingConditions = missingConditions
        self.fileFirstReadableRelativeMs = fileFirstReadableRelativeMs
        self.fileStableRelativeMs = fileStableRelativeMs
        self.runID = runID
        self.taskID = taskID
        self.revision = revision
        self.callID = callID
        self.executionRoute = executionRoute
    }
}

/// 严格脱敏的文件任务核验判定记录（绝不含用户个人绝对路径或文件内容正文）。
public struct FileTaskVerificationAudit: Equatable, Hashable, Codable, Sendable {
    public var taskID: String
    public var revision: Int
    public var operation: String
    public var requiresCopy: Bool
    public var enteredVerification: Bool
    public var destinationLabel: String
    public var destinationMatched: Bool
    public var destinationPermissionOK: Bool
    public var existingConflictCount: Int
    public var newCopyCount: Int
    public var unexpectedExtraCount: Int
    public var sourcePreserved: Bool?
    public var contentMatched: Bool?
    public var firstCheckFailed: Bool
    public var missingConditions: [String]
    public var finalStatus: String

    public init(
        taskID: String,
        revision: Int,
        operation: String,
        requiresCopy: Bool,
        enteredVerification: Bool,
        destinationLabel: String,
        destinationMatched: Bool,
        destinationPermissionOK: Bool,
        existingConflictCount: Int,
        newCopyCount: Int,
        unexpectedExtraCount: Int = 0,
        sourcePreserved: Bool?,
        contentMatched: Bool?,
        firstCheckFailed: Bool,
        missingConditions: [String],
        finalStatus: String
    ) {
        self.taskID = taskID
        self.revision = revision
        self.operation = operation
        self.requiresCopy = requiresCopy
        self.enteredVerification = enteredVerification
        self.destinationLabel = destinationLabel
        self.destinationMatched = destinationMatched
        self.destinationPermissionOK = destinationPermissionOK
        self.existingConflictCount = existingConflictCount
        self.newCopyCount = newCopyCount
        self.unexpectedExtraCount = unexpectedExtraCount
        self.sourcePreserved = sourcePreserved
        self.contentMatched = contentMatched
        self.firstCheckFailed = firstCheckFailed
        self.missingConditions = missingConditions
        self.finalStatus = finalStatus
    }
}

/// 文件任务独立核验终态（附带文件首次可读与内容稳定时刻，未观察到则留空）。
public enum FileTaskVerificationOutcome: Equatable, Sendable {
    case verified(audit: FileTaskVerificationAudit, fileFirstReadableAt: ContinuousClock.Instant? = nil, fileStableAt: ContinuousClock.Instant? = nil)
    case unverified(missing: String, audit: FileTaskVerificationAudit, fileFirstReadableAt: ContinuousClock.Instant? = nil, fileStableAt: ContinuousClock.Instant? = nil)
    case blocked(reason: String, audit: FileTaskVerificationAudit)

    public var audit: FileTaskVerificationAudit {
        switch self {
        case let .verified(audit, _, _), let .unverified(_, audit, _, _), let .blocked(_, audit):
            return audit
        }
    }

    public var fileFirstReadableAt: ContinuousClock.Instant? {
        switch self {
        case let .verified(_, readable, _), let .unverified(_, _, readable, _):
            return readable
        case .blocked:
            return nil
        }
    }

    public var fileStableAt: ContinuousClock.Instant? {
        switch self {
        case let .verified(_, _, stable), let .unverified(_, _, _, stable):
            return stable
        case .blocked:
            return nil
        }
    }
}

/// 本地文件系统独立核验器（便携纯 Foundation，支持任意解耦的已授权来源与目标目录注入）。
public struct LocalFileTaskVerifier: Sendable {
    public var desktopDirectoryURL: URL
    public var documentsDirectoryURL: URL
    public var downloadsDirectoryURL: URL
    /// R5.1：显式已授权的来源目录（可位于桌面之外，优先级高于目标子目录枚举，绝不受干扰目录误导）。
    public var authorizedSourceDirectoryURL: URL?
    /// R5.1：显式已授权的目标目录（与来源目录完全解耦，互不包含）。
    public var authorizedDestinationDirectoryURL: URL?

    public init(
        desktopDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true),
        documentsDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true),
        downloadsDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true),
        authorizedSourceDirectoryURL: URL? = nil,
        authorizedDestinationDirectoryURL: URL? = nil
    ) {
        self.desktopDirectoryURL = desktopDirectoryURL
        self.documentsDirectoryURL = documentsDirectoryURL
        self.downloadsDirectoryURL = downloadsDirectoryURL
        self.authorizedSourceDirectoryURL = authorizedSourceDirectoryURL
        self.authorizedDestinationDirectoryURL = authorizedDestinationDirectoryURL
    }

    /// P0/R5.1 动作前：确认目标目录与已授权源目录真实身份与权限、记录已有文件与同名冲突。
    public func captureBaseline(
        spec: FileTaskSpec,
        destinationOverrideURL: URL? = nil,
        sourceOverrideURL: URL? = nil
    ) -> FileDirectoryBaseline {
        let fm = FileManager.default
        let destURL: URL?
        if let destinationOverrideURL {
            destURL = destinationOverrideURL
        } else if let authorizedDestinationDirectoryURL {
            destURL = authorizedDestinationDirectoryURL
        } else {
            switch spec.destination {
            case .desktop: destURL = desktopDirectoryURL
            case .documents: destURL = documentsDirectoryURL
            case .downloads: destURL = downloadsDirectoryURL
            case let .explicitRelative(rel):
                destURL = desktopDirectoryURL.appendingPathComponent(rel, isDirectory: true)
            case .unspecified:
                destURL = nil
            }
        }

        var exists = false
        var readable = false
        var writable = false
        var destIdentity: FileDirectoryIdentity?
        var existing: [String: FileEntrySnapshot] = [:]
        if let destURL {
            destIdentity = FileDirectoryIdentity.inspect(destURL, fileManager: fm)
            exists = destIdentity != nil
            readable = exists && fm.isReadableFile(atPath: destURL.path)
            writable = exists && fm.isWritableFile(atPath: destURL.path)
            if readable {
                existing = Self.snapshotDirectory(destURL, fileManager: fm)
            }
        }

        let resolvedSourceURL: URL?
        var ambiguousCount = 0
        if let sourceOverrideURL {
            resolvedSourceURL = sourceOverrideURL
        } else if let authorizedSourceDirectoryURL {
            // R5.1：验收人显式授权的外部来源目录拥有绝对优先权，绝不被桌面干扰子目录误导。
            resolvedSourceURL = authorizedSourceDirectoryURL
        } else if let destURL, exists, readable {
            let lookup = Self.resolveControlledSourceDirectory(
                spec: spec,
                searchRoots: [destURL],
                fileManager: fm
            )
            resolvedSourceURL = lookup.url
            ambiguousCount = lookup.ambiguousCount
        } else {
            resolvedSourceURL = nil
        }

        let sourceIdentity = resolvedSourceURL.flatMap { FileDirectoryIdentity.inspect($0, fileManager: fm) }
        var sourceBaselineFiles: [String: FileEntrySnapshot] = [:]
        var sourceCandidates: [FileEntrySnapshot] = []
        if let resolvedSourceURL, sourceIdentity != nil, fm.isReadableFile(atPath: resolvedSourceURL.path) {
            sourceBaselineFiles = Self.snapshotDirectory(resolvedSourceURL, fileManager: fm)
            sourceCandidates = sourceBaselineFiles.values
                .filter { Self.matchesSpec($0.fileName, spec: spec, ignoreVersionInName: true) }
                .sorted { Self.compareVersionDescending($0.fileName, $1.fileName) }
        }

        let conflicts: [String]
        if let expectedSource = sourceCandidates.first {
            conflicts = existing.keys.filter { $0.caseInsensitiveCompare(expectedSource.fileName) == .orderedSame }
        } else {
            conflicts = existing.keys.filter { Self.matchesSpec($0, spec: spec, ignoreVersionInName: false) }
        }

        return FileDirectoryBaseline(
            destinationLabel: authorizedDestinationDirectoryURL != nil ? "authorized_target" : spec.destination.redactedLabel,
            destinationURL: destURL,
            destinationIdentity: destIdentity,
            destinationExists: exists,
            destinationReadable: readable,
            destinationWritable: writable,
            existingFiles: existing,
            sourceDirectoryURL: resolvedSourceURL,
            sourceDirectoryIdentity: sourceIdentity,
            sourceBaselineFiles: sourceBaselineFiles,
            matchingSourceCandidates: sourceCandidates,
            ambiguousSourceCandidateCount: ambiguousCount,
            preExistingConflicts: conflicts.sorted()
        )
    }

    /// 通用解析受控源目录（仅枚举目标目录的直接一级子目录并只核对文件名；发现多个同名候选目录时不盲选，返回歧义数）。
    private static func resolveControlledSourceDirectory(
        spec: FileTaskSpec,
        searchRoots: [URL],
        fileManager fm: FileManager
    ) -> (url: URL?, ambiguousCount: Int) {
        let hintLower = spec.sourceDirectoryHint?.lowercased()
        // 1. 先按指令中的目录名提示匹配直接子目录（支持精确或子串匹配）。
        if let hintLower, !hintLower.isEmpty {
            var hintMatches: [URL] = []
            for root in searchRoots {
                guard let children = try? fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for child in children {
                    guard FileDirectoryIdentity.inspect(child, fileManager: fm) != nil else { continue }
                    let nameLower = child.lastPathComponent.lowercased()
                    if nameLower == hintLower || nameLower.contains(hintLower) {
                        hintMatches.append(child)
                    }
                }
            }
            if hintMatches.count == 1 { return (hintMatches[0], 0) }
            if hintMatches.count > 1 { return (nil, hintMatches.count) }
        }
        // 2. 若未显式点名目录或未命中名字，仅按文件名（不读文件内容）查找唯一含匹配候选文件的直接子目录。
        guard spec.modelTag != nil || spec.expectedExtension != nil else { return (nil, 0) }
        for root in searchRoots {
            guard let children = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            var matchedDirs: [URL] = []
            for child in children {
                guard FileDirectoryIdentity.inspect(child, fileManager: fm) != nil,
                      fm.isReadableFile(atPath: child.path),
                      let entries = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                else { continue }
                if entries.contains(where: { matchesSpec($0.lastPathComponent, spec: spec, ignoreVersionInName: true) }) {
                    matchedDirs.append(child)
                }
            }
            if matchedDirs.count == 1 { return (matchedDirs[0], 0) }
            if matchedDirs.count > 1 { return (nil, matchedDirs.count) }
        }
        return (nil, 0)
    }

    /// P0 动作后：限时等待写入稳定，重新读取目标位置与受控源目录，独立核实名称、份数、字节内容、源文件保留与零额外副本。
    public func verifyPostAction(
        spec: FileTaskSpec,
        baseline: FileDirectoryBaseline,
        taskID: String,
        revision: Int,
        allowKeepBothConflict: Bool = false,
        settleTimeout: Duration = .milliseconds(1_200),
        priorFirstCheckFailed: Bool = false
    ) async -> FileTaskVerificationOutcome {
        guard let destURL = baseline.destinationURL else {
            let audit = FileTaskVerificationAudit(
                taskID: taskID, revision: revision, operation: spec.operation.rawValue,
                requiresCopy: spec.operation == .copy, enteredVerification: true,
                destinationLabel: baseline.destinationLabel, destinationMatched: false,
                destinationPermissionOK: false, existingConflictCount: 0, newCopyCount: 0,
                sourcePreserved: nil, contentMatched: nil, firstCheckFailed: true,
                missingConditions: ["unknown_destination_directory"], finalStatus: "blocked_unknown_destination"
            )
            return .blocked(reason: "目标目录不明确，已停止并返回未完成。", audit: audit)
        }
        guard baseline.destinationExists && baseline.destinationReadable else {
            let audit = FileTaskVerificationAudit(
                taskID: taskID, revision: revision, operation: spec.operation.rawValue,
                requiresCopy: spec.operation == .copy, enteredVerification: true,
                destinationLabel: baseline.destinationLabel, destinationMatched: false,
                destinationPermissionOK: false, existingConflictCount: baseline.preExistingConflicts.count, newCopyCount: 0,
                sourcePreserved: nil, contentMatched: nil, firstCheckFailed: true,
                missingConditions: ["destination_unreadable_or_missing"], finalStatus: "blocked_permission"
            )
            return .blocked(reason: "目标目录不存在或无读取权限，无法核验文件结果。", audit: audit)
        }

        // 未经明确许可的同名冲突保护：动作前已存在同名文件且无当前版本许可时禁止覆写。
        if !baseline.preExistingConflicts.isEmpty && !allowKeepBothConflict {
            let currentNow = Self.snapshotDirectory(destURL, fileManager: .default)
            let newlyAdded = Self.newOrChangedFiles(before: baseline.existingFiles, after: currentNow)
            let overwroteExisting = baseline.preExistingConflicts.contains { name in
                guard let old = baseline.existingFiles[name], let cur = currentNow[name] else { return false }
                return old.contentFingerprint != cur.contentFingerprint || old.byteSize != cur.byteSize
            }
            if overwroteExisting || newlyAdded.isEmpty {
                let audit = FileTaskVerificationAudit(
                    taskID: taskID, revision: revision, operation: spec.operation.rawValue,
                    requiresCopy: spec.operation == .copy, enteredVerification: true,
                    destinationLabel: baseline.destinationLabel, destinationMatched: true,
                    destinationPermissionOK: true, existingConflictCount: baseline.preExistingConflicts.count,
                    newCopyCount: newlyAdded.count, sourcePreserved: nil, contentMatched: nil,
                    firstCheckFailed: true,
                    missingConditions: ["unconfirmed_duplicate_filename_conflict"],
                    finalStatus: "blocked_conflict"
                )
                return .blocked(reason: "目标目录已有同名文件，未经当前版本确认禁止覆盖。", audit: audit)
            }
        }

        // 限时等待写入稳定并保留首检结果（首检失败不回填为首次通过）；同时记录文件首次可读与内容稳定时刻。
        let fm = FileManager.default
        let deadline = ContinuousClock.now + settleTimeout
        var firstCheckFailed = priorFirstCheckFailed
        var attempt = 0
        var lastOutcome: FileTaskVerificationOutcome?
        var fileFirstReadableAt: ContinuousClock.Instant?
        var fileStableAt: ContinuousClock.Instant?
        var previousMatchedSnapshot: FileEntrySnapshot?

        while true {
            attempt += 1
            let currentDest = Self.snapshotDirectory(destURL, fileManager: fm)
            let currentSource = baseline.sourceDirectoryURL.map { Self.snapshotDirectory($0, fileManager: fm) }
            let added = Self.newOrChangedFiles(before: baseline.existingFiles, after: currentDest)
            let matchingNew = added.filter { Self.matchesSpec($0.fileName, spec: spec, ignoreVersionInName: false) }
            let now = ContinuousClock.now
            if let firstMatch = matchingNew.first, firstMatch.byteSize > 0 {
                if fileFirstReadableAt == nil {
                    fileFirstReadableAt = now
                }
                if let prev = previousMatchedSnapshot,
                   prev.fileName == firstMatch.fileName,
                   prev.byteSize == firstMatch.byteSize,
                   prev.contentFingerprint == firstMatch.contentFingerprint {
                    if fileStableAt == nil { fileStableAt = now }
                } else {
                    previousMatchedSnapshot = firstMatch
                    if settleTimeout == .zero, fileStableAt == nil {
                        fileStableAt = now
                    }
                }
            }
            let outcome = Self.evaluateSinglePass(
                spec: spec,
                baseline: baseline,
                currentDest: currentDest,
                currentSource: currentSource,
                taskID: taskID,
                revision: revision,
                firstCheckFailed: firstCheckFailed,
                fileFirstReadableAt: fileFirstReadableAt,
                fileStableAt: fileStableAt
            )
            if case .verified = outcome {
                // 若有超时窗口，多采样一次确认字节与指纹稳定；零等待模式直接返回。
                if settleTimeout == .zero || fileStableAt != nil || ContinuousClock.now >= deadline {
                    return outcome
                }
                try? await Task.sleep(for: .milliseconds(60))
                continue
            }
            if attempt == 1 {
                firstCheckFailed = true
            }
            lastOutcome = outcome
            if ContinuousClock.now >= deadline || Task.isCancelled {
                return lastOutcome ?? outcome
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    private static func evaluateSinglePass(
        spec: FileTaskSpec,
        baseline: FileDirectoryBaseline,
        currentDest: [String: FileEntrySnapshot],
        currentSource: [String: FileEntrySnapshot]?,
        taskID: String,
        revision: Int,
        firstCheckFailed: Bool,
        fileFirstReadableAt: ContinuousClock.Instant?,
        fileStableAt: ContinuousClock.Instant?
    ) -> FileTaskVerificationOutcome {
        let added = newOrChangedFiles(before: baseline.existingFiles, after: currentDest)
        let matchingNew = added.filter { matchesSpec($0.fileName, spec: spec, ignoreVersionInName: false) }
        var missing: [String] = []
        var unexpectedExtraCount = 0

        if added.isEmpty {
            missing.append("no_new_file_in_destination")
        } else if matchingNew.isEmpty {
            missing.append("target_file_constraints_mismatch")
        } else if matchingNew.count > 1 {
            unexpectedExtraCount += matchingNew.count - 1
            missing.append("multiple_matching_files_created")
        }

        // 目标目录中若伴随出现了不合条件的额外新文件，记为额外条目（绝不擅自删除）。
        let nonMatchingNewDest = added.count - matchingNew.count
        if !matchingNew.isEmpty && nonMatchingNewDest > 0 {
            unexpectedExtraCount += nonMatchingNewDest
            missing.append("unexpected_extra_file_in_destination")
        }

        // R4.3/R4.4：检查受控源目录是否多出额外副本（例如在访达内误按 Cmd+D 生成的 *_副本.pdf）。
        if let currentSource {
            let sourceAdded = newOrChangedFiles(before: baseline.sourceBaselineFiles, after: currentSource)
            if !sourceAdded.isEmpty {
                unexpectedExtraCount += sourceAdded.count
                missing.append("unexpected_extra_copy_in_source_dir")
            }
        }

        var sourcePreserved: Bool? = nil
        var contentMatched: Bool? = nil
        if let expectedSource = baseline.matchingSourceCandidates.first {
            if let currentSource {
                let stillThere = currentSource[expectedSource.fileName] != nil
                sourcePreserved = stillThere
                if spec.operation == .copy && !stillThere {
                    missing.append("source_moved_instead_of_copied")
                } else if spec.operation == .move && stillThere {
                    missing.append("source_not_moved")
                }
            }
            if let created = matchingNew.first {
                let sameContent = (created.byteSize == expectedSource.byteSize
                    && created.contentFingerprint == expectedSource.contentFingerprint
                    && created.byteSize > 0)
                contentMatched = sameContent
                if !sameContent {
                    missing.append("file_content_mismatch_with_source")
                }
            }
        } else if let created = matchingNew.first, created.byteSize <= 0 {
            contentMatched = false
            missing.append("empty_target_file")
        }

        let passed = missing.isEmpty && matchingNew.count == 1 && unexpectedExtraCount == 0
        let finalStatus: String
        if passed {
            finalStatus = "verified"
        } else if matchingNew.count == 1 && unexpectedExtraCount > 0 && contentMatched != false && sourcePreserved != false {
            finalStatus = "partial_extra_copy"
        } else {
            finalStatus = "unverified"
        }
        let audit = FileTaskVerificationAudit(
            taskID: taskID,
            revision: revision,
            operation: spec.operation.rawValue,
            requiresCopy: spec.operation == .copy,
            enteredVerification: true,
            destinationLabel: baseline.destinationLabel,
            destinationMatched: true,
            destinationPermissionOK: true,
            existingConflictCount: baseline.preExistingConflicts.count,
            newCopyCount: matchingNew.count,
            unexpectedExtraCount: unexpectedExtraCount,
            sourcePreserved: sourcePreserved,
            contentMatched: contentMatched,
            firstCheckFailed: firstCheckFailed,
            missingConditions: missing,
            finalStatus: finalStatus
        )
        if passed {
            return .verified(audit: audit, fileFirstReadableAt: fileFirstReadableAt, fileStableAt: fileStableAt)
        }
        let readableMissing = missing.joined(separator: ",")
        return .unverified(
            missing: "目标目录(\(baseline.destinationLabel))文件核验未完整通过（状态：\(finalStatus)，缺失：\(readableMissing)）。存在额外副本时不擅自删除，请核对受控目录。",
            audit: audit,
            fileFirstReadableAt: fileFirstReadableAt,
            fileStableAt: fileStableAt
        )
    }

    private static func newOrChangedFiles(
        before: [String: FileEntrySnapshot],
        after: [String: FileEntrySnapshot]
    ) -> [FileEntrySnapshot] {
        var result: [FileEntrySnapshot] = []
        for (name, cur) in after {
            if let prev = before[name] {
                if prev.byteSize != cur.byteSize || prev.contentFingerprint != cur.contentFingerprint {
                    result.append(cur)
                }
            } else {
                result.append(cur)
            }
        }
        return result.sorted { $0.fileName < $1.fileName }
    }

    private static func matchesSpec(_ fileName: String, spec: FileTaskSpec, ignoreVersionInName: Bool) -> Bool {
        let lower = fileName.lowercased()
        if lower.hasPrefix(".") { return false }
        if let ext = spec.expectedExtension, !lower.hasSuffix(".\(ext.lowercased())") {
            return false
        }
        if let model = spec.modelTag?.lowercased(), !lower.contains(model) {
            return false
        }
        if let lang = spec.languageHint {
            if lang == "zh" {
                let isClearlyEnglishOnly = lower.contains("_en") || lower.contains("-en") || lower.contains("english")
                if isClearlyEnglishOnly { return false }
            } else if lang == "en" {
                let isClearlyChinese = lower.contains("_zh") || lower.contains("-zh") || lower.contains("中文") || lower.contains("说明书")
                if isClearlyChinese { return false }
            }
        }
        if !ignoreVersionInName && spec.requireVersionInFilename {
            guard let regex = try? NSRegularExpression(pattern: #"v\d+(\.\d+)?"#, options: [.caseInsensitive]) else {
                return false
            }
            let range = NSRange(fileName.startIndex..<fileName.endIndex, in: fileName)
            if regex.firstMatch(in: fileName, range: range) == nil {
                return false
            }
        }
        return true
    }

    /// 语义版本号降序比较（确保 v1.10 > v1.9 > v1.2，避免浮点数把 1.10 误判为 1.1）。
    public static func compareVersionDescending(_ lhs: String, _ rhs: String) -> Bool {
        let lv = extractSemanticVersion(lhs)
        let rv = extractSemanticVersion(rhs)
        let maxLen = max(lv.count, rv.count)
        for i in 0..<maxLen {
            let a = i < lv.count ? lv[i] : 0
            let b = i < rv.count ? rv[i] : 0
            if a != b { return a > b }
        }
        return lhs > rhs
    }

    public static func extractSemanticVersion(_ fileName: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"v(\d+(?:\.\d+)*)"#, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(fileName.startIndex..<fileName.endIndex, in: fileName)
        guard let match = regex.firstMatch(in: fileName, range: range),
              let swiftRange = Range(match.range(at: 1), in: fileName)
        else { return [] }
        return fileName[swiftRange].split(separator: ".").compactMap { Int($0) }
    }

    private static func snapshotDirectory(_ url: URL, fileManager: FileManager) -> [String: FileEntrySnapshot] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var map: [String: FileEntrySnapshot] = [:]
        for item in urls {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true
            else { continue }
            let size = Int64(values.fileSize ?? 0)
            let fingerprint = fileFingerprint(item, maxBytes: 10 * 1024 * 1024)
            let name = item.lastPathComponent
            map[name] = FileEntrySnapshot(fileName: name, byteSize: size, contentFingerprint: fingerprint)
        }
        return map
    }

    /// 64-bit FNV-1a 内容指纹（限制读取上限 10 MB，便携零外部依赖）。
    private static func fileFingerprint(_ url: URL, maxBytes: Int) -> UInt64 {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        var hash: UInt64 = 14_695_981_039_346_656_037
        var remaining = maxBytes
        while remaining > 0 {
            let chunk = (try? handle.read(upToCount: min(65_536, remaining))) ?? Data()
            if chunk.isEmpty { break }
            for byte in chunk {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            remaining -= chunk.count
        }
        return hash
    }
}

/// R5.1 统一受控文件复制执行器：
/// 写入前 6 重核验（任务版本/接管态、SafetyGate、独立普通源文件、目录身份互斥、同名冲突拦截、唯一写入编号防重），
/// 通过后调用系统 `FileManager.copyItem` 并立刻由 `LocalFileTaskVerifier` 独立核验终态，绝不退回键盘重试。
public enum FileCopyOperationExecutor: Sendable {
    public enum ExecutionOutcome: Equatable, Sendable {
        /// 系统复制与动作后独立核验全部通过（含文件首次可读与稳定时刻）。
        case copiedAndVerified(FileTaskVerificationOutcome, writeID: String)
        /// 同名冲突且未获当前版本明确确认，或目录不明/无权限/人工接管/版本过期/拒绝或取消。
        case blocked(reason: String, statusCode: String, audit: FileTaskVerificationAudit)
        /// 存在多个同名候选目录，需先向用户确认来源（禁止盲猜）。
        case needsSelection(reason: String, audit: FileTaskVerificationAudit)
        /// 写入已发出但结果不明或已由先前的同一写入编号登记，仅做只读复查绝不重发。
        case alreadyDispatchedOrUncertain(FileTaskVerificationOutcome, writeID: String)
        /// 本执行器无法接管（例如缺少明确来源目录或非普通复制任务），允许上层决定是否走界面路线。
        case notApplicable
    }

    public static func executeCopy(
        spec: FileTaskSpec,
        baseline: FileDirectoryBaseline,
        verifier: LocalFileTaskVerifier,
        ledger: FileWriteLedger,
        taskID: String,
        revision: Int,
        expectedRevision: Int,
        pausedByTakeover: Bool = false,
        conflictResolution: FileConflictResolution = .forbidOverwrite,
        safetyGate: SafetyGate = SafetyGate(),
        requestText: String
    ) async -> ExecutionOutcome {
        guard spec.operation == .copy else { return .notApplicable }

        func makeAudit(status: String, missing: [String], newCopies: Int = 0, firstFail: Bool = true) -> FileTaskVerificationAudit {
            FileTaskVerificationAudit(
                taskID: taskID,
                revision: revision,
                operation: spec.operation.rawValue,
                requiresCopy: true,
                enteredVerification: true,
                destinationLabel: baseline.destinationLabel,
                destinationMatched: baseline.destinationIdentity != nil,
                destinationPermissionOK: baseline.destinationReadable && baseline.destinationWritable,
                existingConflictCount: baseline.preExistingConflicts.count,
                newCopyCount: newCopies,
                unexpectedExtraCount: 0,
                sourcePreserved: nil,
                contentMatched: nil,
                firstCheckFailed: firstFail,
                missingConditions: missing,
                finalStatus: status
            )
        }

        // 1. 核对人工接管与任务版本：人工接管或版本过期绝不写入。
        if pausedByTakeover {
            return .blocked(
                reason: "当前处于人工接管暂停态，禁止执行文件复制。",
                statusCode: "blocked_takeover",
                audit: makeAudit(status: "blocked_takeover", missing: ["paused_by_user_takeover"])
            )
        }
        if revision != expectedRevision {
            return .blocked(
                reason: "任务版本已过期，旧版本文件复制已作废。",
                statusCode: "blocked_stale_revision",
                audit: makeAudit(status: "blocked_stale_revision", missing: ["stale_task_revision"])
            )
        }

        // 2. 核对来源歧义：多个候选源目录且未显式授权唯一来源时必须先询问。
        if baseline.ambiguousSourceCandidateCount > 1 {
            return .needsSelection(
                reason: "发现 \(baseline.ambiguousSourceCandidateCount) 个包含同名候选文件的源目录，请先明确指定来源目录。",
                audit: makeAudit(status: "needs_selection", missing: ["ambiguous_source_directory"])
            )
        }

        // 3. 核对已授权来源文件与目标目录身份：来源或目标不明时按规则停止，目标仍在源目录时禁止写入。
        guard let sourceDirURL = baseline.sourceDirectoryURL,
              let sourceIdentity = baseline.sourceDirectoryIdentity,
              let chosenCandidate = baseline.matchingSourceCandidates.first
        else {
            return .notApplicable
        }
        guard let destDirURL = baseline.destinationURL,
              let destIdentity = baseline.destinationIdentity,
              baseline.destinationExists,
              baseline.destinationReadable,
              baseline.destinationWritable
        else {
            return .blocked(
                reason: "目标目录不存在或无读写权限，禁止执行文件复制（不改走键盘重试）。",
                statusCode: "blocked_permission",
                audit: makeAudit(status: "blocked_permission", missing: ["destination_unwritable_or_missing"])
            )
        }
        // 目标仍在源目录时禁止原地复制。
        if sourceIdentity == destIdentity {
            return .blocked(
                reason: "目标目录与源目录相同，禁止原地复制。",
                statusCode: "blocked_same_directory",
                audit: makeAudit(status: "blocked_same_directory", missing: ["destination_equals_source_directory"])
            )
        }

        let fm = FileManager.default
        let sourceFileURL = sourceDirURL.appendingPathComponent(chosenCandidate.fileName, isDirectory: false)
        guard FileDirectoryIdentity.isIndependentRegularFile(sourceFileURL, fileManager: fm) else {
            return .blocked(
                reason: "源文件不存在或不是独立普通文件（拒绝符号链接/硬链接），已停止。",
                statusCode: "blocked_invalid_source",
                audit: makeAudit(status: "blocked_invalid_source", missing: ["invalid_source_file"])
            )
        }

        // 4. 保留本地安全门检查（不绕过 SafetyGate）。
        let gateStep = ActionStep(
            id: UUID(),
            action: .openApplication(name: "Finder"),
            rationale: "authorized_file_copy",
            origin: .planner
        )
        let gateEval = safetyGate.evaluate(
            step: gateStep,
            context: SafetyContext(target: TargetContext(), now: Date()),
            taint: .clean,
            bundleIdentifier: "com.apple.finder",
            applicationDisplayName: "Finder",
            applicationNameFromUserRequest: true,
            requestText: requestText
        )
        if gateEval.verdict != .allow {
            return .blocked(
                reason: "安全门拦截了本次文件复制请求。",
                statusCode: "blocked_safety_gate",
                audit: makeAudit(status: "blocked_safety_gate", missing: ["safety_gate_blocked"])
            )
        }

        // 5. 同名冲突与明确决议检查（拒绝/取消/禁止覆盖均保持原文件原封不动）。
        let targetFileName: String
        let allowKeepBoth: Bool
        switch conflictResolution {
        case .refuse:
            return .blocked(
                reason: "用户拒绝覆盖或另存，保持原文件不变。",
                statusCode: "blocked_conflict_refused",
                audit: makeAudit(status: "blocked_conflict_refused", missing: ["conflict_refused_by_user"])
            )
        case .cancel:
            return .blocked(
                reason: "用户已取消本次文件交付，保持原文件不变。",
                statusCode: "cancelled_conflict",
                audit: makeAudit(status: "cancelled_conflict", missing: ["conflict_cancelled_by_user"])
            )
        case .forbidOverwrite:
            if !baseline.preExistingConflicts.isEmpty {
                return .blocked(
                    reason: "目标目录已有同名文件，未经当前版本确认禁止覆盖（不改走键盘重试）。",
                    statusCode: "blocked_conflict",
                    audit: makeAudit(status: "blocked_conflict", missing: ["unconfirmed_duplicate_filename_conflict"])
                )
            }
            targetFileName = chosenCandidate.fileName
            allowKeepBoth = false
        case let .keepBoth(newFileName):
            let cleanName = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty,
                  !cleanName.contains("/"),
                  !cleanName.contains("\\"),
                  cleanName != ".",
                  cleanName != "..",
                  !fm.fileExists(atPath: destDirURL.appendingPathComponent(cleanName).path)
            else {
                return .blocked(
                    reason: "另存文件名非法或已存在冲突，禁止覆写。",
                    statusCode: "blocked_conflict_invalid_alias",
                    audit: makeAudit(status: "blocked_conflict_invalid_alias", missing: ["invalid_keep_both_filename"])
                )
            }
            targetFileName = cleanName
            allowKeepBoth = true
        }

        let targetFileURL = destDirURL.appendingPathComponent(targetFileName, isDirectory: false)
        // 写入前最后一次实时复查目录身份未漂移、目标文件仍不存在。
        guard FileDirectoryIdentity.inspect(destDirURL, fileManager: fm) == destIdentity,
              FileDirectoryIdentity.inspect(sourceDirURL, fileManager: fm) == sourceIdentity
        else {
            return .blocked(
                reason: "写入前目录身份发生变化，已中止复制。",
                statusCode: "blocked_directory_changed",
                audit: makeAudit(status: "blocked_directory_changed", missing: ["directory_identity_changed"])
            )
        }
        if fm.fileExists(atPath: targetFileURL.path) {
            return .blocked(
                reason: "写入前检测到目标位置已存在同名文件，禁止覆盖。",
                statusCode: "blocked_conflict",
                audit: makeAudit(status: "blocked_conflict", missing: ["unconfirmed_duplicate_filename_conflict"])
            )
        }

        // 6. 唯一写入编号防重：同一写入一旦发出绝不自动重发，仅只读复查。
        let writeKey = "\(taskID):\(destIdentity.deviceID):\(destIdentity.inode):\(targetFileName)"
        let proposedWriteID = "wr_\(UUID().uuidString.prefix(8))"
        let (acquired, existingRecord) = await ledger.acquireWrite(
            key: writeKey,
            writeID: proposedWriteID,
            taskID: taskID,
            revision: revision
        )
        guard acquired else {
            let readonlyOutcome = await verifier.verifyPostAction(
                spec: spec,
                baseline: baseline,
                taskID: taskID,
                revision: revision,
                allowKeepBothConflict: allowKeepBoth,
                settleTimeout: .zero
            )
            return .alreadyDispatchedOrUncertain(readonlyOutcome, writeID: existingRecord.writeID)
        }

        // 7. 派发唯一系统复制并立刻独立核验。
        do {
            try fm.copyItem(at: sourceFileURL, to: targetFileURL)
        } catch {
            await ledger.updateState(key: writeKey, state: .uncertain)
            let readonlyOutcome = await verifier.verifyPostAction(
                spec: spec,
                baseline: baseline,
                taskID: taskID,
                revision: revision,
                allowKeepBothConflict: allowKeepBoth,
                settleTimeout: .zero
            )
            return .alreadyDispatchedOrUncertain(readonlyOutcome, writeID: proposedWriteID)
        }

        let postOutcome = await verifier.verifyPostAction(
            spec: spec,
            baseline: baseline,
            taskID: taskID,
            revision: revision,
            allowKeepBothConflict: allowKeepBoth,
            settleTimeout: .milliseconds(400)
        )
        if case .verified = postOutcome {
            await ledger.updateState(key: writeKey, state: .confirmed)
            return .copiedAndVerified(postOutcome, writeID: proposedWriteID)
        }
        await ledger.updateState(key: writeKey, state: .uncertain)
        return .alreadyDispatchedOrUncertain(postOutcome, writeID: proposedWriteID)
    }
}
