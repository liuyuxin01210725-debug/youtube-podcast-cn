import Combine
import XCTest
@testable import PrivateListen

@MainActor
final class ScrollAntiRegressTests: XCTestCase {
    private let fm = FileManager.default
    private let fixture = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/point-listen/episodes/point-listen-isolated")

    private func scratch() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func defaults() -> UserDefaults {
        let name = "ScrollAR." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private func libraryRoot(_ docs: URL) -> URL {
        docs.appendingPathComponent("中文播客私人库", isDirectory: true)
    }

    private func row(_ id: String) -> [String: Any] {
        ["id": id, "title": "播客 · " + id, "file": "output.mp3", "duration_sec": 90]
    }

    // Keep the fixture's real playable audio, point bindings and transcript fingerprint.
    private func files(_ id: String, article: Bool = false) throws -> [String: Data] {
        var files = ["episode.json": try LibrarySnapshot.json(row(id)),
                     "document.json": Data("{}".utf8), "source-identity.json": Data("{}".utf8),
                     "render-identity.json": Data("{}".utf8)]
        for name in ["output.mp3", "transcript_zh.json", "point-listen.json", "extract.json"] {
            var bytes = try Data(contentsOf: fixture.appendingPathComponent(name))
            if name == "point-listen.json" || name == "extract.json" {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                object["work_id"] = id
                if article, var claims = object["claims"] as? [[String: Any]] {
                    for i in claims.indices {
                        claims[i]["attrs"] = ["chapter_id": "\(i)", "chapter_title": "章节 \(i)"]
                    }
                    object["claims"] = claims
                }
                if article, var points = object["viewpoints"] as? [[String: Any]] {
                    for i in points.indices {
                        points[i]["source_kind"] = "claim"
                        points[i]["source_point_id"] = points[i]["id"]
                    }
                    object["viewpoints"] = points
                }
                bytes = try LibrarySnapshot.json(object)
            }
            files[name] = bytes
        }
        return files
    }

    private func write(_ files: [String: Data], to url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        for (name, bytes) in files { try bytes.write(to: url.appendingPathComponent(name)) }
    }

    private func revision(_ files: [String: Data]) -> String {
        let lines = files.sorted { $0.key < $1.key }.map { "  \"\($0.key)\": \"\(LibrarySnapshot.digest($0.value))\"" }
        return LibrarySnapshot.digest(Data(("{\n" + lines.joined(separator: ",\n") + "\n}\n").utf8))
    }

    private func seed(_ count: Int, in docs: URL) throws {
        let root = libraryRoot(docs)
        var rows: [[String: Any]] = []
        for i in 0..<count {
            let id = "seed-\(i)"
            let payload = try files(id)
            let rev = revision(payload)
            try write(payload, to: root.appendingPathComponent("objects/" + rev))
            var item = row(id)
            item["media_revision"] = ["sha256": rev, "path": "objects/" + rev, "previous_path": "",
                                      "resume_policy": "reset_unmapped", "files": payload.mapValues(LibrarySnapshot.digest)]
            rows.append(item)
        }
        try LibrarySnapshot.json(["schema": PushStaging.schema, "generation": 2, "episodes": rows])
            .write(to: root.appendingPathComponent("library.json"))
    }

    private func stage(_ id: String, in docs: URL) throws {
        let tx = "tx-" + id
        let folder = docs.appendingPathComponent(".push-staging/" + tx)
        let payload = try files(id)
        let rev = revision(payload)
        try write(payload, to: folder.appendingPathComponent("objects/" + rev))
        let meta = payload.mapValues { ["sha256": LibrarySnapshot.digest($0), "size": $0.count] as [String: Any] }
        let packages: [[String: Any]] = [["id": id, "previous_path": "", "revision": rev, "files": meta, "row": row(id)]]
        let digest = try PushStaging.requestDigest(txId: tx, packages: packages)
        try LibrarySnapshot.json(["tx_id": tx, "packages": packages, "request_digest": digest])
            .write(to: folder.appendingPathComponent("manifest.json"))
        try Data().write(to: folder.appendingPathComponent("ready"))
    }

    private func badgeEpisode(_ id: String, in root: URL, article: Bool = false) throws -> Episode {
        let dir = root.appendingPathComponent(id)
        try write(files(id, article: article), to: dir)
        return Episode(id: id, title: article ? "长文 · 样例" : "播客 · 样例", guests: [], lensIds: [],
                       createdAt: .distantPast, durationSec: 90, audioURL: dir.appendingPathComponent("output.mp3"),
                       downloading: false)
    }

    private func checkOffMain(_ library: LibraryStore) {
        XCTAssertGreaterThan(RevisionAssetVerifier.streamDigestCountForTesting, 0)
        XCTAssertFalse(RevisionAssetVerifier.streamDigestOnMainThreadForTesting)
        XCTAssertFalse(library.verifierForTesting.hashedOnMainThread)
    }

    func testAR1IngestBackgroundStrictVerificationAndCorruptionRejection() async throws {
        let docs = try scratch()
        try seed(20, in: docs)
        let library = LibraryStore(defaults: defaults(), loadLibraryOnInit: false, documentsDirectory: docs)
        await library.restoreAndReloadAsync()
        await library.waitForVerification()
        let baseline = Set(library.episodes.map(\.id))
        XCTAssertEqual(baseline.count, 20)
        let listing = libraryRoot(docs).appendingPathComponent("library.json")
        try stage("usb-new", in: docs)
        RevisionAssetVerifier.resetStreamDigestProbeForTesting()
        let first = try await library.consumePushStagingAsync()
        XCTAssertEqual(first.map(\.rebuilt), [false])
        await library.waitForVerification()
        checkOffMain(library)
        XCTAssertGreaterThanOrEqual(RevisionAssetVerifier.streamDigestCountForTesting, 21 * 8)
        XCTAssertEqual(Set(library.episodes.map(\.id)), baseline.union(["usb-new"]))
        let committed = try Data(contentsOf: listing)
        let replay = try await library.consumePushStagingAsync()
        XCTAssertEqual(replay.map(\.rebuilt), [true])
        XCTAssertEqual(first.first?.resultDigest, replay.first?.resultDigest)
        XCTAssertEqual(try Data(contentsOf: listing), committed)
        let player = PlayerModel()
        let new = try XCTUnwrap(library.episodes.first { $0.id == "usb-new" })
        player.open(new, resumeAt: 0, autoplay: false)
        XCTAssertEqual(player.currentEpisode, new)
        XCTAssertNil(player.errorText)

        let payload = try files("oss-new")
        let folder = try scratch()
        try write(payload, to: folder)
        let package = OSSPulledEpisodePackage(id: "oss-new", revision: revision(payload), stagingFolder: folder,
            fileHashes: payload.mapValues(LibrarySnapshot.digest), sanitizedRowData: try LibrarySnapshot.json(row("oss-new")),
            cleanupRoot: folder, hasDeclaredMediaRevision: true, declaredRevisionTimestamp: nil)
        RevisionAssetVerifier.resetStreamDigestProbeForTesting()
        let added = try await library.commitOSSPulledEpisodeAsync(package)
        XCTAssertTrue(added)
        await library.waitForVerification()
        checkOffMain(library)
        XCTAssertGreaterThanOrEqual(RevisionAssetVerifier.streamDigestCountForTesting, 22 * 8)
        XCTAssertEqual(Set(library.episodes.map(\.id)), baseline.union(["usb-new", "oss-new"]))
        let old = try XCTUnwrap(library.episodes.first { $0.id == "seed-1" })
        let asset = try XCTUnwrap(old.publishedAsset("document.json"))
        let stamp = try fm.attributesOfItem(atPath: asset.path)[.modificationDate] as? Date
        let handle = try FileHandle(forWritingTo: asset)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        if let stamp { try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: asset.path) }
        let before = try Data(contentsOf: listing)
        try stage("refused", in: docs)
        do {
            try await library.consumePushStagingAsync()
            XCTFail("strict commit accepted a corrupted prior revision")
        } catch LibrarySnapshotError.incompleteRevision {}
        XCTAssertEqual(try Data(contentsOf: listing), before)
        XCTAssertFalse(fm.fileExists(atPath: docs.appendingPathComponent(".push-staging/tx-refused/receipt.json").path))
        await library.waitForVerification()
        checkOffMain(library)
        XCTAssertNil(player.errorText)
    }

