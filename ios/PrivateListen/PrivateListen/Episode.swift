import Foundation

struct Episode: Identifiable, Hashable {
    /// 第五十三关：rawValue 即展示字，资料库行 meta / 播放器错误区 / 导读页条目小标签共用。
    /// 只换字，case 与判定不变。旧字：「当前音轨缺失或校验失败」/「节目版本无法验证」。
    /// 与第五十一关导读页顶部「本集暂时无法播放，以下仅供阅读。」同以「本集」开头、同用「暂」，不打架；
    /// 顶部是总述，这里分说是音频还是版本。
    enum UnavailableReason: String {
        case audio = "本集音频暂不可用"
        case revision = "本集版本暂时无法确认"

        func label(isTextReading: Bool) -> String {
            guard isTextReading else { return rawValue }
            switch self {
            case .audio: return "本篇音频暂不可用"
            case .revision: return "本篇版本暂时无法确认"
            }
        }
    }

    var unavailableReasonLabel: String? {
        unavailableReason?.label(isTextReading: isTextReading)
    }

    var id: String
    var title: String
    /// Explicit show from library.json when present.
    var show: String?
    var guests: [String]
    /// Theme lens ids from library.json when present; otherwise derived at filter time.
    var lensIds: [String]
    var createdAt: Date
    var durationSec: Double?
    var audioURL: URL
    var downloading: Bool
    var artworkFile: String?
    var artworkKind: String?
    var pendingTranscript: PendingTranscriptReference?
    var mediaRevision: String? = nil
    var revisionFiles: Set<String>? = nil
    var unavailableReason: UnavailableReason? = nil

    /// Optional reading companions can survive a same-audio migration in episodes/<id>.
    struct LegacyCompanions: Equatable {
        let folder: URL
        let audioDigest: String
        let declaredFiles: Set<String>
    }
    var legacyCompanions: LegacyCompanions? = nil
    var audioKind: String? = nil
    var language: String? = nil
    var transcriptStatus: String? = nil
    var contentType: String? = nil
    var originalVerified = false
    /// Lightweight stamp check at extraction boundaries, never during view rendering.
    var originalAssetsAreCurrent: (@Sendable (Episode) -> Bool)? = nil
    static let originalFiles: Set<String> = [
        "output.mp3", "episode.json", "render-identity.json", "document.json", "source-identity.json",
        "transcript_zh.json", "extract.json", "extract.live.json", "point-listen.json"
    ]
    var declaresChineseOriginal: Bool { audioKind == "original_zh" }
    var isChineseOriginal: Bool {
        declaresChineseOriginal && originalVerified && language == "zh" && transcriptStatus == "machine_transcribed"
            && contentType == nil && pendingTranscript == nil && unavailableReason == nil && !downloading
            && mediaRevision != nil && revisionFiles?.isSuperset(of: Self.originalFiles) == true
            && durationSec.map { $0.isFinite && $0 > 0 } == true && audioURL.lastPathComponent == "output.mp3"
    }

    var allowsExtraction: Bool { !declaresChineseOriginal || isChineseOriginal }

    var hasChineseRenderSidecar: Bool = false

