import Foundation
import XCTest
@testable import PrivateListen

final class TranscriptBodyFingerprintTests: XCTestCase {
    private let originalHash = "eb64dcefbecc83d8"
    private let changedHash = "17b930267ec7a04b"
    private let changedBody = "正文已经更新，与旧导读脱节。"

    func testCanonicalBodyMatchesPythonGoldenVectors() {
        // Expected values from scripts.studio_sidecars.compute_transcript_data_hash.
        let vectors = [
            (#"{"segments":[{"zh":" 中文 ","text":"English"},{"zh":" ","text":" fallback "},{"en":"ignored"},null,42,{"zh":17,"text":"字"}]}"#, "5bb0b2f97fceb280"),
            (#"{"segments":[{"zh":"\u001c\u001d\u001e\u001f\u0085\u2028\u2029"},{"text":"\u200b保留\u200b"}]}"#, "f00b4387629ed3a6"),
            (#"{"text":"\r\n甲\r\n乙\r丙\n\n丁\u000b戊\u000c己\u001c庚\u001d辛\u001e壬\u0085癸\u2028子\u2029丑\u001f寅"}"#, "2e01a6b561271b67"),
            (#"{"segments":[{"zh":"\u00a0\u1680\u2000\u200a\u202f\u205f\u3000甲\u001f ","text":"unused"},{"zh":"乙\r\n丙\u2028丁"}],"text":"冲突文本"}"#, "bca9c8c387e37623"),
            (#"{"segments":[null,{"zh":"\u001f"},{"text":true}],"text":" 回退一 \r\n 回退二 "}"#, "fd36b52017b510b7"),
            (#"{"segments":[{"zh":"保持正文","t_start":1,"t_end":2},{"text":"第二段","id":1}]}"#, "881466155f2ea226"),
            (#"{"segments":[{"zh":"保持正文","t_start":100,"t_end":200},{"text":"第二段","id":9}],"timeline":"source","audio_sha256":"unrelated"}"#, "881466155f2ea226")
        ]
        for (json, expected) in vectors {
            XCTAssertEqual(TranscriptFingerprint.bodyHash(fromTranscriptData: Data(json.utf8)), expected, json)
        }
        XCTAssertNil(TranscriptFingerprint.bodyHash(fromTranscriptData: Data(#"{"text":"\u001f "}"#.utf8)))
    }

    @MainActor
    func testOutdatedPacketAndIndexCannotDisplayReadyOrOfferJumps() async throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        try writeTranscript(["segments": [["zh": changedBody]]], episode: episode)
        let originalPacket = try Data(contentsOf: XCTUnwrap(episode.publishedAsset("extract.json")))
        let store = ExtractStore(supportRoot: supportRoot(episode))
        store.load(episode: episode)

        let packet = try XCTUnwrap(store.packet(for: episode.mediaKey))
        XCTAssertEqual(packet.status, .stale)
        XCTAssertEqual(ExtractDisplay.detailStatusLabel(packet), "导读与当前内容不一致，暂不支持跳听")
        XCTAssertEqual(packet.claims.count, 5)
        XCTAssertNil(store.badgeSource(for: episode))
        let badge = await PlayerReading.listBadge(for: episode, packet: packet)
        XCTAssertNil(badge)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(episode.publishedAsset("extract.json"))), originalPacket)

        let reading = await PlayerReading.load(episode)
        let loadedPacket = try XCTUnwrap(reading.packet)
        XCTAssertEqual(loadedPacket.status, .stale)
        XCTAssertEqual(reading.nodes.map(\.id), [])
        XCTAssertEqual(reading.picks.map(\.id), [])
        let index = try XCTUnwrap(reading.index)
        let audio = try XCTUnwrap(reading.audio)
        let row = try XCTUnwrap(index.viewpoints.first)
        XCTAssertNotNil(PointListening.refusal(
            row: row, index: index, packet: loadedPacket, episodeID: episode.id,
            audioHash: audio.sha256, duration: audio.duration, seekableLines: []
        ))
    }

    @MainActor
    func testTimestampOnlyChangesKeepReadyAndJumpsBoundToTheSameBody() async throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        let store = ExtractStore(supportRoot: supportRoot(episode))
        let before = await PlayerReading.load(episode)
        try assertAligned(before, episode: episode)

        let url = try XCTUnwrap(episode.publishedAsset("transcript_zh.json"))
        var transcript = try readJSON(url)
        var segments = try XCTUnwrap(transcript["segments"] as? [[String: Any]])
        segments[1]["t_start"] = 6.25
        segments[1]["t_end"] = 11.25
        transcript["segments"] = segments
        try writeTranscript(transcript, episode: episode)
        store.reloadAll(episodes: [episode])

        XCTAssertEqual(ExtractStore.transcriptBodyFingerprint(for: episode), originalHash)
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .ready)
        let extractionInput = try XCTUnwrap(ExtractStore.readTranscript(for: episode))
        XCTAssertEqual(extractionInput, segments.compactMap { $0["zh"] as? String }.joined())
        XCTAssertNotEqual(String(LibrarySnapshot.digest(Data(extractionInput.utf8)).prefix(16)), originalHash)
        let after = await PlayerReading.load(episode)
        try assertAligned(after, episode: episode)
    }

    @MainActor
    func testMalformedRenderingSegmentsStillDowngradeWhenBodyBelongsToEpisode() async throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        let store = ExtractStore(supportRoot: supportRoot(episode))
        let audioSHA = LibrarySnapshot.digest(try Data(contentsOf: episode.audioURL))
        try writeTranscript(["segments": [false, ["zh": changedBody]], "audio_sha256": audioSHA], episode: episode)
        store.load(episode: episode)
        let reading = await PlayerReading.load(episode)

        XCTAssertEqual(ExtractStore.transcriptBodyFingerprint(for: episode), changedHash)
        XCTAssertEqual(reading.transcriptBodyHash, changedHash)
        XCTAssertTrue(reading.lines.isEmpty)
        XCTAssertEqual(reading.packet?.status, .stale)
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .stale)
        XCTAssertTrue(reading.nodes.isEmpty)
        XCTAssertTrue(reading.picks.isEmpty)
    }

    @MainActor
    func testWrongAndBlankAudioBindingsAreNotUsedAsTheCurrentBody() async throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        let store = ExtractStore(supportRoot: supportRoot(episode))
        for invalidAudioSHA in [" \t ", String(repeating: "0", count: 64)] {
            try writeTranscript(["segments": [["zh": changedBody]], "audio_sha256": invalidAudioSHA], episode: episode)
            store.load(episode: episode)
            let reading = await PlayerReading.load(episode)
            XCTAssertNil(ExtractStore.transcriptBodyFingerprint(for: episode))
            XCTAssertNil(reading.transcriptBodyHash)
            XCTAssertTrue(reading.lines.isEmpty)
            XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .ready)
        }
    }

    @MainActor
    func testLiveSeekRechecksTheBodyEvenWithAnOldVerifiedNode() async throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        let reading = await PlayerReading.load(episode)
        try assertAligned(reading, episode: episode)
        let node = try XCTUnwrap(reading.nodes.first)
        let packet = try XCTUnwrap(reading.packet)
        let audio = try XCTUnwrap(reading.audio)
        try writeTranscript(["segments": [false, ["zh": changedBody]], "audio_sha256": audio.sha256], episode: episode)

        XCTAssertEqual(PointListening.currentRefusal(
            row: node, index: reading.index, packet: packet, episode: episode,
            audio: audio, knownTranscriptHash: reading.transcriptBodyHash
        ), "本集暂不支持跳听")
        XCTAssertEqual(PointListening.refusal(
            row: node, index: reading.index, packet: packet, episodeID: episode.id,
            audioHash: audio.sha256, duration: audio.duration, seekableLines: [], currentTranscriptHash: changedHash
        ), "本集暂不支持跳听")
        var stalePacket = packet
        stalePacket.status = .stale
        XCTAssertEqual(PointListening.currentRefusal(
            row: node, index: reading.index, packet: stalePacket, episode: episode,
            audio: audio, knownTranscriptHash: reading.transcriptBodyHash
        ), "本集暂不支持跳听")
    }

