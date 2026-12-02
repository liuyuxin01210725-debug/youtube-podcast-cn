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

    static func load(_ episode: Episode) async -> Self {
        guard episode.unavailableReason == nil, episode.pendingTranscript == nil else { return Self() }
        let transcriptName = "transcript_zh.json"
        func asset(_ name: String) -> URL? {
            if let url = episode.publishedAsset(name) {
                return try? LibrarySnapshot.path(name, in: url.deletingLastPathComponent())
            }
            guard let old = episode.legacyCompanions, !old.declaredFiles.contains(name) else { return nil }
            return try? LibrarySnapshot.path(name, in: old.folder)
        }
        func data(_ name: String) -> Data? {
            guard let url = asset(name), LocalAudio.isPlayable(url) else { return nil }
            return try? Data(contentsOf: url)
        }

        var result = Self()
        var audioCache: [URL: PointListenAudio] = [:]
        func loadAudio(at url: URL) async -> PointListenAudio? {
            let standardized = url.standardizedFileURL
            if let cached = audioCache[standardized] {
                return cached
            }
            guard let loaded = try? await PointListenAudio.load(url) else { return nil }
            audioCache[standardized] = loaded
            return loaded
        }

        let transcript = data(transcriptName).flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
        let pointListenBytes = data(PointListening.indexFileName)
        let hasPointListenIndex = pointListenBytes != nil
        let trimmedDeclaredSHA = transcript?.audio_sha256?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDeclaredTranscriptSHA = trimmedDeclaredSHA.map { !$0.isEmpty } ?? false

        var matchesAudio = false
        if let transcript {
            matchesAudio = true
            if let old = episode.legacyCompanions, episode.publishedAsset(transcriptName) == nil {
                if let digest = transcript.audio_sha256 {
                    matchesAudio = digest == old.audioDigest
                } else if let url = try? LibrarySnapshot.path("output.mp3", in: old.folder) {
                    matchesAudio = (await loadAudio(at: url))?.sha256 == old.audioDigest
                } else {
                    matchesAudio = false
                }
            } else if let digest = transcript.audio_sha256 {
                if digest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    matchesAudio = false
                } else {
                    matchesAudio = (await loadAudio(at: episode.audioURL))?.sha256 == digest
                }
            }
        }

        guard !Task.isCancelled else { return result }

        var hasPointListen = false
        var verifiedEpisodeAudio: PointListenAudio?
        if hasPointListenIndex || hasDeclaredTranscriptSHA {
            verifiedEpisodeAudio = await loadAudio(at: episode.audioURL)
        }

        if let pointListenBytes,
           let index = try? JSONDecoder().decode(PointListenIndex.self, from: pointListenBytes),
           let packet = ["extract.json", "extract.live.json"].lazy
            .compactMap({ data($0).flatMap(ExtractPacketDecoding.decode) }).first(where: { $0.packetId == index.packetId }),
           let audio = verifiedEpisodeAudio {
            hasPointListen = true
            result.index = index
            result.packet = packet
            result.nodes = PointListening.rows(packet: packet, index: index).filter {
                PointListening.refusal(row: $0, index: index, packet: packet, episodeID: episode.id,
                                       audioHash: audio.sha256, duration: audio.duration) == nil
            }.sorted { ($0.tStart ?? 0) < ($1.tStart ?? 0) }
            result.picks = ListenPicks.select(
                nodes: result.nodes,
                index: index,
                packet: packet,
                episode: episode,
                audioHash: audio.sha256,
                duration: audio.duration
            )
        }

        if let transcript, matchesAudio {
            let canSeekTranscript = TranscriptSeekGate.isAllowed(
                matchesAudio: matchesAudio,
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

        if hasPointListen || result.hasSeekableTranscript {
            result.audio = verifiedEpisodeAudio
        } else {
            result.audio = nil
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
                let zh = segment.zh?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawText = segment.text?.trimmingCharacters(in: .whitespacesAndNewlines)
                let en = segment.en?.trimmingCharacters(in: .whitespacesAndNewlines)
                let validZh = (zh?.isEmpty == false) ? zh : nil
                let validText = (rawText?.isEmpty == false) ? rawText : nil
                let validEn = (en?.isEmpty == false) ? en : nil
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
            return (text?.split(whereSeparator: \.isNewline).map(String.init) ?? []).enumerated().map { index, value in
                Line(id: "line-\(index)", displayText: value, originalText: nil, start: nil, end: nil, isSeekable: false)
            }
        }

        var lines: [Line] {
            makeLines(seekable: false)
        }

        var paragraphs: [String] { lines.map(\.displayText) }
    }
}
