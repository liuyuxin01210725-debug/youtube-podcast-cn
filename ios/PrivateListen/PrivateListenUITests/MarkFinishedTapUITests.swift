import XCTest

/// 隔离模拟器旅程：拿掉左滑「已听完」，改播放页点按确认。
/// 运行时必须绑定 UDID A9021561-2AEA-44FE-AE16-E154840C51A9 与脱敏库副本。
@MainActor
final class MarkFinishedTapUITests: XCTestCase {
    private var testID: String {
        ProcessInfo.processInfo.environment["MARK_DONE_TEST_EPISODE_ID"] ?? "8cd62a9fe2cc4890a9e8c5813bd77f29"
    }
    private var testTitle: String {
        ProcessInfo.processInfo.environment["MARK_DONE_TEST_TITLE"] ?? "Anthropic 如何安全发布全球第一的大语言模型：将大脑与双手分离"
    }
    private var otherID: String {
        ProcessInfo.processInfo.environment["MARK_DONE_OTHER_EPISODE_ID"] ?? "a0be0071c62146d287996da9318de10c"
    }
    private var otherNeedle: String {
        ProcessInfo.processInfo.environment["MARK_DONE_OTHER_NEEDLE"] ?? "Karol Hausman"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testCancelConfirmLibrarySearchAndColdStart() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 15), "隔离模拟器应打开资料库")

        revealFilterChips(in: app)
        tapChip("未听完", in: app)

        let otherRow = visibleRow(otherID, in: app)
        XCTAssertTrue(otherRow.waitForExistence(timeout: 8), "应能找到对照未听完行")
        assertTrailingDrawerHasStarWithoutMarkFinished(on: otherRow, in: app)
        XCTAssertFalse(app.navigationBars["正在播放"].exists, "短距左滑不得误进播放页")

        // 先走播放页取消/确认，避免 always-visible 搜索框把键盘留在列表上，挡住未听完行。
        let row = visibleRow(testID, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8), "应能找到测试未听完行")
        XCTAssertEqual(row.identifier, "library.episode.\(testID)")
        row.tap()
        XCTAssertTrue(app.navigationBars["正在播放"].waitForExistence(timeout: 8))

        let markButton = app.buttons["player.markFinished"]
        XCTAssertTrue(markButton.waitForExistence(timeout: 10), "展开态应可见「标为已听完」")
        XCTAssertGreaterThanOrEqual(markButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(markButton.frame.height, 44)
        XCTAssertLessThan(markButton.frame.maxX, app.frame.maxX - 16, "胶囊不得贴右缘")

        markButton.tap()
        let cancelDialog = activeDialogContainer(in: app)
        XCTAssertTrue(cancelDialog.waitForExistence(timeout: 5), "应弹出确认框")
        assertDialogContainsTitle(testTitle, in: cancelDialog)
        tapDialogCancel(in: cancelDialog, app: app)
        XCTAssertTrue(markButton.waitForExistence(timeout: 3), "取消后入口应仍在")
        XCTAssertFalse(app.staticTexts["player.markFinished.done"].exists)

        app.navigationBars["正在播放"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 8))
        revealFilterChips(in: app)
        tapChip("未听完", in: app)
        XCTAssertTrue(visibleRow(testID, in: app).waitForExistence(timeout: 5), "取消后应仍在未听完")

        visibleRow(testID, in: app).tap()
        XCTAssertTrue(markButton.waitForExistence(timeout: 10))
        markButton.tap()
        let confirmDialog = activeDialogContainer(in: app)
        XCTAssertTrue(confirmDialog.waitForExistence(timeout: 5))
        assertDialogContainsTitle(testTitle, in: confirmDialog)
        let confirmButton = confirmDialog.buttons["标为已听完"]
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 3), "必须在弹层内点「标为已听完」，不得用全局同名按钮")
        confirmButton.tap()

        XCTAssertFalse(app.buttons["player.markFinished"].waitForExistence(timeout: 2), "确认后可点胶囊应消失")
        XCTAssertTrue(app.staticTexts["player.markFinished.done"].waitForExistence(timeout: 5), "展开态应显示「· 已听完」")

        let guideTab = app.buttons["player.tabs.guide"]
        if guideTab.waitForExistence(timeout: 3) {
            guideTab.tap()
            XCTAssertFalse(app.buttons["player.markFinished"].exists, "导读折叠态不得误露可点胶囊")
            let expandButton = app.buttons["player.chrome.expand"]
            if expandButton.waitForExistence(timeout: 3) {
                expandButton.tap()
                XCTAssertFalse(app.buttons["player.markFinished"].exists)
                XCTAssertTrue(app.staticTexts["player.markFinished.done"].waitForExistence(timeout: 3))
            }
        }

        if app.navigationBars["正在播放"].buttons.firstMatch.exists {
            app.navigationBars["正在播放"].buttons.firstMatch.tap()
        }
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 8))
        revealFilterChips(in: app)
        tapChip("未听完", in: app)
        XCTAssertFalse(rowVisible(testID, in: app, scrolls: 8), "确认后应离开未听完")
        XCTAssertTrue(openFilterAndFind("已听", episodeID: testID, needle: needleForTestTitle(), in: app), "确认后应出现在已听")

        let heardRow = app.buttons["library.episode.\(testID)"]
        XCTAssertTrue(heardRow.waitForExistence(timeout: 8))
        heardRow.tap()
        XCTAssertTrue(app.navigationBars["正在播放"].waitForExistence(timeout: 8))
        if !app.buttons["player.markFinished.done"].exists && !app.staticTexts["player.markFinished.done"].exists {
            let expandButton = app.buttons["player.chrome.expand"]
            if expandButton.waitForExistence(timeout: 3) { expandButton.tap() }
        }
        XCTAssertFalse(app.buttons["player.markFinished"].exists, "已听完再进不得再露出可点入口")
        XCTAssertTrue(
            app.staticTexts["player.markFinished.done"].waitForExistence(timeout: 5)
                || app.buttons["player.markFinished.done"].exists,
            "展开铬区应只见诚实「· 已听完」"
        )

        if app.navigationBars["正在播放"].buttons.firstMatch.exists {
            app.navigationBars["正在播放"].buttons.firstMatch.tap()
        }
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 8))

        // 搜索结果同样不得露出左滑「已听完」（放在确认之后，结果行本身在键盘上方可滑）
        closeSearch(in: app)
        revealFilterChips(in: app)
        tapChip("未听完", in: app)
        XCTAssertTrue(searchFor(otherNeedle, in: app))
        let searchRow = app.buttons["library.episode.\(otherID)"]
        XCTAssertTrue(searchRow.waitForExistence(timeout: 8), "搜索结果应出现对照集")
        assertTrailingDrawerHasStarWithoutMarkFinished(on: searchRow, in: app)

        // 冷启动由执行器在 terminate --kill 后再次拉起本用例的后半段：见 testColdStartStillFinished
    }

    func testColdStartStillFinished() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 15))
        revealFilterChips(in: app)
        tapChip("未听完", in: app)
        XCTAssertFalse(rowVisible(testID, in: app, scrolls: 8), "冷启动后测试集不得回到未听完")
        XCTAssertTrue(openFilterAndFind("已听", episodeID: testID, needle: needleForTestTitle(), in: app), "冷启动后应仍在已听")
        let heardRow = app.buttons["library.episode.\(testID)"]
        XCTAssertTrue(heardRow.waitForExistence(timeout: 8))
        heardRow.tap()
        XCTAssertTrue(app.navigationBars["正在播放"].waitForExistence(timeout: 8))
        if !app.staticTexts["player.markFinished.done"].exists {
            let expandButton = app.buttons["player.chrome.expand"]
            if expandButton.waitForExistence(timeout: 3) { expandButton.tap() }
        }
        XCTAssertFalse(app.buttons["player.markFinished"].exists)
        XCTAssertTrue(app.staticTexts["player.markFinished.done"].waitForExistence(timeout: 5))
    }

    private func needleForTestTitle() -> String {
        if testTitle.contains("Anthropic") { return "Anthropic" }
        return String(testTitle.prefix(12))
    }

    private func activeDialogContainer(in app: XCUIApplication) -> XCUIElement {
        let sheet = app.sheets.firstMatch
        if sheet.waitForExistence(timeout: 2) { return sheet }
        let popover = app.popovers.firstMatch
        if popover.waitForExistence(timeout: 1) { return popover }
        return app.dialogs.firstMatch
    }

    /// 动作表里点弹层内「取消」；若系统把 confirmationDialog 收成 popover，
    /// role:.cancel 不会露出按钮，取消就是点「关闭弹出式窗口」。
    private func tapDialogCancel(in dialog: XCUIElement, app: XCUIApplication) {
        let cancel = dialog.buttons["取消"]
        if cancel.waitForExistence(timeout: 1) {
            XCTAssertTrue(cancel.isHittable, "必须在确认容器内点「取消」，不得点播放页其它取消")
            cancel.tap()
            return
        }
        let dismiss = app.otherElements["关闭弹出式窗口"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 3), "确认框应有「取消」，或 popover 可用点外侧取消")
        dismiss.tap()
    }

    private func assertDialogContainsTitle(_ title: String, in dialog: XCUIElement) {
        let predicate = NSPredicate(format: "label CONTAINS %@", title)
        let hit = dialog.staticTexts.matching(predicate).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 3), "确认框内必须能读到完整中文集名：\(title)")
    }

    private func assertTrailingDrawerHasStarWithoutMarkFinished(on row: XCUIElement, in app: XCUIApplication) {
        let start = row.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.5))
        let end = row.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        var starExists = false
        for attempt in 0..<3 {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
            XCTAssertFalse(app.navigationBars["正在播放"].exists, "短距左滑不得变成点按进播放页")
            starExists = app.buttons["星标"].waitForExistence(timeout: attempt == 0 ? 2 : 3) || app.buttons["取消星标"].exists
            if starExists { break }
        }
        XCTAssertTrue(starExists, "受控短距左滑应揭开星标抽屉（证明抽屉已展开）")
        XCTAssertFalse(app.buttons["已听完"].exists, "不得再有左滑「已听完」")
        XCTAssertFalse(app.buttons["标为已听完"].exists, "不得再有左滑「标为已听完」")
        let resetStart = row.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        let resetEnd = row.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.5))
        resetStart.press(forDuration: 0.05, thenDragTo: resetEnd, withVelocity: .slow, thenHoldForDuration: 0)
    }

    private func dismissKeyboardIfNeeded(in app: XCUIApplication) {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return }
        for label in ["完成", "Done", "搜索", "Search", "换行", "return", "Return"] {
            let key = app.keyboards.buttons[label]
            if key.exists, key.isHittable, key.isEnabled {
                key.tap()
                break
            }
        }
        if keyboard.exists {
            // 搜索框常驻在「资料库」导航栏里，点导航栏会再次聚焦；空查询时「搜索」键是 Disabled。
            keyboard.swipeDown()
        }
        _ = keyboard.waitForExistence(timeout: 0.3)
        if keyboard.exists {
            let chip = app.buttons["未听完"]
            if chip.exists, chip.isHittable, chip.frame.maxY < keyboard.frame.minY {
                chip.tap()
            }
        }
    }

    private func revealFilterChips(in app: XCUIApplication) {
        let unfinished = app.buttons["未听完"]
        let finished = app.buttons["已听"]
        if unfinished.exists, unfinished.isHittable, finished.exists, finished.isHittable { return }
        dismissKeyboardIfNeeded(in: app)
        if unfinished.exists, unfinished.isHittable, finished.exists, finished.isHittable { return }
        for _ in 0..<4 { app.swipeDown() }
    }

    private func tapChip(_ name: String, in app: XCUIApplication) {
        dismissKeyboardIfNeeded(in: app)
        let chip = app.buttons[name]
        XCTAssertTrue(chip.waitForExistence(timeout: 5), "应能看到筛选「\(name)」")
        if !chip.isHittable {
            revealFilterChips(in: app)
        }
        XCTAssertTrue(chip.isHittable, "筛选「\(name)」应可点，不能默默跳过")
        chip.tap()
    }

    private func isRowClearOfKeyboard(_ row: XCUIElement, in app: XCUIApplication) -> Bool {
        guard row.exists else { return false }
        let frame = row.frame
        guard frame.height > 0, frame.maxY <= app.frame.maxY, frame.minY >= app.frame.minY else { return false }
        if app.keyboards.firstMatch.exists {
            return frame.maxY <= app.keyboards.firstMatch.frame.minY - 8
        }
        return row.isHittable
    }

    private func visibleRow(_ episodeID: String, in app: XCUIApplication) -> XCUIElement {
        dismissKeyboardIfNeeded(in: app)
        let row = app.buttons["library.episode.\(episodeID)"]
        if isRowClearOfKeyboard(row, in: app) { return row }
        for _ in 0..<8 {
            app.swipeUp()
            if isRowClearOfKeyboard(row, in: app) { return row }
        }
        for _ in 0..<10 {
            app.swipeDown()
            if isRowClearOfKeyboard(row, in: app) { return row }
        }
        return row
    }

    private func rowVisible(_ episodeID: String, in app: XCUIApplication, scrolls: Int) -> Bool {
        dismissKeyboardIfNeeded(in: app)
        let row = app.buttons["library.episode.\(episodeID)"]
        if isRowClearOfKeyboard(row, in: app) { return true }
        for _ in 0..<scrolls {
            app.swipeUp()
            if isRowClearOfKeyboard(row, in: app) { return true }
        }
        for _ in 0..<scrolls {
            app.swipeDown()
            if isRowClearOfKeyboard(row, in: app) { return true }
        }
        return isRowClearOfKeyboard(row, in: app)
    }

    private func openFilterAndFind(_ filter: String, episodeID: String, needle: String, in app: XCUIApplication) -> Bool {
        revealFilterChips(in: app)
        tapChip(filter, in: app)
        return searchFor(needle, in: app) && app.buttons["library.episode.\(episodeID)"].waitForExistence(timeout: 6)
    }

    private func searchFor(_ needle: String, in app: XCUIApplication) -> Bool {
        let field = app.searchFields.firstMatch
        if !field.exists {
            let searchButton = app.buttons["library.search"]
            guard searchButton.waitForExistence(timeout: 5), searchButton.isHittable else { return false }
            searchButton.tap()
        }
        let focused = app.searchFields.firstMatch
        guard focused.waitForExistence(timeout: 5) else { return false }
        focused.tap()
        clearSearchField(focused)
        focused.typeText(needle)
        // 有查询时键盘「搜索」键可点，用来收起键盘，避免挡住结果行的星标抽屉。
        for label in ["搜索", "Search"] {
            let key = app.keyboards.buttons[label]
            if key.exists, key.isHittable, key.isEnabled {
                key.tap()
                break
            }
        }
        return true
    }

    private func clearSearchField(_ field: XCUIElement) {
        for label in ["清除文本", "清空文本", "Clear text", "Clear"] {
            let button = field.buttons[label]
            if button.exists, button.isHittable {
                button.tap()
                return
            }
        }
        guard let value = field.value as? String, !value.isEmpty else { return }
        let placeholder = field.placeholderValue ?? ""
        if value == placeholder { return }
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
    }

    private func searchFieldIsIdle(in app: XCUIApplication) -> Bool {
        let field = app.searchFields.firstMatch
        guard field.exists else { return true }
        let value = (field.value as? String) ?? ""
        let placeholder = field.placeholderValue ?? "标题、节目、嘉宾"
        return value.isEmpty || value == placeholder
    }

    private func closeSearch(in app: XCUIApplication) {
        let field = app.searchFields.firstMatch
        if field.exists {
            let value = (field.value as? String) ?? ""
            let placeholder = field.placeholderValue ?? ""
            if !value.isEmpty && value != placeholder {
                if field.isHittable { field.tap() }
                clearSearchField(field)
            }
        }
        let cancel = app.buttons["取消"]
        if cancel.waitForExistence(timeout: 1), cancel.isHittable {
            cancel.tap()
        } else if app.buttons["Cancel"].exists, app.buttons["Cancel"].isHittable {
            app.buttons["Cancel"].tap()
        }
        dismissKeyboardIfNeeded(in: app)
    }
}