    func testAR2NewEpisodeImmediateBadgeWithoutRehashingWarmLibrary() async throws {
        let root = try scratch()
        let old = try (0..<30).map { try badgeEpisode("old-\($0)", in: root) }
        let warm = ExtractStore(supportRoot: root)
        warm.reloadAllAsync(episodes: old)
        await warm.waitForBadgesForTesting()
        XCTAssertTrue(old.allSatisfy { warm.currentBadge(for: $0) == "5 要点" })
        let store = ExtractStore(supportRoot: root)
        let podcast = try badgeEpisode("new-podcast", in: root)
        let article = try badgeEpisode("new-article", in: root, article: true)
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        store.syncEpisodesAsync(old + [podcast, article])
        await store.waitForBadgesForTesting()
        XCTAssertEqual(store.currentBadge(for: podcast), "5 要点")
        XCTAssertEqual(store.currentBadge(for: article), "5 小节")
        let verifier = PlayerReading.transcriptAudioVerifierForTesting
        XCTAssertTrue((2...4).contains(verifier.hashComputeCount))
        XCTAssertFalse(verifier.hashedOnMainThread)
        XCTAssertTrue(old.allSatisfy { store.currentBadge(for: $0) == nil })
    }

    func testAR3ColdBadgeBatchPersistenceSurvivesInterruption() async throws {
        let root = try scratch()
        let old = try badgeEpisode("lkg", in: root)
        let store = ExtractStore(supportRoot: root)
        await store.loadAsyncAndWait(episode: old)
        let lkg = root.appendingPathComponent("PrivateListenExtractLKG/lkg.json")
        let bytes = try Data(contentsOf: lkg)
        let packet = try XCTUnwrap(store.packet(for: old.mediaKey))
        let cache = root.appendingPathComponent("PrivateListenBadgeCache/badges-v1.json")
        let episodes = try (0..<20).map { try badgeEpisode("cold-\($0)", in: root) }
        await store.waitForBadgesForTesting()
        try fm.removeItem(at: cache)
        let cold = ExtractStore(supportRoot: root)
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        var firstBatch = 0
        cold.badgeBatchForTesting = {
            guard let data = try? Data(contentsOf: cache),
                  let records = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  records.count >= 8 else { return }
            firstBatch = records.count
            cold.badgeBatchForTesting = nil
            XCTAssertFalse(PlayerReading.transcriptAudioVerifierForTesting.hashedOnMainThread)
            PlayerReading.resetTranscriptAudioVerifierForTesting()
            cold.reloadAllAsync(episodes: episodes)
        }
        cold.reloadAllAsync(episodes: episodes)
        await cold.waitForBadgesForTesting()
        await cold.waitForBadgesForTesting()
        XCTAssertTrue((8..<20).contains(firstBatch))
        XCTAssertEqual(PlayerReading.transcriptAudioVerifierForTesting.hashComputeCount, 20 - firstBatch)
        XCTAssertFalse(PlayerReading.transcriptAudioVerifierForTesting.hashedOnMainThread)
        XCTAssertTrue(episodes.allSatisfy { cold.currentBadge(for: $0) == "5 要点" })
        XCTAssertEqual(try Data(contentsOf: lkg), bytes)
        XCTAssertEqual(cold.packet(for: old.mediaKey), packet)
        XCTAssertEqual(try (JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as? [String: Any])?.count, 20)
    }