    @MainActor
    func testColdLKGDoesNotReviveAnOldPacketAndNewSidecarsRecover() async throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        let transcriptURL = try XCTUnwrap(episode.publishedAsset("transcript_zh.json"))
        var alignedTranscript = try readJSON(transcriptURL)
        var segments = try XCTUnwrap(alignedTranscript["segments"] as? [[String: Any]])
        segments[0]["zh"] = changedBody
        alignedTranscript["segments"] = segments
        let alignedHash = try XCTUnwrap(TranscriptFingerprint.bodyHash(fromTranscriptObject: alignedTranscript))
        let flatBody = segments.compactMap { $0["zh"] as? String }.joined(separator: "\n")
        let store = ExtractStore(supportRoot: supportRoot(episode))
        store.load(episode: episode)
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .ready)
        try writeTranscript(["text": changedBody], episode: episode)
        store.maybeLightOnFinished(episode: episode, seconds: 175, duration: 180)
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .stale)

        try FileManager.default.removeItem(at: transcriptURL)
        let coldStore = ExtractStore(supportRoot: supportRoot(episode))
        XCTAssertEqual(coldStore.packet(for: episode.mediaKey)?.status, .stale)
        store.load(episode: episode)
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .stale)
        coldStore.reloadAll(episodes: [episode])
        XCTAssertEqual(coldStore.packet(for: episode.mediaKey)?.status, .stale)
        let reading = await PlayerReading.load(episode, knownTranscriptHash: coldStore.lastObservedTranscriptHash(for: episode))
        XCTAssertTrue(reading.nodes.isEmpty)
        XCTAssertTrue(reading.picks.isEmpty)

        try writeTranscript(["text": flatBody], episode: episode)
        for name in ["extract.json", PointListening.indexFileName] {
            let url = try XCTUnwrap(episode.publishedAsset(name))
            var object = try readJSON(url)
            object["packet_id"] = "aligned-packet"
            object["transcript_hash"] = alignedHash
            try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
        }
        coldStore.reloadAll(episodes: [episode])
        XCTAssertEqual(coldStore.packet(for: episode.mediaKey)?.status, .ready)
        let unstructured = await PlayerReading.load(episode)
        XCTAssertEqual(unstructured.transcriptBodyHash, alignedHash)
        XCTAssertEqual(unstructured.packet?.status, .ready)
        XCTAssertTrue(unstructured.nodes.isEmpty)
        XCTAssertTrue(unstructured.picks.isEmpty)

        try writeTranscript(alignedTranscript, episode: episode)
        let aligned = await PlayerReading.load(episode)
        XCTAssertEqual(aligned.transcriptBodyHash, alignedHash)
        XCTAssertEqual(aligned.packet?.transcriptHash, alignedHash)
        XCTAssertEqual(aligned.index?.transcriptHash, alignedHash)
        XCTAssertEqual(aligned.picks.map(\.id), ["A", "C", "E"])
    }

    @MainActor
    func testAlignedLocalStaleRemainsVisibleWhenCanonicalReadyStillExists() throws {
        let episode = try makeEpisode()
        defer { removeFixture(episode) }
        let local = supportRoot(episode).appendingPathComponent("PrivateListenLocalExtracts")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let url = try XCTUnwrap(episode.publishedAsset("extract.json"))
        var packet = try readJSON(url)
        packet["status"] = "stale"
        try JSONSerialization.data(withJSONObject: packet)
            .write(to: local.appendingPathComponent("\(episode.mediaKey).json"))

        let store = ExtractStore(supportRoot: supportRoot(episode))
        store.load(episode: episode)
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .stale)
        store.reloadAll(episodes: [episode])
        XCTAssertEqual(store.packet(for: episode.mediaKey)?.status, .stale)
    }

    func testAlignedBodyStillRejectsTheFakeTimeline() async throws {
        let episode = try makeEpisode(mode: .fakeTimeline)
        defer { removeFixture(episode) }
        let reading = await PlayerReading.load(episode)
        XCTAssertEqual(reading.transcriptBodyHash, originalHash)
        XCTAssertEqual(reading.packet?.status, .ready)
        XCTAssertTrue(reading.nodes.isEmpty)
        XCTAssertTrue(reading.picks.isEmpty)
    }

    private func assertAligned(_ reading: PlayerReading, episode: Episode) throws {
        XCTAssertEqual(reading.transcriptBodyHash, originalHash)
        XCTAssertEqual(reading.packet?.status, .ready)
        XCTAssertEqual(reading.nodes.map(\.id), ["A", "B", "C", "D", "E"])
        XCTAssertEqual(reading.picks.map(\.id), ["A", "C", "E"])
        XCTAssertNil(PointListening.currentRefusal(
            row: try XCTUnwrap(reading.nodes.first), index: reading.index,
            packet: try XCTUnwrap(reading.packet), episode: episode, audio: try XCTUnwrap(reading.audio),
            knownTranscriptHash: reading.transcriptBodyHash
        ))
    }

    private func makeEpisode(mode: DebugListenPicksFixtureRoute.Mode = .validMultiPick) throws -> Episode {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var episode = try DebugListenPicksFixtureRoute.prepareEpisode(mode: mode, in: directory)
        episode.id = "body-fp-\(UUID().uuidString)"
        for name in ["extract.json", PointListening.indexFileName] {
            let url = try XCTUnwrap(episode.publishedAsset(name))
            var data = try readJSON(url)
            data["work_id"] = episode.id
            try JSONSerialization.data(withJSONObject: data).write(to: url, options: .atomic)
        }
        return episode
    }

    private func writeTranscript(_ object: [String: Any], episode: Episode) throws {
        let url = try XCTUnwrap(episode.publishedAsset("transcript_zh.json"))
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
    }

    private func readJSON(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func supportRoot(_ episode: Episode) -> URL {
        episode.audioURL.deletingLastPathComponent().appendingPathComponent("support")
    }

    private func removeFixture(_ episode: Episode) {
        try? FileManager.default.removeItem(at: episode.audioURL.deletingLastPathComponent())
    }
}
