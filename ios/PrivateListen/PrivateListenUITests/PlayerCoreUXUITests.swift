import XCTest

/// The runner supplies local fixture IDs so this suite can travel without the library.
@MainActor
final class PlayerCoreUXUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPlayingAcrossSidesAndSeekingToBoundNode() throws {
        let app = try openFixture("CORE_UX_SEGMENTED_ID")
        let clockLabel = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        if transport.label != "暂停" { transport.tap() }
        let marker = app.descendants(matching: .any)["player.reading.paragraph.2"]
        XCTAssertTrue(marker.waitForExistence(timeout: 25))
        let origin = try seconds(clockLabel)
        try waitForAdvance(clockLabel, from: origin)

        let beforeSwitch = try seconds(clockLabel)
        let switchedAt = Date()
        switchTab(in: app, toGuide: true)
        XCTAssertTrue(app.buttons["player.chrome.expand"].waitForExistence(timeout: 5))
        app.buttons["player.chrome.expand"].tap()
        XCTAssertTrue(clockLabel.waitForExistence(timeout: 4))
        let onGuide = try seconds(clockLabel)
        XCTAssertGreaterThanOrEqual(onGuide, beforeSwitch)
        XCTAssertLessThanOrEqual(onGuide - beforeSwitch, Int(-switchedAt.timeIntervalSinceNow * 2) + 3)
        try waitForAdvance(clockLabel, from: onGuide)
        captureAcceptanceScreenshot("core-ux-guide")

        switchTab(in: app, toGuide: false)
        XCTAssertTrue(app.descendants(matching: .any)["player.timeline.slider"].waitForExistence(timeout: 5))
        XCTAssertEqual(transport.label, "暂停")
        XCTAssertGreaterThan(try seconds(clockLabel), onGuide)

