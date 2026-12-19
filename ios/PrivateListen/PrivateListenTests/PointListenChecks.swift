import Foundation

@main
struct PointListenChecks {
    @MainActor
    static func checkArticle(_ sample: URL) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: sample, to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let packetURL = root.appendingPathComponent("extract.json")
        let original = try Data(contentsOf: packetURL)
        let packet = ExtractPacketDecoding.decode(original)!
        let indexURL = root.appendingPathComponent("point-listen.json")
        var index = try JSONDecoder().decode(PointListenIndex.self, from: Data(contentsOf: indexURL))
        precondition(index.viewpoints.count == 2)
        // Existing device libraries can still have both a claim and a heading for each chapter.
        for method in packet.methods {
            index.viewpoints.append(ListenViewpoint(
                id: "method-\(method.id)", viewpointText: "\(method.title)：\(method.title)", span: method.span,
                tStart: method.tStart, tEnd: method.tEnd, indexInclude: true,
                sourceKind: "method", sourcePointId: method.id
            ))
        }
        precondition(index.viewpoints.count == 4)
        try JSONEncoder().encode(index).write(to: indexURL)
        var episode = Episode(id: packet.workId, title: "样例", guests: [], lensIds: [], createdAt: Date(),
                              durationSec: 3, audioURL: root.appendingPathComponent("output.mp3"), downloading: false)
        for prefix in ["播客", "星图", "长文", "书"] {
            episode.title = "\(prefix) · 样例"
            let badge = await PlayerReading.listBadge(for: episode, packet: packet)
            precondition(badge == (prefix == "播客" ? "2 要点" : "2 小节"), "\(prefix): \(badge ?? "nil")")
            let reading = await PlayerReading.load(episode)
            precondition(reading.picks.map(\.tStart) == [1, 2])
            precondition(reading.picks.allSatisfy { $0.node.sourceKind == "claim" })
            precondition(reading.standaloneNodes.isEmpty && reading.lines.count == 3)
            precondition(reading.picks.map { reading.captionAnchor(for: $0.id) } == ["paragraph-1", "paragraph-2"])
            if episode.isTextReading {
                precondition(reading.nodes.compactMap(\.tStart) == [1, 2] && reading.lines.count == 3)
            }
        }
        var single = index
        single.viewpoints = index.viewpoints.filter { $0.tStart == 1 }
        precondition(single.viewpoints.count == 2)
        try JSONEncoder().encode(single).write(to: indexURL)
        let singleBadge = await PlayerReading.listBadge(for: episode, packet: packet)
        let singleReading = await PlayerReading.load(episode)
        precondition(singleBadge == "1 小节" && singleReading.picks.isEmpty)
        var partial = index
        partial.viewpoints[0].span = "这句话与当前正文不匹配"
        try JSONEncoder().encode(partial).write(to: indexURL)
        let partialBadge = await PlayerReading.listBadge(for: episode, packet: packet)
        precondition(partialBadge == "2 小节", "a verified heading must survive its invalid sibling")

