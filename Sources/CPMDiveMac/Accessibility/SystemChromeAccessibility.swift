import AppKit
import ApplicationServices
import Foundation
import CPMDiveCore

/// 读取 macOS 系统常驻界面（菜单栏控制中心状态项、已展开的控制中心弹出面板、Dock 应用图标）的精确 AX 坐标。
/// 这些元素隶属于 `com.apple.controlcenter` / `com.apple.dock` 等系统代理进程，
/// 不会出现在普通前台应用的 AX 树中；补充读取后可实现 100% 像素级精准圈选与定位。
public enum SystemChromeAccessibility: Sendable {
    public static func snapshotElements(maxElements: Int = 80) -> [ScreenElement] {
        var collected: [ScreenElement] = []
        var nextIndex = 1

        // 1. 控制中心：右上角菜单栏状态项 + 当前展开的控制中心弹出窗口（如显示器亮度/音量滑块）
        if let ccApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first {
            let ref = AppRef(bundleID: "com.apple.controlcenter", name: ccApp.localizedName ?? "控制中心", pid: ccApp.processIdentifier)
            let axApp = AXUIElementCreateApplication(ccApp.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.12)

            for barAttr in [kAXExtrasMenuBarAttribute, kAXMenuBarAttribute] where collected.count < maxElements {
                if let bar = copyElement(axApp, attribute: barAttr) {
                    collectTree(
                        root: bar,
                        app: ref,
                        depth: 0,
                        maxDepth: 3,
                        into: &collected,
                        nextIndex: &nextIndex,
                        limit: maxElements
                    )
                }
            }
            if let windows = copyElementArray(axApp, attribute: kAXWindowsAttribute) {
                for window in windows where collected.count < maxElements {
                    collectTree(
                        root: window,
                        app: ref,
                        depth: 0,
                        maxDepth: 7,
                        into: &collected,
                        nextIndex: &nextIndex,
                        limit: maxElements
                    )
                }
            }
        }

        // 2. 系统菜单栏其他图标（如输入法、Wi-Fi、时钟等）
        if collected.count < maxElements,
           let sysUI = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systemuiserver").first {
            let ref = AppRef(bundleID: "com.apple.systemuiserver", name: "SystemUIServer", pid: sysUI.processIdentifier)
            let axApp = AXUIElementCreateApplication(sysUI.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.10)
            if let extrasBar = copyElement(axApp, attribute: kAXExtrasMenuBarAttribute) {
                collectFlatChildren(
                    of: extrasBar,
                    app: ref,
                    defaultRole: .button,
                    into: &collected,
                    nextIndex: &nextIndex,
                    limit: maxElements
                )
            }
        }

        // 3. Dock 栏应用图标（系统设置、访达、浏览器等）
        if collected.count < maxElements,
           let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            let ref = AppRef(bundleID: "com.apple.dock", name: "Dock", pid: dockApp.processIdentifier)
            let axApp = AXUIElementCreateApplication(dockApp.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.12)
            if let children = copyElementArray(axApp, attribute: kAXChildrenAttribute) {
                for child in children where collected.count < maxElements {
                    if copyString(child, attribute: kAXRoleAttribute) == "AXList" {
                        collectFlatChildren(
                            of: child,
                            app: ref,
                            defaultRole: .button,
                            into: &collected,
                            nextIndex: &nextIndex,
                            limit: maxElements
                        )
                    }
                }
            }
        }

        return collected
    }

    private static func collectFlatChildren(
        of parent: AXUIElement,
        app: AppRef,
        defaultRole: ElementRole,
        into out: inout [ScreenElement],
        nextIndex: inout Int,
        limit: Int
    ) {
        guard let children = copyElementArray(parent, attribute: kAXChildrenAttribute) else { return }
        for child in children where out.count < limit {
            if let element = makeScreenElement(child, app: app, fallbackRole: defaultRole, index: nextIndex) {
                out.append(element)
                nextIndex += 1
            }
        }
    }

    private static func collectTree(
        root: AXUIElement,
        app: AppRef,
        depth: Int,
        maxDepth: Int,
        into out: inout [ScreenElement],
        nextIndex: inout Int,
        limit: Int
    ) {
        guard depth <= maxDepth, out.count < limit else { return }
        let rawRole = copyString(root, attribute: kAXRoleAttribute) ?? ""
        if rawRole != "AXWindow",
           let element = makeScreenElement(root, app: app, fallbackRole: nil, index: nextIndex) {
            out.append(element)
            nextIndex += 1
        }
        guard depth < maxDepth, let children = copyElementArray(root, attribute: kAXChildrenAttribute) else { return }
        for child in children where out.count < limit {
            collectTree(
                root: child,
                app: app,
                depth: depth + 1,
                maxDepth: maxDepth,
                into: &out,
                nextIndex: &nextIndex,
                limit: limit
            )
        }
    }

    private static func makeScreenElement(
        _ element: AXUIElement,
        app: AppRef,
        fallbackRole: ElementRole?,
        index: Int
    ) -> ScreenElement? {
        guard let frame = copyFrame(element), frame.size.width >= 10, frame.size.height >= 10 else { return nil }
        let rawRole = copyString(element, attribute: kAXRoleAttribute) ?? "AXUnknown"
        let subrole = copyString(element, attribute: kAXSubroleAttribute)
        let title = copyString(element, attribute: kAXTitleAttribute)
        let desc = copyString(element, attribute: kAXDescriptionAttribute)
        let help = copyString(element, attribute: kAXHelpAttribute)
        let value = copyString(element, attribute: kAXValueAttribute)
        let identifier = copyString(element, attribute: "AXIdentifier")
        let normalizedLabel = desc ?? (identifier?.lowercased().contains("controlcenter") == true ? "控制中心" : nil)
        let hasText = [title, normalizedLabel, help, value].contains { ($0?.isEmpty == false) }
        let mapped = mapRole(rawRole, subrole: subrole) ?? fallbackRole ?? .other
        guard hasText || mapped == .slider || mapped == .button else { return nil }
        return ScreenElement(
            id: ElementID(rawValue: "sys\(index)"),
            role: mapped,
            rawRole: rawRole,
            subrole: subrole,
            title: title,
            label: normalizedLabel,
            value: value,
            help: help,
            frame: frame,
            isEnabled: true,
            isFocused: false,
            isSelected: false,
            actions: [],
            app: app
        )
    }

    private static func mapRole(_ rawRole: String, subrole: String?) -> ElementRole? {
        switch rawRole {
        case "AXButton", "AXMenuBarItem", "AXDockItem": return .button
        case "AXSlider", "AXValueIndicator": return .slider
        case "AXCheckBox": return .checkbox
        case "AXStaticText": return .staticText
        case "AXTextField": return .textField
        default:
            if subrole == "AXApplicationDockItem" { return .button }
            return nil
        }
    }

    private static func copyElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func copyElementArray(_ element: AXUIElement, attribute: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let array = ref as? [AXUIElement]
        else { return nil }
        return array
    }

    private static func copyString(_ element: AXUIElement, attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let str = ref as? String
        else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func copyFrame(_ element: AXUIElement) -> Rect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(posRef, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeDowncast(sizeRef, to: AXValue.self), .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite
        else { return nil }
        return Rect(x: Double(point.x), y: Double(point.y), width: Double(size.width), height: Double(size.height))
    }
}
