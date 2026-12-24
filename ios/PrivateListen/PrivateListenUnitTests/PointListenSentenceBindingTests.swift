import Combine
import XCTest
@testable import PrivateListen

final class PointListenSentenceBindingTests: XCTestCase {
    func testOnlySentenceBoundRowsReachNodesAndPicks() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let packet = try XCTUnwrap(reading.packet)
        let index = try XCTUnwrap(reading.index)
        XCTAssertEqual(audio.sha256, index.audioSHA256)
        XCTAssertTrue(audio.isCurrent)
        XCTAssertEqual(packet.status, .ready)
        XCTAssertTrue(reading.hasSeekableTranscript)
        XCTAssertEqual(reading.transcriptBodyHash, index.transcriptHash)
        XCTAssertEqual(packet.transcriptHash, index.transcriptHash)

        func refusal(_ row: ListenViewpoint) -> String? {
            PointListening.refusal(
                row: row, index: index, packet: packet, episodeID: fixture.episode.id,
                audioHash: audio.sha256, duration: audio.duration,
                seekableLines: reading.lines,
                currentTranscriptHash: reading.transcriptBodyHash
            )
        }
        XCTAssertNil(refusal(index.viewpoints[1]))
        XCTAssertNil(refusal(index.viewpoints[2]))
        XCTAssertEqual(refusal(index.viewpoints[0]), "本条暂不支持跳听")
        XCTAssertEqual(reading.nodes.map(\.id), ["B", "C"])
        XCTAssertEqual(reading.picks.map(\.id), ["B", "C"])
        let picks = ListenPicks.select(
            nodes: index.viewpoints, index: index, packet: packet, episode: fixture.episode,
            audioHash: audio.sha256, duration: audio.duration,
            seekableLines: reading.lines,
            currentTranscriptHash: reading.transcriptBodyHash
        )
        XCTAssertEqual(picks.map(\.id), ["B", "C"])
    }

    func testJumpableCountUsesSentenceBindingRefusal() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let packet = try XCTUnwrap(reading.packet)
        let index = try XCTUnwrap(reading.index)
        let rows = PointListening.rows(packet: packet, index: index)
        XCTAssertEqual(rows.map(\.id), ["A", "B", "C"])

        func refusal(_ row: ListenViewpoint, seekableLines: [PlayerReading.Line]) -> String? {
            PointListening.refusal(
                row: row, index: index, packet: packet, episodeID: fixture.episode.id,
                audioHash: audio.sha256, duration: audio.duration, seekableLines: seekableLines,
                currentTranscriptHash: reading.transcriptBodyHash
            )
        }
        let verifiedRefusal: (ListenViewpoint) -> String? = { refusal($0, seekableLines: reading.lines) }
        XCTAssertEqual(PointListening.jumpableCount(rows: rows, refusal: verifiedRefusal), 2)

        let boundRows = Array(rows.dropFirst())
        XCTAssertEqual(PointListening.jumpableCount(rows: boundRows, refusal: verifiedRefusal), boundRows.count)

        XCTAssertEqual(PointListening.jumpableCount(rows: rows) { refusal($0, seekableLines: []) }, 0)
    }

    func testPodcastGuideRowsDeduplicateSameLandingToMatchJumpableCount() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let packet = try XCTUnwrap(reading.packet)
        var index = try XCTUnwrap(reading.index)
        // Duplicate B at the exact same landing timestamp 4.03s (common when two viewpoints cite one sentence).
        let duplicateB = ListenViewpoint(
            id: "B-dup",
            viewpointText: "与 B 落在同一句起点的第二条观点",
            span: index.viewpoints[1].span,
            tStart: index.viewpoints[1].tStart,
            tEnd: index.viewpoints[1].tEnd,
            indexInclude: true,
            sourceKind: "claim",
            sourcePointId: "B"
        )
        index.viewpoints.insert(duplicateB, at: 2)

        func refusal(_ row: ListenViewpoint) -> String? {
            PointListening.refusal(
                row: row, index: index, packet: packet, episodeID: fixture.episode.id,
                audioHash: audio.sha256, duration: audio.duration,
                seekableLines: reading.lines, currentTranscriptHash: reading.transcriptBodyHash
            )
        }
        let guideRows = PointListening.guideRows(packet: packet, index: index, isTextReading: false, refusal: refusal)
        let jumpable = PointListening.jumpableCount(rows: guideRows.map(\.row), packet: packet, refusal: refusal)
        let clickableRows = guideRows.filter { refusal($0.row) == nil }
        XCTAssertEqual(clickableRows.count, jumpable)
        XCTAssertEqual(jumpable, 2)
        XCTAssertEqual(clickableRows.map(\.id), ["B", "C"])
    }

    func testCaptionLookupBackwardSeekAndInvalidation() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        var r = await PlayerReading.load(fixture.episode)
        let d = try XCTUnwrap(r.audio).duration
        r.nodes = []
        XCTAssertEqual(r.activeCaptionAnchor(at: 8, duration: d), "paragraph-2")
        XCTAssertEqual(r.activeCaptionAnchor(at: 4, duration: d), "paragraph-1")
        XCTAssertEqual(r.activeCaptionAnchor(at: 3, duration: d), "paragraph-0")
        XCTAssertNil(r.activeCaptionAnchor(at: 8, duration: d, isAudioCurrent: false))
        XCTAssertEqual(r.activeCaptionAnchor(at: 5, duration: 5), "paragraph-0")
        r.lines[0] = .init(id: "long", displayText: "甲", originalText: nil,
                           start: 0, end: 7.5, isSeekable: true)
        XCTAssertEqual(r.activeCaptionAnchor(at: 7, duration: d), "paragraph-0")
        XCTAssertEqual(r.activeCaptionAnchor(at: 5, duration: d), "paragraph-1")
    }

    func testCaptionLookupRejectsFastPathWhenTranscriptOverlapsAtLoad() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        var transcript = try fixture.read("transcript_zh.json")
        var segments = try XCTUnwrap(transcript["segments"] as? [[String: Any]])
        // Segment 0 [0, 7.5] overlaps segment 1 [4, 6]; prepareCaptionLookup must reject
        // the binary-search fast path at load time and fall back to the covering-span algorithm.
        segments[0]["t_end"] = 7.5
        transcript["segments"] = segments
        try fixture.write(transcript, to: "transcript_zh.json")

        let reading = await PlayerReading.load(fixture.episode)
        XCTAssertTrue(reading.hasSeekableTranscript)
        let d = try XCTUnwrap(reading.audio).duration
        XCTAssertEqual(reading.activeCaptionAnchor(at: 3, duration: d), "paragraph-0")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 5, duration: d), "paragraph-1")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 6, duration: d), "paragraph-0")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 7, duration: d), "paragraph-0")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 8, duration: d), "paragraph-2")
    }

    func testActiveCaptionAnchorFollowsTranscriptWithoutNodesAndHoldsThroughSilentGaps() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)

        // Paragraph 0 is [0.0, 2.0], paragraph 1 is [4.0, 6.0], paragraph 2 is [8.0, 10.0];
        // First valid node is B at 4.03s! Before first node (0.5s), paragraph 0 must still highlight.
        XCTAssertEqual(reading.activeCaptionAnchor(at: 0.5, duration: audio.duration), "paragraph-0")
        // Silent gap [2.0, 4.0) between paragraph 0 and paragraph 1 holds paragraph 0 (no flicker).
        XCTAssertEqual(reading.activeCaptionAnchor(at: 2.5, duration: audio.duration), "paragraph-0")
        // Exact hit on paragraph 1 and silent gap [6.0, 8.0) holds paragraph 1.
        XCTAssertEqual(reading.activeCaptionAnchor(at: 4.5, duration: audio.duration), "paragraph-1")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 7.0, duration: audio.duration), "paragraph-1")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 8.5, duration: audio.duration), "paragraph-2")

        // Episode with seekable transcript_zh.json and NO point-listen.json at all.
        try FileManager.default.removeItem(at: fixture.folder.appendingPathComponent(PointListening.indexFileName))
        let noPointListen = await PlayerReading.load(fixture.episode)
        XCTAssertTrue(noPointListen.nodes.isEmpty)
        XCTAssertTrue(noPointListen.hasSeekableTranscript)
        let noIndexAudio = try XCTUnwrap(noPointListen.audio)
        XCTAssertEqual(noPointListen.activeCaptionAnchor(at: 0.5, duration: noIndexAudio.duration), "paragraph-0")
        XCTAssertEqual(noPointListen.activeCaptionAnchor(at: 3.0, duration: noIndexAudio.duration), "paragraph-0")
        XCTAssertEqual(noPointListen.activeCaptionAnchor(at: 4.5, duration: noIndexAudio.duration), "paragraph-1")
        XCTAssertEqual(noPointListen.activeCaptionAnchor(at: 9.0, duration: noIndexAudio.duration), "paragraph-2")
        // Runtime gate off returns nil.
        XCTAssertNil(noPointListen.activeCaptionAnchor(at: 4.5, duration: noIndexAudio.duration, isCurrentEpisode: false))
    }

    @MainActor
    func testJumpContinueRejectsAnUnboundRowBeforeChangingTransport() async throws {
        let fixture = try makeFixture(shortSecond: true)
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let index = try XCTUnwrap(reading.index)
        let packet = try XCTUnwrap(reading.packet)
        let audio = try XCTUnwrap(reading.audio)
        let player = PlayerModel()
        defer { player.pause() }

        XCTAssertEqual(audio.url.lastPathComponent, "output.mp3")
        let indexURL = try XCTUnwrap(fixture.episode.publishedAsset(PointListening.indexFileName))
        XCTAssertTrue(FileManager.default.fileExists(atPath: indexURL.path))
        let previousEpisode = player.currentEpisode
        let previousDuration = player.duration
        let previousPosition = player.current
        let previousPlaying = player.isPlaying
        let previousTransport = player.pointListenTransportState
        XCTAssertFalse(player.jumpContinue(
            episode: fixture.episode, row: index.viewpoints[0], index: index, packet: packet, audio: audio
        ))
        XCTAssertEqual(player.currentEpisode, previousEpisode)
        XCTAssertEqual(player.duration, previousDuration)
        XCTAssertEqual(player.current, previousPosition)
        XCTAssertEqual(player.isPlaying, previousPlaying)
        XCTAssertTrue(player.pointListenTransportState.item === previousTransport.item)
        XCTAssertEqual(player.pointListenTransportState.seekID, previousTransport.seekID)

        let shortRow = index.viewpoints[1]
        XCTAssertEqual(try XCTUnwrap(shortRow.tEnd) - XCTUnwrap(shortRow.tStart), 0.5, accuracy: 0.00001)
        XCTAssertTrue(reading.nodes.contains(shortRow))
        XCTAssertTrue(reading.picks.isEmpty)
        XCTAssertTrue(player.jumpContinue(episode: fixture.episode, row: shortRow, index: index,
                                          packet: packet, audio: audio))
        XCTAssertEqual(player.currentEpisode, fixture.episode)
    }

    func testSharedVectorsAndMissingEnd() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let packet = try XCTUnwrap(reading.packet)
        var index = try XCTUnwrap(reading.index)
        struct Vector: Decodable {
            struct Sentence: Decodable {
                let text: String
                let start: Double
                let end: Double
            }
            let id: String
            let span: String?
            let start: Double
            let end: Double
            let lines: [Sentence]
            let bound: Bool
        }
        let url = Self.fixtureRoot.appendingPathComponent("point-listen-sentence-vectors.json")
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            var row = ListenViewpoint(id: vector.id, viewpointText: vector.span ?? "测试句轴",
                                      span: vector.span, tStart: vector.start, tEnd: vector.end)
            let lines = vector.lines.enumerated().map { offset, line in
                PlayerReading.Line(id: String(offset), displayText: line.text, originalText: vector.span,
                                   start: line.start, end: line.end, isSeekable: true)
            }
            index.viewpoints = [row]
            XCTAssertEqual(PointListening.refusal(
                row: row, index: index, packet: packet, episodeID: fixture.episode.id,
                audioHash: audio.sha256, duration: audio.duration, seekableLines: lines
            ), vector.bound ? nil : "本条暂不支持跳听", vector.id)
            if vector.id == "exact" {
                row.tEnd = nil
                index.viewpoints = [row]
                XCTAssertEqual(PointListening.refusal(
                    row: row, index: index, packet: packet, episodeID: fixture.episode.id,
                    audioHash: audio.sha256, duration: audio.duration, seekableLines: lines
                ), "本条暂不支持跳听")
            }
        }
    }

    @MainActor
    func testOldRowRejectsMovedSentenceAndRealignedIndexRecovers() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let packet = try XCTUnwrap(reading.packet)
        let index = try XCTUnwrap(reading.index)
        let row = try XCTUnwrap(reading.nodes.first)
        XCTAssertEqual(row.id, "B")
        func currentRefusal(_ row: ListenViewpoint, _ index: PointListenIndex) -> String? {
            PointListening.currentRefusal(row: row, index: index, packet: packet,
                episode: fixture.episode, audio: audio, knownTranscriptHash: reading.transcriptBodyHash)
        }
        XCTAssertNil(currentRefusal(row, index))

        var transcript = try fixture.read("transcript_zh.json")
        var segments = try XCTUnwrap(transcript["segments"] as? [[String: Any]])
        segments[1]["t_start"] = 4.5
        segments[1]["t_end"] = 6.5
        transcript["segments"] = segments
        try fixture.write(transcript, to: "transcript_zh.json")
        XCTAssertEqual(ExtractStore.transcriptBodyFingerprint(for: fixture.episode), reading.transcriptBodyHash)
        XCTAssertEqual(packet.status, .ready)
        XCTAssertEqual(currentRefusal(row, index), "本条暂不支持跳听")
        XCTAssertNil(currentRefusal(index.viewpoints[2], index))
        let moved = await PlayerReading.load(fixture.episode)
        XCTAssertEqual(moved.packet?.status, .ready)
        XCTAssertEqual(moved.nodes.map(\.id), ["C"])
        XCTAssertTrue(moved.picks.isEmpty)

        let player = PlayerModel()
        defer { player.pause() }
        XCTAssertFalse(player.jumpContinue(episode: fixture.episode, row: row, index: index, packet: packet, audio: audio))
        XCTAssertNil(player.currentEpisode)
        var realigned = index
        realigned.viewpoints[1].tStart = 4.5
        realigned.viewpoints[1].tEnd = 6.5
        try JSONEncoder().encode(realigned).write(to: fixture.folder.appendingPathComponent(PointListening.indexFileName),
                                                  options: .atomic)
        let recovered = await PlayerReading.load(fixture.episode)
        XCTAssertEqual(recovered.picks.map(\.id), ["B", "C"])
        XCTAssertNil(currentRefusal(realigned.viewpoints[1], realigned))
        XCTAssertTrue(player.jumpContinue(episode: fixture.episode, row: realigned.viewpoints[1],
                                          index: realigned, packet: packet, audio: audio))
    }

    func testUnusableTranscriptCannotBorrowTheIndexAxisOrOldHash() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let packet = try XCTUnwrap(reading.packet)
        let index = try XCTUnwrap(reading.index)
        let row = index.viewpoints[1]
        let original = try fixture.read("transcript_zh.json")
        let segments = try XCTUnwrap(original["segments"] as? [[String: Any]])
        let plain = segments.compactMap { $0["zh"] as? String }.joined(separator: "\n")
        var invalidTimings = segments
        invalidTimings[1]["t_end"] = -1
        let cases: [(String, [String: Any]?)] = [
            ("missing", nil),
            ("plain text", ["text": plain]),
            ("source axis", original.merging(["timeline": "source.start_ms"]) { _, new in new }),
            ("bad SHA", original.merging(["audio_sha256": String(repeating: "0", count: 64)]) { _, new in new }),
            ("decode failure", original.merging(["segments": [false] + segments.map { $0 as Any }]) { _, new in new }),
            ("invalid timings", original.merging(["segments": invalidTimings]) { _, new in new }),
        ]
        func currentRefusal() -> String? {
            PointListening.currentRefusal(row: row, index: index, packet: packet,
                episode: fixture.episode, audio: audio, knownTranscriptHash: reading.transcriptBodyHash)
        }
        XCTAssertNil(currentRefusal())
        for (name, object) in cases {
            if let object {
                try fixture.write(object, to: "transcript_zh.json")
            } else {
                try FileManager.default.removeItem(at: fixture.folder.appendingPathComponent("transcript_zh.json"))
            }
            let loaded = await PlayerReading.load(fixture.episode, knownTranscriptHash: reading.transcriptBodyHash)
            XCTAssertEqual(loaded.transcriptBodyHash, reading.transcriptBodyHash, name)
            XCTAssertEqual(loaded.packet?.status, .ready, name)
            XCTAssertEqual(loaded.index, index, name)
            XCTAssertNotNil(loaded.audio, name)
            XCTAssertFalse(loaded.hasSeekableTranscript, name)
            XCTAssertTrue(loaded.nodes.isEmpty, name)
            XCTAssertTrue(loaded.picks.isEmpty, name)
            XCTAssertEqual(currentRefusal(), "本集暂不支持跳听", name)
        }
        try fixture.write(original, to: "transcript_zh.json")
        XCTAssertNil(currentRefusal())
    }

    private static let fixtureRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/point-listen")

    private struct Fixture {
        let folder: URL
        let episode: Episode

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }

        func write(_ object: [String: Any], to name: String) throws {
            try JSONSerialization.data(withJSONObject: object)
                .write(to: folder.appendingPathComponent(name), options: .atomic)
        }

        func read(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: folder.appendingPathComponent(name))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    private func makeFixture(shortSecond: Bool = false) throws -> Fixture {
        let source = Self.fixtureRoot.appendingPathComponent("episodes/point-listen-isolated")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audioURL = folder.appendingPathComponent("output.mp3")
        let episode = Episode(
            id: "sentence-binding-\(UUID().uuidString)", title: "绑句测试", show: nil,
            guests: [], lensIds: [], createdAt: Date(), durationSec: 90, audioURL: audioURL,
            downloading: false, artworkFile: nil, artworkKind: nil, pendingTranscript: nil
        )
        let fixture = Fixture(folder: folder, episode: episode)
        do {
            try FileManager.default.copyItem(at: source.appendingPathComponent("output.mp3"), to: audioURL)
            let audioSHA = LibrarySnapshot.digest(try Data(contentsOf: audioURL))
            let secondEnd = shortSecond ? 4.53 : 6.0
            let segments: [[String: Any]] = [
                ["zh": "第一句提供足够长的真实译稿依据。", "t_start": 0.0, "t_end": 2.0],
                ["zh": "第二句提供足够长的真实译稿依据。", "t_start": 4.0, "t_end": secondEnd],
                ["zh": "第三句提供足够长的真实译稿依据。", "t_start": 8.0, "t_end": 10.0],
            ]
            let transcript: [String: Any] = [
                "timeline": "output.mp3.seconds", "audio_sha256": audioSHA, "segments": segments,
            ]
            let hash = try XCTUnwrap(TranscriptFingerprint.bodyHash(fromTranscriptObject: transcript))
            try fixture.write(transcript, to: "transcript_zh.json")
            var claims: [[String: Any]] = []
            var rows: [[String: Any]] = []
            for (id, span, start, end) in [
                ("A", "第一句提供足够长的真实译稿依据", 0.5, 1.5),
                ("B", "第二句提供足够长的真实译稿依据", 4.03, secondEnd),
                ("C", "第三句提供足够长的真实译稿依据", 8.0, 10.0),
            ] {
                claims.append([
                    "id": id, "text": span, "span": span, "t_start": start, "t_end": end,
                    "confidence": 0.9, "status": "confirmed",
                ])
                rows.append([
                    "id": id, "viewpoint_text": span, "span": span, "t_start": start, "t_end": end,
                    "source_kind": "claim", "source_point_id": id,
                ])
            }
            try fixture.write([
                "work_id": episode.id, "packet_id": "fixture", "transcript_hash": hash,
                "audio_sha256": audioSHA, "timeline": "output.mp3.seconds", "viewpoints": rows,
            ], to: PointListening.indexFileName)
            try fixture.write([
                "work_id": episode.id, "packet_id": "fixture", "transcript_hash": hash,
                "schema_id": "general", "status": "ready", "mode": "manual",
                "created_at": "2026-12-07T00:00:00Z", "summary_line": "绑句测试",
                "claims": claims, "methods": [], "entities": [], "quotes": [], "open_questions": [],
            ], to: "extract.json")
            return fixture
        } catch {
            fixture.remove()
            throw error
        }
    }
}