    func testAR4RemainingPathsZeroMainThreadHash() async throws {
        let root = try scratch()
        let deep = try badgeEpisode("deep", in: root)
        let empty = try badgeEpisode("empty", in: root)
        let url = try XCTUnwrap(deep.publishedAsset("extract.json"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["mode"] = "deep"
        let bytes = try LibrarySnapshot.json(object)
        try bytes.write(to: url)
        try fm.removeItem(at: XCTUnwrap(empty.publishedAsset("extract.json")))
        let store = ExtractStore(supportRoot: root)
        RevisionAssetVerifier.resetStreamDigestProbeForTesting()
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        await store.loadAsyncAndWait(episode: deep)
        await store.maybeLightOnFinishedAsync(episode: deep, seconds: 90, duration: 90)
        await store.maybeLightOnFinishedAsync(episode: empty, seconds: 90, duration: 90)
        XCTAssertEqual(store.packet(for: deep.mediaKey)?.mode, .deep)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("PrivateListenLocalExtracts/deep.json").path))
        let light = try Data(contentsOf: root.appendingPathComponent("PrivateListenLocalExtracts/empty.json"))
        XCTAssertEqual(try JSONDecoder().decode(ExtractionPacket.self, from: light).mode, .light)
        XCTAssertEqual(store.packet(for: empty.mediaKey)?.mode, .light)
        XCTAssertGreaterThanOrEqual(PlayerReading.transcriptAudioVerifierForTesting.hashComputeCount, 2)
        XCTAssertFalse(PlayerReading.transcriptAudioVerifierForTesting.hashedOnMainThread)
        XCTAssertFalse(RevisionAssetVerifier.streamDigestOnMainThreadForTesting)
    }

