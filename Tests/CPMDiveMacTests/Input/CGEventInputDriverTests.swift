import CoreGraphics
import Foundation
import Testing
import CPMDiveCore
@testable import CPMDiveMac
import CPMDivePlatform

extension Tag {
    /// Marks tests that require macOS TCC grants (Accessibility / Input Monitoring) and an Aqua GUI session.
    @Tag static var requiresTCC: Self
}

@Suite("CGEventInputDriver mapping and filtering")
struct CGEventInputDriverTests {
    @Test func everyCanonicalKeyNameMapsToAVirtualKeyCode() {
        // A media key has none: it is sent as a system media event (`MediaKeyEventTests`).
        for key in KeyName.allCases {
            #expect((CGInputMapping.keyCode(forKey: key.rawValue) != nil) != (CGInputMapping.mediaKeyType(for: key) != nil))
        }
        #expect(CGInputMapping.keyCode(for: .escape) == 0x35)
        #expect(CGInputMapping.keyCode(for: .return) == 0x24)
        #expect(CGInputMapping.keyCode(for: .a) == 0x00)
        #expect(CGInputMapping.keyCode(forKey: "unknown-key") == nil)
    }

    @Test func modifiersMapToExpectedCGEventFlags() {
        let flags = CGInputMapping.eventFlags(for: [.command, .shift, .option, .control, .function])
        #expect(flags.contains(.maskCommand))
        #expect(flags.contains(.maskShift))
        #expect(flags.contains(.maskAlternate))
        #expect(flags.contains(.maskControl))
        #expect(flags.contains(.maskSecondaryFn))
    }

    @Test func mouseButtonsMapToMatchingEventTypes() {
        let left = CGInputMapping.mouseSpec(for: .left)
        #expect(left.button == .left && left.down == .leftMouseDown && left.up == .leftMouseUp)

        let right = CGInputMapping.mouseSpec(for: .right)
        #expect(right.button == .right && right.down == .rightMouseDown && right.up == .rightMouseUp)

        let middle = CGInputMapping.mouseSpec(for: .middle)
        #expect(middle.button == .center && middle.down == .otherMouseDown && middle.up == .otherMouseUp)
    }

    @Test func scrollDeltasClampSafely() {
        #expect(CGInputMapping.clampedScrollDelta(-42.6) == -43)
        #expect(CGInputMapping.clampedScrollDelta(Double.nan) == 0)
        #expect(CGInputMapping.clampedScrollDelta(Double.infinity) == 0)
        #expect(CGInputMapping.clampedScrollDelta(1e20) == Int32.max)
        #expect(CGInputMapping.clampedScrollDelta(-1e20) == Int32.min)

        // 过小滚动步长（如模型误传行数 -5）自动放大到有效翻屏幅度并拆段，总和守恒。
        let boosted = CGInputMapping.scrollStepDeltas(dx: 0, dy: -5)
        #expect(boosted.count == 4)
        #expect(boosted.reduce(0) { $0 + $1.dy } == -420)

        let large = CGInputMapping.scrollStepDeltas(dx: 0, dy: -800)
        #expect(large.count == 4)
        #expect(large.reduce(0) { $0 + $1.dy } == -800)

        let zero = CGInputMapping.scrollStepDeltas(dx: 0, dy: 0)
        #expect(zero.count == 1 && zero[0].dx == 0 && zero[0].dy == 0)
    }

    @Test func unicodeChunkerPreservesAccentsEmojiAndLongText() {
        let sample = "Olá, Versailles — ação 123 🚀🎉 café com pão e açúcar"
        let chunks = UnicodeTypingChunker.chunk(sample, maxUTF16Units: 20)

        #expect(chunks.count > 1)
        #expect(chunks.allSatisfy { $0.count <= 20 })
        let reconstructed = chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        #expect(reconstructed == sample)
        #expect(UnicodeTypingChunker.chunk("").isEmpty)
    }

