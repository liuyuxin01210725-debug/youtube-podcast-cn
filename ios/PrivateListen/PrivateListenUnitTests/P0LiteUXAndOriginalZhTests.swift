import AVFoundation
import CryptoKit
import XCTest
@testable import PrivateListen

final class P0LiteUXAndOriginalZhTests: XCTestCase {
    func testSpeedPrecedenceAndBookFallback() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let speeds = PlaybackSpeeds(defaults: defaults)
        speeds.set(.half, for: nil)
        speeds.set(.slow, for: "first", show: " e\u{301} ")
        XCTAssertEqual(speeds.value(for: "second", show: "é"), .slow)
        speeds.set(.fast, for: "second", show: "é")
        XCTAssertEqual(speeds.value(for: "first", show: "é"), .slow)
        XCTAssertEqual(speeds.value(for: "third", legacyID: "first", show: "é"), .slow)
        defaults.set("bad", forKey: "PrivateListen.episodeSpeed.first")
        XCTAssertEqual(speeds.value(for: "third", legacyID: "first", show: "é"), .fast)
        for show in ["未分类", " ", ""] {
            speeds.set(.two, for: "a", show: show)
            XCTAssertEqual(speeds.value(for: "b", show: show), .half)
        }
        XCTAssertEqual(ListenSpeed.bookSegmentedCases.map(\.rate), [1, 1.25, 1.5, 2])
        XCTAssertEqual(ListenSpeed.allCases.map(\.next), [.one, .quarter, .half, .fast, .two, .one])
        XCTAssertEqual(ListenSpeed.slow.bookSpeed, .one)
        XCTAssertEqual(ListenSpeed.fast.bookSpeed, .one)
    }

    @MainActor
    func testOldMenuAcrossSwitchReopenAndDraftIsolation() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = PlayerModel(speeds: PlaybackSpeeds(defaults: defaults))
        let a = try fixture()
        var b = try fixture()
        b.id = "other"
        for e in [a,b] { try Data([1,2,3]).write(to: e.audioURL) }
        player.open(a, resumeAt: 0, autoplay: false)
        let old = player.snapshot(a, page: 1)
        player.open(b, resumeAt: 0, autoplay: false)
        player.setSpeed(.fast, target: old, page: 1)
        XCTAssertEqual(player.speed, .one)
        player.open(a, resumeAt: 0, autoplay: false)
        XCTAssertNotEqual(old, player.snapshot(a, page: 1))
        player.setSpeed(.slow, target: old, page: 1)
        player.setSpeed(.fast, target: player.snapshot(a, page: 1), page: 2)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?.keys.first)
        XCTAssertFalse(player.isPlaying)
        let draft = player.noteDraft(for: a.id)
        draft.quote = EpisodeSentenceQuoteDraft(timeLabel: "1:00:00", quoteText: "原句")
        draft.sentenceThought = "待保存"
        XCTAssertNil(player.noteDraft(for: b.id).quote)
        XCTAssertEqual(player.noteDraft(for: a.id).sentenceThought, "待保存")
    }

    func testWordsAndSentenceActions() {
        let words = CaptionWords(text: false, original: true)
        XCTAssertEqual([words.toolbar, words.noun, words.heading], ["原声文稿", "文稿", "原声文稿"])
        XCTAssertEqual(CaptionWords(text: true, original: false).heading, "全文")
        XCTAssertEqual(CaptionWords(text: false, original: false).toolbar, "本集译稿")
        XCTAssertTrue(EpisodeCaptionsHintPolicy.hintText(hasNodes: false, canSeekNodes: false,
            hasLines: true, canSeekLines: true, hasSeekableTranscript: true, isChineseOriginal: true)?.contains("文稿") == true)
        for playable in [true, false] {
            let target = EpisodeSentenceTarget(sentenceID: "s", text: "一句话", timeSeconds: playable ? 3600 : nil,
                originalText: "hidden", canPlayFromHere: playable, isChineseOriginal: true)
            XCTAssertNil(target.originalText)
            XCTAssertEqual(target.timeLabel, playable ? "1:00:00" : "文稿句")
            XCTAssertEqual(EpisodeSentenceSheetPolicy.availableActions(for: target, canWriteListenNote: true),
                           playable ? [.note,.playFromHere,.copy] : [.note,.copy])
            XCTAssertFalse(EpisodeSentenceSheetPolicy.availableActions(for: target, canWriteListenNote: false).contains(.note))
        }
    }

    func testSearchRejectsStaleResultsAndWrapsByEntry() {
        let lines = (0..<2).map { PlayerReading.Line(id: String($0), displayText: "整理时间", originalText: "Café",
                                                  start: nil, end: nil) }
        let hits = EpisodeTranscriptSearch.search(query: "时间 cafe", nodes: [], lines: lines,
                                                   canSeekNodes: false, canSeekLines: false)
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits.first?.secondaryText, "Café")
        XCTAssertEqual(EpisodeTranscriptSearch.ranges(in: "时间时间☕️", query: "时间 间时").count, 1)
        var state = EpisodeSearchStepperState()
        state.edit("旧")
        let old = state.serial
        state.edit("时间 cafe")
        state.accept(hits, request: old)
        XCTAssertTrue(state.pending && state.hits.isEmpty)
        state.accept(hits, request: state.serial)
        state.select(hits[0].id)
        XCTAssertTrue(state.isStepping && !state.showResults)
        XCTAssertEqual(state.step(-1)?.id, hits[1].id)
        XCTAssertEqual(state.step(1)?.id, hits[0].id)
        XCTAssertEqual(state.query, "时间 cafe")
        state.cancel()
        XCTAssertFalse(state.hasQuery || state.expanded)
    }

    func testLateLandingAndSameAnchor() {
        var state = SegmentScrollFollowState()
        let first = state.beginSeek()
        let latest = state.beginSeek()
        XCTAssertFalse(state.finish(first, success: true))
        XCTAssertEqual(state.pendingLanding, latest.serial)
        state.userDidScroll()
        XCTAssertFalse(state.finish(latest, success: true))
        XCTAssertFalse(state.isFollowing)
        state.resumeFollowingAfterUserSeek(atAnchor: "a")
        XCTAssertFalse(state.shouldAutoScroll(to: "a"))
        state.resumeFollowingAfterUserSeek(atAnchor: nil)
        XCTAssertTrue(state.needsAlignment && state.shouldAutoScroll(to: "a"))
        state.markAutoScrolled("a")
        XCTAssertFalse(state.needsAlignment)
        let failed = state.beginSeek()
        XCTAssertFalse(state.finish(failed, success: false))
    }

    @MainActor
    func testDraftRetryDoesNotAppendTwice() {
        let draft = ListenNoteDraft()
        draft.draftText = "正文"
        draft.sentenceThought = "想法"
        draft.tags = ["保留"]
        let quote = EpisodeSentenceQuoteDraft(timeLabel: "1:00:00", quoteText: "小时引文")
        XCTAssertFalse(draft.saveQuote(quote) { _ in false })
        XCTAssertEqual(draft.draftText, "正文")
        XCTAssertEqual(draft.sentenceThought, "想法")
        draft.draftText += "新增"
        XCTAssertTrue(draft.saveQuote(quote) { $0.contains("新增") })
        XCTAssertEqual(draft.draftText.components(separatedBy: "小时引文").count, 2)
        XCTAssertEqual(draft.tags, ["保留"])
    }

    private func fixture() throws -> Episode {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return Episode(id: "original", title: "人生星图 · 专访", show: "人生星图", guests: [], lensIds: [],
                       createdAt: Date(), durationSec: 13800, audioURL: dir.appendingPathComponent("output.mp3"),
                       downloading: false, artworkFile: nil, artworkKind: nil, pendingTranscript: nil)
    }

    func testDeclarationCannotStandInForVerification() throws {
        var episode = try fixture()
        try Data([1]).write(to: episode.audioURL)
        episode.audioKind = "original_zh"
        episode.language = "zh"
        episode.transcriptStatus = "machine_transcribed"
        episode.mediaRevision = String(repeating: "a", count: 64)
        episode.revisionFiles = Episode.originalFiles
        XCTAssertFalse(episode.isTextReading || episode.isPlayableNow)
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: episode).kind, .verifying)
        episode.originalVerified = true
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: episode).playerSummaryLabel, "中文原声 · 机器转写 · 尚未人工核对")
        episode.contentType = "article_listen"
        XCTAssertFalse(episode.isChineseOriginal)
        episode.unavailableReason = .revision
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: episode).kind, .unavailableRevision)
        episode.pendingTranscript = .invalid
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: episode).kind, .pendingSampleInvalid)
    }

    @MainActor
    func testShortPlayCheckpointUsesAVClockAndPausedJumpDoesNotPersist() async throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/point-listen/episodes/point-listen-isolated/output.mp3")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let speeds = PlaybackSpeeds(defaults: defaults)
        for speed in [ListenSpeed.one, .fast] {
            var episode = try fixture()
            episode.id = "short-" + speed.rawValue
            episode.durationSec = 90
            try FileManager.default.copyItem(at: source, to: episode.audioURL)
            speeds.set(speed, for: episode.mediaKey, show: episode.show)
            let player = PlayerModel(speeds: speeds)
            var writes: [Double] = []
            player.onProgress = { id, time, _, finished in
                XCTAssertEqual(id, episode.id)
                XCTAssertFalse(finished)
                writes.append(time)
                return true
            }
            player.open(episode, resumeAt: 0)
            defer { player.pause() }
            for _ in 0..<200 where !player.pointListenProbeClock.playing {
                try await Task.sleep(for: .milliseconds(50))
            }
            let start = player.pointListenProbeClock
            XCTAssertTrue(start.playing)
            XCTAssertEqual(player.speed, speed)
            let startedAt = ProcessInfo.processInfo.systemUptime
            try await Task.sleep(for: .seconds(4))
            let end = player.pointListenProbeClock
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            let exitTime = end.seconds
            let delta = exitTime - start.seconds
            // 扣除启动偏移，按实际经过的单调时间校验 AVPlayer。相邻两档相差 0.25×。
            XCTAssertTrue(end.playing)
            XCTAssertGreaterThan(delta, 0)
            XCTAssertEqual(delta / elapsed, speed == .one ? 1.0 : 1.75, accuracy: 0.12,
                           "\(speed.label) AVClock \(start.seconds) → \(exitTime)，实耗 \(elapsed)s")
            XCTAssertTrue(player.checkpoint())
            let saved = try XCTUnwrap(writes.last)
            XCTAssertEqual(saved, exitTime, accuracy: 0.75)
            player.pause()
            let reopened = PlayerModel(speeds: speeds)
            reopened.open(episode, resumeAt: saved, autoplay: false)
            for _ in 0..<200 where abs(reopened.pointListenProbeClock.seconds - saved) > 0.75 {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(reopened.pointListenProbeClock.seconds, saved, accuracy: 0.75)
            XCTAssertEqual(reopened.speed, speed)
            var unexpected = false
            reopened.onProgress = { _, _, _, _ in unexpected = true; return true }
            reopened.seek(to: 37.125, autoplay: false, waitForPlaybackAdvance: true)
            XCTAssertFalse(reopened.checkpoint())
            XCTAssertFalse(unexpected)
            reopened.playClip(from: 20, to: 30)
            XCTAssertFalse(reopened.checkpoint())
            reopened.pause()
            XCTAssertFalse(unexpected)
        }
    }

    func testLongBoundAudioThroughLoader() async throws {
        let episode = try fixture()
        // A sparse mono PCM WAV keeps the 13,800-second asset local and decodable.
        let bytes = UInt32(13800 * 8000 * 2)
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        append(bytes + 36)
        header.append(Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(8000))
        append(UInt32(16000)); append(UInt16(2)); append(UInt16(16))
        header.append(Data("data".utf8)); append(bytes)
        try header.write(to: episode.audioURL)
        let handle = try FileHandle(forWritingTo: episode.audioURL)
        try handle.truncate(atOffset: UInt64(bytes) + 44)
        try handle.close()
        let audio = try await PointListenAudio.load(episode.audioURL)
        let rows: [[String: Any]] = (0..<5000).map { i in
            ["id": "s-\(i)", "zh": "第\(i)行时间", "en": "English transcript", "t_start": Double(i)*2.76, "t_end": Double(i+1)*2.76]
        }
        let data = try JSONSerialization.data(withJSONObject: ["audio_sha256": audio.sha256,
            "timeline": "output.mp3.seconds", "segments": rows])
        try data.write(to: episode.audioURL.deletingLastPathComponent().appendingPathComponent("transcript_zh.json"))
        let start = Date()
        let reading = await PlayerReading.load(episode)
        print("load seconds", Date().timeIntervalSince(start))
        XCTAssertTrue(reading.usesBinaryCaptionLookup)
        XCTAssertEqual(reading.activeCaptionAnchor(at: 13700, duration: audio.duration), "paragraph-4963")
        XCTAssertEqual(reading.activeCaptionAnchor(at: 13799, duration: audio.duration), "paragraph-4999")
        XCTAssertEqual(listenClock(13700), "3:48:20")
        var elapsed: [Double] = []
        for i in 0...20 {
            let before = Date()
            let hits = EpisodeTranscriptSearch.search(query: "时间 English", nodes: [], lines: reading.lines,
                                                      canSeekNodes: false, canSeekLines: true)
            if i > 0 { elapsed.append(Date().timeIntervalSince(before)*1000) }
            XCTAssertEqual(hits.count, 5000)
        }
        elapsed.sort()
        print("search median / p95 ms", (elapsed[9]+elapsed[10])/2, elapsed[18])
    }
}