    func publishedAsset(_ name: String) -> URL? {
        guard revisionFiles?.contains(name) != false else { return nil }
        return audioURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// Unmapped audio changes get a fresh cursor. Legacy marks keep their existing keys.
    var mediaKey: String { mediaRevision.map { "\(id).\($0)" } ?? id }

    var cachedPlayableAtLoad: Bool? = nil

    func hasSamePlayerPresentationAndVerificationState(as other: Episode) -> Bool {
        id == other.id
            && mediaKey == other.mediaKey
            && mediaRevision == other.mediaRevision
            && audioURL == other.audioURL
            && title == other.title
            && show == other.show
            && durationSec == other.durationSec
            && downloading == other.downloading
            && artworkFile == other.artworkFile
            && artworkKind == other.artworkKind
            && pendingTranscript == other.pendingTranscript
            && revisionFiles == other.revisionFiles
            && unavailableReason == other.unavailableReason
            && audioKind == other.audioKind
            && language == other.language
            && transcriptStatus == other.transcriptStatus
            && contentType == other.contentType
            && originalVerified == other.originalVerified
            && hasChineseRenderSidecar == other.hasChineseRenderSidecar
            && legacyCompanions == other.legacyCompanions
    }

    func hasSameCatalogState(as other: Episode) -> Bool {
        hasSamePlayerPresentationAndVerificationState(as: other)
            && guests == other.guests && lensIds == other.lensIds
            && createdAt == other.createdAt && cachedPlayableAtLoad == other.cachedPlayableAtLoad
    }

    func matchesMedia(_ other: Episode) -> Bool {
        mediaKey == other.mediaKey && audioURL == other.audioURL
    }

    var artworkURL: URL? {
        guard let artworkFile, ["cover.jpg", "cover.png", "cover.webp"].contains(artworkFile) else { return nil }
        return publishedAsset(artworkFile)
    }

    static func == (lhs: Episode, rhs: Episode) -> Bool { lhs.matchesMedia(rhs) }

    func hash(into hasher: inout Hasher) {
        hasher.combine(mediaKey)
        hasher.combine(audioURL)
    }

    var dateLabel: String {
        if createdAt.timeIntervalSince1970 <= 0 { return "日期未知" }
        return createdAt.formatted(.dateTime.year().month().day())
    }

    var durationLabel: String {
        guard let durationSec, durationSec > 0 else { return "时长未知" }
        return listenClock(durationSec)
    }

    /// Keep the original catalog title and identity intact for production and sync.
    var listenerTitle: String { EpisodeTitleParser.separateProductionCode(title).title }

    /// Prefer explicit `show`, else convention prefix / leading show before ` · ` / ` | `, else 「未分类」.
    var showName: String {
        EpisodeTitleParser.clean(title: title, explicitShow: show).show ?? "未分类"
    }

    var isTextReading: Bool {
        !declaresChineseOriginal && (contentType == "article_listen" || EpisodeTitleParser.isTextReading(title: title, explicitShow: show))
    }

    var isPlayableNow: Bool {
        (!declaresChineseOriginal || isChineseOriginal) && unavailableReason == nil && !downloading && LocalAudio.isPlayable(audioURL)
    }

    /// Effective lens ids: JSON first, else catalog match on owned content.
    var effectiveLensIds: [String] {
        if !lensIds.isEmpty { return lensIds }
        return DiscoverCatalog.derivedLensIDs(for: self)
    }
}

enum EpisodeTitleParser {
    struct DisplayParts: Equatable {
        let show: String?
        let title: String
    }

    enum SourceKindHint: Equatable {
        case xingtu
        case article
        case book
    }

    private struct ConventionPrefix {
        let token: String
        let kind: SourceKindHint
        let sourceName: String
    }

    private static let conventionPrefixes: [ConventionPrefix] = [
        ConventionPrefix(token: "星图", kind: .xingtu, sourceName: "人生星图"),
        ConventionPrefix(token: "长文", kind: .article, sourceName: "长文"),
        ConventionPrefix(token: "书", kind: .book, sourceName: "书"),
    ]

    private static let separators = [" · ", " | ", "｜", " - "]

    // Only a standalone batch tag at a title boundary, never a bare model number in prose.
    private static let productionCode = #"B-[0-9]{4}-[0-9]{2,3}"#
    private static let productionTag: NSRegularExpression = {
        let code = productionCode
        let wrapped = #"(?:（\s*\#(code)\s*）|\(\s*\#(code)\s*\)|【\s*\#(code)\s*】|\[\s*\#(code)\s*\])"#
        let separator = #"\s+[·|｜-]\s+"#
        return try! NSRegularExpression(pattern:
            #"^(?:\#(wrapped)(?:\#(separator)|\s*)|\#(code)(?:\#(separator)|$))|(?:(?:\#(separator)|\s*)\#(wrapped)|\#(separator)\#(code))$"#
        )
    }()

