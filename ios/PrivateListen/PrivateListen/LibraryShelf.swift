import Foundation

/// What the 资料库 list shows.
///
/// Default「未听完」is the shelf still worth opening: 未听 and 在听 (`D = U ∪ I`).
/// Finished episodes leave that surface and stay on disk. 「已听」is a resident chip
/// on the same bar, not a new tab and not a Discover mall (Option A).
///
/// The bar is at most four controls: 未听完｜星｜已听｜更多. 在听／未听／主题／按节目
/// live in the existing 更多 menu. That menu is a filter popover, not a new surface.
///
/// Apple Podcasts keeps one「继续播放」and lets played episodes leave Up Next while
/// staying inside a show. Overcast and Pocket Casts put played items behind one
/// filter. This shelf does both with the chips that already exist:
/// - 「未听完」hides finished until you search. The set is unchanged from「全部」.
/// - 「已听」browses finished, one tap from the bar.
/// - 「星」still lists a finished episode that was starred.
/// - A show or a lens, reached from「更多」, includes that show or topic's finished episodes.
enum LibraryShelf {
    /// Cold start. Same set as the old「全部」chip: unfinished ∪ in progress.
    static let defaultChip = Chip.all
    static let unfinishedLabel = "未听完"
    static let starLabel = "星标"
    static let archiveLabel = "已听"
    static let moreLabel = "更多"
    static let filterLabel = "筛选"
    /// Default-row title wraps, but never collapses to a forced single line.
    static let titleLineLimit = 2
    /// Status chips on a row are a cap, not a quota. Empty means no chips.
    static let rowStatusChipCap = 3

    enum Chip: Hashable, Identifiable {
        case all
        case inProgress
        case unplayed
        case finished
        case starred
        case lens(id: String, label: String)
        case show(String)

        var id: String {
            switch self {
            case .all: return "all"
            case .inProgress: return "inProgress"
            case .unplayed: return "unplayed"
            case .finished: return "finished"
            case .starred: return "starred"
            case .lens(let id, _): return "lens:\(id)"
            case .show(let name): return "show:\(name)"
            }
        }

        var label: String {
            switch self {
            case .all: return LibraryShelf.unfinishedLabel
            case .inProgress: return "在听"
            case .unplayed: return "未听"
            case .finished: return LibraryShelf.archiveLabel
            case .starred: return LibraryShelf.starLabel
            case .lens(_, let label): return label
            case .show(let name): return name
            }
        }
    }

    /// Resident chips plus the filters that belong behind「更多」.
    struct ChipRail: Equatable {
        var resident: [Chip]
        var more: [Chip]
    }

    /// One library row, with listen state already decided by `LibraryStore`.
    struct Row: Equatable {
        var id: String
        var title: String
        var showName: String
        var guests: [String]
        var finished: Bool
        var inProgress: Bool
        var unplayed: Bool
        var starred: Bool
        var lensIDs: [String]
    }

    enum RowMark: Equatable {
        case text(String, emphasized: Bool)
        case star
    }

    enum EmptyAction: Equatable {
        case showArchive
        case showUnfinished
        case searchAll
        case retry
    }

    struct EmptyState: Equatable {
        var message: String
        var detail: String? = nil
        var action: EmptyAction?

        var actionLabel: String? {
            switch action {
            case .showArchive: return "去看看已听"
            case .showUnfinished: return "返回未听完"
            case .searchAll: return "搜索全部内容"
            case .retry: return "重试"
            case nil: return nil
            }
        }
    }

    /// Bar is always 未听完｜星｜已听, plus a 更多 button in the view (≤4).
    /// 在听／未听 stay one menu tap away even when their sets are empty.
    /// Themes and shows are listed only when the library actually has them.
    /// `shows` is included when there are at least two distinct show names.
    static func rail(
        lenses: [(id: String, label: String)],
        shows: [String]
    ) -> ChipRail {
        var more: [Chip] = [.inProgress, .unplayed]
        for lens in lenses {
            more.append(.lens(id: lens.id, label: lens.label))
        }
        if shows.count >= 2 {
            for name in shows where !name.isEmpty {
                more.append(.show(name))
            }
        }
        return ChipRail(resident: [.all, .starred, .finished], more: more)
    }

