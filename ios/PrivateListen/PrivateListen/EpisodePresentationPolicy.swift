import Foundation

// MARK: - 1. 字幕/精选/搜词跳转防出声策略

enum EpisodeSeekIntent: Equatable {
    /// 点一句正文、「先听这几段」、本集搜词结果等常规跳转。
    case tapJump
    /// 句级底栏里明确的「从这里播放」（暂停时唯一会开始播放的入口）。
    case explicitPlayFromHere
    /// 点击「回到刚才」返回原进度，同样遵守防出声，且不再套娃生成新锚点。
    case returnBack
}

struct EpisodeSeekContext: Equatable {
    /// 只看本集播放态；另一集正在播时必须为 false。
    var isCurrentEpisode: Bool
    /// `PlayerModel.isPlaying`
    var isPlayerPlaying: Bool
    /// 列表正在拖动或惯性滑动、尚未停稳时为 true。
    var isScrollDeceleratingOrDragging: Bool
    /// 句级底栏已打开或长按防误触窗口期内为 true。
    var isInteractionBlocked: Bool
    var currentSeconds: Double
    var targetSeconds: Double
    var intent: EpisodeSeekIntent
}

struct EpisodeSeekReturnAnchor: Equatable {
    let previousSeconds: Double
    let targetSeconds: Double

    var deltaSeconds: Double {
        abs(targetSeconds - previousSeconds)
    }
}

struct EpisodeSeekDecision: Equatable {
    enum Action: Equatable {
        case ignore
        case seekOnly(target: Double)
        case seekAndPlay(target: Double)
    }

    let action: Action
    let returnAnchor: EpisodeSeekReturnAnchor?

    static let ignored = EpisodeSeekDecision(action: .ignore, returnAnchor: nil)

    var targetSeconds: Double? {
        switch action {
        case .ignore: return nil
        case .seekOnly(let target), .seekAndPlay(let target): return target
        }
    }

    var shouldAutoplay: Bool {
        switch action {
        case .seekAndPlay: return true
        case .ignore, .seekOnly: return false
        }
    }
}

enum EpisodeSeekPolicy {
    /// 跨度达到或超过 15 秒的跳转提供「回到刚才」，避免无声定位或误跳丢掉原进度。
    static let returnBackThresholdSeconds: Double = 15.0

    /// 「回到刚才」浮条的墙钟最长停留时间（秒）；超时自动清除，避免误跳提示长期叠在字幕上。
    static let returnBackTimeoutSeconds: TimeInterval = 15.0

    /// 判断在 `offeredAt` 创建的「回到刚才」锚点在 `now` 时刻是否仍有效。
    /// 边界：`elapsed == timeout` 视为已超时；若系统时钟回拨（`elapsed < 0`）或 `timeout <= 0`，保守判定为失效，避免浮条永驻。
    static func isReturnAnchorActive(
        offeredAt: Date,
        at now: Date = Date(),
        timeout: TimeInterval = returnBackTimeoutSeconds
    ) -> Bool {
        guard timeout.isFinite, timeout > 0 else { return false }
        let elapsed = now.timeIntervalSince(offeredAt)
        guard elapsed.isFinite else { return false }
        return elapsed >= 0 && elapsed < timeout
    }

    /// 返回未超时的「回到刚才」锚点；已超时或缺少创建时间时返回 `nil`。
    static func activeReturnAnchor(
        _ anchor: EpisodeSeekReturnAnchor?,
        offeredAt: Date?,
        at now: Date = Date(),
        timeout: TimeInterval = returnBackTimeoutSeconds
    ) -> EpisodeSeekReturnAnchor? {
        guard let anchor, let offeredAt,
              isReturnAnchorActive(offeredAt: offeredAt, at: now, timeout: timeout) else {
            return nil
        }
        return anchor
    }

    static func shouldOfferReturnBack(
        from previousSeconds: Double,
        to targetSeconds: Double,
        threshold: Double = returnBackThresholdSeconds
    ) -> Bool {
        guard previousSeconds.isFinite, previousSeconds >= 0,
              targetSeconds.isFinite, targetSeconds >= 0,
              threshold.isFinite, threshold > 0 else {
            return false
        }
        return abs(targetSeconds - previousSeconds) >= threshold
    }