        try JSONEncoder().encode(index).write(to: indexURL)
        let store = ExtractStore(supportRoot: root.appendingPathComponent("support"))
        store.load(episode: episode)
        precondition(store.badgeSource(for: episode) != nil)
        let url = root.appendingPathComponent("transcript_zh.json")
        var body = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var segments = body["segments"] as! [[String: Any]]
        segments[0]["zh"] = "只改开场，即使原来两句仍在，旧导读也不能跳听。"
        body["segments"] = segments
        try JSONSerialization.data(withJSONObject: body).write(to: url, options: .atomic)
        store.load(episode: episode)
        precondition(store.packet(for: episode.mediaKey)?.status == .stale && store.badgeSource(for: episode) == nil)
        let staleBadge = await PlayerReading.listBadge(for: episode, packet: packet)
        let stale = await PlayerReading.load(episode)
        precondition(staleBadge == nil && stale.nodes.isEmpty && stale.picks.isEmpty && stale.paragraphByNodeID.isEmpty)
        precondition(PointListening.currentRefusal(row: index.viewpoints[0], index: index, packet: packet,
            episode: episode, audio: singleReading.audio!, knownTranscriptHash: packet.transcriptHash) != nil)
        let unchanged = try Data(contentsOf: packetURL)
        precondition(original == unchanged)
        print("ok  kin-mini: 4 rows → 2 destinations, duplicate-only picks hidden, changed body refuses old jumps")
    }

    static func main() async throws {
        if CommandLine.arguments.count > 2 {
            try await checkArticle(URL(fileURLWithPath: CommandLine.arguments[2]))
        }
        let now = Date()
        var context = EpisodeSeekContext(isCurrentEpisode: true, isPlayerPlaying: false,
            isScrollDeceleratingOrDragging: false, isInteractionBlocked: false,
            currentSeconds: 25, targetSeconds: 40, intent: .tapJump)
        let decision = EpisodeSeekPolicy.decide(context)
        precondition(decision.action == .seekOnly(target: 40) && decision.returnAnchor?.previousSeconds == 25)
        precondition(EpisodeSeekPolicy.activeReturnAnchor(decision.returnAnchor, offeredAt: now, at: now) != nil)
        precondition(EpisodeSeekPolicy.activeReturnAnchor(decision.returnAnchor, offeredAt: now,
            at: now.addingTimeInterval(15)) == nil)
        context.isPlayerPlaying = true
        precondition(EpisodeSeekPolicy.decide(context).action == .seekAndPlay(target: 40))
        context.isPlayerPlaying = false
        context.intent = .returnBack
        context.currentSeconds = 40
        context.targetSeconds = 25
        precondition(EpisodeSeekPolicy.decide(context) == EpisodeSeekDecision(action: .seekOnly(target: 25), returnAnchor: nil))
        print("ok  paused jump and return, running jump, 15s return threshold and timeout")

        // Mirror seek landing, a short advance, continuous outro pause, natural EOF and replay.
        for (duration, target) in [(8.0, 0.4), (90, 76), (120, 110), (600, 584.9), (600, 585), (600, 590)] {
            var gate = PodcastProgressGate()
            gate.noteTrustedOrigin(target, fromSeek: true)
            precondition(gate.persistPlayhead(observed: target, liveClock: target, wasPlaying: false) == nil)
            gate.beginPlayback(at: target)
            precondition(!gate.observe(seconds: target))
            let head = gate.persistPlayhead(observed: target, liveClock: target + 0.05, wasPlaying: true)!
            precondition(!gate.shouldFinishNearEnd(playhead: head, duration: duration))
            let marks = LibraryStore.reducing([:], id: "fixture", seconds: head, duration: duration)!
            precondition(marks["fixture"]?.finished == false && marks["fixture"]?.finishedSource == nil)
            precondition(LibraryStore.resumeSeconds(in: marks, id: "fixture") == head)
            let ended = LibraryStore.reducing(marks, id: "fixture", seconds: duration, duration: duration, finished: true)!
            precondition(ended["fixture"]?.finished == true && ended["fixture"]?.finishedSource == .playback)
            let replay = LibraryStore.reducing(ended, id: "fixture", seconds: head, duration: duration, finished: false)!
            precondition(replay["fixture"]?.finished == true && replay["fixture"]?.replaySeconds == head)
        }
        // Long episode continuous listening into final 15s marks finished on pause; short episode does not.
        do {
            var longGate = PodcastProgressGate()
            longGate.noteTrustedOrigin(0, fromSeek: false)
            longGate.beginPlayback(at: 0)
            let tail = longGate.persistPlayhead(observed: 590, liveClock: 590, wasPlaying: true)!
            precondition(longGate.shouldFinishNearEnd(playhead: tail, duration: 600))
            let done = LibraryStore.reducing([:], id: "long", seconds: tail, duration: 600, finished: true)!
            precondition(done["long"]?.finished == true && done["long"]?.finishedSource == .playback)

            var resumedGate = PodcastProgressGate()
            resumedGate.noteTrustedOrigin(3560, fromSeek: false)
            resumedGate.beginPlayback(at: 3560)
            let resumedTail = resumedGate.persistPlayhead(observed: 3592, liveClock: 3592, wasPlaying: true)!
            precondition(resumedGate.shouldFinishNearEnd(playhead: resumedTail, duration: 3600))

            var shortGate = PodcastProgressGate()
            shortGate.noteTrustedOrigin(0, fromSeek: false)
            shortGate.beginPlayback(at: 0)
            let shortTail = shortGate.persistPlayhead(observed: 112, liveClock: 112, wasPlaying: true)!
            precondition(!shortGate.shouldFinishNearEnd(playhead: shortTail, duration: 120))

            var seekLastSegmentGate = PodcastProgressGate()
            seekLastSegmentGate.noteTrustedOrigin(550, fromSeek: true)
            seekLastSegmentGate.beginPlayback(at: 550)
            let seekTail = seekLastSegmentGate.persistPlayhead(observed: 590, liveClock: 590, wasPlaying: true)!
            precondition(!seekLastSegmentGate.shouldFinishNearEnd(playhead: seekTail, duration: 600))

            var seekLongStretchGate = PodcastProgressGate()
            seekLongStretchGate.noteTrustedOrigin(300, fromSeek: true)
            seekLongStretchGate.beginPlayback(at: 300)
            let longStretchTail = seekLongStretchGate.persistPlayhead(observed: 590, liveClock: 590, wasPlaying: true)!
            precondition(seekLongStretchGate.shouldFinishNearEnd(playhead: longStretchTail, duration: 600))
        }
        print("ok  paused seek, near-end continuous finish vs seek-to-last, natural EOF and replay")

        let sample = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "fixtures/point-listen/episodes/point-listen-isolated")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: sample, to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let packet = try JSONDecoder().decode(ExtractionPacket.self, from: Data(contentsOf: root.appendingPathComponent("extract.json")))
        let index = try JSONDecoder().decode(PointListenIndex.self, from: Data(contentsOf: root.appendingPathComponent("point-listen.json")))
        let audio = try await PointListenAudio.load(root.appendingPathComponent("output.mp3"))
        let episode = Episode(id: packet.workId, title: "隔离样包", guests: [], lensIds: [], createdAt: Date(),
                              durationSec: audio.duration, audioURL: audio.url, downloading: false)
        let transcript = PlayerReading.currentTranscript(for: episode, audio: audio)
        precondition(transcript?.bodyHash == "e3aa61c2838c5d81")
        guard let lines = transcript?.seekableLines, lines.count == 5 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let rows = PointListening.rows(packet: packet, index: index)
        precondition(rows.count == 5 && rows.map(\.id) == ["v1", "v2", "v3", "v4", "v5"])
        precondition(rows[1].viewpointText.contains("？") && rows[0].span != nil)
        func refused(_ row: ListenViewpoint, _ changedIndex: PointListenIndex? = nil,
                     _ changedPacket: ExtractionPacket? = nil, hash: String? = nil) -> Bool {
            PointListening.refusal(row: row, index: changedIndex ?? index, packet: changedPacket ?? packet,
                episodeID: packet.workId, audioHash: hash ?? audio.sha256, duration: audio.duration,
                seekableLines: lines, currentTranscriptHash: transcript?.bodyHash) != nil
        }
        precondition(rows.allSatisfy { !refused($0) })
        let reading = await PlayerReading.load(episode)
        precondition(reading.nodes.count == 5 && reading.standaloneNodes.isEmpty && reading.lines.count == 5)
        precondition(reading.captionAnchor(for: "v2") == "paragraph-1")
        precondition(reading.activeCaptionAnchor(at: 18.5, duration: audio.duration) == "paragraph-1")
        // Silent gap between paragraph-1 (18.5–19.0) and paragraph-2 (37.25–...) must hold paragraph-1.
        precondition(reading.activeCaptionAnchor(at: 19, duration: audio.duration) == "paragraph-1")
        precondition(reading.activeCaptionAnchor(at: 37.25, duration: audio.duration) == "paragraph-2")
        // Before first viewpoint (or with no point-listen nodes at all) seekable lines still highlight.
        var noNodesReading = reading
        noNodesReading.nodes = []
        precondition(noNodesReading.activeCaptionAnchor(at: 18.5, duration: audio.duration) == "paragraph-1")
        precondition(noNodesReading.activeCaptionAnchor(at: 25.0, duration: audio.duration) == "paragraph-1")
        precondition(reading.captionAnchor(for: "unbound") == "unbound")
        func hits(_ query: String, _ nodes: [ListenViewpoint], seek: Bool = true) -> [EpisodeSearchHit] {
            EpisodeTranscriptSearch.search(query: query, nodes: nodes, lines: reading.lines,
                canSeekNodes: seek, canSeekLines: seek, paragraphByNodeID: reading.paragraphByNodeID)
        }
        let sameText = hits("续听卡", reading.nodes)
        precondition(sameText.count == 1 && sameText[0].timeSeconds == 18.5 && sameText[0].canSeek)
        var summary = rows[1]
        summary.viewpointText = "独立的导读摘要"
        let spanOnly = hits("续听卡", [summary], seek: false)
        precondition(spanOnly.count == 1 && !spanOnly[0].canSeek && spanOnly[0].timeSeconds == nil)
        let summaryOnly = hits("独立的导读", [summary])
        precondition(summaryOnly.count == 1 && summaryOnly[0].id == "node-v2" && summaryOnly[0].timeSeconds == 18.5)
        var search = EpisodeSearchStepperState()
        search.edit("独立的导读")
        let request = search.serial
        search.accept(summaryOnly, request: request)
        search.select("node-v2")
        // Ending text input may write the committed query through the binding again.
        search.edit("独立的导读")
        guard search.serial == request, search.isStepping, !search.pending,
              search.current?.id == "node-v2" else {
            throw NSError(domain: "CaptionSearch", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Same query erased the selected search hit"])
        }
        search.accept(summaryOnly, request: request)
        precondition(search.step(1)?.id == "node-v2" && search.step(-1)?.id == "node-v2")
        search.edit("换词")
        precondition(search.showResults && search.pending && search.current == nil)
        print("ok  retained single search hit and stepper through focus loss and refresh")
        precondition(hits("  ", [summary]).isEmpty && hits("不存在的句子", reading.nodes).isEmpty)
        print("ok  verified caption anchors, gap, deduplicated search, distinct guide hit and read-only result")
        precondition(audio.sha256 == index.audioSHA256 && audio.isCurrent && abs(audio.duration - 90) < 1)
        print("ok  bound isolated output.mp3 decoded; semantic order and question text; span stays String?")
        precondition(rows[0].tEnd! - rows[0].tStart! == 0.5)
        func currentRefusal() -> String? {
            PointListening.currentRefusal(row: rows[0], index: index, packet: packet,
                episode: episode, audio: audio, knownTranscriptHash: transcript?.bodyHash)
        }
        precondition(currentRefusal() == nil)
        try FileManager.default.removeItem(at: root.appendingPathComponent("transcript_zh.json"))
        precondition(currentRefusal() == "本集暂不支持跳听")
        print("ok  0.5s node allowed with a verified sentence; missing JSON denied despite known body hash")

        // Production packets carry full SHA-256; navigation uses its 16-hex fingerprint.
        func decodedPacket(hash: String, loose: Bool = false) throws -> ExtractionPacket {
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(packet)) as! [String: Any]
            object["transcript_hash"] = hash
            if loose { object["schema_id"] = "health-longevity" }
            return ExtractPacketDecoding.decode(try JSONSerialization.data(withJSONObject: object))!
        }
        let fingerprint = index.transcriptHash
        for hash in [fingerprint, fingerprint.uppercased(), fingerprint + String(repeating: "a", count: 48),
                     fingerprint.uppercased() + String(repeating: "A", count: 48)] {
            for loose in [false, true] {
                let production = try decodedPacket(hash: hash, loose: loose)
                precondition(production.transcriptHash == fingerprint, "packet decode must normalize 16/64 hex to lowercase 16")
                precondition(!refused(rows[0], index, production), "matching production fingerprint must allow jump")
            }
            var rawPacket = packet; rawPacket.transcriptHash = hash
            var rawIndex = index; rawIndex.transcriptHash = hash
            precondition(!refused(rows[0], rawIndex, rawPacket))
            let decodedIndex = try JSONDecoder().decode(PointListenIndex.self, from: JSONEncoder().encode(rawIndex))
            precondition(decodedIndex.transcriptHash == fingerprint)
            precondition(!refused(rows[0], decodedIndex, rawPacket))
        }
        for hash in ["deadbeefdeadbeef", "deadbeefdeadbeef" + String(repeating: "a", count: 48),
                     fingerprint + "z", fingerprint + String(repeating: "z", count: 48), ""] {
            let production = try decodedPacket(hash: hash)
            precondition(refused(rows[0], index, production), "mismatched or malformed transcript must refuse jump")
            var invalidIndex = index; invalidIndex.transcriptHash = hash
            precondition(refused(rows[0], invalidIndex))
        }
        print("ok  PL-D3 production 64→16 and uppercase normalize on strict/loose decode and comparison; wrong 16/malformed denied")

        var missing = rows[0]; missing.tStart = nil
        var changed = index; changed.viewpoints[0] = missing
        precondition(refused(missing, changed))
        precondition(PointListening.refusal(row: rows[0], index: nil, packet: packet, episodeID: packet.workId,
            audioHash: audio.sha256, duration: audio.duration, seekableLines: lines) != nil)
        precondition(!refused(rows[1], changed)) // segment degradation does not disable its sibling
        print("ok  PL-D1 missing anchor/index denied; valid sibling remains enabled")

        for hash in ["", String(repeating: "0", count: 64), "73fd605a9fe7b081cc425f46dd515c93f90a2a22346159c4bbcc5bbe72c87ae0"] {
            changed = index; changed.audioSHA256 = hash
            precondition(refused(rows[0], changed))
        }
        changed = index; changed.workId = "42786039aaf346a1bf851613199e260a"
        precondition(refused(rows[0], changed))
        changed = index; changed.packetId = "another-packet"
        precondition(refused(rows[0], changed))
        print("ok  PL-D2 missing/mismatched audio and wrong episode/packet denied; document hash is not audio hash")

        changed = index; changed.transcriptHash = "deadbeefdeadbeef"
        precondition(refused(rows[0], changed))
        var stale = packet; stale.status = .stale
        precondition(refused(rows[0], index, stale))
        stale = packet; stale.packetId += "-deep-mock"
        changed = index; changed.packetId = stale.packetId
        precondition(refused(rows[0], changed, stale))
        print("ok  PL-D3 transcript stale/status stale/mock packet denied")

        for value in [-1.0, Double.nan, Double.infinity] {
            var invalid = rows[0]; invalid.tStart = value
            changed = index; changed.viewpoints[0] = invalid
            precondition(refused(invalid, changed))
        }
        var invalid = rows[0]; invalid.tEnd = invalid.tStart
        changed = index; changed.viewpoints[0] = invalid
        precondition(refused(invalid, changed))
        changed = index; changed.timeline = "source.start_ms"
        precondition(refused(rows[0], changed))
        print("ok  PL-D4 illegal numeric/interval/source axis denied")

        invalid = rows[0]; invalid.tStart = audio.duration; invalid.tEnd = nil
        changed = index; changed.viewpoints[0] = invalid
        precondition(refused(invalid, changed))
        invalid = rows[0]; invalid.tEnd = audio.duration + 1
        changed = index; changed.viewpoints[0] = invalid
        precondition(refused(invalid, changed))
        print("ok  PL-D5 out-of-duration start/end denied")

        let legacyRows = PointListening.rows(packet: packet, index: nil)
        precondition(legacyRows.count == 5 && legacyRows[0].sourcePointId == packet.claims[0].id)
        var sharedIDs = packet
        sharedIDs.openQuestions = [ExtractOpenQuestion(id: packet.claims[0].id, text: "同名旧槽能否保留独立身份？", status: .candidate)]
        let unique = PointListening.rows(packet: sharedIDs, index: nil)
        precondition(Set(unique.map(\.id)).count == unique.count)
        let marks = ContinueListening.afterLeavingPlayer(marks: [:], dismissed: [], durations: [packet.workId: audio.duration],
            episodeID: packet.workId, seconds: rows[1].tStart! + 4.2, duration: audio.duration,
            touchedAt: 100, clipSuppressListenMark: false)
        precondition(marks.cardID == packet.workId && marks.marks[packet.workId]?.finished == false)
        print("ok  P-Continue synthetic 4.2s after fractional-second jump; legacy reading preserves point IDs")
        print("point listen checks passed")
    }
}
