import CryptoKit
import Foundation
import XCTest
@testable import PrivateListen

final class ListenPicksAndStatusTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeAudioEpisode(
        id: String = "ep-180",
        duration: Double = 180,
        audioKind: String? = "tts",
        mediaRevision: String? = nil,
        revisionFiles: Set<String>? = nil,
        pending: PendingTranscriptReference? = nil,
        unavailable: Episode.UnavailableReason? = nil,
        hasChineseRenderSidecar: Bool = true
    ) throws -> (Episode, URL, String) {
        let dir = try makeTempDir()
        let audioURL = dir.appendingPathComponent("output.mp3")
        let bytes = Data("synthetic-audio-payload-\(id)".utf8)
        try bytes.write(to: audioURL)
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let ep = Episode(
            id: id,
            title: "测试节目",
            show: "测试",
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_764_000_000),
            durationSec: duration,
            audioURL: audioURL,
            downloading: false,
            artworkFile: nil,
            artworkKind: nil,
            pendingTranscript: pending,
            mediaRevision: mediaRevision,
            revisionFiles: revisionFiles,
            unavailableReason: unavailable,
            audioKind: audioKind,
            hasChineseRenderSidecar: hasChineseRenderSidecar
        )
        return (ep, dir, sha)
    }

    private func makePacket(
        workId: String = "ep-180",
        packetId: String = "pkt-1",
        transcriptHash: String = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        mode: ExtractMode = .deep,
        status: PacketStatus = .ready,
        claims: [ExtractClaim] = [],
        methods: [ExtractMethod] = [],
        quotes: [ExtractQuote] = [],
        openQuestions: [ExtractOpenQuestion] = []
    ) -> ExtractionPacket {
        ExtractionPacket(
            packetId: packetId,
            workId: workId,
            schemaId: .general,
            mode: mode,
            status: status,
            createdAt: "2026-11-26T00:00:00Z",
            summaryLine: "摘要",
            transcriptHash: transcriptHash,
            costUnits: nil,
            failureReason: nil,
            degradedFrom: nil,
            claims: claims,
            methods: methods,
            entities: [],
            quotes: quotes,
            openQuestions: openQuestions,
            roster: nil,
            actions: nil,
            secondarySchemas: nil,
            pendingConfirmCount: nil
        )
    }

    private func makeFivePicksFixture(audioHash: String) -> (PointListenIndex, ExtractionPacket) {
        let claims = [
            ExtractClaim(id: "claim-A", text: "A", stance: nil, span: "这是足够长度的译稿原文依据片段A", tStart: 10, tEnd: 22, confidence: 0.85, status: .candidate, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
            ExtractClaim(id: "claim-B", text: "B", stance: nil, span: "这是足够长度的译稿原文依据片段B", tStart: 18, tEnd: 30, confidence: 0.85, status: .candidate, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
            ExtractClaim(id: "claim-C", text: "C", stance: nil, span: "这是足够长度的译稿原文依据片段C", tStart: 40, tEnd: 55, confidence: 0.85, status: .candidate, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
            ExtractClaim(id: "claim-D", text: "D", stance: nil, span: "这是足够长度的译稿原文依据片段D", tStart: 95, tEnd: 110, confidence: 0.85, status: .candidate, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
            ExtractClaim(id: "claim-E", text: "E", stance: nil, span: "这是足够长度的译稿原文依据片段E", tStart: 130, tEnd: 140, confidence: 0.85, status: .confirmed, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
        ]
        let viewpoints = [
            ListenViewpoint(id: "A", viewpointText: "合成观点 A 超过八个汉字的完整标题", span: "这是足够长度的译稿原文依据片段A", tStart: 10, tEnd: 22, indexInclude: true, sourceKind: "claim", sourcePointId: "claim-A"),
            ListenViewpoint(id: "B", viewpointText: "合成观点 B 超过八个汉字的完整标题", span: "这是足够长度的译稿原文依据片段B", tStart: 18, tEnd: 30, indexInclude: true, sourceKind: "claim", sourcePointId: "claim-B"),
            ListenViewpoint(id: "C", viewpointText: "合成观点 C 超过八个汉字的完整标题", span: "这是足够长度的译稿原文依据片段C", tStart: 40, tEnd: 55, indexInclude: true, sourceKind: "claim", sourcePointId: "claim-C"),
            ListenViewpoint(id: "D", viewpointText: "合成观点 D 超过八个汉字的完整标题", span: "这是足够长度的译稿原文依据片段D", tStart: 95, tEnd: 110, indexInclude: true, sourceKind: "claim", sourcePointId: "claim-D"),
            ListenViewpoint(id: "E", viewpointText: "合成观点 E 超过八个汉字的完整标题", span: "这是足够长度的译稿原文依据片段E", tStart: 130, tEnd: 140, indexInclude: true, sourceKind: "claim", sourcePointId: "claim-E"),
        ]
        let packet = makePacket(claims: claims)
        let index = PointListenIndex(
            workId: "ep-180",
            packetId: "pkt-1",
            transcriptHash: packet.transcriptHash!,
            audioSHA256: audioHash,
            outputVersion: "1",
            timeline: "output.mp3.seconds",
            viewpoints: viewpoints
        )
        return (index, packet)
    }

    private static let pickLines: [PlayerReading.Line] = [
        sentence("A", "这是足够长度的译稿原文依据片段A。", 10, 22),
        sentence("B", "这是足够长度的译稿原文依据片段B。", 18, 30),
        sentence("C", "这是足够长度的译稿原文依据片段C。", 40, 55),
        sentence("D", "这是足够长度的译稿原文依据片段D。", 95, 110),
        sentence("E", "这是足够长度的译稿原文依据片段E。", 130, 140),
    ]

    private static func sentence(_ id: String, _ text: String, _ start: Double, _ end: Double) -> PlayerReading.Line {
        PlayerReading.Line(id: id, displayText: text, originalText: nil, start: start, end: end, isSeekable: true)
    }

    func testSelectsDeterministicACEAndUsesAnchorSpanWording() throws {
        let (ep, _, sha) = try makeAudioEpisode()
        let (index, packet) = makeFivePicksFixture(audioHash: sha)
        let picks = ListenPicks.select(
            nodes: index.viewpoints,
            index: index,
            packet: packet,
            episode: ep,
            audioHash: sha,
            duration: 180,
            seekableLines: Self.pickLines
        )
        XCTAssertEqual(picks.map(\.id), ["A", "C", "E"])
        XCTAssertEqual(picks[0].anchorSpanLabel, "依据片段约 12 秒")
        XCTAssertEqual(picks[1].anchorSpanLabel, "依据片段约 15 秒")
        XCTAssertEqual(picks[2].anchorSpanLabel, "依据片段约 10 秒")
        XCTAssertEqual(picks[0].reason, "核心观点 · 有译稿依据")
        XCTAssertEqual(picks[2].reason, "已确认观点 · 有译稿依据")
        for pick in picks {
            XCTAssertFalse(pick.reason.contains("AI"))
            XCTAssertFalse(pick.reason.contains("语义"))
        }
    }

    func testRefusesInvalidTimelinesHashesAndPendingEpisodes() throws {
        let (ep, _, sha) = try makeAudioEpisode()
        let (index, packet) = makeFivePicksFixture(audioHash: sha)

        // 1) 假时间轴
        var fakeAxis = index
        fakeAxis.timeline = "source.start_ms"
        XCTAssertTrue(ListenPicks.select(nodes: fakeAxis.viewpoints, index: fakeAxis, packet: packet, episode: ep, audioHash: sha, duration: 180, seekableLines: Self.pickLines).isEmpty)

        // 2) 音频哈希错配
        XCTAssertTrue(ListenPicks.select(nodes: index.viewpoints, index: index, packet: packet, episode: ep, audioHash: String(repeating: "0", count: 64), duration: 180, seekableLines: Self.pickLines).isEmpty)

        // 3) 仅 1 条有效候选时不凑数
        let singleIndex = PointListenIndex(
            workId: index.workId, packetId: index.packetId, transcriptHash: index.transcriptHash,
            audioSHA256: sha, outputVersion: "1", timeline: "output.mp3.seconds",
            viewpoints: [index.viewpoints[0]]
        )
        XCTAssertTrue(ListenPicks.select(nodes: singleIndex.viewpoints, index: singleIndex, packet: packet, episode: ep, audioHash: sha, duration: 180, seekableLines: Self.pickLines).isEmpty)

        // 4) 待核听样强行塞入也不产出精选
        let (pendingEp, _, _) = try makeAudioEpisode(pending: .package(id: "ep-180", duration: 180, count: 3))
        XCTAssertTrue(ListenPicks.select(nodes: index.viewpoints, index: index, packet: packet, episode: pendingEp, audioHash: sha, duration: 180, seekableLines: Self.pickLines).isEmpty)
    }

    func testOnlySentenceBoundRowsWithValidSlotsBecomePicks() throws {
        let (ep, _, sha) = try makeAudioEpisode()
        let (index, packet) = makeFivePicksFixture(audioHash: sha)
        let neighbor = try XCTUnwrap(index.viewpoints.last)
        let neighborClaim = try XCTUnwrap(packet.claims.last)
        let ambiguousClaim = ExtractClaim(id: "shared-1", text: "c", stance: nil, span: nil, tStart: 10, tEnd: 20, confidence: 0.9, status: .confirmed, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil)
        let ambiguousMethod = ExtractMethod(id: "shared-1", title: "m", steps: nil, params: nil, cautions: nil, span: nil, tStart: 10, tEnd: 20, confidence: 0.9, status: .confirmed, defaultAction: nil, pointType: nil, lowConfidence: nil, uiPrimaryLabel: nil, disclaimer: nil)
        let discardedClaim = ExtractClaim(id: "disc-1", text: "d", stance: nil, span: "足够长的译稿原文依据片段", tStart: 30, tEnd: 40, confidence: 0.9, status: .discarded, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil)
        let lowClaim = ExtractClaim(id: "low-1", text: "l", stance: nil, span: "足够长的译稿原文依据片段", tStart: 50, tEnd: 60, confidence: 0.4, status: .candidate, defaultAction: nil, pointType: nil, lowConfidence: true, attrs: nil)
        let methodOnly = ExtractMethod(id: "m-only", title: "m", steps: nil, params: nil, cautions: nil, span: nil, tStart: 70, tEnd: 80, confidence: 0.9, status: .candidate, defaultAction: nil, pointType: nil, lowConfidence: nil, uiPrimaryLabel: nil, disclaimer: nil)

        let slotPacket = makePacket(claims: [ambiguousClaim, discardedClaim, lowClaim, neighborClaim],
                                    methods: [ambiguousMethod, methodOnly])
        let lines = [
            Self.sentence("v1", "这是争议依据。", 10, 20),
            Self.sentence("v2", "演示一个方法。", 70, 80),
            Self.sentence("v3", "这里使用同名。", 90, 100),
            Self.sentence("v4", "这是足够长的译稿原文依据片段。", 30, 40),
            Self.sentence("v5", "这是足够长的译稿原文依据片段。", 50, 60),
        ] + Self.pickLines
        let rows = [
            ListenViewpoint(id: "v1", viewpointText: "足够长的测试观点标题一二三四", span: "争议", tStart: 10, tEnd: 20, sourcePointId: "shared-1"),
            ListenViewpoint(id: "v2", viewpointText: "足够长的测试观点标题一二三四", span: "方法", tStart: 70, tEnd: 80, sourceKind: "claim", sourcePointId: "m-only"),
            ListenViewpoint(id: "v3", viewpointText: "足够长的测试观点标题一二三四", span: "同名", tStart: 90, tEnd: 100, sourceKind: "entity", sourcePointId: "shared-1"),
            ListenViewpoint(id: "v4", viewpointText: "足够长的测试观点标题一二三四", span: "足够长的译稿原文依据片段", tStart: 30, tEnd: 40, sourceKind: "claim", sourcePointId: "disc-1"),
            ListenViewpoint(id: "v5", viewpointText: "足够长的测试观点标题一二三四", span: "足够长的译稿原文依据片段", tStart: 50, tEnd: 60, sourceKind: "claim", sourcePointId: "low-1"),
        ]
        func picks(_ row: ListenViewpoint, packet: ExtractionPacket) -> [String] {
            var pair = index
            pair.viewpoints = [row, neighbor]
            for candidate in pair.viewpoints {
                XCTAssertNil(PointListening.refusal(
                    row: candidate, index: pair, packet: packet, episodeID: ep.id,
                    audioHash: sha, duration: 180, seekableLines: lines
                ), candidate.id)
            }
            return ListenPicks.select(nodes: pair.viewpoints, index: pair, packet: packet, episode: ep,
                                      audioHash: sha, duration: 180, seekableLines: lines).map(\.id)
        }
        for (row, validKind) in zip(rows.prefix(3), ["claim", "method", "claim"]) {
            var valid = row
            valid.sourceKind = validKind
            XCTAssertEqual(picks(valid, packet: slotPacket), [row.id, neighbor.id])
            XCTAssertTrue(picks(row, packet: slotPacket).isEmpty, row.id)
        }
        var validPacket = slotPacket
        validPacket.claims[1].status = .candidate
        validPacket.claims[2].lowConfidence = false
        for row in rows.suffix(2) {
            XCTAssertEqual(picks(row, packet: validPacket), [row.id, neighbor.id])
            XCTAssertTrue(picks(row, packet: slotPacket).isEmpty, row.id)
        }
    }

    func testSubSecondFixtureIsRejectedByMinDuration() throws {
        // P2 #5: 0.5s 锚点夹具不得产出精选
        let (ep, _, sha) = try makeAudioEpisode(id: "point-listen-isolated", duration: 60)
        let claims = [
            ExtractClaim(id: "c1", text: "观点一超过八个字测试", stance: nil, span: "足够长的译稿依据片段一", tStart: 5.0, tEnd: 5.5, confidence: 0.9, status: .confirmed, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
            ExtractClaim(id: "c2", text: "观点二超过八个字测试", stance: nil, span: "足够长的译稿依据片段二", tStart: 25.0, tEnd: 25.5, confidence: 0.9, status: .confirmed, defaultAction: nil, pointType: nil, lowConfidence: nil, attrs: nil),
        ]
        let nodes = [
            ListenViewpoint(id: "v1", viewpointText: "观点一超过八个字测试", span: "足够长的译稿依据片段一", tStart: 5.0, tEnd: 5.5, indexInclude: true, sourceKind: "claim", sourcePointId: "c1"),
            ListenViewpoint(id: "v2", viewpointText: "观点二超过八个字测试", span: "足够长的译稿依据片段二", tStart: 25.0, tEnd: 25.5, indexInclude: true, sourceKind: "claim", sourcePointId: "c2"),
        ]
        let packet = makePacket(workId: "point-listen-isolated", claims: claims)
        let neighbor = ListenViewpoint(id: "neighbor", viewpointText: "足够长的可靠邻行观点可以进入精选", span: "这是足够长的邻行译稿依据", tStart: 40, tEnd: 42)
        let lines = [
            Self.sentence("v1", "足够长的译稿依据片段一", 5, 5.5),
            Self.sentence("v2", "足够长的译稿依据片段二", 25, 25.5),
            Self.sentence("neighbor", "这是足够长的邻行译稿依据。", 40, 42),
        ]
        let index = PointListenIndex(workId: "point-listen-isolated", packetId: "pkt-1", transcriptHash: packet.transcriptHash!, audioSHA256: sha, outputVersion: "1", timeline: "output.mp3.seconds", viewpoints: nodes + [neighbor])
        for row in index.viewpoints {
            XCTAssertNil(PointListening.refusal(
                row: row, index: index, packet: packet, episodeID: ep.id,
                audioHash: sha, duration: 60, seekableLines: lines
            ), row.id)
        }
        XCTAssertTrue(ListenPicks.select(nodes: index.viewpoints, index: index, packet: packet, episode: ep,
                                         audioHash: sha, duration: 60, seekableLines: lines).isEmpty)
    }

    func testEpisodeContentStatusConservativeMatrixAndChipCap() throws {
        // 中文成片（tts 或完整 revision 或老集侧车），人审恒为 pending
        let (masterEp, _, _) = try makeAudioEpisode(audioKind: "tts", hasChineseRenderSidecar: true)
        let masterStatus = EpisodeContentStatus.resolve(episode: masterEp)
        XCTAssertEqual(masterStatus.kind, .chineseMaster)
        XCTAssertEqual(masterStatus.humanReview, .pending)
        XCTAssertEqual(masterStatus.reviewLabel, "尚未人工核对")
        XCTAssertNil(masterStatus.listBadgeLabel)

        // 仅有 output.mp3（缺侧车、缺 mediaRevision、缺 audioKind）-> 保守来源未确认
        let (bareEp, _, _) = try makeAudioEpisode(audioKind: nil, hasChineseRenderSidecar: false)
        let bareStatus = EpisodeContentStatus.resolve(episode: bareEp)
        XCTAssertEqual(bareStatus.kind, .unverifiedAudio)
        XCTAssertEqual(bareStatus.primaryLabel, "来源未确认")
        XCTAssertEqual(bareStatus.listBadgeLabel, "来源未确认")

        // 试听稿
        let (pendingEp, _, _) = try makeAudioEpisode(audioKind: "original_audio", pending: .package(id: "ep-180", duration: 180, count: 2), hasChineseRenderSidecar: false)
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: pendingEp).kind, .pendingSample)
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: pendingEp).listBadgeLabel, "试听稿")

        // 不可用音频
        let (unavailEp, _, _) = try makeAudioEpisode(unavailable: .audio)
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: unavailEp).kind, .unavailableAudio)

        // 列表元数据只在存在待转写/例外状态时附加，不挤占已有要点徽章
        let withPending = LibraryShelf.rowMetaDisplay(
            unavailableLabel: nil,
            downloading: false,
            isPlaying: false,
            isInProgress: false,
            isFinished: false,
            chip: .all,
            query: "",
            remainingLabel: nil,
            durationLabel: "10 分钟",
            badge: "2 要点",
            pendingStatusLabel: EpisodeContentStatus.resolve(episode: pendingEp).listBadgeLabel
        )
        XCTAssertEqual(withPending.segments, ["10 分钟", "2 要点", "试听稿"])

        let masterRow = LibraryShelf.rowMetaDisplay(
            unavailableLabel: nil,
            downloading: false,
            isPlaying: false,
            isInProgress: false,
            isFinished: false,
            chip: .all,
            query: "",
            remainingLabel: nil,
            durationLabel: "10 分钟",
            badge: "2 要点",
            pendingStatusLabel: masterStatus.listBadgeLabel
        )
        XCTAssertEqual(masterRow.segments, ["10 分钟", "2 要点"])
    }

    func testSegmentPlaybackTrackerAndFollowStateDoNotHijackOrDeadlock() {
        let nodes = [
            ListenViewpoint(id: "A", viewpointText: "A", span: nil, tStart: 10, tEnd: 20, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "B", viewpointText: "B", span: nil, tStart: 18, tEnd: 30, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "C", viewpointText: "C", span: nil, tStart: 40, tEnd: 55, indexInclude: true, sourceKind: nil, sourcePointId: nil),
        ]

        // 片头未入首段 -> nil
        XCTAssertNil(SegmentPlaybackTracker.activeNodeID(at: 5, in: nodes, duration: 180))
        // 精确命中 A
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 12, in: nodes, duration: 180), "A")
        // 重叠区优先新段 B
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 19, in: nodes, duration: 180), "B")
        // 间隙保持最近经过段 B
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 35, in: nodes, duration: 180), "B")
        // 外层门禁关闭
        XCTAssertNil(SegmentPlaybackTracker.activeNodeID(at: 12, in: nodes, duration: 180, isCurrentEpisode: false, isAudioCurrent: true, isPendingTranscript: false, isUnavailable: false))
        XCTAssertNil(SegmentPlaybackTracker.activeNodeID(at: 12, in: nodes, duration: 180, isCurrentEpisode: true, isAudioCurrent: false, isPendingTranscript: false, isUnavailable: false))

        // 防抢滚与同段回滚闭环
        var state = SegmentScrollFollowState()
        XCTAssertTrue(state.shouldAutoScroll(to: "A"))
        state.markAutoScrolled("A")
        XCTAssertFalse(state.shouldAutoScroll(to: "A"))

        state.userDidScroll()
        XCTAssertFalse(state.isFollowing)
        XCTAssertFalse(state.shouldAutoScroll(to: "B"))
        XCTAssertTrue(state.showsBackToCurrentButton(activeID: "A"))
        XCTAssertFalse(state.showsBackToCurrentButton(activeID: nil))

        // returnToCurrent 必须清 lastAutoScrolledID，保证同段也能回滚
        state.returnToCurrent()
        XCTAssertTrue(state.isFollowing)
        XCTAssertNil(state.lastAutoScrolledID)
        XCTAssertTrue(state.shouldAutoScroll(to: "A"))
    }
}