    static func decide(
        _ context: EpisodeSeekContext,
        returnBackThreshold: Double = returnBackThresholdSeconds
    ) -> EpisodeSeekDecision {
        guard !context.isInteractionBlocked,
              !context.isScrollDeceleratingOrDragging,
              context.targetSeconds.isFinite,
              context.targetSeconds >= 0 else {
            return .ignored
        }

        // 只看本集播放态：另一集正在播不得当成本集正在播。
        let isThisEpisodePlaying = context.isCurrentEpisode && context.isPlayerPlaying
        let shouldPlay: Bool
        switch context.intent {
        case .explicitPlayFromHere:
            shouldPlay = true
        case .tapJump, .returnBack:
            shouldPlay = isThisEpisodePlaying
        }

        let action: EpisodeSeekDecision.Action = shouldPlay
            ? .seekAndPlay(target: context.targetSeconds)
            : .seekOnly(target: context.targetSeconds)

        let anchor: EpisodeSeekReturnAnchor?
        if context.intent != .returnBack,
           context.isCurrentEpisode,
           shouldOfferReturnBack(
               from: context.currentSeconds,
               to: context.targetSeconds,
               threshold: returnBackThreshold
           ) {
            anchor = EpisodeSeekReturnAnchor(
                previousSeconds: context.currentSeconds,
                targetSeconds: context.targetSeconds
            )
        } else {
            anchor = nil
        }

        return EpisodeSeekDecision(action: action, returnAnchor: anchor)
    }
}

// MARK: - 2. 句级底栏与长按防误触

struct EpisodeSentenceTapGuard: Equatable {
    static let longPressSuppressWindowSeconds: TimeInterval = 0.6

    private(set) var lastLongPressDate: Date?

    mutating func recordLongPress(at now: Date = Date()) {
        lastLongPressDate = now
    }

    mutating func clear() {
        lastLongPressDate = nil
    }

    func shouldSuppressTap(sheetPresented: Bool, at now: Date = Date()) -> Bool {
        if sheetPresented { return true }
        guard let lastLongPressDate else { return false }
        let elapsed = now.timeIntervalSince(lastLongPressDate)
        return elapsed >= 0 && elapsed < Self.longPressSuppressWindowSeconds
    }
}

/// 打开句级底栏时捕获的不可变快照；钉住所选句，不随播放推进改换目标。
struct CaptionWords {
    let text: Bool
    let original: Bool
    var toolbar: String { text ? "正文" : original ? "原声文稿" : "本集译稿" }
    var noun: String { text ? "正文" : original ? "文稿" : "译稿" }
    var heading: String { text ? "全文" : original ? "原声文稿" : "中文译稿" }
}

struct EpisodeSentenceTarget: Identifiable, Equatable {
    let id: String
    let sentenceID: String
    let text: String
    let timeSeconds: Double?
    let originalText: String?
    let canPlayFromHere: Bool
    let isTextReading: Bool
    let isChineseOriginal: Bool

    init(
        sentenceID: String,
        text: String,
        timeSeconds: Double?,
        originalText: String?,
        canPlayFromHere: Bool,
        isTextReading: Bool = false,
        isChineseOriginal: Bool = false
    ) {
        self.id = "\(sentenceID)-\(timeSeconds.map { String(Int($0.rounded())) } ?? "na")"
        self.sentenceID = sentenceID
        self.text = text
        self.timeSeconds = timeSeconds
        self.originalText = isChineseOriginal ? nil : originalText
        self.isChineseOriginal = isChineseOriginal
        self.canPlayFromHere = canPlayFromHere
        self.isTextReading = isTextReading
    }

    var timeLabel: String {
        if let timeSeconds, timeSeconds.isFinite, timeSeconds >= 0 {
            return listenClock(timeSeconds)
        }
        return CaptionWords(text: isTextReading, original: isChineseOriginal).noun + "句"
    }
}

enum EpisodeSentenceAction: String, Equatable, Identifiable {
    case note
    case playFromHere
    case copy
    case viewOriginal

    var id: String { rawValue }
}

