import AppKit
import ApplicationServices
import Foundation
import CPMDiveCore
import CPMDivePlatform

/// Pure helpers for validating and sorting application references without touching `NSWorkspace`.
public enum ApplicationResolutionHelper: Sendable {
    /// Returns whether an input string looks like a reverse-DNS bundle identifier.
    public static func looksLikeBundleID(_ identifier: String) -> Bool {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains(" ") else { return false }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty }
    }

    /// Validates that a URL has a non-empty scheme before opening it via `NSWorkspace`.
    public static func validateURL(_ url: URL) throws {
        guard let scheme = url.scheme, !scheme.isEmpty else {
            throw CPMDiveError.invalidInput("URL must include a scheme: \(url.absoluteString)")
        }
    }

    /// Outcome of comparing a running process found by PID against an expected `AppRef`.
    public enum PIDMatchResult: Equatable, Sendable {
        case match
        case mismatch(reason: String)
    }

    /// Verifies that a live process found by PID matches the expected bundle ID (or name when bundle ID is absent).
    public static func verifyPIDIdentity(
        expected: AppRef,
        actualBundleID: String?,
        actualName: String?
    ) -> PIDMatchResult {
        if let expectedBundle = expected.bundleID, !expectedBundle.isEmpty {
            guard let actualBundleID, actualBundleID == expectedBundle else {
                let found = actualBundleID ?? actualName ?? "<unknown>"
                return .mismatch(
                    reason: "PID \(expected.pid) belongs to '\(found)', expected bundle '\(expectedBundle)'"
                )
            }
            return .match
        }

        let expectedName = expected.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !expectedName.isEmpty {
            guard let actualName, actualName.caseInsensitiveCompare(expectedName) == .orderedSame else {
                let found = actualName ?? actualBundleID ?? "<unknown>"
                return .mismatch(
                    reason: "PID \(expected.pid) belongs to '\(found)', expected '\(expectedName)'"
                )
            }
        }
        return .match
    }

    /// Normalizes and deterministically sorts running applications by name then PID.
    public static func sortedApps(_ apps: [AppRef]) -> [AppRef] {
        apps.sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.pid < rhs.pid
        }
    }
}

/// Manages macOS applications via `NSWorkspace`.
public final class WorkspaceApplicationController: ApplicationController, @unchecked Sendable {
    private let workspace: NSWorkspace
    private let searchRoots: [URL]

    /// - Parameter searchRoots: Folders searched when LaunchServices does not know the app. Defaults to
    ///   the standard application folders, including `~/Applications`.
    public init(workspace: NSWorkspace = .shared, searchRoots: [URL] = InstalledApplicationScanner.defaultRoots) {
        self.workspace = workspace
        self.searchRoots = searchRoots
    }

    /// Opens an application by bundle identifier, absolute `.app` path, or display name.
    public func open(application: String) async throws -> AppRef {
        try Task.checkCancellation()
        let trimmed = application.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CPMDiveError.invalidInput("Application name must not be empty")
        }
        if trimmed == "dev.versailles.action.show-desktop" {
            return await MainActor.run { revealDesktop() }
        }

        guard let appURL = resolveApplicationURL(for: trimmed) else {
            throw CPMDiveError.invalidInput(ApplicationOpenFailure.notFoundReason(trimmed))
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        do {
            let running = try await workspace.openApplication(at: appURL, configuration: config)
            Self.bringToFront(running)
            return Self.makeAppRef(from: running, fallbackName: trimmed)
        } catch is CancellationError {
            throw CPMDiveError.cancelled
        } catch {
            throw CPMDiveError.providerUnavailable(
                ApplicationOpenFailure.launchFailedReason(trimmed, detail: error.localizedDescription)
            )
        }
    }

    /// Opens a URL in its default macOS handler.
    public func open(url: URL) async throws {
        try Task.checkCancellation()
        try ApplicationResolutionHelper.validateURL(url)

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        do {
            _ = try await workspace.open(url, configuration: config)
        } catch is CancellationError {
            throw CPMDiveError.cancelled
        } catch {
            throw CPMDiveError.providerUnavailable("Failed to open URL '\(url.absoluteString)': \(error.localizedDescription)")
        }
    }

    /// Opens a URL with `application` when it is one of the apps macOS lists for that URL (a browser for
    /// `https`), otherwise in the URL's default handler. The app comes to the front with the URL.
    public func open(url: URL, with application: AppRef) async throws {
        try Task.checkCancellation()
        try ApplicationResolutionHelper.validateURL(url)
        guard let appURL = handlerURL(for: url, application: application) else {
            try await open(url: url)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            _ = try await workspace.open([url], withApplicationAt: appURL, configuration: config)
        } catch is CancellationError {
            throw CPMDiveError.cancelled
        } catch {
            throw CPMDiveError.providerUnavailable(
                "Failed to open URL '\(url.absoluteString)' with \(application.name): \(error.localizedDescription)"
            )
        }
    }

