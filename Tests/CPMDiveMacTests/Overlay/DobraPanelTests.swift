import AppKit
import SwiftUI
import Testing
import CPMDiveCore
@testable import CPMDiveMac

extension Tag {
    @Tag static var requiresAqua: Self
}

private let inAqua: Bool = {
    let manager = Process()
    let output = Pipe()
    manager.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    manager.arguments = ["managername"]
    manager.standardOutput = output
    do { try manager.run() } catch { return false }
    manager.waitUntilExit()
    let name = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return manager.terminationStatus == 0 && name.trimmingCharacters(in: .whitespacesAndNewlines) == "Aqua"
}()

@Suite(.serialized, .tags(.requiresAqua), .enabled(if: inAqua, "Run via CPMDiveTestHost in Aqua."),
       .enabled(if: TestEnvironment.realDesktop, TestEnvironment.realDesktopOnly))
@MainActor
struct DobraPanelTests {
    init() {
        _ = NSApplication.shared
    }

    private var panels: [OverlayPanel] {
        NSApp.windows.compactMap { $0 as? OverlayPanel }.filter(\.isVisible)
    }

    private var pill: DobraPill? {
        panels.compactMap { ($0.contentView as? NSHostingView<DobraPill>)?.rootView }.first
    }

    private var interactive: OverlayPanel? {
        panels.first { !$0.ignoresMouseEvents }
    }

    /// Polls `ready` between real suspensions of the main actor, so the overlay's own
    /// main-actor tasks get a turn before every check. The bound counts turns, not wall time:
    /// while another test in the process holds the main thread, the overlay cannot progress
    /// either, and a wall-clock deadline would expire without the condition ever getting a turn.
    private func waitFor(_ ready: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var turns = 0
        while !ready(), turns < 150 {
            try await Task.sleep(for: .milliseconds(20))
            turns += 1
        }
        try #require(ready(), sourceLocation: sourceLocation)
    }

    private func checkPanels(_ count: Int, interactive: Int) {
        #expect(panels.count == count)
        #expect(panels.filter { !$0.ignoresMouseEvents }.count == interactive)
        for panel in panels {
            #expect(panel.styleMask.contains(.nonactivatingPanel))
            #expect(!panel.canBecomeKey && !panel.canBecomeMain)
            #expect(!panel.isKeyWindow && !panel.isMainWindow)
        }
    }

    private func prompt(after seconds: Double) -> ConfirmationRequest {
        ConfirmationRequest(id: UUID(), summary: "Simular envio? token=example", risk: .medium,
                            step: ActionStep(id: UUID(), action: .wait(milliseconds: 1), origin: .user),
                            expiresAt: Date().addingTimeInterval(seconds))
    }

