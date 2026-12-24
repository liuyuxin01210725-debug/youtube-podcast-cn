import SwiftUI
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
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 600, duration: 4500), "还剩 1 小时 5 分")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 0, duration: 4320), "还剩 1 小时 12 分")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 600, duration: 2400), "还剩 30 分钟")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 4, duration: 60), "还剩 0:56")
        XCTAssertEqual(EpisodeDisplayFormatter.formattedRemaining(seconds: 5, duration: 60), "还剩 0:55")
    }

    func testLibraryShelfWarmPaperEmptyStates() {
        XCTAssertEqual(LibraryShelf.starLabel, "星标")

        let noUnfinishedWithArchive = LibraryShelf.emptyState(chip: .all, query: "", hasFinished: true)
        XCTAssertEqual(noUnfinishedWithArchive.message, "暂时没有未听完的内容")
        XCTAssertEqual(noUnfinishedWithArchive.detail, "听完的内容都收在「已听」里")
        XCTAssertEqual(noUnfinishedWithArchive.action, .showArchive)
        XCTAssertEqual(noUnfinishedWithArchive.actionLabel, "去看看已听")

        let noUnfinishedEmptyLibrary = LibraryShelf.emptyState(chip: .all, query: "", hasFinished: false)
        XCTAssertEqual(noUnfinishedEmptyLibrary.message, "资料库里还没有内容")
        XCTAssertEqual(noUnfinishedEmptyLibrary.detail, "同步或导入后，内容会出现在这里")
        XCTAssertNil(noUnfinishedEmptyLibrary.action)

        let noSearch = LibraryShelf.emptyState(chip: .all, query: "Claude", hasFinished: true)
        XCTAssertEqual(noSearch.message, "没有找到与「Claude」相关的内容")
        XCTAssertEqual(noSearch.detail, "可以换个标题、来源或嘉宾名试试")
        XCTAssertNil(noSearch.action)

        let emptyFinished = LibraryShelf.emptyState(chip: .finished, query: "", hasFinished: false)
        XCTAssertEqual(emptyFinished.message, "还没有听完的内容")
        XCTAssertEqual(emptyFinished.detail, "听完后，会自动收在这里")
        XCTAssertEqual(emptyFinished.action, .showUnfinished)
        XCTAssertEqual(emptyFinished.actionLabel, "返回未听完")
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

    func testTextReadingGuideRowsPreferSectionTitles() {
        let packet = ExtractionPacket(
            packetId: "pkt-sec-1",
            workId: "xingtu-sec-1",
            schemaId: .general,
            mode: .deep,
            status: .ready,
            createdAt: "2026-12-11T00:00:00Z",
            summaryLine: "这是一句独立的一句话导读摘要",
            transcriptHash: String(repeating: "a", count: 64),
            claims: [
                ExtractClaim(
                    id: "c-article-1",
                    text: "导读要点一：不应作为主列表标题",
                    span: "第一段原文",
                    tStart: 10,
                    tEnd: 30,
                    status: .candidate,
                    pointType: "article_takeaway",
                    attrs: ["chapter_id": "02-first", "chapter_title": "一、外在简单与秩序感"]
                ),
                ExtractClaim(
                    id: "c-plain-2",
                    text: "普通观点：没有小节标题",
                    span: "第二段原文",
                    tStart: 35,
                    tEnd: 50,
                    status: .candidate
                ),
            ],
            methods: [
                ExtractMethod(
                    id: "m-chapter-1",
                    title: "一、外在简单与秩序感",
                    params: ["chapter_id": "02-first"],
                    span: "第一段原文",
                    tStart: 10,
                    tEnd: 30,
                    status: .candidate,
                    pointType: "article_chapter"
                ),
                ExtractMethod(
                    id: "m-chapter-2",
                    title: "二、内核丰富与自我边界",
                    params: ["chapter_id": "03-second"],
                    span: "第三段原文",
                    tStart: 55,
                    tEnd: 90,
                    status: .candidate,
                    pointType: "article_chapter"
                ),
            ],
            entities: [],
            quotes: [],
            openQuestions: [
                ExtractOpenQuestion(
                    id: "q-1",
                    text: "开放问题：不应刷入星图导读主列表",
                    span: "第四段原文",
                    tStart: 95,
                    tEnd: 110,
                    status: .candidate
                ),
            ]
        )

        let vpClaim = ListenViewpoint(
            id: "vp-c1",
            viewpointText: "导读要点一：不应作为主列表标题",
            span: "第一段原文",
            tStart: 10,
            tEnd: 30,
            sourceKind: "claim",
            sourcePointId: "c-article-1"
        )
        let vpMethodDup = ListenViewpoint(
            id: "vp-m1",
            viewpointText: "一、外在简单与秩序感",
            span: "第一段原文",
            tStart: 10,
            tEnd: 30,
            sourceKind: "method",
            sourcePointId: "m-chapter-1"
        )
        let vpMethod2 = ListenViewpoint(
            id: "vp-m2",
            viewpointText: "二、内核丰富与自我边界",
            span: "第三段原文",
            tStart: 55,
            tEnd: 90,
            sourceKind: "method",
            sourcePointId: "m-chapter-2"
        )
        let vpPlain = ListenViewpoint(
            id: "vp-c2",
            viewpointText: "普通观点：没有小节标题",
            span: "第二段原文",
            tStart: 35,
            tEnd: 50,
            sourceKind: "claim",
            sourcePointId: "c-plain-2"
        )
        let vpQuestion = ListenViewpoint(
            id: "vp-q1",
            viewpointText: "开放问题：不应刷入星图导读主列表",
            span: "第四段原文",
            tStart: 95,
            tEnd: 110,
            sourceKind: "open",
            sourcePointId: "q-1"
        )
        let index = PointListenIndex(
            workId: "xingtu-sec-1",
            packetId: "pkt-sec-1",
            transcriptHash: String(repeating: "a", count: 64),
            audioSHA256: String(repeating: "b", count: 64),
            timeline: "output.mp3.seconds",
            viewpoints: [vpClaim, vpMethodDup, vpPlain, vpMethod2, vpQuestion]
        )

        // With index: only section titles shown, deduplicated, original row identity preserved.
        let indexedGuide = PointListening.guideRows(packet: packet, index: index, isTextReading: true)
        XCTAssertEqual(indexedGuide.map(\.displayTitle), ["一、外在简单与秩序感", "二、内核丰富与自我边界"])
        XCTAssertEqual(indexedGuide.map(\.row), [vpClaim, vpMethod2])
        XCTAssertEqual(indexedGuide.first?.row.sourcePointId, "c-article-1")
        XCTAssertTrue(index.viewpoints.contains(indexedGuide[0].row))

        // Without index (read-only fallback): only section titles, no plain claims/questions.
        let fallbackGuide = PointListening.guideRows(packet: packet, index: nil, isTextReading: true)
        XCTAssertEqual(fallbackGuide.map(\.displayTitle), ["一、外在简单与秩序感", "二、内核丰富与自我边界"])
        XCTAssertEqual(fallbackGuide.map { $0.row.sourcePointId }, ["c-article-1", "m-chapter-2"])

        // Podcast keeps original viewpointText behavior and deduplicates duplicate landing timestamps
        // so listed rows match jumpableCount 1:1.
        let podcastGuide = PointListening.guideRows(packet: packet, index: index, isTextReading: false)
        XCTAssertEqual(podcastGuide.count, 4)
        XCTAssertEqual(
            podcastGuide.count,
            PointListening.jumpableCount(rows: podcastGuide.map(\.row), packet: packet) { _ in nil }
        )
        XCTAssertEqual(podcastGuide.first?.displayTitle, "导读要点一：不应作为主列表标题")
    }

    func testLibraryCatalogLoadFailureStatesAndListenNoteDefaults() {
        // Cold start failure: must not show "暂时没有未听完的内容".
        let coldFailure = LibraryShelf.emptyState(
            chip: .all,
            query: "",
            hasFinished: false,
            catalogLoadFailed: true
        )
        XCTAssertEqual(coldFailure.message, "暂时无法读取资料库")
        XCTAssertEqual(coldFailure.actionLabel, "重试")
        XCTAssertEqual(coldFailure.action, .retry)

        // Snapshot fallback notice when episodes exist.
        XCTAssertEqual(
            LibraryShelf.snapshotFallbackNotice(catalogLoadFailed: true, hasEpisodes: true),
            "暂时连不上资料库，当前显示的是上次读取的内容（下拉可重试）"
        )
        XCTAssertNil(LibraryShelf.snapshotFallbackNotice(catalogLoadFailed: true, hasEpisodes: false))
        XCTAssertNil(LibraryShelf.snapshotFallbackNotice(catalogLoadFailed: false, hasEpisodes: true))

        // Successful empty library keeps normal empty state.
        let normalEmpty = LibraryShelf.emptyState(
            chip: .all,
            query: "",
            hasFinished: false,
            catalogLoadFailed: false
        )
        XCTAssertEqual(normalEmpty.message, "资料库里还没有内容")

        // Text-reading ListenNote defaults.
        XCTAssertTrue(ListenNoteSection.defaultHideDownstream(isTextReading: true))
        XCTAssertFalse(ListenNoteSection.defaultHideDownstream(isTextReading: false))
        XCTAssertFalse(ListenNoteSection.showsLibraryRelateCard(isTextReading: true))
        XCTAssertTrue(ListenNoteSection.showsLibraryRelateCard(isTextReading: false))
    }

    func testTextReadingGuideRowsRejectNonChapterFallback() {
        let packet = ExtractionPacket(
            packetId: "pkt-zero-1",
            workId: "xingtu-zero-1",
            schemaId: .general,
            mode: .deep,
            status: .ready,
            createdAt: "2026-12-11T00:00:00Z",
            summaryLine: "摘要不是小节",
            transcriptHash: String(repeating: "b", count: 64),
            claims: [
                ExtractClaim(
                    id: "c-chapter",
                    text: "导读要点：不是小节标题",
                    span: "段一",
                    tStart: 1,
                    tEnd: 2,
                    status: .candidate,
                    attrs: ["chapter_id": "ch1", "chapter_title": "真正的小节"]
                ),
                ExtractClaim(
                    id: "c-plain",
                    text: "普通观点",
                    span: "段二",
                    tStart: 3,
                    tEnd: 4,
                    status: .candidate
                ),
            ],
            methods: [
                ExtractMethod(
                    id: "m-chapter",
                    title: "真正的小节",
                    params: ["chapter_id": "ch1"],
                    span: "段一",
                    tStart: 1,
                    tEnd: 2,
                    status: .candidate,
                    pointType: "article_chapter"
                ),
                ExtractMethod(
                    id: "m-plain",
                    title: "通用方法",
                    params: nil,
                    span: "段三",
                    tStart: 5,
                    tEnd: 6,
                    status: .candidate,
                    pointType: "method"
                ),
            ],
            entities: [],
            quotes: [],
            openQuestions: [
                ExtractOpenQuestion(
                    id: "q-1",
                    text: "开放问题",
                    span: "段四",
                    tStart: 7,
                    tEnd: 8,
                    status: .candidate
                ),
            ]
        )

        let vpPlain = ListenViewpoint(
            id: "vp-plain",
            viewpointText: "普通观点",
            span: "段二",
            tStart: 3,
            tEnd: 4,
            sourceKind: "claim",
            sourcePointId: "c-plain"
        )
        let vpQuestion = ListenViewpoint(
            id: "vp-q",
            viewpointText: "开放问题",
            span: "段四",
            tStart: 7,
            tEnd: 8,
            sourceKind: "open",
            sourcePointId: "q-1"
        )
        let vpChapter = ListenViewpoint(
            id: "vp-ch",
            viewpointText: "真正的小节",
            span: "段一",
            tStart: 1,
            tEnd: 2,
            sourceKind: "method",
            sourcePointId: "m-chapter"
        )
        let vpMethodPlain = ListenViewpoint(
            id: "vp-m-plain",
            viewpointText: "通用方法",
            span: "段三",
            tStart: 5,
            tEnd: 6,
            sourceKind: "method",
            sourcePointId: "m-plain"
        )

        let plainOnlyIndex = PointListenIndex(
            workId: "xingtu-zero-1",
            packetId: "pkt-zero-1",
            transcriptHash: String(repeating: "b", count: 64),
            audioSHA256: String(repeating: "c", count: 64),
            timeline: "output.mp3.seconds",
            viewpoints: [vpPlain, vpQuestion]
        )
        XCTAssertEqual(
            PointListening.guideRows(packet: packet, index: plainOnlyIndex, isTextReading: true).map(\.displayTitle),
            ["真正的小节"]
        )

        let mixedIndex = PointListenIndex(
            workId: "xingtu-zero-1",
            packetId: "pkt-zero-1",
            transcriptHash: String(repeating: "b", count: 64),
            audioSHA256: String(repeating: "c", count: 64),
            timeline: "output.mp3.seconds",
            viewpoints: [vpChapter, vpMethodPlain]
        )
        XCTAssertEqual(
            PointListening.guideRows(packet: packet, index: mixedIndex, isTextReading: true).map(\.displayTitle),
            ["真正的小节"]
        )
    }

    func testTextReadingUsesBenpianLabelsWhilePodcastKeepsBenji() {
        let packet = ExtractionPacket(
            packetId: "pkt-benji-1",
            workId: "xingtu-benji-1",
            schemaId: .general,
            mode: .deep,
            status: .ready,
            createdAt: "2026-12-11T00:00:00Z",
            summaryLine: "摘要",
            transcriptHash: String(repeating: "a", count: 64),
            claims: [
                ExtractClaim(
                    id: "c1",
                    text: "正文要点",
                    span: "一段正文",
                    tStart: 1,
                    tEnd: 5,
                    status: .candidate,
                    attrs: ["chapter_id": "ch1", "chapter_title": "一、第一章"]
                ),
            ],
            methods: [],
            entities: [],
            quotes: [],
            openQuestions: []
        )
        let row = ListenViewpoint(
            id: "vp-1",
            viewpointText: "一、第一章",
            span: "一段正文",
            tStart: 1,
            tEnd: 5,
            sourceKind: "claim",
            sourcePointId: "c1"
        )
        let mismatchIndex = PointListenIndex(
            workId: "xingtu-benji-1",
            packetId: "pkt-other",
            transcriptHash: String(repeating: "a", count: 64),
            audioSHA256: String(repeating: "b", count: 64),
            timeline: "output.mp3.seconds",
            viewpoints: [row]
        )

        XCTAssertEqual(
            PointListening.refusal(
                row: row, index: mismatchIndex, packet: packet,
                episodeID: "xingtu-benji-1", audioHash: nil, duration: 0,
                seekableLines: [], isTextReading: true
            ),
            "本篇暂不支持跳听"
        )
        XCTAssertEqual(
            PointListening.refusal(
                row: row, index: mismatchIndex, packet: packet,
                episodeID: "xingtu-benji-1", audioHash: nil, duration: 0,
                seekableLines: [], isTextReading: false
            ),
            "本集暂不支持跳听"
        )
        XCTAssertEqual(
            PointListening.localizedRefusalLabel(PointListening.rowNotJumpableLabel, isTextReading: true),
            "本条暂不支持跳听"
        )
        XCTAssertEqual(
            PointListening.localizedRefusalLabel(PointListening.noReadablePointsLabel, isTextReading: true),
            "暂不支持跳听"
        )

        XCTAssertEqual(
            GuideIndexBanner.message(index: .absent, episodeUnavailable: true, isTextReading: true),
            "本篇暂时无法播放，以下仅供阅读。"
        )
        XCTAssertEqual(
            GuideIndexBanner.message(index: .absent, episodeUnavailable: true, isTextReading: false),
            "本集暂时无法播放，以下仅供阅读。"
        )
        XCTAssertEqual(
            GuideIndexBanner.message(index: .decoded, laterVerificationFailed: true, isTextReading: true),
            "本篇暂时无法确认，暂不支持跳听"
        )
        XCTAssertEqual(
            GuideIndexBanner.message(index: .decoded, laterVerificationFailed: true, isTextReading: false),
            "本集暂时无法确认，暂不支持跳听"
        )

        XCTAssertEqual(Episode.UnavailableReason.audio.label(isTextReading: true), "本篇音频暂不可用")
        XCTAssertEqual(Episode.UnavailableReason.audio.label(isTextReading: false), "本集音频暂不可用")
        XCTAssertEqual(Episode.UnavailableReason.revision.label(isTextReading: true), "本篇版本暂时无法确认")
        XCTAssertEqual(Episode.UnavailableReason.revision.label(isTextReading: false), "本集版本暂时无法确认")
    }


    private func makeShelfEpisode(
        id: String,
        title: String,
        show: String? = nil
    ) -> Episode {
        Episode(
            id: id,
            title: title,
            show: show,
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 600,
            audioURL: URL(fileURLWithPath: "/tmp/\(id).mp3"),
            downloading: false
        )
    }

    func testJumpListUsesCurrentGroupsOnly() {
        let many = (0..<83).map { makeShelfEpisode(id: "p\($0)", title: "How I AI · \($0)", show: "How I AI") }
        let book = makeShelfEpisode(id: "b1", title: "书·饮食真相｜第25章")
        let x = makeShelfEpisode(id: "x", title: "星图·演变怎么读")
        let unknown = makeShelfEpisode(id: "u1", title: "未标来源随记")
        let all = many + [book, x, unknown]
        let order = LibraryShelf.baseSourceOrder(for: all)
        let groups = LibraryShelf.sourceGroups(for: all, baseOrder: order)
        let jumpTargets = LibraryShelf.jumpableSourceGroups(for: groups)
        XCTAssertEqual(jumpTargets.compactMap(\.header), ["播客", "书", "人生星图"])
        XCTAssertEqual(jumpTargets.map { $0.items.count }, [83, 1, 1])
        XCTAssertEqual(Set(jumpTargets.map(\.id)).count, 3)
        XCTAssertEqual(groups.last?.bucket, .unknown)
        XCTAssertNil(groups.last?.header)

        let one = LibraryShelf.sourceGroups(for: [x], baseOrder: order)
        XCTAssertTrue(one.compactMap(\.header).isEmpty)
        XCTAssertTrue(LibraryShelf.jumpableSourceGroups(for: one).isEmpty)

        let onePlusUnknown = LibraryShelf.sourceGroups(for: [x, unknown], baseOrder: order)
        XCTAssertTrue(LibraryShelf.jumpableSourceGroups(for: onePlusUnknown).isEmpty)

        let empty = LibraryShelf.sourceGroups(for: [], baseOrder: order)
        XCTAssertTrue(LibraryShelf.jumpableSourceGroups(for: empty).isEmpty)
    }

    func testSourceGroupsMultiSourceStableOrder() {
        let episodes = [
            makeShelfEpisode(id: "p1", title: "词元之外 · #011 测试", show: "词元之外"),
            makeShelfEpisode(id: "x1", title: "星图·外在简单、内核丰富", show: nil),
            makeShelfEpisode(id: "p2", title: "中女 Radio · 一期", show: "中女 Radio"),
            makeShelfEpisode(id: "x2", title: "星图·演变怎么读", show: "人生星图"),
        ]
        let groups = LibraryShelf.sourceGroups(for: episodes)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].header, "播客")
        XCTAssertEqual(groups[0].items.map(\.id), ["p1", "p2"])
        XCTAssertEqual(groups[1].header, "人生星图")
        XCTAssertEqual(groups[1].items.map(\.id), ["x1", "x2"])
    }

    func testSourceGroupsSingleSourceOmitsHeaders() {
        let podcasts = [
            makeShelfEpisode(id: "p1", title: "词元之外 · A", show: "词元之外"),
            makeShelfEpisode(id: "p2", title: "中女 Radio · B", show: "中女 Radio"),
        ]
        let podcastGroups = LibraryShelf.sourceGroups(for: podcasts)
        XCTAssertEqual(podcastGroups.count, 1)
        XCTAssertNil(podcastGroups[0].header)
        XCTAssertEqual(podcastGroups[0].items.map(\.id), ["p1", "p2"])

        let xingtu = [
            makeShelfEpisode(id: "x1", title: "星图·外在简单、内核丰富"),
            makeShelfEpisode(id: "x2", title: "星图·演变怎么读", show: "人生星图"),
        ]
        let xingtuGroups = LibraryShelf.sourceGroups(for: xingtu)
        XCTAssertEqual(xingtuGroups.count, 1)
        XCTAssertNil(xingtuGroups[0].header)
    }

    func testSourceGroupsOmitsEmptyBookAndArticleHeaders() {
        let episodes = [
            makeShelfEpisode(id: "p1", title: "词元之外 · A", show: "词元之外"),
            makeShelfEpisode(id: "x1", title: "星图·外在简单、内核丰富"),
        ]
        let headers = LibraryShelf.sourceGroups(for: episodes).compactMap(\.header)
        XCTAssertEqual(headers, ["播客", "人生星图"])
        XCTAssertFalse(headers.contains("书"))
        XCTAssertFalse(headers.contains("长文"))

        let withArticle = episodes + [
            makeShelfEpisode(id: "a1", title: "长文·如何阅读一本书"),
            makeShelfEpisode(id: "b1", title: "书·人生星图｜第1章"),
        ]
        let richHeaders = LibraryShelf.sourceGroups(for: withArticle).compactMap(\.header)
        XCTAssertEqual(Set(richHeaders), Set(["播客", "人生星图", "长文", "书"]))
    }

    func testSourceGroupsUnknownKeepsUntitledAndDoesNotForceBucket() {
        let mixed = [
            makeShelfEpisode(id: "p1", title: "词元之外 · A", show: "词元之外"),
            makeShelfEpisode(id: "u1", title: "没有分隔符的旧标题", show: nil),
            makeShelfEpisode(id: "x1", title: "星图·外在简单、内核丰富"),
            makeShelfEpisode(id: "u2", title: "另一条未知", show: "未分类"),
        ]
        let groups = LibraryShelf.sourceGroups(for: mixed)
        XCTAssertEqual(groups.map(\.header), ["播客", nil, "人生星图", nil])
        XCTAssertEqual(groups[1].bucket, .unknown)
        XCTAssertEqual(groups[1].items.map(\.id), ["u1"])
        XCTAssertEqual(groups[3].items.map(\.id), ["u2"])
        XCTAssertEqual(groups[1].id, "unknown.u1")
        XCTAssertEqual(groups[3].id, "unknown.u2")

        let singleKnownPlusUnknown = [
            makeShelfEpisode(id: "p1", title: "词元之外 · A", show: "词元之外"),
            makeShelfEpisode(id: "u1", title: "没有分隔符的旧标题", show: nil),
        ]
        let flat = LibraryShelf.sourceGroups(for: singleKnownPlusUnknown)
        XCTAssertEqual(flat.count, 1)
        XCTAssertNil(flat[0].header)
        XCTAssertEqual(flat[0].items.map(\.id), ["p1", "u1"])
    }

    func testSourceBucketAliasesAndShouldHideRowShow() {
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "星图·外在简单", explicitShow: nil), .xingtu)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "星图·外在简单", explicitShow: "星图"), .xingtu)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "纯标题", explicitShow: "人生星图"), .xingtu)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "长文·如何阅读一本书", explicitShow: nil), .article)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "书·第一章", explicitShow: nil), .book)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "词元之外 · #011", explicitShow: nil), .podcast)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "没有分隔符的旧标题", explicitShow: nil), .unknown)
        XCTAssertEqual(LibraryShelf.sourceBucket(title: "任意", explicitShow: "未分类"), .unknown)

        XCTAssertTrue(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "人生星图",
                sectionHeader: "人生星图",
                sectionBucket: .xingtu
            )
        )
        XCTAssertTrue(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "星图",
                sectionHeader: "人生星图",
                sectionBucket: .xingtu
            )
        )
        XCTAssertFalse(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "中女 Radio",
                sectionHeader: "播客",
                sectionBucket: .podcast
            )
        )
        XCTAssertFalse(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "人生星图",
                sectionHeader: nil,
                sectionBucket: nil
            )
        )
    }

    func testSourceGroupsDisappearWhenFilterLeavesOneSource() {
        let rows: [LibraryShelf.Row] = [
            LibraryShelf.Row(
                id: "p1", title: "词元之外 · A", showName: "词元之外",
                guests: [], finished: true, inProgress: false, unplayed: false,
                starred: false, lensIDs: []
            ),
            LibraryShelf.Row(
                id: "x1", title: "星图·外在简单、内核丰富", showName: "人生星图",
                guests: [], finished: true, inProgress: false, unplayed: false,
                starred: false, lensIDs: []
            ),
        ]
        let visibleIDs = Set(
            LibraryShelf.visible(rows, chip: .show("词元之外"), query: "").map(\.id)
        )
        let episodes = [
            makeShelfEpisode(id: "p1", title: "词元之外 · A", show: "词元之外"),
            makeShelfEpisode(id: "x1", title: "星图·外在简单、内核丰富"),
        ].filter { visibleIDs.contains($0.id) }
        let groups = LibraryShelf.sourceGroups(for: episodes)
        XCTAssertEqual(groups.count, 1)
        XCTAssertNil(groups[0].header)
        XCTAssertEqual(groups[0].items.map(\.id), ["p1"])
    }

    func testStableSourceOrderUsesFullLibraryAndDoesNotFlipAfterFinishingFirst() {
        let fullLibrary = [
            makeShelfEpisode(id: "x1", title: "星图·外在简单、内核丰富"),
            makeShelfEpisode(id: "p1", title: "How I AI · 第一期", show: "How I AI"),
            makeShelfEpisode(id: "x2", title: "星图·演变怎么读"),
            makeShelfEpisode(id: "p2", title: "The Every Podcast · 第二期", show: "The Every Podcast"),
        ]
        let baseOrder = LibraryShelf.baseSourceOrder(for: fullLibrary)
        XCTAssertEqual(baseOrder, [.podcast, .xingtu])
        let newestArticle = makeShelfEpisode(id: "a", title: "长文·来信")
        XCTAssertEqual(LibraryShelf.baseSourceOrder(for: [newestArticle] + fullLibrary), [.podcast, .xingtu, .article])

        // 新增星图、听完首条星图，播客都保持在前，两条播客不互换。
        let afterFinishFirst = [fullLibrary[1], fullLibrary[2], fullLibrary[3]]
        let groups = LibraryShelf.sourceGroups(for: afterFinishFirst, baseOrder: baseOrder)
        XCTAssertEqual(groups.map(\.header), ["播客", "人生星图"])
        XCTAssertEqual(groups[1].items.map(\.id), ["x2"])
        XCTAssertEqual(groups[0].items.map(\.id), ["p1", "p2"])

        // 再听完 x2 后，人生星图为空，空分区消失、退回平铺
        let podcastOnly = [fullLibrary[1], fullLibrary[3]]
        let flat = LibraryShelf.sourceGroups(for: podcastOnly, baseOrder: baseOrder)
        XCTAssertEqual(flat.count, 1)
        XCTAssertNil(flat[0].header)
        XCTAssertEqual(flat[0].items.map(\.id), ["p1", "p2"])
    }

    func testShowFilterHidesDuplicateShowWithoutExpandingToSingleSource() {
        XCTAssertTrue(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "How I AI",
                sectionHeader: nil,
                sectionBucket: nil,
                selectedFilter: .show("How I AI")
            )
        )
        // 单来源平铺（未选 .show）不能隐藏播客节目名
        XCTAssertFalse(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "How I AI",
                sectionHeader: nil,
                sectionBucket: nil,
                selectedFilter: .all
            )
        )
        XCTAssertFalse(
            LibraryShelf.shouldHideRowShow(
                cleanedShow: "How I AI",
                sectionHeader: "播客",
                sectionBucket: .podcast,
                selectedFilter: .all
            )
        )
    }

    func testRowMetaPlaybackPausedAndMixedListFinishedSemantics() {
        // 听过但暂停：不用红色「在听」，只用辅助墨色显示剩余时间
        let paused = LibraryShelf.rowMetaDisplay(
            unavailableLabel: nil,
            downloading: false,
            isPlaying: false,
            isInProgress: true,
            isFinished: false,
            chip: .all,
            query: "",
            remainingLabel: "还剩 2 分钟",
            durationLabel: "10 分钟",
            badge: "7要点",
            pendingStatusLabel: nil
        )
        XCTAssertNil(paused.primaryEmphasized)
        XCTAssertEqual(paused.segments, ["还剩 2 分钟", "7 要点"])

        // 真正正在播放：才用强调色「播放中」
        let playing = LibraryShelf.rowMetaDisplay(
            unavailableLabel: nil,
            downloading: false,
            isPlaying: true,
            isInProgress: true,
            isFinished: false,
            chip: .all,
            query: "",
            remainingLabel: "还剩 2 分钟",
            durationLabel: "10 分钟",
            badge: "7要点",
            pendingStatusLabel: nil
        )
        XCTAssertEqual(playing.primaryEmphasized, "播放中 · 还剩 2 分钟")
        XCTAssertEqual(playing.segments, ["播放中 · 还剩 2 分钟", "7 要点"])

        // 混合列表（搜索 / 星标 / 节目 / 主题）里已听完补「已听完」（非强调色）
        for (chip, query) in [
            (LibraryShelf.Chip.all, "Gemini"),
            (LibraryShelf.Chip.starred, ""),
            (LibraryShelf.Chip.show("How I AI"), ""),
            (LibraryShelf.Chip.lens(id: "ai", label: "AI"), ""),
        ] {
            let finishedInMixed = LibraryShelf.rowMetaDisplay(
                unavailableLabel: nil,
                downloading: false,
                isPlaying: false,
                isInProgress: false,
                isFinished: true,
                chip: chip,
                query: query,
                remainingLabel: nil,
                durationLabel: "37 分钟",
                badge: "14要点",
                pendingStatusLabel: nil
            )
            XCTAssertNil(finishedInMixed.primaryEmphasized)
            XCTAssertEqual(finishedInMixed.segments, ["已听完", "37 分钟", "14 要点"])
        }

        // 混合列表里已听完后复听暂停：保留「已听完」与复听剩余时间，不退回总时长
        let replayingPaused = LibraryShelf.rowMetaDisplay(
            unavailableLabel: nil,
            downloading: false,
            isPlaying: false,
            isInProgress: false,
            isFinished: true,
            chip: .starred,
            query: "",
            remainingLabel: "还剩 18 分钟",
            durationLabel: "37 分钟",
            badge: "14要点",
            pendingStatusLabel: nil
        )
        XCTAssertNil(replayingPaused.primaryEmphasized)
        XCTAssertEqual(replayingPaused.segments, ["已听完", "还剩 18 分钟", "14 要点"])

        // 默认未听完和已听页不重复「已听完」
        XCTAssertFalse(LibraryShelf.showsFinishedLabel(chip: .all, query: "", finished: true))
        XCTAssertFalse(LibraryShelf.showsFinishedLabel(chip: .finished, query: "", finished: true))
        XCTAssertFalse(LibraryShelf.showsFinishedLabel(chip: .finished, query: "Gemini", finished: true))
    }

    func testPlaceholderArtworkLabelsUseExplicitPodcastShowAndXingtuTitle() {
        let every = ArtworkImage.placeholderLabels(
            from: "Jason Fried 谈 SaaS 会不会被冲掉",
            explicitShow: "The Every Podcast"
        )
        XCTAssertEqual(every.initial, "T")
        XCTAssertEqual(every.subLabel, "The Every Podcast")

        let physical = ArtworkImage.placeholderLabels(
            from: "Physical AI · 第017期 · 小鹏人形一月当展厅导览",
            explicitShow: "Researcher's Guide to Physical AI"
        )
        XCTAssertEqual(physical.initial, "R")
        XCTAssertEqual(physical.subLabel, "Researcher's Guide to Physical AI")

        let xingtu = ArtworkImage.placeholderLabels(
            from: "星图·外在简单、内核丰富",
            explicitShow: "人生星图"
        )
        XCTAssertEqual(xingtu.initial, "外")
        XCTAssertEqual(xingtu.subLabel, "人生星图")
    }

    @MainActor
    func testStarBannerAvoidsInternalJargonAndKeepsExistingPointsQuiet() async throws {
        let legacyMissingKey = ExtractStarBanner(
            episodeID: "ep-1",
            text: ExtractDisplay.missingLiveKeySummary
        )
        XCTAssertEqual(legacyMissingKey.displayText, "已星标，暂时无法生成要点")
        XCTAssertFalse(legacyMissingKey.displayText.contains("深抽"))

        let legacyNoTranscript = ExtractStarBanner(
            episodeID: "ep-1",
            text: "无译稿，无法深抽。请先完成听译。"
        )
        XCTAssertEqual(legacyNoTranscript.displayText, "已星标，暂时无法生成要点")

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("astra-star-banner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let epWithPointsDir = tmp.appendingPathComponent("with-points", isDirectory: true)
        try FileManager.default.createDirectory(at: epWithPointsDir, withIntermediateDirectories: true)
        let audioWithPoints = epWithPointsDir.appendingPathComponent("audio.mp3")
        try Data("mp3".utf8).write(to: audioWithPoints)

        let readyPacket = ExtractionPacket(
            packetId: "pkt-ready",
            workId: "pod-with-points",
            schemaId: .general,
            mode: .deep,
            status: .ready,
            createdAt: "2026-12-12T00:00:00Z",
            summaryLine: "已有要点",
            claims: [ExtractClaim(id: "c1", text: "要点一", tStart: 1, tEnd: 5, status: .candidate)],
            methods: [], entities: [], quotes: [], openQuestions: []
        )
        try JSONEncoder().encode(readyPacket).write(to: epWithPointsDir.appendingPathComponent("extract.json"))

        let epWithPoints = Episode(
            id: "pod-with-points",
            title: "How I AI · 已有要点的播客",
            show: "How I AI",
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 1800,
            audioURL: audioWithPoints,
            downloading: false,
            mediaRevision: String(repeating: "a", count: 64),
            revisionFiles: ["extract.json"]
        )

        let store = ExtractStore(supportRoot: tmp)
        store.unstar(episode: epWithPoints)
        store.load(episode: epWithPoints)
        store.star(episode: epWithPoints)
        try? await Task.sleep(nanoseconds: 80_000_000)

        // 已有可用要点时：星标成功、保留已有要点、不弹失败 banner
        XCTAssertTrue(store.isStarred(epWithPoints.id))
        XCTAssertEqual(store.packet(for: epWithPoints.mediaKey)?.packetId, "pkt-ready")
        XCTAssertNil(store.banner)
        store.unstar(episode: epWithPoints)

        // 确实没有可用要点且无译稿时：星标成功，并给出不含「深抽」的消费者说明
        let epWithoutPoints = Episode(
            id: "pod-no-points",
            title: "How I AI · 暂无要点和译稿",
            show: "How I AI",
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 1800,
            audioURL: tmp.appendingPathComponent("no-points.mp3"),
            downloading: false,
            mediaRevision: String(repeating: "b", count: 64),
            revisionFiles: []
        )
        store.unstar(episode: epWithoutPoints)
        store.star(episode: epWithoutPoints)
        XCTAssertTrue(store.isStarred(epWithoutPoints.id))
        XCTAssertEqual(store.banner?.displayText, "已星标，暂时无法生成要点")
        store.unstar(episode: epWithoutPoints)
        XCTAssertNil(store.banner)

        // 持久化写入失败时：不能假装星标成功，必须给出诚实保存失败提示
        let failingStore = ExtractStore(
            supportRoot: tmp,
            starDataWriter: { _, _ in false },
            starDataReader: { _ in nil }
        )
        failingStore.star(episode: epWithoutPoints)
        XCTAssertFalse(failingStore.isStarred(epWithoutPoints.id))
        XCTAssertEqual(failingStore.banner?.episodeID, epWithoutPoints.id)
        XCTAssertEqual(failingStore.banner?.displayText, ExtractStarBanner.starSaveFailed)

        // 无 point-listen.json 的老播客有 ready deep 要点时，列表角标不无故消失；
        // 且内容未变化时反复 reloadAll 不改变 badgeSource。
        let legacyBadge = await PlayerReading.listBadge(for: epWithPoints, packet: readyPacket)
        XCTAssertEqual(legacyBadge, "1 要点")
        let sourceBefore = store.badgeSource(for: epWithPoints)
        store.reloadAll(episodes: [epWithPoints])
        store.load(episode: epWithPoints)
        XCTAssertEqual(store.badgeSource(for: epWithPoints), sourceBefore)
    }

}

extension WarmPaperDisplayTests {
    @MainActor
    func testNarrowAccessibilityRowFitsMultiHourClockAboveFullBody() {
        func measure<V: View>(_ view: V, width: CGFloat) -> CGSize {
            let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, .accessibility3))
            return host.sizeThatFits(in: CGSize(width: width, height: 2000))
        }
        let width: CGFloat = 270
        let seconds = 12 * 3600.0 + 34 * 60 + 56
        let label = listenClock(seconds)
        XCTAssertEqual(label, "12:34:56")
        let time = measure(Text(label).font(WarmPaperFont.timecode()).fixedSize(), width: width)
        let body = Text("窄屏大字下，跨小时的时码和这段正文都应当完整显示。")
            .font(.callout).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
        let content = measure(body, width: width)
        let row = measure(WarmPaperTimedRow(seconds: seconds, timeLabel: label, hasHours: true) {
            body
        }, width: width)
        XCTAssertLessThanOrEqual(time.width, width)
        XCTAssertLessThanOrEqual(row.width, width)
        XCTAssertGreaterThanOrEqual(row.height, time.height + content.height + 4 - 1)
        XCTAssertGreaterThanOrEqual(row.height, 44)
    }
}
