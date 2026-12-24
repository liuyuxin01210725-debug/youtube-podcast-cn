import XCTest

extension XCTestCase {
    func isolatedEpisode(_ key: String, expected: String) throws -> String {
        let env = ProcessInfo.processInfo.environment
        let isolated = env["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Shengjian P0 Lite ") == true
        let id = try XCTUnwrap(env[key] ?? (isolated ? expected : nil), "缺少隔离夹具 \(key)")
        XCTAssertEqual(id, expected)
        return id
    }
}

@MainActor
final class P0LiteOriginalZhUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func open(_ app: XCUIApplication) throws -> String {
        let id = try isolatedEpisode("P0_ORIGINAL_ID", expected: "latetalk-193")
        app.launch()
        waitForLibraryRoot(in: app, timeout: 15)
        openLibraryEpisodeForReadOnlyObservation(id, in: app)
        XCTAssertTrue(app.buttons["player.captions.search.open"].waitForExistence(timeout: 90))
        XCTAssertTrue(app.staticTexts["原声文稿"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["本集译稿"].exists)
        captureAcceptanceScreenshot("original-captions")
        return id
    }

    func testOlderRowsStillOpenAfterMerge() throws {
        _ = try isolatedEpisode("P0_ORIGINAL_ID", expected: "latetalk-193")
        let app = XCUIApplication()
        app.launch()
        waitForLibraryRoot(in: app)
        for id in ["p0-dual", "kin-mini", "mostprise-69320d8b4ef12f9fe9f8e1fe"] {
            openLibraryEpisodeForReadOnlyObservation(id, in: app)
            if id.hasPrefix("mostprise-") {
                let disclosure = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@", "阅读分段稿")).firstMatch
                XCTAssertTrue(disclosure.waitForExistence(timeout: 20))
                disclosure.tap()
                XCTAssertTrue(app.staticTexts["合成测试音"].waitForExistence(timeout: 5))
            } else {
                XCTAssertTrue(app.staticTexts[id == "kin-mini" ? "正文" : "本集译稿"].firstMatch.waitForExistence(timeout: 20))
                XCTAssertTrue(app.descendants(matching: .any)["player.reading.paragraph.0"].waitForExistence(timeout: 8))
                if id == "p0-dual" {
                    app.buttons["player.captions.scrollToListenNote"].tap()
                    let old = app.textViews["player.listenNote.editor"]
                    XCTAssertTrue(old.waitForExistence(timeout: 6))
                    XCTAssertTrue((old.value as? String)?.contains("旧听记") == true)
                }
            }
            captureAcceptanceScreenshot("preserved-" + id)
            app.buttons["player.back"].tap()
            waitForLibraryRoot(in: app)
        }
    }

