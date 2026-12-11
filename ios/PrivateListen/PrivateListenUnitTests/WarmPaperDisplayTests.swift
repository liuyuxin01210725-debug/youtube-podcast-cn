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

        // Podcast keeps original viewpointText behavior.
        let podcastGuide = PointListening.guideRows(packet: packet, index: index, isTextReading: false)
        XCTAssertEqual(podcastGuide.count, 5)
        XCTAssertEqual(podcastGuide.first?.displayTitle, "导读要点一：不应作为主列表标题")
    }

    func testLibraryCatalogLoadFailureStatesAndListenNoteDefaults() {
        // Cold start failure: must not show "当前没有未听完的节目".
        let coldFailure = LibraryShelf.emptyState(
            chip: .all,
            query: "",
            hasFinished: false,
            catalogLoadFailed: true
        )
        XCTAssertEqual(coldFailure.message, "资料库暂时连不上")
        XCTAssertEqual(coldFailure.detail, "下拉可以重试，或查看「本机库说明」")
        XCTAssertNil(coldFailure.action)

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
        XCTAssertEqual(normalEmpty.message, "当前没有未听完的节目")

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
            "尚无可用点段索引"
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

    func testShouldHideArtworkSubLabelOnlyInsideMatchingSection() {
        // 人生星图分区内隐藏星图封面的「人生星图」小字
        XCTAssertTrue(
            LibraryShelf.shouldHideArtworkSubLabel(
                title: "星图·外在简单、内核丰富",
                sectionHeader: "人生星图",
                sectionBucket: .xingtu
            )
        )
        // 长文、书分区同理隐藏同名来源小字
        XCTAssertTrue(
            LibraryShelf.shouldHideArtworkSubLabel(
                title: "长文·如何阅读一本书",
                sectionHeader: "长文",
                sectionBucket: .article
            )
        )
        XCTAssertTrue(
            LibraryShelf.shouldHideArtworkSubLabel(
                title: "书·第一章",
                sectionHeader: "书",
                sectionBucket: .book
            )
        )
        // 播客分区内保留播客节目标识（如 How I AI / 声间）
        XCTAssertFalse(
            LibraryShelf.shouldHideArtworkSubLabel(
                title: "How I AI · Gemini 4 Neon",
                sectionHeader: "播客",
                sectionBucket: .podcast
            )
        )
        XCTAssertFalse(
            LibraryShelf.shouldHideArtworkSubLabel(
                title: "Jason Fried 谈 SaaS 会不会被冲掉",
                sectionHeader: "播客",
                sectionBucket: .podcast
            )
        )
        // 未分区（单来源或筛选收窄）时保留封面小字
        XCTAssertFalse(
            LibraryShelf.shouldHideArtworkSubLabel(
                title: "星图·外在简单、内核丰富",
                sectionHeader: nil,
                sectionBucket: nil
            )
        )
    }

}
