import AppKit
import ApplicationServices
import Foundation
import CPMDiveCore
import CPMDivePlatform

/// What may and may not be written through the accessibility selected-text attribute.
///
/// Kept apart from the AX calls so the decision can be tested without an accessibility permission.
public enum AXTextInsertionPolicy: Sendable {
    public enum Refusal: Hashable, Sendable {
        /// A password field: the text is never written, whatever its source.
        case secureField
        /// This kind of element takes the write without really receiving the text; use another way.
        case unsuitable(String)
    }

    /// Terminal emulators accept the write into their text view, but the shell never reads it from there
    /// (observed by the reference project `cua`, see `docs/pesquisa/uso-do-computador.md` §1.4).
    /// The list is `KnownApplications.terminalBundleIdentifiers` (lowercased, compared case-insensitively).
    public static var terminalBundleIDs: Set<String> { KnownApplications.terminalBundleIdentifiers }

    public static func refusal(bundleID: String?, role: String?, subrole: String?) -> Refusal? {
        if subrole == (kAXSecureTextFieldSubrole as String) { return .secureField }
        if KnownApplications.isTerminal(bundleID) {   // one list for every caller
            return .unsuitable("terminal emulators do not pass this text to the shell")
        }
        return nil
    }

    /// The first thing that tells the focused element apart from the approved one, nil when it is the same
    ///. Same identity rule as `pin`: ids, values and focus are not identity.
    ///
    /// The process is compared on its own: a focused element of another process is never the approved one,
    /// whatever its attributes say.
    static func focusMismatch(approved: ScreenElement, live: ScreenElement, livePID: pid_t) -> String? {
        guard let approvedApp = approved.app else { return "application" }
        guard approvedApp.pid == livePID else { return "application" }
        return ElementIdentity.mismatch(approved: approved, live: live)
    }
}

/// Inserts text at the focused element through `AXSelectedText`: the whole text appears at once, the
/// pasteboard is not touched and, since the request goes to the application itself, the window does not
/// have to be in front.
///
/// Nothing here has been run against a real application: it needs the Accessibility permission, which the
/// development machine was not given. The decisions it takes are covered by `AXTextInsertionPolicy` tests.
public final class AXTextInserter: TextInserter, Sendable {
    /// How long a lagging application gets to show the inserted text before the write counts as unconfirmed.
    private static let confirmationPolls = 5
    private static let confirmationPoll = Duration.milliseconds(20)

    public init() {}

    public func insert(_ text: String, in app: AppRef?, into field: ScreenElement) async throws {
        guard AXIsProcessTrusted() else { throw CPMDiveError.permissionDenied(.accessibility) }

        let root = app.map { AXUIElementCreateApplication($0.pid) } ?? AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.25)