    /// Keeps library order. Does not drop or rewrite episodes.
    /// Play and pause do not reorder; a finished episode leaves the default shelf.
    static func visible(_ rows: [Row], chip: Chip, query: String) -> [Row] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return rows.filter { include($0, chip: chip, terms: terms) }
    }

    static func include(_ row: Row, chip: Chip, query: String) -> Bool {
        include(row, chip: chip, terms: query.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func include(_ row: Row, chip: Chip, terms: [String]) -> Bool {
        switch chip {
        case .all:
            // Resting「未听完」hides finished. A typed search still finds them.
            if row.finished && terms.isEmpty { return false }
        case .inProgress:
            if !row.inProgress { return false }
        case .unplayed:
            if !row.unplayed { return false }
        case .finished:
            if !row.finished { return false }
        case .starred:
            if !row.starred { return false }
        case .lens(let id, _):
            if !row.lensIDs.contains(id) { return false }
        case .show(let name):
            if row.showName != name { return false }
        }
        return terms.allSatisfy { term in
            row.title.localizedStandardContains(term) ||
                row.showName.localizedStandardContains(term) ||
                row.guests.contains { $0.localizedStandardContains(term) }
        }
    }

    /// The continue rail sits on the shelf you are still working through.
    /// Which episode is on the card, and whether the mini player is that same
    /// episode, is decided by `ContinueListening`. This function does not know
    /// about the player.
    static func showsContinue(chip: Chip, query: String) -> Bool {
        guard trimmed(query).isEmpty else { return false }
        switch chip {
        case .all, .inProgress:
            return true
        case .unplayed, .finished, .starred, .lens, .show:
            return false
        }
    }

    static func sectionTitle(chip: Chip, query: String, count: Int) -> String {
        if !trimmed(query).isEmpty {
            return "搜索结果 · \(count)"
        }
        switch chip {
        case .all: return "\(unfinishedLabel) · \(count)"
        case .inProgress: return "在听 · \(count)"
        case .unplayed: return "未听 · \(count)"
        case .finished: return "\(archiveLabel) · \(count)"
        case .starred: return "星标 · \(count)"
        case .lens(_, let label): return "\(label) · \(count)"
        case .show(let name): return "\(name) · \(count)"
        }
    }

    static func snapshotFallbackNotice(catalogLoadFailed: Bool, hasEpisodes: Bool) -> String? {
        guard catalogLoadFailed, hasEpisodes else { return nil }
        return "暂时连不上资料库，当前显示的是上次读取的内容（下拉可重试）"
    }

    static func emptyState(
        chip: Chip,
        query: String,
        hasFinished: Bool,
        catalogLoadFailed: Bool = false
    ) -> EmptyState {
        if catalogLoadFailed {
            return EmptyState(
                message: "暂时无法读取资料库",
                detail: nil,
                action: .retry
            )
        }
        let q = trimmed(query)
        if !q.isEmpty {
            if chip != .all {
                return EmptyState(
                    message: "「\(chip.label)」里没有找到「\(q)」",
                    action: .searchAll
                )
            }
            return EmptyState(
                message: "没有找到与「\(q)」相关的内容",
                detail: "可以换个标题、来源或嘉宾名试试",
                action: nil
            )
        }
        switch chip {
        case .all where hasFinished:
            return EmptyState(
                message: "暂时没有未听完的内容",
                detail: "听完的内容都收在「已听」里",
                action: .showArchive
            )
        case .all:
            return EmptyState(
                message: "资料库里还没有内容",
                detail: "同步或导入后，内容会出现在这里",
                action: nil
            )
        case .finished:
            return EmptyState(
                message: "还没有听完的内容",
                detail: "听完后，会自动收在这里",
                action: .showUnfinished
            )
        case .starred:
            return EmptyState(
                message: "暂无星标内容",
                detail: "在播放页或列表左滑点亮星标后，会收在这里",
                action: .showUnfinished
            )
        default:
            return EmptyState(
                message: "这个筛选下暂时没有内容",
                detail: nil,
                action: .showUnfinished
            )
        }
    }

    /// One secondary line: 节目 · 时长, or 节目 · 剩余 when that label is real.
    /// 「上次听到」is a listen note. It stays off this line; the player still has the resume point.
    /// An unknown duration is omitted rather than replaced with a made-up percent.
    static func rowSecondary(
        showName: String,
        durationLabel: String,
        remainingLabel: String?,
        downloading: Bool
    ) -> String {
        var parts: [String] = []
        let show = showName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !show.isEmpty && show != "未分类" {
            parts.append(show)
        }
        let remaining = remainingLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if remaining.hasPrefix("剩余") || remaining.hasPrefix("还剩") {
            parts.append(remaining)
        } else if !durationLabel.isEmpty && durationLabel != "时长未知" {
            parts.append(durationLabel)
        }
        if downloading {
            parts.append("正在从 iCloud 下载")
        }
        return parts.joined(separator: " · ")
    }

    /// Listen chip for one row. The default shelf does not repeat「未听」on every row.
    /// A chip that only restates the current filter is omitted.
    static func rowListenChip(
        chip: Chip,
        finished: Bool,
        inProgress: Bool,
        unplayed: Bool
    ) -> String? {
        switch chip {
        case .all:
            if finished { return "已听完" }
            if inProgress { return "在听" }
            return nil
        case .inProgress, .unplayed, .finished:
            return nil
        default:
            if finished { return "已听完" }
            if inProgress { return "在听" }
            if unplayed { return "未听" }
            return nil
        }
    }

    /// At most `rowStatusChipCap` marks. Missing listen / star / extra are skipped, not filled in.
    static func rowMarks(listen: String?, starred: Bool, extra: String?) -> [RowMark] {
        var marks: [RowMark] = []
        if let listen {
            let trimmed = listen.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                marks.append(.text(trimmed, emphasized: trimmed == "未听"))
            }
        }
        if starred {
            marks.append(.star)
        }
        if let extra {
            let trimmed = extra.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let emphasized = trimmed.contains("要点") || trimmed.contains("小节")
                marks.append(.text(trimmed, emphasized: emphasized))
            }
        }
        if marks.count > rowStatusChipCap {
            return Array(marks.prefix(rowStatusChipCap))
        }
        return marks
    }

    static func appendedStatusChip(existingCount: Int, statusLabel: String?) -> String? {
        guard existingCount < rowStatusChipCap,
              let label = statusLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty else {
            return nil
        }
        return label
    }


    /// 仅在可能同时包含未听完与已听完内容的混合列表中，为已听完条目补「已听完」；
    /// 默认未听完、在听、未听及已听页不重复展示。
    static func showsFinishedLabel(chip: Chip, query: String, finished: Bool) -> Bool {
        guard finished else { return false }
        switch chip {
        case .finished, .inProgress, .unplayed:
            return false
        case .all:
            return !trimmed(query).isEmpty
        case .starred, .lens, .show:
            return true
        }
    }

    struct RowMetaDisplay: Equatable {
        let primaryEmphasized: String?
        let segments: [String]
    }

    /// 资料库行辅助信息（优先级：不可用 ＞ 下载中 ＞ 实时播放 ＞ 已听完 / 剩余时间或时长 ＞ 要点 ＞ 待转写）。
    /// 仅真正正在播放时使用强调色「播放中」；听过但暂停只显示辅助墨色的剩余时间。
    static func rowMetaDisplay(
        unavailableLabel: String?,
        downloading: Bool,
        isPlaying: Bool,
        isInProgress: Bool,
        isFinished: Bool,
        chip: Chip,
        query: String,
        remainingLabel: String?,
        durationLabel: String?,
        badge: String?,
        pendingStatusLabel: String?
    ) -> RowMetaDisplay {
        if let unavailableLabel, !unavailableLabel.isEmpty {
            return RowMetaDisplay(primaryEmphasized: nil, segments: [unavailableLabel])
        }
        if downloading {
            return RowMetaDisplay(primaryEmphasized: nil, segments: ["正在从 iCloud 下载"])
        }

        var emphasized: String?
        var segments: [String] = []

        let cleanedRemaining = remainingLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validRemaining = (cleanedRemaining?.isEmpty == false) ? cleanedRemaining : nil
        let cleanedDuration = durationLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validDuration = (cleanedDuration?.isEmpty == false && cleanedDuration != "时长未知") ? cleanedDuration : nil

        if isPlaying {
            if let validRemaining {
                emphasized = "播放中 · \(validRemaining)"
            } else {
                emphasized = "播放中"
            }
        } else {
            if showsFinishedLabel(chip: chip, query: query, finished: isFinished) {
                segments.append("已听完")
            }
            if isInProgress, let validRemaining {
                segments.append(validRemaining)
            } else if let validDuration {
                segments.append(validDuration)
            }
        }

        if let badge, !badge.isEmpty {
            let formattedBadge = badge.replacingOccurrences(of: "要点", with: " 要点")
                .replacingOccurrences(of: "  ", with: " ")
            segments.append(formattedBadge)
        }

        if let pendingStatusLabel, !pendingStatusLabel.isEmpty {
            segments.append(pendingStatusLabel)
        }

        var allSegments: [String] = []
        if let emphasized { allSegments.append(emphasized) }
        allSegments.append(contentsOf: segments)
        return RowMetaDisplay(primaryEmphasized: emphasized, segments: allSegments)
    }

    // MARK: - 同列表按来源分区（显示层；不增存储字段）

    enum SourceBucket: String, Equatable, Hashable {
        case xingtu
        case podcast
        case article
        case book
        case unknown

        /// 非 nil 才渲染小节标题。unknown 永不出标题。
        var sectionHeader: String? {
            switch self {
            case .xingtu: return "人生星图"
            case .podcast: return "播客"
            case .article: return "长文"
            case .book: return "书"
            case .unknown: return nil
            }
        }

        var isTitled: Bool { sectionHeader != nil }
    }

    struct SourceGroup<Item>: Identifiable {
        let id: String
        let bucket: SourceBucket?
        let header: String?
        let items: [Item]
    }

    /// 沿用 EpisodeTitleParser / showName 识别；无可靠来源 → `.unknown`。
    static func sourceBucket(title: String, explicitShow: String?) -> SourceBucket {
        if let hint = EpisodeTitleParser.sourceKindHint(for: title) {
            switch hint {
            case .xingtu: return .xingtu
            case .article: return .article
            case .book: return .book
            }
        }
        let show = EpisodeTitleParser.clean(title: title, explicitShow: explicitShow).show?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let show, !show.isEmpty else { return .unknown }
        switch show {
        case "人生星图", "星图": return .xingtu
        case "长文": return .article
        case "书": return .book
        default: return .podcast
        }
    }

    /// 新内容按时间倒序入库，不能让最新条目决定分区先后。只返回库中已有的来源。
    static func baseSourceOrder<Item>(
        for items: [Item],
        title: (Item) -> String,
        explicitShow: (Item) -> String?
    ) -> [SourceBucket] {
        let present = Set(items.map { sourceBucket(title: title($0), explicitShow: explicitShow($0)) })
        return [.podcast, .book, .xingtu, .article].filter(present.contains)
    }

    static func baseSourceOrder(for episodes: [Episode]) -> [SourceBucket] {
        baseSourceOrder(for: episodes, title: \.title, explicitShow: \.show)
    }

    static func sourceGroups(
        for episodes: [Episode],
        baseOrder: [SourceBucket] = []
    ) -> [SourceGroup<Episode>] {
        groupBySource(
            episodes,
            baseOrder: baseOrder,
            id: \.id,
            title: \.title,
            explicitShow: \.show
        )
    }

    /// 可见列表里有标题桶 < 2 → 整表不分区（含仅一种已知来源 + 未知条）。
    /// ≥ 2 时：
    /// - 若提供了完整资料库的 `baseOrder`，按 `baseOrder` 固定各来源分区先后位置，避免听完首条导致整段分区换位；
    /// - 分区内保持原顺序，空分区不出现；未知条进无标题组，永不假标题。
    /// - 未提供 `baseOrder` 时按可见列表首次出现建槽（兼容旧调用）。
    static func groupBySource<Item>(
        _ items: [Item],
        baseOrder: [SourceBucket] = [],
        id: (Item) -> String,
        title: (Item) -> String,
        explicitShow: (Item) -> String?
    ) -> [SourceGroup<Item>] {
        guard !items.isEmpty else { return [] }

        let classified: [(Item, SourceBucket)] = items.map {
            ($0, sourceBucket(title: title($0), explicitShow: explicitShow($0)))
        }
        let titledKinds = Set(classified.map(\.1).filter(\.isTitled))
        if titledKinds.count < 2 {
            return [
                SourceGroup(id: "flat", bucket: nil, header: nil, items: items)
            ]
        }

        if !baseOrder.isEmpty {
            var orderedBuckets: [SourceBucket] = []
            var seenBuckets: Set<SourceBucket> = []
            for bucket in baseOrder where bucket.isTitled && titledKinds.contains(bucket) {
                if seenBuckets.insert(bucket).inserted {
                    orderedBuckets.append(bucket)
                }
            }
            for (_, bucket) in classified where bucket.isTitled && seenBuckets.insert(bucket).inserted {
                orderedBuckets.append(bucket)
            }

            var itemsByBucket: [SourceBucket: [Item]] = [:]
            var unknownItems: [Item] = []
            for (item, bucket) in classified {
                if bucket.isTitled {
                    itemsByBucket[bucket, default: []].append(item)
                } else {
                    unknownItems.append(item)
                }
            }

            var groups: [SourceGroup<Item>] = []
            for bucket in orderedBuckets {
                guard let bucketItems = itemsByBucket[bucket], !bucketItems.isEmpty else { continue }
                groups.append(
                    SourceGroup(
                        id: "bucket.\(bucket.rawValue)",
                        bucket: bucket,
                        header: bucket.sectionHeader,
                        items: bucketItems
                    )
                )
            }
            if let firstUnknown = unknownItems.first {
                groups.append(
                    SourceGroup(
                        id: "unknown.\(id(firstUnknown))",
                        bucket: .unknown,
                        header: nil,
                        items: unknownItems
                    )
                )
            }
            return groups
        }

        var groups: [SourceGroup<Item>] = []
        var titledIndex: [SourceBucket: Int] = [:]

        for (item, bucket) in classified {
            if bucket.isTitled {
                if let idx = titledIndex[bucket] {
                    let existing = groups[idx]
                    groups[idx] = SourceGroup(
                        id: existing.id,
                        bucket: existing.bucket,
                        header: existing.header,
                        items: existing.items + [item]
                    )
                } else {
                    titledIndex[bucket] = groups.count
                    groups.append(
                        SourceGroup(
                            id: "bucket.\(bucket.rawValue)",
                            bucket: bucket,
                            header: bucket.sectionHeader,
                            items: [item]
                        )
                    )
                }
                continue
            }

            // unknown: merge into trailing untitled group, else start a new one here
            if let last = groups.last, last.header == nil, last.bucket == .unknown {
                let updated = SourceGroup(
                    id: last.id,
                    bucket: last.bucket,
                    header: nil,
                    items: last.items + [item]
                )
                groups[groups.count - 1] = updated
            } else {
                groups.append(
                    SourceGroup(
                        id: "unknown.\(id(item))",
                        bucket: .unknown,
                        header: nil,
                        items: [item]
                    )
                )
            }
        }
        return groups
    }

    /// 分区标题已写出来源名，或当前明确筛到该具体节目（`.show`）时，隐藏行内重复节目名。
    static func shouldHideRowShow(
        cleanedShow: String?,
        sectionHeader: String?,
        sectionBucket: SourceBucket?,
        selectedFilter: Chip = .all
    ) -> Bool {
        let show = cleanedShow?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !show.isEmpty else { return false }
        if case .show(let selectedShow) = selectedFilter {
            let trimmedSelected = selectedShow.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSelected.isEmpty && show == trimmedSelected {
                return true
            }
        }
        guard let sectionHeader, !sectionHeader.isEmpty else { return false }
        if show == sectionHeader { return true }
        if sectionBucket == .xingtu, show == "星图" { return true }
        return false
    }

    /// 列表行处于同名来源分区内，或明确筛到同名节目（`.show`）时，隐藏占位封面上的重复小字。
    static func shouldHideArtworkSubLabel(
        title: String,
        explicitShow: String? = nil,
        sectionHeader: String?,
        sectionBucket: SourceBucket?,
        selectedFilter: Chip = .all
    ) -> Bool {
        let subLabel = (EpisodeTitleParser.clean(title: title, explicitShow: explicitShow).show ?? "声间")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !subLabel.isEmpty else { return false }
        if case .show(let selectedShow) = selectedFilter {
            let trimmedSelected = selectedShow.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSelected.isEmpty && subLabel == trimmedSelected {
                return true
            }
        }
        guard let sectionHeader, !sectionHeader.isEmpty else { return false }
        if subLabel == sectionHeader { return true }
        if sectionBucket == .xingtu, subLabel == "星图" { return true }
        return false
    }

    private static func trimmed(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
