import XCTest
@testable import PrivateListen

final class WarmPaperDisplayTests: XCTestCase {
    func testEpisodeDisplayFormatterStripsDuplicateShowPrefixAndAlias() {
        let parts = EpisodeDisplayFormatter.clean(
            title: "中女 Radio · 中女电台 058 期 | 王雪儿：烹饪是一门与人文知识密切相关的实践性艺术",
            explicitShow: nil
        )
        XCTAssertEqual(parts.show, "中女 Radio")
        XCTAssertEqual(parts.title, "058 期 | 王雪儿：烹饪是一门与人文知识密切相关的实践性艺术")
    }

    func testEpisodeDisplayFormatterPreservesEnglishProperNouns() {
        let parts = EpisodeDisplayFormatter.clean(
            title: "词元之外 · #011 Gemini 4 与 Claude、ChatGPT、Wiki 的新对比",
            explicitShow: "词元之外"
        )
        XCTAssertEqual(parts.show, "词元之外")
        XCTAssertEqual(parts.title, "#011 Gemini 4 与 Claude、ChatGPT、Wiki 的新对比")
    }

    func testEpisodeDisplayFormatterDurationAndRemaining() {
        XCTAssertEqual(EpisodeDisplayFormatter.formattedDuration(5460), "1 小时 31 分")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedDuration(1800), "30 分钟")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 600, duration: 4500), "剩 1 小时 5 分")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 600, duration: 2400), "还剩 30 分钟")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 4, duration: 60), "剩余 0:56")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 5, duration: 60), "剩余 0:55")
    }

    func testLibraryShelfWarmPaperEmptyStates() {
        XCTAssertEqual(LibraryShelf.starLabel, "星标")

        let noUnfinishedWithArchive = LibraryShelf.emptyState(chip: .all, query: "", hasFinished: true)
        XCTAssertEqual(noUnfinishedWithArchive.message, "当前没有未听完的节目")
        XCTAssertEqual(noUnfinishedWithArchive.detail, "已听完的节目都收在「已听」里")
        XCTAssertEqual(noUnfinishedWithArchive.action, .showArchive)
        XCTAssertEqual(noUnfinishedWithArchive.actionLabel, "去看看已听")

        let noUnfinishedEmptyLibrary = LibraryShelf.emptyState(chip: .all, query: "", hasFinished: false)
        XCTAssertEqual(noUnfinishedEmptyLibrary.message, "当前没有未听完的节目")
        XCTAssertEqual(noUnfinishedEmptyLibrary.detail, "下次同步或导入节目后，会出现在这里")
        XCTAssertNil(noUnfinishedEmptyLibrary.action)

        let noSearch = LibraryShelf.emptyState(chip: .all, query: "Claude", hasFinished: true)
        XCTAssertEqual(noSearch.message, "没有找到与「Claude」相关的节目")
        XCTAssertEqual(noSearch.detail, "可以换个节目名、嘉宾名或更短的词试试")
        XCTAssertNil(noSearch.action)
    }
}