    func testAR5LongTranscriptPointListenPruningEquivalenceAndCount() throws {
        typealias Line = PlayerReading.Line
        let packet = try XCTUnwrap(ExtractPacketDecoding.decode(Data(contentsOf: fixture.appendingPathComponent("extract.json"))))
        var index = try JSONDecoder().decode(PointListenIndex.self, from: Data(contentsOf: fixture.appendingPathComponent("point-listen.json")))
        let lines = (0..<2500).map { i in
            Line(id: "\(i)", displayText: "句子【\(i)】", originalText: nil, start: Double(i),
                 end: Double(i) + (i.isMultiple(of: 2) ? 1.2 : 0.7), isSeekable: true)
        }
        index.viewpoints = (0..<60).map { n in
            let i = 10 + n * 41
            let offset = [0.049, -0.049, 0.051, -0.051][n % 4]
            return ListenViewpoint(id: "item-\(i)", viewpointText: "测试", span: lines[i].displayText,
                                   tStart: Double(i) + offset, tEnd: Double(i) + (i.isMultiple(of: 2) ? 1.2 : 0.7) + offset)
        }
        Line.resetDecimalCheckCountForTesting()
        let start = ContinuousClock.now
        let expected: [String?] = try index.viewpoints.map { point in
            let window = try XCTUnwrap(PlayerReading.pointListenWindow(start: XCTUnwrap(point.tStart), end: XCTUnwrap(point.tEnd)))
            let needle = Data(try XCTUnwrap(point.span).utf8)
            let match = lines.contains {
                $0.matchesPointListen(needle: needle, start: window.start, end: window.end, approxStart: nil, approxEnd: nil)
            }
            return match ? nil : PointListening.rowNotJumpableLabel
        }
        let full = Line.decimalCheckCountForTesting
        XCTAssertEqual(expected.filter { $0 == nil }.count, 30)
        Line.resetDecimalCheckCountForTesting()
        let prunedStart = ContinuousClock.now
        for (i, point) in index.viewpoints.enumerated() {
            let refusal = PointListening.refusal(row: point, index: index, packet: packet, episodeID: packet.workId,
                audioHash: index.audioSHA256, duration: 2600, seekableLines: lines)
            XCTAssertEqual(refusal, expected[i], point.id)
        }
        let pruned = Line.decimalCheckCountForTesting
        XCTAssertGreaterThan(pruned, 0)
        XCTAssertLessThanOrEqual(pruned, 60 * 5)
        XCTAssertGreaterThan(full, 100 * pruned)
        print("AR5 checks \(full) -> \(pruned), \(start.duration(to: prunedStart)) -> \(prunedStart.duration(to: .now)) 待真机冒烟")
    }

