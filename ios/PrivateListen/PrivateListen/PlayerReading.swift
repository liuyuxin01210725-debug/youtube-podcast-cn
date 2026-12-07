import Foundation

/// The translated manuscript can use source timestamps. Only a final-audio point index drives seeks.
struct PlayerReading {
    struct Line: Equatable, Identifiable {
        let id: String
        let displayText: String
        let originalText: String?
        fileprivate let start: Double?
        fileprivate let end: Double?
        let isSeekable: Bool

        init(
            id: String,
            displayText: String,
            originalText: String?,
            start: Double?,
            end: Double?,
            isSeekable: Bool = false
        ) {
            self.id = id
            self.displayText = displayText
            self.originalText = originalText
            self.start = start
            self.end = end
            self.isSeekable = isSeekable
        }

        /// 对外唯一译稿跳转秒数出口；未通过成片译稿轴门闩时恒为 `nil`。
        var seekSeconds: Double? {
            guard isSeekable, let start, start.isFinite, start >= 0 else { return nil }
            return start
        }
    }

    var lines: [Line] = []
    var nodes: [ListenViewpoint] = []
    var audio: PointListenAudio?
    var index: PointListenIndex?
    var packet: ExtractionPacket?
    var picks: [ListenPick] = []
    var transcriptBodyHash: String?
    var transcriptTimeline: String?
    var hasSeekableTranscript: Bool = false

    var paragraphs: [String] { lines.map(\.displayText) }

    func originalText(for node: ListenViewpoint) -> String? {
        guard let nodeStart = node.tStart, nodeStart.isFinite else { return nil }
        let nodeEnd: Double
        if let end = node.tEnd, end.isFinite, end >= nodeStart {
            nodeEnd = end
        } else {
            nodeEnd = nodeStart
        }
        let matched = lines.compactMap { line -> String? in
            guard let original = line.originalText, !original.isEmpty,
                  let lineStart = line.start, lineStart.isFinite else { return nil }
            let lineEnd: Double
            if let end = line.end, end.isFinite, end >= lineStart {
                lineEnd = end
            } else {
                lineEnd = lineStart
            }
            guard lineStart <= nodeEnd, lineEnd >= nodeStart else { return nil }
            return original
        }
        guard !matched.isEmpty else { return nil }
        return matched.joined(separator: "\n\n")
    }

    private static let transcriptName = "transcript_zh.json"
    private static let transcriptAudioVerifier = RevisionAssetVerifier()

    private static func asset(_ name: String, for episode: Episode) -> URL? {
        if let url = episode.publishedAsset(name) {
            return try? LibrarySnapshot.path(name, in: url.deletingLastPathComponent())
        }
        guard let old = episode.legacyCompanions, !old.declaredFiles.contains(name) else { return nil }
        return try? LibrarySnapshot.path(name, in: old.folder)
    }

    struct AssetVersion: Hashable {
        let url: URL
        let inode: UInt64?
        let byteCount: UInt64?
        let modified: TimeInterval?
    }

    static func assetVersion(_ name: String, for episode: Episode) -> AssetVersion? {
        guard let url = asset(name, for: episode) else { return nil }
        let fingerprint = transcriptAudioVerifier.fingerprint(of: url)
        return AssetVersion(url: url, inode: fingerprint?.inode,
                            byteCount: fingerprint?.size, modified: fingerprint?.modified)
    }

    static func transcriptVersion(for episode: Episode) -> AssetVersion? {
        assetVersion(transcriptName, for: episode)
    }

    /// Audio ownership is checked from the raw JSON, even when rendering cannot decode legacy segments.
    private static func transcriptSource(for episode: Episode) -> (data: Data, bodyHash: String?)? {
        guard episode.pendingTranscript == nil, episode.unavailableReason == nil,
              let url = asset(transcriptName, for: episode),
              let data = ExtractStore.readTranscriptData(at: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }

        let declaredAudio = object["audio_sha256"] as? String
        if let value = object["audio_sha256"], !(value is NSNull), declaredAudio == nil { return nil }
        if let declaredAudio, declaredAudio.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        if let old = episode.legacyCompanions, episode.publishedAsset(transcriptName) == nil {
            if let declaredAudio {
                guard declaredAudio == old.audioDigest else { return nil }
            } else {
                guard let oldAudio = try? LibrarySnapshot.path("output.mp3", in: old.folder),
                      (try? transcriptAudioVerifier.validate(oldAudio, digest: old.audioDigest)) != nil else { return nil }
            }
        } else if let declaredAudio {
            guard (try? transcriptAudioVerifier.validate(episode.audioURL, digest: declaredAudio)) != nil else { return nil }
        }
        return (data, TranscriptFingerprint.bodyHash(fromTranscriptObject: object))
    }

    static func transcriptBodyFingerprint(for episode: Episode) -> String? {
        transcriptSource(for: episode)?.bodyHash
    }

