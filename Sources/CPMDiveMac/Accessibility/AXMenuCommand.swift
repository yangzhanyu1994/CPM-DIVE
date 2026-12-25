import ApplicationServices
import CoreFoundation
import Foundation
import os
import CPMDiveCore
import CPMDiveRuntime

/// Finds an item of the front app's menu bar by its title, in the system's language, and presses it with
/// `kAXPressAction` ("tela cheia" → "Entrar em Tela Cheia" / "Enter Full Screen"). No menu opens on screen and the
/// cursor does not move.
///
/// Reads only the direct items of each top menu, left to right, never the Apple menu (the system's) and never a
/// submenu. Titles compare without case, accents or a trailing ellipsis (`ScreenIntentResolver.normalizedName`).
/// A disabled item is skipped: an enabled one further on may still match.
///
/// Bounded by `timeout` in total, like `AXNewItemMenuProbe`: each accessibility call gets only the time left, and the
/// caller has `.notPressed` as soon as the time is up before the press. A press already sent whose answer is unclear
/// is `.unconfirmed`, never `.notPressed`, so no fallback key can undo it. One diagnostic line per call gives the
/// outcome, counts and time; never a title.
public struct AXMenuCommand: MenuCommandPressing {
    private static let queue = DispatchQueue(label: "dev.versailles.ax.menu-command", qos: .userInitiated)

    /// 单个顶层菜单及其当前可用的直接菜单项标题（跳过 Apple 菜单与禁用项）。
    public struct MenuGroup: Equatable, Sendable {
        public var menu: String
        public var items: [String]

        public init(menu: String, items: [String]) {
            self.menu = menu
            self.items = items
        }
    }

    public init() {}

    /// 读取目标应用菜单栏中当前可用的顶层菜单与直接子项标题，受严格超时和数量上限约束；日志不记录任何菜单标题。
    public func listEnabledMenuItems(
        in app: AppRef,
        timeout: Duration = .milliseconds(250),
        maxMenus: Int = 10,
        maxItemsPerMenu: Int = 30,
        maxTotalItems: Int = 120
    ) async -> [MenuGroup] {
        guard app.pid > 0, AXIsProcessTrusted() else { return [] }
        let seconds = AXNewItemMenuProbe.boundedSeconds(timeout)
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .milliseconds(Int((seconds * 1000).rounded())))
        let pid = app.pid
        let groups: [MenuGroup] = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            Self.queue.async {
                let result = Self.listEnabled(
                    in: AXCommandMenuBar(pid: pid, deadline: deadline),
                    maxMenus: maxMenus,
                    maxItemsPerMenu: maxItemsPerMenu,
                    maxTotalItems: maxTotalItems,
                    isPastDeadline: { ContinuousClock.now >= deadline }
                )
                once.resume(result)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds + 0.005) {
                once.resume([])
            }
        }
        let elapsed = started.duration(to: ContinuousClock.now)
        let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        let itemCount = groups.reduce(0) { $0 + $1.items.count }
        ShortcutTrace.log("menu list pid=\(pid) menus=\(groups.count) items=\(itemCount) "
            + "limit=\(Int((seconds * 1000).rounded()))ms took=\(String(format: "%.0f", milliseconds))ms")
        return groups
    }

    public func pressMenuItem(titledAnyOf titles: [String], in app: AppRef, timeout: Duration) async -> MenuCommandOutcome {
        guard app.pid > 0, !titles.isEmpty, AXIsProcessTrusted() else { return .notPressed }
        let seconds = AXNewItemMenuProbe.boundedSeconds(timeout)
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .milliseconds(Int((seconds * 1000).rounded())))
        let pid = app.pid
        let outcome: Search = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let pressing = OSAllocatedUnfairLock(initialState: false)
            Self.queue.async {
                once.resume(Self.press(titles: titles, in: AXCommandMenuBar(pid: pid, deadline: deadline),
                                       isPastDeadline: { ContinuousClock.now >= deadline },
                                       willPress: { pressing.withLock { $0 = true } }))
            }
            // The caller never waits past the deadline. Once the press is on its way, its answer may be late but the
            // press may have happened: unconfirmed, never "not pressed".
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds + 0.005) {
                let pressed = pressing.withLock { $0 }
                once.resume(Search(result: pressed ? .unconfirmed : .notPressed, reason: .timedOut))
            }
        }
        let elapsed = started.duration(to: ContinuousClock.now)
        let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        ShortcutTrace.log("menu command pid=\(pid) outcome=\(outcome.result.rawValue) reason=\(outcome.reason.rawValue) "
            + "menus=\(outcome.menusRead) items=\(outcome.itemsRead) limit=\(Int((seconds * 1000).rounded()))ms "
            + "took=\(String(format: "%.0f", milliseconds))ms")
        return outcome.result
    }

    // MARK: - Search and press (no accessibility here)

    /// What one search came to, and how much it read.
    struct Search: Equatable, Sendable {
        enum Reason: String, Sendable {
            case pressed, notFound, disabled, noMenuBar, timedOut, refused, unclear
        }

        var result: MenuCommandOutcome
        var reason: Reason
        var menusRead = 0
        var itemsRead = 0
    }

    /// How the app answered a press.
    enum PressAnswer: Equatable, Sendable {
        case done
        /// Refused before anything happened (the item no longer accepts the action).
        case refused
        /// No answer in time, or an answer that does not prove a refusal: it may have happened.
        case unclear
    }

    /// Presses the first enabled direct item of the top menus (the Apple menu, index 0, is never read) whose title
    /// is one of `titles`.
    static func press<Bar: CommandMenuBar>(titles: [String], in bar: Bar, isPastDeadline: () -> Bool,
                                           willPress: () -> Void = {}) -> Search {
        let wanted = Set(titles.map(ScreenIntentResolver.normalizedName).filter { !$0.isEmpty })
        guard let menus = bar.topMenus() else { return Search(result: .notPressed, reason: .noMenuBar) }
        var search = Search(result: .notPressed, reason: .notFound)
        var sawDisabled = false
        for menu in menus.dropFirst() {
            guard !isPastDeadline() else { return Search(result: .notPressed, reason: .timedOut, menusRead: search.menusRead, itemsRead: search.itemsRead) }
            guard let items = bar.directItems(of: menu) else { continue }
            search.menusRead += 1
            for item in items {
                guard !isPastDeadline() else {
                    return Search(result: .notPressed, reason: .timedOut, menusRead: search.menusRead, itemsRead: search.itemsRead)
                }
                search.itemsRead += 1
                guard let title = bar.title(of: item), wanted.contains(ScreenIntentResolver.normalizedName(title)) else {
                    continue
                }
                guard bar.isEnabled(item) else {
                    sawDisabled = true
                    continue
                }
                willPress()
                switch bar.press(item) {
                case .done:
                    search.result = .pressed
                    search.reason = .pressed
                case .refused:
                    search.result = .notPressed
                    search.reason = .refused
                case .unclear:
                    search.result = .unconfirmed
                    search.reason = .unclear
                }
                return search
            }
        }
        if sawDisabled { search.reason = .disabled }
        return search
    }

    /// 枚举顶层菜单（跳过索引 0 的 Apple 菜单）下所有当前可用的直接菜单项标题。
    static func listEnabled<Bar: CommandMenuBar>(
        in bar: Bar,
        maxMenus: Int = 10,
        maxItemsPerMenu: Int = 30,
        maxTotalItems: Int = 120,
        isPastDeadline: () -> Bool
    ) -> [MenuGroup] {
        guard let menus = bar.topMenus() else { return [] }
        var groups: [MenuGroup] = []
        var total = 0
        for menu in menus.dropFirst() {
            guard groups.count < maxMenus, total < maxTotalItems, !isPastDeadline() else { break }
            let menuTitle = (bar.title(of: menu) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let items = bar.directItems(of: menu) else { continue }
            var enabledTitles: [String] = []
            for item in items {
                guard enabledTitles.count < maxItemsPerMenu, total < maxTotalItems, !isPastDeadline() else { break }
                guard let rawTitle = bar.title(of: item) else { continue }
                let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty, bar.isEnabled(item) else { continue }
                enabledTitles.append(title)
                total += 1
            }
            if !enabledTitles.isEmpty {
                groups.append(MenuGroup(menu: menuTitle.isEmpty ? "Menu" : menuTitle, items: enabledTitles))
            }
        }
        return groups
    }
}

