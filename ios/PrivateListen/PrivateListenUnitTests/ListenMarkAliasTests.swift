import XCTest
@testable import PrivateListen

@MainActor
final class ListenMarkAliasTests: XCTestCase {
    private let revisionA = String(repeating: "a", count: 64)
    private let revisionB = String(repeating: "b", count: 64)

    func testBareIDWithoutRevisionKeyResumesAndShowsContinue() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = makeEpisode(id: "ep-legacy", revision: revisionA, duration: 1800)
        try seedProgress(defaults, [episode.id: mark(seconds: 156, finished: false)])
        let loaded = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(loaded.resumeSeconds(for: episode), 156)
        XCTAssertFalse(loaded.isFinished(episode))
        XCTAssertEqual(loaded.continueEntries(in: [episode]).map(\.id), [episode.id])
        XCTAssertEqual(loaded.continueEntries(in: [episode]).first?.seconds, 156)
    }

    func testRevisionKeyPreferredOverConflictingBareID() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = makeEpisode(id: "ep-conflict", revision: revisionA, duration: 1800)
        try seedProgress(defaults, [
            episode.id: mark(seconds: 156, finished: false),
            episode.mediaKey: mark(seconds: 10, finished: false),
        ])
        let loaded = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(loaded.resumeSeconds(for: episode), 10)
        XCTAssertEqual(loaded.continueEntries(in: [episode]).first?.seconds, 10)
        XCTAssertFalse(loaded.isFinished(episode))
    }

    func testBareIDDoesNotMapAcrossADifferentRevision() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = makeEpisode(id: "ep-unmap", revision: revisionB, duration: 1800)
        try seedProgress(defaults, [
            current.id: mark(seconds: 156, finished: false),
            "\(current.id).\(revisionA)": mark(seconds: 40, finished: false),
        ])
        let loaded = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(loaded.resumeSeconds(for: current), 0)
        XCTAssertTrue(loaded.continueEntries(in: [current]).isEmpty)
        XCTAssertFalse(loaded.isFinished(current))
    }

    func testDismissOfLegacyContinueSurvivesReloadWithoutClearingProgress() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = makeEpisode(id: "ep-dismiss", revision: revisionA, duration: 1800)
        let other = makeEpisode(id: "ep-other", revision: nil, duration: 600)
        try seedProgress(defaults, [
            episode.id: mark(seconds: 156, finished: false),
            other.id: mark(seconds: 20, finished: false),
        ])
        try seedTouched(defaults, [episode.id: 1_000, other.id: 900])
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(store.continueEntries(in: [episode, other]).map(\.id), [episode.id])
        store.dismissContinue(episode.id)
        XCTAssertEqual(store.resumeSeconds(for: episode), 156)
        XCTAssertFalse(store.isFinished(episode))
        XCTAssertEqual(store.continueEntries(in: [episode, other]).map(\.id), [other.id])

        let reopened = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertTrue(reopened.continueEntries(in: [episode, other]).map(\.id) == [other.id],
                      "dismissed legacy card must not resurrect from the bare-id fallback")
        XCTAssertEqual(reopened.resumeSeconds(for: episode), 156)
        XCTAssertFalse(reopened.isFinished(episode))
        XCTAssertEqual(reopened.resumeSeconds(for: other), 20)

        reopened.acknowledgeContinue(episode)
        XCTAssertEqual(reopened.continueEntries(in: [episode, other]).map(\.id), [episode.id])
        XCTAssertEqual(reopened.resumeSeconds(for: episode), 156)
    }

    func testDismissBareIDStillHidesWhenRevisionKeyAlsoExists() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = makeEpisode(id: "ep-both", revision: revisionA, duration: 1800)
        try seedProgress(defaults, [
            episode.id: mark(seconds: 156, finished: false),
            episode.mediaKey: mark(seconds: 80, finished: false),
        ])
        defaults.set([episode.id], forKey: "PrivateListen.continueDismissed")
        let loaded = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertTrue(loaded.continueEntries(in: [episode]).isEmpty)
        XCTAssertEqual(loaded.resumeSeconds(for: episode), 80)
        XCTAssertFalse(loaded.isFinished(episode))
    }

    func testRememberWritesRevisionKeyAndLeavesBareIDSource() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = makeEpisode(id: "ep-write", revision: revisionA, duration: 1800)
        try seedProgress(defaults, [episode.id: mark(seconds: 156, finished: false)])
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        _ = store.remember(episode: episode, seconds: 160, duration: 1800, finished: false)
        XCTAssertEqual(store.resumeSeconds(for: episode), 160)
        let persisted = try JSONDecoder().decode(
            [String: LibraryStore.ListenMark].self,
            from: XCTUnwrap(defaults.data(forKey: "PrivateListen.progress"))
        )
        XCTAssertEqual(persisted[episode.id]?.seconds, 156)
        XCTAssertEqual(persisted[episode.mediaKey]?.seconds, 160)
        XCTAssertEqual(persisted[episode.id]?.finished, false)
        XCTAssertEqual(persisted[episode.mediaKey]?.finished, false)
    }

    func testDismissSurvivesRevisionChangeUntilAcknowledged() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-swap", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        try seedProgress(defaults, [
            old.id: mark(seconds: 156, finished: false),
            old.mediaKey: mark(seconds: 80, finished: false),
        ])
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(store.continueEntries(in: [old]).first?.seconds, 80)
        store.dismissContinue(old.id)
        _ = store.remember(episode: current, seconds: 24, duration: 1800, finished: false)
        let reopened = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(reopened.resumeSeconds(for: current), 24)
        XCTAssertTrue(reopened.continueEntries(in: [current]).isEmpty)
        reopened.acknowledgeContinue(current)
        XCTAssertEqual(reopened.continueEntries(in: [current]).first?.seconds, 24)
        XCTAssertEqual(reopened.resumeSeconds(for: old), 80)
    }

    func testExplicitZeroRevisionMarkDoesNotFallBackToBareID() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = makeEpisode(id: "ep-zero", revision: revisionB, duration: 1800)
        try seedProgress(defaults, [
            current.id: mark(seconds: 156, finished: false),
            current.mediaKey: mark(seconds: 0, finished: false),
        ])
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(store.resumeSeconds(for: current), 0)
        XCTAssertFalse(store.isFinished(current))
        XCTAssertTrue(store.continueEntries(in: [current]).isEmpty)
    }

    func testFinishedRevisionMarkDoesNotFallBackToBareID() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = makeEpisode(id: "ep-done", revision: revisionB, duration: 1800)
        try seedProgress(defaults, [
            current.id: mark(seconds: 156, finished: false),
            current.mediaKey: mark(seconds: 1800, finished: true),
        ])
        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false)
        XCTAssertEqual(store.resumeSeconds(for: current), 0)
        XCTAssertTrue(store.isFinished(current))
        XCTAssertTrue(store.continueEntries(in: [current]).isEmpty)
    }

    private func makeStore() -> (LibraryStore, UserDefaults, String) {
        let suite = "ListenMarkAliasTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (LibraryStore(defaults: defaults, loadLibraryOnInit: false), defaults, suite)
    }

    private func makeEpisode(id: String, revision: String?, duration: Double) -> Episode {
        Episode(
            id: id,
            title: id,
            guests: [],
            lensIds: [],
            createdAt: .distantPast,
            durationSec: duration,
            audioURL: URL(fileURLWithPath: "/tmp/\(id).mp3"),
            downloading: false,
            mediaRevision: revision
        )
    }

    private func mark(seconds: Double, finished: Bool) -> LibraryStore.ListenMark {
        LibraryStore.ListenMark(seconds: seconds, finished: finished, finishedSource: nil, replaySeconds: nil)
    }

    private func seedProgress(_ defaults: UserDefaults, _ marks: [String: LibraryStore.ListenMark]) throws {
        defaults.set(try JSONEncoder().encode(marks), forKey: "PrivateListen.progress")
    }

    private func seedTouched(_ defaults: UserDefaults, _ values: [String: TimeInterval]) throws {
        defaults.set(try JSONEncoder().encode(values), forKey: "PrivateListen.continueTouched")
    }

    // MARK: - Same-Audio Revision Adoption

    private let revisionC = String(repeating: "c", count: 64)
    private let audioSHA1 = String(repeating: "f", count: 64)
    private let audioSHA2 = String(repeating: "2", count: 64)

    func testSameAudioRevisionInheritsProgressAndContinue() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-same", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        try seedProgress(defaults, [old.mediaKey: mark(seconds: 156, finished: false)])
        try seedTouched(defaults, [old.mediaKey: 1_500])

        let store = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            revisionAudioSHAByMediaKey: [
                old.mediaKey: "  SHA256: " + audioSHA1.uppercased() + " ",
                current.mediaKey: audioSHA1,
            ]
        )
        XCTAssertEqual(store.resumeSeconds(for: current), 156)
        XCTAssertFalse(store.isFinished(current))
        let entries = store.continueEntries(in: [current])
        XCTAssertEqual(entries.map(\.id), [current.id])
        XCTAssertEqual(entries.first?.seconds, 156)
        XCTAssertEqual(entries.first?.touchedAt, 1_500)
    }

    func testSameAudioRevisionInheritsFinishedState() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-same-done", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        try seedProgress(defaults, [old.mediaKey: mark(seconds: 1800, finished: true)])

        let store = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            revisionAudioSHAByMediaKey: [
                old.mediaKey: audioSHA1,
                current.mediaKey: audioSHA1,
            ]
        )
        XCTAssertTrue(store.isFinished(current))
        XCTAssertEqual(store.resumeSeconds(for: current), 0)
        XCTAssertTrue(store.continueEntries(in: [current]).isEmpty)
    }

    func testDifferentAudioRevisionResetsToUnheard() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-diff", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        try seedProgress(defaults, [
            current.id: mark(seconds: 90, finished: false),
            old.mediaKey: mark(seconds: 156, finished: true),
        ])

        let store = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            revisionAudioSHAByMediaKey: [
                old.mediaKey: audioSHA1,
                current.mediaKey: audioSHA2,
            ]
        )
        XCTAssertEqual(store.resumeSeconds(for: current), 0)
        XCTAssertFalse(store.isFinished(current))
        XCTAssertTrue(store.continueEntries(in: [current]).isEmpty)

        store.adoptLegacyListenMarks(in: [current])
        let persisted = try decodeProgress(defaults)
        XCTAssertNil(persisted[current.mediaKey])
    }

    func testExplicitZeroAndNonZeroOnNewRevisionAreNotOverwrittenBySameAudioOldKey() throws {
        // (a) Explicit 0s on current key
        do {
            let (_, defaults, suite) = makeStore()
            defer { defaults.removePersistentDomain(forName: suite) }
            let old = makeEpisode(id: "ep-explicit-zero", revision: revisionA, duration: 1800)
            let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
            try seedProgress(defaults, [
                old.mediaKey: mark(seconds: 156, finished: false),
                current.mediaKey: mark(seconds: 0, finished: false),
            ])
            try seedTouched(defaults, [old.mediaKey: 1_000])
            let shaMap = [old.mediaKey: audioSHA1, current.mediaKey: audioSHA1]

            let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: shaMap)
            XCTAssertEqual(store.resumeSeconds(for: current), 0)
            XCTAssertFalse(store.isFinished(current))
            XCTAssertTrue(store.continueEntries(in: [current]).isEmpty)
            XCTAssertEqual(
                LibraryStore.resolvedTouch(
                    in: [old.mediaKey: 1_000],
                    progress: [
                        old.mediaKey: mark(seconds: 156, finished: false),
                        current.mediaKey: mark(seconds: 0, finished: false),
                    ],
                    mediaKey: current.mediaKey,
                    episodeID: current.id,
                    revisionAudioSHAByMediaKey: shaMap
                ),
                0
            )
            store.adoptLegacyListenMarks(in: [current])
            let persisted = try decodeProgress(defaults)
            XCTAssertEqual(persisted[current.mediaKey]?.seconds, 0)
        }

        // (b) Explicit non-zero 12s on current key
        do {
            let (_, defaults, suite) = makeStore()
            defer { defaults.removePersistentDomain(forName: suite) }
            let old = makeEpisode(id: "ep-explicit-nonzero", revision: revisionA, duration: 1800)
            let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
            try seedProgress(defaults, [
                old.mediaKey: mark(seconds: 156, finished: false),
                current.mediaKey: mark(seconds: 12, finished: false),
            ])
            try seedTouched(defaults, [old.mediaKey: 1_000])
            let shaMap = [old.mediaKey: audioSHA1, current.mediaKey: audioSHA1]

            let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: shaMap)
            XCTAssertEqual(store.resumeSeconds(for: current), 12)
            XCTAssertEqual(store.continueEntries(in: [current]).first?.seconds, 12)
            XCTAssertEqual(
                LibraryStore.resolvedTouch(
                    in: [old.mediaKey: 1_000],
                    progress: [
                        old.mediaKey: mark(seconds: 156, finished: false),
                        current.mediaKey: mark(seconds: 12, finished: false),
                    ],
                    mediaKey: current.mediaKey,
                    episodeID: current.id,
                    revisionAudioSHAByMediaKey: shaMap
                ),
                0
            )
            store.adoptLegacyListenMarks(in: [current])
            let persisted = try decodeProgress(defaults)
            XCTAssertEqual(persisted[current.mediaKey]?.seconds, 12)
        }
    }

    func testBareIDFallbackStillWorksOnlyWithoutRevisionKeys() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let current = makeEpisode(id: "ep-bare-only", revision: revisionB, duration: 1800)
        try seedProgress(defaults, [current.id: mark(seconds: 156, finished: false)])

        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: [:])
        XCTAssertEqual(store.resumeSeconds(for: current), 156)
        XCTAssertEqual(store.continueEntries(in: [current]).map(\.id), [current.id])
    }

    func testMissingEmptyOrInvalidAudioSHAConservativelyTreatsAsUnheard() throws {
        let old = makeEpisode(id: "ep-missing-sha", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        let cases: [[String: String]] = [
            [:],
            [old.mediaKey: audioSHA1],
            [current.mediaKey: audioSHA1],
            [old.mediaKey: "  ", current.mediaKey: ""],
            [old.mediaKey: "unknown", current.mediaKey: "unknown"],
            [old.mediaKey: "sha256:1234", current.mediaKey: "sha256:1234"],
            [old.mediaKey: String(repeating: "g", count: 64), current.mediaKey: String(repeating: "g", count: 64)],
        ]

        for shaMap in cases {
            let (_, defaults, suite) = makeStore()
            defer { defaults.removePersistentDomain(forName: suite) }
            try seedProgress(defaults, [old.mediaKey: mark(seconds: 156, finished: true)])

            let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: shaMap)
            XCTAssertEqual(store.resumeSeconds(for: current), 0)
            XCTAssertFalse(store.isFinished(current))
            XCTAssertTrue(store.continueEntries(in: [current]).isEmpty)
            store.adoptLegacyListenMarks(in: [current])
            let persisted = try decodeProgress(defaults)
            XCTAssertNil(persisted[current.mediaKey])
        }
    }

    func testSameAudioContinueTouchedOrderAndDismissDoNotRegress() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-order", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        let other = makeEpisode(id: "ep-other-order", revision: nil, duration: 1800)
        try seedProgress(defaults, [
            old.mediaKey: mark(seconds: 80, finished: false),
            other.mediaKey: mark(seconds: 20, finished: false),
        ])
        try seedTouched(defaults, [
            old.mediaKey: 2_000,
            other.mediaKey: 1_000,
        ])
        let shaMap = [old.mediaKey: audioSHA1, current.mediaKey: audioSHA1]

        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: shaMap)
        let initial = store.continueEntries(in: [other, current])
        XCTAssertEqual(initial.map(\.id), [current.id])
        XCTAssertEqual(initial.first?.seconds, 80)
        XCTAssertEqual(initial.first?.touchedAt, 2_000)

        store.dismissContinue(old.id)
        let reopened = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: shaMap)
        let afterDismiss = reopened.continueEntries(in: [current, other])
        XCTAssertEqual(afterDismiss.map(\.id), [other.id])
        XCTAssertEqual(reopened.resumeSeconds(for: current), 80)

        reopened.acknowledgeContinue(current)
        let afterAck = reopened.continueEntries(in: [other, current])
        XCTAssertEqual(afterAck.map(\.id), [current.id])
        XCTAssertEqual(afterAck.first?.seconds, 80)
        XCTAssertEqual(afterAck.first?.touchedAt, 2_000)
    }

    func testSameAudioAdoptCopiesWithoutDeletingOldKey() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-adopt", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        try seedProgress(defaults, [old.mediaKey: mark(seconds: 156, finished: false)])
        try seedTouched(defaults, [old.mediaKey: 1_234])

        let store = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            revisionAudioSHAByMediaKey: [
                old.mediaKey: audioSHA1,
                current.mediaKey: audioSHA1,
            ]
        )
        store.adoptLegacyListenMarks(in: [current])

        let persistedProgress = try decodeProgress(defaults)
        let persistedTouched = try JSONDecoder().decode(
            [String: TimeInterval].self,
            from: XCTUnwrap(defaults.data(forKey: "PrivateListen.continueTouched"))
        )
        XCTAssertEqual(persistedProgress[current.mediaKey]?.seconds, 156)
        XCTAssertEqual(persistedProgress[old.mediaKey]?.seconds, 156)
        XCTAssertEqual(persistedTouched[current.mediaKey], 1_234)
        XCTAssertEqual(persistedTouched[old.mediaKey], 1_234)
    }

    func testMultipleSameAudioRevisionsPickMostRecentlyTouchedDeterministically() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let revA = makeEpisode(id: "ep-multi", revision: revisionA, duration: 1800)
        let revB = makeEpisode(id: "ep-multi", revision: revisionB, duration: 1800)
        let revC = makeEpisode(id: "ep-multi", revision: revisionC, duration: 1800)
        let progress = [
            revA.mediaKey: mark(seconds: 40, finished: false),
            revB.mediaKey: mark(seconds: 120, finished: false),
        ]
        let touched: [String: TimeInterval] = [
            revA.mediaKey: 100,
            revB.mediaKey: 200,
        ]
        let shaMap = [
            revA.mediaKey: "SHA256: " + audioSHA1.uppercased(),
            revB.mediaKey: audioSHA1,
            revC.mediaKey: audioSHA1,
        ]
        try seedProgress(defaults, progress)
        try seedTouched(defaults, touched)

        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: false, revisionAudioSHAByMediaKey: shaMap)
        XCTAssertEqual(store.resumeSeconds(for: revC), 120)
        XCTAssertEqual(
            LibraryStore.resolvedTouch(
                in: touched,
                progress: progress,
                mediaKey: revC.mediaKey,
                episodeID: revC.id,
                revisionAudioSHAByMediaKey: shaMap
            ),
            200
        )
    }

    func testRememberUsesSameAudioProgressAndPreservesFinished() throws {
        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = makeEpisode(id: "ep-remember-same", revision: revisionA, duration: 1800)
        let current = makeEpisode(id: old.id, revision: revisionB, duration: 1800)
        try seedProgress(defaults, [old.mediaKey: mark(seconds: 1800, finished: true)])

        let store = LibraryStore(
            defaults: defaults,
            loadLibraryOnInit: false,
            revisionAudioSHAByMediaKey: [
                old.mediaKey: audioSHA1,
                current.mediaKey: audioSHA1,
            ]
        )
        let changedToFinished = store.remember(episode: current, seconds: 12, duration: 1800, finished: nil)
        XCTAssertFalse(changedToFinished)
        XCTAssertTrue(store.isFinished(current))
        let persisted = try decodeProgress(defaults)
        XCTAssertEqual(persisted[current.mediaKey]?.finished, true)
        XCTAssertEqual(persisted[current.mediaKey]?.replaySeconds, 12)
    }

    func testMigrateLegacyLibraryDoesNotBypassSameAudioGateForRevisedEpisode() throws {
        let fm = FileManager.default
        let docs = fm.temporaryDirectory.appendingPathComponent("ListenMarkAliasMigrate.\(UUID().uuidString)", isDirectory: true)
        let library = docs.appendingPathComponent("中文播客私人库", isDirectory: true)
        defer { try? fm.removeItem(at: docs) }

        let legacyID = "ep-mig-legacy"
        let legacyDir = library.appendingPathComponent("episodes/\(legacyID)", isDirectory: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("legacy-audio".utf8).write(to: legacyDir.appendingPathComponent("output.mp3"))

        let revisedID = "ep-mig-revised"
        let revOld = try installObjectPackage(
            in: library,
            episodeID: revisedID,
            audioData: Data("revised-audio-old".utf8),
            extraSuffix: "old"
        )
        let revNew = try installObjectPackage(
            in: library,
            episodeID: revisedID,
            audioData: Data("revised-audio-new".utf8),
            extraSuffix: "new"
        )

        let catalog: [String: Any] = [
            "schema": PushStaging.schema,
            "generation": 1,
            "episodes": [
                [
                    "id": legacyID,
                    "title": "Legacy",
                    "duration_sec": 600,
                    "file": "output.mp3",
                ],
                [
                    "id": revisedID,
                    "title": "Revised",
                    "duration_sec": 600,
                    "file": "output.mp3",
                    "media_revision": [
                        "sha256": revNew.sha,
                        "path": "objects/\(revNew.sha)",
                        "previous_path": "objects/\(revOld.sha)",
                        "resume_policy": "reset_unmapped",
                        "files": revNew.files,
                    ],
                ],
            ],
        ]
        try LibrarySnapshot.json(catalog).write(to: library.appendingPathComponent("library.json"), options: .atomic)

        let suite = "ListenMarkAliasTests.mig.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let oldRevKey = "\(revisedID).\(revOld.sha)"
        let newRevKey = "\(revisedID).\(revNew.sha)"
        try seedProgress(defaults, [
            legacyID: mark(seconds: 45, finished: false),
            revisedID: mark(seconds: 90, finished: false),
            oldRevKey: mark(seconds: 40, finished: false),
        ])

        let store = LibraryStore(defaults: defaults, loadLibraryOnInit: true, documentsDirectory: docs)
        _ = try store.migrateLegacyLibrary()

        let migratedLegacy = try XCTUnwrap(store.episodes.first(where: { $0.id == legacyID }))
        let migratedRevised = try XCTUnwrap(store.episodes.first(where: { $0.id == revisedID }))
        XCTAssertEqual(store.resumeSeconds(for: migratedLegacy), 45)
        XCTAssertEqual(store.resumeSeconds(for: migratedRevised), 0)
        let persisted = try decodeProgress(defaults)
        XCTAssertEqual(persisted[migratedLegacy.mediaKey]?.seconds, 45)
        XCTAssertNil(persisted[newRevKey])
    }

    func testCatalogReloadExtractsSameAudioAndPreviousObjectPackageSHA() async throws {
        let fm = FileManager.default
        let docs = fm.temporaryDirectory.appendingPathComponent("ListenMarkAliasCatalog.\(UUID().uuidString)", isDirectory: true)
        let library = docs.appendingPathComponent("中文播客私人库", isDirectory: true)
        defer { try? fm.removeItem(at: docs) }

        let epID = "ep-catalog-same"
        let sharedAudio = Data("identical-audio-bytes-for-both-revisions".utf8)
        let revOld = try installObjectPackage(in: library, episodeID: epID, audioData: sharedAudio, extraSuffix: "v1")
        let revNew = try installObjectPackage(in: library, episodeID: epID, audioData: sharedAudio, extraSuffix: "v2")
        let revWrongOwner = try installObjectPackage(in: library, episodeID: "other-ep", audioData: sharedAudio, extraSuffix: "v1")
        let revDiffAudio = try installObjectPackage(in: library, episodeID: epID, audioData: Data("different-audio".utf8), extraSuffix: "v1")

        func writeCatalog(current: (sha: String, files: [String: String]), previousPath: String) throws {
            let catalog: [String: Any] = [
                "schema": PushStaging.schema,
                "generation": 2,
                "episodes": [[
                    "id": epID,
                    "title": "Catalog Same Audio",
                    "duration_sec": 1800,
                    "file": "output.mp3",
                    "media_revision": [
                        "sha256": current.sha,
                        "path": "objects/\(current.sha)",
                        "previous_path": previousPath,
                        "resume_policy": "reset_unmapped",
                        "files": current.files,
                    ],
                ]],
            ]
            try LibrarySnapshot.json(catalog).write(to: library.appendingPathComponent("library.json"), options: .atomic)
        }

        // 1. Real directory + trusted previous_path object package -> inherits 156s
        try writeCatalog(current: revNew, previousPath: "objects/\(revOld.sha)")
        do {
            let suite = "ListenMarkAliasTests.cat1.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            try seedProgress(defaults, ["\(epID).\(revOld.sha)": mark(seconds: 156, finished: false)])

            let store = LibraryStore(defaults: defaults, loadLibraryOnInit: true, documentsDirectory: docs)
            await store.waitForVerification()
            let ep = try XCTUnwrap(store.episodes.first)
            XCTAssertEqual(store.resumeSeconds(for: ep), 156)
            XCTAssertEqual(try decodeProgress(defaults)[ep.mediaKey]?.seconds, 156)
        }

        // 2. Untrusted owner in objects/<digest> -> skipped -> 0s
        try writeCatalog(current: revNew, previousPath: "objects/\(revWrongOwner.sha)")
        do {
            let suite = "ListenMarkAliasTests.cat2.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            try seedProgress(defaults, ["\(epID).\(revWrongOwner.sha)": mark(seconds: 156, finished: false)])

            let store = LibraryStore(defaults: defaults, loadLibraryOnInit: true, documentsDirectory: docs)
            await store.waitForVerification()
            let ep = try XCTUnwrap(store.episodes.first)
            XCTAssertEqual(store.resumeSeconds(for: ep), 0)
        }

        // 3. Different audio in previous_path object package -> 0s
        try writeCatalog(current: revNew, previousPath: "objects/\(revDiffAudio.sha)")
        do {
            let suite = "ListenMarkAliasTests.cat3.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            try seedProgress(defaults, ["\(epID).\(revDiffAudio.sha)": mark(seconds: 156, finished: false)])

            let store = LibraryStore(defaults: defaults, loadLibraryOnInit: true, documentsDirectory: docs)
            await store.waitForVerification()
            let ep = try XCTUnwrap(store.episodes.first)
            XCTAssertEqual(store.resumeSeconds(for: ep), 0)
        }

        // 4. Injected SHA overrides catalog SHA (test priority wins)
        try writeCatalog(current: revNew, previousPath: "objects/\(revOld.sha)")
        do {
            let suite = "ListenMarkAliasTests.cat4.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            try seedProgress(defaults, ["\(epID).\(revOld.sha)": mark(seconds: 156, finished: false)])

            let store = LibraryStore(
                defaults: defaults,
                loadLibraryOnInit: true,
                documentsDirectory: docs,
                revisionAudioSHAByMediaKey: ["\(epID).\(revNew.sha)": audioSHA2]
            )
            await store.waitForVerification()
            let ep = try XCTUnwrap(store.episodes.first)
            XCTAssertEqual(store.resumeSeconds(for: ep), 0)
        }
    }

    func testCatalogDoesNotAdoptFromTamperedPackages() async throws {
        let fm = FileManager.default
        let docs = fm.temporaryDirectory.appendingPathComponent("ListenMarkAliasTamper.\(UUID().uuidString)", isDirectory: true)
        let library = docs.appendingPathComponent("中文播客私人库", isDirectory: true)
        defer { try? fm.removeItem(at: docs) }

        let (_, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = "ep-tampered"
        let audio = Data("same audio".utf8)
        let old = try installObjectPackage(in: library, episodeID: id, audioData: audio, extraSuffix: "old")
        let current = try installObjectPackage(in: library, episodeID: id, audioData: audio, extraSuffix: "new")
        let currentKey = "\(id).\(current.sha)"
        try seedProgress(defaults, ["\(id).\(old.sha)": mark(seconds: 156, finished: false)])
        let row: [String: Any] = [
            "id": id,
            "media_revision": [
                "sha256": current.sha,
                "path": "objects/\(current.sha)",
                "previous_path": "objects/\(old.sha)",
                "resume_policy": "reset_unmapped",
                "files": current.files,
            ],
        ]
        try LibrarySnapshot.json(["episodes": [row]]).write(to: library.appendingPathComponent("library.json"))

        let previousDocument = library.appendingPathComponent("objects/\(old.sha)/document.json")
        let originalDocument = try Data(contentsOf: previousDocument)
        try Data("changed sidecar".utf8).write(to: previousDocument, options: .atomic)
        let wrongPrevious = LibraryStore(defaults: defaults, documentsDirectory: docs)
        await wrongPrevious.waitForVerification()
        XCTAssertNil(try decodeProgress(defaults)[currentKey])
        XCTAssertNil(try XCTUnwrap(wrongPrevious.episodes.first).unavailableReason)

        try originalDocument.write(to: previousDocument, options: .atomic)
        let currentAudio = library.appendingPathComponent("objects/\(current.sha)/output.mp3")
        try Data("changed audio".utf8).write(to: currentAudio, options: .atomic)
        let wrongCurrent = LibraryStore(defaults: defaults, documentsDirectory: docs)
        await wrongCurrent.waitForVerification()
        XCTAssertNil(try decodeProgress(defaults)[currentKey])
        XCTAssertEqual(try XCTUnwrap(wrongCurrent.episodes.first).unavailableReason, .audio)
    }

    func testSameAudioDoesNotCrossPrefixCollidingEpisodeIDs() throws {
        let progress = [
            "ep.bonus.\(revisionA)": mark(seconds: 156, finished: false),
            "ep": mark(seconds: 42, finished: false),
        ]
        let shaMap = [
            "ep.bonus.\(revisionA)": audioSHA1,
            "ep.\(revisionB)": audioSHA1,
        ]
        let resolved = LibraryStore.resolvedListenMark(
            in: progress,
            mediaKey: "ep.\(revisionB)",
            episodeID: "ep",
            revisionAudioSHAByMediaKey: shaMap
        )
        XCTAssertEqual(resolved?.seconds, 42)
    }

    private func decodeProgress(_ defaults: UserDefaults) throws -> [String: LibraryStore.ListenMark] {
        guard let data = defaults.data(forKey: "PrivateListen.progress") else { return [:] }
        return try JSONDecoder().decode([String: LibraryStore.ListenMark].self, from: data)
    }

    private func installObjectPackage(
        in library: URL,
        episodeID: String,
        audioData: Data,
        extraSuffix: String
    ) throws -> (sha: String, files: [String: String]) {
        let fm = FileManager.default
        let payloads: [String: Data] = [
            "output.mp3": audioData,
            "document.json": Data("{\"doc\":\"\(extraSuffix)\"}".utf8),
            "source-identity.json": Data("{\"src\":\"\(extraSuffix)\"}".utf8),
            "render-identity.json": Data("{\"rnd\":\"\(extraSuffix)\"}".utf8),
            "episode.json": Data("{\"id\":\"\(episodeID)\"}".utf8),
        ]
        let files = payloads.mapValues(LibrarySnapshot.digest)
        let entries = files.sorted { $0.key < $1.key }.map { "  \"\($0.key)\": \"\($0.value)\"" }
        let manifest = "{\n" + entries.joined(separator: ",\n") + "\n}\n"
        let sha = LibrarySnapshot.digest(Data(manifest.utf8))
        let dir = library.appendingPathComponent("objects/\(sha)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, data) in payloads {
            try data.write(to: dir.appendingPathComponent(name), options: .atomic)
        }
        return (sha, files)
    }
}
