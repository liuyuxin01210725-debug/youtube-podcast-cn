import SwiftUI
import UniformTypeIdentifiers

/// 资料库首页：单一浅色暖纸平面流。
/// 隐藏未授权「书籍」区块与中段 iCloud 引导横幅；合并双搜索入口，撤掉顶栏播放胶囊。
struct LibraryView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var books: BookStore
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var extracts: ExtractStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var path = NavigationPath()
    @State private var continueToReveal: String?
    @State private var sourceJump: String?
    private static let shelfTop = "library.shelf.top"
    @State private var showAbout = false
    @State private var showLocalLibraryInfo = false
    @State private var filter: LibraryShelf.Chip = LibraryShelf.defaultChip
    @State private var searchText = ""
    @State private var searchPresented = false
    @State private var pendingSearchFocus = false
    @FocusState private var searchFieldFocused: Bool
    @State private var didInitialLoad = false
    @State private var wasInactiveOrBackground = false
    @State private var pendingPlayTask: Task<Void, Never>?
    @State private var showDelayedLoading = false
    @State private var continueVisibilityBox = ContinueCardVisibilityBox()
    @State private var extraBottomClearance: CGFloat = 0
    @State private var starNotice: StarNotice?
    @State private var starNoticeTask: Task<Void, Never>?
    #if DEBUG
    @State private var handledSyntheticEpisodeLaunch = false
    #endif

    private struct StarNotice: Equatable {
        let id = UUID()
        let episodeID: String
        let text: String
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .bottom) {
                WarmPaperColor.bgPaper
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    topHeader
                    if searchPresented {
                        inlineSearchBar
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    contentBody
                }

            }
            .overlay(alignment: .bottom) {
                LibraryBottomOverlay(
                    visibility: continueVisibilityBox.model, player: player, extracts: extracts,
                    hasContinueCard: showsContinueSection && !continueSectionRows.isEmpty,
                    searchPresented: searchPresented, starNoticeText: starNotice?.text,
                    miniTransportUsable: miniTransportUsable, onToggleMini: toggleMini,
                    onDismissFeedback: dismissAllStarFeedback, onMeasuredHeightChange: updateMeasuredOverlayHeight
                )
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                guard !didInitialLoad else { return }
                didInitialLoad = true
                player.onBookProgress = { ref, seconds, duration, delta, ended in
                    Task { @MainActor in books.remember(ref, seconds: seconds, duration: duration, playedDelta: delta, ended: ended) }
                }
                books.reload()
                player.onProgress = { [weak player = player, library, extracts] id, seconds, duration, finished in
                    guard let episode = player?.currentEpisode, episode.id == id else { return false }
                    let newlyFinished = library.remember(episode: episode, seconds: seconds, duration: duration, finished: finished,
                                                         persistMode: player?.isPeriodicCheckpointInProgress == true ? .background : .immediate)
                    if finished {
                        Task { @MainActor in
                            extracts.maybeLightOnFinished(episode: episode, seconds: seconds, duration: duration)
                        }
                    }
                    return newlyFinished
                }
                if !library.hasLoadedOnce {
                    library.reload()
                }
                extracts.reloadAllAsync(episodes: library.episodes)
                sanitizeFilter()
            }
            .task(id: library.hasLoadedOnce) {
                if library.hasLoadedOnce {
                    showDelayedLoading = false
                } else {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if !Task.isCancelled && !library.hasLoadedOnce {
                        showDelayedLoading = true
                    }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    guard wasInactiveOrBackground else { return }
                    wasInactiveOrBackground = false
                    library.reload()
                    extracts.reloadAllAsync(episodes: library.episodes)
                    sanitizeFilter()
                } else {
                    wasInactiveOrBackground = true
                    player.checkpoint()
                }
            }
            .onChange(of: library.episodes.map(\.id)) { _, _ in
                sanitizeFilter()
            }
            .onChange(of: filter) { _, _ in
                dismissAllStarFeedback()
            }
            .onChange(of: searchText) { _, _ in
                dismissAllStarFeedback()
            }
            .onChange(of: extracts.banner) { _, newBanner in
                guard path.isEmpty else { return }
                if let newBanner {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        starNotice = nil
                    }
                    scheduleStarFeedbackClear(after: 3.6, expectedBanner: newBanner)
                }
            }
            .onChange(of: path.count) { _, newCount in
                if newCount > 0 {
                    starNoticeTask?.cancel()
                    starNoticeTask = nil
                }
            }
            .task(id: library.episodes.map(\.mediaKey)) {
                let baseOrder = LibraryShelf.baseSourceOrder(for: library.episodes)
                let warmOrder = LibraryShelf.sourceGroups(for: visibleEpisodes, baseOrder: baseOrder).flatMap(\.items)
                ArtworkImage.prewarmThumbnails(
                    for: Array(warmOrder.prefix(10)),
                    pointSize: 56,
                    displayScale: displayScale
                )
            }
            .onReceive(library.$episodes) { episodes in
                extracts.syncOriginalVerificationAsync(episodes)
                player.revokeUnavailableEpisode(in: episodes, resumeAt: library.resumeSeconds(for:))
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(library.waitingOnCloud ? 8 : 60))
                    if Task.isCancelled { break }
                    library.reload()
                    extracts.reloadAllAsync(episodes: library.episodes)
                }
            }
            .navigationDestination(for: Episode.self) { episode in
                PlayerView(episode: episode, player: player, library: library) {
                    continueToReveal = episode.id
                }
            }
            #if DEBUG
            .navigationDestination(for: DebugSyntheticEpisodeRoute.self) { route in
                PlayerView(episode: route.episode, player: player, library: library, opensPaused: true)
            }
            .navigationDestination(for: DebugBilingualFixtureRoute.self) { route in
                PlayerView(episode: route.episode, player: player, library: library, opensPaused: true)
            }
            .navigationDestination(for: DebugListenPicksFixtureRoute.self) { route in
                PlayerView(episode: route.episode, player: player, library: library, opensPaused: true)
            }
            .task {
                guard !handledSyntheticEpisodeLaunch else { return }
                handledSyntheticEpisodeLaunch = true
                if let route = DebugSyntheticEpisodeRoute.resolve(in: library.episodes) {
                    path.append(route)
                } else if let route = DebugBilingualFixtureRoute.resolve() {
                    path.append(route)
                } else if let route = DebugListenPicksFixtureRoute.resolve() {
                    if DebugListenPicksFixtureRoute.shouldResetProgress() {
                        library.resetDebugProgress(for: route.episode)
                    }
                    path.append(route)
                }
            }
            #endif
            .alert("本机库说明", isPresented: $showLocalLibraryInfo) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("当前仅展示已拷入本机的节目副本，暂不支持在手机端直接拉取云端新集。")
            }
            .sheet(isPresented: $showAbout) {
                NavigationStack {
                    AboutBuildStampView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("完成") { showAbout = false }
                            }
                        }
                }
                .preferredColorScheme(.light)
            }
        }
    }

    // MARK: - 顶栏与搜索

    private var topHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("资料库")
                .font(WarmPaperFont.libraryTitle())
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("library.title")

            Spacer(minLength: 0)

            Button {
                pendingSearchFocus = true
                withAnimation(.easeInOut(duration: 0.18)) {
                    searchPresented = true
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .warmPaperControlTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
            .accessibilityIdentifier("library.search")

            Menu {
                Button("本机库说明") { showLocalLibraryInfo = true }
                Button("关于") { showAbout = true }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .warmPaperControlTarget()
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, WarmPaperLayout.pageMargin)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var inlineSearchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                TextField("标题、来源、嘉宾", text: $searchText)
                    .font(.subheadline)
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.search)
                    .focused($searchFieldFocused)
                    .onAppear {
                        guard pendingSearchFocus else { return }
                        pendingSearchFocus = false
                        searchFieldFocused = true
                    }
                    .onSubmit { searchFieldFocused = false }
                    .accessibilityIdentifier("library.search.field")
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        searchFieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                            .warmPaperControlTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, searchText.isEmpty ? 12 : 0)
            .frame(minHeight: 44)
            .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Button("取消") {
                searchText = ""
                pendingSearchFocus = false
                searchFieldFocused = false
                withAnimation(.easeInOut(duration: 0.18)) {
                    searchPresented = false
                }
            }
            .font(.subheadline)
            .fixedSize()
            .warmPaperControlTarget()
            .foregroundStyle(WarmPaperColor.inkSecondary)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, WarmPaperLayout.pageMargin)
        .padding(.bottom, 10)
    }

    // MARK: - 主内容区

    @ViewBuilder
    private var contentBody: some View {
        if !library.hasLoadedOnce && library.episodes.isEmpty {
            if showDelayedLoading {
                loadingPlaceholder
            } else {
                Spacer(minLength: 0)
            }
        } else {
            ScrollViewReader { scroll in
                scrollContent
                    .onChange(of: searchText) { _, _ in
                        scroll.scrollTo(Self.shelfTop, anchor: .top)
                    }
                    .onChange(of: filter) { _, _ in
                        scroll.scrollTo(Self.shelfTop, anchor: .top)
                    }
                    .onChange(of: sourceJump) { _, destination in
                        guard let destination else { return }
                        sourceJump = nil
                        searchFieldFocused = false
                        scroll.scrollTo(destination, anchor: .top)
                    }
                    .task(id: continueToReveal) {
                        guard let id = continueToReveal else { return }
                        continueToReveal = nil
                        guard showsContinueSection,
                              continueSectionRows.first?.id == id else { return }
                        scroll.scrollTo(Self.shelfTop, anchor: .top)
                    }
            }
        }
    }

    private var loadingPlaceholder: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("正在读取资料库…")
                    .font(.subheadline)
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 28)

                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(WarmPaperColor.bgPlaceholder)
                            .frame(width: 56, height: 56)
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(WarmPaperColor.bgPlaceholder)
                                .frame(width: 90, height: 12)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(WarmPaperColor.bgPlaceholder)
                                .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(WarmPaperColor.bgPlaceholder)
                                .frame(width: 140, height: 12)
                        }
                    }
                    .padding(.horizontal, WarmPaperLayout.pageMargin)
                }
            }
        }
    }

    private var scrollContent: some View {
        let episodes = visibleEpisodes
        let continueRows = showsContinueSection ? continueSectionRows : []
        // List (not ScrollView+LazyVStack) so trailing swipeActions still work
        // for 星标, while the destacked paper look is kept via plain style.
        return List {
            filterBar
                .id(Self.shelfTop)
                .padding(.top, 4)
                .modifier(WarmPaperListRow())

            if !continueRows.isEmpty {
                ContinueListeningSection(
                    rows: continueRows, clock: player.clock,
                    onPlay: playFromLibrary,
                    onDismiss: { library.dismissContinue($0.id) }
                )
                .padding(.horizontal, WarmPaperLayout.pageMargin)
                .padding(.top, 18)
                .onAppear { continueVisibilityBox.model.setVisible(true) }
                .onDisappear { continueVisibilityBox.model.setVisible(false) }
                .modifier(WarmPaperListRow())
            }

            if let message = library.message, !message.isEmpty {
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .padding(.horizontal, WarmPaperLayout.pageMargin)
                    .padding(.top, 14)
                    .modifier(WarmPaperListRow())
            }

            if let fallbackNotice = LibraryShelf.snapshotFallbackNotice(
                catalogLoadFailed: library.catalogLoadFailed,
                hasEpisodes: !library.episodes.isEmpty
            ) {
                Text(fallbackNotice)
                    .font(.system(size: 13))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .padding(.horizontal, WarmPaperLayout.pageMargin)
                    .padding(.top, 14)
                    .modifier(WarmPaperListRow())
                    .accessibilityIdentifier("library.catalog.snapshotFallback")
            }

            if !library.inbox.isEmpty && filter == LibraryShelf.defaultChip
                && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inboxSection
                    .padding(.top, 22)
                    .modifier(WarmPaperListRow())
            }

            if episodes.isEmpty {
                emptyFilterView
                    .modifier(WarmPaperListRow())
            } else {
                let baseOrder = LibraryShelf.baseSourceOrder(for: library.episodes)
                let groups = LibraryShelf.sourceGroups(for: episodes, baseOrder: baseOrder)
                let hasSourceHeaders = groups.contains { $0.header != nil }
                let jumpGroups = LibraryShelf.jumpableSourceGroups(for: groups)
                let canJumpSources = !jumpGroups.isEmpty
                let stackJumpControl = canJumpSources && typeSize.isAccessibilitySize
                let headerLayout = stackJumpControl
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
                headerLayout {
                    Text(LibraryShelf.sectionTitle(chip: filter, query: searchText, count: episodes.count))
                        .font(WarmPaperFont.sectionHeader())
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .multilineTextAlignment(.leading)
                        .accessibilityAddTraits(.isHeader)
                    if canJumpSources {
                        if !stackJumpControl {
                            Spacer(minLength: 0)
                        }
                        Menu {
                            ForEach(jumpGroups) { group in
                                if let header = group.header {
                                    Button("\(header) · \(group.items.count)") {
                                        sourceJump = "shelf.jump." + group.id
                                    }
                                    .accessibilityIdentifier("library.jump." + group.id)
                                }
                            }
                        } label: {
                            Text("跳至")
                                .font(.subheadline)
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                                .lineLimit(1)
                                .fixedSize()
                                .frame(
                                    minWidth: 44,
                                    minHeight: 44,
                                    alignment: stackJumpControl ? .leading : .bottomTrailing
                                )
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("跳至当前结果中的来源分区")
                        .accessibilityIdentifier("library.jump")
                    }
                }
                .padding(.horizontal, WarmPaperLayout.pageMargin)
                .padding(.top, (canJumpSources && !stackJumpControl) ? 2 : 26)
                .padding(.bottom, hasSourceHeaders ? 0 : 8)
                .modifier(WarmPaperListRow())

                LibraryEpisodeList(
                    groups: groups,
                    filter: filter,
                    searchText: searchText,
                    activePlayingMediaKey: player.isPlaying ? player.currentEpisode?.mediaKey : nil,
                    player: player,
                    library: library,
                    extracts: extracts,
                    onPlay: playFromLibrary,
                    onToggleStar: toggleStarFromLibrary
                )
            }

            // 第七十一关：只在真的只读本机副本时才说「当前浏览本机副本」，避免连着 iCloud 资料库时
            // 与节目行「正在从 iCloud 下载」同屏矛盾。页脚文字不变。
            if library.readingLocalCopyOnly && !library.catalogLoadFailed {
                localCopyFooter
                    .padding(.bottom, 16)
                    .modifier(WarmPaperListRow())
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, effectiveBottomClearance, for: .scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .background(WarmPaperColor.bgPaper)
        .environment(\.defaultMinListRowHeight, 0)
        .refreshable { refreshLibrary() }
    }

    private func refreshLibrary() {
        library.reload()
        extracts.reloadAllAsync(episodes: library.episodes)
        sanitizeFilter()
    }

    // MARK: - 筛选条（字 + 下划线）

    private var filterBar: some View {
        let rail = shelfRail
        let isMoreSelected = !rail.resident.contains(filter)
        let statusChips = rail.more.filter {
            switch $0 {
            case .inProgress, .unplayed: return true
            default: return false
            }
        }
        let lensChips = rail.more.filter {
            if case .lens = $0 { return true }
            return false
        }
        let showChips = rail.more.filter {
            if case .show = $0 { return true }
            return false
        }

        let chipContent = HStack(spacing: 20) {
            ForEach(rail.resident) { chip in
                let isSelected = filter == chip
                Button {
                    filter = chip
                } label: {
                    VStack(spacing: 8) {
                        Text(chip.label)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? WarmPaperColor.inkPrimary : WarmPaperColor.inkSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Rectangle()
                            .fill(isSelected ? WarmPaperColor.inkPrimary : Color.clear)
                            .frame(width: 20, height: 2)
                    }
                    .frame(minWidth: 44, minHeight: 44, alignment: .bottom)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }

            Menu {
                ForEach(statusChips) { chip in
                    filterMenuButton(chip)
                }
                if !lensChips.isEmpty {
                    Section("主题") {
                        ForEach(lensChips) { chip in
                            filterMenuButton(chip)
                        }
                    }
                }
                if !showChips.isEmpty {
                    Section("按节目") {
                        ForEach(showChips) { chip in
                            filterMenuButton(chip)
                        }
                    }
                }
                if isMoreSelected {
                    Divider()
                    Button("清除筛选") {
                        filter = LibraryShelf.defaultChip
                    }
                }
            } label: {
                VStack(spacing: 8) {
                    HStack(spacing: 3) {
                        Text(isMoreSelected ? filter.label : LibraryShelf.filterLabel)
                            .font(.subheadline.weight(isMoreSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: typeSize.isAccessibilitySize ? 180 : nil, alignment: .leading)
                        Text("▾")
                            .font(.system(size: 11, weight: isMoreSelected ? .semibold : .regular))
                            .fixedSize()
                    }
                    .foregroundStyle(isMoreSelected ? WarmPaperColor.inkPrimary : WarmPaperColor.inkSecondary)
                    Rectangle()
                        .fill(isMoreSelected ? WarmPaperColor.inkPrimary : Color.clear)
                        .frame(width: 20, height: 2)
                }
                .frame(minWidth: 44, minHeight: 44, alignment: .bottom)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("library.filter.more")
            .accessibilityLabel(isMoreSelected ? "筛选，当前 \(filter.label)" : LibraryShelf.filterLabel)
            .accessibilityAddTraits(isMoreSelected ? .isSelected : [])

            if !typeSize.isAccessibilitySize {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, WarmPaperLayout.pageMargin)

        return VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                ScrollView(.horizontal, showsIndicators: false) {
                    chipContent
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            } else {
                chipContent
            }

            Rectangle()
                .fill(WarmPaperColor.lineHairline)
                .frame(height: 0.5)
        }
    }

    @ViewBuilder
    private func filterMenuButton(_ chip: LibraryShelf.Chip) -> some View {
        Button {
            filter = chip
        } label: {
            if filter == chip {
                Label(chip.label, systemImage: "checkmark")
            } else {
                Text(chip.label)
            }
        }
    }

    // MARK: - 节目列表（去盒化直落暖纸）
    // Extracted into LibraryEpisodeList + Equatable LibraryEpisodeRow in file scope below.

    // MARK: - 收件箱 & 页脚 & 空状态

    private var inboxSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收件箱")
                .font(WarmPaperFont.sectionHeader())
                .foregroundStyle(WarmPaperColor.inkPrimary)
            ForEach(library.inbox) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.label)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                    Text(item.line)
                        .font(.system(size: 13))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                }
                .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, WarmPaperLayout.pageMargin)
    }

    private var localCopyFooter: some View {
        Text("当前浏览本机副本 · 新节目随下次同步更新")
            .font(.system(size: 12))
            .foregroundStyle(WarmPaperColor.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, WarmPaperLayout.pageMargin)
            .padding(.top, 28)
            .padding(.bottom, 12)
    }

    private var emptyFilterView: some View {
        let state = emptyFilterState
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 8) {
            Text(state.message)
                .font(WarmPaperFont.listTitle())
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .multilineTextAlignment(.center)

            if let detail = state.detail {
                Text(detail)
                    .font(WarmPaperFont.meta())
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .multilineTextAlignment(.center)
            }

            if let action = state.action, let label = state.actionLabel {
                Button(label) {
                    applyEmptyAction(action)
                }
                .warmPaperControlTarget()
            } else if isSearching {
                Button("清除搜索") {
                    searchText = ""
                    searchFieldFocused = true
                }
                .warmPaperControlTarget()
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(WarmPaperColor.accentPrimary)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, WarmPaperLayout.pageMargin)
        .padding(.top, isSearching || typeSize.isAccessibilitySize ? 20 : 64)
        .padding(.bottom, 24)
    }

    // MARK: - 逻辑与状态

    static func baseClearance(_ size: DynamicTypeSize) -> CGFloat {
        size.isAccessibilitySize ? 168 : (size >= .xxLarge ? 124 : 92)
    }

    static func extraClearance(height: CGFloat, base: CGFloat) -> CGFloat {
        height > base ? ceil(height - base) + 12 : 0
    }

    private var effectiveBottomClearance: CGFloat { Self.baseClearance(typeSize) + extraBottomClearance }

    private func updateMeasuredOverlayHeight(_ height: CGFloat) {
        let extra = Self.extraClearance(height: height, base: Self.baseClearance(typeSize))
        if extra != extraBottomClearance { extraBottomClearance = extra }
    }

    private var shelfRail: LibraryShelf.ChipRail {
        LibraryShelf.rail(
            lenses: DiscoverCatalog.ownedLensChips(from: library.episodes),
            shows: distinctShows
        )
    }

    private var distinctShows: [String] {
        let names = Set(library.episodes.map(\.showName).filter { $0 != "未分类" })
        return names.sorted()
    }

    private var shelfRows: [LibraryShelf.Row] {
        let includeLenses: Bool
        if case .lens = filter {
            includeLenses = true
        } else {
            includeLenses = false
        }
        return library.episodes.map { episode in
            LibraryShelf.Row(
                id: episode.id,
                title: episode.listenerTitle,
                showName: episode.showName,
                guests: episode.guests,
                finished: library.isFinished(episode.id),
                inProgress: library.isInProgress(episode.id),
                unplayed: library.isUnplayed(episode.id),
                starred: extracts.isStarred(episode.id),
                lensIDs: includeLenses ? episode.effectiveLensIds : []
            )
        }
    }

    private var visibleEpisodes: [Episode] {
        let shown = Set(LibraryShelf.visible(shelfRows, chip: filter, query: searchText).map(\.id))
        return library.episodes.filter { shown.contains($0.id) }
    }

    private var emptyFilterState: LibraryShelf.EmptyState {
        LibraryShelf.emptyState(
            chip: filter,
            query: searchText,
            hasFinished: library.episodes.contains { library.isFinished($0.id) },
            catalogLoadFailed: library.catalogLoadFailed && library.episodes.isEmpty
        )
    }

    private func applyEmptyAction(_ action: LibraryShelf.EmptyAction) {
        switch action {
        case .showArchive:
            filter = .finished
        case .showUnfinished, .searchAll:
            filter = LibraryShelf.defaultChip
        case .retry:
            refreshLibrary()
        }
    }

    private func sanitizeFilter() {
        let rail = shelfRail
        switch filter {
        case .all, .starred, .finished, .inProgress, .unplayed:
            return
        case .lens, .show:
            if !rail.more.contains(filter) {
                filter = LibraryShelf.defaultChip
            }
        }
    }

    private var showsContinueSection: Bool {
        LibraryShelf.showsContinue(chip: filter, query: searchText)
    }

    private var continueSectionRows: [ContinueListeningSection.Row] {
        let entries = library.continueEntries(in: library.episodes)
        let byID = Dictionary(uniqueKeysWithValues: library.episodes.map { ($0.id, $0) })
        return entries.compactMap { item in
            guard let episode = byID[item.id] else { return nil }
            guard ContinueListening.showsContinueCard(
                continueID: episode.id,
                playerID: player.isCurrent(episode) ? episode.id : nil,
                controlsUsable: miniTransportUsable
            ) else { return nil }
            let nearResume = !ContinueListening.shouldReopenAtListenMark(
                currentID: player.isCurrent(episode) ? episode.id : nil,
                episodeID: episode.id,
                playhead: player.current,
                resumeAt: item.seconds,
                clipInProgress: player.isClipPlayback
            )
            let playing = nearResume && player.isCurrent(episode) && player.isPlaying
            return ContinueListeningSection.Row(episode: episode, item: item, playing: playing)
        }
    }

    private func toggleStarFromLibrary(_ episode: Episode) {
        guard !episode.declaresChineseOriginal || (episode.isChineseOriginal && library.isEpisodeVerified(episode)) else { return }
        let wasStarred = extracts.isStarred(episode.id)
        extracts.toggleStar(episode: episode, lensIds: episode.effectiveLensIds)
        if wasStarred {
            if !extracts.isStarred(episode.id), starNotice?.episodeID == episode.id {
                dismissStarNoticeOnly()
            }
            return
        }
        guard extracts.isStarred(episode.id) else { return }
        if let banner = extracts.banner, banner.episodeID == episode.id {
            withAnimation(.easeInOut(duration: 0.18)) {
                starNotice = nil
            }
            scheduleStarFeedbackClear(after: 3.6, expectedBanner: banner)
        } else {
            let notice = StarNotice(episodeID: episode.id, text: ExtractStarBanner.starredSuccess)
            withAnimation(.easeInOut(duration: 0.18)) {
                starNotice = notice
            }
            scheduleStarFeedbackClear(after: 2.2, expectedNoticeID: notice.id)
        }
    }

    private func scheduleStarFeedbackClear(
        after seconds: Double,
        expectedNoticeID: UUID? = nil,
        expectedBanner: ExtractStarBanner? = nil
    ) {
        starNoticeTask?.cancel()
        starNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                if let expectedNoticeID, starNotice?.id == expectedNoticeID {
                    starNotice = nil
                }
                if let expectedBanner, extracts.banner == expectedBanner {
                    extracts.banner = nil
                }
            }
        }
    }

    private func dismissStarNoticeOnly() {
        starNoticeTask?.cancel()
        starNoticeTask = nil
        withAnimation(.easeOut(duration: 0.16)) {
            starNotice = nil
        }
    }

    private func dismissAllStarFeedback() {
        starNoticeTask?.cancel()
        starNoticeTask = nil
        withAnimation(.easeOut(duration: 0.16)) {
            starNotice = nil
            extracts.banner = nil
        }
    }

    private var miniTransportUsable: Bool {
        guard let id = player.currentID, !id.isEmpty else { return false }
        if let error = player.errorText?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            return false
        }
        return true
    }

    // An invalidated player and a pending switch can belong to different episodes.
    private func canFinishPendingPlay(_ verified: Episode) -> Bool {
        guard !Task.isCancelled else { return false }
        return !verified.isChineseOriginal || library.episodes.contains {
            $0.matchesMedia(verified) && $0.isChineseOriginal
        }
    }

    private func playFromLibrary(_ episode: Episode) {
        guard episode.unavailableReason == nil else { return }
        library.acknowledgeContinue(episode)
        let resumeAt = library.resumeSeconds(for: episode)
        guard episode.isPlayableNow else {
            path.append(episode)
            return
        }
        if library.isEpisodeVerified(episode) {
            pendingPlayTask?.cancel()
            pendingPlayTask = nil
            if player.errorText != nil || ContinueListening.shouldReopenAtListenMark(
                currentID: player.isCurrent(episode) ? episode.id : nil,
                episodeID: episode.id,
                playhead: player.current,
                resumeAt: resumeAt,
                clipInProgress: player.isClipPlayback
            ) {
                player.open(episode, resumeAt: resumeAt, force: true)
            } else if player.isPlaying {
                player.pause()
            } else {
                player.resume()
            }
            return
        }
        pendingPlayTask?.cancel()
        pendingPlayTask = Task { @MainActor in
            let verified = await library.verifyEpisodeNow(episode)
            guard canFinishPendingPlay(verified) else { return }
            // 第八十九关：校验后不可播时旧逻辑直接 return（点了无反应）→ 改打开播放页，让错误区说话。
            guard verified.unavailableReason == nil, verified.isPlayableNow else {
                path.append(verified)
                return
            }
            let latestResume = library.resumeSeconds(for: verified)
            if player.errorText != nil || ContinueListening.shouldReopenAtListenMark(
                currentID: player.isCurrent(verified) ? verified.id : nil,
                episodeID: verified.id,
                playhead: player.current,
                resumeAt: latestResume,
                clipInProgress: player.isClipPlayback
            ) {
                player.open(verified, resumeAt: latestResume, force: true)
            } else if player.isPlaying {
                player.pause()
            } else {
                player.resume()
            }
        }
    }

    private func toggleMini(_ episode: Episode) {
        if player.isCurrent(episode) {
            pendingPlayTask?.cancel()
            pendingPlayTask = nil
            player.toggle()
        } else if library.isEpisodeVerified(episode) {
            pendingPlayTask?.cancel()
            pendingPlayTask = nil
            player.open(episode, resumeAt: library.resumeSeconds(for: episode))
        } else {
            pendingPlayTask?.cancel()
            pendingPlayTask = Task { @MainActor in
                let verified = await library.verifyEpisodeNow(episode)
                guard canFinishPendingPlay(verified) else { return }
                // 第八十九关：迷你条校验失败同样打开播放页，避免静默。
                guard verified.unavailableReason == nil else {
                    path.append(verified)
                    return
                }
                player.open(verified, resumeAt: library.resumeSeconds(for: verified))
            }
        }
    }
}

