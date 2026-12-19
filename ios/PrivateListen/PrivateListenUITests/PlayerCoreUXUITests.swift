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