    func testGuideJumpContinuesBeyondBoundSegment() throws {
        let env = ProcessInfo.processInfo.environment
        let point = try XCTUnwrap(env["P0_POINT"])
        let end = try XCTUnwrap(Double(env["P0_POINT_END"] ?? ""))
        let start = try XCTUnwrap(Double(env["P0_POINT_START"] ?? ""))
        let app = XCUIApplication()
        _ = try open(app)
        let transport = app.buttons["player.transport"]
        if transport.label != "暂停" { transport.tap() }
        app.buttons["player.tabs.guide"].tap()
        let row = app.buttons["point-listen-" + point]
        let pane = app.descendants(matching: .any)["player.guide.pane"]
        XCTAssertTrue(pane.waitForExistence(timeout: 15))
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "point-listen-")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        for _ in 0..<10 {
            if row.exists && row.isHittable { break }
            pane.swipeUp()
        }
        XCTAssertTrue(row.exists)
        XCTAssertTrue(row.isHittable)
        row.tap()
        app.buttons["player.tabs.captions"].tap()
        let clock = app.staticTexts["player.elapsed"]
        func waitForRange(_ range: ClosedRange<Double>, timeout: Double) {
            let advancing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let time = clock.label.split(separator: ":").compactMap { Int($0) }.reduce(0) { $0*60 + $1 }
                return range.contains(Double(time)) && transport.label == "暂停"
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [advancing], timeout: timeout), .completed)
        }
        waitForRange((start-1)...(start+10), timeout: 12)
        waitForRange((end+1)...(end+20), timeout: (end-start)*2+15)
        captureAcceptanceScreenshot("original-beyond-end")
    }

    func testRealOriginalSpeedAndContinue() throws {
        let app = XCUIApplication()
        let id = try open(app)
        let speed = app.descendants(matching: .any)["player.speed"]
        XCTAssertTrue(speed.waitForExistence(timeout: 10))
        let controls = ["player.markFinished", "player.skip.back", "player.transport", "player.skip.forward", "player.speed"]
            .map { app.descendants(matching: .any)[$0] }
        for control in controls {
            XCTAssertTrue(control.isHittable)
            XCTAssertEqual(control.frame.midY, speed.frame.midY, accuracy: 8)
        }
        let frames = controls.map(\.frame)
        let initialSpeed = speed.label
        let started = ProcessInfo.processInfo.systemUptime
        speed.press(forDuration: 0.8)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 10, "长按倍速未及时结束动画")
        // 用读屏标签核对全部档位，长按不能同时触发轻点切换。
        func option(_ label: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label == %@", label)).element
        }
        let labels = ["0.75×", "1×", "1.25×", "1.5×", "1.75×", "2×"]
        XCTAssertTrue(labels.contains { initialSpeed == "倍速 " + $0 })
        for label in labels {
            let button = option(label)
            XCTAssertTrue(button.waitForExistence(timeout: 2))
            XCTAssertTrue(button.isHittable)
            XCTAssertEqual(button.isSelected, initialSpeed == "倍速 " + label)
        }
        captureAcceptanceScreenshot("original-speed")
        option("1.75×").tap()
        XCTAssertTrue(option("1.75×").waitForNonExistence(timeout: 3))
        XCTAssertTrue(speed.label.contains("1.75×"))
        for (control, frame) in zip(controls, frames) {
            XCTAssertEqual(control.frame.midX, frame.midX, accuracy: 1)
            XCTAssertEqual(control.frame.midY, frame.midY, accuracy: 1)
        }
        let transport = app.buttons["player.transport"]
        if transport.label != "暂停" { transport.tap() }
        let clock = app.staticTexts["player.elapsed"]
        let before = clock.label
        sleep(4)
        XCTAssertNotEqual(clock.label, before)
        app.buttons["player.back"].tap()
        let card = app.descendants(matching: .any)["library.continue.open." + id]
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        XCTAssertTrue(card.waitForExistence(timeout: 12))
        card.tap()
        XCTAssertTrue(speed.waitForExistence(timeout: 30))
        XCTAssertTrue(speed.label.contains("1.75×"))
        speed.tap()
        XCTAssertTrue(speed.label.contains("2×"))
        let moreStarted = ProcessInfo.processInfo.systemUptime
        app.buttons["本集更多"].tap()
        let info = app.buttons["本集信息"]
        XCTAssertTrue(info.waitForExistence(timeout: 3))
        XCTAssertTrue(info.isHittable)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - moreStarted, 10, "本集更多未及时展开")
        let infoStarted = ProcessInfo.processInfo.systemUptime
        info.tap()
        XCTAssertTrue(app.alerts["本集信息"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["从头播放"].waitForNonExistence(timeout: 3))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - infoStarted, 10, "本集更多未及时关闭并弹出信息")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "中文原声 · 机器转写 · 尚未人工核对")).firstMatch.waitForExistence(timeout: 5))
    }

    func testHourSearchAndQuoteSurviveColdLaunch() throws {
        let env = ProcessInfo.processInfo.environment
        let word = try XCTUnwrap(env["P0_WORD"], "需要 verify-merge 的真实跨小时词")
        let first = try XCTUnwrap(env["P0_FIRST"])
        let last = try XCTUnwrap(env["P0_LAST"])
        let app = XCUIApplication()
        _ = try open(app)
        let transport = app.buttons["player.transport"]
        if transport.label == "暂停" { transport.tap() }
        app.buttons["player.captions.search.open"].tap()
        let field = app.textFields["player.captions.search"]
        field.typeText(word)
        let firstIndex = try XCTUnwrap(Int(first.dropFirst(4))) - 1
        let lastIndex = try XCTUnwrap(Int(last.dropFirst(4))) - 1
        let hit = app.buttons["player.captions.search.hit.line-\(firstIndex)-\(first)"]
        XCTAssertTrue(hit.waitForExistence(timeout: 15))
        hit.tap()
        XCTAssertEqual(field.value as? String, word)
        let prev = app.buttons["player.captions.search.prev"]
        XCTAssertTrue(prev.waitForExistence(timeout: 5))
        let clock = app.staticTexts["player.elapsed"]
        let firstTime = try XCTUnwrap(Double(env["P0_FIRST_SECONDS"] ?? ""))
        let lastTime = try XCTUnwrap(Double(env["P0_LAST_SECONDS"] ?? ""))
        XCTAssertLessThan(firstTime, 3600)
        XCTAssertGreaterThanOrEqual(lastTime, 3600)
        let landed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let seconds = clock.label.split(separator: ":").compactMap { Int($0) }.reduce(0) { $0 * 60 + $1 }
            return abs(Double(seconds) - firstTime) <= 1 && transport.label != "暂停"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landed], timeout: 12), .completed)
        let prior = clock.label
        prev.tap()
        let row = app.descendants(matching: .any)["player.reading.paragraph.\(lastIndex)"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertEqual(prior, clock.label)
        XCTAssertTrue(row.isHittable)
        captureAcceptanceScreenshot("original-hour-step")
        row.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["player.sentence.action.note"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["player.sentence.action.original"].exists)
        app.buttons["player.sentence.action.note"].tap()
        let save = app.buttons["player.listenNote.sentenceDraft.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        XCTAssertFalse(field.exists)
        captureAcceptanceScreenshot("original-quote")
        let thought = app.descendants(matching: .any)["player.listenNote.sentenceDraft.editor"]
        thought.tap()
        let marker = "P0-" + UUID().uuidString.prefix(8)
        thought.typeText(marker)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 6))
        app.terminate()
        _ = try open(app)
        app.buttons["player.captions.scrollToListenNote"].tap()
        let note = app.textViews["player.listenNote.editor"]
        XCTAssertTrue(note.waitForExistence(timeout: 8))
        XCTAssertTrue((note.value as? String)?.contains(marker) == true)
        XCTAssertTrue((note.value as? String)?.contains(word) == true)
    }
}