private struct WarmPaperListRow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(WarmPaperColor.bgPaper)
    }
}

private typealias LibraryRowMeta = LibraryShelf.RowMetaDisplay

private struct LibraryEpisodeList: View {
    @ScaledMetric(relativeTo: .subheadline) private var sourceHeaderSize: CGFloat = 14
    let groups: [LibraryShelf.SourceGroup<Episode>]
    let filter: LibraryShelf.Chip
    let searchText: String
    let activePlayingMediaKey: String?
    let player: PlayerModel
    let library: LibraryStore
    let extracts: ExtractStore
    let onPlay: (Episode) -> Void
    let onToggleStar: (Episode) -> Void

    var body: some View {
        ForEach(Array(groups.enumerated()), id: \.element.id) { groupIndex, group in
            if let header = group.header {
                Text(header)
                    .font(WarmPaperFont.sourceSectionHeader(size: sourceHeaderSize))
                    .tracking(0.3)
                    .foregroundStyle(WarmPaperColor.inkSubhead)
                    .padding(.horizontal, WarmPaperLayout.pageMargin)
                    // 父标题下 16pt；相邻来源分区为上一行底 14pt + 16pt = 30pt，拉开亲密性层级。
                    .padding(.top, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("library.sourceSection.\(group.id)")
                    .modifier(WarmPaperListRow())
                    .id("shelf.jump." + group.id)
            }

            ForEach(Array(group.items.enumerated()), id: \.element.id) { itemIndex, episode in
                let parts = EpisodeDisplayFormatter.clean(title: episode.title, explicitShow: episode.show)
                let hideShow = LibraryShelf.shouldHideRowShow(
                    cleanedShow: parts.show,
                    sectionHeader: group.header,
                    sectionBucket: group.bucket,
                    selectedFilter: filter
                )
                let isPlaying = activePlayingMediaKey == episode.mediaKey
                let isStarred = extracts.isStarred(episode.id)
                let duration = isPlaying && player.duration > 1 ? player.duration : episode.durationSec
                let meta = Self.rowMetaParts(
                    episode,
                    badge: nil,
                    isPlaying: isPlaying,
                    liveSeconds: isPlaying ? player.current : nil,
                    liveDuration: duration,
                    filter: filter,
                    searchText: searchText,
                    library: library
                )
                let isLastInGroup = itemIndex == group.items.count - 1

                LibraryEpisodeRow(
                    episode: episode,
                    show: hideShow ? nil : parts.show,
                    title: parts.title,
                    meta: meta,
                    badgeSignal: extracts.badgeSignal(for: episode),
                    playbackClock: isPlaying ? player.clock : nil,
                    duration: duration,
                    isPlaying: isPlaying,
                    isStarred: isStarred,
                    followsHeader: group.header != nil && itemIndex == 0,
                    showsDivider: !isLastInGroup,
                    onPlay: { onPlay(episode) },
                    onToggleStar: { onToggleStar(episode) }
                )
                .equatable()
                .padding(.top, (group.header == nil && groupIndex > 0 && itemIndex == 0) ? 16 : 0)
                .listRowInsets(EdgeInsets())
                .listRowBackground(WarmPaperColor.bgPaper)
                .listRowSeparator(.hidden)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if episode.pendingTranscript == nil && episode.allowsExtraction {
                        Button {
                            onToggleStar(episode)
                        } label: {
                            Label(
                                isStarred ? "取消星标" : "星标",
                                systemImage: isStarred ? "star.slash" : "star.fill"
                            )
                        }
                        .tint(.orange)
                    }
                }
            }
        }
    }