/// What the menu command needs from an app's menu bar.
protocol CommandMenuBar {
    associatedtype Element
    /// The top menus, left to right (the Apple menu first); nil when the app has no menu bar to read.
    func topMenus() -> [Element]?
    /// The direct items of a top menu: the items of its menu, not those of their submenus.
    func directItems(of topMenu: Element) -> [Element]?
    func title(of item: Element) -> String?
    func isEnabled(_ item: Element) -> Bool
    func press(_ item: Element) -> AXMenuCommand.PressAnswer
}

/// An app's menu bar read through Accessibility, each call bounded by the time left until `deadline`.
private struct AXCommandMenuBar: CommandMenuBar {
    let pid: pid_t
    let deadline: ContinuousClock.Instant

    func topMenus() -> [AXUIElement]? {
        let application = AXUIElementCreateApplication(pid)
        guard let bar = element(application, kAXMenuBarAttribute as String) else { return nil }
        return elements(bar, kAXChildrenAttribute as String)
    }

    func directItems(of topMenu: AXUIElement) -> [AXUIElement]? {
        // A menu bar item holds one menu (AXMenu), whose children are the items.
        guard let menu = elements(topMenu, kAXChildrenAttribute as String)?.first else { return nil }
        return elements(menu, kAXChildrenAttribute as String)
    }

    func title(of item: AXUIElement) -> String? {
        bound(item)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    func isEnabled(_ item: AXUIElement) -> Bool {
        bound(item)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    func press(_ item: AXUIElement) -> AXMenuCommand.PressAnswer {
        bound(item)
        switch AXUIElementPerformAction(item, kAXPressAction as CFString) {
        case .success: return .done
        case .actionUnsupported, .invalidUIElement, .illegalArgument, .notImplemented, .apiDisabled: return .refused
        default: return .unclear
        }
    }

    /// Lets one call on `element` wait only for the time left.
    private func bound(_ element: AXUIElement) {
        let left = ContinuousClock.now.duration(to: deadline)
        let seconds = Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18
        AXUIElementSetMessagingTimeout(element, Float(max(0.005, seconds)))
    }

    private func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        bound(element)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        bound(element)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let array = value as? [AnyObject] else { return nil }
        return array.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? unsafeDowncast(item, to: AXUIElement.self) : nil
        }
    }
}

/// Resumes a continuation once: with the work's outcome, or with the deadline's, whichever comes first.
private final class ResumeOnce<Value: Sendable>: Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
    }

    func resume(_ outcome: Value) {
        let pending = continuation.withLock { current -> CheckedContinuation<Value, Never>? in
            defer { current = nil }
            return current
        }
        pending?.resume(returning: outcome)
    }
}