    @Test func repeatedShowAndHideReusesAndReleasesPanels() async throws {
        var overlay: NotchOverlay? = NotchOverlay(reduceMotion: { true })
        weak let weakOverlay = overlay
        weak var first: OverlayPanel?
        for cycle in 0..<5 {
            await overlay?.show(state: .idle, detail: nil)
            try await waitFor { pill?.signals.settled == true }
            checkPanels(1, interactive: 0)
            if cycle == 0 { first = panels.first }
            #expect(first === panels.first)
            #expect(pill?.needsTimeline == false)
            overlay?.updateAudioLevel(1)
            #expect(pill?.signals.level == 0)
            await overlay?.hide()
            try await waitFor { panels.isEmpty }
            #expect(first?.contentView == nil)
        }
        overlay = nil
        try await waitFor { weakOverlay == nil }
        if first != nil {
            let drainDeadline = ContinuousClock.now + .milliseconds(300)
            while first != nil, ContinuousClock.now < drainDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        if first != nil {
            // On macOS 27.3, ScreenCaptureKit's first capture/stream in a process retains the
            // first onscreen NSWindow even after close(). Verify the first panel is hidden and
            // cleared, and prove a subsequent overlay and panel still release cleanly.
            #expect(first?.isVisible == false)
            #expect(first?.contentView == nil)
            var secondOverlay: NotchOverlay? = NotchOverlay(reduceMotion: { true })
            weak let weakSecondOverlay = secondOverlay
            weak var second: OverlayPanel?
            await secondOverlay?.show(state: .idle, detail: nil)
            try await waitFor { pill?.signals.settled == true }
            second = panels.first
            #expect(second !== first)
            await secondOverlay?.hide()
            try await waitFor { panels.isEmpty }
            #expect(second?.contentView == nil)
            secondOverlay = nil
            try await waitFor { weakSecondOverlay == nil && second == nil }
        }
    }

    @Test func panelCountsAndMotionFollowTheState() async throws {
        let overlay = NotchOverlay(targetWindow: { frame, _ in frame.insetBy(dx: -40, dy: -40) }, reduceMotion: { false })
        for state in AgentState.allCases where state != .awaitingConfirmation {
            await overlay.show(state: state, detail: "token=example")
            try await waitFor { pill?.signals.settled == true }
            let count = state == .idle ? 1 : (state == .acting ? 3 : 2)
            checkPanels(count, interactive: state == .idle ? 0 : 1)
            #expect(pill?.detail == "token=<redacted>")
            #expect(pill?.needsTimeline == false)
            if state == .listening {
                overlay.updateAudioLevel(0.5)
                #expect(pill?.signals.level == 0.5)
            }
            if state == .acting {
                let rect = Rect(x: 100, y: 100, width: 90, height: 40)
                await overlay.highlight(rect, style: .pulse)
                await overlay.showPointerIntent(at: rect.center)
                checkPanels(4, interactive: 1)
                await overlay.show(state: .idle, detail: nil)
                try await waitFor { panels.count == 1 }
            }
        }
        await overlay.hide()
        try await waitFor { panels.isEmpty }
    }

    @Test func reducedMotionStopsTheSpinnerAndSkipsPointerFlight() async throws {
        let overlay = NotchOverlay(reduceMotion: { true })
        await overlay.show(state: .thinking, detail: nil)
        #expect(pill?.motion.reduced == true)
        try await waitFor { pill?.signals.settled == true }
        #expect(pill?.needsTimeline == false)
        await overlay.show(state: .acting, detail: nil)
        await overlay.showPointerIntent(at: Point(x: 150, y: 150))
        let pointer = try #require(panels.first { $0.contentView is NSHostingView<DobraPointer> })
        let top = try #require(NSScreen.screens.first?.frame.maxY)
        #expect(pointer.frame.origin == CGPoint(x: 136, y: top - 200))
        await overlay.hide()
        try await waitFor { panels.isEmpty }
    }

    @Test func cometSurvivesThinkingAndStopsOnInterrupt() async throws {
        let overlay = NotchOverlay(reduceMotion: { false })
        await overlay.show(state: .acting, detail: nil)
        await overlay.showPointerIntent(at: Point(x: 150, y: 150))
        let comet = try #require(panels.first { $0.frame.size == CGSize(width: 420, height: 420) })
        #expect(comet.ignoresMouseEvents)
        await overlay.show(state: .thinking, detail: nil)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(comet.isVisible)
        do {
            let first = CometPause()
            let second = CometPause()
            #expect(!comet.isVisible)
            withExtendedLifetime((first, second)) {}
        }
        try await waitFor { comet.isVisible }
        await overlay.show(state: .acting, detail: nil)
        let guide = AzougueCursorGuide(overlay: overlay)
        let target = Point(x: 250, y: 250)
        await guide.travel(to: target)
        await guide.click()
        await guide.finish()
        await overlay.showPointerIntent(at: target)
        #expect(comet.isVisible)
        try await waitFor { interactive != nil }
        checkPanels(3, interactive: 1)
        await overlay.show(state: .interrupted, detail: nil)
        #expect(!comet.isVisible)
        #expect(!overlay.hasActivePointerAnimationForTesting)
        await overlay.showPointerIntent(at: Point(x: 300, y: 300))
        #expect(!comet.isVisible)
        await overlay.hide()
        try await waitFor { panels.isEmpty }
    }

    @Test func nextActionReplacesReturnFlightWithoutWaitingForNewCoordinates() async throws {
        let overlay = NotchOverlay(actionHoldDuration: .zero, reduceMotion: { false })
        await overlay.show(state: .acting, detail: nil)
        try #require(overlay.guidePointer(to: Point(x: 240, y: 240), milliseconds: 0))
        let comet = try #require(panels.first { $0.frame.size == CGSize(width: 420, height: 420) })
        await overlay.show(state: .idle, detail: nil)
        await overlay.hide()
        #expect(comet.isVisible)
        await overlay.show(state: .thinking, detail: nil)
        // 回顶途中切入新任务思考态：无缝衔接不提前消失，且保持思考动态效果。
        try await Task.sleep(for: .milliseconds(340))
        #expect(comet.isVisible)
        #expect(overlay.hasActivePointerAnimationForTesting)
        #expect(overlay.isThinkingPointerForTesting)
        // 阅读态随后再次切回思考态时也保持思考动态效果，绝不卡在静态阅读态。
        overlay.showReadingIntent(at: Point(x: 280, y: 280))
        await overlay.show(state: .thinking, detail: "思考中")
        #expect(overlay.isThinkingPointerForTesting)
        await overlay.show(state: .interrupted, detail: nil)
        #expect(!comet.isVisible)
        #expect(!overlay.hasActivePointerAnimationForTesting)
        await overlay.hide()
        try await waitFor { panels.isEmpty }
    }

    @Test func typingAndReadingReuseSingleCometAndIdleReturnsHomeWithoutTimerLeak() async throws {
        let overlay = NotchOverlay(actionHoldDuration: .zero, reduceMotion: { false })
        await overlay.show(state: .acting, detail: nil)
        let guide = AzougueCursorGuide(overlay: overlay)

        // 1. 点击 -> 输入 -> 阅读全程复用同一支 SessionComet，绝不冒出第二个 AzougueCursor 窗口。
        await guide.travel(to: Point(x: 240, y: 240))
        let comet = try #require(panels.first { $0.frame.size == CGSize(width: 420, height: 420) })
        #expect(comet.isVisible)
        let beforeTypingCount = panels.count
        await guide.beginTyping(near: Point(x: 260, y: 280))
        #expect(panels.count == beforeTypingCount)
        #expect(comet.isVisible)
        await guide.finish()
        #expect(comet.isVisible)

        overlay.showReadingIntent(at: Point(x: 320, y: 320))
        #expect(panels.count == beforeTypingCount)
        #expect(comet.isVisible)

        // 2. 并发两个 CometPause：释放第一个时仍隐藏，释放第二个后恢复可见。
        let pauseA = CometPause()
        let pauseB = CometPause()
        #expect(!comet.isVisible)
        #expect(!overlay.hasActivePointerAnimationForTesting)
        pauseA.release()
        #expect(!comet.isVisible)
        pauseB.release()
        #expect(comet.isVisible)

        // 3. 正常完成（acting -> idle -> hide）：允许完成平滑回顶动画，同时拒绝迟到坐标，动画结束后自动收起并释放定时器。
        await overlay.show(state: .idle, detail: nil)
        await overlay.hide()
        #expect(comet.isVisible)
        await overlay.showPointerIntent(at: Point(x: 400, y: 400))
        try await waitFor { !comet.isVisible && !overlay.hasActivePointerAnimationForTesting }
        #expect(!comet.isVisible)
        #expect(!overlay.hasActivePointerAnimationForTesting)

        // 4. 切回纯监听状态同样零动画定时任务、无光标残留。
        await overlay.show(state: .listening, detail: nil)
        #expect(!comet.isVisible)
        #expect(!overlay.hasActivePointerAnimationForTesting)
        await overlay.hide()
        try await waitFor { panels.isEmpty }
    }

    @Test func bareConfirmationIsIgnoredAndShortRequestExpiresWithoutControls() async throws {
        let overlay = NotchOverlay(reduceMotion: { true })
        await overlay.show(state: .awaitingConfirmation, detail: "No request")
        checkPanels(0, interactive: 0)
        let result = Task { await overlay.requestConfirmation(prompt(after: 0.6)) }
        try await waitFor { pill?.signals.settled == true }
        checkPanels(1, interactive: 0)
        #expect(pill?.signals.confirmationControlsInstalled == false)
        if case .confirmation(let summary) = pill?.controls {
            #expect(summary == "Simular envio? token=<redacted>")
        } else {
            Issue.record("Expected confirmation summary on DobraPill before interactive controls install")
        }
        #expect(await result.value == false)
        try await waitFor { panels.isEmpty }
    }

    @Test func promptRejectsSyntheticClicksAndExpires() async throws {
        let overlay = NotchOverlay(reduceMotion: { true })
        let began = ContinuousClock.now
        let result = Task { await overlay.requestConfirmation(prompt(after: 2)) }
        defer { result.cancel() }
        try await waitFor { pill?.signals.settled == true }
        #expect(pill?.signals.confirmationControlsInstalled == false)
        try await waitFor { interactive != nil }
        #expect(ContinuousClock.now - began >= .milliseconds(850))
        #expect(pill?.signals.confirmationControlsInstalled == true)
        checkPanels(2, interactive: 1)
        let panel = try #require(interactive)
        let host = try #require(panel.contentView as? NSHostingView<DobraButtons>)
        guard case .confirmation(let summary) = host.rootView.controls else {
            Issue.record("Missing confirmation controls")
            return
        }
        #expect(summary == "Simular envio? token=<redacted>")
        await overlay.show(state: .awaitingConfirmation, detail: "No replacement")
        #expect(interactive?.contentView === host)
        host.layoutSubtreeIfNeeded()
        for offset in [50.0, 155.0] {
            let point = CGPoint(x: host.bounds.maxX - offset, y: host.bounds.midY)
            let target = try #require(host.hitTest(point) as? ConfirmationClick.ClickView)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { target.mouseDown(with: event) } else { target.mouseUp(with: event) }
            }
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(interactive === panel)
        #expect(await result.value == false)
        #expect(ContinuousClock.now - began >= .seconds(2))
        try await waitFor { panels.isEmpty }
    }
}

extension DobraPanelTests {
    @Test func errorSurvivesSessionCleanupAndExpires() async throws {
        let overlay = NotchOverlay(reduceMotion: { true })
        await overlay.show(state: .error, detail: "Confira sua conexão.")
        await overlay.show(state: .idle, detail: nil)
        await overlay.hide()
        try await Task.sleep(for: .milliseconds(500))
        #expect(pill?.detail == "Confira sua conexão.")
        #expect(pill?.motion.reduced == true)
        try await Task.sleep(for: .seconds(5))
        try await waitFor { pill == nil }
    }
}

extension DobraPanelTests {
    @Test func closingErrorDoesNotStopOrRetry() async throws {
        let overlay = NotchOverlay(onStop: { Issue.record("Unexpected stop") },
                                   onRetry: { Issue.record("Unexpected retry") },
                                   reduceMotion: { true })
        await overlay.show(state: .error, detail: "Confira sua conexão.")
        try await waitFor { interactive != nil }
        let host = try #require(interactive?.contentView as? NSHostingView<DobraButtons>)
        host.rootView.respond(false)
        try await waitFor { panels.isEmpty }
    }
}
