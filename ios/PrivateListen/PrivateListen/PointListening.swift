import AVFoundation
import CryptoKit
import Foundation

struct ListenViewpoint: Codable, Hashable, Identifiable {
    var id: String
    var viewpointText: String
    var span: String?
    var tStart: Double?
    var tEnd: Double?
    var indexInclude: Bool?
    var sourceKind: String?
    var sourcePointId: String?

    enum CodingKeys: String, CodingKey {
        case id, span
        case viewpointText = "viewpoint_text"
        case tStart = "t_start"
        case tEnd = "t_end"
        case indexInclude = "index_include"
        case sourceKind = "source_kind"
        case sourcePointId = "source_point_id"
    }
}

struct PointListenIndex: Codable, Hashable {
    var workId: String
    var packetId: String
    var transcriptHash: String
    var audioSHA256: String
    var outputVersion: String?
    var timeline: String
    var viewpoints: [ListenViewpoint]

    enum CodingKeys: String, CodingKey {
        case workId = "work_id"
        case packetId = "packet_id"
        case transcriptHash = "transcript_hash"
        case audioSHA256 = "audio_sha256"
        case outputVersion = "output_version"
        case timeline, viewpoints
    }
}

extension PointListenIndex {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        workId = try values.decode(String.self, forKey: .workId)
        packetId = try values.decode(String.self, forKey: .packetId)
        let hash = try values.decode(String.self, forKey: .transcriptHash)
        transcriptHash = TranscriptFingerprint.normalized(hash) ?? hash
        audioSHA256 = try values.decode(String.self, forKey: .audioSHA256)
        outputVersion = try values.decodeIfPresent(String.self, forKey: .outputVersion)
        timeline = try values.decode(String.self, forKey: .timeline)
        viewpoints = try values.decode([ListenViewpoint].self, forKey: .viewpoints)
    }
}

/// A locally verified final audio file. Never inferred from a packet/document hash.
struct PointListenAudio: Sendable {
    let url: URL
    let sha256: String
    let duration: Double
    private let fileSize: UInt64?
    private let modificationDate: Date?
    private let systemFileNumber: UInt64?

    static func load(_ url: URL) async throws -> PointListenAudio {
        let before = try FileManager.default.attributesOfItem(atPath: url.path)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        let result = PointListenAudio(url: url, sha256: hash, duration: duration,
            fileSize: (before[.size] as? NSNumber)?.uint64Value,
            modificationDate: before[.modificationDate] as? Date,
            systemFileNumber: (before[.systemFileNumber] as? NSNumber)?.uint64Value)
        guard duration.isFinite, duration > 0, result.isCurrent else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }

