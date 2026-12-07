import Foundation

@main
struct PointListenChecks {
    static func main() async throws {
        // Boundary first: seek-only never reaches the original near-end reducer.
        for target in [584.9, 585.0, 590.0] {
            var gate = PodcastProgressGate()
            precondition(!gate.allowsCheckpoint)
            precondition(!gate.observe(seconds: target + 0.5))
            gate.beginPlayback(at: target)
            precondition(!gate.observe(seconds: target))
            precondition(gate.observe(seconds: target + 0.05))
            let marks = ContinueListening.record(marks: [:], id: "fixture", seconds: target + 0.05,
                duration: 600, touchedAt: 1, clipSuppressListenMark: false)
            precondition(marks["fixture"]?.finished == (target >= 585))
        }
        print("ok  seek-only vs actual playback: 15-second finished boundary unchanged")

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
        precondition(audio.sha256 == index.audioSHA256 && audio.isCurrent && abs(audio.duration - 90) < 1)
        print("ok  bound isolated output.mp3 decoded; semantic order and question text; span stays String?")
        precondition(rows[0].tEnd! - rows[0].tStart! == 0.5)
        func currentRefusal() -> String? {
            PointListening.currentRefusal(row: rows[0], index: index, packet: packet,
                episode: episode, audio: audio, knownTranscriptHash: transcript?.bodyHash)
        }
        precondition(currentRefusal() == nil)
        try FileManager.default.removeItem(at: root.appendingPathComponent("transcript_zh.json"))
        precondition(currentRefusal() == "暂无可核对的成片译稿句轴")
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
