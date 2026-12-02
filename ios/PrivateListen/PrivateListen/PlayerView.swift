import SwiftUI
import UIKit

struct PlayerView: View {
    private let routeEpisode: Episode
    private let opensPaused: Bool
    private let player: PlayerModel
    private let onPlayedEpisodeExit: () -> Void
    private let picksDismissStore = ListenPicksDismissStore()

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var extracts: ExtractStore
    @EnvironmentObject private var listenNotes: ListenNoteStore

    @State private var selectedTab: EpisodeContentTab = .captions
    @State private var manualChromeExpanded = false
    @State private var isKeyboardVisible = false
    @State private var reading: PlayerReading?
    @State private var isEditingListenNote = false
    @State private var pendingSentenceQuote: EpisodeSentenceQuoteDraft?
    @State private var sentenceSheet: EpisodeSentenceTarget?
    @State private var sentenceSheetSourceLine: PlayerReading.Line?
    @State private var tapGuard = EpisodeSentenceTapGuard()
    @State private var pickRefusalMessage: String?
    @State private var picksDismissed = false
    @State private var returnAnchor: EpisodeSeekReturnAnchor?
    @State private var returnAnchorOfferedAt: Date?
    @State private var returnAnchorExpiryTask: Task<Void, Never>?
    @State private var searchQuery = ""
    @State private var isListScrolling = false
    @State private var followState = SegmentScrollFollowState()
    @State private var scrollToNoteToken = 0
    @State private var scrollToNodeID: String?
    @State private var scrollToParagraphIndex: Int?
    @State private var openVerifyTask: Task<Void, Never>?
    @State private var viewActive = false
    @State private var showMarkFinishedConfirm = false
    @State private var isMarkingFinished = false
    @State private var markFinishedError: String?

    init(episode: Episode, player: PlayerModel, opensPaused: Bool = false,
         onPlayedEpisodeExit: @escaping () -> Void = {}) {
        self.player = player
        self.onPlayedEpisodeExit = onPlayedEpisodeExit
        routeEpisode = episode
        self.opensPaused = opensPaused
    }

    private var episode: Episode {
        library.episodes.first {
            $0.id == routeEpisode.id && ($0.mediaKey == routeEpisode.mediaKey
                || $0.unavailableReason != nil || routeEpisode.unavailableReason != nil)
        } ?? routeEpisode
    }

    private var isPassiveOpen: Bool { opensPaused || episode.pendingTranscript != nil }

    /// 第一期常驻「字幕」与「导读」：当前声间数据模型没有与导读摘要独立的精读长文，
    /// 围段追问也未落地，因此精读与问答页签均不露出。
    private var visibleTabs: [EpisodeContentTab] {
        EpisodeTabPolicy.visibleTabs(
            hasIndependentDeepRead: false,
            hasSegmentQA: false
        )
    }

    private var isChromeExpanded: Bool {
        EpisodePlayerChromePolicy.isExpanded(
            tab: selectedTab,
            manuallyExpanded: manualChromeExpanded,
            isKeyboardVisible: isKeyboardVisible
        )
    }

    private struct ReadingSource: Equatable {
        var episode: Episode
        var files: Set<String>?
        var unavailable: Episode.UnavailableReason?
    }