    var isCurrent: Bool {
        guard let now = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return fileSize == (now[.size] as? NSNumber)?.uint64Value
            && modificationDate == now[.modificationDate] as? Date
            && systemFileNumber == (now[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

enum PointListening {
    static let indexFileName = "point-listen.json"

    /// 第四十九关：无可读点段（index == nil：库里无 point-listen.json，或文件在但 App 严格解码读不出，
    /// 导读页 verify() 都不会装入 index）时，导读页每条目前的小标签。
    /// 与顶部提示 `GuideIndexBanner.noReadablePoints` 同口径，只取前半句，避免小标签过长。
    static let noReadablePointsLabel = "暂不支持跳听"

    /// The transport rounds to microseconds. A different id or end time does not move the playhead.
    static func landingTick(_ start: Double) -> Double {
        (start * 1_000_000).rounded()
    }

    struct Landings {
        private var starts = Set<Double>()
        private var chapters = Set<String>()

        mutating func accept(start: Double, chapter: String? = nil) -> Bool {
            guard start.isFinite, start >= 0 else { return false }
            let tick = landingTick(start)
            guard !starts.contains(tick) else { return false }
            if let chapter, !chapters.insert(chapter).inserted { return false }
            starts.insert(tick)
            return true
        }
    }

    /// Re-read the body and sentence axis at the transport boundary.
    static func currentRefusal(
        row: ListenViewpoint, index: PointListenIndex?, packet: ExtractionPacket,
        episode: Episode, audio: PointListenAudio, knownTranscriptHash: String?,
        refresh: ((PlayerReading.TranscriptSnapshot?) -> Void)? = nil
    ) -> String? {
        let transcript = PlayerReading.currentTranscript(for: episode, audio: audio)
        refresh?(transcript)
        guard let transcript else {
            return changedFinalAudioCannotJumpHere
        }
        return refusal(row: row, index: index, packet: packet, episodeID: episode.id,
                       audioHash: audio.sha256, duration: audio.duration, seekableLines: transcript.seekableLines,
                       currentTranscriptHash: transcript.bodyHash ?? knownTranscriptHash)
    }

    struct GuideRow: Identifiable, Hashable {
        let row: ListenViewpoint
        let displayTitle: String

        var id: String { row.id }
    }

    static func guideRows(
        packet: ExtractionPacket,
        index: PointListenIndex?,
        isTextReading: Bool,
        refusal: (ListenViewpoint) -> String? = { _ in nil }
    ) -> [GuideRow] {
        guard isTextReading else {
            let baseRows = rows(packet: packet, index: index)
            guard index != nil else {
                return baseRows.map { GuideRow(row: $0, displayTitle: $0.viewpointText) }
            }
            var deduped: [GuideRow] = []
            var positionByTick: [Double: Int] = [:]
            var positionByChapter: [String: Int] = [:]
            for row in baseRows {
                let item = GuideRow(row: row, displayTitle: row.viewpointText)
                let tick = row.tStart.flatMap { ($0.isFinite && $0 >= 0) ? landingTick($0) : nil }
                let chapter = chapterID(for: row, in: packet)
                let existingPos = tick.flatMap { positionByTick[$0] } ?? chapter.flatMap { positionByChapter[$0] }
                if let position = existingPos {
                    if refusal(deduped[position].row) != nil, refusal(row) == nil {
                        deduped[position] = item
                    }
                    if let tick { positionByTick[tick] = position }
                    if let chapter { positionByChapter[chapter] = position }
                } else {
                    let pos = deduped.count
                    deduped.append(item)
                    if let tick { positionByTick[tick] = pos }
                    if let chapter { positionByChapter[chapter] = pos }
                }
            }
            return deduped
        }

        let claimsByID = Dictionary(
            packet.claims.filter { $0.status != .discarded }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let methodsByID = Dictionary(
            packet.methods.filter { $0.status != .discarded }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if let index {
            let baseRows = rows(packet: packet, index: index)
            var sectionRows: [GuideRow] = []
            var positions: [String: Int] = [:]
            var positionByTick: [Double: Int] = [:]

            for row in baseRows {
                guard let resolved = textSectionMeta(
                    for: row,
                    claimsByID: claimsByID,
                    methodsByID: methodsByID
                ) else {
                    continue
                }
                let item = GuideRow(row: row, displayTitle: resolved.title)
                let tick = row.tStart.flatMap { ($0.isFinite && $0 >= 0) ? landingTick($0) : nil }
                let existingPos = positions[resolved.key] ?? tick.flatMap { positionByTick[$0] }
                if let position = existingPos {
                    // Keep the original row and star identity unless only its sibling is bound.
                    if refusal(sectionRows[position].row) != nil, refusal(row) == nil {
                        sectionRows[position] = item
                    }
                    positions[resolved.key] = position
                    if let tick { positionByTick[tick] = position }
                } else {
                    let pos = sectionRows.count
                    positions[resolved.key] = pos
                    if let tick { positionByTick[tick] = pos }
                    sectionRows.append(item)
                }
            }

            if !sectionRows.isEmpty {
                return sectionRows
            }
            // 索引在但绑不到确认小节：改读提炼包已知小节供只读（下方）。
        }

        var fallback: [(key: String, item: GuideRow)] = []
        var seenKeys = Set<String>()

        for claim in packet.claims where claim.status != .discarded {
            guard let title = trimmedNonEmpty(claim.attrs?["chapter_title"]) else { continue }
            let key = trimmedNonEmpty(claim.attrs?["chapter_id"]) ?? title
            guard seenKeys.insert(key).inserted else { continue }
            let row = ListenViewpoint(
                id: "claim-" + claim.id,
                viewpointText: title,
                span: claim.span,
                tStart: claim.tStart,
                tEnd: claim.tEnd,
                sourceKind: "claim",
                sourcePointId: claim.id
            )
            fallback.append((key, GuideRow(row: row, displayTitle: title)))
        }

        for method in packet.methods where method.status != .discarded && method.pointType == "article_chapter" {
            guard let title = trimmedNonEmpty(method.title) else { continue }
            let key = trimmedNonEmpty(method.params?["chapter_id"]) ?? title
            guard seenKeys.insert(key).inserted else { continue }
            let row = ListenViewpoint(
                id: "method-" + method.id,
                viewpointText: title,
                span: method.span,
                tStart: method.tStart,
                tEnd: method.tEnd,
                sourceKind: "method",
                sourcePointId: method.id
            )
            fallback.append((key, GuideRow(row: row, displayTitle: title)))
        }

        return fallback.enumerated().sorted {
            let left = $0.element.item.row.tStart.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? .infinity
            let right = $1.element.item.row.tStart.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? .infinity
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element.item)
    }

    private static func textSectionMeta(
        for row: ListenViewpoint,
        claimsByID: [String: ExtractClaim],
        methodsByID: [String: ExtractMethod]
    ) -> (key: String, title: String)? {
        if row.sourceKind == "claim",
           let pointID = row.sourcePointId,
           let claim = claimsByID[pointID],
           let title = trimmedNonEmpty(claim.attrs?["chapter_title"]) {
            let key = trimmedNonEmpty(claim.attrs?["chapter_id"]) ?? title
            return (key, title)
        }
        if row.sourceKind == "method",
           let pointID = row.sourcePointId,
           let method = methodsByID[pointID],
           method.pointType == "article_chapter",
           let title = trimmedNonEmpty(method.title) ?? trimmedNonEmpty(row.viewpointText) {
            let key = trimmedNonEmpty(method.params?["chapter_id"]) ?? title
            return (key, title)
        }
        return nil
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static func rows(packet: ExtractionPacket, index: PointListenIndex?) -> [ListenViewpoint] {
        if let index {
            guard Set(index.viewpoints.map(\.id)).count == index.viewpoints.count else { return [] }
            return index.viewpoints.filter { $0.indexInclude != false && !$0.viewpointText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        // Reading-only migration: actual statements/questions, never generic method titles.
        let claims = packet.claims.filter { $0.status != .discarded }.map {
            ListenViewpoint(id: "claim-" + $0.id, viewpointText: $0.text, span: $0.span, tStart: $0.tStart, tEnd: $0.tEnd,
                sourceKind: "claim", sourcePointId: $0.id)
        }
        let questions = packet.openQuestions.filter { $0.status != .discarded }.map {
            ListenViewpoint(id: "question-" + $0.id, viewpointText: $0.text, span: $0.span, tStart: $0.tStart, tEnd: $0.tEnd,
                sourceKind: "open", sourcePointId: $0.id)
        }
        return (claims + questions).enumerated().sorted {
            let left = $0.element.tStart.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? .infinity
            let right = $1.element.tStart.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? .infinity
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }

    static func chapterID(for row: ListenViewpoint, in packet: ExtractionPacket) -> String? {
        guard let pointID = trimmedNonEmpty(row.sourcePointId) else { return nil }
        let kind = row.sourceKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if kind == "claim" || kind.isEmpty,
           let claim = packet.claims.first(where: { $0.id == pointID && $0.status != .discarded }),
           let chapter = trimmedNonEmpty(claim.attrs?["chapter_id"]) {
            return chapter
        }
        if kind == "method" || kind.isEmpty,
           let method = packet.methods.first(where: { $0.id == pointID && $0.status != .discarded && $0.pointType == "article_chapter" }),
           let chapter = trimmedNonEmpty(method.params?["chapter_id"]) {
            return chapter
        }
        return nil
    }

    static func jumpableCount(
        rows: [ListenViewpoint],
        packet: ExtractionPacket? = nil,
        refusal: (ListenViewpoint) -> String?
    ) -> Int {
        var landings = Landings()
        return rows.reduce(into: 0) { count, row in
            let chapter = packet.flatMap { chapterID(for: row, in: $0) }
            if refusal(row) == nil, let start = row.tStart, landings.accept(start: start, chapter: chapter) {
                count += 1
            }
        }
    }

    /// 第五十关：导读页每条目前的小标签，其余 refusal 分支按「整集 / 单条」两套口径归并为人话
    /// （Neon post49 裁定）。只换字：分支顺序、返回 nil（可跳）与非 nil（不可跳）的判定一律不变。
    /// 整集类：提炼包 / 点段 / 成片 / 译稿层面的原因，同一集所有条目都会显示同一句。
    static let episodeNotJumpableLabel = "本集暂不支持跳听"
    /// 文字朗读路径上的对应小标签；播客路径与常量 `episodeNotJumpableLabel` 保持原样。
    static let textReadingNotJumpableLabel = "本篇暂不支持跳听"
    /// 单条类：只有这一条自己没有可用起点 / 时间范围 / 对不上成片译稿句。
    static let rowNotJumpableLabel = "本条暂不支持跳听"

    static func localizedRefusalLabel(_ label: String, isTextReading: Bool) -> String {
        guard isTextReading else { return label }
        return label == episodeNotJumpableLabel ? textReadingNotJumpableLabel : label
    }

    static func refusal(
        row: ListenViewpoint, index: PointListenIndex?, packet: ExtractionPacket,
        episodeID: String, audioHash: String?, duration: Double,
        seekableLines: [PlayerReading.Line], currentTranscriptHash: String? = nil,
        isTextReading: Bool
    ) -> String? {
        refusal(
            row: row, index: index, packet: packet,
            episodeID: episodeID, audioHash: audioHash, duration: duration,
            seekableLines: seekableLines, currentTranscriptHash: currentTranscriptHash
        ).map { localizedRefusalLabel($0, isTextReading: isTextReading) }
    }

    /// 第五十二关：跳听在点击时被拒（点击前那一刻成片 / 译稿已变化，或暂时无法定位）后，页面上的提示。
    /// 导读页顶部（ExtractDetailSection，jumpRefused）与播放页精选区（PlayerView.jumpToPick）共用这一句，
    /// 旧两句：「成片已变化或无法定位，请重新打开本集核对。」/「成片已变化，无法跳到该精选」。
    /// `currentRefusal` 在译稿快照读不出时的返回值也用它（各调用方只判 nil / 非 nil，不展示）。
    static let changedFinalAudioCannotJumpHere = "内容已变化，暂时无法跳到这里"

    static func refusal(
        row: ListenViewpoint, index: PointListenIndex?, packet: ExtractionPacket,
        episodeID: String, audioHash: String?, duration: Double,
        seekableLines: [PlayerReading.Line], currentTranscriptHash: String? = nil
    ) -> String? {
        guard packet.status == .ready, packet.mode != .light,
              !ExtractDisplay.isPlaceholderDeep(packet) else { return episodeNotJumpableLabel }
        guard let index else { return noReadablePointsLabel }
        guard index.workId == episodeID, packet.workId == episodeID,
              !index.packetId.isEmpty, index.packetId == packet.packetId else { return episodeNotJumpableLabel }
        guard let fingerprint = TranscriptFingerprint.normalized(index.transcriptHash),
              fingerprint == TranscriptFingerprint.normalized(packet.transcriptHash) else { return episodeNotJumpableLabel }
        if let currentTranscriptHash, fingerprint != TranscriptFingerprint.normalized(currentTranscriptHash) {
            return episodeNotJumpableLabel
        }
        guard index.timeline == "output.mp3.seconds" else { return episodeNotJumpableLabel }
        guard Set(index.viewpoints.map(\.id)).count == index.viewpoints.count,
              index.viewpoints.allSatisfy({ !$0.id.isEmpty }) else { return episodeNotJumpableLabel }
        guard isHex(index.audioSHA256, count: 64), let audioHash,
              index.audioSHA256 == audioHash else { return episodeNotJumpableLabel }
        guard duration.isFinite, duration > 0 else { return episodeNotJumpableLabel }
        guard row.indexInclude != false, index.viewpoints.contains(row),
              let start = row.tStart else { return rowNotJumpableLabel }
        guard start.isFinite, start >= 0 else { return rowNotJumpableLabel }
        guard start < duration else { return rowNotJumpableLabel }
        if let end = row.tEnd {
            guard end.isFinite, end > start else { return rowNotJumpableLabel }
            guard end <= duration else { return rowNotJumpableLabel }
        }
        guard seekableLines.contains(where: \.isSeekable) else { return episodeNotJumpableLabel }
        guard let end = row.tEnd, let span = row.span,
              let window = PlayerReading.pointListenWindow(start: start, end: end) else {
            return rowNotJumpableLabel
        }
        let needle = Data(TranscriptFingerprint.removingPythonWhitespace(span).utf8)
        guard !needle.isEmpty, seekableLines.contains(where: {
            $0.matchesPointListen(needle: needle, start: window.start, end: window.end, approxStart: start, approxEnd: end)
        }) else { return rowNotJumpableLabel }
        return nil
    }

    private static func isHex(_ value: String, count: Int) -> Bool {
        value.count == count && value.allSatisfy { "0123456789abcdef".contains($0) }
    }
}

struct GuideDisplayRow: Identifiable, Equatable, Sendable {
    let row: ListenViewpoint
    let displayTitle: String
    let pointID: String
    let timeLabel: String?
    let refusalReason: String?
    var id: String { row.id }
    var isJumpable: Bool { refusalReason == nil && row.tStart != nil }
}

struct GuideDisplaySnapshot: Equatable, Sendable {
    let rows: [GuideDisplayRow]
    let jumpableCount: Int
    var hasAnyRow: Bool { !rows.isEmpty }
}

enum GuideDisplayState: Equatable {
    case unverified
    case ready(GuideDisplaySnapshot)
}

extension PointListening {
    static func buildGuideSnapshot(
        packet: ExtractionPacket, index: PointListenIndex?, episodeID: String,
        unavailableReasonLabel: String?, audioHash: String?, duration: Double,
        seekableLines: [PlayerReading.Line], currentTranscriptHash: String?,
        isTextReading: Bool, formatTime: (Double) -> String
    ) -> GuideDisplaySnapshot {
        var refusalCache: [String: String?] = [:]
        func reasonFor(_ row: ListenViewpoint) -> String? {
            if let cached = refusalCache[row.id] { return cached }
            let reason = unavailableReasonLabel ?? PointListening.refusal(
                row: row, index: index, packet: packet, episodeID: episodeID,
                audioHash: audioHash, duration: duration, seekableLines: seekableLines,
                currentTranscriptHash: currentTranscriptHash, isTextReading: isTextReading)
            refusalCache.updateValue(reason, forKey: row.id)
            return reason
        }
        let items = guideRows(packet: packet, index: index, isTextReading: isTextReading, refusal: reasonFor)
        let count = jumpableCount(rows: items.map(\.row), packet: packet, refusal: reasonFor)
        let rows = items.map { item in
            let row = item.row
            let reason = reasonFor(row)
            var label: String?
            if reason == nil, let start = row.tStart, start.isFinite, start >= 0, start < Double(Int.max) {
                label = formatTime(start)
            }
            return GuideDisplayRow(row: row, displayTitle: item.displayTitle,
                                   pointID: row.sourcePointId ?? row.id,
                                   timeLabel: label, refusalReason: reason)
        }
        return GuideDisplaySnapshot(rows: rows, jumpableCount: count)
    }
}