        XCTAssertTrue(scrollToElement(marker, in: app))
        let target = Int(37.125)
        marker.tap()
        let landed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let actual = self.clock(clockLabel.label) else { return false }
            return actual >= target && actual <= target + 6 && transport.label == "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landed], timeout: 5), .completed)
        try waitForAdvance(clockLabel, from: try seconds(clockLabel))
    }

    func testContinuousTimelineAndDirectNoteEntry() throws {
        let app = try openFixture("CORE_UX_EMPTY_ID")
        XCTAssertTrue(app.descendants(matching: .any)["player.timeline.slider"].isHittable)
        XCTAssertTrue(app.buttons["player.skip.back"].isHittable)
        XCTAssertTrue(app.buttons["player.skip.forward"].isHittable)
        XCTAssertTrue(app.staticTexts["player.reading.empty"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["player.reading.originalHint"].exists)
        let slider = app.descendants(matching: .any)["player.timeline.slider"]
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
            .press(forDuration: 0.15, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        let draggedClock = app.staticTexts["player.elapsed"]
        XCTAssertTrue(waitForClock(draggedClock, in: 40...52))

        let editor = app.textViews["player.listenNote.editor"]
        XCTAssertTrue(scrollToElement(editor, in: app))
        XCTAssertTrue(app.staticTexts["听后感"].exists)
        XCTAssertTrue(app.staticTexts["player.listenNote.placeholder"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["player.listenNote.dictationHint"].exists)
        XCTAssertFalse(app.staticTexts["先点输入框，再用系统键盘的麦克风听写；语音处理遵循你的系统与键盘设置。"].exists)
        captureAcceptanceScreenshot("core-ux-playback")

        editor.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        editor.typeText("Core UX")
        XCTAssertEqual(editor.value as? String, "Core UX")

        switchTab(in: app, toGuide: true)
        XCTAssertTrue(app.buttons["player.chrome.expand"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        switchTab(in: app, toGuide: false)
        XCTAssertTrue(draggedClock.waitForExistence(timeout: 5))
        XCTAssertTrue(scrollToElement(editor, in: app))
        XCTAssertEqual(editor.value as? String, "Core UX")

        let transport = app.buttons["player.transport"]
        if transport.label != "暂停" { transport.tap() }
        let elapsed = app.staticTexts["player.elapsed"]
        try waitForAdvance(elapsed, from: try seconds(elapsed))
    }

    func testListenAlongCaptureAndEmptyReadingPeek() throws {
        let app = try openFixture("CORE_UX_EMPTY_ID")
        let empty = app.staticTexts["player.reading.empty"]
        XCTAssertTrue(empty.waitForExistence(timeout: 15))
        XCTAssertEqual(empty.label, "这期暂未提供字幕")
        let capture = app.buttons["player.listenAlong.capture"]
        XCTAssertTrue(scrollToElement(capture, in: app))
        capture.tap()

        let editor = app.textFields["player.listenAlong.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 4))
        XCTAssertFalse(app.descendants(matching: .any)["player.listenAlong.dictationHint"].exists)
        XCTAssertFalse(app.staticTexts["先点输入框，再用系统键盘的麦克风听写；语音处理遵循你的系统与键盘设置。"].exists)
        editor.tap()
        editor.typeText("Step2 note")
        XCTAssertEqual(editor.value as? String, "Step2 note")

        let save = app.buttons["player.listenAlong.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 4))
        save.tap()

        let noteButton = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.listenAlong.note.")).firstMatch
        XCTAssertTrue(noteButton.waitForExistence(timeout: 5))
        XCTAssertTrue(noteButton.label.hasPrefix("跳到 "))
        XCTAssertTrue(noteButton.label.contains("Step2 note"))
        captureAcceptanceScreenshot("core-ux-listen-along")

        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let firstParagraph = app.descendants(matching: .any)["player.reading.paragraph.0"]
        // 窄屏或大字时，保存后阅读区可能还在上方。只在确实不可点时向顶部滚动。
        let captions = app.scrollViews.containing(.button, identifier: "player.listenAlong.capture").firstMatch
        for _ in 0..<4 {
            if (empty.exists && empty.isHittable) || (firstParagraph.exists && firstParagraph.isHittable) { break }
            captions.swipeDown()
        }
        if empty.waitForExistence(timeout: 15) {
            XCTAssertTrue(empty.isHittable)
            empty.press(forDuration: 0.8)
            XCTAssertTrue(empty.exists)
            XCTAssertEqual(empty.label, "这期暂未提供字幕")
            XCTAssertFalse(app.buttons["player.sentence.action.original"].exists)
        } else if firstParagraph.waitForExistence(timeout: 5) {
            firstParagraph.press(forDuration: 0.8)
            openOriginalInSentenceSheet(in: app)
            assertOriginalPeekShown(in: app)
            app.buttons["player.sentence.sheet.close"].tap()
        } else {
            XCTFail("Expected either empty reading state or transcript paragraph on captions tab")
        }

        XCTAssertTrue(scrollToElement(app.textViews["player.listenNote.editor"], in: app))

        let deleteButton = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.listenAlong.delete.")).firstMatch
        if deleteButton.exists, deleteButton.isHittable {
            deleteButton.tap()
        }
    }

    func testOriginalPeekOnSegmentedEpisodeWithoutStoppingPlayback() throws {
        let app = try openFixture("CORE_UX_SEGMENTED_ID")
        let clockLabel = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        if transport.label != "暂停" { transport.tap() }
        let origin = try seconds(clockLabel)
        try waitForAdvance(clockLabel, from: origin)

        let originalHint = app.staticTexts["player.reading.originalHint"]
        XCTAssertTrue(originalHint.waitForExistence(timeout: 15))
        let beforePeek = try seconds(clockLabel)

        let firstParagraph = app.descendants(matching: .any)["player.reading.paragraph.0"]
        if scrollToElement(firstParagraph, in: app) {
            firstParagraph.press(forDuration: 0.8)
        } else {
            let firstNode = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.reading.node.")).firstMatch
            XCTAssertTrue(firstNode.waitForExistence(timeout: 15))
            firstNode.press(forDuration: 0.8)
        }

        openOriginalInSentenceSheet(in: app)
        let unavailable = app.staticTexts["player.reading.original.unavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertEqual(unavailable.label, "本集没有对应原文")
        XCTAssertFalse(app.staticTexts["player.reading.original"].exists)
        captureAcceptanceScreenshot("core-ux-original-peek")
        app.buttons["player.sentence.sheet.close"].tap()

        XCTAssertTrue(clockLabel.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(try seconds(clockLabel), beforePeek)
        XCTAssertEqual(transport.label, "暂停")
    }

    func testOriginalPeekOnSyntheticBilingualFixtureShowsEnglishOriginal() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticBilingualFixture"]
        app.launch()
        XCTAssertTrue(app.navigationBars["正在播放"].waitForExistence(timeout: 8))

        let originalHint = app.staticTexts["player.reading.originalHint"]
        XCTAssertTrue(originalHint.waitForExistence(timeout: 10))
        let firstParagraph = app.descendants(matching: .any)["player.reading.paragraph.0"]
        XCTAssertTrue(scrollToElement(firstParagraph, in: app))
        firstParagraph.press(forDuration: 0.8)

        openOriginalInSentenceSheet(in: app)
        let original = app.staticTexts["player.reading.original"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertTrue(original.label.contains("First synthetic English original paragraph"))
        XCTAssertFalse(app.staticTexts["player.reading.original.unavailable"].exists)
        captureAcceptanceScreenshot("core-ux-original-peek-bilingual")
        app.buttons["player.sentence.sheet.close"].tap()

        let secondParagraph = app.descendants(matching: .any)["player.reading.paragraph.1"]
        XCTAssertTrue(scrollToElement(secondParagraph, in: app))
        secondParagraph.press(forDuration: 0.8)
        openOriginalInSentenceSheet(in: app)
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertTrue(original.label.contains("Second synthetic English paragraph"))
        XCTAssertFalse(app.staticTexts["player.reading.original.unavailable"].exists)
        app.buttons["player.sentence.sheet.close"].tap()

        let firstNode = app.buttons["player.reading.node.vp-bilingual-1"]
        if firstNode.waitForExistence(timeout: 5), firstNode.isHittable {
            firstNode.press(forDuration: 0.8)
            openOriginalInSentenceSheet(in: app)
            XCTAssertTrue(original.waitForExistence(timeout: 5))
            XCTAssertTrue(original.label.contains("First synthetic English original paragraph"))
            XCTAssertFalse(app.staticTexts["player.reading.original.unavailable"].exists)
            app.buttons["player.sentence.sheet.close"].tap()
        }
    }

    private func openOriginalInSentenceSheet(in app: XCUIApplication) {
        let originalAction = app.buttons["player.sentence.action.original"]
        XCTAssertTrue(originalAction.waitForExistence(timeout: 5))
        originalAction.tap()
    }

    private func assertOriginalPeekShown(in app: XCUIApplication) {
        let original = app.staticTexts["player.reading.original"]
        let unavailable = app.staticTexts["player.reading.original.unavailable"]
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            original.exists || unavailable.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed)
    }

    private func scrollToElement(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 8) -> Bool {
        if element.waitForExistence(timeout: 5), element.isHittable { return true }
        for _ in 0..<maxSwipes {
            if element.exists, element.isHittable { return true }
            app.swipeUp()
        }
        return element.exists && element.isHittable
    }

    private func openFixture(_ key: String) throws -> XCUIApplication {
        let expected = key == "CORE_UX_SEGMENTED_ID" ? "point-listen-isolated" : "p0-empty"
        let id = try isolatedEpisode(key, expected: expected)
        let app = XCUIApplication()
        app.launch()
        openLibraryEpisodeForReadOnlyObservation(id, in: app)
        XCTAssertTrue(app.navigationBars["正在播放"].waitForExistence(timeout: 8))
        return app
    }

    private func waitForClock(_ element: XCUIElement, in range: ClosedRange<Int>) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            range.contains(self.clock(element.label) ?? -1)
        }, object: nil)
        return XCTWaiter.wait(for: [expectation], timeout: 6) == .completed
    }

    private func switchTab(in app: XCUIApplication, toGuide: Bool) {
        app.buttons[toGuide ? "player.tabs.guide" : "player.tabs.captions"].tap()
    }

    private func clock(_ label: String) -> Int? {
        let fields = label.split(separator: ":")
        let values = fields.compactMap { Int($0) }
        guard (2...3).contains(fields.count), values.count == fields.count else { return nil }
        return values.reduce(0) { $0 * 60 + $1 }
    }

    private func seconds(_ element: XCUIElement) throws -> Int {
        try XCTUnwrap(clock(element.label))
    }

    private func waitForAdvance(_ element: XCUIElement, from start: Int) throws {
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let now = self.clock(element.label) else { return false }
            return now > start
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 6), .completed)
    }
}

extension PlayerCoreUXUITests {
    private func openPausedTimeline() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks"]
        app.launch()
        let slider = app.descendants(matching: .any)["player.timeline.slider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 15))
        XCTAssertTrue(slider.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertEqual(try seconds(app.staticTexts["player.elapsed"]), 0)
        XCTAssertEqual(app.buttons["player.transport"].label, "播放")
        timeline(app, at: 0.8).tap()
        XCTAssertTrue(waitForClock(app.staticTexts["player.elapsed"], in: 142...146))
        return app
    }

    private func timeline(_ app: XCUIApplication, at fraction: CGFloat) -> XCUICoordinate {
        app.descendants(matching: .any)["player.timeline.slider"]
            .coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5))
    }

    private func reverse(_ app: XCUIApplication, playing: Bool) throws {
        let elapsed = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        if playing {
            transport.tap()
            try waitForAdvance(elapsed, from: try seconds(elapsed))
        }
        timeline(app, at: 0.8).press(forDuration: 0.15, thenDragTo: timeline(app, at: 0.2))
        XCTAssertTrue(waitForClock(elapsed, in: playing ? 34...43 : 34...38))
        XCTAssertEqual(transport.label, playing ? "暂停" : "播放")
        let back = app.buttons["player.seek.returnBack"]
        XCTAssertTrue(back.waitForExistence(timeout: 3) && back.isHittable)
        let origin = try XCTUnwrap(back.label.split(separator: " ").last.flatMap { clock(String($0)) })
        XCTAssertTrue((playing ? 142...156 : 142...146).contains(origin))
    }

    func testPausedReverseScrubAndColdStartWithoutProgressReset() throws {
        let app = try openPausedTimeline()
        try reverse(app, playing: false)
        app.buttons["player.back"].tap()
        waitForLibraryRoot(in: app)
        app.terminate()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture"]
        app.launch()
        let elapsed = app.staticTexts["player.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["player.reading.paragraph.0"].waitForExistence(timeout: 10))
        XCTAssertEqual(try seconds(elapsed), 0)
        XCTAssertEqual(app.buttons["player.transport"].label, "播放")
    }

    func testPlayingReverseScrubKeepsAdvancing() throws {
        let app = try openPausedTimeline()
        try reverse(app, playing: true)
        let elapsed = app.staticTexts["player.elapsed"]
        try waitForAdvance(elapsed, from: try seconds(elapsed))
        XCTAssertEqual(app.buttons["player.transport"].label, "暂停")
    }

    func testPausedReverseReturnsFromGuideToConfirmedOrigin() throws {
        let app = try openPausedTimeline()
        let elapsed = app.staticTexts["player.elapsed"]
        let origin = elapsed.label
        try reverse(app, playing: false)
        switchTab(in: app, toGuide: true)
        app.buttons["player.seek.returnBack"].tap()
        let notice = app.staticTexts["player.seek.notice"]
        XCTAssertTrue(notice.wait(for: \.label, toEqual: "已定位到 " + origin, timeout: 5))
        XCTAssertFalse(app.buttons["player.seek.returnBack"].exists)
        switchTab(in: app, toGuide: false)
        XCTAssertTrue(elapsed.wait(for: \.label, toEqual: origin, timeout: 5))
        XCTAssertEqual(app.buttons["player.transport"].label, "播放")
    }

    func testRapidReverseScrubsKeepLastLandingAndReturnAnchor() throws {
        let app = try openPausedTimeline()
        for (start, end) in [(0.8, 0.6), (0.6, 0.4), (0.4, 0.2)] {
            timeline(app, at: start).press(forDuration: 0.05, thenDragTo: timeline(app, at: end),
                                           withVelocity: .fast, thenHoldForDuration: 0)
        }
        let elapsed = app.staticTexts["player.elapsed"]
        XCTAssertTrue(waitForClock(elapsed, in: 34...38))
        XCTAssertEqual(app.staticTexts["player.seek.notice"].label, "已定位到 " + elapsed.label)
        XCTAssertEqual(app.buttons["player.transport"].label, "播放")
        app.buttons["player.seek.returnBack"].tap()
        XCTAssertTrue(waitForClock(elapsed, in: 70...74))
    }

    func testContinuousReverseAndFineTuneUnderOneTouch() throws {
        let app = try openPausedTimeline()
        let points = [0.8, 0.2, 0.35].map { timeline(app, at: $0).screenPoint }
        try dragWithoutLifting(points)
        XCTAssertTrue(waitForClock(app.staticTexts["player.elapsed"], in: 61...65))
        XCTAssertEqual(app.buttons["player.transport"].label, "播放")
        let back = app.buttons["player.seek.returnBack"]
        back.tap()
        XCTAssertTrue(waitForClock(app.staticTexts["player.elapsed"], in: 142...146))
    }

    // XCUICoordinate 的公开 drag 只有一个终点。仅在 UI 测试进程中使用 XCTest
    // 的多点路径，缺失时让测试明确失败，不能用两次松手冒充一次往返。
    private func dragWithoutLifting(_ points: [CGPoint]) throws {
        func allocate(_ name: String) throws -> AnyObject {
            let type = try XCTUnwrap(NSClassFromString(name) as? NSObject.Type)
            return try XCTUnwrap(type.perform(NSSelectorFromString("alloc"))).takeRetainedValue()
        }
        let path: AnyObject = try XCTUnwrap(try allocate("XCPointerEventPath")
            .p0Touch?(points[0], offset: 0))
        for (i, point) in points.dropFirst().enumerated() {
            try XCTUnwrap(path.p0Move?(point, atOffset: 0.4 * Double(i + 1)))
        }
        try XCTUnwrap(path.p0Lift?(0.9))
        let record: AnyObject = try XCTUnwrap(try allocate("XCSynthesizedEventRecord")
            .p0Record?("Reverse scrub", interfaceOrientation: UIInterfaceOrientation.portrait.rawValue))
        try XCTUnwrap(record.p0Add?(path))
        let device: AnyObject = XCUIDevice.shared
        let synthesizer: AnyObject = try XCTUnwrap(device.p0Synthesizer?())
        let done = expectation(description: "完成单次触摸")
        try XCTUnwrap(synthesizer.p0Send?(record) { success, error in
            XCTAssertTrue(success, error?.localizedDescription ?? "手势未送达")
            done.fulfill()
        })
        wait(for: [done], timeout: 6)
    }
}

@objc private protocol ScrubTestEvent {
    @objc(initForTouchAtPoint:offset:) func p0Touch(_ point: CGPoint, offset: Double) -> AnyObject
    @objc(moveToPoint:atOffset:) func p0Move(_ point: CGPoint, atOffset: Double)
    @objc(liftUpAtOffset:) func p0Lift(_ offset: Double)
    @objc(initWithName:interfaceOrientation:) func p0Record(_ name: String, interfaceOrientation: Int) -> AnyObject
    @objc(addPointerEventPath:) func p0Add(_ path: AnyObject)
    @objc(eventSynthesizer) func p0Synthesizer() -> AnyObject
    @objc(synthesizeEvent:completion:) func p0Send(_ record: AnyObject, completion: @escaping (Bool, NSError?) -> Void)
}

extension PlayerCoreUXUITests {
    func testSpeedAndStarFilterWhileSwitchingReadingSides() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks"]
        app.launch()
        XCTAssertTrue(app.buttons["player.picks.item.C"].waitForExistence(timeout: 15))
        let speed = app.descendants(matching: .any)["player.speed"]
        let transport = app.buttons["player.transport"]
        let elapsed = app.staticTexts["player.elapsed"]
        func select(_ label: String) {
            speed.press(forDuration: 0.8)
            let option = app.buttons.matching(NSPredicate(format: "label == %@", label)).element
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
            XCTAssertTrue(speed.wait(for: \.label, toEqual: "倍速 " + label, timeout: 4))
        }
        select("1×")
        transport.tap()
        try waitForAdvance(elapsed, from: try seconds(elapsed))
        app.swipeUp()
        let controls = ["player.markFinished", "player.skip.back", "player.transport", "player.skip.forward", "player.speed"]
            .map { app.descendants(matching: .any)[$0] }
        let before = controls.map(\.frame)
        select("2×")
        for (control, frame) in zip(controls, before) {
            XCTAssertEqual(control.frame.midY, speed.frame.midY, accuracy: 8)
            XCTAssertEqual(control.frame.midX, frame.midX, accuracy: 1)
            XCTAssertEqual(control.frame.midY, frame.midY, accuracy: 1)
        }
        app.swipeDown()
        try waitForAdvance(elapsed, from: try seconds(elapsed))
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "播放", timeout: 4))
        let paused = elapsed.label
        switchTab(in: app, toGuide: true)
        let star = app.buttons["point-star-B"]
        XCTAssertTrue(star.waitForExistence(timeout: 8))
        let wasStarred = star.isSelected
        if !wasStarred { star.tap() }
        app.buttons["仅看星标要点"].tap()
        XCTAssertTrue(app.buttons["point-listen-B"].isHittable)
        XCTAssertFalse(app.buttons["point-listen-A"].exists)
        app.buttons["显示全部要点"].tap()
        XCTAssertTrue(app.buttons["point-listen-A"].waitForExistence(timeout: 5))
        if !wasStarred { star.tap() }
        switchTab(in: app, toGuide: false)
        XCTAssertTrue(elapsed.wait(for: \.label, toEqual: paused, timeout: 5))
        select("1×")
    }
}
