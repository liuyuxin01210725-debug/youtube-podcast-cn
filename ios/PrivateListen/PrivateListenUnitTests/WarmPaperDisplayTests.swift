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

    func testConventionPrefixParsingAndShowNameAlignment() {
        let noShow = EpisodeDisplayFormatter.clean(title: "星图·外在简单、内核丰富", explicitShow: nil)
        XCTAssertEqual(noShow.show, "人生星图")
        XCTAssertEqual(noShow.title, "外在简单、内核丰富")

        let sameExplicit = EpisodeDisplayFormatter.clean(title: "星图·外在简单、内核丰富", explicitShow: "人生星图")
        XCTAssertEqual(sameExplicit.show, "人生星图")
        XCTAssertEqual(sameExplicit.title, "外在简单、内核丰富")

        let aliasExplicit = EpisodeDisplayFormatter.clean(title: "星图·外在简单、内核丰富", explicitShow: "星图")
        XCTAssertEqual(aliasExplicit.show, "星图")
        XCTAssertEqual(aliasExplicit.title, "外在简单、内核丰富")

        let secondDot = EpisodeDisplayFormatter.clean(title: "星图·外在简单 · 内核丰富", explicitShow: nil)
        XCTAssertEqual(secondDot.show, "人生星图")
        XCTAssertEqual(secondDot.title, "外在简单 · 内核丰富")

        let article = EpisodeDisplayFormatter.clean(title: "长文·如何阅读一本书", explicitShow: nil)
        XCTAssertEqual(article.show, "长文")
        XCTAssertEqual(article.title, "如何阅读一本书")

        let book = EpisodeDisplayFormatter.clean(title: "书·人生星图｜第1章", explicitShow: nil)
        XCTAssertEqual(book.show, "书")
        XCTAssertEqual(book.title, "人生星图｜第1章")

        let podcastNoExplicit = EpisodeDisplayFormatter.clean(
            title: "词元之外 · #011 Gemini 4 与 Claude、ChatGPT、Wiki 的新对比",
            explicitShow: nil
        )
        XCTAssertEqual(podcastNoExplicit.show, "词元之外")
        XCTAssertEqual(podcastNoExplicit.title, "#011 Gemini 4 与 Claude、ChatGPT、Wiki 的新对比")

        let labels = ArtworkImage.placeholderLabels(from: "星图·外在简单、内核丰富")
        XCTAssertEqual(labels.initial, "外")
        XCTAssertEqual(labels.subLabel, "人生星图")

        let epXingtu = Episode(
            id: "4cc071f9c9fffae722630b3bc659972a",
            title: "星图·外在简单、内核丰富",
            show: nil,
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 600,
            audioURL: URL(fileURLWithPath: "/tmp/xingtu.mp3"),
            downloading: false
        )
        XCTAssertEqual(epXingtu.showName, "人生星图")
        XCTAssertTrue(epXingtu.isTextReading)

        let epPodcast = Episode(
            id: "pod-011",
            title: "词元之外 · #011 Gemini 4 与 Claude、ChatGPT、Wiki 的新对比",
            show: nil,
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 1800,
            audioURL: URL(fileURLWithPath: "/tmp/pod.mp3"),
            downloading: false
        )
        XCTAssertEqual(epPodcast.showName, "词元之外")
        XCTAssertFalse(epPodcast.isTextReading)
    }

    func testTabTitleByContentKind() {
        XCTAssertEqual(EpisodeContentTab.captions.title(isTextReading: true), "正文")
        XCTAssertEqual(EpisodeContentTab.captions.title(isTextReading: false), "字幕")
        XCTAssertEqual(EpisodeContentTab.guide.title(isTextReading: true), "导读")
    }

    @MainActor
    func testTextReadingStarOnlyBookmarksWithoutDeepExtract() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("g1-star-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let epDir = tmp.appendingPathComponent("ep", isDirectory: true)
        try FileManager.default.createDirectory(at: epDir, withIntermediateDirectories: true)
        let audioURL = epDir.appendingPathComponent("audio.mp3")
        try Data("mp3".utf8).write(to: audioURL)

        let existingPacket = ExtractionPacket(
            packetId: "pkt-1",
            workId: "4cc071f9c9fffae722630b3bc659972a",
            schemaId: .general,
            mode: .deep,
            status: .ready,
            createdAt: "2026-12-11T00:00:00Z",
            summaryLine: "摘要",
            claims: [ExtractClaim(id: "c1", text: "一、外在简单", tStart: 10, tEnd: 20, status: .confirmed)],
            methods: [],
            entities: [],
            quotes: [],
            openQuestions: [],
            secondarySchemas: []
        )
        let extractURL = epDir.appendingPathComponent("extract.json")
        try JSONEncoder().encode(existingPacket).write(to: extractURL)

        let ep = Episode(
            id: "4cc071f9c9fffae722630b3bc659972a",
            title: "星图·外在简单、内核丰富",
            show: nil,
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 600,
            audioURL: audioURL,
            downloading: false
        )

        let store = ExtractStore(supportRoot: tmp)
        store.unstar(episode: ep)
        store.load(episode: ep)
        XCTAssertEqual(store.packet(for: ep.mediaKey)?.packetId, "pkt-1")

        store.toggleStar(episode: ep)
        XCTAssertTrue(store.isStarred(ep.id))
        XCTAssertNil(store.banner)
        XCTAssertEqual(store.packet(for: ep.mediaKey)?.status, .ready)
        XCTAssertEqual(store.packet(for: ep.mediaKey)?.packetId, "pkt-1")

        store.toggleStar(episode: ep)
        XCTAssertFalse(store.isStarred(ep.id))
        XCTAssertEqual(store.packet(for: ep.mediaKey)?.packetId, "pkt-1")

        // Text-reading without extract.json must not create a failed no_transcript packet when starred.
        let epNoExtract = Episode(
            id: "long-article-1",
            title: "长文·没有侧车也能收藏",
            show: nil,
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 300,
            audioURL: tmp.appendingPathComponent("missing.mp3"),
            downloading: false
        )
        store.unstar(episode: epNoExtract)
        store.star(episode: epNoExtract)
        XCTAssertTrue(store.isStarred(epNoExtract.id))
        XCTAssertNil(store.banner)
        XCTAssertNil(store.packet(for: epNoExtract.mediaKey))
        store.unstar(episode: epNoExtract)
        XCTAssertFalse(store.isStarred(epNoExtract.id))
    }
}