extension PointListenSentenceBindingTests {
    func testPreparedReadingRetainsBinaryLookupAndOriginalGuideLandings() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        var reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        let lines = reading.lines
        XCTAssertTrue(reading.usesBinaryCaptionLookup)
        reading.prepareDisplay()
        XCTAssertTrue(reading.usesBinaryCaptionLookup)
        XCTAssertEqual(lines, reading.lines)
        for i in [0, 1, 2, 1, 0, 2, 0] {
            let time = Double(i * 4)
            XCTAssertEqual(reading.formattedStart(at: i), listenClock(time))
            XCTAssertEqual(reading.activeCaptionAnchor(at: time, duration: audio.duration), "paragraph-\(i)")
        }
        XCTAssertNil(reading.formattedStart(at: -1))
        XCTAssertNil(reading.formattedStart(at: lines.count))
    }

    func testGuideSnapshotMatchesPolicyIncludingReadOnlyAndInvalidTimes() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let reading = await PlayerReading.load(fixture.episode)
        let audio = try XCTUnwrap(reading.audio)
        var packet = try XCTUnwrap(reading.packet)
        var index = try XCTUnwrap(reading.index)
        func check(_ source: PointListenIndex?, unavailable: String? = nil,
                   wrongAudio: Bool = false, article: Bool = false) -> GuideDisplaySnapshot {
            let hash = wrongAudio ? nil : audio.sha256
            func reason(_ row: ListenViewpoint) -> String? {
                unavailable ?? PointListening.refusal(row: row, index: source, packet: packet,
                    episodeID: fixture.episode.id, audioHash: hash, duration: audio.duration,
                    seekableLines: reading.lines, currentTranscriptHash: reading.transcriptBodyHash,
                    isTextReading: article)
            }
            let expected = PointListening.guideRows(packet: packet, index: source,
                                                     isTextReading: article, refusal: reason)
            var formatted: [Double] = []
            let snapshot = PointListening.buildGuideSnapshot(packet: packet, index: source,
                episodeID: fixture.episode.id, unavailableReasonLabel: unavailable, audioHash: hash,
                duration: audio.duration, seekableLines: reading.lines,
                currentTranscriptHash: reading.transcriptBodyHash, isTextReading: article) {
                    formatted.append($0)
                    return listenClock($0)
                }
            XCTAssertEqual(snapshot.rows.map(\.row), expected.map(\.row))
            XCTAssertEqual(snapshot.rows.map(\.displayTitle), expected.map(\.displayTitle))
            XCTAssertEqual(snapshot.jumpableCount, PointListening.jumpableCount(
                rows: expected.map(\.row), packet: packet, refusal: reason))
            XCTAssertEqual(formatted, expected.compactMap { reason($0.row) == nil ? $0.row.tStart : nil })
            for item in snapshot.rows {
                XCTAssertEqual(item.refusalReason, reason(item.row))
                XCTAssertEqual(item.timeLabel, reason(item.row) == nil ? item.row.tStart.map(listenClock) : nil)
            }
            return snapshot
        }
        let ready = check(index)
        XCTAssertEqual(ready.jumpableCount, 2)
        XCTAssertEqual(ready.rows.first { $0.id == "B" }?.row.tStart, 4.03) // 译稿起点是 4.00
        let fallback = check(nil)
        XCTAssertTrue(fallback.hasAnyRow)
        XCTAssertEqual(fallback.jumpableCount, 0)
        XCTAssertEqual(check(index, unavailable: "不可播").jumpableCount, 0)
        XCTAssertEqual(check(index, wrongAudio: true).jumpableCount, 0)
        _ = check(index, article: true)
        index.viewpoints[0].tStart = Double.greatestFiniteMagnitude
        XCTAssertNil(check(index).rows.first { $0.id == "A" }?.timeLabel)
        packet.status = .stale
        XCTAssertEqual(check(index).jumpableCount, 0)
    }

    @MainActor
    func testActiveCaptionClockLifecycleAndSameSecondReplacement() async throws {
        let first = try makeFixture()
        defer { first.remove() }
        let second = try makeFixture()
        defer { second.remove() }
        var a = await PlayerReading.load(first.episode)
        var b = await PlayerReading.load(second.episode)
        a.prepareDisplay()
        b.prepareDisplay()
        let duration = try XCTUnwrap(a.audio).duration
        let player = PlayerModel()
        player.open(first.episode, resumeAt: 0, autoplay: false)
        defer { player.pause() }
        weak var released: ActiveCaptionStore?
        do {
            let store = ActiveCaptionStore()
            released = store
            store.bind(clock: player.clock)
            store.bind(clock: player.clock)
            store.update(reading: a, duration: duration)
            XCTAssertEqual(store.activeID, "paragraph-0")
            var changes = 0
            let observer = store.objectWillChange.sink { changes += 1 }
            defer { observer.cancel() }
            func tick(_ t: Double) {
                player.applyObservedTimeUpdate(seconds: t, itemDuration: duration, isPlaying: false)
            }
            for i in 1...20 { tick(Double(i) / 20) }
            XCTAssertEqual(changes, 0)
            tick(4.5)
            XCTAssertEqual(store.activeID, "paragraph-1")
            XCTAssertEqual(changes, 1)
            store.setPaused(true)
            tick(8.5)
            XCTAssertEqual(changes, 1)
            store.setPaused(false)
            XCTAssertEqual(store.activeID, "paragraph-2")
            XCTAssertEqual(changes, 2)
            tick(0)
            player.open(second.episode, resumeAt: 0, autoplay: false)
            store.update(reading: b, duration: duration)
            XCTAssertEqual(store.activeID, "paragraph-0")
            XCTAssertEqual(changes, 3)
            store.update(reading: nil, duration: duration)
            XCTAssertNil(store.activeID)
            store.update(reading: b, duration: duration)
            XCTAssertEqual(store.activeID, "paragraph-0")
            XCTAssertEqual(changes, 5)
        }
        XCTAssertNil(released)
    }
}

