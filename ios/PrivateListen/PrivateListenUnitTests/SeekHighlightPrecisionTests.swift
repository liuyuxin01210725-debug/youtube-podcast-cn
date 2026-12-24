import Combine
import AVFoundation
import CoreMedia
import XCTest
@testable import PrivateListen

final class SeekHighlightPrecisionTests: XCTestCase {
    @MainActor
    func testSeekCMTimeRoundsToMicrosecondsAndFallsBackSafely() throws {
        struct DecodedTimes: Decodable {
            let a: Double
            let b: Double
            let c: Double
            let d: Double
        }
        let json = #"{"a": 1.001, "b": 23.846, "c": 83.273, "d": 119.443}"#
        let decoded = try JSONDecoder().decode(DecodedTimes.self, from: Data(json.utf8))

        let tA = PlayerModel.seekCMTime(for: decoded.a)
        XCTAssertEqual(tA.value, 1_001_000)
        XCTAssertEqual(tA.timescale, 1_000_000)

        let tB = PlayerModel.seekCMTime(for: decoded.b)
        XCTAssertEqual(tB.value, 23_846_000)
        XCTAssertEqual(tB.timescale, 1_000_000)

        let tC = PlayerModel.seekCMTime(for: decoded.c)
        XCTAssertEqual(tC.value, 83_273_000)
        XCTAssertEqual(tC.timescale, 1_000_000)

        let tD = PlayerModel.seekCMTime(for: decoded.d)
        XCTAssertEqual(tD.value, 119_443_000)
        XCTAssertEqual(tD.timescale, 1_000_000)

        for invalid in [Double.nan, .infinity, -.infinity, -0.5, 0.0] {
            let fallback = PlayerModel.seekCMTime(for: invalid)
            XCTAssertEqual(fallback.value, 0)
            XCTAssertEqual(fallback.timescale, 1_000_000)
        }

        let overflow = PlayerModel.seekCMTime(for: 1e20)
        XCTAssertEqual(overflow.value, Int64.max)
        XCTAssertEqual(overflow.timescale, 1_000_000)
    }