    private static func rowMetaParts(
        _ episode: Episode,
        badge: String?,
        isPlaying: Bool,
        liveSeconds: Double?,
        liveDuration: Double?,
        filter: LibraryShelf.Chip,
        searchText: String,
        library: LibraryStore
    ) -> LibraryRowMeta {
        let isInProgress = library.isInProgress(episode.id)
        let isFinished = library.isFinished(episode.id)
        let hasReplay = library.hasReplayProgress(episode)
        let effectiveDuration = liveDuration ?? episode.durationSec
        let remainingLabel: String?
        if let duration = effectiveDuration, duration > 1, isPlaying || isInProgress || hasReplay {
            let seconds = isPlaying
                ? (liveSeconds ?? library.resumeSeconds(for: episode))
                : library.resumeSeconds(for: episode)
            remainingLabel = EpisodeDisplayFormatter.formattedRemaining(
                seconds: seconds,
                duration: duration
            )
        } else {
            remainingLabel = nil
        }

        let durationLabel = EpisodeDisplayFormatter.formattedDuration(episode.durationSec)
            ?? (episode.durationLabel != "时长未知" ? episode.durationLabel : nil)

        let pendingStatusLabel: String? = episode.pendingTranscript != nil
            ? EpisodeContentStatus.resolve(episode: episode, isPlayableNow: episode.cachedPlayableAtLoad ?? true).listBadgeLabel
            : nil

        return LibraryShelf.rowMetaDisplay(
            unavailableLabel: episode.unavailableReason?.label(isTextReading: episode.isTextReading),
            downloading: episode.downloading,
            isPlaying: isPlaying,
            isInProgress: isInProgress,
            isFinished: isFinished,
            chip: filter,
            query: searchText,
            remainingLabel: remainingLabel,
            durationLabel: durationLabel,
            badge: badge,
            pendingStatusLabel: pendingStatusLabel
        )
    }
}

