import Combine
import SwiftUI
import XCTest
@testable import PrivateListen

@MainActor
final class ScrollSmoothnessP1Tests: XCTestCase {
    private let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures")

    private func fixture() throws -> Episode {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("point-listen/episodes/point-listen-isolated"), to: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return Episode(id: "point-listen-isolated", title: "播客 · 样例", guests: [], lensIds: [],
                       createdAt: .distantPast, durationSec: 90,
                       audioURL: root.appendingPathComponent("output.mp3"), downloading: false)
    }

    private func defaults() -> UserDefaults {
        let name = "ScrollP1." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func change(_ episode: Episode, _ file: String, _ edit: (inout [String: Any]) -> Void) throws {
        let url = try XCTUnwrap(episode.publishedAsset(file))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
    }

    private func reload(_ store: ExtractStore, _ episodes: [Episode]) async {
        store.reloadAllAsync(episodes: episodes)
        await store.waitForBadgesForTesting()
    }

    func testT1BadgeCountsLegacyFallbackAndInvalidBindings() async throws {
        let e = try fixture()
        let store = ExtractStore(supportRoot: nil)
        await store.loadAsyncAndWait(episode: e)
        XCTAssertEqual(store.currentBadge(for: e), "5 要点")
        try FileManager.default.removeItem(at: XCTUnwrap(e.publishedAsset("point-listen.json")))
        await reload(store, [e])
        XCTAssertEqual(store.currentBadge(for: e), "5 要点")
        for fault in ["audio_sha256", "span", "transcript_hash", "time", "stale", "original", "badMP3", "otherMP3"] {
            var sample = try fixture()
            switch fault {
            case "original": sample.audioKind = "original_zh"
            case "badMP3": try Data("broken".utf8).write(to: sample.audioURL)
            case "otherMP3":
                try Data(contentsOf: fixtures.appendingPathComponent("article-listen/kin-mini/audio/output.mp3"))
                    .write(to: sample.audioURL, options: .atomic)
            case "stale", "transcript_hash":
                try change(sample, "extract.json") {
                    if fault == "stale" { $0["status"] = "stale" }
                    else { $0[fault] = "0123456789abcdef" }
                }
            default:
                try change(sample, "point-listen.json") { object in
                    if fault == "audio_sha256" { object[fault] = String(repeating: "f", count: 64); return }
                    var rows = object["viewpoints"] as! [[String: Any]]
                    for i in rows.indices {
                        if fault == "span" { rows[i]["span"] = "错句" }
                        else { rows[i]["t_start"] = 500; rows[i]["t_end"] = 510 }
                    }
                    object["viewpoints"] = rows
                }
            }
            let isolated = ExtractStore(supportRoot: nil)
            await reload(isolated, [sample])
            XCTAssertNil(isolated.currentBadge(for: sample), fault)
        }
    }

    func testT1KinMiniDuplicateDestinations() async throws {
        var e = try fixture()
        e.title = "长文 · 样例"
        e.durationSec = 3
        let kin = fixtures.appendingPathComponent("article-listen/kin-mini/audio")
        let bytes = try Data(contentsOf: kin.appendingPathComponent("output.mp3"))
        try bytes.write(to: e.audioURL, options: .atomic)
        let timeline = try JSONSerialization.jsonObject(with: Data(contentsOf: kin.appendingPathComponent("timeline.json"))) as! [String: Any]
        let segments = (timeline["chapters"] as! [[String: Any]]).map { chapter -> [String: Any] in
            let start = chapter["start_seconds"] as! Double
            return ["zh": (chapter["title"] as! String) + "。这是章节对应的正文内容。", "t_start": start, "t_end": start + 1]
        }
        let transcript: [String: Any] = ["segments": segments, "timeline": "output.mp3.seconds",
                                         "audio_sha256": LibrarySnapshot.digest(bytes)]
        let hash = try XCTUnwrap(TranscriptFingerprint.bodyHash(fromTranscriptObject: transcript))
        try change(e, "transcript_zh.json") { $0 = transcript }
        var claims: [[String: Any]] = []
        var rows: [[String: Any]] = []
        for i in 1...2 {
            for suffix in ["a", "b"] {
                let id = "\(i)" + suffix
                let text = segments[i]["zh"] as! String
                claims.append(["id": id, "text": text, "span": text, "t_start": i, "t_end": i + 1,
                               "attrs": ["chapter_id": "\(i)", "chapter_title": text], "status": "confirmed"])
                rows.append(["id": id, "viewpoint_text": text, "span": text, "t_start": i, "t_end": i + 1,
                             "source_kind": "claim", "source_point_id": id])
            }
        }
        try change(e, "extract.json") { $0["transcript_hash"] = hash; $0["claims"] = claims }
        try change(e, "point-listen.json") {
            $0["transcript_hash"] = hash
            $0["audio_sha256"] = LibrarySnapshot.digest(bytes)
            $0["viewpoints"] = rows
        }
        let store = ExtractStore(supportRoot: nil)
        for prefix in ["播客", "长文", "星图", "书"] {
            e.title = prefix + " · 样例"
            await reload(store, [e])
            XCTAssertEqual(store.currentBadge(for: e), prefix == "播客" ? "2 要点" : "2 小节", prefix)
        }
    }

    func testT2ColdWarmTimerAndReplacementHashes() async throws {
        let e = try fixture()
        let root = e.audioURL.deletingLastPathComponent()
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        let first = ExtractStore(supportRoot: root)
        await reload(first, [e])
        let verifier = PlayerReading.transcriptAudioVerifierForTesting
        XCTAssertGreaterThan(verifier.hashComputeCount, 0)
        XCTAssertFalse(verifier.hashedOnMainThread)
        XCTAssertEqual(first.currentBadge(for: e), "5 要点")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("PrivateListenBadgeCache/badges-v1.json").path))
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        let cold = ExtractStore(supportRoot: root)
        XCTAssertNil(cold.currentBadge(for: e))
        let signal = cold.badgeSignal(for: e)
        XCTAssertNil(signal.text)
        for _ in 0..<3 { await reload(cold, [e]); XCTAssertEqual(signal.text, "5 要点") }
        let hot = PlayerReading.transcriptAudioVerifierForTesting
        print("P1 badge cold=\(verifier.hashComputeCount) hot=\(hot.hashComputeCount) main=\(verifier.hashedOnMainThread || hot.hashedOnMainThread)")
        XCTAssertEqual(hot.hashComputeCount, 0)
        XCTAssertFalse(hot.hashedOnMainThread)
        for file in ["output.mp3", "transcript_zh.json", "point-listen.json"] {
            let url = root.appendingPathComponent(file)
            try Data(contentsOf: url).write(to: url, options: .atomic)
            PlayerReading.resetTranscriptAudioVerifierForTesting()
            await reload(cold, [e])
            XCTAssertGreaterThan(PlayerReading.transcriptAudioVerifierForTesting.hashComputeCount, 0, file)
            XCTAssertFalse(PlayerReading.transcriptAudioVerifierForTesting.hashedOnMainThread)
            XCTAssertEqual(signal.text, "5 要点")
        }
        try Data("bad".utf8).write(to: e.audioURL, options: .atomic)
        let replaced = ExtractStore(supportRoot: root)
        XCTAssertNil(replaced.currentBadge(for: e))
        await reload(replaced, [e])
        XCTAssertNil(replaced.currentBadge(for: e))
        await cold.loadAsyncAndWait(episode: e)
        XCTAssertNil(signal.text)
    }

    func testT2LegacyCompanionStampAndNegativeCache() async throws {
        var e = try fixture()
        let legacy = try fixture()
        try change(legacy, "transcript_zh.json") { $0.removeValue(forKey: "audio_sha256") }
        e.revisionFiles = ["output.mp3", "extract.json", "point-listen.json"]
        e.legacyCompanions = .init(folder: legacy.audioURL.deletingLastPathComponent(),
                                   audioDigest: LibrarySnapshot.digest(try Data(contentsOf: legacy.audioURL)),
                                   declaredFiles: e.revisionFiles!)
        let root = e.audioURL.deletingLastPathComponent()
        let store = ExtractStore(supportRoot: root)
        await reload(store, [e])
        XCTAssertEqual(store.currentBadge(for: e), "5 要点")
        try Data("bad legacy".utf8).write(to: legacy.audioURL, options: .atomic)
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        let cold = ExtractStore(supportRoot: root)
        await reload(cold, [e])
        XCTAssertNil(cold.currentBadge(for: e))
        XCTAssertGreaterThan(PlayerReading.transcriptAudioVerifierForTesting.hashComputeCount, 0)
        XCTAssertFalse(PlayerReading.transcriptAudioVerifierForTesting.hashedOnMainThread)
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        let negative = ExtractStore(supportRoot: root)
        await reload(negative, [e])
        XCTAssertNil(negative.currentBadge(for: e))
        XCTAssertEqual(PlayerReading.transcriptAudioVerifierForTesting.hashComputeCount, 0)
    }

    func testT3IsolationRevocationAndConcurrentReload() async throws {
        let a = try fixture()
        var b = try fixture()
        b.id = "other"
        for file in ["extract.json", "point-listen.json"] { try change(b, file) { $0["work_id"] = b.id } }
        let store = ExtractStore(supportRoot: nil)
        let signals = (0..<100).map { i -> EpisodeBadgeSignal in
            var e = a
            if i != 0 { e.id = "other-\(i)" }
            return store.badgeSignal(for: e)
        }
        var changed: [Int] = []
        let tokens = signals.enumerated().map { i, signal in signal.objectWillChange.sink { changed.append(i) } }
        defer { tokens.forEach { $0.cancel() } }
        store.reloadAllAsync(episodes: [a,b])
        await store.loadAsyncAndWait(episode: a)
        await store.waitForBadgesForTesting()
        XCTAssertEqual(changed, [0])
        XCTAssertEqual(store.currentBadge(for: b), "5 要点")
        var broadcasts = 0
        let observer = store.objectWillChange.sink { broadcasts += 1 }
        defer { observer.cancel() }
        var closed = a
        closed.downloading = true
        store.syncOriginalVerificationAsync([closed])
        XCTAssertNil(signals[0].text)
        await reload(store, [a])
        XCTAssertEqual(broadcasts, 0)
        let old = try XCTUnwrap(store.packet(for: a.mediaKey))
        try change(a, "extract.json") { $0["summary_line"] = "新摘要" }
        await reload(store, [a])
        let new = try XCTUnwrap(store.packet(for: a.mediaKey))
        XCTAssertEqual(old.packetId, new.packetId)
        XCTAssertNotEqual(ExtractStore.packetDigest(for: old), ExtractStore.packetDigest(for: new))
        var revoked = a
        revoked.audioKind = "original_zh"
        store.reloadAllAsync(episodes: [a,b])
        store.syncOriginalVerificationAsync([revoked])
        XCTAssertNil(signals[0].text)
        XCTAssertNil(store.currentBadge(for: a))
        await store.waitForBadgesForTesting()
        XCTAssertNil(signals[0].text)
        await reload(store, [a])
        XCTAssertNotNil(signals[0].text)
        try change(a, "extract.json") { $0["status"] = "stale" }
        store.load(episode: a)
        XCTAssertNil(signals[0].text)
        XCTAssertNil(store.currentBadge(for: a))
        closed.audioURL = URL(fileURLWithPath: "/missing")
        closed.pendingTranscript = .package(id: a.id, duration: 90, count: 1)
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: closed, isPlayableNow: false).kind, .downloading)
        closed.downloading = false
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: closed, isPlayableNow: true).kind, .pendingSample)
        XCTAssertEqual(EpisodeContentStatus.resolve(episode: closed, isPlayableNow: false).kind, .unavailableAudio)
    }

    func testT4OrderedChannelsManualFailuresAndExitLatency() throws {
        let e = try fixture()
        for action in ["dismiss", "ack", "exit", "writeFailure", "readFailure", "finish", "switch"] {
            let d = defaults()
            let queue = DispatchQueue(label: "P1." + action)
            let library = LibraryStore(defaults: d, loadLibraryOnInit: false, documentsDirectory: nil,
                progressDataWriter: { data, key in
                    if action == "writeFailure" { return false }
                    d.set(data, forKey: key)
                    return true
                }, progressDataReader: { action == "readFailure" ? nil : d.data(forKey: $0) },
                persistenceQueue: queue)
            if action == "ack" { library.dismissContinue(e.id) }
            let gate = DispatchSemaphore(value: 0)
            queue.async { gate.wait() }
            library.remember(episode: e, seconds: 15, duration: 90, persistMode: .background)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.015) { gate.signal() }
            switch action {
            case "dismiss": library.dismissContinue(e.id)
            case "ack": library.acknowledgeContinue(e)
            case "exit": library.remember(episode: e, seconds: 15.8, duration: 90)
            case "switch":
                library.remember(id: "B", seconds: 12, duration: 90, persistMode: .background)
                library.remember(id: "B", seconds: 14, duration: 90)
            default: XCTAssertEqual(library.markFinished(e), action == "finish")
            }
            library.flushPersistenceForTesting()
            let data = try XCTUnwrap(d.data(forKey: "PrivateListen.progress"))
            let map = try JSONDecoder().decode([String: LibraryStore.ListenMark].self, from: data)
            let mark = try XCTUnwrap(map[e.id])
            XCTAssertEqual(mark.seconds, action == "exit" ? 15.8 : 15, action)
            XCTAssertEqual(mark.finished, action == "finish", action)
            XCTAssertEqual(library.isFinished(e), action == "finish")
            if action == "finish" { XCTAssertEqual(mark.finishedSource, .manual) }
            if action == "switch" { XCTAssertEqual(map["B"]?.seconds, 14) }
        }
        let store = LibraryStore(defaults: defaults(), loadLibraryOnInit: false)
        store.remember(episode: e, seconds: 5, duration: 90)
        let start = CACurrentMediaTime()
        store.remember(episode: e, seconds: 6, duration: 90)
        let elapsed = 1000 * (CACurrentMediaTime() - start)
        print("P1 immediate ms=\(elapsed)")
        XCTAssertLessThan(elapsed, 10)
    }

    func testT5ShortExitColdRecoveryPeriodicAndClip() throws {
        let a = try fixture()
        var b = a
        b.id = "B"
        let d = defaults()
        let documents = a.audioURL.deletingLastPathComponent()
        let catalog = documents.appendingPathComponent("中文播客私人库")
        let rows: [[String: Any]] = try [a, b].map { episode in
            let folder = catalog.appendingPathComponent("episodes/\(episode.id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: episode.audioURL, to: folder.appendingPathComponent("output.mp3"))
            return ["id": episode.id, "title": episode.title, "duration_sec": 90]
        }
        try JSONSerialization.data(withJSONObject: ["episodes": rows]).write(to: catalog.appendingPathComponent("library.json"))
        let library = LibraryStore(defaults: d, documentsDirectory: documents)
        XCTAssertEqual(library.episodes.count, 2)
        library.remember(episode: b, seconds: 40, duration: 90)
        let player = PlayerModel()
        defer { player.onProgress = nil; player.pause() }
        var calls: [Bool] = []
        player.onProgress = { [weak player] _, seconds, duration, finished in
            let periodic = player?.isPeriodicCheckpointInProgress == true
            calls.append(periodic)
            return library.remember(episode: a, seconds: seconds, duration: duration, finished: finished,
                                    persistMode: periodic ? .background : .immediate)
        }
        player.open(a, resumeAt: 0, autoplay: false)
        XCTAssertFalse(player.checkpoint())
        XCTAssertEqual(library.continueEntries(in: [a,b]).first?.id, b.id)
        func tick(_ t: Double) { player.applyObservedTimeUpdate(seconds: t, itemDuration: 90, isPlaying: true) }
        tick(0)
        let revision = library.shelfStateRevision
        tick(0.5)
        XCTAssertEqual(library.shelfStateRevision, revision + 1)
        XCTAssertEqual(library.continueEntries(in: library.episodes).first?.id, a.id)
        tick(3.9)
        XCTAssertTrue(player.checkpoint())
        XCTAssertEqual(calls, [true, false])
        XCTAssertEqual(library.continueEntries(in: [a,b]).first?.id, a.id)
        let bytes = try XCTUnwrap(d.data(forKey: "PrivateListen.progress"))
        XCTAssertEqual(try JSONDecoder().decode([String: LibraryStore.ListenMark].self, from: bytes)[a.id]?.seconds, 3.9)
        let cold = LibraryStore(defaults: d, documentsDirectory: documents)
        XCTAssertEqual(cold.continueEntries(in: cold.episodes).first?.id, a.id)
        XCTAssertEqual(cold.resumeSeconds(for: a), 3.9)
        tick(10)
        var broadcasts = 0
        let token = library.objectWillChange.sink { broadcasts += 1 }
        defer { token.cancel() }
        for t in [15.0,20,25] { tick(t) }
        XCTAssertEqual(calls.filter { $0 }.count, 5)
        XCTAssertEqual(broadcasts, 0)
        let before = calls.count
        player.playClip(from: 10, to: 20)
        tick(11)
        tick(42)
        player.pause()
        XCTAssertFalse(player.checkpoint())
        XCTAssertEqual(calls.count, before)
        library.flushPersistenceForTesting()
    }

    func testT5ReplayDismissAndSameAudioAlias() throws {
        var a = try fixture()
        var b = a
        b.id = "B"
        a.mediaRevision = String(repeating: "a", count: 64)
        var migrated = a
        migrated.mediaRevision = String(repeating: "b", count: 64)
        let sha = String(repeating: "c", count: 64)
        let library = LibraryStore(defaults: defaults(), loadLibraryOnInit: false,
                                   revisionAudioSHAByMediaKey: [a.mediaKey: sha, migrated.mediaKey: sha])
        library.remember(episode: b, seconds: 40, duration: 90)
        XCTAssertTrue(library.markFinished(a))
        library.remember(episode: a, seconds: 3.8, duration: 90, finished: false)
        XCTAssertEqual(library.continueEntries(in: [migrated,b]).first?.seconds, 3.8)
        library.dismissContinue(a.id)
        XCTAssertEqual(library.continueEntries(in: [migrated,b]).first?.id, b.id)
        library.acknowledgeContinue(migrated)
        library.remember(episode: migrated, seconds: 4.1, duration: 90, finished: false)
        XCTAssertEqual(library.continueEntries(in: [migrated,b]).first?.seconds, 4.1)
    }

    func testT6PeriodicCostAndClock() async throws {
        var e = try fixture()
        e.durationSec = 630
        let library = LibraryStore(defaults: defaults(), loadLibraryOnInit: false)
        library.remember(episode: e, seconds: 5, duration: 630)
        let player = PlayerModel()
        player.open(e, resumeAt: 0, autoplay: false)
        defer { player.pause() }
        let row = ContinueListeningSection.Row(episode: e, item: try XCTUnwrap(library.continueEntries(in: [e]).first), playing: true)
        let card = ContinueListeningCardRow(row: row, clock: player.clock, onPlay: { _ in }, onDismiss: { _ in })
        var changes = 0
        let token = library.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        var timings: [Double] = []
        for t in [10.0,15,20,25] {
            let start = CACurrentMediaTime()
            library.remember(episode: e, seconds: t, duration: 630, persistMode: .background)
            timings.append((CACurrentMediaTime() - start) * 1000)
        }
        print("P1 periodic ms=\(timings) broadcasts=\(changes)")
        XCTAssertLessThan(try XCTUnwrap(timings.max()), 1)
        var cardLabel: String?
        var rowLabel: String?
        ContinueListeningCardRow.onRender = { cardLabel = $0 }
        LibraryEpisodeMetaLine.onRender = { rowLabel = $0 }
        defer { ContinueListeningCardRow.onRender = nil; LibraryEpisodeMetaLine.onRender = nil }
        let line = LibraryEpisodeMetaLine(base: .init(primaryEmphasized: "播放中", segments: ["播放中"]),
                                          badgeSignal: EpisodeBadgeSignal(), clock: player.clock, duration: 630)
        let hosted = host(NavigationStack { VStack { card; line } })
        try await Task.sleep(for: .milliseconds(300))
        var labels = Set<String>()
        for t in [55.0,65,125] {
            player.applyObservedTimeUpdate(seconds: t, itemDuration: 630, isPlaying: false)
            let label = card.remaining(at: player.clock.seconds)
            XCTAssertEqual(label, EpisodeDisplayFormatter.formattedRemaining(seconds: t, duration: 630))
            try await Task.sleep(for: .milliseconds(100))
            hosted.view.layoutIfNeeded()
            XCTAssertEqual(cardLabel, label)
            XCTAssertEqual(rowLabel, "播放中 · \(label)")
            labels.insert(label)
        }
        XCTAssertEqual(labels.count, 3)
        XCTAssertEqual(changes, 0)
        library.flushPersistenceForTesting()
    }

    func testT6RouteAndVerificationState() throws {
        var route = try fixture()
        route.originalVerified = true
        var other = route
        other.mediaRevision = "different"
        XCTAssertEqual(PlayerView.resolveRouteEpisode(route, in: [other]).mediaKey, route.mediaKey)
        other.unavailableReason = .revision
        XCTAssertEqual(PlayerView.resolveRouteEpisode(route, in: [other]).unavailableReason, .revision)
        XCTAssertNil(PlayerView.resolveRouteEpisode(other, in: [route]).unavailableReason)
        let edits: [(inout Episode) -> Void] = [
            { $0.originalVerified = false }, { $0.audioKind = "original_zh" }, { $0.language = "zh" },
            { $0.transcriptStatus = "machine_transcribed" }, { $0.contentType = "article_listen" },
            { $0.legacyCompanions = .init(folder: route.audioURL, audioDigest: "digest", declaredFiles: []) },
            { $0.revisionFiles = [] }, { $0.hasChineseRenderSidecar = true }, { $0.downloading = true },
            { $0.artworkFile = "cover.png" }, { $0.pendingTranscript = .invalid }, { $0.durationSec = 42 }
        ]
        for edit in edits {
            var updated = route
            edit(&updated)
            let resolved = PlayerView.resolveRouteEpisode(route, in: [updated])
            XCTAssertFalse(route.hasSamePlayerPresentationAndVerificationState(as: resolved))
        }
    }

    func testT7VisibilityAndMeasuredClearance() {
        let model = ContinueCardVisibility()
        var changes = 0
        let token = model.objectWillChange.sink { changes += 1 }
        defer { token.cancel() }
        for visible in [true,false,false,true,true] { model.setVisible(visible) }
        XCTAssertEqual(changes, 2)
        for (size, expected) in [(DynamicTypeSize.large, 92.0), (.xxLarge, 124), (.accessibility5, 168)] {
            let base = LibraryView.baseClearance(size)
            XCTAssertEqual(base, CGFloat(expected))
            for height in [CGFloat(0),72,247.5,0] {
                let effective = base + LibraryView.extraClearance(height: height, base: base)
                XCTAssertEqual(effective, height > base ? 260 : base)
            }
        }
    }

    private func host<V: View>(_ view: V) -> UIHostingController<V> {
        let host = UIHostingController(rootView: view)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        addTeardownBlock { @MainActor in window.isHidden = true; window.rootViewController = nil }
        return host
    }

    func testT8HostedRowsWeakSignalsAndReadingContext() async throws {
        let e = try fixture()
        var reading = await PlayerReading.load(e)
        reading.prepareDisplay()
        let player = PlayerModel()
        player.open(e, resumeAt: 0, autoplay: false)
        defer { player.pause(); CaptionLineRow.onRender = nil }
        let store = ActiveCaptionStore()
        store.bind(clock: player.clock)
        store.update(reading: reading, duration: 90)
        player.applyObservedTimeUpdate(seconds: 3.3, itemDuration: 90, isPlaying: false)
        XCTAssertEqual(store.activeID, "paragraph-0")
        weak var released: CaptionRowActiveSignal?
        do { let ephemeral = store.signal(for: "temporary"); released = ephemeral }
        XCTAssertNil(released)
        let signals = (0..<300).map { store.signal(for: "paragraph-\($0)") }
        var changes: [Int] = []
        let tokens = signals.enumerated().map { i, signal in signal.objectWillChange.sink { changes.append(i) } }
        defer { tokens.forEach { $0.cancel() } }
        var renders: [Int: Int] = [:]
        CaptionLineRow.onRender = { renders[$0, default: 0] += 1 }
        var opened: String?
        func row(_ i: Int, _ version: Int, _ original: String) -> CaptionLineRow {
            let context = CaptionRowContext(episodeMediaKey: e.mediaKey, readingVersion: version,
                mediaGeneration: 0, anchor: "paragraph-\(i)", hasHours: false, canHighlight: true,
                jumpBlocked: false, jumpHint: "", searchQuery: "", focusedHit: nil)
            let line = PlayerReading.Line(id: "\(i)", displayText: "相同正文", originalText: original,
                                          start: 3, end: 4, isSeekable: true)
            return CaptionLineRow(context: context, index: i, text: line.displayText, seekSeconds: line.seekSeconds,
                                  formattedTime: "0:03", signal: signals[i], onJump: {},
                                  onOpenSheet: { opened = line.originalText })
        }
        let rows = (0..<5).map { row($0, 1, "before") }
        let controller = host(VStack { ForEach(rows.indices, id: \.self) { rows[$0].equatable() } })
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(renders.count, 5)
        renders = [:]
        player.applyObservedTimeUpdate(seconds: 18.6, itemDuration: 90, isPlaying: false)
        try await Task.sleep(for: .milliseconds(120))
        controller.view.layoutIfNeeded()
        print("P1 hosted renders=\(renders)")
        XCTAssertEqual(changes, [0,1])
        XCTAssertEqual(Set(renders.keys), [0,1])
        let updated = row(1, 2, "after")
        XCTAssertNotEqual(rows[1], updated)
        updated.onOpenSheet()
        XCTAssertEqual(opened, "after")
        store.setPaused(true)
        player.applyObservedTimeUpdate(seconds: 37.25, itemDuration: 90, isPlaying: false)
        XCTAssertTrue(signals[1].isActive)
        store.setPaused(false)
        XCTAssertTrue(store.signal(for: "paragraph-2").isActive)
    }

    func testT8RealCaptionsPaneSwitch() async throws {
        let e = try fixture()
        let root = e.audioURL.deletingLastPathComponent()
        var reading = await PlayerReading.load(e)
        reading.prepareDisplay()
        let player = PlayerModel()
        // A fresh simulator can deliver AVPlayer's initial zero after the first synthetic tick.
        // Establish a real paused landing on line 0 before measuring the 0 -> 1 transition.
        player.open(e, resumeAt: 3.3, autoplay: false)
        defer { player.pause() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !player.debugPositionTrusted && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(player.debugPositionTrusted)
        XCTAssertNil(player.errorText)
        player.applyObservedTimeUpdate(seconds: 3.3, itemDuration: 90, isPlaying: false)
        let pane = EpisodeCaptionsPane(episode: e, player: player, reading: reading,
            availability: PlaybackAvailability(isPlayable: true, isAudioCurrent: true),
            captionVisibility: CaptionVisibilityTracker(), isVisible: true, isFinished: false,
            recordsOnOpen: false, picksDismissed: true, pickRefusalMessage: nil,
            search: .constant(.init()), readingVersion: 1, pageReady: true,
            sheetPresented: false, choosingSpeed: false, draft: player.noteDraft(for: e.id),
            scrollController: CaptionScrollFollowController(),
            isEditingListenNote: .constant(false), pendingSentenceQuote: .constant(nil),
            scrollToNoteToken: 0, scrollToNodeID: .constant(nil), scrollToParagraphIndex: .constant(nil),
            onJumpNode: {_,_ in}, onJumpLine: {_,_ in}, onJumpPick: {_,_ in},
            onDismissPicks: {}, onJumpSeconds: {_ in}, onOpenNodeSheet: {_,_,_ in},
            onOpenLineSheet: {_,_,_ in}, onSelectSearchHit: {_ in}, onScrollToListenNote: {})
            .environmentObject(LibraryStore(defaults: defaults(), loadLibraryOnInit: false))
            .environmentObject(ListenNoteStore(directory: root))
            .environmentObject(ListenAlongNoteStore(directory: root))
        var renders: [Int: Int] = [:]
        CaptionLineRow.onRender = { renders[$0, default: 0] += 1 }
        defer { CaptionLineRow.onRender = nil }
        let controller = host(pane)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(Set(renders.keys), Set(0..<5))
        XCTAssertEqual(reading.activeCaptionAnchor(at: player.clock.seconds, duration: 90), "paragraph-0")
        renders.removeAll()
        player.applyObservedTimeUpdate(seconds: 18.6, itemDuration: 90, isPlaying: false)
        try await Task.sleep(for: .milliseconds(120))
        controller.view.layoutIfNeeded()
        print("P1 real hosted pane rows", renders)
        XCTAssertEqual(Set(renders.keys), [0,1])
    }

    func testT9ScrollIntentSeekTicketsAndAlignment() {
        let c = CaptionScrollFollowController()
        var count = 0
        let token = c.uiState.objectWillChange.sink { count += 1 }
        defer { token.cancel() }
        c.userDidScroll()
        XCTAssertEqual(count, 1)
        count = 0
        for _ in 0..<20 { c.setScrolling(true); c.userDidScroll(); c.setScrolling(false) }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(c.state.readingIntent, 21)
        c.returnToCurrent()
        XCTAssertTrue(c.uiState.isFollowing)
        XCTAssertEqual(c.uiState.seekScrollToken, 0)
        var state = c.state
        let ticket = state.beginSeek()
        c.replaceState(state)
        c.userDidScroll()
        state = c.state
        XCTAssertFalse(state.finish(ticket, success: true))
        let older = state.beginSeek()
        let newer = state.beginSeek()
        XCTAssertFalse(state.finish(older, success: true))
        XCTAssertTrue(state.finish(newer, success: true))
        state.resumeFollowingAfterUserSeek(atAnchor: nil)
        c.setScrolling(true)
        c.replaceState(state)
        XCTAssertEqual(c.uiState.seekScrollToken, 1)
        XCTAssertEqual(c.uiState.alignmentCheckToken, 0)
        c.setScrolling(false)
        XCTAssertEqual(c.uiState.alignmentCheckToken, 1)
        c.markAutoScrolled("A")
        XCTAssertFalse(c.state.shouldAutoScroll(to: "A"))
    }

    func testT9BridgeSpeedAndTabReturn() async throws {
        let c = CaptionScrollFollowController()
        let active = ActiveCaptionStore()
        let visibility = CaptionPaneLiveVisibility()
        var calls = 0
        func bridge(_ speed: Bool, _ visible: Bool) -> CaptionAutoFollowBridge {
            CaptionAutoFollowBridge(activeCaption: active, followUI: c.uiState, controller: c,
                externalAutoFollowAllowed: visible && !speed, choosingSpeed: speed,
                isVisible: visible, liveVisibility: visibility) { calls += 1 }
        }
        let controller = host(bridge(true, true))
        try await Task.sleep(for: .milliseconds(100))
        controller.rootView = bridge(false, true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(calls, 1)
        controller.rootView = bridge(false, false)
        try await Task.sleep(for: .milliseconds(100))
        controller.rootView = bridge(false, true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(calls, 2)
        c.userDidScroll()
        c.returnToCurrent()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(calls, 2)
    }

    func testT10GuideRealWidthAndSnapshotIdentity() {
        let text = String(repeating: "这段中文需要完整显示并保留最后一行。", count: 9)
        let reason = "本条暂不支持跳听"
        let item = GuideDisplayRow(row: ListenViewpoint(id: "A", viewpointText: text), displayTitle: text,
                                   pointID: "A", timeLabel: nil, refusalReason: reason)
        func row(_ id: UUID, _ starred: Bool) -> GuideTimelineRow {
            GuideTimelineRow(snapshotID: id, episodeMediaKey: "episode", item: item, isStarred: starred,
                             isFirst: true, isLast: true, playbackJumpBlocked: false,
                             playbackBlockedReason: nil, showRefusalReason: true, onJump: {}, onStar: {})
        }
        let id = UUID()
        XCTAssertNotEqual(row(id, false), row(UUID(), false))
        XCTAssertNotEqual(row(id, false), row(id, true))
        let width = 320 - 2 * WarmPaperLayout.pageMargin
        let net = width - 8 - 14 - 8 - 44
        for size in [DynamicTypeSize.large, .accessibility3] {
            let reference = VStack(alignment: .leading, spacing: 6) {
                Text(reason).font(WarmPaperFont.meta())
                Text(text).font(WarmPaperFont.readingBody()).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
            }.dynamicTypeSize(size)
            let full = UIHostingController(rootView: reference).sizeThatFits(in: CGSize(width: net, height: 10000))
            XCTAssertGreaterThan(full.height, 100)
            for star in [true,false] {
                let actual = UIHostingController(rootView: row(id, star).dynamicTypeSize(size))
                    .sizeThatFits(in: CGSize(width: width, height: 10000))
                XCTAssertGreaterThanOrEqual(actual.height + 1, full.height)
                XCTAssertLessThanOrEqual(actual.width, width + 1)
            }
        }
    }
}
