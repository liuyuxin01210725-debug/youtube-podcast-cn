import XCTest

@MainActor
final class ListenPicksAndFollowUITests: XCTestCase {
    func testGuideClickRejectsMovedSentenceAndKeepsNeighborCallbackAvailable() {
        let app = XCUIApplication()
        app.launchArguments = ["-PointListenPreview", "-PointListenGuideCallbackFixture"]
        app.launch()

        let a = app.buttons["point-listen-A"]
        let b = app.buttons["point-listen-B"]
        let count = app.staticTexts["guide.fixture.callbackCount"]
        let start = app.staticTexts["guide.fixture.lastStart"]
        XCTAssertTrue(a.waitForExistence(timeout: 10))
        let enabled = NSPredicate(format: "enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: a)], timeout: 10), .completed)
        XCTAssertTrue(b.isEnabled)
        XCTAssertEqual(count.label, "0")

        app.buttons["guide.fixture.moveA"].tap()
        XCTAssertTrue(a.isEnabled, "A must still be actionable from the old guide snapshot")
        a.tap()
        XCTAssertTrue(app.staticTexts["内容已变化，暂时无法跳到这里"].waitForExistence(timeout: 5))
        XCTAssertTrue(a.label.contains("本条暂不支持跳听"))
        XCTAssertEqual(count.label, "0")
        XCTAssertFalse(a.isEnabled)
        XCTAssertTrue(b.isEnabled)

        b.tap()
        XCTAssertEqual(count.label, "1")
        XCTAssertEqual(start.label, "18.0")
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testGuideTimestampAndTextSeekWhilePausedAndStarStaysIndependent() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks"]
        app.launch()
        let guide = app.buttons["player.tabs.guide"]
        let clock = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        XCTAssertTrue(guide.waitForExistence(timeout: 15))
        XCTAssertEqual(try seconds(clock), 0)
        guide.tap()
        let row = app.buttons["point-listen-B"]
        let star = app.buttons["point-star-B"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        XCTAssertTrue(row.label.contains("0:18") && row.label.contains("合成观点 B"))
        XCTAssertFalse(row.label.contains("▶"))
        XCTAssertNotEqual(transport.label, "暂停")
        let starLabel = star.label
        star.tap()
        XCTAssertNotEqual(star.label, starLabel)
        star.tap()
        XCTAssertEqual(star.label, starLabel)
        let back = app.buttons["player.seek.returnBack"]
        let notice = app.staticTexts["player.seek.notice"]
        XCTAssertFalse(back.exists || notice.exists)

        // The guide collapses the transport clock. Verify both taps using its shared notice.
        func waitForNotice(_ text: String) {
            let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: notice)
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 5), .completed)
        }
        for dy in [0.12, 0.75] {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: dy)).tap()
            waitForNotice("已定位到 0:18")
            XCTAssertNotEqual(transport.label, "暂停")
            XCTAssertTrue(back.isHittable && back.label.contains("0:00"))
            XCTAssertEqual(star.label, starLabel)
            if dy > 0.5 {
                app.buttons["player.tabs.captions"].tap()
                XCTAssertTrue(back.isHittable)
                XCTAssertEqual(try seconds(clock), 18)
            }
            back.tap()
            waitForNotice("已定位到 0:00")
            XCTAssertFalse(back.exists)
            XCTAssertNotEqual(transport.label, "暂停")
        }
        XCTAssertEqual(try seconds(clock), 0)
    }

    func testValidMultiPickSelectsACEAndJumpsAccuratelyWithoutFinishing() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks"]
        app.launch()

        assertEpisodeInfo(in: app, contains: "中文成片")

        // 第一期仅露出字幕与导读，不露出精读与问答
        XCTAssertTrue(app.buttons["player.tabs.captions"].exists)
        XCTAssertTrue(app.buttons["player.tabs.guide"].exists)
        XCTAssertFalse(app.buttons["player.tabs.deepRead"].exists)
        XCTAssertFalse(app.buttons["player.tabs.qa"].exists)

        let pickA = app.buttons["player.picks.item.A"]
        let pickC = app.buttons["player.picks.item.C"]
        let pickE = app.buttons["player.picks.item.E"]
        XCTAssertTrue(pickA.waitForExistence(timeout: 15))
        XCTAssertTrue(pickC.exists)
        XCTAssertTrue(pickE.exists)
        XCTAssertFalse(app.buttons["player.picks.item.B"].exists)
        XCTAssertFalse(app.buttons["player.picks.item.D"].exists)

        XCTAssertTrue(pickC.label.contains("0:40") && pickC.label.contains("合成观点 C"))
        XCTAssertFalse(pickC.label.contains("依据片段"))
        XCTAssertFalse(pickC.label.contains("有译稿依据"))
        XCTAssertGreaterThanOrEqual(pickC.frame.height, 44)
        XCTAssertFalse(pickC.label.contains("AI"))
        XCTAssertFalse(pickC.label.contains("语义"))

        let aClock = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        XCTAssertTrue(aClock.waitForExistence(timeout: 5))
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(transport.frame.width, 44)
        XCTAssertGreaterThanOrEqual(transport.frame.height, 44)

        // 1) 暂停态点「先听这几段」：记下起始时钟与暂停态，只定位到 0:40，保持暂停不出声，且跨度 >= 15s 出现「回到刚才」
        let initialElapsedLabel = aClock.label
        let initialSeconds = try seconds(aClock)
        XCTAssertNotEqual(
            transport.label,
            "暂停",
            "点精选前应处于暂停态，实际 elapsed=\(initialElapsedLabel) transport=\(transport.label)"
        )
        pickC.tap()
        let pausedLanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let actual = self.clock(aClock.label) else { return false }
            return actual >= 39 && actual <= 42 && transport.label != "暂停"
        }, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [pausedLanded], timeout: 8),
            .completed,
            "暂停态点精选应只定位到 0:40 并保持暂停，实际 elapsed=\(aClock.label) transport=\(transport.label)"
        )

        let returnBack = app.buttons["player.seek.returnBack"]
        XCTAssertTrue(
            returnBack.waitForExistence(timeout: 5),
            "跨度 >= 15s 应出现回到刚才按钮，起始 elapsed=\(initialElapsedLabel) 当前 elapsed=\(aClock.label)"
        )
        let returnBackLabel = returnBack.label
        returnBack.tap()
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let actual = self.clock(aClock.label) else { return false }
            return abs(actual - initialSeconds) <= 2 && transport.label != "暂停"
        }, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [returned], timeout: 6),
            .completed,
            "点「\(returnBackLabel)」后应回到起始位置 \(initialElapsedLabel)（±2s）且保持暂停，实际 elapsed=\(aClock.label) transport=\(transport.label)"
        )

        // 回到 0:00 后，精选可能仍在刚才定位的正文上方。
        scrollTowardStart(to: pickC, in: app)
        // 2) 本集播放中点精选：跳转后续播且推进进度
        transport.tap()
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            transport.label == "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 6), .completed)

        pickC.tap()
        let playingLanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let actual = self.clock(aClock.label) else { return false }
            return actual >= 40 && actual <= 47 && transport.label == "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [playingLanded], timeout: 8), .completed)

        let startSec = try seconds(aClock)
        try waitForAdvance(aClock, from: startSec)

        // 退回列表验证未误标已听完
        app.navigationBars.buttons.element(boundBy: 0).tap()
        waitForLibraryRoot(in: app, timeout: 8)
    }

    func testReadingPaneFollowsDoesNotHijackUserScrollAndBackToCurrentWorks() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks"]
        app.launch()

        let pickC = app.buttons["player.picks.item.C"]
        XCTAssertTrue(pickC.waitForExistence(timeout: 15))

        let clockLabel = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        if transport.label != "暂停" { transport.tap() }
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            transport.label == "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 6), .completed)

        pickC.tap()
        let landed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let actual = self.clock(clockLabel.label) else { return false }
            return actual >= 40 && actual <= 47 && transport.label == "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landed], timeout: 8), .completed)

        // 精选 C 对应第 9 段正文，不在正文上方重复列出一组观点，也不在顶栏闪现裸「…」。
        let paragraphC = app.buttons["player.reading.paragraph.8"]
        XCTAssertTrue(paragraphC.waitForExistence(timeout: 5))
        XCTAssertEqual(paragraphC.value as? String, "当前段")
        XCTAssertFalse(app.buttons["player.reading.node.C"].exists)
        XCTAssertFalse(app.buttons["player.sentence.more.C"].exists)

        // 与真实用户路径一致：长按对应正文段打开句级底栏。
        paragraphC.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["player.sentence.action.note"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["player.sentence.action.playFromHere"].exists)
        XCTAssertTrue(app.buttons["player.sentence.action.copy"].exists)
        XCTAssertTrue(app.buttons["player.sentence.action.original"].exists)
        app.buttons["player.sentence.sheet.close"].tap()

        // 用户主动多次上滑滚到下方译稿
        let scrollView = app.scrollViews.firstMatch
        for _ in 0..<5 {
            scrollView.swipeUp()
        }

        let backButton = app.buttons["player.reading.backToCurrent"]
        XCTAssertTrue(backButton.waitForExistence(timeout: 5))

        // 等待播放推进，验证不抢滚（按钮仍在）
        let beforeWait = try seconds(clockLabel)
        try waitForAdvance(clockLabel, from: beforeWait, timeout: 6)
        XCTAssertTrue(backButton.exists)

        sleep(10)
        XCTAssertTrue(backButton.exists)
        // 切到导读页：播放器折叠成一条且不断流，再切回字幕页保持位置与按钮
        app.buttons["player.tabs.guide"].tap()
        XCTAssertTrue(app.buttons["player.chrome.expand"].waitForExistence(timeout: 5))
        XCTAssertEqual(transport.label, "暂停")
        app.buttons["player.tabs.captions"].tap()
        XCTAssertTrue(clockLabel.waitForExistence(timeout: 5))
        XCTAssertTrue(backButton.waitForExistence(timeout: 5))

        // 点击回到当前段
        let beforeTap = try seconds(clockLabel)
        backButton.tap()
        let current = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND value == %@", "player.reading.paragraph.", "当前段"
        )).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(current.isHittable)

        let afterTap = try seconds(clockLabel)
        XCTAssertGreaterThanOrEqual(afterTap, beforeTap)
        try waitForAdvance(clockLabel, from: afterTap, timeout: 6)
    }

    func testFakeTimelineShowsEmptyPicksAndNoBackToCurrent() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticFakeTimelineFixture", "-ResetDismissedListenPicks"]
        app.launch()

        // 等待字幕加载完成
        XCTAssertTrue(app.buttons["player.reading.paragraph.0"].waitForExistence(timeout: 15))
        // 无真实分段时不露出精选卡片，也不露出「本集尚无精选」空壳
        XCTAssertFalse(app.staticTexts["player.picks.empty"].exists)
        XCTAssertFalse(app.buttons["player.picks.dismiss"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.picks.item.")).firstMatch.exists)
        XCTAssertFalse(app.buttons["player.reading.backToCurrent"].exists)
    }

    func testPendingSampleAndUnverifiedAudioStatuses() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticPendingSampleFixture", "-ResetDismissedListenPicks"]
        app.launch()

        assertEpisodeInfo(in: app, contains: "试听稿")
        XCTAssertTrue(app.staticTexts["player.pendingTranscript.label"].exists)
        XCTAssertFalse(app.buttons["player.picks.dismiss"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.picks.item.")).firstMatch.exists)
        app.terminate()

        app.launchArguments = ["-OpenSyntheticUnverifiedAudioFixture", "-ResetDismissedListenPicks"]
        app.launch()

        assertEpisodeInfo(in: app, contains: "来源未确认")
        XCTAssertTrue(app.descendants(matching: .any)["player.reading.empty"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["player.picks.empty"].exists)
        XCTAssertFalse(app.buttons["player.picks.dismiss"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.picks.item.")).firstMatch.exists)
    }

    func testInEpisodeSearchPlayFromHereAndDismissPicksPersistence() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks"]
        app.launch()

        let openSearch = app.buttons["player.captions.search.open"]
        XCTAssertTrue(openSearch.waitForExistence(timeout: 15))
        openSearch.tap()
        let searchField = app.textFields["player.captions.search"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 15))
        searchField.tap()
        searchField.typeText("中段精选")

        let hitC = app.buttons["player.captions.search.hit.node-C"]
        XCTAssertTrue(hitC.waitForExistence(timeout: 5))
        hitC.tap()

        // 暂停态下通过搜词跳转：只定位到 0:40，保持暂停不出声
        let clockLabel = app.staticTexts["player.elapsed"]
        let transport = app.buttons["player.transport"]
        let landedPaused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let actual = self.clock(clockLabel.label) else { return false }
            return actual >= 39 && actual <= 42 && transport.label != "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landedPaused], timeout: 8), .completed)

        XCTAssertEqual(searchField.value as? String, "中段精选")
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let position = app.descendants(matching: .any)["player.captions.search.position"]
        XCTAssertTrue(position.waitForExistence(timeout: 4))
        let prior = position.label
        app.buttons["player.captions.search.next"].tap()
        app.buttons["player.captions.search.prev"].tap()
        XCTAssertEqual(position.label, prior)
        XCTAssertTrue((39...42).contains(try seconds(clockLabel)))
        app.buttons["player.tabs.guide"].tap()
        app.buttons["player.tabs.captions"].tap()
        XCTAssertEqual(searchField.value as? String, "中段精选")
        // 句级底栏「从这里播放」：通过真实用户长按正文段路径打开
        let paragraphC = app.buttons["player.reading.paragraph.8"]
        XCTAssertTrue(paragraphC.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["player.sentence.more.C"].exists)
        paragraphC.press(forDuration: 0.8)
        let playFromHere = app.buttons["player.sentence.action.playFromHere"]
        XCTAssertTrue(playFromHere.waitForExistence(timeout: 5))
        playFromHere.tap()

        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            transport.label == "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 8), .completed)

        let slider = app.descendants(matching: .any)["player.timeline.slider"]
        slider.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            .press(forDuration: 0.2, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)))
        XCTAssertTrue(position.exists)
        XCTAssertEqual(searchField.value as? String, "中段精选")
        app.buttons["player.captions.search.cancel"].tap()
        // 撤掉「先听这几段」卡片，并在重启后仍保持撤掉
        let dismiss = app.buttons["player.picks.dismiss"]
        scrollTowardStart(to: dismiss, in: app)
        dismiss.tap()
        XCTAssertFalse(app.buttons["player.picks.item.A"].exists)

        app.terminate()
        app.launchArguments = ["-OpenSyntheticListenPicksFixture"]
        app.launch()
        // 保留续听进度时，LazyVStack 只加载落点附近的行。回到卡片所在的顶部再验撤销。
        let paragraphs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "player.reading.paragraph."))
        XCTAssertTrue(paragraphs.firstMatch.waitForExistence(timeout: 15))
        let first = app.buttons["player.reading.paragraph.0"]
        scrollTowardStart(to: first, in: app)
        app.scrollViews.firstMatch.swipeDown()
        XCTAssertTrue(first.isHittable)
        XCTAssertFalse(app.descendants(matching: .any)["player.picks.card"].exists)
        XCTAssertFalse(app.buttons["player.picks.dismiss"].exists)
        XCTAssertFalse(app.buttons["player.picks.item.A"].exists)
    }

    func testLargeTypeTransportAndEmptyCaptionSearch() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-OpenSyntheticListenPicksFixture", "-ResetDismissedListenPicks",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"
        ]
        app.launch()
        let open = app.buttons["player.captions.search.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        let transport = app.buttons["player.transport"]
        for control in [app.buttons["player.skip.back"], transport, app.buttons["player.skip.forward"], open] {
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertTrue(app.frame.contains(control.frame))
        }
        XCTAssertFalse(transport.frame.intersects(app.buttons["player.skip.back"].frame))
        XCTAssertFalse(transport.frame.intersects(app.buttons["player.skip.forward"].frame))
        app.buttons["本集更多"].tap()
        let info = app.buttons["本集信息"]
        let replay = app.buttons["从头播放"]
        for item in [info, replay] {
            XCTAssertTrue(item.waitForExistence(timeout: 3))
            XCTAssertTrue(item.isHittable)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44)
            XCTAssertTrue(app.frame.contains(item.frame))
        }
        XCTAssertFalse(info.frame.intersects(replay.frame))
        info.tap()
        let alert = app.alerts["本集信息"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["知道了"].tap()
        open.tap()
        let field = app.textFields["player.captions.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("NoSuchCaption582")
        XCTAssertTrue(app.staticTexts["player.captions.search.empty"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["player.captions.search.count"].exists)
        app.buttons["player.captions.search.clear"].tap()
        XCTAssertFalse(app.staticTexts["player.captions.search.empty"].exists)
        app.buttons["取消"].tap()
        XCTAssertTrue(app.buttons["player.picks.item.A"].waitForExistence(timeout: 5))
    }

    private func scrollTowardStart(to element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            app.scrollViews.firstMatch.swipeDown()
        }
        XCTAssertTrue(element.isHittable)
    }

    private func assertEpisodeInfo(in app: XCUIApplication, contains status: String) {
        let more = app.buttons["本集更多"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        app.buttons["本集信息"].tap()
        let info = app.alerts["本集信息"]
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        let text = info.staticTexts.allElementsBoundByIndex.map(\.label).joined()
        XCTAssertTrue(text.contains(status))
        XCTAssertTrue(text.contains("尚未人工核对"))
        info.buttons["知道了"].tap()
    }

    private func seconds(_ element: XCUIElement) throws -> Int {
        try XCTUnwrap(clock(element.label))
    }

    private func clock(_ label: String) -> Int? {
        let parts = label.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return nil
        }
    }

    private func waitForAdvance(_ element: XCUIElement, from initial: Int, timeout: TimeInterval = 6) throws {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let now = self.clock(element.label) else { return false }
            return now > initial
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exp], timeout: timeout), .completed)
    }
}