    static func separateProductionCode(_ title: String) -> (title: String, code: String?) {
        let raw = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.contains("B-"),
              let match = productionTag.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let tag = Range(match.range, in: raw),
              let code = raw[tag].range(of: productionCode, options: .regularExpression)
        else { return (raw, nil) }
        let clean = raw.replacingCharacters(in: tag, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (clean.isEmpty ? "未命名内容" : clean, String(raw[code]))
    }

    static func sourceKindHint(for title: String) -> SourceKindHint? {
        parseConventionPrefix(separateProductionCode(title).title)?.kind
    }

    static func isTextReading(title: String, explicitShow: String?) -> Bool {
        if sourceKindHint(for: title) != nil {
            return true
        }
        let cleanedShow = explicitShow?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmptyOrUncategorized
        return cleanedShow == "人生星图"
    }

    private static func parseConventionPrefix(_ rawTitle: String) -> (kind: SourceKindHint, source: String, rest: String)? {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        for item in conventionPrefixes {
            guard trimmed.hasPrefix(item.token) else { continue }
            let afterToken = trimmed.dropFirst(item.token.count).trimmingCharacters(in: .whitespaces)
            guard afterToken.hasPrefix("·") else { continue }
            let rest = afterToken.dropFirst(1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { continue }
            return (item.kind, item.sourceName, rest)
        }
        return nil
    }

    static func clean(title: String, explicitShow: String?) -> DisplayParts {
        let trimmedTitle = separateProductionCode(title).title
        let cleanedExplicitShow = explicitShow?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmptyOrUncategorized

        if let show = cleanedExplicitShow {
            if let parsed = parseConventionPrefix(trimmedTitle),
               show == parsed.source || (parsed.kind == .xingtu && show == "星图")
                || (parsed.kind == .article && show == "长文")
                || (parsed.kind == .book && show == "书") {
                return DisplayParts(show: show, title: parsed.rest)
            }
            let stripped = stripLeadingShowPrefix(from: trimmedTitle, show: show)
            return DisplayParts(show: show, title: stripped.isEmpty ? trimmedTitle : stripped)
        }

        if let parsed = parseConventionPrefix(trimmedTitle) {
            return DisplayParts(show: parsed.source, title: parsed.rest)
        }

        // Infer leading show name when title follows "Show · Episode Title" (short prefix before separator).
        for sep in [" · ", " | ", "｜"] {
            guard let range = trimmedTitle.range(of: sep) else { continue }
            let prefix = String(trimmedTitle[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(trimmedTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, !rest.isEmpty, prefix.count <= 24,
               !prefix.contains("。"), !prefix.contains("？"), !prefix.contains("！") {
                let stripped = stripAliasRepeat(from: rest, show: prefix)
                return DisplayParts(show: prefix, title: stripped.isEmpty ? rest : stripped)
            }
        }

        return DisplayParts(show: nil, title: trimmedTitle)
    }

    private static func stripLeadingShowPrefix(from title: String, show: String) -> String {
        for sep in separators {
            let candidate = show + sep
            if title.localizedCaseInsensitiveHasPrefix(candidate) {
                let rest = String(title.dropFirst(candidate.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return stripAliasRepeat(from: rest, show: show)
            }
        }
        return stripAliasRepeat(from: title, show: show)
    }

    /// Strips a secondary alias prefix such as "中女电台 058 期 | ..." when show is "中女 Radio".
    private static func stripAliasRepeat(from title: String, show: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.localizedCaseInsensitiveHasPrefix(show) {
            let after = trimmed.dropFirst(show.count).trimmingCharacters(in: .whitespacesAndNewlines)
            for sep in ["·", "|", "｜", "-", "：", ":"] {
                if after.hasPrefix(sep) {
                    return String(after.dropFirst(sep.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        // Handle bilingual show alias e.g. "中女 Radio" -> "中女电台 058 期..."
        let showLead = String(show.prefix(2))
        if showLead.count == 2,
           trimmed.hasPrefix(showLead),
           let spaceIdx = trimmed.firstIndex(of: " "),
           trimmed.distance(from: trimmed.startIndex, to: spaceIdx) <= 8 {
            let firstToken = trimmed[..<spaceIdx]
            let rest = trimmed[trimmed.index(after: spaceIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if firstToken.contains("电台") || firstToken.contains("播客") || firstToken.localizedCaseInsensitiveContains("radio") {
                if !rest.isEmpty {
                    return rest
                }
            }
        }
        return trimmed
    }
}

private extension String {
    var nilIfEmptyOrUncategorized: String? {
        isEmpty || self == "未分类" ? nil : self
    }

    func localizedCaseInsensitiveHasPrefix(_ prefix: String) -> Bool {
        guard count >= prefix.count else { return false }
        let start = self.prefix(prefix.count)
        return start.compare(prefix, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}

enum PendingTranscriptReference: Equatable, Sendable {
    case invalid
    case package(id: String, duration: Double, count: Int)
}

func listenClock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
}

enum EpisodeID {
    static func isRevisionDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isMediaKey(_ key: String) -> Bool {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        guard let id = parts.first, isSafe(String(id)) else { return false }
        if parts.count == 1 { return true }
        return parts.count == 2 && isRevisionDigest(String(parts[1]))
    }

    static func isSafe(_ id: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        return (1...80).contains(id.count) && id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

enum LocalAudio {
    static func isPlayable(_ url: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .ubiquitousItemDownloadingStatusKey, .fileSizeKey]
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else { return false }
        if let status = values.ubiquitousItemDownloadingStatus, status != .current { return false }
        return true
    }
}

enum EpisodeDate {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        return formatter.date(from: value)
    }
}
