import Foundation
import XCTest
@testable import PrivateListen

@MainActor
final class EpisodeMarkFinishedTests: XCTestCase {
    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        suiteNames.removeAll()
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let name = "EpisodeMarkFinishedTests.\(UUID().uuidString)"
        suiteNames.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func makeEpisode(id: String = "ep-1", title: String = "中文播客测试集", revision: String? = nil) -> Episode {
        Episode(
            id: id,
            title: title,
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            audioURL: URL(fileURLWithPath: "/tmp/\(id)/output.mp3"),
            downloading: false,
            mediaRevision: revision
        )
    }

    // MARK: - Policy

    func testActionCapsuleVisibilityMatrix() {
        XCTAssertTrue(EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: false, isChromeExpanded: true, isKeyboardVisible: false))
        XCTAssertFalse(EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: false, isChromeExpanded: false, isKeyboardVisible: false))
        XCTAssertFalse(EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: false, isChromeExpanded: true, isKeyboardVisible: true))
        XCTAssertFalse(EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: true, isChromeExpanded: true, isKeyboardVisible: false))
        XCTAssertFalse(EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: true, isChromeExpanded: false, isKeyboardVisible: false))
    }

    func testDoneBadgeVisibilityAndCopy() {
        XCTAssertTrue(EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(isFinished: true, isChromeExpanded: true))
        XCTAssertFalse(EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(isFinished: true, isChromeExpanded: false))
        XCTAssertFalse(EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(isFinished: false, isChromeExpanded: true))

        XCTAssertEqual(EpisodeMarkFinishedPolicy.actionTitle, "标为已听完")
        XCTAssertEqual(EpisodeMarkFinishedPolicy.cancelTitle, "取消")
        XCTAssertEqual(EpisodeMarkFinishedPolicy.buttonTitle(isMarking: false), "标为已听完")
        XCTAssertEqual(EpisodeMarkFinishedPolicy.buttonTitle(isMarking: true), "正在标记…")

        let title = "第 42 期：芯片制造的物理极限"
        let msg = EpisodeMarkFinishedPolicy.confirmationMessage(episodeTitle: title)
        XCTAssertTrue(msg.contains(title))
        XCTAssertEqual(msg, "将「\(title)」移入已听，不再留在未听完列表。")
    }

    // MARK: - LibraryStore Persistence & Verification

    func testMarkFinishedSuccessPreservesSecondsAndSurvivesColdReload() throws {
        let defaults = makeIsolatedDefaults()
        let ep = makeEpisode(id: "ep-ok", title: "测试集", revision: String(repeating: "a", count: 64))
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: nil)

        // 先记录一段播放进度，未调用 markFinished 前状态不变
        XCTAssertFalse(store.isFinished(ep))
        _ = store.remember(episode: ep, seconds: 123.5, duration: 600, finished: false)
        XCTAssertFalse(store.isFinished(ep))

        // 离线纯本地标记成功
        XCTAssertTrue(store.markFinished(ep))
        XCTAssertTrue(store.isFinished(ep))

        // 冷重载核验
        let reopened = LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: nil)
        XCTAssertTrue(reopened.isFinished(ep))
        let data = try XCTUnwrap(defaults.data(forKey: "PrivateListen.progress"))
        let decoded = try JSONDecoder().decode([String: LibraryStore.ListenMark].self, from: data)
        let mark = try XCTUnwrap(decoded[ep.mediaKey])
        XCTAssertEqual(mark.seconds, 123.5, accuracy: 0.001)
        XCTAssertTrue(mark.finished)
        XCTAssertEqual(mark.finishedSource, .manual)
        XCTAssertNil(mark.replaySeconds)
    }

    func testMarkFinishedWriteFailureDoesNotMutateMemoryOrCorruptStore() throws {
        let defaults = makeIsolatedDefaults()
        let ep = makeEpisode(id: "ep-fail")

        // 先写入一条原有未听完进度
        let seed = LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: nil)
        _ = seed.remember(episode: ep, seconds: 45, duration: 500, finished: false)
        let originalData = try XCTUnwrap(defaults.data(forKey: "PrivateListen.progress"))

        // 注入写失败
        let failingStore = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            documentsDirectory: nil,
            progressDataWriter: { _, _ in false },
            progressDataReader: { key in defaults.data(forKey: key) }
        )
        XCTAssertFalse(failingStore.markFinished(ep))
        XCTAssertFalse(failingStore.isFinished(ep))
        XCTAssertEqual(defaults.data(forKey: "PrivateListen.progress"), originalData)

        // 注入写后回读语义校验失败（例如 replaySeconds 被意外写入）
        var badStoreData: Data?
        let corruptVerifyStore = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            documentsDirectory: nil,
            progressDataWriter: { data, _ in
                badStoreData = data
                return true
            },
            progressDataReader: { _ in
                let bad = [ep.mediaKey: LibraryStore.ListenMark(seconds: 45, finished: true, finishedSource: .manual, replaySeconds: 12)]
                return try? JSONEncoder().encode(bad)
            }
        )
        XCTAssertNotNil(corruptVerifyStore)
        XCTAssertFalse(corruptVerifyStore.markFinished(ep))
        XCTAssertFalse(corruptVerifyStore.isFinished(ep))
        XCTAssertNotNil(badStoreData)
    }

    func testResetPodcastProgressPreventsCheckpointFromWritingReplaySeconds() throws {
        let defaults = makeIsolatedDefaults()
        let ep = makeEpisode(id: "ep-ckpt")
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: nil)

        var gate = PodcastProgressGate()
        gate.noteTrustedOrigin(10)
        gate.beginPlayback(at: 10)
        XCTAssertTrue(gate.observeTimeUpdate(seconds: 42, isPlaying: true))

        // 模拟确认标完：先写 finished=true, manual, replaySeconds=nil，再作废门禁
        XCTAssertTrue(store.markFinished(ep))
        gate.reset()

        // 随后 pause() / onDisappear 的 checkpoint 不得通过门禁写入 replaySeconds
        XCTAssertNil(gate.persistPlayhead(observed: 42, liveClock: 42, wasPlaying: true))
        XCTAssertNil(gate.persistPlayhead(observed: 42, liveClock: 42, wasPlaying: false))

        let data = try XCTUnwrap(defaults.data(forKey: "PrivateListen.progress"))
        let decoded = try JSONDecoder().decode([String: LibraryStore.ListenMark].self, from: data)
        let mark = try XCTUnwrap(decoded[ep.mediaKey])
        XCTAssertTrue(mark.finished)
        XCTAssertEqual(mark.finishedSource, .manual)
        XCTAssertNil(mark.replaySeconds)
    }
}