    static func load(_ episode: Episode, knownTranscriptHash: String? = nil) async -> Self {
        guard episode.unavailableReason == nil, episode.pendingTranscript == nil else { return Self() }
        func data(_ name: String) -> Data? {
            guard let url = asset(name, for: episode), LocalAudio.isPlayable(url) else { return nil }
            return try? Data(contentsOf: url)
        }

        var result = Self()
        let sourceVersion = transcriptVersion(for: episode)
        let source = transcriptSource(for: episode)
        let transcript = source.flatMap { try? JSONDecoder().decode(Transcript.self, from: $0.data) }
        let bodyHash = source?.bodyHash ?? knownTranscriptHash
        result.transcriptBodyHash = bodyHash
        let pointListenBytes = data(PointListening.indexFileName)
        let verifiedEpisodeAudio: PointListenAudio?
        if pointListenBytes != nil || transcript?.audio_sha256 != nil {
            verifiedEpisodeAudio = try? await PointListenAudio.load(episode.audioURL)
        } else {
            verifiedEpisodeAudio = nil
        }
        guard !Task.isCancelled, transcriptVersion(for: episode) == sourceVersion else { return Self() }

        if let pointListenBytes,
           let index = try? JSONDecoder().decode(PointListenIndex.self, from: pointListenBytes),
           let packet = ["extract.json", "extract.live.json"].lazy
            .compactMap({ data($0).flatMap(ExtractPacketDecoding.decode) }).first(where: { $0.packetId == index.packetId }),
           let audio = verifiedEpisodeAudio, audio.isCurrent {
            let packet = ExtractDisplay.reconcileTranscriptFingerprint(packet, currentTranscriptHash: bodyHash)
            result.index = index
            result.packet = packet
            result.nodes = PointListening.rows(packet: packet, index: index).filter {
                PointListening.refusal(row: $0, index: index, packet: packet, episodeID: episode.id,
                                       audioHash: audio.sha256, duration: audio.duration, currentTranscriptHash: bodyHash) == nil
            }.sorted { ($0.tStart ?? 0) < ($1.tStart ?? 0) }
            result.picks = ListenPicks.select(
                nodes: result.nodes,
                index: index,
                packet: packet,
                episode: episode,
                audioHash: audio.sha256,
                duration: audio.duration,
                currentTranscriptHash: bodyHash
            )
        }

        if let transcript {
            let canSeekTranscript = TranscriptSeekGate.isAllowed(
                matchesAudio: true,
                isStructuredSegments: transcript.hasStructuredSegments,
                timeline: transcript.timeline,
                declaredAudioSHA256: transcript.audio_sha256,
                actualAudioSHA256: verifiedEpisodeAudio?.sha256,
                audioDuration: verifiedEpisodeAudio?.duration,
                segmentTimings: transcript.segmentTimings
            )
            result.transcriptTimeline = transcript.timeline
            result.hasSeekableTranscript = canSeekTranscript
            result.lines = transcript.makeLines(seekable: canSeekTranscript)
        }

        if result.index != nil || result.hasSeekableTranscript {
            result.audio = verifiedEpisodeAudio
        }

        return result
    }

    struct Transcript: Decodable {
        struct Segment: Decodable {
            let id: String?
            let text: String?
            let zh: String?
            let en: String?
            let t_start: Double?
            let t_end: Double?

            enum CodingKeys: String, CodingKey {
                case id, text, zh, en, t_start, t_end
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                if let s = try? c.decodeIfPresent(String.self, forKey: .id) {
                    id = s
                } else if let n = try? c.decodeIfPresent(Int.self, forKey: .id) {
                    id = String(n)
                } else {
                    id = nil
                }
                text = try? c.decodeIfPresent(String.self, forKey: .text)
                zh = try? c.decodeIfPresent(String.self, forKey: .zh)
                en = try? c.decodeIfPresent(String.self, forKey: .en)
                t_start = try? c.decodeIfPresent(Double.self, forKey: .t_start)
                t_end = try? c.decodeIfPresent(Double.self, forKey: .t_end)
            }
        }
        let segments: [Segment]?
        let text: String?
        let audio_sha256: String?
        let timeline: String?

        private struct ParsedSegment {
            let lineID: String
            let displayText: String
            let originalText: String?
            let rawStart: Double?
            let rawEnd: Double?
        }

        private var parsedSegments: [ParsedSegment] {
            (segments ?? []).enumerated().compactMap { index, segment in
                let validZh = TranscriptFingerprint.stripped(segment.zh)
                let validText = TranscriptFingerprint.stripped(segment.text)
                let validEn = TranscriptFingerprint.stripped(segment.en)
                guard let display = validZh ?? validText else { return nil }

                let original: String?
                if let validEn, validEn != display {
                    original = validEn
                } else if validZh != nil, let validText, validText != display {
                    original = validText
                } else {
                    original = nil
                }

                let lineID = (segment.id?.isEmpty == false) ? segment.id! : "line-\(index)"
                return ParsedSegment(
                    lineID: lineID,
                    displayText: display,
                    originalText: original,
                    rawStart: segment.t_start,
                    rawEnd: segment.t_end
                )
            }
        }

        var hasStructuredSegments: Bool {
            !parsedSegments.isEmpty
        }

        var segmentTimings: [TranscriptSeekGate.SegmentTiming] {
            parsedSegments.map {
                TranscriptSeekGate.SegmentTiming(start: $0.rawStart, end: $0.rawEnd)
            }
        }

        func makeLines(seekable: Bool) -> [Line] {
            let items = parsedSegments
            if !items.isEmpty {
                return items.map { item in
                    let start = item.rawStart.flatMap { $0.isFinite ? $0 : nil }
                    let end = item.rawEnd.flatMap { $0.isFinite ? $0 : nil }
                    return Line(
                        id: item.lineID,
                        displayText: item.displayText,
                        originalText: item.originalText,
                        start: start,
                        end: end,
                        isSeekable: seekable
                    )
                }
            }
            return TranscriptFingerprint.splitDisplayLines(text ?? "").enumerated().map { index, value in
                Line(id: "line-\(index)", displayText: value, originalText: nil, start: nil, end: nil, isSeekable: false)
            }
        }

        var lines: [Line] {
            makeLines(seekable: false)
        }

        var paragraphs: [String] { lines.map(\.displayText) }
    }
}