enum EpisodeSentenceSheetPolicy {
    /// 第一期只放声间当时已经能完成的动作：不做海报，不放「问问这句」空入口。
    static func availableActions(
        for target: EpisodeSentenceTarget,
        canWriteListenNote: Bool
    ) -> [EpisodeSentenceAction] {
        var actions: [EpisodeSentenceAction] = []
        if canWriteListenNote {
            actions.append(.note)
        }
        if target.canPlayFromHere, let seconds = target.timeSeconds, seconds.isFinite, seconds >= 0 {
            actions.append(.playFromHere)
        }
        if !target.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            actions.append(.copy)
        }
        if !target.isChineseOriginal { actions.append(.viewOriginal) }
        return actions
    }
}

// MARK: - 3. 单集页签按实货显隐

enum EpisodeContentTab: String, CaseIterable, Identifiable, Hashable {
    case captions
    case guide
    case deepRead
    case qa

    var id: String { rawValue }

    var title: String {
        title(isTextReading: false)
    }

    func title(isTextReading: Bool) -> String {
        switch self {
        case .captions: return isTextReading ? "正文" : "字幕"
        case .guide: return "导读"
        case .deepRead: return "精读"
        case .qa: return "问答"
        }
    }

    var accessibilityIdentifier: String {
        "player.tabs.\(rawValue)"
    }
}

enum EpisodeTabPolicy {
    /// 预留四槽（字幕/导读/精读/问答），第一期常驻字幕与导读。
    /// 精读仅在确有与导读不是同一份长摘要的独立长文时出现；问答仅在围段追问真正落地后出现。
    static func visibleTabs(
        hasIndependentDeepRead: Bool = false,
        hasSegmentQA: Bool = false
    ) -> [EpisodeContentTab] {
        var tabs: [EpisodeContentTab] = [.captions, .guide]
        if hasIndependentDeepRead {
            tabs.append(.deepRead)
        }
        if hasSegmentQA {
            tabs.append(.qa)
        }
        return tabs
    }

    static func defaultTab(visibleTabs: [EpisodeContentTab]) -> EpisodeContentTab {
        if visibleTabs.contains(.captions) {
            return .captions
        }
        return visibleTabs.first ?? .captions
    }

    static func normalizedSelection(
        _ current: EpisodeContentTab,
        visibleTabs: [EpisodeContentTab]
    ) -> EpisodeContentTab {
        if visibleTabs.contains(current) {
            return current
        }
        return defaultTab(visibleTabs: visibleTabs)
    }
}

// MARK: - 4. 播放器在字幕页展开，其它页收成一条

enum EpisodePlayerChromePolicy {
    static func isExpanded(
        tab: EpisodeContentTab,
        manuallyExpanded: Bool,
        isKeyboardVisible: Bool
    ) -> Bool {
        if isKeyboardVisible {
            return false
        }
        if tab == .captions {
            return true
        }
        return manuallyExpanded
    }
}

// MARK: - 6. 「先听这几段」卡片显示与撤掉持久化

enum ListenPicksCardPolicy {
    static func shouldShow(
        picks: [ListenPick],
        isDismissed: Bool,
        isUnavailable: Bool,
        isPendingTranscript: Bool
    ) -> Bool {
        guard !isUnavailable, !isPendingTranscript, !isDismissed else { return false }
        return !picks.isEmpty
    }
}

final class ListenPicksDismissStore {
    static let storageKey = "PrivateListen.dismissedListenPicks.v1"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func isDismissed(mediaKey: String) -> Bool {
        loadKeys().contains(mediaKey)
    }

    func dismiss(mediaKey: String) {
        guard !mediaKey.isEmpty else { return }
        var keys = loadKeys()
        guard keys.insert(mediaKey).inserted else { return }
        saveKeys(keys)
    }

    func reset(mediaKey: String) {
        guard !mediaKey.isEmpty else { return }
        var keys = loadKeys()
        guard keys.remove(mediaKey) != nil else { return }
        saveKeys(keys)
    }