private struct LibraryEpisodeRow: View, Equatable {
    @Environment(\.dynamicTypeSize) private var typeSize
    private static let artworkSize: CGFloat = 56
    private static let artworkTextSpacing: CGFloat = 14

    let episode: Episode
    let show: String?
    let title: String
    let meta: LibraryRowMeta
    let badgeSignal: EpisodeBadgeSignal
    let playbackClock: PlaybackClock?
    let duration: Double?
    let isPlaying: Bool
    let isStarred: Bool
    let followsHeader: Bool
    let showsDivider: Bool
    let onPlay: () -> Void
    let onToggleStar: () -> Void

    static func == (lhs: LibraryEpisodeRow, rhs: LibraryEpisodeRow) -> Bool {
        lhs.episode.mediaKey == rhs.episode.mediaKey &&
        lhs.episode.audioURL == rhs.episode.audioURL &&
        lhs.episode.artworkFile == rhs.episode.artworkFile &&
        lhs.episode.artworkKind == rhs.episode.artworkKind &&
        lhs.episode.downloading == rhs.episode.downloading &&
        lhs.episode.unavailableReason == rhs.episode.unavailableReason &&
        lhs.episode.allowsExtraction == rhs.episode.allowsExtraction &&
        lhs.show == rhs.show &&
        lhs.title == rhs.title &&
        lhs.meta == rhs.meta &&
        lhs.badgeSignal === rhs.badgeSignal &&
        lhs.playbackClock === rhs.playbackClock &&
        lhs.duration == rhs.duration &&
        lhs.isPlaying == rhs.isPlaying &&
        lhs.isStarred == rhs.isStarred &&
        lhs.followsHeader == rhs.followsHeader &&
        lhs.showsDivider == rhs.showsDivider
    }

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            NavigationLink(value: episode) {
                HStack(alignment: .top, spacing: Self.artworkTextSpacing) {
                    if !typeSize.isAccessibilitySize {
                        WarmPaperArtwork(episode: episode, size: Self.artworkSize, cornerRadius: 10)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        if let show {
                            Text(show)
                                .font(WarmPaperFont.listMeta())
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                                .lineLimit(typeSize >= .xxLarge ? 2 : 1)
                        }

                        Text(title)
                            .font(WarmPaperFont.listTitle())
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                            .lineSpacing(3)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : (typeSize >= .xxLarge ? 3 : LibraryShelf.titleLineLimit))
                            .multilineTextAlignment(.leading)

                        LibraryEpisodeMetaLine(base: meta, badgeSignal: badgeSignal,
                                               clock: playbackClock, duration: duration)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("library.episode.\(episode.id)")

            Button {
                onPlay()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isPlaying ? WarmPaperColor.accentPrimary : WarmPaperColor.inkSecondary)
                    .frame(width: 30, height: 30)
                    .overlay(
                        Circle()
                            .stroke(isPlaying ? WarmPaperColor.accentPrimary.opacity(0.45) : WarmPaperColor.lineHairline, lineWidth: 1)
                    )
                    .warmPaperControlTarget()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("library.episodePlay.\(episode.id)")
            // 第七十六关：不可用集上 playFromLibrary 直接 return，圆钮点了无反应 → 置灰并禁用；播放逻辑不变。
            .disabled(episode.unavailableReason != nil)
            .opacity(episode.unavailableReason != nil ? 0.35 : 1)
            .accessibilityLabel(
                episode.unavailableReasonLabel ?? (isPlaying ? "暂停 \(title)" : "播放 \(title)")
            )
        }
        .padding(.horizontal, WarmPaperLayout.pageMargin)
        .padding(.top, followsHeader ? 10 : 14)
        .padding(.bottom, 14)
        .overlay(alignment: .bottom) {
            if showsDivider {
                Rectangle()
                    .fill(WarmPaperColor.lineHairline.opacity(0.65))
                    .frame(height: 0.5)
                    .padding(.leading, WarmPaperLayout.pageMargin + (typeSize.isAccessibilitySize ? 0 : Self.artworkSize + Self.artworkTextSpacing))
                    .padding(.trailing, WarmPaperLayout.pageMargin)
            }
        }
        .contextMenu {
            if episode.pendingTranscript == nil && episode.allowsExtraction {
                Button {
                    onToggleStar()
                } label: {
                    Label(
                        isStarred ? "取消星标" : "星标",
                        systemImage: isStarred ? "star.slash" : "star"
                    )
                }
            }
        }
    }
}