    func testAR6AsyncReloadStaleDropAndFullFieldDiff() async throws {
        let docs = try scratch()
        let settings = defaults()
        try seed(12, in: docs)
        let library = LibraryStore(defaults: settings, loadLibraryOnInit: false, documentsDirectory: docs)
        await library.reloadAsync()
        await library.waitForVerification()
        let a = try XCTUnwrap(library.episodes.first)
        for change in [ { (e: inout Episode) in e.unavailableReason = .audio },
                        { $0.originalVerified.toggle() }, { $0.title += "!" }, { $0.lensIds = ["lens"] },
                        { $0.guests = ["guest"] }, { $0.createdAt = .distantFuture }, { $0.cachedPlayableAtLoad = nil } ] {
            var updated = a
            change(&updated)
            XCTAssertEqual(updated, a)
            XCTAssertFalse(updated.hasSameCatalogState(as: a))
        }
        let listing = libraryRoot(docs).appendingPathComponent("library.json")
        func changeCatalog(_ field: String, _ value: Any) throws {
            let snapshot = try LibrarySnapshot(Data(contentsOf: listing))
            var catalog = snapshot.object
            var rows = snapshot.rows
            let i = try XCTUnwrap(rows.firstIndex { $0["id"] as? String == a.id })
            rows[i][field] = value
            catalog["episodes"] = rows
            try LibrarySnapshot.json(catalog).write(to: listing, options: .atomic)
        }
        var broadcasts = 0
        let subscription = library.$episodes.dropFirst().sink { _ in broadcasts += 1 }
        defer { subscription.cancel() }
        await library.reloadAsync()
        XCTAssertEqual(broadcasts, 0)
        try changeCatalog("title", "旧结果")
        library.beforeReloadPublishForTesting = {
            library.beforeReloadPublishForTesting = nil
            do { try changeCatalog("title", "新结果") } catch { XCTFail("\(error)") }
            await library.reloadAsync()
        }
        await library.reloadAsync()
        XCTAssertEqual(library.episodes.first?.title, "新结果")
        XCTAssertEqual(broadcasts, 1)
        try changeCatalog("lens_ids", ["updated"])
        await library.reloadAsync()
        XCTAssertEqual(library.episodes.first?.lensIds, ["updated"])
        XCTAssertEqual(broadcasts, 2)
        let audio = try Data(contentsOf: a.audioURL)
        try fm.removeItem(at: a.audioURL)
        await library.reloadAsync()
        XCTAssertNotNil(library.episodes.first?.unavailableReason)
        XCTAssertEqual(broadcasts, 3)
        try audio.write(to: a.audioURL)
        await library.reloadAsync()
        await library.waitForVerification()
        XCTAssertNil(library.episodes.first?.unavailableReason)
        XCTAssertEqual(broadcasts, 4)

        try stage("concurrent", in: docs)
        RevisionAssetVerifier.resetStreamDigestProbeForTesting()
        let ingest = Task { try await library.consumePushStagingAsync() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while RevisionAssetVerifier.streamDigestCountForTesting == 0 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertTrue(library.ingestActiveForTesting)
        library.remember(episode: a, seconds: 4, duration: 90, finished: false)
        XCTAssertThrowsError(try library.rebuildReceipt(txId: "tx-concurrent")) {
            XCTAssertEqual($0 as? LibrarySnapshotError, .staleCatalog)
        }
        _ = try await ingest.value
        await library.waitForVerification()
        XCTAssertEqual(library.episodes.count, 13)
        XCTAssertEqual(library.continueEntries(in: library.episodes).map(\.id), [a.id])
        XCTAssertEqual(library.resumeSeconds(for: a), 4)
        let cold = LibraryStore(defaults: settings, loadLibraryOnInit: false, documentsDirectory: docs)
        await cold.reloadAsync()
        XCTAssertEqual(cold.continueEntries(in: cold.episodes).map(\.id), [a.id])
        XCTAssertEqual(cold.resumeSeconds(for: a), 4)
        await cold.waitForVerification()
        checkOffMain(library)
        try await checkOriginalPublication()
    }

    private func checkOriginalPublication() async throws {
        let docs = try scratch()
        let id = "original"
        var item = row(id)
        item["source_job_id"] = id
        item["language"] = "zh"
        item["audio_kind"] = "original_zh"
        item["transcript_status"] = "machine_transcribed"
        var payload = try files(id)
        payload["episode.json"] = try LibrarySnapshot.json(item)
        payload["extract.live.json"] = payload["extract.json"]
        let hashes = payload.mapValues(LibrarySnapshot.digest)
        payload["render-identity.json"] = try LibrarySnapshot.json([
            "render_mode": "original_zh", "audio_kind": "original_zh", "asr_language": "zh",
            "audio_sha256": try XCTUnwrap(hashes["output.mp3"]),
            "document_sha256": try XCTUnwrap(hashes["document.json"]),
            "source_identity_sha256": try XCTUnwrap(hashes["source-identity.json"]),
            "sidecar_sha256": hashes.filter { !MediaRevision.requiredFiles.contains($0.key) }
        ])
        let rev = revision(payload)
        let path = "objects/" + rev
        try write(payload, to: libraryRoot(docs).appendingPathComponent(path))
        item["media_revision"] = ["sha256": rev, "path": path, "previous_path": "",
                                  "resume_policy": "reset_unmapped", "files": payload.mapValues(LibrarySnapshot.digest)]
        try LibrarySnapshot.json(["episodes": [item]]).write(to: libraryRoot(docs).appendingPathComponent("library.json"))
        let original = LibraryStore(defaults: defaults(), loadLibraryOnInit: false, documentsDirectory: docs)
        var changes: [Episode] = []
        let observation = original.$episodes.compactMap { $0.first }.sink { changes.append($0) }
        defer { observation.cancel() }
        for _ in 0..<2 {
            await original.reloadAsync()
            await original.waitForVerification()
        }
        XCTAssertEqual(changes.map { $0.originalVerified }, [false, true, false, true])
        XCTAssertEqual(Set(changes.map { $0.mediaKey }).count, 1)
        XCTAssertEqual(Set(changes.map { $0.audioURL }).count, 1)
    }

    func testAR7LargeLibraryPeriodicProgressAndSanitizedCopyMerge() async throws {
        let docs = try scratch()
        let settings = defaults()
        let large = LibraryStore(defaults: settings, loadLibraryOnInit: false, documentsDirectory: docs)
        let rows = (0..<200).map { row("periodic-\($0)") }
        let root = libraryRoot(docs)
        for item in rows {
            let id = try XCTUnwrap(item["id"] as? String)
            let folder = root.appendingPathComponent("episodes/" + id)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.copyItem(at: fixture.appendingPathComponent("output.mp3"), to: folder.appendingPathComponent("output.mp3"))
        }
        try LibrarySnapshot.json(["episodes": rows]).write(to: root.appendingPathComponent("library.json"))
        await large.reloadAsync()
        XCTAssertEqual(large.episodes.count, 200)
        let a = try XCTUnwrap(large.episodes.first)
        large.remember(episode: a, seconds: 5, duration: 90)
        var broadcasts = 0
        let observation = large.objectWillChange.sink { broadcasts += 1 }
        let before = Date().timeIntervalSince1970
        for seconds in stride(from: 10.0, through: 30.0, by: 5.0) {
            let start = ContinuousClock.now
            large.remember(episode: a, seconds: seconds, duration: 90, persistMode: .background)
            print("AR7 200 episodes periodic \(seconds)s: \(start.duration(to: .now)) 待真机冒烟")
        }
        large.flushPersistenceForTesting()
        observation.cancel()
        XCTAssertEqual(broadcasts, 0)
        let marks = try JSONDecoder().decode([String: LibraryStore.ListenMark].self,
            from: XCTUnwrap(settings.data(forKey: "PrivateListen.progress")))
        XCTAssertEqual(marks[a.mediaKey]?.seconds, 30)
        XCTAssertEqual(marks[a.mediaKey]?.finished, false)
        let touched = try JSONDecoder().decode([String: Double].self,
            from: XCTUnwrap(settings.data(forKey: "PrivateListen.continueTouched")))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(touched[a.mediaKey]), before)
        XCTAssertEqual(settings.stringArray(forKey: "PrivateListen.continueDismissed"), [])

        let mergeDocs = try scratch()
        let copy = libraryRoot(mergeDocs)
        let source = ProcessInfo.processInfo.environment["SHENGJIAN_SANITIZED_LIBRARY_DIR"]
        if let source {
            guard !source.isEmpty, fm.isReadableFile(atPath: source) else { return XCTFail("指定脱敏库不可读") }
            try fm.copyItem(at: URL(fileURLWithPath: source, isDirectory: true), to: copy)
        } else {
            try seed(60, in: mergeDocs)
        }
        let catalog = try LibrarySnapshot(Data(contentsOf: copy.appendingPathComponent("library.json")))
        let library = LibraryStore(defaults: defaults(), loadLibraryOnInit: false, documentsDirectory: mergeDocs)
        let store = ExtractStore(supportRoot: mergeDocs)
        RevisionAssetVerifier.resetStreamDigestProbeForTesting()
        PlayerReading.resetTranscriptAudioVerifierForTesting()
        await library.reloadAsync()
        XCTAssertFalse(library.catalogLoadFailed)
        let baseline = Set(library.episodes.map(\.id))
        XCTAssertFalse(baseline.isEmpty)
        XCTAssertEqual(baseline, Set(catalog.records.compactMap(\.catalogID)))
        XCTAssertFalse(baseline.contains("new-ar7"))
        try stage("new-ar7", in: mergeDocs)
        try await library.consumePushStagingAsync()
        await library.waitForVerification()
        store.reloadAllAsync(episodes: library.episodes)
        await store.waitForBadgesForTesting()
        XCTAssertEqual(Set(library.episodes.map(\.id)), baseline.union(["new-ar7"]))
        XCTAssertEqual(library.episodes.count, baseline.count + 1)
        let added = try XCTUnwrap(library.episodes.first { $0.id == "new-ar7" })
        XCTAssertEqual(store.currentBadge(for: added), "5 要点")
        XCTAssertFalse(PlayerReading.transcriptAudioVerifierForTesting.hashedOnMainThread)
        checkOffMain(library)
        print("AR7 \(source == nil ? "synthetic" : "sanitized") merge \(baseline.count) + 1 = \(library.episodes.count), main hashes 0 待真机冒烟")
    }
}