    @Test func classifierFiltersAgentTaggedEventsAndAutoRepeatEscape() {
        let classifier = CGUserInputClassifier(agentTag: 0x5645_5253_0000_0001)
        let now = Date(timeIntervalSince1970: 500)

        #expect(classifier.isAgentEvent(userData: 0x5645_5253_0000_0001))
        #expect(!classifier.isAgentEvent(userData: 0))

        #expect(classifier.classify(type: .mouseMoved, userData: classifier.agentTag) == nil)
        #expect(classifier.classify(type: .leftMouseDown, userData: classifier.agentTag) == nil)
        #expect(classifier.classify(
            type: .keyDown,
            keyCode: CGUserInputClassifier.escapeKeyCode,
            userData: classifier.agentTag,
            timestamp: now
        ) == nil)

        #expect(classifier.classify(type: .mouseMoved, userData: 0) == .mouseMoved)
        #expect(classifier.classify(type: .leftMouseDown, userData: 0) == .mouseClicked)
        #expect(classifier.classify(type: .rightMouseDown, userData: 0) == .mouseClicked)
        #expect(classifier.classify(type: .keyDown, keyCode: 0, userData: 0) == .keyPressed)
        #expect(classifier.classify(
            type: .keyDown,
            keyCode: CGUserInputClassifier.escapeKeyCode,
            isAutoRepeat: true,
            userData: 0,
            timestamp: now
        ) == nil)
        #expect(classifier.classify(
            type: .keyDown,
            keyCode: CGUserInputClassifier.escapeKeyCode,
            isAutoRepeat: false,
            userData: 0,
            timestamp: now
        ) == .escapePressed(now))
        #expect(classifier.classify(type: .keyUp, keyCode: 0, userData: 0) == nil)
    }

    @Test func isSyntheticFiltersTagNonHIDAndOwnPID() {
        let classifier = CGUserInputClassifier(agentTag: 0x5645_5253_0000_0001)
        let hid = Int64(CGEventSourceStateID.hidSystemState.rawValue)
        let otherPID: Int64 = 999_999

        // Real user input: HID source, foreign PID, no agent tag.
        #expect(!classifier.isSynthetic(userData: 0, sourceStateID: hid, sourceUnixProcessID: otherPID))
        // Agent's own tagged events are synthetic regardless of source.
        #expect(classifier.isSynthetic(userData: classifier.agentTag, sourceStateID: hid, sourceUnixProcessID: otherPID))
        // Synthetic injection from another process (non-HID source) is filtered.
        #expect(classifier.isSynthetic(userData: 0, sourceStateID: 0, sourceUnixProcessID: otherPID))
        // Events posted by this process itself are filtered.
        #expect(classifier.isSynthetic(
            userData: 0,
            sourceStateID: hid,
            sourceUnixProcessID: Int64(ProcessInfo.processInfo.processIdentifier)
        ))
    }

    @Test func classifyAppliesFullSyntheticFilterToKeyboardMovesAndClicks() {
        let classifier = CGUserInputClassifier(agentTag: 0x5645_5253_0000_0001)
        let hid = Int64(CGEventSourceStateID.hidSystemState.rawValue)
        let otherPID: Int64 = 999_999
        let now = Date(timeIntervalSince1970: 500)

        // Non-HID synthetic keyboard events never become user input (tagless included).
        #expect(classifier.classify(
            type: .keyDown, keyCode: 0, userData: 0,
            sourceStateID: 0, sourceUnixProcessID: otherPID, timestamp: now
        ) == nil)
        #expect(classifier.classify(
            type: .keyDown,
            keyCode: CGUserInputClassifier.escapeKeyCode,
            userData: 0,
            sourceStateID: 0, sourceUnixProcessID: otherPID, timestamp: now
        ) == nil)
        // Non-HID synthetic mouse moves are filtered too.
        #expect(classifier.classify(
            type: .mouseMoved, userData: 0,
            sourceStateID: 0, sourceUnixProcessID: otherPID, timestamp: now
        ) == nil)
        // Own-PID synthetic clicks are filtered.
        #expect(classifier.classify(
            type: .leftMouseDown, userData: 0,
            sourceStateID: hid,
            sourceUnixProcessID: Int64(ProcessInfo.processInfo.processIdentifier),
            timestamp: now
        ) == nil)
        // Genuine HID input from another process still classifies on all three signals.
        #expect(classifier.classify(
            type: .keyDown, keyCode: 0, userData: 0,
            sourceStateID: hid, sourceUnixProcessID: otherPID, timestamp: now
        ) == .keyPressed)
        #expect(classifier.classify(
            type: .mouseMoved, userData: 0,
            sourceStateID: hid, sourceUnixProcessID: otherPID, timestamp: now
        ) == .mouseMoved)
        #expect(classifier.classify(
            type: .leftMouseDown, userData: 0,
            sourceStateID: hid, sourceUnixProcessID: otherPID, timestamp: now
        ) == .mouseClicked)
        #expect(classifier.classify(
            type: .keyDown,
            keyCode: CGUserInputClassifier.escapeKeyCode,
            userData: 0,
            sourceStateID: hid, sourceUnixProcessID: otherPID, timestamp: now
        ) == .escapePressed(now))
    }

    @Test func userActivityHubBroadcastsAndTracksLifecycle() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var starts = 0
            var stops = 0
            func incStart() { lock.lock(); starts += 1; lock.unlock() }
            func incStop() { lock.lock(); stops += 1; lock.unlock() }
            func snapshot() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (starts, stops) }
        }
        let counter = Counter()
        let hub = UserActivityHub(
            onFirstSubscriber: { counter.incStart() },
            onLastSubscriberRemoved: { counter.incStop() }
        )

        let streamA = hub.makeStream()
        let streamB = hub.makeStream()
        #expect(hub.subscriberCount == 2)
        #expect(counter.snapshot().0 == 1)

        let event = UserInputEvent.mouseMoved
        hub.yield(event)

        var iteratorA = streamA.makeAsyncIterator()
        var iteratorB = streamB.makeAsyncIterator()
        #expect(await iteratorA.next() == event)
        #expect(await iteratorB.next() == event)

        hub.finishAll()
        #expect(hub.subscriberCount == 0)
        #expect(counter.snapshot().1 == 1)
    }

    /// Item B (rodada 5): the shared tap lives while any subscriber of EITHER hub exists.
    /// Emptying one hub must not stop the tap under the other hub's subscribers; only the
    /// combined emptiness stops it. Driven through the real hubs + `TapSubscriptionGate`
    /// (the same wiring the driver uses), no TCC / hardware needed.
    @Test func tapStaysAliveWhileEitherHubHasSubscribers() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var starts = 0
            var stops = 0
            func incStart() { lock.lock(); starts += 1; lock.unlock() }
            func incStop() { lock.lock(); stops += 1; lock.unlock() }
            func snapshot() -> (Int, Int) { lock.lock(); defer { lock.unlock() }; return (starts, stops) }
        }
        let counter = Counter()
        let gate = TapSubscriptionGate(
            onStart: { counter.incStart() },
            onStop: { counter.incStop() }
        )
        let portable = UserActivityHub()
        portable.tapGate = gate
        portable.onFinishAll = { gate.hubEmptied(isMac: false) }
        let mac = MacUserActivityHub()
        mac.tapGate = gate
        mac.onFinishAll = { gate.hubEmptied(isMac: true) }

        // Hold the streams so their terminations cannot race the expectations.
        var held: [Any] = []
        held.append(portable.makeStream())
        held.append(mac.makeStream())
        #expect(counter.snapshot().0 == 1, "tap should start once for both hubs")
        #expect(gate.counts().portable == 1)
        #expect(gate.counts().mac == 1)

        // Emptying the portable hub alone must NOT stop the tap (mac hub still subscribed).
        portable.finishAll()
        #expect(counter.snapshot().1 == 0, "tap stopped while mac hub still had a subscriber")
        #expect(gate.counts().portable == 0)
        #expect(gate.counts().mac == 1)

        // Re-subscribing the emptied hub must not restart (tap already running).
        held.append(portable.makeStream())
        #expect(counter.snapshot().0 == 1)
        #expect(gate.counts().portable == 1)

        // Emptying both hubs stops the tap exactly once.
        mac.finishAll()
        #expect(counter.snapshot().1 == 0, "tap stopped while portable hub still had a subscriber")
        portable.finishAll()
        #expect(counter.snapshot().1 == 1)
        #expect(!gate.hasSubscribers)
        _ = held.count
    }

    @Test(.enabled(if: !CGPreflightPostEventAccess(), "Only runs when post-event TCC access is absent."))
    func executeReportsAccessibilityPermissionDeniedWhenUntrusted() async {
        let driver = CGEventInputDriver()
        do {
            try await driver.execute(.moveMouse(to: Point(x: 10, y: 10)))
            Issue.record("Expected permissionDenied(.accessibility) when post-event access is missing")
        } catch let error as CPMDiveError {
            #expect(error == .permissionDenied(.accessibility))
        } catch {
            Issue.record("Expected CPMDiveError.permissionDenied(.accessibility), got \(error)")
        }
    }

    @Test(
        .enabled(if: CGPreflightListenEventAccess(), "Requires Input Monitoring TCC; run via CPMDiveTestHost."),
        .enabled(if: TestEnvironment.realDesktop, TestEnvironment.realDesktopOnly),
        .tags(.requiresTCC)
    )
    func eventTapStartsAndStopsWhenInputMonitoringGranted() {
        let driver = CGEventInputDriver()
        let started = driver.startMonitoring()
        #expect(started)
        #expect(driver.isMonitoringActive)
        driver.stopMonitoring()
        #expect(!driver.isMonitoringActive)
    }

    /// The real driver posts the move and the release when the process may post events.
    @Test(.enabled(if: TestEnvironment.realDesktop, TestEnvironment.realDesktopOnly))
    func mouseUpBypassesCancellationCheckWhileOtherPrimitivesCheckCancellation() async {
        #expect(!CGEventInputDriver.shouldCheckCancellation(for: .mouseUp(button: .left, at: Point(x: 1, y: 2))))
        #expect(CGEventInputDriver.shouldCheckCancellation(for: .moveMouse(to: Point(x: 1, y: 2))))
        #expect(CGEventInputDriver.shouldCheckCancellation(for: .mouseDown(button: .left, at: Point(x: 1, y: 2))))
        #expect(CGEventInputDriver.shouldCheckCancellation(for: .typeText("hello")))

        let driver = CGEventInputDriver()
        let cancelledMove = Task { () -> String in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await driver.execute(.moveMouse(to: Point(x: 10, y: 10)))
                return "ok"
            } catch is CancellationError {
                return "cancelled"
            } catch let error as CPMDiveError {
                return "versailles:\(error)"
            } catch {
                return "other:\(error)"
            }
        }
        #expect(await cancelledMove.value == "cancelled")

        let cancelledMouseUp = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await driver.execute(.mouseUp(button: .left, at: Point(x: 10, y: 10)))
                return true
            } catch is CancellationError {
                return false
            } catch {
                // Any non-CancellationError (e.g. permissionDenied(.accessibility)) proves cancellation was bypassed.
                return true
            }
        }
        #expect(await cancelledMouseUp.value)
    }

    /// Starts the real event tap when Input Monitoring allows it.
    @Test(.enabled(if: TestEnvironment.realDesktop, TestEnvironment.realDesktopOnly))
    func concurrentStartAndStopMonitoringAreIdempotentAndSafe() async {
        let driver = CGEventInputDriver()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    for _ in 0..<5 {
                        if index.isMultiple(of: 2) {
                            _ = driver.startMonitoring()
                        } else {
                            driver.stopMonitoring()
                        }
                    }
                }
            }
        }
        driver.stopMonitoring()
        driver.stopMonitoring()
        #expect(!driver.isMonitoringActive)
    }

    @Test(
        .enabled(if: CGPreflightListenEventAccess(), "Requires Input Monitoring TCC; run via CPMDiveTestHost."),
        .enabled(if: TestEnvironment.realDesktop, TestEnvironment.realDesktopOnly),
        .tags(.requiresTCC)
    )
    func droppingDriverWhileMonitoringDoesNotLeak() {
        weak var weakDriver: CGEventInputDriver?
        do {
            let driver = CGEventInputDriver()
            weakDriver = driver
            #expect(driver.startMonitoring())
            #expect(driver.isMonitoringActive)
        }
        #expect(weakDriver == nil)
    }

    /// Issue #8: Chromium 系浏览器前台时垂直滚动折算为 PageDown/PageUp 次数，非 Chromium 应用返回 nil。
    @Test func chromiumScrollFallbackPlansPageKeysForChromiumBrowsers() {
        let down = CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: "com.google.Chrome", dy: -420)
        #expect(down?.key == .pageDown && down?.count == 1 && down?.isGlide == false)

        let slowGlide = CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: "com.google.Chrome", dy: -30)
        #expect(slowGlide?.key == .down && slowGlide?.count == 1 && slowGlide?.isGlide == true)

        let upMulti = CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: "com.microsoft.edgemac", dy: 1100)
        #expect(upMulti?.key == .pageUp && upMulti?.count == 2 && upMulti?.isGlide == false)

        let capped = CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: "company.thebrowser.Browser", dy: -5000)
        #expect(capped?.key == .pageDown && capped?.count == 4)

        #expect(CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: "com.google.Chrome", dy: 0) == nil)
        #expect(CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: "com.apple.Safari", dy: -420) == nil)
        #expect(CGEventInputDriver.chromiumScrollFallback(frontmostBundleID: nil, dy: -420) == nil)
    }

    /// Issue #8: Chrome 前台执行 scroll 时发送 PageDown 键盘事件而非被丢弃的滚轮事件；Safari 仍发滚轮。
    @Test func scrollDispatchesPageKeysWhenChromiumIsFrontmost() async throws {
        final class RecordedEvents: @unchecked Sendable {
            private let lock = NSLock()
            var types: [CGEventType] = []
            var keyCodes: [Int64] = []
            func append(_ event: CGEvent) {
                lock.lock()
                defer { lock.unlock() }
                types.append(event.type)
                if event.type == .keyDown || event.type == .keyUp {
                    keyCodes.append(event.getIntegerValueField(.keyboardEventKeycode))
                }
            }
        }

        let chromeSink = RecordedEvents()
        let chromeDriver = CGEventInputDriver(
            canPost: { true },
            modifierState: { [] },
            sink: { chromeSink.append($0) },
            frontmostBundleID: { "com.google.Chrome" }
        )
        try await chromeDriver.execute(.scroll(at: Point(x: 300, y: 400), dx: 0, dy: -420))
        #expect(!chromeSink.types.contains(.scrollWheel))
        #expect(chromeSink.types.contains(.keyDown))
        #expect(chromeSink.types.contains(.keyUp))
        #expect(chromeSink.keyCodes == [Int64(CGInputMapping.keyCode(for: .pageDown)),
                                        Int64(CGInputMapping.keyCode(for: .pageDown))])

        let safariSink = RecordedEvents()
        let safariDriver = CGEventInputDriver(
            canPost: { true },
            modifierState: { [] },
            sink: { safariSink.append($0) },
            frontmostBundleID: { "com.apple.Safari" }
        )
        try await safariDriver.execute(.scroll(at: Point(x: 300, y: 400), dx: 0, dy: -420))
        #expect(safariSink.types.contains(.scrollWheel))
        #expect(!safariSink.types.contains(.keyDown))
    }
}