struct LibraryEpisodeMetaLine: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let base: LibraryShelf.RowMetaDisplay
    @ObservedObject var badgeSignal: EpisodeBadgeSignal
    let clock: PlaybackClock?
    let duration: Double?
    @State private var remaining: String?

    @ViewBuilder var body: some View {
        if let clock {
            metaLineView.onReceive(clock.$seconds) { seconds in
                let value = EpisodeDisplayFormatter.formattedRemaining(seconds: seconds, duration: duration)
                if value != remaining { remaining = value }
            }
        } else {
            metaLineView
        }
    }

    private var meta: LibraryShelf.RowMetaDisplay {
        var segments = base.segments
        var primary = base.primaryEmphasized
        if clock != nil, primary != nil, let remaining {
            let label = "播放中 · \(remaining)"
            primary = label
            segments[0] = label
        }
        if let badge = badgeSignal.text { segments.append(badge) }
        return LibraryShelf.RowMetaDisplay(primaryEmphasized: primary, segments: segments)
    }

    @ViewBuilder private var metaLineView: some View {
        if !meta.segments.isEmpty { line }
    }

    #if DEBUG
    static var onRender: ((String?) -> Void)?
    #endif

    @ViewBuilder private var line: some View {
        let meta = self.meta
        #if DEBUG
        let _ = Self.onRender?(meta.primaryEmphasized)
        #endif
        Group {
            if let emphasized = meta.primaryEmphasized {
                let tail = Array(meta.segments.dropFirst())
                if tail.isEmpty {
                    Text(emphasized)
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                } else {
                    Text(emphasized)
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                    + Text(" · \(tail.joined(separator: " · "))")
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                }
            } else {
                Text(meta.segments.joined(separator: " · "))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
            }
        }
        .font(WarmPaperFont.listMeta().monospacedDigit())
        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
        .truncationMode(.tail)
    }
}

