import AVFoundation
import Foundation

/// Reading lines can carry source timestamps. Point jumps require a final-audio index and sentence.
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

        #if DEBUG || os(macOS)
        private static let decimalLock = NSLock()
        nonisolated(unsafe) private static var decimalChecks = 0
        static var decimalCheckCountForTesting: Int { decimalLock.withLock { decimalChecks } }
        static func resetDecimalCheckCountForTesting() { decimalLock.withLock { decimalChecks = 0 } }
        #endif

        func matchesPointListen(needle: Data, start rowStart: Decimal, end rowEnd: Decimal,
                                approxStart: Double? = nil, approxEnd: Double? = nil) -> Bool {
            guard isSeekable, let rawStart = start, let rawEnd = end,
                  rawStart.isFinite, rawEnd.isFinite else { return false }
            if let approxStart, abs(rawStart - approxStart) > 0.06 { return false }
            if let approxEnd, abs(rawEnd - approxEnd) > 0.06 { return false }
            #if DEBUG || os(macOS)
            Self.decimalLock.withLock { Self.decimalChecks += 1 }
            #endif
            guard let start = Self.pointListenDecimal(rawStart),
                  let end = Self.pointListenDecimal(rawEnd),
                  abs(start - rowStart) <= Self.pointListenTolerance,
                  abs(end - rowEnd) <= Self.pointListenTolerance else { return false }
            // Literal UTF-8 matching preserves code points even inside an extended grapheme cluster.
            return Data(TranscriptFingerprint.removingPythonWhitespace(displayText).utf8).range(of: needle) != nil
        }

        private static let pointListenLocale = Locale(identifier: "en_US_POSIX")
        private static let pointListenTolerance = Decimal(5) / Decimal(100)

        fileprivate static func pointListenDecimal(_ seconds: Double) -> Decimal? {
            guard seconds.isFinite else { return nil }
            return Decimal(string: String(seconds), locale: pointListenLocale)
        }
    }

    private var orderedDuration: Double?
    var usesBinaryCaptionLookup: Bool { orderedDuration != nil }
    private(set) var longestTime: Double = 0
    private(set) var anchorOrder: [String: Int] = [:]
    private var independentNodes: [ListenViewpoint]?
    private(set) var formattedLineStarts: [String?] = []

    func formattedStart(at index: Int) -> String? {
        formattedLineStarts.indices.contains(index) ? formattedLineStarts[index] : nil
    }

    mutating func prepareDisplay() {
        formattedLineStarts = lines.map { $0.seekSeconds.map(listenClock) }
        independentNodes = nodes.filter { paragraphByNodeID[$0.id] == nil }
        let independent = independentNodes ?? []
        anchorOrder.removeAll(keepingCapacity: true)
        for (i,node) in independent.enumerated() { anchorOrder[node.id] = i }
        for i in lines.indices { anchorOrder["paragraph-\(i)"] = i + independent.count }
        let times = lines.compactMap(\.start) + nodes.compactMap(\.tStart) + picks.map(\.tStart)
        longestTime = times.filter { $0.isFinite && $0 >= 0 }.max() ?? 0
    }
    var lines: [Line] = [] {
        didSet { orderedDuration = nil }
    }
    var nodes: [ListenViewpoint] = []
    var audio: PointListenAudio?
    var index: PointListenIndex?
    var packet: ExtractionPacket?
    var picks: [ListenPick] = []
    var transcriptBodyHash: String?
    var transcriptTimeline: String?
    var hasSeekableTranscript: Bool = false

    var paragraphs: [String] { lines.map(\.displayText) }

    // The guide owns the full outline. Use the very same bound sentences for
    // caption scrolling and search, without changing a point's seek target.
    private(set) var paragraphByNodeID: [String: Int] = [:]

    var standaloneNodes: [ListenViewpoint] {
        independentNodes ?? nodes.filter { paragraphByNodeID[$0.id] == nil }
    }

    func captionAnchor(for nodeID: String) -> String {
        paragraphByNodeID[nodeID].map { "paragraph-\($0)" } ?? nodeID
    }

    /// Active caption anchor at `seconds`, independent of viewpoint nodes when a seekable transcript exists.
    /// Holds the previous sentence during silent gaps between sentences so highlight and「回到当前」never flicker.
    func activeCaptionAnchor(
        at seconds: Double,
        duration: Double,
        isCurrentEpisode: Bool = true,
        isAudioCurrent: Bool = true,
        isPendingTranscript: Bool = false,
        isUnavailable: Bool = false
    ) -> String? {
        guard isCurrentEpisode, isAudioCurrent, !isPendingTranscript, !isUnavailable,
              seconds.isFinite, seconds >= 0,
              duration.isFinite, duration > 0 else {
            return nil
        }
        if hasSeekableTranscript, !lines.isEmpty {
            if let lineIndex = activeSeekableLineIndex(at: seconds, duration: duration) {
                return "paragraph-\(lineIndex)"
            }
        }
        return activeStandaloneNodeID(at: seconds, duration: duration)
    }

    private func activeStandaloneNodeID(at seconds: Double, duration: Double) -> String? {
        let candidates = standaloneNodes
        guard !candidates.isEmpty else { return nil }
        var valid: [(index: Int, id: String, start: Double, end: Double?)] = []
        for (index, node) in candidates.enumerated() {
            guard let start = node.tStart, start.isFinite, start >= 0, start < duration else { continue }
            if let end = node.tEnd {
                guard end.isFinite, end > start, end <= duration else { continue }
                valid.append((index, node.id, start, end))
            } else {
                valid.append((index, node.id, start, nil))
            }
        }
        let started = valid.filter { $0.start <= seconds }
        guard !started.isEmpty else { return nil }
        let covering = started.filter { item in
            guard let end = item.end else { return false }
            return seconds < end
        }
        if let exact = covering.max(by: { lhs, rhs in
            lhs.start == rhs.start ? lhs.index < rhs.index : lhs.start < rhs.start
        }) {
            return exact.id
        }
        return started.max(by: { lhs, rhs in
            lhs.start == rhs.start ? lhs.index < rhs.index : lhs.start < rhs.start
        })?.id
    }

    // Only use upper bound for an entirely verified, ordered, non-overlapping timeline.
    private mutating func prepareCaptionLookup(duration: Double) {
        orderedDuration = nil
        guard hasSeekableTranscript, duration.isFinite, duration > 0, !lines.isEmpty else { return }
        var previousEnd = 0.0
        for line in lines {
            guard let s = line.seekSeconds, s >= previousEnd, s < duration,
                  let e = line.end, e.isFinite, e > s,
                  e <= duration + TranscriptSeekGate.durationToleranceSeconds else { return }
            previousEnd = e
        }
        orderedDuration = duration
    }

    private func activeSeekableLineIndex(at seconds: Double, duration: Double) -> Int? {
        if orderedDuration == duration {
            var lo = 0, hi = lines.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                guard let start = lines[mid].seekSeconds else { return nil }
                if start <= seconds { lo = mid + 1 } else { hi = mid }
            }
            return lo == 0 ? nil : lo - 1
        }
        // Preserve exact-match precedence and original-index tie breaks on unusual timelines.
        var validLines: [(index: Int, start: Double, end: Double?)] = []
        for (index, line) in lines.enumerated() {
            guard let start = line.seekSeconds, start < duration else { continue }
            if let end = line.end {
                guard end.isFinite, end > start,
                      end <= duration + TranscriptSeekGate.durationToleranceSeconds else { continue }
                validLines.append((index, start, end))
            } else {
                validLines.append((index, start, nil))
            }
        }

        let started = validLines.filter { $0.start <= seconds }
        guard !started.isEmpty else { return nil }

        let covering = started.filter { item in
            guard let end = item.end else { return false }
            return seconds < end
        }
        if let exact = covering.max(by: { lhs, rhs in
            lhs.start == rhs.start ? lhs.index < rhs.index : lhs.start < rhs.start
        }) {
            return exact.index
        }

        return started.max(by: { lhs, rhs in
            lhs.start == rhs.start ? lhs.index < rhs.index : lhs.start < rhs.start
        })?.index
    }

    private mutating func bindCaptionParagraphs() {
        guard hasSeekableTranscript else { return }
        for node in nodes {
            guard let start = node.tStart, let end = node.tEnd, let span = node.span,
                  let window = Self.pointListenWindow(start: start, end: end) else { continue }
            let needle = Data(TranscriptFingerprint.removingPythonWhitespace(span).utf8)
            guard !needle.isEmpty else { continue }
            paragraphByNodeID[node.id] = lines.firstIndex { line in
                // Skip distant lines before doing the exact decimal and UTF-8 checks.
                guard let seconds = line.seekSeconds, abs(seconds - start) < 1 else { return false }
                return line.matchesPointListen(needle: needle, start: window.start, end: window.end, approxStart: start, approxEnd: end)
            }
        }
    }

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
    #if DEBUG || os(macOS)
    private static var transcriptAudioVerifier = RevisionAssetVerifier()
    static var transcriptAudioVerifierForTesting: RevisionAssetVerifier { transcriptAudioVerifier }
    static func resetTranscriptAudioVerifierForTesting() {
        transcriptAudioVerifier = RevisionAssetVerifier()
    }
    #else
    private static let transcriptAudioVerifier = RevisionAssetVerifier()
    #endif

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

    static func audioVersion(for episode: Episode) -> AssetVersion? {
        let url = episode.audioURL
        let fingerprint = transcriptAudioVerifier.fingerprint(of: url)
        return AssetVersion(url: url, inode: fingerprint?.inode,
                            byteCount: fingerprint?.size, modified: fingerprint?.modified)
    }

    static func pointListenWindow(start: Double, end: Double) -> (start: Decimal, end: Decimal)? {
        guard let start = Line.pointListenDecimal(start), let end = Line.pointListenDecimal(end) else { return nil }
        return (start, end)
    }

    struct TranscriptSnapshot {
        var bodyHash: String?
        var timeline: String?
        var lines: [Line] = []

        var hasSeekableTranscript: Bool { lines.first?.isSeekable == true }
        var seekableLines: [Line] { hasSeekableTranscript ? lines : [] }
    }

    private struct TranscriptSource {
        let data: Data
        let bodyHash: String?

        var transcript: Transcript? { try? JSONDecoder().decode(Transcript.self, from: data) }
    }

    /// Audio ownership is checked from the raw JSON, even when rendering cannot decode legacy segments.
    private static func transcriptSource(for episode: Episode, verifiedAudio: PointListenAudio? = nil) -> TranscriptSource? {
        guard !episode.declaresChineseOriginal || episode.isChineseOriginal,
              episode.pendingTranscript == nil, episode.unavailableReason == nil,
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
            if let verifiedAudio {
                guard verifiedAudio.sha256 == declaredAudio else { return nil }
            } else {
                guard (try? transcriptAudioVerifier.validate(episode.audioURL, digest: declaredAudio)) != nil else { return nil }
            }
        }
        return TranscriptSource(data: data, bodyHash: TranscriptFingerprint.bodyHash(fromTranscriptObject: object))
    }

    static func transcriptBodyFingerprint(for episode: Episode) -> String? {
        transcriptSource(for: episode)?.bodyHash
    }

    private static func transcriptSnapshot(
        _ transcript: Transcript?, bodyHash: String?, audioHash: String?, duration: Double?
    ) -> TranscriptSnapshot {
        guard let transcript else { return TranscriptSnapshot(bodyHash: bodyHash) }
        let canSeek = TranscriptSeekGate.isAllowed(
            matchesAudio: true,
            isStructuredSegments: transcript.hasStructuredSegments,
            timeline: transcript.timeline,
            declaredAudioSHA256: transcript.audio_sha256,
            actualAudioSHA256: audioHash,
            audioDuration: duration,
            segmentTimings: transcript.segmentTimings
        )
        return TranscriptSnapshot(bodyHash: bodyHash, timeline: transcript.timeline,
                                  lines: transcript.makeLines(seekable: canSeek))
    }

    /// Visible library rows only. Reuse the transcript verifier's file-stamp cache instead of
    /// hashing every episode again on the main thread. Legacy episodes with ready deep extracts
    /// but no point-listen index or non-seekable transcript keep their honest guide count.
    static func listBadge(for episode: Episode, packet: ExtractionPacket) async -> String? {
        let indexVersion = assetVersion(PointListening.indexFileName, for: episode)
        let bodyVersion = transcriptVersion(for: episode)
        guard packet.status == .ready, packet.mode != .light, !ExtractDisplay.isPlaceholderDeep(packet),
              episode.pendingTranscript == nil, episode.isPlayableNow else { return nil }

        let source = transcriptSource(for: episode)
        let bodyHash = source?.bodyHash
        if let bodyHash,
           ExtractDisplay.reconcileTranscriptFingerprint(packet, currentTranscriptHash: bodyHash).status != .ready {
            return nil
        }

        func legacyGuideBadge() -> String? {
            let count = PointListening.guideRows(packet: packet, index: nil, isTextReading: episode.isTextReading).count
            guard count > 0, !Task.isCancelled,
                  indexVersion == assetVersion(PointListening.indexFileName, for: episode),
                  bodyVersion == transcriptVersion(for: episode) else { return nil }
            return episode.isTextReading ? "\(count) 小节" : "\(count) 要点"
        }

        guard let url = episode.publishedAsset(PointListening.indexFileName), LocalAudio.isPlayable(url) else {
            return legacyGuideBadge()
        }
        guard let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(PointListenIndex.self, from: data),
              let duration = try? await AVURLAsset(url: episode.audioURL).load(.duration).seconds,
              !Task.isCancelled else { return nil }

        guard let source, let bodyHash,
              let transcript = source.transcript else {
            return nil
        }
        guard (try? transcriptAudioVerifier.validate(episode.audioURL, digest: index.audioSHA256,
                                                     checkCancellation: true)) != nil else { return nil }
        let snapshot = transcriptSnapshot(transcript, bodyHash: bodyHash, audioHash: index.audioSHA256, duration: duration)
        guard transcript.audio_sha256 == index.audioSHA256, snapshot.hasSeekableTranscript else {
            if transcript.audio_sha256 == nil && !snapshot.hasSeekableTranscript {
                return legacyGuideBadge()
            }
            return nil
        }
        func refusal(_ row: ListenViewpoint) -> String? {
            PointListening.refusal(row: row, index: index, packet: packet, episodeID: episode.id,
                                   audioHash: index.audioSHA256, duration: duration,
                                   seekableLines: snapshot.seekableLines, currentTranscriptHash: bodyHash)
        }
        let rows = PointListening.guideRows(packet: packet, index: index, isTextReading: episode.isTextReading,
                                            refusal: refusal)
        let count = PointListening.jumpableCount(rows: rows.map(\.row), packet: packet, refusal: refusal)
        guard count > 0, !Task.isCancelled,
              indexVersion == assetVersion(PointListening.indexFileName, for: episode),
              bodyVersion == transcriptVersion(for: episode) else { return nil }
        return episode.isTextReading ? "\(count) 小节" : "\(count) 要点"
    }

    /// A nil snapshot means the episode or verified audio is no longer usable.
    /// Missing or changing transcript data yields an empty snapshot with no seekable lines.
    static func currentTranscript(for episode: Episode, audio: PointListenAudio) -> TranscriptSnapshot? {
        guard episode.pendingTranscript == nil, episode.isPlayableNow,
              audio.url == episode.audioURL, audio.isCurrent else { return nil }
        let version = transcriptVersion(for: episode)
        let source = transcriptSource(for: episode, verifiedAudio: audio)
        let snapshot = transcriptSnapshot(source?.transcript, bodyHash: source?.bodyHash, audioHash: audio.sha256, duration: audio.duration)
        guard audio.isCurrent else { return nil }
        guard transcriptVersion(for: episode) == version else { return TranscriptSnapshot() }
        return snapshot
    }

    static func load(_ episode: Episode, knownTranscriptHash: String? = nil) async -> Self {
        guard !episode.declaresChineseOriginal || episode.isChineseOriginal else { return Self() }
        guard episode.unavailableReason == nil, episode.pendingTranscript == nil else { return Self() }
        func data(_ name: String) -> Data? {
            guard let url = asset(name, for: episode), LocalAudio.isPlayable(url) else { return nil }
            return try? Data(contentsOf: url)
        }

        var result = Self()
        let sourceVersion = transcriptVersion(for: episode)
        let source = transcriptSource(for: episode)
        let transcript = source?.transcript
        let bodyHash = source?.bodyHash ?? knownTranscriptHash
        result.transcriptBodyHash = bodyHash
        let pointListenBytes = data(PointListening.indexFileName)
        let verifiedEpisodeAudio: PointListenAudio?
        if pointListenBytes != nil || transcript?.audio_sha256 != nil {
            let audio = try? await PointListenAudio.load(episode.audioURL)
            verifiedEpisodeAudio = audio?.isCurrent == true ? audio : nil
        } else {
            verifiedEpisodeAudio = nil
        }
        guard !Task.isCancelled, transcriptVersion(for: episode) == sourceVersion else { return Self() }

        let snapshot = transcriptSnapshot(transcript, bodyHash: bodyHash, audioHash: verifiedEpisodeAudio?.sha256, duration: verifiedEpisodeAudio?.duration)
        result.lines = snapshot.lines
        result.transcriptTimeline = snapshot.timeline
        result.hasSeekableTranscript = snapshot.hasSeekableTranscript
        if let audio = verifiedEpisodeAudio {
            result.prepareCaptionLookup(duration: audio.duration)
        }
        if let pointListenBytes,
           let index = try? JSONDecoder().decode(PointListenIndex.self, from: pointListenBytes),
           let packet = ["extract.json", "extract.live.json"].lazy
            .compactMap({ data($0).flatMap(ExtractPacketDecoding.decode) }).first(where: { $0.packetId == index.packetId }),
           let audio = verifiedEpisodeAudio {
            let packet = ExtractDisplay.reconcileTranscriptFingerprint(packet, currentTranscriptHash: bodyHash)
            result.index = index
            result.packet = packet
            result.nodes = PointListening.rows(packet: packet, index: index).filter {
                PointListening.refusal(row: $0, index: index, packet: packet, episodeID: episode.id,
                                       audioHash: audio.sha256, duration: audio.duration,
                                       seekableLines: snapshot.seekableLines, currentTranscriptHash: bodyHash) == nil
            }.sorted { ($0.tStart ?? 0) < ($1.tStart ?? 0) }
            result.picks = ListenPicks.select(
                nodes: result.nodes,
                index: index,
                packet: packet,
                episode: episode,
                audioHash: audio.sha256,
                duration: audio.duration,
                seekableLines: snapshot.seekableLines,
                currentTranscriptHash: bodyHash
            )
            if episode.isTextReading {
                result.nodes = ListenPicks.distinctTextNodes(result.nodes, packet: packet)
            }
            result.bindCaptionParagraphs()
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