extension PointListenSentenceBindingTests {
    @MainActor
    func testReplacementAndMissingAudioRequireNewItemAtSameURL() throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        let episode = fixture.episode
        let audio = try Data(contentsOf: episode.audioURL)
        let player = PlayerModel()
        defer { player.pause() }
        player.open(episode, resumeAt: 0, autoplay: false)
        let original = try XCTUnwrap(player.pointListenTransportState.item)
        let initial = ReadingAssetVersions(episode)
        XCTAssertEqual(initial.audioVersion, player.itemAudioVersion)
        try audio.write(to: episode.audioURL, options: .atomic)
        let replaced = ReadingAssetVersions(episode)
        XCTAssertNotEqual(initial.audioVersion, replaced.audioVersion)
        XCTAssertNotEqual(replaced.audioVersion, player.itemAudioVersion)
        player.open(episode, resumeAt: 0, force: true, autoplay: false)
        XCTAssertFalse(original === player.pointListenTransportState.item)
        XCTAssertEqual(replaced.audioVersion, player.itemAudioVersion)
        try FileManager.default.removeItem(at: episode.audioURL)
        player.open(episode, resumeAt: 0, force: true, autoplay: false)
        XCTAssertNil(player.pointListenTransportState.item)
        let missing = player.itemAudioVersion
        try audio.write(to: episode.audioURL, options: .atomic)
        XCTAssertNotEqual(missing, ReadingAssetVersions(episode).audioVersion)
        player.open(episode, resumeAt: 0, force: true, autoplay: false)
        XCTAssertNotNil(player.pointListenTransportState.item)
        XCTAssertEqual(player.itemAudioVersion, ReadingAssetVersions(episode).audioVersion)
    }

    @MainActor
    func testGuideRetriesChangedLiveExtractAndCommitsStableSnapshot() async throws {
        let fixture = try makeFixture()
        defer { fixture.remove() }
        var attempts = 0
        var display = GuideDisplayState.unverified
        let snapshot = GuideDisplaySnapshot(rows: [], jumpableCount: 0)
        let result: GuideDisplaySnapshot? = await verifyGuideUntilStable(isCurrent: { attempts < 3 }) {
            XCTAssertEqual(display, .unverified)
            attempts += 1
            let before = ReadingAssetVersions(fixture.episode)
            if attempts == 1 {
                do { try fixture.write(["status": "queued"], to: "extract.live.json") }
                catch { XCTFail("写入测试提炼包失败 \(error)") }
            }
            guard before == ReadingAssetVersions(fixture.episode) else { return nil }
            return snapshot
        }
        if let result { display = .ready(result) }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(display, .ready(snapshot))
    }

    @MainActor
    func testGuideDoesNotRetryCancelledOrObsoleteVerification() async {
        for cause in ["cancel", "generation", "source"] {
            var attempts = 0
            let task = Task { @MainActor () -> Bool? in
                var generation = 1
                var source = "A"
                return await verifyGuideUntilStable(isCurrent: { generation == 1 && source == "A" }) {
                    attempts += 1
                    if attempts > 1 { return true }
                    switch cause {
                    case "cancel": withUnsafeCurrentTask { $0?.cancel() }
                    case "generation": generation += 1
                    default: source = "B"
                    }
                    return nil
                }
            }
            let result = await task.value
            XCTAssertNil(result, cause)
            XCTAssertEqual(attempts, 1, cause)
        }
    }

    func testCancellationReachesDetachedRead() async {
        let worker = Task {
            await runCancellableDetached(priority: .utility) {
                do {
                    try await Task.sleep(for: .seconds(3))
                    return false
                } catch {
                    return Task.isCancelled
                }
            }
        }
        worker.cancel()
        let wasCancelled = await worker.value
        XCTAssertTrue(wasCancelled)
    }
}