@MainActor
final class ContinueCardVisibility: ObservableObject {
    @Published private(set) var isVisible = true
    func setVisible(_ visible: Bool) {
        if visible != isVisible { isVisible = visible }
    }
}

@MainActor
private final class ContinueCardVisibilityBox {
    let model = ContinueCardVisibility()
}

private struct LibraryBottomOverlay: View {
    @ObservedObject var visibility: ContinueCardVisibility
    @ObservedObject var player: PlayerModel
    @ObservedObject var extracts: ExtractStore
    let hasContinueCard: Bool
    let searchPresented: Bool
    let starNoticeText: String?
    let miniTransportUsable: Bool
    let onToggleMini: (Episode) -> Void
    let onDismissFeedback: () -> Void
    let onMeasuredHeightChange: (CGFloat) -> Void

    private var shouldShowFloatingMiniBar: Bool {
        !searchPresented && !player.fullPlayerOpen && miniEpisode != nil && (!hasContinueCard || !visibility.isVisible)
    }

    private var miniEpisode: Episode? {
        guard let current = player.currentEpisode, current.unavailableReason == nil else { return nil }
        return current
    }

    private var activeStarFeedbackText: String? {
        extracts.banner?.displayText ?? starNoticeText
    }

    private func starFeedbackToast(_ text: String) -> some View {
        Button {
            onDismissFeedback()
        } label: {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(WarmPaperColor.bgSurface)
                        .shadow(color: WarmPaperColor.cardShadow, radius: 8, x: 0, y: 2)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(WarmPaperColor.cardBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("library.extract.banner")
    }

    @ViewBuilder
    var body: some View {
        if activeStarFeedbackText != nil || shouldShowFloatingMiniBar {
            VStack(spacing: 8) {
                if let feedback = activeStarFeedbackText {
                    starFeedbackToast(feedback)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if shouldShowFloatingMiniBar, let episode = miniEpisode {
                    MiniPlayerBar(
                        episode: episode,
                        isPlaying: player.isCurrent(episode) && player.isPlaying,
                        transportUsable: miniTransportUsable,
                        transportBlockedReason: player.errorText,
                        onToggle: { onToggleMini(episode) }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, WarmPaperLayout.pageMargin)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(WarmPaperColor.bgPaper)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(WarmPaperColor.lineHairline)
                    .frame(height: 0.5)
            }
            .background {
                GeometryReader { proxy in
                    Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                        onMeasuredHeightChange(height)
                    }
                }
            }
            .onDisappear { onMeasuredHeightChange(0) }
        }
    }
}