    private func saveKeys(_ keys: Set<String>) {
        if let data = try? JSONEncoder().encode(Array(keys).sorted()) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func loadKeys() -> Set<String> {
        guard let data = defaults.data(forKey: Self.storageKey),
              let keys = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(keys)
    }
}

// MARK: - 7. 本集搜词

struct EpisodeSearchHit: Equatable, Identifiable {
    enum Kind: Equatable {
        case node(ListenViewpoint)
        case line(index: Int, line: PlayerReading.Line)
    }

    let id: String
    let kind: Kind
    let text: String
    let secondaryText: String?
    let timeSeconds: Double?
    let canSeek: Bool
}

struct EpisodeSearchStepperState {
    enum Mode { case idle, results, steppingInBody }
    var expanded = false
    var query = ""
    var mode: Mode = .idle
    var pending = false
    var hits: [EpisodeSearchHit] = []
    var selected: Int?
    var outlined = false
    var serial = 0
    var hasQuery: Bool { !EpisodeTranscriptSearch.normalizedQuery(query).isEmpty }
    var showResults: Bool { expanded && hasQuery && mode == .results }
    var isStepping: Bool { expanded && hasQuery && mode == .steppingInBody && current != nil }
    var current: EpisodeSearchHit? {
        guard let selected, hits.indices.contains(selected) else { return nil }
        return hits[selected]
    }

    @discardableResult
    mutating func edit(_ value: String) -> Bool {
        // A TextField can commit the same text again when it resigns focus.
        // Only a real edit invalidates the selected hit and the in-flight request.
        guard value != query else { return false }
        serial += 1
        query = value
        expanded = true
        hits.removeAll()
        selected = nil
        outlined = false
        pending = hasQuery
        mode = hasQuery ? .results : .idle
        return true
    }

    mutating func cancel() {
        edit("")
        expanded = false
    }

    mutating func select(_ id: String) {
        guard let index = hits.firstIndex(where: { $0.id == id }) else { return }
        selected = index
        outlined = true
        mode = .steppingInBody
    }

    mutating func step(_ delta: Int) -> EpisodeSearchHit? {
        guard isStepping, let index = selected else { return nil }
        selected = (index + hits.count + delta) % hits.count
        outlined = true
        return current
    }

