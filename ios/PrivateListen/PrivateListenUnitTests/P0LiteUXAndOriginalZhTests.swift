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

    @MainActor
    private func originalLibrary() throws -> (LibraryStore, URL) {
        let docs = try fixture().audioURL.deletingLastPathComponent()
        let root = docs.appendingPathComponent("中文播客私人库")
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/point-listen/episodes/point-listen-isolated")
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("episode.json"))) as? [String: Any])
        row["source_job_id"] = row["id"]
        row["audio_kind"] = "original_zh"
        row["language"] = "zh"
        row["transcript_status"] = "machine_transcribed"
        var assets = ["episode.json": try LibrarySnapshot.json(row),
                      "document.json": Data(#"{"text":"核验后可读正文"}"#.utf8),
                      "source-identity.json": Data("{}".utf8)]
        for name in ["output.mp3", "transcript_zh.json", "extract.json", "point-listen.json"] {
            assets[name] = try Data(contentsOf: source.appendingPathComponent(name))
        }
        assets["extract.live.json"] = assets["extract.json"]
        var files = assets.mapValues(LibrarySnapshot.digest)
        assets["render-identity.json"] = try LibrarySnapshot.json([
            "render_mode": "original_zh", "audio_kind": "original_zh", "asr_language": "zh",
            "audio_sha256": try XCTUnwrap(files["output.mp3"]),
            "document_sha256": try XCTUnwrap(files["document.json"]),
            "source_identity_sha256": try XCTUnwrap(files["source-identity.json"]),
            "sidecar_sha256": files.filter { !MediaRevision.requiredFiles.contains($0.key) }
        ])
        files = assets.mapValues(LibrarySnapshot.digest)
        let entries = files.sorted { $0.key < $1.key }.map { "  \"\($0.key)\": \"\($0.value)\"" }
        let revision = LibrarySnapshot.digest(Data(("{\n" + entries.joined(separator: ",\n") + "\n}\n").utf8))
        let path = "objects/" + revision
        let folder = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, data) in assets { try data.write(to: folder.appendingPathComponent(name)) }
        row["media_revision"] = ["sha256": revision, "path": path, "previous_path": "",
                                 "resume_policy": "reset_unmapped", "files": files] as [String: Any]
        try LibrarySnapshot.json(["episodes": [row]]).write(to: root.appendingPathComponent("library.json"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return (LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: docs), folder)
    }

    @MainActor
    func testPlayingOriginalRevokedOnRevisionFailure() async throws {
        try await checkRevocation(paused: false, reason: .revision)
    }

    @MainActor
    func testPausedOriginalCannotResumeOnAudioFailure() async throws {
        try await checkRevocation(paused: true, reason: .audio)
    }

    @MainActor
    private func checkRevocation(paused: Bool, reason: Episode.UnavailableReason) async throws {
        let (library, folder) = try originalLibrary()
        library.reload()
        await library.waitForVerification()
        let episode = try XCTUnwrap(library.episodes.first)
        XCTAssertTrue(episode.isChineseOriginal)
        let player = PlayerModel()
        defer { player.pause() }
        player.open(episode, resumeAt: 0)
        for _ in 0..<200 where !player.pointListenProbeClock.playing {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(player.pointListenProbeClock.playing)
        if paused { player.pause() }
        let asset = folder.appendingPathComponent(reason == .audio ? "output.mp3" : "extract.live.json")
        let bytes = try Data(contentsOf: asset)
        try (bytes + Data([10])).write(to: asset, options: .atomic)
        library.reload()
        await library.waitForVerification()
        let failed = try XCTUnwrap(library.episodes.first)
        XCTAssertEqual(failed.unavailableReason, reason)
        XCTAssertTrue(player.isCurrent(failed))
        XCTAssertEqual(player.isPlaying, !paused)
        let old = player.pointListenTransportState
        XCTAssertNotNil(old.item)
        var landings: [Double?] = []
        if !paused {
            player.seek(to: 20, autoplay: true, keepTransportRunning: true) { landings.append($0) }
        }
        player.open(failed, resumeAt: 0, force: true, autoplay: false)
        XCTAssertEqual(player.currentEpisode?.unavailableReason, reason)
        XCTAssertEqual(player.errorText, reason.rawValue)
        XCTAssertNil(player.pointListenTransportState.item)
        XCTAssertGreaterThan(player.pointListenTransportState.seekID, old.seekID)
        XCTAssertFalse(player.isPlaying)
        player.toggle()
        player.resume()
        try bytes.write(to: asset, options: .atomic)
        library.reload()
        player.open(try XCTUnwrap(library.episodes.first), resumeAt: 0, force: true)
        XCTAssertNil(player.pointListenTransportState.item)
        await library.waitForVerification()
        XCTAssertFalse(player.pointListenProbeClock.playing)
        XCTAssertFalse(player.isPlaying)
        if !paused { XCTAssertEqual(landings, [nil]) }
        let repaired = try XCTUnwrap(library.episodes.first)
        XCTAssertTrue(repaired.isChineseOriginal)
        player.open(repaired, resumeAt: 0, autoplay: false)
        XCTAssertNotNil(player.pointListenTransportState.item)
        XCTAssertNil(player.errorText)
    }

    @MainActor
    func testInvalidOriginalDeclarationRevokesPlayingAndPausedRevision() async throws {
        for paused in [false, true] {
            let (library, folder) = try originalLibrary()
            let root = folder.deletingLastPathComponent().deletingLastPathComponent()
            let catalog = root.appendingPathComponent("library.json")
            library.reload()
            await library.waitForVerification()
            let original = try XCTUnwrap(library.episodes.first)
            XCTAssertTrue(original.isChineseOriginal)
            let player = PlayerModel()
            defer { player.pause() }
            player.open(original, resumeAt: 0)
            for _ in 0..<200 where !player.pointListenProbeClock.playing {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(player.pointListenProbeClock.playing)
            if paused { player.pause() }

            var row = try XCTUnwrap(LibrarySnapshot(Data(contentsOf: catalog)).rows.first)
            row.removeValue(forKey: "language")
            try LibrarySnapshot.json(["episodes": [row]]).write(to: catalog, options: .atomic)
            library.reload()
            let failed = try XCTUnwrap(library.episodes.first)
            XCTAssertEqual(failed.unavailableReason, .revision)
            XCTAssertEqual(failed.audioURL.standardizedFileURL.path, root.standardizedFileURL.path)
            XCTAssertEqual(failed.mediaKey, original.mediaKey)
            XCTAssertFalse(player.isCurrent(failed))
            let item = try XCTUnwrap(player.pointListenTransportState.item)
            var other = failed
            other.mediaRevision = String(repeating: "b", count: 64)
            player.revokeUnavailableEpisode(in: [other], resumeAt: library.resumeSeconds(for:))
            XCTAssertTrue(player.pointListenTransportState.item === item)
            XCTAssertEqual(player.isPlaying, !paused)
            player.revokeUnavailableEpisode(in: library.episodes, resumeAt: library.resumeSeconds(for:))
            XCTAssertEqual(player.currentEpisode?.unavailableReason, .revision)
            XCTAssertEqual(player.errorText, Episode.UnavailableReason.revision.rawValue)
            XCTAssertNil(player.pointListenTransportState.item)
            player.toggle()
            player.resume()
            XCTAssertNil(player.pointListenTransportState.item)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(player.pointListenProbeClock.playing)
        }
    }

    @MainActor
    func testUnverifiedAndDamagedExtractsNeverEnterCacheOrStarJobs() async throws {
        for name in ["extract.json", "extract.live.json"] {
            let (library, folder) = try originalLibrary()
            let asset = folder.appendingPathComponent(name)
            let good = try Data(contentsOf: asset)
            let damaged = good + Data([10]) // still a showable packet, wrong revision digest
            XCTAssertTrue(ExtractDisplay.isShowable(try XCTUnwrap(ExtractPacketDecoding.decode(damaged))))
            try damaged.write(to: asset, options: .atomic)
            let support = folder.deletingLastPathComponent().appendingPathComponent("support")
            let store = ExtractStore(supportRoot: support, starDataWriter: { _, _ in
                XCTFail("unverified star write")
                return false
            }, starDataReader: { _ in nil })
            library.reload()
            let candidate = try XCTUnwrap(library.episodes.first)
            XCTAssertNil(candidate.unavailableReason)
            XCTAssertEqual(candidate.revisionFiles, Episode.originalFiles)
            XCTAssertFalse(candidate.originalVerified)
            store.reloadAll(episodes: [candidate])
            await library.waitForVerification()
            let failed = try XCTUnwrap(library.episodes.first)
            XCTAssertEqual(failed.unavailableReason, .revision)
            let lkg = support.appendingPathComponent("PrivateListenExtractLKG/\(candidate.mediaKey).json")
            for episode in [candidate, failed] {
                store.reloadAll(episodes: [episode])
                store.load(episode: episode)
                store.toggleStar(episode: episode)
                store.star(episode: episode)
                store.reextract(episode: episode, schema: .general)
                store.maybeLightOnFinished(episode: episode, seconds: 90, duration: 90)
                XCTAssertFalse(ExtractStore.hasTranscript(for: episode))
                XCTAssertNil(ExtractStore.readTranscript(for: episode))
                XCTAssertNil(store.lastObservedTranscriptHash(for: episode))
                XCTAssertNil(store.badgeSource(for: episode))
                XCTAssertNil(store.packet(for: episode.mediaKey))
                XCTAssertTrue(store.packets.isEmpty && store.refreshing.isEmpty && store.starred.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: lkg.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent("PrivateListenLocalExtracts").path))
                let reading = await PlayerReading.load(episode)
                XCTAssertNil(reading.packet)
                XCTAssertTrue(reading.lines.isEmpty)
            }
            try good.write(to: asset, options: .atomic)
            library.reload()
            await library.waitForVerification()
            let verified = try XCTUnwrap(library.episodes.first)
            XCTAssertTrue(verified.isChineseOriginal)
            store.syncOriginalVerification([verified])
            XCTAssertNotNil(store.packet(for: verified.mediaKey))
            XCTAssertEqual(ExtractStore.readTranscript(for: verified), "核验后可读正文")
            let saved = try Data(contentsOf: lkg)
            let cold = ExtractStore(supportRoot: support)
            for cache in [store, cold] {
                cache.syncOriginalVerification([candidate])
                cache.reloadAll(episodes: [failed])
                XCTAssertNil(cache.packet(for: verified.mediaKey))
                XCTAssertNil(cache.packets[verified.mediaKey])
                XCTAssertEqual(try Data(contentsOf: lkg), saved)
            }
        }
    }

    @MainActor
    func testCatalogFallbackBlocksChangedOriginalExtractBeforeAndAfterVerification() async throws {
        let (library, folder) = try originalLibrary()
        let root = folder.deletingLastPathComponent().deletingLastPathComponent()
        let catalog = root.appendingPathComponent("library.json")
        let asset = folder.appendingPathComponent("extract.json")
        let support = root.appendingPathComponent("support")
        let store = ExtractStore(supportRoot: support)
        library.reload()
        await library.waitForVerification()
        let original = try XCTUnwrap(library.episodes.first)
        XCTAssertTrue(original.isChineseOriginal)
        let key = original.mediaKey
        store.reloadAll(episodes: library.episodes)
        let packet = try XCTUnwrap(store.packet(for: key))
        let lkg = support.appendingPathComponent("PrivateListenExtractLKG/\(key).json")
        let saved = try Data(contentsOf: lkg)
        let good = try Data(contentsOf: asset)
        let catalogBytes = try Data(contentsOf: catalog)
        try Data("{".utf8).write(to: catalog, options: .atomic)
        library.reload()
        XCTAssertTrue(library.catalogLoadFailed)
        store.reloadAll(episodes: library.episodes)
        XCTAssertEqual(store.packet(for: key), packet)

        var changed = try XCTUnwrap(ExtractPacketDecoding.decode(good))
        changed.mode = .deep
        changed.summaryLine = "未经当前修订核验的新提炼摘要"
        let bytes = try JSONEncoder().encode(changed)
        let decoded = try XCTUnwrap(ExtractPacketDecoding.decode(bytes))
        XCTAssertEqual(decoded.status, .ready)
        XCTAssertEqual(decoded.mode, .deep)
        XCTAssertTrue(ExtractDisplay.isShowable(decoded))
        XCTAssertEqual(decoded.transcriptHash, packet.transcriptHash)
        XCTAssertNotEqual(decoded.summaryLine, packet.summaryLine)
        try bytes.write(to: asset, options: .atomic)
        library.reload()
        XCTAssertTrue(library.catalogLoadFailed)
        let pending = try XCTUnwrap(library.episodes.first)
        XCTAssertEqual(pending.mediaKey, key)
        XCTAssertNil(pending.unavailableReason)
        XCTAssertFalse(pending.originalVerified)
        store.syncOriginalVerification(library.episodes)
        store.reloadAll(episodes: library.episodes)
        func assertBlocked() throws {
            XCTAssertNil(store.packet(for: key))
            XCTAssertNil(store.packets[key])
            XCTAssertEqual(try Data(contentsOf: lkg), saved)
            store.load(episode: original)
            XCTAssertNil(store.packet(for: key))
            XCTAssertNil(store.packets[key])
            XCTAssertEqual(try Data(contentsOf: lkg), saved)
        }
        try assertBlocked()
        await library.waitForVerification()
        XCTAssertEqual(library.episodes.first?.unavailableReason, .revision)
        store.syncOriginalVerification(library.episodes)
        try assertBlocked()
        store.syncOriginalVerification([original])
        store.reloadAll(episodes: [original])
        try assertBlocked()

        try good.write(to: asset, options: .atomic)
        try catalogBytes.write(to: catalog, options: .atomic)
        library.reload()
        await library.waitForVerification()
        XCTAssertTrue(try XCTUnwrap(library.episodes.first).isChineseOriginal)
        store.load(episode: original)
        XCTAssertNil(store.packet(for: key))
        store.syncOriginalVerification(library.episodes)
        XCTAssertEqual(store.packet(for: key), packet)
        XCTAssertEqual(try Data(contentsOf: lkg), saved)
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
