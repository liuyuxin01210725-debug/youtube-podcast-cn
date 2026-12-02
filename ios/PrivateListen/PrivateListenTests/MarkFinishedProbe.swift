import Foundation

/// Standalone probe runnable on macOS via `swiftc -parse-as-library` without simulator.
@main
enum MarkFinishedProbe {
    @MainActor
    static func main() {
        var passed = 0
        var failed = 0

        func check(_ name: String, _ condition: Bool) {
            if condition {
                passed += 1
                print("PASS: \(name)")
            } else {
                failed += 1
                print("FAIL: \(name)")
            }
        }

        // 1. Policy matrix
        check("capsule shown when unfinished + expanded + no keyboard",
              EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: false, isChromeExpanded: true, isKeyboardVisible: false))
        check("capsule hidden when collapsed",
              !EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: false, isChromeExpanded: false, isKeyboardVisible: false))
        check("capsule hidden when keyboard visible",
              !EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: false, isChromeExpanded: true, isKeyboardVisible: true))
        check("capsule hidden when finished",
              !EpisodeMarkFinishedPolicy.showsActionCapsule(isFinished: true, isChromeExpanded: true, isKeyboardVisible: false))
        check("done badge shown when finished + expanded",
              EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(isFinished: true, isChromeExpanded: true))
        check("done badge hidden when finished + collapsed",
              !EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(isFinished: true, isChromeExpanded: false))
        check("dialog copy contains title",
              EpisodeMarkFinishedPolicy.confirmationMessage(episodeTitle: "测试集 A") == "将「测试集 A」移入已听，不再留在未听完列表。")
        check("action/cancel copy",
              EpisodeMarkFinishedPolicy.actionTitle == "标为已听完" &&
              EpisodeMarkFinishedPolicy.cancelTitle == "取消" &&
              EpisodeMarkFinishedPolicy.buttonTitle(isMarking: true) == "正在标记…")

        // 2. LibraryStore persistence + semantic verification
        let suite = "MarkFinishedProbe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let ep = Episode(
            id: "probe-ep-1",
            title: "探针单集",
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            audioURL: URL(fileURLWithPath: "/tmp/probe-ep-1/output.mp3"),
            downloading: false,
            mediaRevision: String(repeating: "b", count: 64)
        )
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: nil)
        _ = store.remember(episode: ep, seconds: 88.5, duration: 400, finished: false)
        check("unfinished before mark", !store.isFinished(ep))
        check("markFinished returns true", store.markFinished(ep))
        check("isFinished true after mark", store.isFinished(ep))

        let reopened = LibraryStore(defaults: defaults, loadLibraryOnInit: false, documentsDirectory: nil)
        check("cold reload preserves isFinished", reopened.isFinished(ep))
        if let data = defaults.data(forKey: "PrivateListen.progress"),
           let decoded = try? JSONDecoder().decode([String: LibraryStore.ListenMark].self, from: data),
           let mark = decoded[ep.mediaKey] {
            check("cold reload preserves seconds/manual/nil replaySeconds",
                  abs(mark.seconds - 88.5) < 0.001 && mark.finished && mark.finishedSource == .manual && mark.replaySeconds == nil)
        } else {
            check("cold reload decodes mark", false)
        }

        // 3. Failure injection
        let epFail = Episode(
            id: "probe-ep-fail",
            title: "失败单集",
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            audioURL: URL(fileURLWithPath: "/tmp/probe-ep-fail/output.mp3"),
            downloading: false
        )
        let failingStore = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            documentsDirectory: nil,
            progressDataWriter: { _, _ in false },
            progressDataReader: { key in defaults.data(forKey: key) }
        )
        check("write failure returns false", !failingStore.markFinished(epFail))
        check("write failure does not mutate memory", !failingStore.isFinished(epFail))

        // 4. Checkpoint gate reset
        var gate = PodcastProgressGate()
        gate.noteTrustedOrigin(10)
        gate.beginPlayback(at: 10)
        _ = gate.observeTimeUpdate(seconds: 35, isPlaying: true)
        gate.reset()
        check("reset gate blocks checkpoint playhead",
              gate.persistPlayhead(observed: 35, liveClock: 35, wasPlaying: true) == nil &&
              gate.persistPlayhead(observed: 35, liveClock: 35, wasPlaying: false) == nil)

        print("SUMMARY: passed=\(passed) failed=\(failed)")
        if failed > 0 { exit(1) }
    }
}