    mutating func accept(_ results: [EpisodeSearchHit], request: Int) {
        guard request == serial, hasQuery else { return }
        let keep = current?.id
        hits = results
        pending = false
        selected = results.firstIndex { $0.id == keep }
        if selected == nil { mode = .results; outlined = false }
    }
}

struct CaptionSearchSnapshot: Sendable {
    let nodes: [ListenViewpoint]
    let lines: [PlayerReading.Line]
    let paragraphByNodeID: [String: Int]
    let seekLines: Bool
}

struct CaptionSearchKey: Equatable {
    let serial: Int
    let mediaKey: String
    let url: URL
    let version: Int
    let query: String
    let locale: String
    let canSeekNodes: Bool
    let canSeekLines: Bool
    let blocked: Bool
}

enum EpisodeTranscriptSearch {
    static func ranges(in text: String, query: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for token in tokens(from: query) {
            var start = text.startIndex
            while start < text.endIndex,
                  let match = String(text[start...]).localizedStandardRange(of: token) {
                let tail = String(text[start...])
                let a = text.index(start, offsetBy: tail.distance(from: tail.startIndex, to: match.lowerBound))
                let b = text.index(start, offsetBy: tail.distance(from: tail.startIndex, to: match.upperBound))
                guard a < b else { break }
                found.append(a..<b)
                start = text.index(after: a)
            }
        }
        var merged: [Range<String.Index>] = []
        for range in found.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let previous = merged.last, previous.upperBound >= range.lowerBound {
                merged[merged.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    static func normalizedQuery(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func tokens(from raw: String) -> [String] {
        normalizedQuery(raw)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func search(
        query rawQuery: String,
        nodes: [ListenViewpoint],
        lines: [PlayerReading.Line],
        canSeekNodes: Bool,
        canSeekLines: Bool,
        paragraphByNodeID: [String: Int] = [:]
    ) -> [EpisodeSearchHit] {
        let terms = tokens(from: rawQuery)
        guard !terms.isEmpty else { return [] }

        var hits: [EpisodeSearchHit] = []

        for (offset, node) in nodes.enumerated() {
            if offset % 64 == 0 && Task.isCancelled { return [] }
            let mainText = node.viewpointText.trimmingCharacters(in: .whitespacesAndNewlines)
            let spanText = node.span?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mainMatches = matchesAll(terms, in: mainText)
            let combinedMatches = mainMatches || matchesAll(terms, in: mainText + " " + spanText)
            guard combinedMatches else { continue }
            // A match in the quoted span already has a paragraph result. Keep
            // distinct summaries and never merge by timestamp alone.
            if let index = paragraphByNodeID[node.id], lines.indices.contains(index),
               matchesAll(terms, in: lines[index].displayText),
               !mainMatches || mainText == lines[index].displayText {
                continue
            }

            let validStart = node.tStart.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let secondary = (!mainMatches && !spanText.isEmpty) ? spanText : nil
            hits.append(
                EpisodeSearchHit(
                    id: "node-\(node.id)",
                    kind: .node(node),
                    text: mainText,
                    secondaryText: secondary,
                    timeSeconds: validStart,
                    canSeek: canSeekNodes && validStart != nil
                )
            )
        }

        for (index, line) in lines.enumerated() {
            if index % 64 == 0 && Task.isCancelled { return [] }
            let display = line.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
            let original = line.originalText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayMatches = matchesAll(terms, in: display)
            let combinedMatches = displayMatches || (!original.isEmpty && matchesAll(terms, in: display + " " + original))
            guard combinedMatches else { continue }

            let validStart = canSeekLines ? line.seekSeconds : nil
            let secondary = (!displayMatches && !original.isEmpty) ? original : nil
            hits.append(
                EpisodeSearchHit(
                    id: "line-\(index)-\(line.id)",
                    kind: .line(index: index, line: line),
                    text: display,
                    secondaryText: secondary,
                    timeSeconds: validStart,
                    canSeek: validStart != nil
                )
            )
        }

        return hits
    }

    private static func matchesAll(_ terms: [String], in haystack: String) -> Bool {
        guard !haystack.isEmpty else { return false }
        return terms.allSatisfy { haystack.localizedStandardContains($0) }
    }
}

// MARK: - 8. 句级底栏「对这句留一句」草稿合并（须本人明确保存，绝不自动写星图）

struct EpisodeSentenceQuoteDraft: Equatable, Identifiable {
    let id = UUID()
    let timeLabel: String?
    let quoteText: String
}

enum ListenNoteSentenceDraftPolicy {
    static func formattedEntry(quote: EpisodeSentenceQuoteDraft, thought: String) -> String? {
        let cleanQuote = quote.quoteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanThought = thought.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuote.isEmpty || !cleanThought.isEmpty else { return nil }

        var lines: [String] = []
        if !cleanQuote.isEmpty {
            if let time = quote.timeLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !time.isEmpty {
                lines.append("「\(time)」\(cleanQuote)")
            } else {
                lines.append("「\(cleanQuote)」")
            }
        }
        if !cleanThought.isEmpty {
            lines.append(cleanThought)
        }
        return lines.joined(separator: "\n")
    }

    static func mergedDraft(
        existing: String,
        quote: EpisodeSentenceQuoteDraft,
        thought: String
    ) -> String? {
        guard let entry = formattedEntry(quote: quote, thought: thought) else { return nil }
        let base = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty {
            return entry
        }
        return base + "\n\n" + entry
    }
}

// MARK: - 9. 成片译稿轴门闩与提示矩阵

enum TranscriptSeekGateRefusal: String, Equatable {
    case audioHashMismatchOrNotVerified
    case unstructuredOrEmptyLines
    case invalidTimeline
    case missingOrInvalidAudioSHA256
    case invalidAudioDuration
    case invalidSegmentTiming
}

enum TranscriptSeekGate {
    static let expectedTimeline = "output.mp3.seconds"
    static let durationToleranceSeconds: Double = 0.12

    struct SegmentTiming: Equatable {
        let start: Double?
        let end: Double?
    }

    static func evaluate(
        matchesAudio: Bool,
        isStructuredSegments: Bool,
        timeline: String?,
        declaredAudioSHA256: String?,
        actualAudioSHA256: String?,
        audioDuration: Double?,
        segmentTimings: [SegmentTiming]
    ) -> TranscriptSeekGateRefusal? {
        guard matchesAudio else {
            return .audioHashMismatchOrNotVerified
        }
        guard isStructuredSegments, !segmentTimings.isEmpty else {
            return .unstructuredOrEmptyLines
        }
        guard timeline == expectedTimeline else {
            return .invalidTimeline
        }
        guard let declared = declaredAudioSHA256?.lowercased(),
              let actual = actualAudioSHA256?.lowercased(),
              isLowercaseHex64(declared),
              isLowercaseHex64(actual),
              declared == actual else {
            return .missingOrInvalidAudioSHA256
        }
        guard let duration = audioDuration, duration.isFinite, duration > 0 else {
            return .invalidAudioDuration
        }
        for timing in segmentTimings {
            guard let start = timing.start,
                  let end = timing.end,
                  start.isFinite,
                  end.isFinite,
                  0 <= start,
                  start < duration,
                  start < end,
                  end <= duration + durationToleranceSeconds else {
                return .invalidSegmentTiming
            }
        }
        return nil
    }

    static func isAllowed(
        matchesAudio: Bool,
        isStructuredSegments: Bool,
        timeline: String?,
        declaredAudioSHA256: String?,
        actualAudioSHA256: String?,
        audioDuration: Double?,
        segmentTimings: [SegmentTiming]
    ) -> Bool {
        evaluate(
            matchesAudio: matchesAudio,
            isStructuredSegments: isStructuredSegments,
            timeline: timeline,
            declaredAudioSHA256: declaredAudioSHA256,
            actualAudioSHA256: actualAudioSHA256,
            audioDuration: audioDuration,
            segmentTimings: segmentTimings
        ) == nil
    }

    private static func isLowercaseHex64(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) || (scalar.value >= 97 && scalar.value <= 102)
        }
    }
}

enum EpisodeSeekRuntimePolicy {
    static func canSeekEpisodeRuntime(
        isUnavailable: Bool,
        isPendingTranscript: Bool,
        isPlayableNow: Bool,
        audioURL: URL?,
        episodeAudioURL: URL,
        isAudioCurrent: Bool
    ) -> Bool {
        !isUnavailable
            && !isPendingTranscript
            && isPlayableNow
            && isAudioCurrent
            && audioURL == episodeAudioURL
    }
}

enum EpisodeCaptionsHintPolicy {
    static func hintText(
        hasNodes: Bool,
        canSeekNodes: Bool,
        hasLines: Bool,
        canSeekLines: Bool,
        hasSeekableTranscript: Bool,
        isTextReading: Bool = false,
        isChineseOriginal: Bool = false
    ) -> String? {
        guard hasNodes || hasLines else { return nil }
        let bodyNoun = CaptionWords(text: isTextReading, original: isChineseOriginal).noun

        if !hasNodes && canSeekLines {
            return "点一句\(bodyNoun)跳转（暂停时仅定位不出声）；长按任意一句打开句级底栏"
        }
        if !hasNodes && hasLines && !hasSeekableTranscript {
            return "当前\(bodyNoun)暂不支持点句跳转；长按任意一句打开句级底栏"
        }
        if canSeekNodes && hasLines && !hasSeekableTranscript {
            return "点分段跳转（暂停时仅定位不出声）；长按分段或\(bodyNoun)句、或点当前分段「…」打开句级底栏（下方\(bodyNoun)暂不支持点句跳转）"
        }
        if canSeekNodes && canSeekLines {
            return "点分段或\(bodyNoun)句跳转（暂停时仅定位不出声）；长按分段或\(bodyNoun)句、或点当前分段「…」打开句级底栏"
        }
        if canSeekNodes && !hasLines {
            return "点分段跳转（暂停时仅定位不出声）；长按任意一段或点当前分段「…」打开句级底栏"
        }
        if !canSeekNodes && !canSeekLines && hasLines {
            return "长按任意一句打开句级底栏"
        }
        if !canSeekNodes && hasNodes && !hasLines {
            return "长按任意一段打开句级底栏"
        }
        return nil
    }
}