    /// The bundle of `application` (found by its running process, else by bundle identifier) when macOS lists
    /// it among the apps that open `url`; nil otherwise, and the URL goes to its default handler.
    func handlerURL(for url: URL, application: AppRef) -> URL? {
        let running = workspace.runningApplications.first { $0.processIdentifier == application.pid && !$0.isTerminated }
        let byBundleID = application.bundleID.flatMap { workspace.urlForApplication(withBundleIdentifier: $0) }
        guard let appURL = running?.bundleURL ?? byBundleID else { return nil }
        let handlers = Set(workspace.urlsForApplications(toOpen: url).map(\.standardizedFileURL))
        return handlers.contains(appURL.standardizedFileURL) ? appURL : nil
    }

    /// Activates an already running application matching PID, bundle ID or name.
    ///
    /// Fails with `CPMDiveError.invalidInput` if `app.pid` is currently owned by a different app.
    public func activate(_ app: AppRef) async throws {
        try Task.checkCancellation()
        guard let target = try findRunningApplication(matching: app) else {
            throw CPMDiveError.invalidInput("Application is not running: \(app.name)")
        }
        guard !target.isTerminated else {
            throw CPMDiveError.invalidInput("Application is terminated: \(app.name)")
        }
        if target.isHidden { target.unhide() }
        // If an app is running with no visible windows (hidden/closed), reopening its bundle
        // asks macOS to restore or open a main window (e.g. WPS Office, Finder, Notes).
        if let bundleURL = target.bundleURL, !Self.hasVisibleWindow(pid: target.processIdentifier) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await workspace.openApplication(at: bundleURL, configuration: config)
        }
        guard target.activate() else {
            throw CPMDiveError.providerUnavailable("Failed to activate application: \(app.name)")
        }
        Self.bringToFront(target)
    }

    /// Returns regular user-visible running applications sorted by name then PID.
    public func runningApplications() async throws -> [AppRef] {
        try Task.checkCancellation()
        let apps = workspace.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .map { Self.makeAppRef(from: $0, fallbackName: $0.bundleIdentifier ?? "pid-\($0.processIdentifier)") }
        return ApplicationResolutionHelper.sortedApps(apps)
    }

    private func resolveApplicationURL(for identifier: String) -> URL? {
        // 先走内置别名映射（如“反重力”/“Anti-Gravity”/“WPS”），再按原始名称查找。
        let normalizedKey = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let candidates: [String]
        if let mapped = FastPathConfig.defaultAppAliases[normalizedKey], mapped != identifier {
            candidates = [mapped, identifier]
        } else {
            candidates = [identifier]
        }

        let fileManager = FileManager.default
        for candidate in candidates {
            if candidate.hasPrefix("/") || candidate.hasSuffix(".app") {
                let url = URL(fileURLWithPath: candidate)
                if fileManager.fileExists(atPath: url.path) {
                    return url
                }
            }

            if let url = workspace.urlForApplication(withBundleIdentifier: candidate) {
                return url
            }

            if let runningURL = workspace.runningApplications.first(where: {
                !$0.isTerminated && RunningApplicationName.matches($0, name: candidate)
            })?.bundleURL {
                return runningURL
            }

            // LaunchServices only knows apps it has registered. An app the scanner found by folder (for
            // example one just copied into ~/Applications) is looked up here by its own Info.plist.
            if let found = Self.findBundle(identifier: candidate, in: searchRoots, fileManager: fileManager) {
                return found
            }
        }
        return nil
    }

    /// Finds an `.app` in `roots` (and one level of plain subfolders) whose file name, bundle identifier
    /// or display names equal `identifier`, ignoring case and optional spaces/hyphens. Earlier roots win.
    static func findBundle(identifier: String, in roots: [URL], fileManager: FileManager = .default) -> URL? {
        let fileName = identifier.hasSuffix(".app") ? identifier : "\(identifier).app"
        let wanted = identifier.hasSuffix(".app") ? String(identifier.dropLast(4)) : identifier
        let compactWanted = compactName(wanted)
        func nameMatches(_ candidate: String) -> Bool {
            candidate.caseInsensitiveCompare(wanted) == .orderedSame
                || (!compactWanted.isEmpty && compactName(candidate) == compactWanted)
        }
        func matches(_ app: URL) -> Bool {
            if app.lastPathComponent.caseInsensitiveCompare(fileName) == .orderedSame { return true }
            let stem = app.deletingPathExtension().lastPathComponent
            if nameMatches(stem) { return true }
            guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return false }
            if let bundleID = plist["CFBundleIdentifier"] as? String,
               bundleID.caseInsensitiveCompare(wanted) == .orderedSame { return true }
            let names = ApplicationDisplayName.resolve(bundleURL: app, infoPlist: plist)
            return ([names.display] + names.alternates).contains(where: nameMatches)
        }
        func children(_ folder: URL) -> [URL] {
            (try? fileManager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            )) ?? []
        }
        for root in roots {
            let entries = children(root)
            if let hit = entries.first(where: { $0.pathExtension.lowercased() == "app" && matches($0) }) { return hit }
            for folder in entries where folder.pathExtension.lowercased() != "app" {
                if let hit = children(folder).first(where: { $0.pathExtension.lowercased() == "app" && matches($0) }) {
                    return hit
                }
            }
        }
        return nil
    }

    private static func compactName(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func findRunningApplication(matching app: AppRef) throws -> NSRunningApplication? {
        if let byPID = NSRunningApplication(processIdentifier: app.pid), !byPID.isTerminated {
            let match = ApplicationResolutionHelper.verifyPIDIdentity(
                expected: app,
                actualBundleID: byPID.bundleIdentifier,
                actualName: RunningApplicationName.localized(byPID)
            )
            if case let .mismatch(reason) = match {
                throw CPMDiveError.invalidInput("Cannot activate recycled PID: \(reason)")
            }
            return byPID
        }
        if let bundleID = app.bundleID,
           let byBundle = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated }) {
            return byBundle
        }
        return workspace.runningApplications.first { running in
            !running.isTerminated && RunningApplicationName.matches(running, name: app.name)
        }
    }

    /// 通过 WindowServer 级 `hideOtherApplications()` 隐藏所有其他常规应用，再激活 Finder 并兜底最小化残余窗口，
    /// 避免异步切换焦点导致 `running.hide()` 静默失败。
    @MainActor
    private func revealDesktop() -> AppRef {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps = workspace.runningApplications.filter { !$0.isTerminated }
        let finderApp = apps.first { $0.bundleIdentifier == "com.apple.finder" }

        // 先让 WindowServer 统一隐藏除本辅助进程外的所有常规应用，再切到桌面（Finder）。
        workspace.hideOtherApplications()
        let finderActivated = finderApp?.activate() ?? false

        var hiddenCount = 0
        var minimizedCount = 0
        for running in apps {
            if running.bundleIdentifier == "com.apple.finder" { continue }
            guard running.activationPolicy == .regular, running.processIdentifier != ownPID else { continue }
            if running.isHidden {
                hiddenCount += 1
            } else if running.hide() {
                hiddenCount += 1
            } else {
                minimizedCount += Self.minimizeWindows(of: running.processIdentifier)
            }
        }
        if let finder = finderApp {
            minimizedCount += Self.minimizeWindows(of: finder.processIdentifier)
            ShortcutTrace.log("show-desktop hideOthers=true finderActivated=\(finderActivated) hidden=\(hiddenCount) minimized=\(minimizedCount)")
            return Self.makeAppRef(from: finder, fallbackName: "Finder")
        }
        ShortcutTrace.log("show-desktop hideOthers=true finderActivated=\(finderActivated) hidden=\(hiddenCount) minimized=\(minimizedCount)")
        return AppRef(bundleID: "com.apple.finder", name: "Finder", pid: 0)
    }

    private static func minimizeWindows(of pid: pid_t) -> Int {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.1)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement] else {
            return 0
        }
        var count = 0
        for window in windows {
            var fullScreenValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullScreenValue) == .success,
               let isFullScreen = fullScreenValue as? Bool, isFullScreen {
                _ = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
            }
            var minimizedValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedValue) == .success,
               let already = minimizedValue as? Bool, already {
                continue
            }
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(window, kAXMinimizedAttribute as CFString, &settable) == .success,
               settable.boolValue,
               AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                count += 1
            }
        }
        return count
    }

    private static func makeAppRef(from running: NSRunningApplication, fallbackName: String) -> AppRef {
        AppRef(
            bundleID: running.bundleIdentifier,
            name: RunningApplicationName.localized(running) ?? fallbackName,
            pid: running.processIdentifier
        )
    }

    /// Unhides the app, restores any minimized windows, and raises the first window to the front.
    private static func bringToFront(_ app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        _ = app.activate()
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement], !windows.isEmpty else {
            return
        }
        for window in windows {
            var minimizedValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedValue) == .success,
               let minimized = minimizedValue as? Bool, minimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }
        if let primary = windows.first {
            AXUIElementPerformAction(primary, kAXRaiseAction as CFString)
        }
    }

    private static func hasVisibleWindow(pid: pid_t) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement], !windows.isEmpty else {
            return false
        }
        return windows.contains { window in
            var minimizedValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedValue) == .success,
               let minimized = minimizedValue as? Bool {
                return !minimized
            }
            return true
        }
    }
}
