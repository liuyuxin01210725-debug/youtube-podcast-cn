import XCTest

/// Visual journey for the authorized warm-paper UI. Writes PNGs to
/// WARM_PAPER_SCREENSHOT_DIR (host path) when provided.
@MainActor
final class WarmPaperJourneyUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testWarmPaperLibraryPlayerGuideNoteJourney() throws {
        let app = XCUIApplication()
        app.launchArguments = []
        app.launch()

        waitForLibraryRoot(in: app, timeout: 15, "Library should appear")
        saveShot("01-library")

        XCTAssertFalse(app.staticTexts["花园与笔记本"].exists, "Unauthorized book block must stay hidden")
        XCTAssertFalse(app.staticTexts["自制验收书"].exists, "Unauthorized book block must stay hidden")
        XCTAssertFalse(app.buttons["在 iCloud 云盘里选择『中文播客私人库』"].exists, "Must not offer the empty iCloud picker")
        XCTAssertFalse(app.staticTexts["在 iCloud 云盘里选择『中文播客私人库』"].exists)

        let continueCards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.continue.open."))
        XCTAssertTrue(continueCards.firstMatch.waitForExistence(timeout: 8), "Continue-listening card should be on the library home")
        saveShot("02-continue-card")

        let id = try isolatedEpisode("CORE_UX_SEGMENTED_ID", expected: "point-listen-isolated")
        XCTAssertEqual(continueCards.firstMatch.identifier, "library.continue.open." + id)
        continueCards.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["正在播放"].waitForExistence(timeout: 10), "Player should open from continue card")
        _ = app.otherElements["player.chrome.expanded"].waitForExistence(timeout: 6)
        saveShot("03-player-captions")

        let captionsTab = app.buttons["player.tabs.captions"]
        let guideTab = app.buttons["player.tabs.guide"]
        if guideTab.waitForExistence(timeout: 3) {
            guideTab.tap()
            _ = app.otherElements["player.guide.pane"].waitForExistence(timeout: 5)
            saveShot("04-player-guide")
        }

        if captionsTab.exists {
            captionsTab.tap()
            _ = app.otherElements["player.chrome.expanded"].waitForExistence(timeout: 3)
        }

        let listenNote = app.buttons["player.captions.scrollToListenNote"]
        if listenNote.waitForExistence(timeout: 4) {
            listenNote.tap()
            sleep(1)
            saveShot("05-listen-note")
        }

        // Return to expanded chrome if the listen-note pane collapsed it, then look for mark-done.
        if app.buttons["player.chrome.expand"].exists {
            app.buttons["player.chrome.expand"].tap()
        }
        let mark = app.buttons["player.markFinished"]
        let alreadyDone = app.staticTexts["player.markFinished.done"]
        XCTAssertTrue(
            mark.waitForExistence(timeout: 4) || alreadyDone.exists,
            "Mark-as-finished affordance must remain (button or already-done label)"
        )
        saveShot("06-player-mark-finished")

        if app.buttons["player.back"].exists {
            app.buttons["player.back"].tap()
        } else {
            app.navigationBars["正在播放"].buttons.firstMatch.tap()
        }
        waitForLibraryRoot(in: app, timeout: 8)
        saveShot("07-library-after-return")
    }

    private func saveShot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let dir = ProcessInfo.processInfo.environment["WARM_PAPER_SCREENSHOT_DIR"] ?? ""
        guard !dir.isEmpty else { return }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(name).png")
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }
}
