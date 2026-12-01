import Foundation
@main struct BookImportProbe {
    @MainActor static func main() async throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let docs = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let legacy = docs.appendingPathComponent("listen_notes.json")
        let old = Data("legacy podcast note must survive".utf8); try old.write(to: legacy)
        let store = BookStore(documents: docs)
        await store.importPackage(source)
        precondition(store.errorText == nil, store.errorText ?? "")
        precondition(store.editions.count == 1)
        let e = store.editions[0]
        store.saveNote(bookID: e.manifest.bookId, revision: e.manifest.packageRevision, chapterID: nil, text: "Book-only note")
        let legacyCopy1 = try Data(contentsOf: legacy)
        precondition(legacyCopy1 == old)
        let reloaded = BookStore(documents: docs)
        precondition(reloaded.note(bookID: e.manifest.bookId, revision: e.manifest.packageRevision, chapterID: nil)?.body == "Book-only note")
        let legacyCopy2 = try Data(contentsOf: legacy)
        precondition(legacyCopy2 == old)
        precondition(!BookFiles.safeID("../escape"))
        do { _ = try BookFiles.url("../listen_notes.json", in: source); preconditionFailure("unsafe path accepted") } catch { }
        await store.importPackage(source)
        precondition(store.editions.count == 1)
        precondition(!BookFiles.revision(String(repeating: "a", count: 64) + "\n"))
        if CommandLine.arguments.count > 3 {
            let replacement = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
            let before = try Data(contentsOf: docs.appendingPathComponent("book_notes.v1.json"))
            await store.importPackage(replacement)
            precondition(store.errorText == nil, store.errorText ?? "")
            precondition(store.editions.count == 2)
            precondition(store.state.selected[e.manifest.bookId] == e.manifest.packageRevision)
            let after = try Data(contentsOf: docs.appendingPathComponent("book_notes.v1.json"))
            precondition(before == after)
            if let c=e.manifest.chapters.first, c.audio != nil { _ = try store.audioURL(edition: e, chapter: c) }
            print("Book revision probe PASS: new parser edition imported without selecting it, changing old notes or losing old audio")
        }
        try await runContinueDiskProbes(basePackage: source, tempRoot: docs.deletingLastPathComponent())
        print("BookImportProbe PASS: manifest/assets import, restart and same-revision idempotence, legacy note bytes unchanged, isolated book note, stale continue disk probes")
    }

    @MainActor static func runContinueDiskProbes(basePackage: URL, tempRoot: URL) async throws {
        let fm = FileManager.default
        let probeRoot = tempRoot.appendingPathComponent("continue-disk-probe-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: probeRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: probeRoot) }

        func buildAudioPackage(packageRevision: String, audioRevision: String, audioPayload: Data) throws -> URL {
            let pkgDir = probeRoot.appendingPathComponent("pkg-" + packageRevision, isDirectory: true)
            try fm.copyItem(at: basePackage, to: pkgDir)
            let audioRelPath = "audio/c1.m4a"
            let audioURL = pkgDir.appendingPathComponent(audioRelPath)
            try fm.createDirectory(at: audioURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try audioPayload.write(to: audioURL)
            let audioSha = try BookFiles.hash(audioURL)

            let manifestURL = pkgDir.appendingPathComponent("manifest.json")
            var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
            manifest["package_revision"] = packageRevision
            manifest["whole_book_verified"] = false
            var assets = manifest["assets"] as! [String: Any]
            assets[audioRelPath] = ["sha256": audioSha, "bytes": audioPayload.count]
            manifest["assets"] = assets
            var chapters = manifest["chapters"] as! [[String: Any]]
            chapters[0]["translation_review"] = "pass"
            if (chapters[0]["chinese_text"] as? String ?? "").isEmpty {
                chapters[0]["chinese_text"] = "第一章测试译文"
            }
            chapters[0]["audio"] = [
                "path": audioRelPath,
                "sha256": audioSha,
                "duration_seconds": 20.0,
                "audio_revision": audioRevision
            ]
            manifest["chapters"] = chapters
            let updatedData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            try updatedData.write(to: manifestURL)
            return pkgDir
        }

        let rev1 = String(repeating: "1", count: 64)
        let rev2 = String(repeating: "2", count: 64)
        let audioRev1 = String(repeating: "a", count: 64)
        let audioRev2 = String(repeating: "b", count: 64)
        let audioData1 = Data("fake-m4a-audio-bytes-v1".utf8)
        let audioData2 = Data("fake-m4a-audio-bytes-v2-longer".utf8)
        let pkg1 = try buildAudioPackage(packageRevision: rev1, audioRevision: audioRev1, audioPayload: audioData1)
        let pkg2 = try buildAudioPackage(packageRevision: rev2, audioRevision: audioRev2, audioPayload: audioData2)

        let probeDocs = probeRoot.appendingPathComponent("documents", isDirectory: true)
        let store = BookStore(documents: probeDocs)
        await store.importPackage(pkg1)
        precondition(store.errorText == nil, store.errorText ?? "")
        precondition(store.editions.count == 1)
        let e1 = store.editions[0]
        let c1 = e1.manifest.chapters[0]
        let ref1 = e1.reference(c1)!
        let bookID = e1.manifest.bookId
        store.saveNote(bookID: bookID, revision: rev1, chapterID: c1.id, text: "Rev1 note")

        // 1. After recording actual listen mark, continueMark != nil
        store.remember(ref1, seconds: 5, duration: 20, playedDelta: 1, ended: false)
        precondition(store.continueMark?.reference == ref1)

        // 2. Truncate audio file (without reload) -> continueMark == nil, resume & state/notes bytes unchanged; restore -> continueMark != nil
        let stateURL = probeDocs.appendingPathComponent("book_state.v1.json")
        let notesURL = probeDocs.appendingPathComponent("book_notes.v1.json")
        let stateBytesBefore = try Data(contentsOf: stateURL)
        let notesBytesBefore = try Data(contentsOf: notesURL)
        let installedAudio1 = try BookFiles.url(c1.audio!.path, in: e1.root)
        try Data("bad".utf8).write(to: installedAudio1)
        precondition(store.continueMark == nil)
        precondition(store.resume(ref1) == 5)
        let stateBytesAfter = try Data(contentsOf: stateURL)
        let notesBytesAfter = try Data(contentsOf: notesURL)
        precondition(stateBytesAfter == stateBytesBefore)
        precondition(notesBytesAfter == notesBytesBefore)
        try audioData1.write(to: installedAudio1)
        precondition(store.continueMark?.reference == ref1)

        // 3. Remove audio file or replace with directory of same name -> continueMark == nil
        try fm.removeItem(at: installedAudio1)
        precondition(store.continueMark == nil)
        try fm.createDirectory(at: installedAudio1, withIntermediateDirectories: true)
        precondition(store.continueMark == nil)
        try fm.removeItem(at: installedAudio1)
        try audioData1.write(to: installedAudio1)
        precondition(store.continueMark?.reference == ref1)

        // 4. Import rev2: before select(rev2), rev1 mark still valid; after select(rev2), rev1 mark not returned, mark & note preserved
        await store.importPackage(pkg2)
        precondition(store.errorText == nil, store.errorText ?? "")
        precondition(store.editions.count == 2)
        precondition(store.continueMark?.reference == ref1)
        let e2 = store.edition(bookID: bookID, revision: rev2)!
        store.select(e2)
        precondition(store.continueMark == nil)
        precondition(store.resume(ref1) == 5)
        precondition(store.note(bookID: bookID, revision: rev1, chapterID: c1.id)?.body == "Rev1 note")

        // 5. Move selected rev2 dir away and reload -> continueMark == nil (no fallback to rev1), progress & note preserved; move back and reload -> restored
        let ref2 = e2.reference(e2.manifest.chapters[0])!
        store.remember(ref2, seconds: 7, duration: 20, playedDelta: 1, ended: false)
        precondition(store.continueMark?.reference == ref2)
        let movedRev2 = probeRoot.appendingPathComponent("moved-rev2", isDirectory: true)
        try fm.moveItem(at: e2.root, to: movedRev2)
        store.reload()
        precondition(store.continueMark == nil, "Missing selected edition must not fall back to rev1")
        precondition(store.resume(ref1) == 5 && store.resume(ref2) == 7)
        precondition(store.note(bookID: bookID, revision: rev1, chapterID: c1.id)?.body == "Rev1 note")
        try fm.moveItem(at: movedRev2, to: e2.root)
        store.reload()
        precondition(store.continueMark?.reference == ref2)
    }
}