    func testSegmentPlaybackTrackerStrictBoundaryAndOneMillisecondNeighbors() {
        let nodes = Self.realChapters
        let duration = 131.28

        XCTAssertNil(SegmentPlaybackTracker.activeNodeID(at: 23.845, in: nodes, duration: duration))
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 23.846, in: nodes, duration: duration), "method-m-chapter-1")
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 83.272, in: nodes, duration: duration), "method-m-chapter-1")
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 83.273, in: nodes, duration: duration), "method-m-chapter-2")
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 119.442, in: nodes, duration: duration), "method-m-chapter-3")
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 119.443, in: nodes, duration: duration), "method-m-chapter-4")

        let neighbors = [
            ListenViewpoint(id: "A", viewpointText: "A", span: nil, tStart: 10.000, tEnd: 15.000, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "B", viewpointText: "B", span: nil, tStart: 10.001, tEnd: 15.000, indexInclude: true, sourceKind: nil, sourcePointId: nil),
        ]
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 10.000, in: neighbors, duration: 30), "A")
        XCTAssertEqual(SegmentPlaybackTracker.activeNodeID(at: 10.001, in: neighbors, duration: 30), "B")
    }

    @MainActor
    func testPausedPlayerSeekToRealSegmentStartsHighlightsTargetSegment() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("seek-highlight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = try await Self.makeLongAudioFixture(in: tempDir)
        let episode = Episode(
            id: "test-seek-highlight",
            title: "外在简单、内核丰富",
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            audioURL: audioURL,
            downloading: false
        )
        let player = PlayerModel()
        defer { player.pause() }

        player.open(episode, resumeAt: 0, autoplay: false)
        try await waitUntil(timeout: 10) { player.duration > 131.28 }

        // 先停在一个非目标位置（5.0s）
        player.seek(to: 5.0, autoplay: false, waitForPlaybackAdvance: true, keepTransportRunning: false)
        try await waitUntil(timeout: 10) {
            abs(player.pointListenProbeClock.seconds - 5.0) < 0.05 && abs(player.current - 5.0) < 0.05
        }
        XCTAssertFalse(player.isPlaying)

        let expectations: [(target: Double, expectedNodeID: String)] = [
            (23.846, "method-m-chapter-1"),
            (83.273, "method-m-chapter-2"),
            (119.443, "method-m-chapter-4"),
        ]

        for (target, expectedNodeID) in expectations {
            player.seek(to: target, autoplay: false, waitForPlaybackAdvance: true, keepTransportRunning: false)
            try await waitUntil(timeout: 10) {
                abs(player.pointListenProbeClock.seconds - target) < 0.0005
                    && abs(player.current - target) < 0.0005
            }
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(player.current, target, accuracy: 0.0005)
            let active = SegmentPlaybackTracker.activeNodeID(
                at: player.current,
                in: Self.realChapters,
                duration: player.duration
            )
            XCTAssertEqual(
                active,
                expectedNodeID,
                String(format: "target=%.9f, current=%.9f, probe=%.9f, duration=%.9f", target, player.current, player.pointListenProbeClock.seconds, player.duration)
            )
        }
    }

    @MainActor
    func testPausedPlayerResumeSeekToSegmentStartHighlightsTargetSegment() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("resume-highlight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = try await Self.makeLongAudioFixture(in: tempDir)
        let episode = Episode(
            id: "test-resume-highlight",
            title: "外在简单、内核丰富",
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            audioURL: audioURL,
            downloading: false
        )
        let player = PlayerModel()
        defer { player.pause() }

        // open 会预填 current = 83.273，但 pointListenProbeClock.seconds 读取真实 AVPlayer 时钟，只有 seekToResumePoint 实际落地后才到达 83.273
        player.open(episode, resumeAt: 83.273, autoplay: false)
        try await waitUntil(timeout: 10) {
            player.duration > 131.28
                && abs(player.pointListenProbeClock.seconds - 83.273) < 0.0005
                && abs(player.current - 83.273) < 0.0005
        }

        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.current, 83.273, accuracy: 0.0005)
        let active = SegmentPlaybackTracker.activeNodeID(
            at: player.current,
            in: Self.realChapters,
            duration: player.duration
        )
        XCTAssertEqual(active, "method-m-chapter-2")
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for player condition")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static var realChapters: [ListenViewpoint] {
        [
            ListenViewpoint(id: "method-m-chapter-1", viewpointText: "外在简单、内核丰富", span: nil, tStart: 23.846, tEnd: 83.274, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "method-m-chapter-2", viewpointText: "演变怎么读", span: nil, tStart: 83.273, tEnd: 100.065, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "method-m-chapter-3", viewpointText: "事实关联", span: nil, tStart: 100.065, tEnd: 119.443, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "method-m-chapter-4", viewpointText: "覆盖与缺口", span: nil, tStart: 119.443, tEnd: 131.212, indexInclude: true, sourceKind: nil, sourcePointId: nil),
        ]
    }

    @MainActor
    func testPausedPlayerSeekOnRawMP3FixtureHighlightsFirstAndSecondSegments() async throws {
        let mp3URL = Self.rawMP3FixtureURL()
        let episode = Episode(
            id: "test-raw-mp3-seek",
            title: "外在简单、内核丰富",
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            audioURL: mp3URL,
            downloading: false
        )
        let player = PlayerModel()
        defer { player.pause() }

        player.open(episode, resumeAt: 0, autoplay: false)
        try await waitUntil(timeout: 10) { player.duration > 85 }

        let mp3Nodes = [
            ListenViewpoint(id: "method-m-chapter-1", viewpointText: "外在简单、内核丰富", span: nil, tStart: 23.846, tEnd: 83.274, indexInclude: true, sourceKind: nil, sourcePointId: nil),
            ListenViewpoint(id: "method-m-chapter-2", viewpointText: "演变怎么读", span: nil, tStart: 83.273, tEnd: 90.0, indexInclude: true, sourceKind: nil, sourcePointId: nil),
        ]

        for (target, expectedNodeID) in [(23.846, "method-m-chapter-1"), (83.273, "method-m-chapter-2")] {
            player.seek(to: target, autoplay: false, waitForPlaybackAdvance: true, keepTransportRunning: false)
            try await waitUntil(timeout: 10) {
                abs(player.pointListenProbeClock.seconds - target) < 0.0005
                    && abs(player.current - target) < 0.0005
            }
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(player.current, target, accuracy: 0.0005)
            let active = SegmentPlaybackTracker.activeNodeID(
                at: player.current,
                in: mp3Nodes,
                duration: player.duration
            )
            XCTAssertEqual(
                active,
                expectedNodeID,
                String(format: "rawMP3 target=%.9f, current=%.9f, probe=%.9f, duration=%.9f", target, player.current, player.pointListenProbeClock.seconds, player.duration)
            )
        }
    }

    private static func rawMP3FixtureURL() -> URL {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repoRoot
            .appendingPathComponent("fixtures/point-listen/episodes/point-listen-isolated/output.mp3")
    }

    private static func makeLongAudioFixture(in folder: URL) async throws -> URL {
        let sourceURL = rawMP3FixtureURL()
        let asset = AVURLAsset(url: sourceURL)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let sourceTrack = try XCTUnwrap(tracks.first)

        let composition = AVMutableComposition()
        let compTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let range = CMTimeRange(start: .zero, duration: duration)
        try compTrack.insertTimeRange(range, of: sourceTrack, at: .zero)
        try compTrack.insertTimeRange(range, of: sourceTrack, at: duration)

        let outURL = folder.appendingPathComponent("output.m4a")
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A))
        try await exporter.export(to: outURL, as: .m4a)
        return outURL
    }
}