    var body: some View {
        VStack(spacing: 0) {
            EpisodePlayerChromeView(
                episode: episode,
                player: player,
                reading: reading,
                visibleTabs: visibleTabs,
                selectedTab: $selectedTab,
                isExpanded: isChromeExpanded,
                canManuallyCollapse: selectedTab != .captions && manualChromeExpanded && !isKeyboardVisible,
                isFinished: library.isFinished(episode),
                isKeyboardVisible: isKeyboardVisible,
                isMarkingFinished: isMarkingFinished,
                markFinishedError: markFinishedError,
                onToggleManualExpand: {
                    if isKeyboardVisible {
                        dismissKeyboard()
                    }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        manualChromeExpanded.toggle()
                    }
                },
                onRequestMarkFinished: {
                    guard !isMarkingFinished, !library.isFinished(episode) else { return }
                    markFinishedError = nil
                    showMarkFinishedConfirm = true
                },
                onJumpNode: { node, reading in
                    jumpNode(node, in: reading, ignoreScrollLock: true)
                },
                onOpenNodeSheet: { node, reading in
                    openNodeSentenceSheet(node, in: reading, fromLongPress: true)
                },
                onRetry: {
                    library.reload()
                    openEpisode(force: true)
                }
            )
            .zIndex(1)

            // 用 ZStack 保活字幕页，确保从导读切回字幕时保留原滚动位置与跟随状态。
            ZStack {
                EpisodeCaptionsPane(
                    episode: episode,
                    player: player,
                    reading: reading,
                    isVisible: selectedTab == .captions,
                    isFinished: library.isFinished(episode),
                    recordsOnOpen: !isPassiveOpen && episode.unavailableReason == nil,
                    picksDismissed: picksDismissed,
                    pickRefusalMessage: pickRefusalMessage,
                    returnAnchor: returnAnchor,
                    searchQuery: $searchQuery,
                    isListScrolling: $isListScrolling,
                    followState: $followState,
                    isEditingListenNote: $isEditingListenNote,
                    pendingSentenceQuote: $pendingSentenceQuote,
                    scrollToNoteToken: scrollToNoteToken,
                    scrollToNodeID: $scrollToNodeID,
                    scrollToParagraphIndex: $scrollToParagraphIndex,
                    onJumpNode: { node, reading in
                        jumpNode(node, in: reading, ignoreScrollLock: false)
                    },
                    onJumpLine: { line, reading in
                        jumpLine(line, in: reading, ignoreScrollLock: false)
                    },
                    onJumpPick: jumpToPick,
                    onDismissPicks: dismissPicks,
                    onJumpSeconds: jumpToSeconds,
                    onReturnBack: jumpReturnBack,
                    onDismissReturnBack: { updateReturnAnchor(nil) },
                    onOpenNodeSheet: openNodeSentenceSheet,
                    onOpenLineSheet: openLineSentenceSheet,
                    onSelectSearchHit: handleSearchHit,
                    onScrollToListenNote: {
                        requestScrollToListenNote(dismissSearchKeyboard: true)
                    }
                )
                .opacity(selectedTab == .captions ? 1 : 0)
                .allowsHitTesting(selectedTab == .captions)
                .accessibilityHidden(selectedTab != .captions)

                EpisodeGuidePane(
                    episode: episode,
                    extracts: extracts,
                    onJumpViewpoint: { viewpoint in
                        guard let seconds = viewpoint.tStart else { return }
                        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: true)
                    }
                )
                .opacity(selectedTab == .guide ? 1 : 0)
                .allowsHitTesting(selectedTab == .guide)
                .accessibilityHidden(selectedTab != .guide)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: selectedTab) { _, newTab in
            manualChromeExpanded = false
            if newTab != .captions {
                isEditingListenNote = false
            }
        }
        .onChange(of: episode.mediaKey) { _, newKey in
            picksDismissed = picksDismissStore.isDismissed(mediaKey: newKey)
            pickRefusalMessage = nil
            updateReturnAnchor(nil)
            searchQuery = ""
            pendingSentenceQuote = nil
            sentenceSheet = nil
            sentenceSheetSourceLine = nil
            tapGuard.clear()
            followState.resetForNewEpisode()
            manualChromeExpanded = false
            selectedTab = EpisodeTabPolicy.defaultTab(visibleTabs: visibleTabs)
            showMarkFinishedConfirm = false
            isMarkingFinished = false
            markFinishedError = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isKeyboardVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            pruneExpiredReturnAnchorIfNeeded()
        }
        .navigationTitle("正在播放")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if episode.pendingTranscript == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        extracts.toggleStar(episode: episode)
                    } label: {
                        Image(systemName: extracts.isStarred(episode.id) ? "star.fill" : "star")
                    }
                    .accessibilityLabel(extracts.isStarred(episode.id) ? "取消星标" : "星标并深抽")
                }
            }
        }
        .onAppear {
            viewActive = true
            player.fullPlayerOpen = true
            picksDismissed = picksDismissStore.isDismissed(mediaKey: episode.mediaKey)
            selectedTab = EpisodeTabPolicy.normalizedSelection(selectedTab, visibleTabs: visibleTabs)
            pruneExpiredReturnAnchorIfNeeded()
            if !isPassiveOpen && episode.unavailableReason == nil {
                // A regular open clears a swipe-dismiss without writing ListenMark.
                library.acknowledgeContinue(episode)
            }
            openEpisode()
            extracts.load(episode: episode)
        }
        .task(id: ReadingSource(episode: episode, files: episode.revisionFiles, unavailable: episode.unavailableReason)) {
            reading = nil
            let loaded = await PlayerReading.load(episode)
            if !Task.isCancelled { reading = loaded }
        }
        .onDisappear {
            viewActive = false
            openVerifyTask?.cancel()
            openVerifyTask = nil
            returnAnchorExpiryTask?.cancel()
            returnAnchorExpiryTask = nil
            if player.isCurrent(episode), player.checkpoint() { onPlayedEpisodeExit() }
            player.fullPlayerOpen = false
        }
        .sheet(item: $sentenceSheet) { target in
            EpisodeSentenceSheetView(
                target: target,
                canWriteListenNote: !listenNotes.isReadOnly,
                onPlayFromHere: { seconds in
                    if target.sentenceID.hasPrefix("paragraph-") {
                        guard let reading,
                              canSeekLines(in: reading),
                              let lineSeconds = sentenceSheetSourceLine?.seekSeconds else {
                            return
                        }
                        performPolicySeek(to: lineSeconds, intent: .explicitPlayFromHere, ignoreScrollLock: true)
                    } else {
                        performPolicySeek(to: seconds, intent: .explicitPlayFromHere, ignoreScrollLock: true)
                    }
                },
                onStartNote: { selected in
                    pendingSentenceQuote = EpisodeSentenceQuoteDraft(
                        timeLabel: selected.timeSeconds.map { listenClock($0) },
                        quoteText: selected.text
                    )
                    selectedTab = .captions
                    requestScrollToListenNote(dismissSearchKeyboard: false)
                },
                onClose: {
                    sentenceSheet = nil
                    sentenceSheetSourceLine = nil
                }
            )
        }
        .confirmationDialog(
            EpisodeMarkFinishedPolicy.dialogTitle,
            isPresented: $showMarkFinishedConfirm,
            titleVisibility: .visible
        ) {
            Button(EpisodeMarkFinishedPolicy.actionTitle) {
                confirmMarkFinished()
            }
            Button(EpisodeMarkFinishedPolicy.cancelTitle, role: .cancel) {}
        } message: {
            Text(EpisodeMarkFinishedPolicy.confirmationMessage(episodeTitle: episode.title))
        }
    }

    @MainActor
    private func confirmMarkFinished() {
        guard !isMarkingFinished else { return }
        isMarkingFinished = true
        markFinishedError = nil
        let saved = library.markFinished(episode)
        guard saved else {
            markFinishedError = EpisodeMarkFinishedPolicy.saveFailedMessage
            isMarkingFinished = false
            return
        }
        if player.isCurrent(episode) {
            // 先作废当前播客进度门禁，再同步 pause()，避免 pause() 内的 checkpoint()
            // 在已标完的记录上写入 replaySeconds。
            player.resetPodcastProgress(for: episode)
            if player.isPlaying {
                player.pause()
            }
        }
        markFinishedError = nil
        isMarkingFinished = false
    }

    // MARK: - 跳转与防出声执行（全部委托 EpisodeSeekPolicy）

    private func performPolicySeek(
        to targetSeconds: Double,
        intent: EpisodeSeekIntent,
        ignoreScrollLock: Bool
    ) {
        guard episode.unavailableReason == nil,
              episode.isPlayableNow,
              player.isCurrent(episode) else { return }

        let blocked = intent == .tapJump
            && tapGuard.shouldSuppressTap(sheetPresented: sentenceSheet != nil)
        let decision = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: player.isCurrent(episode),
                isPlayerPlaying: player.isPlaying,
                isScrollDeceleratingOrDragging: ignoreScrollLock ? false : isListScrolling,
                isInteractionBlocked: blocked,
                currentSeconds: player.current,
                targetSeconds: targetSeconds,
                intent: intent
            )
        )

        switch decision.action {
        case .ignore:
            return
        case .seekOnly(let target):
            updateReturnAnchor(decision.returnAnchor)
            player.seek(
                to: target,
                autoplay: false,
                waitForPlaybackAdvance: true,
                keepTransportRunning: false
            )
        case .seekAndPlay(let target):
            updateReturnAnchor(decision.returnAnchor)
            let keepRunning = intent != .explicitPlayFromHere && player.isPlaying
            player.seek(
                to: target,
                autoplay: true,
                waitForPlaybackAdvance: true,
                keepTransportRunning: keepRunning
            )
        }
    }

    private func jumpToPick(_ pick: ListenPick, in reading: PlayerReading) {
        guard !tapGuard.shouldSuppressTap(sheetPresented: sentenceSheet != nil) else { return }
        guard episode.unavailableReason == nil,
              episode.pendingTranscript == nil,
              episode.isPlayableNow,
              player.isCurrent(episode),
              let audio = reading.audio,
              audio.isCurrent,
              audio.url == episode.audioURL,
              let packet = reading.packet,
              PointListening.refusal(
                  row: pick.node,
                  index: reading.index,
                  packet: packet,
                  episodeID: episode.id,
                  audioHash: audio.sha256,
                  duration: audio.duration
              ) == nil else {
            pickRefusalMessage = "成片已变化，无法跳到该精选"
            return
        }
        pickRefusalMessage = nil
        performPolicySeek(to: pick.tStart, intent: .tapJump, ignoreScrollLock: false)
    }

    private func canSeekEpisodeRuntime(in reading: PlayerReading) -> Bool {
        guard let audio = reading.audio else { return false }
        return EpisodeSeekRuntimePolicy.canSeekEpisodeRuntime(
            isUnavailable: episode.unavailableReason != nil,
            isPendingTranscript: episode.pendingTranscript != nil,
            isPlayableNow: episode.isPlayableNow,
            audioURL: audio.url,
            episodeAudioURL: episode.audioURL,
            isAudioCurrent: audio.isCurrent
        )
    }

    private func canSeekLines(in reading: PlayerReading) -> Bool {
        !reading.lines.isEmpty && reading.hasSeekableTranscript && canSeekEpisodeRuntime(in: reading)
    }

    private func jumpNode(_ node: ListenViewpoint, in reading: PlayerReading, ignoreScrollLock: Bool) {
        guard player.isCurrent(episode),
              canSeekEpisodeRuntime(in: reading),
              let seconds = node.tStart else { return }
        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: ignoreScrollLock)
    }

    private func jumpLine(_ line: PlayerReading.Line, in reading: PlayerReading, ignoreScrollLock: Bool) {
        guard !tapGuard.shouldSuppressTap(sheetPresented: sentenceSheet != nil) else { return }
        guard player.isCurrent(episode),
              canSeekLines(in: reading),
              let seconds = line.seekSeconds else { return }
        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: ignoreScrollLock)
    }

    private func jumpToSeconds(_ seconds: Double) {
        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: false)
    }

    private func jumpReturnBack() {
        guard let anchor = EpisodeSeekPolicy.activeReturnAnchor(
            returnAnchor,
            offeredAt: returnAnchorOfferedAt
        ) else {
            updateReturnAnchor(nil)
            return
        }
        performPolicySeek(to: anchor.previousSeconds, intent: .returnBack, ignoreScrollLock: true)
    }

    private func updateReturnAnchor(_ anchor: EpisodeSeekReturnAnchor?) {
        returnAnchorExpiryTask?.cancel()
        returnAnchorExpiryTask = nil
        guard let anchor else {
            returnAnchor = nil
            returnAnchorOfferedAt = nil
            return
        }
        let offeredAt = Date()
        returnAnchor = anchor
        returnAnchorOfferedAt = offeredAt
        scheduleReturnAnchorExpiry(offeredAt: offeredAt)
    }

    private func scheduleReturnAnchorExpiry(offeredAt: Date) {
        returnAnchorExpiryTask?.cancel()
        let timeout = EpisodeSeekPolicy.returnBackTimeoutSeconds
        let remaining = max(0, timeout - Date().timeIntervalSince(offeredAt))
        let delayNs = UInt64((remaining * 1_000_000_000).rounded())
        returnAnchorExpiryTask = Task { @MainActor in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled else { return }
            pruneExpiredReturnAnchorIfNeeded()
        }
    }

    private func pruneExpiredReturnAnchorIfNeeded() {
        guard returnAnchor != nil else { return }
        if EpisodeSeekPolicy.activeReturnAnchor(
            returnAnchor,
            offeredAt: returnAnchorOfferedAt
        ) == nil {
            updateReturnAnchor(nil)
        } else if returnAnchorExpiryTask == nil, let offeredAt = returnAnchorOfferedAt {
            scheduleReturnAnchorExpiry(offeredAt: offeredAt)
        }
    }

    private func requestScrollToListenNote(dismissSearchKeyboard: Bool) {
        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        if dismissSearchKeyboard {
            dismissKeyboard()
        }
        followState.userDidScroll()
        scrollToNoteToken += 1
    }

    private func dismissPicks() {
        picksDismissStore.dismiss(mediaKey: episode.mediaKey)
        picksDismissed = true
    }

    private func handleSearchHit(_ hit: EpisodeSearchHit) {
        switch hit.kind {
        case .node(let node):
            guard let reading, hit.canSeek, node.tStart != nil else { return }
            jumpNode(node, in: reading, ignoreScrollLock: false)
            dismissKeyboard()
            searchQuery = ""
            scrollToNodeID = node.id
        case .line(let index, let line):
            if hit.canSeek, let reading {
                jumpLine(line, in: reading, ignoreScrollLock: false)
            }
            dismissKeyboard()
            searchQuery = ""
            scrollToParagraphIndex = index
        }
    }

    // MARK: - 统一句级底栏入口

    private func openNodeSentenceSheet(_ node: ListenViewpoint, in reading: PlayerReading, fromLongPress: Bool) {
        if fromLongPress {
            tapGuard.recordLongPress()
        }
        sentenceSheetSourceLine = nil
        let canPlay = canSeekEpisodeRuntime(in: reading) && node.tStart != nil
        sentenceSheet = EpisodeSentenceTarget(
            sentenceID: node.id,
            text: node.viewpointText,
            timeSeconds: node.tStart,
            originalText: reading.originalText(for: node),
            canPlayFromHere: canPlay
        )
    }

    private func openLineSentenceSheet(index: Int, line: PlayerReading.Line, in reading: PlayerReading) {
        tapGuard.recordLongPress()
        let validSeconds = canSeekLines(in: reading) ? line.seekSeconds : nil
        sentenceSheetSourceLine = (validSeconds != nil) ? line : nil
        sentenceSheet = EpisodeSentenceTarget(
            sentenceID: "paragraph-\(index)",
            text: line.displayText,
            timeSeconds: validSeconds,
            originalText: line.originalText,
            canPlayFromHere: validSeconds != nil
        )
    }

    private func openEpisode(force: Bool = false) {
        openVerifyTask?.cancel()
        openVerifyTask = nil
        let current = episode
        if current.unavailableReason != nil || library.isEpisodeVerified(current) {
            player.open(
                current,
                resumeAt: library.resumeSeconds(for: current),
                force: force,
                autoplay: !library.isFinished(episode) && !isPassiveOpen
            )
            return
        }
        openVerifyTask = Task { @MainActor in
            let verified = await library.verifyEpisodeNow(current)
            guard !Task.isCancelled, viewActive else { return }
            player.open(
                verified,
                resumeAt: library.resumeSeconds(for: verified),
                force: force || verified.unavailableReason != nil,
                autoplay: !library.isFinished(verified) && !isPassiveOpen
            )
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

// MARK: - 字幕页（搜索 + 先听这几段 + 分段与译稿 + 听中笔记与听后感）

private struct EpisodeCaptionsPane: View {
    let episode: Episode
    @ObservedObject var player: PlayerModel
    let reading: PlayerReading?
    let isVisible: Bool
    let isFinished: Bool
    let recordsOnOpen: Bool
    let picksDismissed: Bool
    let pickRefusalMessage: String?
    let returnAnchor: EpisodeSeekReturnAnchor?
    @Binding var searchQuery: String
    @Binding var isListScrolling: Bool
    @Binding var followState: SegmentScrollFollowState
    @Binding var isEditingListenNote: Bool
    @Binding var pendingSentenceQuote: EpisodeSentenceQuoteDraft?
    let scrollToNoteToken: Int
    @Binding var scrollToNodeID: String?
    @Binding var scrollToParagraphIndex: Int?
    let onJumpNode: (ListenViewpoint, PlayerReading) -> Void
    let onJumpLine: (PlayerReading.Line, PlayerReading) -> Void
    let onJumpPick: (ListenPick, PlayerReading) -> Void
    let onDismissPicks: () -> Void
    let onJumpSeconds: (Double) -> Void
    let onReturnBack: () -> Void
    let onDismissReturnBack: () -> Void
    let onOpenNodeSheet: (ListenViewpoint, PlayerReading, Bool) -> Void
    let onOpenLineSheet: (Int, PlayerReading.Line, PlayerReading) -> Void
    let onSelectSearchHit: (EpisodeSearchHit) -> Void
    let onScrollToListenNote: () -> Void

    @State private var noteScrollSettleTask: Task<Void, Never>?

    private var activeNodeID: String? {
        guard let reading, let audio = reading.audio else { return nil }
        return SegmentPlaybackTracker.activeNodeID(
            at: player.current,
            in: reading.nodes,
            duration: audio.duration,
            isCurrentEpisode: player.isCurrent(episode),
            isAudioCurrent: audio.isCurrent,
            isPendingTranscript: episode.pendingTranscript != nil,
            isUnavailable: episode.unavailableReason != nil
        )
    }

    private var isSearching: Bool {
        !EpisodeTranscriptSearch.normalizedQuery(searchQuery).isEmpty
    }

    private var showsSearchBar: Bool {
        guard episode.pendingTranscript == nil || episode.unavailableReason != nil,
              let reading else { return false }
        return !reading.nodes.isEmpty || !reading.lines.isEmpty
    }

    private var canSeekEpisodeRuntime: Bool {
        guard let reading, let audio = reading.audio else { return false }
        return EpisodeSeekRuntimePolicy.canSeekEpisodeRuntime(
            isUnavailable: episode.unavailableReason != nil,
            isPendingTranscript: episode.pendingTranscript != nil,
            isPlayableNow: episode.isPlayableNow,
            audioURL: audio.url,
            episodeAudioURL: episode.audioURL,
            isAudioCurrent: audio.isCurrent
        )
    }

    private var canSeekNodes: Bool {
        guard let reading else { return false }
        return !reading.nodes.isEmpty && canSeekEpisodeRuntime
    }

    private var canSeekLines: Bool {
        guard let reading else { return false }
        return !reading.lines.isEmpty && reading.hasSeekableTranscript && canSeekEpisodeRuntime
    }

    private var searchHits: [EpisodeSearchHit] {
        guard let reading, isSearching else { return [] }
        return EpisodeTranscriptSearch.search(
            query: searchQuery,
            nodes: reading.nodes,
            lines: reading.lines,
            canSeekNodes: canSeekNodes,
            canSeekLines: canSeekLines
        )
    }

    private var showsPicksCard: Bool {
        ListenPicksCardPolicy.shouldShow(
            picks: reading?.picks ?? [],
            isDismissed: picksDismissed,
            isUnavailable: episode.unavailableReason != nil,
            isPendingTranscript: episode.pendingTranscript != nil
        )
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let reference = episode.pendingTranscript, episode.unavailableReason == nil {
                        PendingTranscriptSection(
                            episodeID: episode.id,
                            audioURL: episode.audioURL,
                            reference: reference
                        )
                    } else if let reading {
                        if isSearching {
                            searchResultsSection(reading: reading)
                        } else {
                            if showsPicksCard {
                                listenPicksCard(reading: reading)
                            }
                            captionsBody(reading: reading)
                        }
                    } else {
                        ProgressView("正在读取节目包")
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    }

                    if !isSearching {
                        Divider()
                        ListenAlongSection(
                            episode: episode,
                            player: player,
                            reading: reading,
                            onJumpToSeconds: onJumpSeconds
                        ) {
                            withAnimation {
                                scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                            }
                        }
                        Divider()
                        ListenNoteSection(
                            episodeId: episode.id,
                            isFinished: isFinished,
                            recordsOnOpen: recordsOnOpen,
                            isEditing: $isEditingListenNote,
                            pendingSentenceQuote: $pendingSentenceQuote
                        )
                        .id(ListenNoteSection.editorScrollID)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if showsSearchBar {
                    VStack(spacing: 0) {
                        searchBar
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        Divider()
                    }
                    .background(.regularMaterial)
                }
            }
            .modifier(CaptionScrollMonitor(
                isScrolling: $isListScrolling,
                onUserScroll: {
                    noteScrollSettleTask?.cancel()
                    noteScrollSettleTask = nil
                    followState.userDidScroll()
                }
            ))
            .onDisappear {
                noteScrollSettleTask?.cancel()
                noteScrollSettleTask = nil
            }
            .onChange(of: activeNodeID) { _, newID in
                guard isVisible, !isSearching,
                      followState.shouldAutoScroll(to: newID),
                      let newID else { return }
                withAnimation {
                    scroll.scrollTo(newID, anchor: .center)
                }
                followState.markAutoScrolled(newID)
            }
            .onChange(of: scrollToNoteToken) { _, _ in
                noteScrollSettleTask?.cancel()
                DispatchQueue.main.async {
                    guard isVisible, !isSearching else { return }
                    withAnimation {
                        scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                    }
                }
                noteScrollSettleTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled, isVisible, !isSearching, !isListScrolling, !isEditingListenNote else { return }
                    withAnimation {
                        scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                    }
                    noteScrollSettleTask = nil
                }
            }
            .onChange(of: scrollToNodeID) { _, targetID in
                guard let targetID else { return }
                scrollToNodeID = nil
                DispatchQueue.main.async {
                    withAnimation {
                        scroll.scrollTo(targetID, anchor: .center)
                    }
                }
            }
            .onChange(of: scrollToParagraphIndex) { _, index in
                guard let index else { return }
                scrollToParagraphIndex = nil
                DispatchQueue.main.async {
                    withAnimation {
                        scroll.scrollTo("paragraph-\(index)", anchor: .center)
                    }
                }
            }
            .onChange(of: isEditingListenNote) { _, isEditing in
                guard isEditing else { return }
                scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                guard isVisible, isEditingListenNote || pendingSentenceQuote != nil else { return }
                withAnimation {
                    scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                }
            }
            .safeAreaInset(edge: .bottom) {
                floatingReturnBar(scroll: scroll)
            }
        }
    }

    // MARK: - 本集搜词

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("在本集字幕中搜词", text: $searchQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.search)
                    .accessibilityIdentifier("player.captions.search")
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜词")
                    .accessibilityIdentifier("player.captions.search.clear")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .frame(maxWidth: .infinity)

            Button(action: onScrollToListenNote) {
                Text("听后感")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("跳到听后感")
            .accessibilityIdentifier("player.captions.scrollToListenNote")
        }
    }

    private func searchResultsSection(reading: PlayerReading) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(searchHits.isEmpty ? "没有找到匹配句子" : "找到 \(searchHits.count) 处匹配")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("player.captions.search.count")

            if searchHits.isEmpty {
                Text("本集字幕中未找到「\(EpisodeTranscriptSearch.normalizedQuery(searchQuery))」。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("player.captions.search.empty")
            } else {
                ForEach(searchHits) { hit in
                    Button {
                        onSelectSearchHit(hit)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if let seconds = hit.timeSeconds, hit.canSeek {
                                    Text(listenClock(seconds))
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                } else {
                                    Text("译稿")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            Text(hit.text)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            if let secondary = hit.secondaryText {
                                Text(secondary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                            switch hit.kind {
                            case .node(let node):
                                onOpenNodeSheet(node, reading, true)
                            case .line(let index, let line):
                                onOpenLineSheet(index, line, reading)
                            }
                        }
                    )
                    .accessibilityIdentifier("player.captions.search.hit.\(hit.id)")
                }
            }
        }
    }

    // MARK: - 「先听这几段」可撤掉卡片

    private func listenPicksCard(reading: PlayerReading) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text("先听这几段")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Button(action: onDismissPicks) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤掉先听这几段")
                .accessibilityIdentifier("player.picks.dismiss")
            }

            ForEach(reading.picks) { pick in
                Button {
                    onJumpPick(pick, reading)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pick.node.viewpointText)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text("起点 \(listenClock(pick.tStart)) · \(pick.anchorSpanLabel) · \(pick.reason)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        onOpenNodeSheet(pick.node, reading, true)
                    }
                )
                .accessibilityLabel("\(listenClock(pick.tStart))，\(pick.anchorSpanLabel)，\(pick.reason)，\(pick.node.viewpointText)")
                .accessibilityIdentifier("player.picks.item.\(pick.id)")
            }

            if let pickRefusalMessage {
                Text(pickRefusalMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("player.picks.refusal")
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.picks.card")
    }

    // MARK: - 字幕分段与中文译稿正文

    @ViewBuilder
    private func captionsBody(reading: PlayerReading) -> some View {
        let hasNodes = !reading.nodes.isEmpty
        let hasLines = !reading.lines.isEmpty
        let nodesSeekable = canSeekNodes
        let linesSeekable = canSeekLines

        if let hintText = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: hasNodes,
            canSeekNodes: nodesSeekable,
            hasLines: hasLines,
            canSeekLines: linesSeekable,
            hasSeekableTranscript: reading.hasSeekableTranscript
        ) {
            Text(hintText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("player.reading.originalHint")
        }

        if hasNodes {
            Text("分段")
                .font(.headline)
            ForEach(reading.nodes) { node in
                let isActive = node.id == activeNodeID
                HStack(alignment: .top, spacing: 6) {
                    if nodesSeekable {
                        Button {
                            onJumpNode(node, reading)
                        } label: {
                            nodeRowLabel(node: node, isActive: isActive)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                onOpenNodeSheet(node, reading, true)
                            }
                        )
                        .accessibilityIdentifier("player.reading.node.\(node.id)")
                        .accessibilityValue(isActive ? "当前段" : "")
                        .accessibilityHint("轻点跳转，长按打开句级底栏")

                        if isActive {
                            Button {
                                onOpenNodeSheet(node, reading, false)
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("本句操作")
                            .accessibilityIdentifier("player.sentence.more.\(node.id)")
                        }
                    } else {
                        nodeRowLabel(node: node, isActive: isActive)
                            .onLongPressGesture(minimumDuration: 0.45) {
                                onOpenNodeSheet(node, reading, true)
                            }
                            .accessibilityIdentifier("player.reading.node.\(node.id)")
                            .accessibilityValue(isActive ? "当前段" : "")
                            .accessibilityHint("长按打开句级底栏")
                    }
                }
                .background(
                    isActive ? Color.accentColor.opacity(0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .id(node.id)
                .onAppear { followState.nodeAppeared(node.id) }
                .onDisappear { followState.nodeDisappeared(node.id) }
            }
        }

        if hasLines {
            Text("中文译稿")
                .font(.headline)
            ForEach(Array(reading.lines.enumerated()), id: \.offset) { index, line in
                if linesSeekable, let seconds = line.seekSeconds {
                    Button {
                        onJumpLine(line, reading)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(listenClock(seconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(line.displayText)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                            onOpenLineSheet(index, line, reading)
                        }
                    )
                    .id("paragraph-\(index)")
                    .accessibilityIdentifier("player.reading.paragraph.\(index)")
                    .accessibilityHint("轻点跳转，长按打开句级底栏")
                } else {
                    Text(line.displayText)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onLongPressGesture(minimumDuration: 0.45) {
                            onOpenLineSheet(index, line, reading)
                        }
                        .id("paragraph-\(index)")
                        .accessibilityIdentifier("player.reading.paragraph.\(index)")
                        .accessibilityHint("长按打开句级底栏")
                }
            }
        } else if !hasNodes {
            Text("本集暂无字幕或译稿。")
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                .accessibilityIdentifier("player.reading.empty")
        }
    }

    private func nodeRowLabel(node: ListenViewpoint, isActive: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(isActive ? Color.accentColor : Color.clear)
                .frame(width: 3, height: 16)
            Text(listenClock(node.tStart ?? 0))
                .font(.caption.monospacedDigit())
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            Text(node.viewpointText)
                .font(.body)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.leading, 8)
        .padding(.trailing, isActive ? 2 : 8)
        .contentShape(Rectangle())
    }

    // MARK: - 底部浮条（回到刚才 / 回到当前）

    @ViewBuilder
    private func floatingReturnBar(scroll: ScrollViewProxy) -> some View {
        let showBackToCurrent = !isSearching
            && followState.showsBackToCurrentButton(activeID: activeNodeID)
            && activeNodeID != nil
        if returnAnchor != nil || showBackToCurrent {
            HStack(spacing: 10) {
                if let anchor = returnAnchor {
                    HStack(spacing: 4) {
                        Button(action: onReturnBack) {
                            Label("回到刚才 \(listenClock(anchor.previousSeconds))", systemImage: "arrow.uturn.left")
                                .font(.subheadline.weight(.medium))
                                .padding(.leading, 12)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("player.seek.returnBack")

                        Button(action: onDismissReturnBack) {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 26, height: 28)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭回到刚才")
                        .accessibilityIdentifier("player.seek.returnBack.dismiss")
                    }
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 2)
                }

                if showBackToCurrent, let activeID = activeNodeID {
                    Button {
                        followState.returnToCurrent()
                        withAnimation {
                            scroll.scrollTo(activeID, anchor: .center)
                        }
                        followState.markAutoScrolled(activeID)
                    } label: {
                        Label("回到当前", systemImage: "arrow.uturn.backward.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .shadow(radius: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("player.reading.backToCurrent")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }
}

// MARK: - 导读页（位于播放器下方，默认配合折叠播放器条）

private struct EpisodeGuidePane: View {
    let episode: Episode
    @ObservedObject var extracts: ExtractStore
    let onJumpViewpoint: (ListenViewpoint) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if episode.pendingTranscript != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本集导读尚未生成")
                            .font(.headline)
                        Text("待核听样暂不提供成片导读，可切回「字幕」查看待核稿。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIdentifier("player.guide.pending")
                } else {
                    if let packet = extracts.packet(for: episode.mediaKey),
                       !ExtractDisplay.isPlaceholderDeep(packet),
                       let summary = packet.summaryLine?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !summary.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("一句话导读")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(summary)
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityIdentifier("player.guide.summary")
                    }

                    ExtractDetailSection(
                        episode: episode,
                        extracts: extracts,
                        onJumpViewpoint: onJumpViewpoint
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.guide.pane")
    }
}

// MARK: - 列表拖动与惯性滑动监控（供第 1 条防惯性误触 + 第 5 条停跟随）

private struct CaptionScrollMonitor: ViewModifier {
    @Binding var isScrolling: Bool
    let onUserScroll: () -> Void

    @State private var settleTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, newPhase in
                switch newPhase {
                case .interacting:
                    isScrolling = true
                    onUserScroll()
                case .decelerating:
                    isScrolling = true
                default:
                    isScrolling = false
                }
            }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { _ in
                        settleTask?.cancel()
                        isScrolling = true
                        onUserScroll()
                    }
                    .onEnded { value in
                        let inertia = abs(value.predictedEndTranslation.height - value.translation.height)
                        let delayNs: UInt64 = inertia > 24 ? 450_000_000 : 120_000_000
                        settleTask?.cancel()
                        settleTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: delayNs)
                            if !Task.isCancelled {
                                isScrolling = false
                            }
                        }
                    }
            )
        }
    }
}
