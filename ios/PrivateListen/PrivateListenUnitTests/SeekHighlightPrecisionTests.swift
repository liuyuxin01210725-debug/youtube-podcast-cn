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