#if DEBUG
extension SeekHighlightPrecisionTests {
    @MainActor
    private func pausedFixture() async throws -> (PlayerModel, Episode) {
        let episode = Episode(id: "scrub-A", title: "回拨", guests: [], lensIds: [],
                              createdAt: .distantPast, audioURL: Self.rawMP3FixtureURL(), downloading: false)
        let player = PlayerModel()
        player.open(episode, resumeAt: 0, autoplay: false)
        try await waitUntil(timeout: 10) {
            player.pointListenTransportState.item?.status == .readyToPlay && player.duration > 85
        }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.debugAVPlayerSeekCount, 0)
        return (player, episode)
    }

    @MainActor
    func testClockOnlyTicksDoNotInvalidateTransportOrSkipProgressGate() async throws {
        let (player, _) = try await pausedFixture()
        defer { player.pause() }
        player.applyObservedTimeUpdate(seconds: 0, itemDuration: 90, isPlaying: true)
        var changes = 0
        var ticks = 0
        let model = player.objectWillChange.sink { changes += 1 }
        let clock = player.clock.objectWillChange.sink { ticks += 1 }
        defer { model.cancel(); clock.cancel() }
        for i in 1...100 {
            let t = Double(i <= 50 ? i : 100 - i) / 10
            player.applyObservedTimeUpdate(seconds: t, itemDuration: 90, isPlaying: true)
            XCTAssertEqual(player.current, t)
        }
        XCTAssertEqual(ticks, 100)
        XCTAssertEqual(changes, 0)
        XCTAssertTrue(player.debugAllowsCheckpoint)
        player.applyObservedTimeUpdate(seconds: 0, itemDuration: 91, isPlaying: true)
        XCTAssertEqual(changes, 1)
        player.applyObservedTimeUpdate(seconds: 0, itemDuration: 91, isPlaying: false)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(ticks, 100)
    }

    @MainActor
    func testScrubIgnoresClockUntilReleaseAndCommitsOnce() async throws {
        let (player, episode) = try await pausedFixture()
        defer { player.pause() }
        var state = PlayerScrubState()
        state.begin(target: player.snapshot(episode, page: 1), seconds: player.current)
        for (i, value) in [72.0, 45, 18, 22, 31.5].enumerated() {
            state.scrub = value
            player.applyObservedTimeUpdate(seconds: Double(i + 1), itemDuration: 90, isPlaying: true)
            XCTAssertEqual(state.displayedCurrent(clock: player.clock), value)
            XCTAssertEqual(player.debugAVPlayerSeekCount, 0)
        }
        var landing: Double?
        state.finish(valid: { player.accepts($0, page: 1) }) {
            player.seek(to: $0, autoplay: false, waitForPlaybackAdvance: true) { landing = $0 }
        }
        try await waitUntil(timeout: 5) { landing != nil }
        XCTAssertEqual(try XCTUnwrap(landing), 31.5, accuracy: 0.05)
        XCTAssertEqual(player.debugAVPlayerSeekCount, 1)
        XCTAssertFalse(state.dragging)
        XCTAssertNil(state.dragTarget)
        XCTAssertEqual(state.displayedCurrent(clock: player.clock), player.current)
    }

    @MainActor
    func testLatestReverseSeekWinsAndPausedCheckpointDoesNotWrite() async throws {
        let (player, _) = try await pausedFixture()
        defer { player.pause() }
        var writes = 0
        player.onProgress = { _, _, _, _ in writes += 1; return true }
        var initial: Double?
        player.seek(to: 72, autoplay: false, waitForPlaybackAdvance: true) { initial = $0 }
        try await waitUntil(timeout: 5) { initial != nil }
        XCTAssertEqual(try XCTUnwrap(initial), 72, accuracy: 0.05)
        var follow = SegmentScrollFollowState()
        var callbacks: [Double?] = []
        var confirmed: [Double] = []
        for target in [45.0, 18.0] {
            let ticket = follow.beginSeek()
            player.seek(to: target, autoplay: false, waitForPlaybackAdvance: true) { landed in
                callbacks.append(landed)
                if follow.finish(ticket, success: landed != nil), let landed { confirmed.append(landed) }
            }
        }
        try await waitUntil(timeout: 5) { callbacks.count == 2 && player.debugPositionTrusted }
        XCTAssertNil(try XCTUnwrap(callbacks.first))
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(try XCTUnwrap(confirmed.last), 18, accuracy: 0.05)
        XCTAssertEqual(player.current, 18, accuracy: 0.05)
        XCTAssertEqual(player.pointListenProbeClock.seconds, 18, accuracy: 0.05)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.debugPositionTrusted)
        XCTAssertFalse(player.checkpoint())
        XCTAssertEqual(writes, 0)
    }

    @MainActor
    func testAudioReplacementPreservesPausedBackwardSeek() async throws {
        try await checkAudioReplacement(pauseAndSeek: true)
    }

    @MainActor
    func testAudioReplacementResumesPlayingAtCurrentPosition() async throws {
        try await checkAudioReplacement(pauseAndSeek: false)
    }

    @MainActor
    private func checkAudioReplacement(pauseAndSeek: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp3")
        let data = try Data(contentsOf: Self.rawMP3FixtureURL())
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let episode = Episode(id: "replace", title: "替换", guests: [], lensIds: [],
                              createdAt: .distantPast, audioURL: url, downloading: false)
        let player = PlayerModel()
        defer { player.pause() }
        var writes = 0
        player.onProgress = { _, _, _, _ in writes += 1; return true }
        player.open(episode, resumeAt: 42)
        try await waitUntil(timeout: 10) { player.pointListenProbeClock.playing && player.debugAllowsCheckpoint }
        if pauseAndSeek {
            player.pause()
            player.seek(to: 18, autoplay: false, waitForPlaybackAdvance: true)
            try await waitUntil(timeout: 5) { player.debugPositionTrusted }
            XCTAssertEqual(player.current, 18, accuracy: 0.05)
        }
        let position = player.current
        let oldItem = try XCTUnwrap(player.pointListenTransportState.item)
        try data.write(to: url, options: .atomic)
        XCTAssertNotEqual(player.itemAudioVersion, ReadingAssetVersions(episode).audioVersion)
        let before = writes
        let replacement = try XCTUnwrap(player.pauseForAudioReplacement(of: episode))
        player.open(episode, resumeAt: 42, force: true, autoplay: true, replacement: replacement)
        XCTAssertFalse(oldItem === player.pointListenTransportState.item)
        XCTAssertEqual(player.current, position)
        XCTAssertEqual(writes, before)
        try await waitUntil(timeout: 10) {
            player.debugPositionTrusted && (pauseAndSeek || player.pointListenProbeClock.playing)
        }
        XCTAssertEqual(player.isPlaying, !pauseAndSeek)
        XCTAssertEqual(player.pointListenProbeClock.playing, !pauseAndSeek)
        XCTAssertEqual(player.pointListenProbeClock.seconds, position, accuracy: pauseAndSeek ? 0.05 : 0.5)
        if pauseAndSeek { XCTAssertEqual(writes, before) }
    }

    @MainActor
    func testAudioReplacementKeepsPendingPlayButRespectsAutoplayGate() async throws {
        let (player, episode) = try await pausedFixture()
        defer { player.pause() }
        var other = episode
        other.id = "other"
        player.open(episode, resumeAt: 36, force: true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.pauseForAudioReplacement(of: other))
        let replacement = try XCTUnwrap(player.pauseForAudioReplacement(of: episode))
        XCTAssertTrue(replacement.wantsPlayback)
        player.open(episode, resumeAt: 0, force: true, autoplay: false, replacement: replacement)
        try await waitUntil(timeout: 5) { player.debugPositionTrusted }
        XCTAssertEqual(player.current, 36, accuracy: 0.05)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testCancelledTouchCannotRestartUntilLiftThenCommitsOnce() async throws {
        let (player, episode) = try await pausedFixture()
        defer { player.pause() }
        var state = PlayerScrubState()
        var begins = 0
        var commits: [Double] = []
        func move(_ seconds: Double) {
            switch state.touch.change(disabled: false) {
            case .begin:
                begins += 1
                state.begin(target: player.snapshot(episode, page: 1), seconds: player.current)
            case .move: break
            case .ignore: return
            }
            state.scrub = seconds
        }
        func lift() {
            guard state.touch.end(disabled: false) else { state.cancelScrub(); return }
            state.finish(valid: { player.accepts($0, page: 1) }) { commits.append($0) }
        }
        move(72)
        move(45)
        state.cancelScrub() // 禁用或切页，手指仍按住。
        move(18)
        lift()
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(state.scrub, 45)
        XCTAssertTrue(commits.isEmpty)
        XCTAssertNil(state.dragTarget)
        move(20)
        move(24)
        lift()
        XCTAssertEqual(begins, 2)
        XCTAssertEqual(commits, [24])
    }

    @MainActor
    func testScrubRejectsStaleTargetsAndRecoversAfterCancellation() async throws {
        let (player, a) = try await pausedFixture()
        defer { player.pause() }
        var b = a
        b.id = "scrub-B"
        var state = PlayerScrubState()
        func begin() {
            state.begin(target: player.snapshot(a, page: 1), seconds: player.current)
            state.scrub = 18
        }
        func reject(page: Int = 1) {
            state.finish(valid: { player.accepts($0, page: page) }) { _ in XCTFail("过期拖动被提交") }
            XCTAssertNil(state.dragTarget)
            XCTAssertFalse(state.dragging)
        }
        begin()
        reject(page: 2)
        begin()
        player.open(a, resumeAt: 0, force: true, autoplay: false)
        reject()
        begin()
        player.open(b, resumeAt: 0, autoplay: false)
        XCTAssertFalse(player.accepts(try XCTUnwrap(state.dragTarget), page: 1))
        player.open(a, resumeAt: 0, autoplay: false)
        reject()
        begin()
        state.cancelScrub()
        reject()
        XCTAssertEqual(player.debugAVPlayerSeekCount, 0)
        begin()
        var landing: Double?
        state.finish(valid: { player.accepts($0, page: 1) }) {
            player.seek(to: $0, autoplay: false, waitForPlaybackAdvance: true) { landing = $0 }
        }
        try await waitUntil(timeout: 5) { landing != nil }
        XCTAssertEqual(try XCTUnwrap(landing), 18, accuracy: 0.05)
        XCTAssertEqual(player.debugAVPlayerSeekCount, 1)
    }
}
#endif