        var focusedRef: CFTypeRef?
        let focusStatus = AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        guard focusStatus == .success, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            throw TextInsertionError.notApplied("no focused element")
        }
        let element = unsafeDowncast(focusedRef as AnyObject, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.25)

        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        let refusal = AXTextInsertionPolicy.refusal(
            bundleID: bundleID,
            role: Self.string(element, kAXRoleAttribute),
            subrole: Self.string(element, kAXSubroleAttribute)
        )
        switch refusal {
        case .secureField:
            throw CPMDiveError.invalidInput("Refusing to write text into a secure field")
        case let .unsuitable(reason):
            throw TextInsertionError.notApplied(reason)
        case nil:
            break
        }

        // N7: the focus is read again here, so it may have moved since the approved field was checked. The
        // text goes only to that same element; a focus that cannot be read is a doubt, and also no write.
        let attributes = AXAttributeReader(messagingTimeout: 0.25)
        let read = attributes.draftRead(element: element, id: field.id, parent: nil, depth: field.depth)
        guard !read.incomplete else { throw TextInsertionError.focusChanged }
        var live = ScreenElement(draft: read.draft, app: field.app)
        live.isFocused = true
        guard Self.focusMismatchOrNil(field, live, pid) == nil else { throw TextInsertionError.focusChanged }

        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            throw TextInsertionError.notApplied("selected text is not settable")
        }
        // Without a readable value there is no way to confirm the write, so do not attempt it.
        guard let before = Self.string(element, kAXValueAttribute) else {
            throw TextInsertionError.notApplied("value is not readable")
        }

        let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
        switch status {
        case .success:
            break
        case .attributeUnsupported, .notImplemented, .illegalArgument, .noValue:
            throw TextInsertionError.notApplied("accessibility error \(status.rawValue)")
        default:
            // Unknown whether the text went in: a different error, so nobody writes it a second time.
            throw CPMDiveError.system(operation: "AXSelectedText", code: status.rawValue)
        }

        for _ in 0..<Self.confirmationPolls {
            if Self.string(element, kAXValueAttribute) != before { return }
            try await Task.sleep(for: Self.confirmationPoll)
        }
        // The call succeeded but the field did not change (some web views behave like this). Failing is safer
        // than writing the text again by keystrokes in case it only arrives late.
        throw CPMDiveError.providerUnavailable("The text was sent but the field did not show it")
    }

    private static func focusMismatchOrNil(_ approved: ScreenElement, _ live: ScreenElement, _ pid: pid_t) -> String? {
        AXTextInsertionPolicy.focusMismatch(approved: approved, live: live, livePID: pid)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func selectedRange(_ element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &cfRange),
              cfRange.location >= 0, cfRange.length >= 0 else { return nil }
        return NSRange(location: cfRange.location, length: cfRange.length)
    }

    /// 读取前台外部应用当前聚焦文本输入框的真实可信插入点坐标（左上角 y 向下全局坐标系）：
    /// 优先用 `kAXBoundsForRangeParameterizedAttribute` 读当前光标位置，退化读聚焦输入框中心；
    /// 自动跳过密码框、密码管理器与自身进程，无法可靠读取时返回 `nil`（绝不伪造坐标）。
    @MainActor
    public static func focusedInsertionPoint(expectedPID: pid_t? = nil, expectedElementHash: UInt? = nil) -> Point? {
        guard AXIsProcessTrusted() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        if let expectedPID, front.processIdentifier != expectedPID { return nil }
        if front.bundleIdentifier.map(KnownApplications.isPasswordManager) == true { return nil }
        let appElement = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.08)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = unsafeDowncast(focusedRef as AnyObject, to: AXUIElement.self)
        if let expectedElementHash, CFHash(focused) != expectedElementHash { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.08)
        return insertionPoint(in: focused)
    }

    private static func insertionPoint(in focused: AXUIElement) -> Point? {
        guard !Task.isCancelled,
              string(focused, kAXSubroleAttribute) != (kAXSecureTextFieldSubrole as String) else { return nil }

        // 1. 优先读取精确选区/光标的屏幕矩形（kAXBoundsForRangeParameterizedAttribute）。
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            var boundsRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                focused,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                rangeRef,
                &boundsRef
            ) == .success,
               let boundsRef, CFGetTypeID(boundsRef) == AXValueGetTypeID() {
                var rect = CGRect.zero
                if AXValueGetValue(unsafeDowncast(boundsRef, to: AXValue.self), .cgRect, &rect),
                   rect.origin.x.isFinite, rect.origin.y.isFinite,
                   rect.height > 2, rect.width >= 0 {
                    return Point(x: Double(rect.midX), y: Double(rect.midY))
                }
            }
        }

        // 2. 退化读取聚焦输入框本身的可见区域中心。
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(focused, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posRef, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(sizeRef, to: AXValue.self), .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite,
              size.width > 10, size.height > 10 else {
            return nil
        }
        return Point(x: Double(origin.x + min(size.width * 0.5, 160)), y: Double(origin.y + min(size.height * 0.5, 60)))
    }

    /// 是否启用分片可取消粘贴回读等待（08.1）；关闭可一键回退原始固定 80ms 等待策略。
    public static let chunkedPasteReadbackEnabled = true

    /// 将粘贴后的 80ms 阻塞等待拆成可取消的小段：每段校验取消与焦点，提前读到预期内容即立刻返回，消除空等。
    public static func pollPasteReadback(
        totalBudgetMilliseconds: Int = 80,
        sliceMilliseconds: Int = 20,
        isCancelled: () -> Bool,
        sleepSlice: (Int) -> Void = { ms in usleep(useconds_t(max(1, ms) * 1_000)) },
        readValue: () -> String?,
        evaluate: (String) -> DirectInsertResult
    ) -> (result: DirectInsertResult, slicesWaited: Int) {
        let slice = max(5, sliceMilliseconds)
        let maxSlices = max(1, (totalBudgetMilliseconds + slice - 1) / slice)
        var lastResult: DirectInsertResult = .unverified
        for step in 1...maxSlices {
            if isCancelled() {
                return (.failed, step - 1)
            }
            sleepSlice(slice)
            if isCancelled() {
                return (.failed, step)
            }
            guard let afterValue = readValue() else {
                lastResult = .unverified
                continue
            }
            let verdict = evaluate(afterValue)
            lastResult = verdict
            if verdict == .inserted {
                return (.inserted, step)
            }
        }
        return (lastResult, maxSlices)
    }

    /// Reads the currently selected text in the frontmost external application, if any.
    /// Never reads password fields, password managers, or Versailles itself, and caps length for prompt safety.
    public static func readSelectedTextInFrontApp(maxCharacters: Int = 4_000) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        let bundleID = front.bundleIdentifier
        if bundleID.map(KnownApplications.isPasswordManager) == true { return nil }
        let appElement = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = unsafeDowncast(focusedRef as AnyObject, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focused, 0.05)
        if string(focused, kAXSubroleAttribute) == (kAXSecureTextFieldSubrole as String) { return nil }
        guard let selected = string(focused, kAXSelectedTextAttribute)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty else {
            return nil
        }
        return selected.count > maxCharacters ? String(selected.prefix(maxCharacters)) : selected
    }

    /// Inserts or replaces text at the current focused element in the frontmost external app.
    /// 多格式无损剪贴板快照：完整备份所有 `NSPasteboardItem` 的全部数据类型（含图片、富文本、文件 URL 或空剪贴板），
    /// 避免粘贴辅助流程覆盖丢失非纯文本剪贴板内容。
    public struct ClipboardSnapshot: Equatable, Sendable {
        public struct ItemData: Equatable, Sendable {
            public var representations: [(typeRawValue: String, data: Data)]

            public init(representations: [(typeRawValue: String, data: Data)]) {
                self.representations = representations
            }

            public static func == (lhs: ItemData, rhs: ItemData) -> Bool {
                guard lhs.representations.count == rhs.representations.count else { return false }
                for (a, b) in zip(lhs.representations, rhs.representations) {
                    if a.typeRawValue != b.typeRawValue || a.data != b.data { return false }
                }
                return true
            }
        }

        public var items: [ItemData]
        /// 标记本次快照是否完整读取了剪贴板中的每一个项目和类型；若存在不可读/懒加载类型则为 `false`（不承诺无损还原）。
        public var isComplete: Bool

        public init(items: [ItemData], isComplete: Bool = true) {
            self.items = items
            self.isComplete = isComplete
        }

        @MainActor
        public static func capture(from pasteboard: NSPasteboard) -> ClipboardSnapshot {
            var complete = true
            var captured: [ItemData] = []
            for item in pasteboard.pasteboardItems ?? [] {
                var reps: [(String, Data)] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        reps.append((type.rawValue, data))
                    } else {
                        complete = false
                    }
                }
                if !reps.isEmpty {
                    captured.append(ItemData(representations: reps))
                } else if !item.types.isEmpty {
                    complete = false
                }
            }
            return ClipboardSnapshot(items: captured, isComplete: complete)
        }

        @MainActor
        public func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let restoredItems: [NSPasteboardItem] = items.map { itemData in
                let item = NSPasteboardItem()
                for rep in itemData.representations {
                    item.setData(rep.data, forType: NSPasteboard.PasteboardType(rep.typeRawValue))
                }
                return item
            }
            pasteboard.writeObjects(restoredItems)
        }

        /// 共用的安全临时剪贴板写入（供 `AXTextInserter` 与备忘录管道共同调用）：
        /// 若现有剪贴板非空且快照不完整（存在不可读取的格式），绝不清空或改动原剪贴板，直接返回 `nil`；
        /// 若写入临时文本失败，立即还原原剪贴板并返回 `nil`。
        @MainActor
        public static func prepareTemporaryWrite(
            _ text: String,
            on pasteboard: NSPasteboard,
            overrideSnapshot: ClipboardSnapshot? = nil,
            validate: @MainActor () -> Bool = { true }
        ) -> (snapshot: ClipboardSnapshot, changeCount: Int)? {
            let originalCount = pasteboard.changeCount
            let snapshot = overrideSnapshot ?? capture(from: pasteboard)
            let hasExistingItems = !(pasteboard.pasteboardItems ?? []).isEmpty
            if !snapshot.isComplete && hasExistingItems {
                return nil
            }
            // Reading lazy pasteboard data can block. Never replace a newer copy.
            guard validate(), !Task.isCancelled, pasteboard.changeCount == originalCount else { return nil }
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else {
                snapshot.restore(to: pasteboard)
                return nil
            }
            return (snapshot, pasteboard.changeCount)
        }
    }

    /// 直接光标写入的详细结果：区分已核实写入、未核实（目标控件不支持回读）与失败。
    public enum DirectInsertResult: Equatable, Sendable {
        case inserted
        case unverified
        case failed
    }

    /// Never writes into password fields, password managers, or CPM DIVE itself.
    /// When `allowTerminal` is false, terminal emulators are also refused to avoid unintended command execution.
    /// Prefers direct `AXSelectedText` insertion; falls back to lossless-clipboard + ⌘V for Electron/web views.
    @MainActor
    public static func insertAtCurrentFocus(_ text: String, allowTerminal: Bool = true, expectedPID: pid_t? = nil) -> Bool {
        insertAtCurrentFocusDetailed(text, allowTerminal: allowTerminal, expectedPID: expectedPID) == .inserted
    }

    private static func focusedAXElement(_ app: AXUIElement, _ attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    static func acceptsFocus(isCancelled: Bool, sameApp: Bool, sameWindow: Bool,
                             sameField: Bool, sameSelection: Bool, secure: Bool) -> Bool {
        !isCancelled && sameApp && sameWindow && sameField && sameSelection && !secure
    }

    @MainActor
    public static func insertAtCurrentFocusDetailed(
        _ text: String, allowTerminal: Bool = true, expectedPID: pid_t? = nil,
        onInsertionPoint: (@MainActor (Point) -> Void)? = nil
    ) -> DirectInsertResult {
        guard !Task.isCancelled, !text.isEmpty, AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return .failed }
        let targetPID = front.processIdentifier
        if let expectedPID, targetPID != expectedPID { return .failed }
        let bundleID = front.bundleIdentifier
        if KnownApplications.isPasswordManager(bundleID, name: front.localizedName ?? "") { return .failed }
        if !allowTerminal, KnownApplications.isTerminal(bundleID) { return .failed }
        let app = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let window = focusedAXElement(app, kAXFocusedWindowAttribute),
              let focused = focusedAXElement(app, kAXFocusedUIElementAttribute) else { return .failed }
        AXUIElementSetMessagingTimeout(focused, 0.15)
        AXUIElementSetMessagingTimeout(window, 0.15)
        let title = string(window, kAXTitleAttribute)
        let refusal = AXTextInsertionPolicy.refusal(bundleID: bundleID, role: string(focused, kAXRoleAttribute),
                                                    subrole: string(focused, kAXSubroleAttribute))
        if case .secureField = refusal { return .failed }
        let beforeSelectedRange = selectedRange(focused)
        // Keep the AX handles, not just the PID. A different field may share both PID and title.
        @MainActor func matchesFrontTarget() -> Bool {
            guard !Task.isCancelled,
                  title == nil || string(window, kAXTitleAttribute) == title else { return false }
            let secure = string(focused, kAXSubroleAttribute) == (kAXSecureTextFieldSubrole as String)
            let sameSelection = selectedRange(focused) == beforeSelectedRange
            guard let finalWindow = focusedAXElement(app, kAXFocusedWindowAttribute),
                  let finalField = focusedAXElement(app, kAXFocusedUIElementAttribute) else { return false }
            return acceptsFocus(isCancelled: Task.isCancelled,
                                sameApp: NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
                                sameWindow: CFEqual(window, finalWindow), sameField: CFEqual(focused, finalField),
                                sameSelection: sameSelection, secure: secure)
        }
        if let onInsertionPoint, let point = insertionPoint(in: focused) {
            guard matchesFrontTarget() else { return .failed }
            onInsertionPoint(point)
        }
        guard matchesFrontTarget() else { return .failed }
        let beforeValue = string(focused, kAXValueAttribute)
        let beforeSelectedText = string(focused, kAXSelectedTextAttribute)
        let preferPaste = bundleID == "com.apple.Notes" && (text.contains("\n") || text.count > 300)
        if refusal == nil, !preferPaste {
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(focused, kAXSelectedTextAttribute as CFString, &settable) == .success,
               settable.boolValue {
                guard matchesFrontTarget(), !Task.isCancelled else { return .failed }
                if AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                    guard let afterValue = string(focused, kAXValueAttribute) else { return .unverified }
                    return verifyDirectValueChange(before: beforeValue, selectedRange: beforeSelectedRange,
                                                   selectedText: beforeSelectedText, after: afterValue, insertedText: text)
                }
            }
        }
        guard matchesFrontTarget() else { return .failed }
        let pasteboard = NSPasteboard.general
        guard let prepared = ClipboardSnapshot.prepareTemporaryWrite(text, on: pasteboard, validate: matchesFrontTarget) else {
            // 原剪贴板包含不可无损备份的格式或写入失败，拒绝覆盖用户剪贴板。
            return .failed
        }
        let snapshot = prepared.snapshot
        let ourChangeCount = prepared.changeCount
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let vDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let vUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false),
              matchesFrontTarget(), pasteboard.changeCount == ourChangeCount, !Task.isCancelled else {
            if pasteboard.changeCount == ourChangeCount {
                snapshot.restore(to: pasteboard)
            }
            return .failed
        }
        vDown.flags = .maskCommand
        vUp.flags = .maskCommand
        vDown.setIntegerValueField(.eventSourceUserData, value: CGInputMapping.defaultAgentEventTag)
        vUp.setIntegerValueField(.eventSourceUserData, value: CGInputMapping.defaultAgentEventTag)
        vDown.post(tap: .cghidEventTap)
        vUp.post(tap: .cghidEventTap)
        // 若焦点控件可读 AXValue，将 80ms 回读拆成可取消的小段（每段 20ms，提前生效立即返回），
        // 保留焦点及剪贴板一致性检查；不可读时诚实返回 .unverified 而非默认成功。
        let outcome: DirectInsertResult
        if beforeValue != nil {
            if Self.chunkedPasteReadbackEnabled {
                let polled = Self.pollPasteReadback(
                    totalBudgetMilliseconds: 80,
                    sliceMilliseconds: 20,
                    isCancelled: { Task.isCancelled || !matchesFrontTarget() },
                    readValue: { string(focused, kAXValueAttribute) },
                    evaluate: { afterValue in
                        Self.verifyDirectValueChange(
                            before: beforeValue,
                            selectedRange: beforeSelectedRange,
                            selectedText: beforeSelectedText,
                            after: afterValue,
                            insertedText: text
                        )
                    }
                )
                outcome = polled.result
            } else {
                usleep(80_000)
                if let afterValue = string(focused, kAXValueAttribute) {
                    outcome = Self.verifyDirectValueChange(
                        before: beforeValue,
                        selectedRange: beforeSelectedRange,
                        selectedText: beforeSelectedText,
                        after: afterValue,
                        insertedText: text
                    )
                } else {
                    outcome = .unverified
                }
            }
        } else {
            outcome = .unverified
        }
        // 延迟 250ms 后，仅当用户期间没有新复制内容（changeCount 未变）才无损还原原剪贴板。
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) {
            let pb = NSPasteboard.general
            if pb.changeCount == ourChangeCount {
                snapshot.restore(to: pb)
            }
        }
        return outcome
    }

    /// 核对直接写入/选区替换后的完整文本变化（第五轮 P2-7 加强）：
    /// 1. 优先使用精确 `selectedRange` 构造唯一预期正文 `before.replacingCharacters(in: range, with: inserted)`；
    /// 2. 若无 `selectedRange` 但有唯一匹配的 `selectedText`，按唯一位置构造预期正文（如原文“甲乙丙”选“乙”替“新”只能是“甲新丙”，“新乙丙”必拒！）；
    /// 3. 选区位置未知且结果有歧义时返回 `.unverified`，绝不把错位替换判成成功。
    public static func verifyDirectValueChange(
        before: String?,
        selectedRange: NSRange? = nil,
        selectedText: String? = nil,
        after: String,
        insertedText: String
    ) -> DirectInsertResult {
        let normInserted = insertedText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let normAfter = after.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !normInserted.isEmpty else { return .failed }
        if let before {
            let normBefore = before.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if normAfter == normBefore {
                return .failed
            }
            if let range = selectedRange {
                // 第六轮 P2-6：AX 返回的选区坐标基于原始未规范化的 `before`（UTF-16 偏移，含 \r\n），
                // 必须先在原始字符串上完成替换，再对预期值与回读值统一换行规范，绝不能先转 LF 再套旧坐标！
                let nsRawBefore = before as NSString
                guard range.location >= 0, range.length >= 0,
                      range.location + range.length <= nsRawBefore.length else {
                    return .unverified
                }
                let rawExpected = nsRawBefore.replacingCharacters(in: range, with: insertedText)
                let normExpected = rawExpected
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                return normAfter == normExpected ? .inserted : .unverified
            }
            if let selectedText, !selectedText.isEmpty {
                let normSelected = selectedText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                let nsBefore = normBefore as NSString
                let firstRange = nsBefore.range(of: normSelected)
                guard firstRange.location != NSNotFound else { return .unverified }
                let searchTailStart = firstRange.location + firstRange.length
                let secondRange = nsBefore.range(
                    of: normSelected,
                    options: [],
                    range: NSRange(location: searchTailStart, length: max(0, nsBefore.length - searchTailStart))
                )
                // 原选区在原文中出现多次且未读到精确位置时存在歧义，fail-closed 返回 .unverified。
                guard secondRange.location == NSNotFound else { return .unverified }
                let expected = nsBefore.replacingCharacters(in: firstRange, with: normInserted)
                return normAfter == expected ? .inserted : .unverified
            }
            guard normAfter.contains(normInserted) else {
                return .unverified
            }
            // 无选区且为整段替换（例如全选替换）或纯插入（无删改，长度恰好相加）。
            if normAfter == normInserted {
                return .inserted
            }
            if normAfter.count == normBefore.count + normInserted.count,
               let range = normAfter.range(of: normInserted) {
                var stripped = normAfter
                stripped.removeSubrange(range)
                if stripped == normBefore {
                    return .inserted
                }
            }
            return .unverified
        }
        return normAfter.contains(normInserted) ? .inserted : .unverified
    }
}
