import SwiftUI
import UIKit
import Combine

func runCancellableDetached<T: Sendable>(
    priority: TaskPriority, operation: @escaping @Sendable () async -> T
) async -> T {
    let worker = Task.detached(priority: priority, operation: operation)
    return await withTaskCancellationHandler {
        await worker.value
    } onCancel: {
        worker.cancel()
    }
}

struct ReadingAssetVersions: Equatable, Sendable {
    let audioVersion: PlayerReading.AssetVersion?
    let transcriptVersion: PlayerReading.AssetVersion?
    let indexVersion: PlayerReading.AssetVersion?
    let extractVersion: PlayerReading.AssetVersion?
    let extractLiveVersion: PlayerReading.AssetVersion?

    init(_ episode: Episode) {
        audioVersion = PlayerReading.audioVersion(for: episode)
        transcriptVersion = PlayerReading.transcriptVersion(for: episode)
        indexVersion = PlayerReading.assetVersion(PointListening.indexFileName, for: episode)
        extractVersion = PlayerReading.assetVersion("extract.json", for: episode)
        extractLiveVersion = PlayerReading.assetVersion("extract.live.json", for: episode)
    }
}

struct PlaybackAvailability: Equatable, Sendable {
    var isPlayable = false
    var isAudioCurrent = false
    var canSeekEpisodeRuntime: Bool { isPlayable && isAudioCurrent }
}

struct PlayerView: View {
    private let routeEpisode: Episode
    private let opensPaused: Bool
    private let player: PlayerModel
    private let onPlayedEpisodeExit: () -> Void
    private let picksDismissStore = ListenPicksDismissStore()

    @Environment(\.dismiss) private var dismiss
    private let library: LibraryStore
    @State private var currentEpisode: Episode
    @State private var isFinished: Bool
    @State private var hasVisitedGuide = false
    @EnvironmentObject private var extracts: ExtractStore
    @EnvironmentObject private var listenNotes: ListenNoteStore

    @State private var selectedTab: EpisodeContentTab = .captions
    @State private var manualChromeExpanded = false
    @State private var choosingSpeed = false
    @State private var isKeyboardVisible = false
    @State private var reading: PlayerReading?
    @State private var availability = PlaybackAvailability()
    @State private var readingVersions: ReadingAssetVersions?
    @State private var readingBindingValid = false
    @State private var openedAudioVersion: PlayerReading.AssetVersion?
    @State private var watchGeneration = 0
    @State private var availabilityGeneration = 0
    @State private var captionVisibility = CaptionVisibilityTracker()
    @State private var isEditingListenNote = false
    @State private var sentenceSheet: EpisodeSentenceTarget?
    @State private var sentenceSheetSourceLine: PlayerReading.Line?
    @State private var sentenceSheetSourceNode: ListenViewpoint?
    @State private var tapGuard = EpisodeSentenceTapGuard()
    @State private var pickRefusalMessage: String?
    @State private var picksDismissed = false
    @State private var seekNotice: (id: UUID, text: String)?
    @State private var returnAnchor: EpisodeSeekReturnAnchor?
    @State private var returnAnchorOfferedAt: Date?
    @State private var returnAnchorExpiryTask: Task<Void, Never>?
    @State private var search = EpisodeSearchStepperState()
    @State private var readingVersion = 0
    @State private var page = 0
    @State private var pageReady = false
    @ObservedObject private var draft: ListenNoteDraft
    private enum SeekSource { case jump, direct, search, scrub }
    @State private var scrollController = CaptionScrollFollowController()
    private var isListScrolling: Bool { scrollController.isListScrolling }
    private var followState: SegmentScrollFollowState {
        get { scrollController.state }
        nonmutating set { scrollController.replaceState(newValue) }
    }
    @State private var scrollToNoteToken = 0
    @State private var scrollToNodeID: String?
    @State private var scrollToParagraphIndex: Int?
    @State private var openVerifyTask: Task<Void, Never>?
    @State private var viewActive = false
    @State private var showMarkFinishedConfirm = false
    @State private var isMarkingFinished = false
    @State private var markFinishedError: String?
    @State private var showEpisodeActions = false
    @State private var showEpisodeInfo = false

    init(episode: Episode, player: PlayerModel, library: LibraryStore, opensPaused: Bool = false,
         onPlayedEpisodeExit: @escaping () -> Void = {}) {
        self.library = library
        let initial = Self.resolveRouteEpisode(episode, in: library.episodes)
        _currentEpisode = State(initialValue: initial)
        _isFinished = State(initialValue: library.isFinished(initial))
        self.player = player
        self.draft = player.noteDraft(for: episode.id)
        self.onPlayedEpisodeExit = onPlayedEpisodeExit
        routeEpisode = episode
        self.opensPaused = opensPaused
    }

    private var episode: Episode { currentEpisode }

    static func resolveRouteEpisode(_ routeEpisode: Episode, in episodes: [Episode]) -> Episode {
        episodes.first {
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
        var pending: PendingTranscriptReference?
        var originalVerified: Bool
        var packetStatus: PacketStatus?
        var downloading: Bool
        var refresh: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            EpisodePlayerChromeView(
                episode: episode,
                player: player,
                availability: availability,
                reading: reading,
                visibleTabs: visibleTabs,
                selectedTab: $selectedTab,
                isExpanded: isChromeExpanded,
                canManuallyCollapse: selectedTab != .captions && manualChromeExpanded && !isKeyboardVisible,
                isFinished: isFinished,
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
                    Task {
                        await library.reloadAsync()
                        openEpisode(force: true)
                    }
                },
                page: $page, pageReady: $pageReady, choosingSpeed: $choosingSpeed,
                onScrubSeek: { seconds in
                    performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: true, source: .scrub)
                }
            )
            .zIndex(1)

            // 第九十六关：ExtractStore.banner 旧只写入、无 View 读取；星标深抽失败（无译稿/缺密钥等）
            // 在播放页无反馈。展示既有 summaryLine，不新编文案。
            if let banner = extracts.banner?.text(for: episode.id) {
                Text(banner)
                    .font(.system(size: 13))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, WarmPaperLayout.pageMargin)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("player.extract.banner")
            }

            // 用 ZStack 保活字幕页，确保从导读切回字幕时保留原滚动位置与跟随状态。
            ZStack {
                EpisodeCaptionsPane(
                    episode: episode,
                    player: player,
                    reading: reading,
                    availability: availability,
                    captionVisibility: captionVisibility,
                    isVisible: selectedTab == .captions,
                    isFinished: isFinished,
                    recordsOnOpen: !isPassiveOpen && episode.unavailableReason == nil,
                    picksDismissed: picksDismissed,
                    pickRefusalMessage: pickRefusalMessage,
                    search: $search, readingVersion: readingVersion, pageReady: pageReady,
                    sheetPresented: sentenceSheet != nil, choosingSpeed: choosingSpeed,
                    draft: draft,
                    scrollController: scrollController,
                    isEditingListenNote: $isEditingListenNote,
                    pendingSentenceQuote: $draft.quote,
                    scrollToNoteToken: scrollToNoteToken,
                    scrollToNodeID: $scrollToNodeID,
                    scrollToParagraphIndex: $scrollToParagraphIndex,
                    onJumpNode: { node, reading in
                        jumpNode(node, in: reading, ignoreScrollLock: false, source: .direct)
                    },
                    onJumpLine: { line, reading in
                        jumpLine(line, in: reading, ignoreScrollLock: false, source: .direct)
                    },
                    onJumpPick: jumpToPick,
                    onDismissPicks: dismissPicks,
                    onJumpSeconds: jumpToSeconds,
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

                if hasVisitedGuide || selectedTab == .guide {
                    EpisodeGuidePane(
                        episode: episode,
                        extracts: extracts, readingVersions: readingVersions,
                        canJump: readingBindingValid && availability.canSeekEpisodeRuntime,
                        onJumpViewpoint: { viewpoint in
                            guard readingBindingValid, let seconds = viewpoint.tStart else { return }
                            performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: true)
                        }
                    )
                    .opacity(selectedTab == .guide ? 1 : 0)
                    .allowsHitTesting(selectedTab == .guide)
                    .accessibilityHidden(selectedTab != .guide)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if seekNotice != nil || returnAnchor != nil {
                    EpisodeSeekFeedbackBar(
                        episode: episode, player: player, availability: availability, notice: seekNotice?.text, returnAnchor: returnAnchor,
                        onReturnBack: jumpReturnBack, onDismissReturnBack: { updateReturnAnchor(nil) }
                    )
                }
            }
            .task(id: seekNotice?.id) {
                guard seekNotice != nil else { return }
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                seekNotice = nil
            }
        }
        .background(WarmPaperColor.bgPaper.ignoresSafeArea())
        .onReceive(library.$episodes) { episodes in
            let resolved = Self.resolveRouteEpisode(routeEpisode, in: episodes)
            if !currentEpisode.hasSamePlayerPresentationAndVerificationState(as: resolved) {
                currentEpisode = resolved
            }
            let finished = library.isFinished(resolved)
            if finished != isFinished { isFinished = finished }
        }
        .onReceive(library.$shelfStateRevision) { _ in
            let finished = library.isFinished(currentEpisode)
            if finished != isFinished { isFinished = finished }
        }
        .onChange(of: selectedTab) { _, newTab in
            if newTab == .guide { hasVisitedGuide = true }
            manualChromeExpanded = false
            if newTab != .captions {
                // 字幕页在 ZStack 中保活。让实际编辑器结束输入并触发失焦保存。
                dismissKeyboard()
            }
        }
        .onChange(of: isChromeExpanded) { _, expanded in
            if expanded, let error = player.errorText, seekNotice?.text == error {
                seekNotice = nil
            }
        }
        .onChange(of: episode) { old, new in
            if old.id != new.id { player.leaveDraft(for: old.id, store: listenNotes) }
            if old.mediaKey != new.mediaKey { hasVisitedGuide = false }
            let newKey = new.mediaKey
            watchGeneration += 1
            revokeReading()
            availability = PlaybackAvailability()
            readingVersions = nil
            reading = nil
            openEpisode()
            picksDismissed = picksDismissStore.isDismissed(mediaKey: newKey)
            pickRefusalMessage = nil
            seekNotice = nil
            updateReturnAnchor(nil)
            search.cancel()
            sentenceSheet = nil
            sentenceSheetSourceLine = nil
            tapGuard.clear()
            followState.resetForNewEpisode()
            captionVisibility.reset(forNewEpisode: true)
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
            availabilityGeneration += 1
        }
        .navigationBarBackButtonHidden(true)
        .navigationBarTitleDisplayMode(.inline)
        // Visual principal is custom (empty when expanded, show name when collapsed).
        // Keep the accessibility navigation title so existing UITests can still
        // find navigationBars["正在播放"] without bringing the old label back on screen.
        .navigationTitle("正在播放")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                }
                .accessibilityLabel("返回")
                .accessibilityIdentifier("player.back")
            }

            ToolbarItem(placement: .principal) {
                // Always occupy the principal slot. An empty principal lets the
                // accessibility navigationTitle "正在播放" paint back on screen.
                Group {
                    if !isChromeExpanded, let show = EpisodeDisplayFormatter.clean(title: episode.title, explicitShow: episode.show).show {
                        Text(show)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                            .lineLimit(1)
                    } else {
                        Text("​")
                            .accessibilityHidden(true)
                    }
                }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                if episode.pendingTranscript == nil && episode.allowsExtraction {
                    Button {
                        guard !episode.declaresChineseOriginal || library.isEpisodeVerified(episode) else { return }
                        extracts.toggleStar(episode: episode)
                    } label: {
                        let starred = extracts.isStarred(episode.id)
                        Image(systemName: starred ? "star.fill" : "star")
                            .foregroundStyle(starred ? WarmPaperColor.accentPrimary : WarmPaperColor.inkPrimary)
                    }
                    .accessibilityLabel(extracts.isStarred(episode.id) ? "取消星标" : "星标")
                }

                episodeMoreButton
            }
        }
        .alert(episode.isTextReading ? "本篇信息" : "本集信息", isPresented: $showEpisodeInfo) {
            Button("知道了", role: .cancel) {}
        } message: {
            let status = EpisodeContentStatus.resolve(episode: episode)
            let production = EpisodeTitleParser.separateProductionCode(episode.title).code
            Text("\(episode.listenerTitle)\n\n")
                + Text("\(episode.dateLabel) · \(status.primaryLabel) · \(status.detailLabel)")
                + Text(production.map { "\n\n制作编号　\($0)" } ?? "")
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
        }
        .task(id: ReadingSource(episode: episode, files: episode.revisionFiles, unavailable: episode.unavailableReason,
                                pending: episode.pendingTranscript, originalVerified: episode.originalVerified, packetStatus: extracts.packet(for: episode.mediaKey)?.status,
                                downloading: episode.downloading, refresh: availabilityGeneration)) {
            await watchReading(for: episode)
        }
        .onDisappear {
            page += 1
            pageReady = false
            followState.resetForNewEpisode()
            captionVisibility.reset(forNewEpisode: true)
            player.leaveDraft(for: episode.id, store: listenNotes)
            viewActive = false
            watchGeneration += 1
            seekNotice = nil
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
                canPlayFromHere: readingBindingValid && episode.unavailableReason == nil
                    && availability.isPlayable
                    && player.errorText == nil
                    && player.isCurrent(episode),
                // 第一百二十二关：仅 player.isCurrent(episode) 时采信 player.errorText；
                // 避免在播放器还没切到本集时，把上一集错误（甚至「请点「重新读取」」）念进本集句级底栏。
                playFromHereBlockedReason: episode.unavailableReasonLabel
                    ?? (player.isCurrent(episode) ? player.errorText : nil),
                onPlayFromHere: { _ in
                    guard readingBindingValid else { return }
                    if let node = sentenceSheetSourceNode {
                        guard let reading, reading.nodes.contains(node),
                              let seconds = node.tStart, canJumpPoint(node, in: reading) else { return }
                        performPolicySeek(to: seconds, intent: .explicitPlayFromHere, ignoreScrollLock: true)
                    } else {
                        guard let reading,
                              canSeekLines(in: reading),
                              let lineSeconds = sentenceSheetSourceLine?.seekSeconds else {
                            return
                        }
                        performPolicySeek(to: lineSeconds, intent: .explicitPlayFromHere, ignoreScrollLock: true)
                    }
                },
                onStartNote: { selected in
                    draft.quote = draft.quote ?? EpisodeSentenceQuoteDraft(
                        timeLabel: selected.timeSeconds.map { listenClock($0) },
                        quoteText: selected.text
                    )
                    selectedTab = .captions
                    requestScrollToListenNote(dismissSearchKeyboard: false)
                },
                onClose: {
                    sentenceSheet = nil
                    sentenceSheetSourceLine = nil
                    sentenceSheetSourceNode = nil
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
            Text(EpisodeMarkFinishedPolicy.confirmationMessage(episodeTitle: episode.listenerTitle))
        }
    }

    private var episodeMoreButton: some View {
        Button {
            showEpisodeActions = true
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(WarmPaperColor.inkPrimary)
        }
        .accessibilityLabel(episode.isTextReading ? "本篇更多" : "本集更多")
        .popover(isPresented: $showEpisodeActions, arrowEdge: .top) {
            EpisodeActions(
                episode: episode, player: player, availability: availability,
                onInfo: { showEpisodeInfo = true },
                onReplay: {
                    performPolicySeek(to: 0, intent: .explicitPlayFromHere, ignoreScrollLock: true)
                }
            )
            .presentationCompactAdaptation(.popover)
            .presentationBackground(WarmPaperColor.bgSurface)
        }
    }

    private struct EpisodeActions: View {
        let episode: Episode
        @ObservedObject var player: PlayerModel
        let availability: PlaybackAvailability
        let onInfo: () -> Void
        let onReplay: () -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var infoRequested = false

        var body: some View {
            VStack(spacing: 0) {
                Button(episode.isTextReading ? "本篇信息" : "本集信息") {
                    infoRequested = true
                    dismiss()
                }
                Divider().padding(.horizontal, 16)
                Button("从头播放") {
                    dismiss()
                    onReplay()
                }
                .disabled(
                    episode.unavailableReason != nil
                        || !availability.isPlayable
                        || player.errorText != nil
                        || !player.isCurrent(episode)
                )
            }
            .buttonStyle(ActionRowStyle())
            .frame(width: 252)
            .padding(.vertical, 8)
            .onDisappear {
                // 等浮层退出再由播放页弹出信息，避免两个呈现请求冲突。
                if infoRequested { onInfo() }
            }
        }

        private struct ActionRowStyle: ButtonStyle {
            @Environment(\.isEnabled) private var isEnabled

            func makeBody(configuration: Configuration) -> some View {
                configuration.label
                    .font(.body)
                    .foregroundStyle(isEnabled ? WarmPaperColor.inkPrimary : WarmPaperColor.inkTertiary)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(configuration.isPressed ? WarmPaperColor.bgSubtle : Color.clear)
            }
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
        ignoreScrollLock: Bool,
        source: SeekSource = .jump
    ) {
        guard episode.unavailableReason == nil,
              episode.isPlayableNow,
              player.isCurrent(episode) else { return }

        guard availability.isPlayable, pageReady, player.accepts(player.snapshot(episode, page: page), page: page) else { return }
        let blocked = intent == .tapJump && source != .scrub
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

        guard let target = decision.targetSeconds else { return }
        let requestedEpisode = episode
        let snapshot = player.snapshot(episode, page: page)
        let ticket = followState.beginSeek()
        seekNotice = nil
        player.seek(
            to: target,
            autoplay: decision.shouldAutoplay,
            waitForPlaybackAdvance: true,
            keepTransportRunning: decision.shouldAutoplay && intent != .explicitPlayFromHere
        ) { landed in
            guard ticket.serial == followState.pendingLanding else { return }
            let restore = followState.finish(ticket, success: landed != nil)
            guard viewActive, episode.matchesMedia(requestedEpisode), player.isCurrent(requestedEpisode),
                  snapshot == player.snapshot(episode, page: page) else { return }
            guard let landed else {
                handleSeekFailure()
                return
            }
            seekNotice = (UUID(), "已定位到 \(listenClock(landed))")
            updateReturnAnchor(decision.returnAnchor)
            guard restore, source != .search else { return }
            scrollToNodeID = nil
            scrollToParagraphIndex = nil
            followState.readingIntent += 1
            if search.showResults { search.cancel(); dismissKeyboard() }
            search.outlined = false
            let anchor = reading?.activeCaptionAnchor(at: landed, duration: reading?.audio?.duration ?? 0)
            let visible = source == .direct && selectedTab == .captions && captionVisibility.isVisible(anchor)
            followState.resumeFollowingAfterUserSeek(atAnchor: visible ? anchor : nil)
        }
    }

    private func handleSeekFailure() {
        pruneExpiredReturnAnchorIfNeeded()
        let activeError = player.errorText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVisibleChromeError = isChromeExpanded && !(activeError?.isEmpty ?? true)
        guard !hasVisibleChromeError else { return }
        let message = (activeError?.isEmpty == false) ? activeError! : "未能定位到这一段"
        seekNotice = (UUID(), message)
    }

    private func jumpToPick(_ pick: ListenPick, in reading: PlayerReading) {
        guard !tapGuard.shouldSuppressTap(sheetPresented: sentenceSheet != nil) else { return }
        guard canJumpPoint(pick.node, in: reading) else {
            pickRefusalMessage = PointListening.changedFinalAudioCannotJumpHere
            return
        }
        pickRefusalMessage = nil
        performPolicySeek(to: pick.tStart, intent: .tapJump, ignoreScrollLock: false)
    }

    private func canSeekEpisodeRuntime(in reading: PlayerReading) -> Bool {
        guard readingBindingValid, let audio = reading.audio else { return false }
        return EpisodeSeekRuntimePolicy.canSeekEpisodeRuntime(
            isUnavailable: episode.unavailableReason != nil,
            isPendingTranscript: episode.pendingTranscript != nil,
            isPlayableNow: availability.isPlayable,
            audioURL: audio.url,
            episodeAudioURL: episode.audioURL,
            isAudioCurrent: availability.isAudioCurrent
        )
    }

    private func canSeekLines(in reading: PlayerReading) -> Bool {
        !reading.lines.isEmpty && reading.hasSeekableTranscript && canSeekEpisodeRuntime(in: reading)
    }

    private func jumpNode(_ node: ListenViewpoint, in reading: PlayerReading, ignoreScrollLock: Bool, source: SeekSource = .jump) {
        guard readingBindingValid else { return }
        guard canJumpPoint(node, in: reading),
              let seconds = node.tStart else { return }
        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: ignoreScrollLock, source: source)
    }

    private func canJumpPoint(_ node: ListenViewpoint, in reading: PlayerReading) -> Bool {
        guard readingBindingValid else { return false }
        guard player.isCurrent(episode), let audio = reading.audio, let packet = reading.packet,
              extracts.packet(for: episode.mediaKey)?.status != .stale else { return false }
        let refusal = PointListening.currentRefusal(
            row: node, index: reading.index, packet: packet, episode: episode, audio: audio,
            knownTranscriptHash: extracts.lastObservedTranscriptHash(for: episode) ?? reading.transcriptBodyHash
        )
        if refusal != nil {
            extracts.loadAsync(episode: episode)
        }
        return refusal == nil
    }

    private func jumpLine(_ line: PlayerReading.Line, in reading: PlayerReading, ignoreScrollLock: Bool, source: SeekSource = .jump) {
        guard readingBindingValid else { return }
        guard player.isCurrent(episode),
              !tapGuard.shouldSuppressTap(sheetPresented: sentenceSheet != nil),
              canSeekLines(in: reading),
              let seconds = line.seekSeconds else { return }
        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: ignoreScrollLock, source: source)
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
        search.cancel()
        selectedTab = .captions
        if dismissSearchKeyboard || isKeyboardVisible {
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
        guard search.showResults, !search.pending, search.hits.contains(hit) else { return }
        if hit.canSeek {
            guard let reading, pageReady, player.isCurrent(episode), player.errorText == nil, !isListScrolling else { return }
            switch hit.kind {
            case .node(let node): guard canJumpPoint(node, in: reading) else { return }
            case .line(let index, let line):
                guard canSeekLines(in: reading), reading.lines.indices.contains(index), reading.lines[index] == line else { return }
            }
        }
        search.select(hit.id)
        followState.userDidScroll()
        dismissKeyboard()
        switch hit.kind {
        case .node(let node):
            if hit.canSeek, let reading, node.tStart != nil {
                jumpNode(node, in: reading, ignoreScrollLock: false, source: .search)
            }
            scrollToNodeID = node.id
        case .line(let index, let line):
            if hit.canSeek, let reading {
                jumpLine(line, in: reading, ignoreScrollLock: false, source: .search)
            }
            scrollToParagraphIndex = index
        }
    }

    // MARK: - 统一句级底栏入口

    private func openNodeSentenceSheet(_ node: ListenViewpoint, in reading: PlayerReading, fromLongPress: Bool) {
        if fromLongPress {
            tapGuard.recordLongPress()
        }
        sentenceSheetSourceLine = nil
        sentenceSheetSourceNode = node
        let canPlay = node.tStart != nil && canJumpPoint(node, in: reading)
        sentenceSheet = EpisodeSentenceTarget(
            sentenceID: node.id,
            text: node.viewpointText,
            timeSeconds: node.tStart,
            originalText: reading.originalText(for: node),
            canPlayFromHere: canPlay,
            isTextReading: episode.isTextReading,
            isChineseOriginal: episode.declaresChineseOriginal
        )
    }

    private func openLineSentenceSheet(index: Int, line: PlayerReading.Line, in reading: PlayerReading) {
        tapGuard.recordLongPress()
        sentenceSheetSourceNode = nil
        let validSeconds = canSeekLines(in: reading) ? line.seekSeconds : nil
        sentenceSheetSourceLine = (validSeconds != nil) ? line : nil
        sentenceSheet = EpisodeSentenceTarget(
            sentenceID: "paragraph-\(index)",
            text: line.displayText,
            timeSeconds: validSeconds,
            originalText: line.originalText,
            canPlayFromHere: validSeconds != nil,
            isTextReading: episode.isTextReading,
            isChineseOriginal: episode.declaresChineseOriginal
        )
    }

    private func revokeReading() {
        readingBindingValid = false
        availability.isAudioCurrent = false
        sentenceSheet = nil
        sentenceSheetSourceNode = nil
        sentenceSheetSourceLine = nil
        readingVersion += 1
        captionVisibility.reset(forNewEpisode: false)
    }

    @MainActor
    private func watchReading(for episode: Episode) async {
        guard !Task.isCancelled, viewActive, episode.matchesMedia(self.episode) else { return }
        watchGeneration += 1
        let gen = watchGeneration
        let refresh = availabilityGeneration
        func isLive() -> Bool {
            !Task.isCancelled && viewActive && gen == watchGeneration
                && refresh == availabilityGeneration && episode.matchesMedia(self.episode)
        }
        var previous: ReadingAssetVersions?
        while isLive() {
            let before = await runCancellableDetached(priority: .utility) { ReadingAssetVersions(episode) }
            guard isLive() else { return }
            let verified = await library.isEpisodeVerifiedAsync(episode)
            let (versions, playable) = await runCancellableDetached(priority: .utility) {
                (ReadingAssetVersions(episode), episode.isPlayableNow)
            }
            guard isLive() else { return }
            guard before == versions else { continue }
            if episode.declaresChineseOriginal && (!episode.isChineseOriginal || !verified) {
                revokeReading()
                availability = PlaybackAvailability()
                reading = nil
                if episode.isChineseOriginal {
                    if player.isCurrent(episode) { player.pause() }
                    pageReady = false
                    await library.reloadAsync()
                    guard isLive() else { return }
                    openEpisode(force: true)
                }
                return
            }

            let changed = previous != versions
            if changed {
                // 校验期间若文件从 A 换成 B 再换回 A，仍须重新绑定已撤销的 A。
                previous = nil
                if readingVersions != versions || readingBindingValid {
                    revokeReading()
                    readingVersions = versions
                }
            }
            if pageReady, player.isCurrent(episode), versions.audioVersion != openedAudioVersion {
                availability.isPlayable = false
                openEpisode(force: true, replacingAudio: true)
            }
            guard pageReady, player.isCurrent(episode), versions.audioVersion == openedAudioVersion else {
                try? await Task.sleep(for: .milliseconds(150))
                continue
            }
            if availability.isPlayable != playable { availability.isPlayable = playable }
            if changed {
                await extracts.loadAsyncAndWait(episode: episode)
                guard isLive() else { return }
                let hash = extracts.lastObservedTranscriptHash(for: episode)
                let stale = extracts.packet(for: episode.mediaKey)?.status == .stale
                let (loaded, current, after) = await runCancellableDetached(priority: .utility) {
                    var loaded = await PlayerReading.load(episode, knownTranscriptHash: hash)
                    let current = loaded.audio?.isCurrent == true && !stale && loaded.packet?.status != .stale
                    if !current {
                        loaded.nodes = []
                        loaded.picks = []
                        loaded.audio = nil
                    }
                    loaded.prepareDisplay()
                    return (loaded, current, ReadingAssetVersions(episode))
                }
                guard isLive() else { return }
                guard versions == after, pageReady, player.isCurrent(episode),
                      openedAudioVersion == versions.audioVersion else { continue }
                previous = versions
                reading = loaded
                readingBindingValid = current
                availability.isAudioCurrent = current
                readingVersion += 1
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func openEpisode(force: Bool = false, replacingAudio: Bool = false) {
        openVerifyTask?.cancel()
        openVerifyTask = nil
        page += 1
        pageReady = false
        let generation = page
        let current = episode
        // 先让旧页的 seek 回调失效，再取消旧音频的播放和定位。
        let replacement = replacingAudio ? player.pauseForAudioReplacement(of: current) : nil
        if current.unavailableReason != nil || library.isEpisodeVerified(current) {
            guard !current.declaresChineseOriginal || current.isChineseOriginal else { return }
            pageReady = true
            player.open(
                current,
                resumeAt: library.resumeSeconds(for: current),
                force: force,
                autoplay: !library.isFinished(episode) && !isPassiveOpen,
                replacement: replacement
            )
            openedAudioVersion = player.itemAudioVersion
            return
        }
        openVerifyTask = Task { @MainActor in
            let verified = await library.verifyEpisodeNow(current)
            guard !Task.isCancelled, viewActive, generation == page, verified.matchesMedia(episode),
                  library.isEpisodeVerified(verified), !verified.declaresChineseOriginal || verified.isChineseOriginal else { return }
            pageReady = true
            player.open(
                verified,
                resumeAt: library.resumeSeconds(for: verified),
                force: force || verified.unavailableReason != nil,
                autoplay: !library.isFinished(verified) && !isPassiveOpen,
                replacement: replacement
            )
            openedAudioVersion = player.itemAudioVersion
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

// MARK: - 字幕页（搜索 + 先听这几段 + 分段与译稿 + 听中笔记与听后感）

private struct ActiveCaptionContext: Equatable {
    let mediaKey: String
    let readingVersion: Int
    let availability: PlaybackAvailability
    let currentKey: String?
    let pending: PendingTranscriptReference?
    let unavailable: Episode.UnavailableReason?
    let isVisible: Bool
}

@MainActor
final class CaptionRowActiveSignal: ObservableObject {
    @Published fileprivate(set) var isActive: Bool
    init(isActive: Bool) { self.isActive = isActive }
}

@MainActor
private final class ActiveCaptionBox {
    let store = ActiveCaptionStore()
}

@MainActor
final class ActiveCaptionStore: ObservableObject {
    @Published private(set) var activeID: String?
    private struct WeakSignal { weak var value: CaptionRowActiveSignal? }
    private var rowSignals: [String: WeakSignal] = [:]
    private var insertsSincePrune = 0
    var onActiveIDChanged: ((String?) -> Void)?

    func signal(for anchor: String) -> CaptionRowActiveSignal {
        if let signal = rowSignals[anchor]?.value { return signal }
        let signal = CaptionRowActiveSignal(isActive: activeID == anchor)
        rowSignals[anchor] = WeakSignal(value: signal)
        insertsSincePrune += 1
        if insertsSincePrune == 256 {
            rowSignals = rowSignals.filter { $0.value.value != nil }
            insertsSincePrune = 0
        }
        return signal
    }

    private weak var clock: PlaybackClock?
    private var subscription: AnyCancellable?
    private var paused = false
    private var reading: PlayerReading?
    private var duration: Double = 0

    func bind(clock: PlaybackClock) {
        guard self.clock !== clock else { return }
        subscription?.cancel()
        subscription = nil
        self.clock = clock
        subscribeIfVisible()
    }

    func update(reading: PlayerReading?, duration: Double) {
        self.reading = reading
        self.duration = duration
        if !paused, let clock { resolve(clock.seconds) }
    }

    func setPaused(_ paused: Bool) {
        guard self.paused != paused else { return }
        self.paused = paused
        if paused {
            subscription?.cancel()
            subscription = nil
        } else {
            subscribeIfVisible()
        }
    }

    private func subscribeIfVisible() {
        guard !paused, let clock else { return }
        subscription = clock.$seconds.sink { [weak self] newSeconds in
            self?.resolve(newSeconds)
        }
    }

    private func resolve(_ seconds: Double) {
        let next = reading.flatMap { reading in
            reading.activeCaptionAnchor(at: seconds, duration: duration)
        }
        guard next != activeID else { return }
        if let old = activeID { rowSignals[old]?.value?.isActive = false }
        if let next { rowSignals[next]?.value?.isActive = true }
        activeID = next
        onActiveIDChanged?(next)
    }

    deinit { subscription?.cancel() }
}

struct EpisodeCaptionsPane: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let episode: Episode
    @ObservedObject var player: PlayerModel
    let reading: PlayerReading?
    let availability: PlaybackAvailability
    let captionVisibility: CaptionVisibilityTracker
    @State private var activeCaptionBox = ActiveCaptionBox()
    private var activeCaption: ActiveCaptionStore { activeCaptionBox.store }
    let isVisible: Bool
    let isFinished: Bool
    let recordsOnOpen: Bool
    let picksDismissed: Bool
    let pickRefusalMessage: String?
    @Binding var search: EpisodeSearchStepperState
    let readingVersion: Int
    let pageReady: Bool
    let sheetPresented: Bool
    let choosingSpeed: Bool
    let draft: ListenNoteDraft
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var searchQuery: String { search.query }
    private var words: CaptionWords { CaptionWords(text: episode.isTextReading, original: episode.declaresChineseOriginal) }
    private var hasHours: Bool {
        max(episode.durationSec ?? 0, reading?.audio?.duration ?? 0, reading?.longestTime ?? 0) >= 3600
    }
    let scrollController: CaptionScrollFollowController
    private var isListScrolling: Bool { scrollController.isListScrolling }
    private var followState: SegmentScrollFollowState {
        get { scrollController.state }
        nonmutating set { scrollController.replaceState(newValue) }
    }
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
    let onOpenNodeSheet: (ListenViewpoint, PlayerReading, Bool) -> Void
    let onOpenLineSheet: (Int, PlayerReading.Line, PlayerReading) -> Void
    let onSelectSearchHit: (EpisodeSearchHit) -> Void
    let onScrollToListenNote: () -> Void

    @EnvironmentObject private var listenNotes: ListenNoteStore
    @State private var noteScrollSettleTask: Task<Void, Never>?
    @State private var completedKey: CaptionSearchKey?
    @State private var pendingSearchFocus = false
    @FocusState private var searchFieldFocused: Bool
    @State private var showDelayedLoading = false
    /// 正文页签可见性的实时记录：切回可见时排入的补滚若在执行前又被切走，用它丢弃过期补滚。
    @State private var liveVisibility = CaptionPaneLiveVisibility()
    @AppStorage("PrivateListen.dismissedCaptionTip") private var dismissedCaptionTip = false

    private func autoScrollIfNeeded(scroll: ScrollViewProxy, targetID: String?) {
        guard allowAutoFollow,
              followState.shouldAutoScroll(to: targetID),
              let targetID else { return }
        if !followState.needsAlignment && followState.lastAutoScrolledID == nil && !player.isPlaying
            && (player.current <= 0.5 || captionVisibility.isVisible(targetID)) {
            followState.markAutoScrolled(targetID)
            return
        }
        let from = followState.lastAutoScrolledID.flatMap { reading?.anchorOrder[$0] }
        let to = reading?.anchorOrder[targetID]
        let animate = !reduceMotion && from != nil && to != nil && abs((from ?? 0) - (to ?? 0)) <= 15
        withAnimation(animate ? .easeInOut(duration: 0.2) : nil) {
            scroll.scrollTo(targetID, anchor: .center)
        }
        followState.markAutoScrolled(targetID)
    }

    private var activeCaptionID: String? {
        availability.canSeekEpisodeRuntime ? activeCaption.activeID : nil
    }

    private var captionContext: ActiveCaptionContext {
        ActiveCaptionContext(mediaKey: episode.mediaKey, readingVersion: readingVersion,
                             availability: availability, currentKey: player.currentEpisode?.mediaKey,
                             pending: episode.pendingTranscript, unavailable: episode.unavailableReason,
                             isVisible: isVisible)
    }

    private var allowAutoFollow: Bool {
        externalAutoFollowAllowed && followState.isFollowing && followState.pendingLanding == nil && !isListScrolling
    }

    private var externalAutoFollowAllowed: Bool {
        isVisible && !search.showResults && !isEditingListenNote && pendingSentenceQuote == nil && !sheetPresented && !choosingSpeed
            && player.isCurrent(episode) && player.errorText == nil && canSeekEpisodeRuntime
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
            isPlayableNow: availability.isPlayable,
            audioURL: audio.url,
            episodeAudioURL: episode.audioURL,
            isAudioCurrent: availability.isAudioCurrent
        )
    }

    /// 第一百零五关：播放器错误（这段音频打不开 / 未能恢复上次播放位置等）时，字幕页分段 / 译稿句轻点跳播会静默落空。
    /// 只挡轻点，不禁用整行，长按打开句级底栏（复制 / 留一句 / 对应原文）仍可用。
    /// 第一百一十九关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：播放器当前集不是本集时（例如上一集 A 报错
    /// 「这段音频打不开。」或「未能恢复上次播放位置，请点「重新读取」。」，用户返回资料库点进未校验的本集 B，
    /// player.open 还在等异步 verifyEpisodeNow），player.errorText 仍是上一集的错误。
    /// 旧直接读 player.errorText，顶栏已不显示上一集错误和「重新读取」（第一百一十八关），字幕行读屏却仍在念上一集错误。
    /// 新：仅 player.isCurrent(episode) 时采信 player.errorText；不是本集时返回 nil，
    /// captionJumpBlocked 仍因 !player.isCurrent(episode) 为 true（保持轻点拦阻、置灰与长按），读屏回退到「长按仍可打开句级底栏。」。
    private var captionJumpBlockedReason: String? {
        guard player.isCurrent(episode),
              let text = player.errorText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }

    /// 第一百零九关（点了没反应 / 假指路）：performPolicySeek 开头还有
    /// 跳转动作还会复核本集的实时可播性。
    /// 前两项已让 nodesSeekable / linesSeekable 为 false（行不是按钮）；player.isCurrent 没有。
    /// 播放页 onAppear 调 openEpisode()，本集未校验时 player.open 要等异步 verifyEpisodeNow，
    /// 这段时间播放器可能还停在上一集或没有当前集：轻点分段 / 译稿句静默不跳、不变灰、提示仍说「点…跳转」。
    /// 新：与字幕搜索命中、先听这几段等同口径，播放器当前集不是本集时也算挡住轻点；只挡轻点，长按仍开句级底栏。
    private var captionJumpBlocked: Bool {
        captionJumpBlockedReason != nil || !player.isCurrent(episode)
    }

    /// 第一百零六关（读屏与实际行为不一致）：第一百零五关在播放器有错误时把 hint 整句换成错误句，
    /// 读屏用户听不到长按仍能打开句级底栏（复制 / 留一句 / 对应原文仍可用）。
    /// 新：错误句 + 「长按仍可打开句级底栏。」；不恢复「轻点跳转」。无错误时原句不变。
    private var captionJumpHint: String {
        guard let reason = captionJumpBlockedReason else {
            // 第一百零九关：播放器当前集不是本集、又没有错误句时，没有可复用的原因句；只去掉「轻点跳转」。
            return captionJumpBlocked ? "长按仍可打开句级底栏。" : "轻点跳转，长按打开句级底栏"
        }
        let sentence = reason.hasSuffix("。") ? reason : reason + "。"
        return sentence + "长按仍可打开句级底栏。"
    }

    private var canSeekNodes: Bool {
        guard let reading else { return false }
        return !reading.nodes.isEmpty && canSeekEpisodeRuntime
    }

    private var canSeekLines: Bool {
        guard let reading else { return false }
        return !reading.lines.isEmpty && reading.hasSeekableTranscript && canSeekEpisodeRuntime
    }

    private var searchKey: CaptionSearchKey {
        CaptionSearchKey(serial: search.serial, mediaKey: episode.mediaKey, url: episode.audioURL,
                         version: reading == nil ? -1 : readingVersion, query: EpisodeTranscriptSearch.normalizedQuery(searchQuery),
                         locale: Locale.current.identifier, canSeekNodes: canSeekNodes && !captionJumpBlocked,
                         canSeekLines: canSeekLines && !captionJumpBlocked, blocked: captionJumpBlocked)
    }

    private func refreshSearch(_ key: CaptionSearchKey) async {
        guard search.hasQuery, let reading else { completedKey = nil; return }
        guard completedKey != key || search.pending else { return }
        search.pending = true
        let request = search.serial
        let snapshot = CaptionSearchSnapshot(nodes: reading.nodes, lines: reading.lines,
                                             paragraphByNodeID: reading.paragraphByNodeID,
                                             seekLines: reading.hasSeekableTranscript)
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        let result = await runCancellableDetached(priority: .userInitiated) {
            EpisodeTranscriptSearch.search(query: key.query, nodes: snapshot.nodes, lines: snapshot.lines,
                canSeekNodes: !snapshot.nodes.isEmpty, canSeekLines: snapshot.seekLines,
                paragraphByNodeID: snapshot.paragraphByNodeID)
        }
        guard !Task.isCancelled, request == search.serial, key == searchKey else { return }
        search.accept(result, request: request)
        completedKey = key
    }

    private func step(_ delta: Int) {
        guard completedKey == searchKey, !search.pending, let hit = search.step(delta) else { return }
        followState.userDidScroll()
        searchFieldFocused = false
        switch hit.kind {
        case let .line(index, _): scrollToParagraphIndex = index
        case let .node(node): scrollToNodeID = node.id
        }
    }

    private var stepper: some View {
        HStack(spacing: 6) {
            Button("列表") { search.mode = .results; followState.userDidScroll() }
                .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("player.captions.search.list")
            Spacer(minLength: 0)
            Button { step(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                .accessibilityLabel("上一处").accessibilityIdentifier("player.captions.search.prev")
            let number = (search.selected ?? 0) + 1
            Text("\(number) / \(search.hits.count)").monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("第 \(number) 处，共 \(search.hits.count) 处")
                .accessibilityAddTraits(.isStaticText)
                .accessibilityIdentifier("player.captions.search.position")
            Button { step(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                .accessibilityLabel("下一处").accessibilityIdentifier("player.captions.search.next")
        }
        .accessibilityElement(children: .contain)
        .font(.subheadline).foregroundStyle(WarmPaperColor.accentPrimary)
        .padding(.horizontal, WarmPaperLayout.pageMargin)
    }

    private func highlighted(_ text: String) -> Text {
        guard search.hasQuery else { return Text(text) }
        var attributed = AttributedString(text)
        for range in EpisodeTranscriptSearch.ranges(in: text, query: searchQuery) {
            guard let a = AttributedString.Index(range.lowerBound, within: attributed),
                  let b = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[a..<b].foregroundColor = WarmPaperColor.accentPrimary
            attributed[a..<b].backgroundColor = WarmPaperColor.accentPrimary.opacity(0.14)
            attributed[a..<b].font = .callout.weight(.semibold)
        }
        return Text(attributed)
    }

    private func focused(_ anchor: String) -> EpisodeSearchHit? {
        guard search.isStepping, search.outlined, let hit = search.current else { return nil }
        switch hit.kind {
        case let .node(node): return reading?.captionAnchor(for: node.id) == anchor ? hit : nil
        case let .line(i, _): return "paragraph-\(i)" == anchor ? hit : nil
        }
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
        VStack(spacing: 0) {
            if episode.pendingTranscript == nil {
                captionToolbar
                if search.isStepping {
                    stepper.disabled(search.pending || completedKey != searchKey)
                }
            }
            ScrollViewReader { scroll in
                ScrollView {
                // 键盘收起后，惰性列表可能已画出空态却没有恢复其读屏节点。空态独立常驻。
                if let reading, reading.lines.isEmpty, reading.standaloneNodes.isEmpty,
                   !search.showResults, episode.pendingTranscript == nil || episode.unavailableReason != nil {
                    emptyReading
                        .padding(.horizontal, WarmPaperLayout.pageMargin)
                        .padding(.top, 14)
                }
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let reference = episode.pendingTranscript, episode.unavailableReason == nil {
                        PendingTranscriptSection(
                            episodeID: episode.id,
                            audioURL: episode.audioURL,
                            reference: reference,
                            isTextReading: episode.isTextReading
                        )
                    } else if let reading {
                        if search.showResults {
                            searchResultsSection(reading: reading)
                        } else {
                            if showsPicksCard {
                                listenPicksCard(reading: reading)
                            }
                            captionsBody(reading: reading)
                        }
                    } else {
                        if showDelayedLoading {
                            Text(episode.isTextReading ? "正在载入正文…" : "正在载入字幕…")
                                .font(.system(size: 14))
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 36)
                        }
                    }

                    if !search.showResults {
                        Rectangle()
                            .fill(WarmPaperColor.lineHairline)
                            .frame(height: 0.5)
                            .padding(.top, 10)
                        ListenNoteSection(
                            episodeId: episode.id,
                            isFinished: isFinished,
                            isTextReading: episode.isTextReading,
                            recordsOnOpen: recordsOnOpen, draft: draft,
                            isEditing: $isEditingListenNote,
                            pendingSentenceQuote: $pendingSentenceQuote
                        )
                        .id(ListenNoteSection.editorScrollID)
                        Rectangle()
                            .fill(WarmPaperColor.lineHairline)
                            .frame(height: 0.5)
                        ListenAlongSection(
                            episode: episode,
                            player: player,
                            reading: reading,
                            isAudioPlayable: availability.isPlayable, isVisible: isVisible,
                            onJumpToSeconds: onJumpSeconds,
                            onJumpToPoint: onJumpNode
                        ) {
                            withAnimation {
                                scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, WarmPaperLayout.pageMargin)
                .padding(.vertical, 14)
            }
            .background(WarmPaperColor.bgPaper)
            .task(id: captionContext) {
                guard !Task.isCancelled else { return }
                if !isVisible { activeCaption.setPaused(true) }
                activeCaption.onActiveIDChanged = captionVisibility.updateActiveID
                activeCaption.bind(clock: player.clock)
                let enabled = player.isCurrent(episode) && canSeekEpisodeRuntime
                activeCaption.update(reading: enabled ? reading : nil, duration: reading?.audio?.duration ?? 0)
                activeCaption.setPaused(!isVisible)
                captionVisibility.updateActiveID(activeCaptionID)
            }
            .task(id: searchKey) { await refreshSearch(searchKey) }
            .background {
                CaptionAutoFollowBridge(activeCaption: activeCaption, followUI: scrollController.uiState,
                                        controller: scrollController, externalAutoFollowAllowed: externalAutoFollowAllowed,
                                        choosingSpeed: choosingSpeed, isVisible: isVisible, liveVisibility: liveVisibility) {
                    autoScrollIfNeeded(scroll: scroll, targetID: activeCaptionID)
                }
            }
            .task(id: reading == nil && episode.pendingTranscript == nil) {
                if reading != nil || episode.pendingTranscript != nil {
                    showDelayedLoading = false
                } else {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if !Task.isCancelled && reading == nil && episode.pendingTranscript == nil {
                        showDelayedLoading = true
                    }
                }
            }
            .modifier(CaptionScrollMonitor(
                scrollController: scrollController, isActive: isVisible,
                onUserScroll: {
                    noteScrollSettleTask?.cancel()
                    noteScrollSettleTask = nil
                    followState.userDidScroll()
                }
            ))
            .onDisappear {
                noteScrollSettleTask?.cancel()
                noteScrollSettleTask = nil
                liveVisibility.generation += 1
                activeCaption.setPaused(true)
                liveVisibility.isVisible = false
            }
            .onAppear {
                liveVisibility.isVisible = isVisible
            }
            .onChange(of: scrollToNoteToken) { _, _ in
                noteScrollSettleTask?.cancel()
                let intent = followState.readingIntent
                let generation = liveVisibility.generation
                DispatchQueue.main.async {
                    guard intent == followState.readingIntent, generation == liveVisibility.generation,
                          liveVisibility.isVisible, !search.showResults else { return }
                    withAnimation {
                        scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                    }
                }
                noteScrollSettleTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled, intent == followState.readingIntent, generation == liveVisibility.generation,
                          liveVisibility.isVisible, !search.showResults, !isListScrolling, !isEditingListenNote else { return }
                    withAnimation {
                        scroll.scrollTo(ListenNoteSection.editorScrollID, anchor: .top)
                    }
                    noteScrollSettleTask = nil
                }
            }
            .onChange(of: scrollToNodeID) { _, targetID in
                guard let targetID else { return }
                scrollToNodeID = nil
                let anchor = reading?.captionAnchor(for: targetID) ?? targetID
                let intent = followState.readingIntent
                let generation = liveVisibility.generation
                DispatchQueue.main.async {
                    guard intent == followState.readingIntent, liveVisibility.isVisible,
                          generation == liveVisibility.generation, search.isStepping else { return }
                    scroll.scrollTo(anchor, anchor: .center)
                }
            }
            .onChange(of: scrollToParagraphIndex) { _, index in
                guard let index else { return }
                scrollToParagraphIndex = nil
                let intent = followState.readingIntent
                let generation = liveVisibility.generation
                DispatchQueue.main.async {
                    guard intent == followState.readingIntent, liveVisibility.isVisible,
                          generation == liveVisibility.generation, search.isStepping else { return }
                    scroll.scrollTo("paragraph-\(index)", anchor: .center)
                }
            }
            .onChange(of: isEditingListenNote) { _, isEditing in
                guard isEditing else { return }
                followState.userDidScroll()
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
    }

    // MARK: - 轻量字幕工具行与本集搜词

    @ViewBuilder
    private var captionToolbar: some View {
        VStack(spacing: 0) {
            if search.expanded {
                HStack(spacing: 4) {
                    Button(action: onScrollToListenNote) {
                        Image(systemName: "square.and.pencil").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("跳到听后感")
                    .accessibilityIdentifier("player.captions.scrollToListenNote")
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                        TextField(episode.isTextReading ? "在本篇正文中搜词" : "在本集字幕中搜词", text: Binding(get: { searchQuery }, set: {
                            if search.edit($0) { followState.userDidScroll() }
                        }))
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
                            .accessibilityIdentifier("player.captions.search")
                        if !searchQuery.isEmpty {
                            Button {
                                search.edit("")
                                followState.userDidScroll()
                                searchFieldFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(WarmPaperColor.inkSecondary)
                                    .warmPaperControlTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜词")
                            .accessibilityIdentifier("player.captions.search.clear")
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, searchQuery.isEmpty ? 12 : 0)
                    .frame(minHeight: 44)
                    .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    Button("取消") {
                        search.cancel()
                        pendingSearchFocus = false
                        searchFieldFocused = false
                        followState.readingIntent += 1
                    }
                    .accessibilityIdentifier("player.captions.search.cancel")
                    .font(.subheadline)
                    .fixedSize()
                    .warmPaperControlTarget()
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, WarmPaperLayout.pageMargin)
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 8) {
                    if showsSearchBar && !typeSize.isAccessibilitySize {
                        Text(words.toolbar)
                            .font(WarmPaperFont.meta())
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    Button(action: onScrollToListenNote) {
                        HStack(spacing: 5) {
                            Image(systemName: "square.and.pencil")
                                .font(.system(size: 13))
                            Text("听后感")
                                .font(.footnote.weight(.medium))
                            if listenNotes.note(for: episode.id)?.hasContent == true {
                                Circle()
                                    .fill(WarmPaperColor.accentPrimary)
                                    .frame(width: 5, height: 5)
                            }
                        }
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("跳到听后感")
                    .accessibilityIdentifier("player.captions.scrollToListenNote")

                    if showsSearchBar {
                        Button {
                            pendingSearchFocus = true
                            withAnimation(.easeInOut(duration: 0.16)) {
                                search.expanded = true
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 15))
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                                .warmPaperControlTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(episode.isTextReading ? "在本篇正文中搜词" : "在本集字幕中搜词")
                        .accessibilityIdentifier("player.captions.search.open")
                    }
                }
                .padding(.horizontal, WarmPaperLayout.pageMargin)
                .frame(minHeight: 44)
            }
        }
        .background(WarmPaperColor.bgPaper)
    }

    private func searchResultsSection(reading: PlayerReading) -> some View {
        let hits = search.hits
        return LazyVStack(alignment: .leading, spacing: 10) {

            if search.pending || completedKey != searchKey {
                Text("正在搜索…")
            } else if hits.isEmpty {
                Text(
                    episode.isTextReading
                        ? "本篇正文中未找到「\(EpisodeTranscriptSearch.normalizedQuery(searchQuery))」。"
                        : "本集字幕中未找到「\(EpisodeTranscriptSearch.normalizedQuery(searchQuery))」。"
                )
                    .font(.subheadline)
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("player.captions.search.empty")
            } else {
                Text("找到 \(hits.count) 处匹配")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .accessibilityIdentifier("player.captions.search.count")
                ForEach(hits) { hit in
                    Button {
                        guard completedKey == searchKey else { return }
                        searchFieldFocused = false
                        onSelectSearchHit(hit)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if let seconds = hit.timeSeconds, hit.canSeek {
                                    Text(listenClock(seconds))
                                        .font(WarmPaperFont.timecode())
                                        .foregroundStyle(WarmPaperColor.accentPrimary)
                                } else {
                                    Text(words.noun)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(WarmPaperColor.inkSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            if hit.canSeek && (captionJumpBlocked || !pageReady || !canSeekEpisodeRuntime) {
                                Text(episode.unavailableReasonLabel ?? captionJumpBlockedReason ?? "本集暂不支持跳听")
                                    .font(.footnote)
                                    .foregroundStyle(WarmPaperColor.inkSecondary)
                            }
                            highlighted(hit.text)
                                .font(.subheadline)
                                .foregroundStyle(WarmPaperColor.inkPrimary)
                                .lineSpacing(4)
                                .multilineTextAlignment(.leading)
                            if let secondary = hit.secondaryText {
                                highlighted(secondary)
                                    .font(.footnote)
                                    .foregroundStyle(WarmPaperColor.inkSecondary)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    // 第八十五关：可跳命中在不可播时禁用（跳播会空返）；「译稿」不可跳命中仍可点以滚到该句。
                    .disabled(
                        hit.canSeek
                            && (
                                episode.unavailableReason != nil
                                    || !availability.isPlayable
                                    || player.errorText != nil
                                    || !player.isCurrent(episode)
                                    || !pageReady || !canSeekEpisodeRuntime
                            )
                    )
                    .opacity(
                        (
                            !hit.canSeek
                                || (
                                    episode.unavailableReason == nil
                                        && availability.isPlayable
                                        && player.errorText == nil
                                        && player.isCurrent(episode)
                                        && pageReady && canSeekEpisodeRuntime
                                )
                        ) ? 1 : 0.35
                    )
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

    // MARK: - 「先听这几段」可撤掉单层轻块（去内盒与制作元数据）

    private func listenPicksCard(reading: PlayerReading) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .center) {
                Text("先听这几段")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                Spacer(minLength: 0)
                Button(action: onDismissPicks) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WarmPaperColor.inkTertiary)
                        .warmPaperControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("撤掉先听这几段")
                .accessibilityIdentifier("player.picks.dismiss")
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(reading.picks) { pick in
                    Button {
                        onJumpPick(pick, reading)
                    } label: {
                        WarmPaperTimedRow(seconds: pick.tStart, hasHours: hasHours, emphasized: true) {
                            Text(pick.node.viewpointText)
                                .font(.subheadline)
                                .foregroundStyle(WarmPaperColor.inkPrimary)
                                .lineSpacing(4)
                                .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // 第八十六关：不可播时 jumpToPick → performPolicySeek 可能空返 → 置灰禁用。
                    .disabled(
                        episode.unavailableReason != nil
                            || !availability.isPlayable || !availability.isAudioCurrent
                            || player.errorText != nil
                            || !player.isCurrent(episode)
                    )
                    .opacity(
                        (
                            episode.unavailableReason == nil
                                && availability.isPlayable && availability.isAudioCurrent
                                && player.errorText == nil
                                && player.isCurrent(episode)
                        ) ? 1 : 0.35
                    )
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                            onOpenNodeSheet(pick.node, reading, true)
                        }
                    )
                    .accessibilityLabel("\(listenClock(pick.tStart))，\(pick.node.viewpointText)")
                    .accessibilityIdentifier("player.picks.item.\(pick.id)")
                }
            }

            if let pickRefusalMessage {
                Text(pickRefusalMessage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WarmPaperColor.accentPrimary)
                    .accessibilityIdentifier("player.picks.refusal")
            }
        }
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(WarmPaperColor.bgSubtle)
                .padding(.horizontal, -10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.picks.card")
    }

    // MARK: - 字幕分段与中文译稿正文

    @ViewBuilder
    private func captionsBody(reading: PlayerReading) -> some View {
        let generation = captionVisibility.mediaGeneration
        let nodes = reading.standaloneNodes
        let hasNodes = !nodes.isEmpty
        let hasLines = !reading.lines.isEmpty

        let nodesSeekable = hasNodes && canSeekNodes
        let linesSeekable = canSeekLines

        // 第一百零七关（同屏矛盾 / 假指路）：播放器有错误时，分段 / 译稿句轻点已不跳（第一百零五关），
        // 但这条操作提示仍按 nodesSeekable / linesSeekable 说「点分段…跳转」。
        // 只对提示把可跳当作 false，落到既有的「长按任意一段 / 一句打开句级底栏」；行本身是否为按钮不变。
        if let hintText = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: hasNodes,
            canSeekNodes: nodesSeekable && !captionJumpBlocked,
            hasLines: hasLines,
            canSeekLines: linesSeekable && !captionJumpBlocked,
            hasSeekableTranscript: reading.hasSeekableTranscript,
            isTextReading: episode.isTextReading,
            isChineseOriginal: episode.declaresChineseOriginal
        ), !dismissedCaptionTip {
            HStack(spacing: 8) {
                Text(hintText)
                    .font(WarmPaperFont.meta())
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("player.reading.originalHint")
                Spacer(minLength: 0)
                Button {
                    dismissedCaptionTip = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WarmPaperColor.inkTertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
            .padding(.bottom, 4)
        }

        if hasNodes {
            ForEach(nodes) { node in
                let context = CaptionRowContext(
                    episodeMediaKey: episode.mediaKey, readingVersion: readingVersion,
                    mediaGeneration: generation, anchor: node.id, hasHours: hasHours,
                    canHighlight: availability.canSeekEpisodeRuntime, jumpBlocked: captionJumpBlocked,
                    jumpHint: captionJumpHint, searchQuery: searchQuery, focusedHit: focused(node.id))
                CaptionNodeRow(context: context, node: node, nodesSeekable: nodesSeekable,
                               signal: activeCaption.signal(for: node.id),
                               onJump: { onJumpNode(node, reading) },
                               onOpenSheet: { onOpenNodeSheet(node, reading, $0) })
                .equatable()
                .id(node.id)
                .onAppear { captionVisibility.nodeAppeared(node.id, generation: generation) }
                .onDisappear { captionVisibility.nodeDisappeared(node.id, generation: generation) }
            }
        }

        if hasLines {
            if hasNodes {
                Text(words.heading)
                    .font(WarmPaperFont.sectionHeader())
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .padding(.top, 10)
            }
            ForEach(reading.lines.indices, id: \.self) { index in
                let line = reading.lines[index]
                let anchor = "paragraph-\(index)"
                let context = CaptionRowContext(
                    episodeMediaKey: episode.mediaKey, readingVersion: readingVersion,
                    mediaGeneration: generation, anchor: anchor, hasHours: hasHours,
                    canHighlight: availability.canSeekEpisodeRuntime, jumpBlocked: captionJumpBlocked,
                    jumpHint: captionJumpHint, searchQuery: searchQuery, focusedHit: focused(anchor))
                CaptionLineRow(context: context, index: index, text: line.displayText,
                               seekSeconds: linesSeekable ? line.seekSeconds : nil,
                               formattedTime: reading.formattedStart(at: index),
                               signal: activeCaption.signal(for: anchor),
                               onJump: { onJumpLine(line, reading) },
                               onOpenSheet: { onOpenLineSheet(index, line, reading) })
                .equatable()
                .id(anchor)
                .onAppear { captionVisibility.nodeAppeared(anchor, generation: generation) }
                .onDisappear { captionVisibility.nodeDisappeared(anchor, generation: generation) }
            }
        }
    }

    private var emptyReading: some View {
        VStack(spacing: 8) {
            Text(episode.isTextReading ? "这篇暂未提供同步正文" : "这期暂未提供字幕")
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("player.reading.empty")
            if episode.pendingTranscript == nil {
                Text("可以点「听后感」记下想法")
                    .font(WarmPaperFont.meta())
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 44)
        .padding(.bottom, 20)
        .accessibilityElement(children: .contain)
    }

    // 「回到当前」只滚动正文，不改变收听位置。
    @ViewBuilder
    private func floatingReturnBar(scroll: ScrollViewProxy) -> some View {
        if !search.showResults, !isEditingListenNote, pendingSentenceQuote == nil, availability.canSeekEpisodeRuntime {
            FloatingBackToCurrentBar(visibility: captionVisibility.activeVisibility,
                                     activeCaption: activeCaption, followUI: scrollController.uiState) { activeID in
                search.outlined = false
                scrollController.returnToCurrent()
                withAnimation {
                    scroll.scrollTo(activeID, anchor: .center)
                }
                scrollController.markAutoScrolled(activeID)
            }
        }
    }
}

struct CaptionRowContext: Equatable {
    let episodeMediaKey: String
    let readingVersion: Int
    let mediaGeneration: Int
    let anchor: String
    let hasHours: Bool
    let canHighlight: Bool
    let jumpBlocked: Bool
    let jumpHint: String
    let searchQuery: String
    let focusedHit: EpisodeSearchHit?

    var hasQuery: Bool { !EpisodeTranscriptSearch.normalizedQuery(searchQuery).isEmpty }

    private func highlighted(_ text: String) -> Text {
        guard hasQuery else { return Text(text) }
        var attributed = AttributedString(text)
        for range in EpisodeTranscriptSearch.ranges(in: text, query: searchQuery) {
            guard let a = AttributedString.Index(range.lowerBound, within: attributed),
                  let b = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[a..<b].foregroundColor = WarmPaperColor.accentPrimary
            attributed[a..<b].backgroundColor = WarmPaperColor.accentPrimary.opacity(0.14)
            attributed[a..<b].font = .callout.weight(.semibold)
        }
        return Text(attributed)
    }

    @ViewBuilder
    func passage(_ text: String) -> some View {
        if !hasQuery && focusedHit == nil {
            Text(text)
        } else {
            let hit = focusedHit
            VStack(alignment: .leading, spacing: 4) {
                highlighted(text)
                if let hit {
                    if hit.text != text { highlighted(hit.text).font(.footnote) }
                    if let detail = hit.secondaryText, detail != text { highlighted(detail).font(.footnote) }
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(WarmPaperColor.accentPrimary.opacity(hit == nil ? 0 : 0.08)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(WarmPaperColor.accentPrimary.opacity(hit == nil ? 0 : 1)))
        }
    }
}

private struct CaptionActiveLeaf<Content: View>: View {
    @ObservedObject var signal: CaptionRowActiveSignal
    let content: (Bool) -> Content

    var body: some View { content(signal.isActive) }
}

struct CaptionNodeRow: View, Equatable {
    let context: CaptionRowContext
    let node: ListenViewpoint
    let nodesSeekable: Bool
    let signal: CaptionRowActiveSignal
    let onJump: () -> Void
    let onOpenSheet: (Bool) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.signal === rhs.signal
            && lhs.node == rhs.node && lhs.nodesSeekable == rhs.nodesSeekable
    }

    @ViewBuilder var body: some View {
        if context.canHighlight {
            CaptionActiveLeaf(signal: signal, content: content)
        } else {
            content(false)
        }
    }

    @ViewBuilder private func content(_ isActive: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if nodesSeekable {
                Button {
                    // 第一百零五关：播放器有错误时不跳（不用 .disabled，避免连带挡掉长按打开句级底栏）。
                    guard !context.jumpBlocked else { return }
                    onJump()
                } label: {
                    nodeRowLabel(node: node, isActive: isActive)
                }
                .buttonStyle(.plain)
                .opacity(context.jumpBlocked ? 0.35 : 1)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        onOpenSheet(true)
                    }
                )
                .accessibilityIdentifier("player.reading.node.\(node.id)")
                .accessibilityValue(isActive ? "当前段" : "")
                // 第一百零五关：播放器有错误时轻点不跳，读屏不再说「轻点跳转」，改读既有错误句。
                .accessibilityHint(context.jumpHint)
                if isActive {
                    Button {
                        onOpenSheet(false)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                            .warmPaperControlTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("本句操作")
                    .accessibilityIdentifier("player.sentence.more.\(node.id)")
                }
            } else {
                nodeRowLabel(node: node, isActive: isActive)
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in onOpenSheet(true) })
                    .accessibilityIdentifier("player.reading.node.\(node.id)")
                    .accessibilityValue(isActive ? "当前段" : "")
                    .accessibilityHint("长按打开句级底栏")
            }
        }
        .padding(.vertical, 2)
        .background(
            isActive ? WarmPaperColor.bgSubtle : Color.clear,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    @ViewBuilder
    private func nodeRowLabel(node: ListenViewpoint, isActive: Bool) -> some View {
        let label = context.passage(node.viewpointText)
            .font(WarmPaperFont.readingBody())
            .foregroundStyle(WarmPaperColor.inkPrimary)
            .lineSpacing(6)
            .multilineTextAlignment(.leading)
        if let seconds = node.tStart, seconds.isFinite, seconds >= 0 {
            WarmPaperTimedRow(seconds: seconds, hasHours: context.hasHours, emphasized: isActive) { label }
        } else {
            label.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct CaptionLineRow: View, Equatable {
    let context: CaptionRowContext
    let index: Int
    let text: String
    let seekSeconds: Double?
    let formattedTime: String?
    let signal: CaptionRowActiveSignal
    let onJump: () -> Void
    let onOpenSheet: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context == rhs.context && lhs.signal === rhs.signal
            && lhs.index == rhs.index && lhs.text == rhs.text && lhs.seekSeconds == rhs.seekSeconds
            && lhs.formattedTime == rhs.formattedTime
    }

    @ViewBuilder var body: some View {
        if context.canHighlight {
            CaptionActiveLeaf(signal: signal, content: content)
        } else {
            content(false)
        }
    }

    #if DEBUG
    static var onRender: ((Int) -> Void)?
    #endif

    @ViewBuilder private func content(_ isActive: Bool) -> some View {
        #if DEBUG
        let _ = Self.onRender?(index)
        #endif
        if let seconds = seekSeconds {
            Button {
                // 第一百零五关：同分段，播放器有错误时不跳；长按仍可打开句级底栏。
                guard !context.jumpBlocked else { return }
                onJump()
            } label: {
                WarmPaperTimedRow(seconds: seconds, timeLabel: formattedTime, hasHours: context.hasHours, emphasized: isActive) {
                    context.passage(text)
                        .font(WarmPaperFont.readingBody())
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .lineSpacing(6)
                        .multilineTextAlignment(.leading)
                }
                .padding(.vertical, 4)
                .background {
                    if isActive {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(WarmPaperColor.bgSubtle)
                            .padding(.horizontal, -10)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    onOpenSheet()
                }
            )
            .opacity(context.jumpBlocked ? 0.35 : 1)
            .accessibilityIdentifier("player.reading.paragraph.\(index)")
            .accessibilityValue(isActive ? "当前段" : "")
            .accessibilityHint(context.jumpHint)
        } else if context.hasQuery {
            context.passage(text)
                .font(WarmPaperFont.readingBody())
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in onOpenSheet() })
                .accessibilityIdentifier("player.reading.paragraph.\(index)")
                .accessibilityHint("长按打开句级底栏")
        } else {
            Text(text)
                .font(WarmPaperFont.readingBody())
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in onOpenSheet() })
                .accessibilityIdentifier("player.reading.paragraph.\(index)")
                .accessibilityHint("长按打开句级底栏")
        }
    }
}

struct CaptionAutoFollowBridge: View {
    @ObservedObject var activeCaption: ActiveCaptionStore
    @ObservedObject var followUI: CaptionScrollFollowController.FollowUIState
    let controller: CaptionScrollFollowController
    let externalAutoFollowAllowed: Bool
    let choosingSpeed: Bool
    let isVisible: Bool
    let liveVisibility: CaptionPaneLiveVisibility
    let align: () -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: activeCaption.activeID) { _, _ in align() }
            .onChange(of: followUI.seekScrollToken) { _, _ in align() }
            .onChange(of: followUI.alignmentCheckToken) { _, _ in align() }
            .onChange(of: externalAutoFollowAllowed) { _, allowed in
                if allowed && controller.state.isFollowing && controller.state.needsAlignment { align() }
            }
            .onChange(of: choosingSpeed) { _, presented in if !presented { align() } }
            .onChange(of: isVisible) { _, visible in
                liveVisibility.generation += 1
                liveVisibility.isVisible = visible
                guard visible else { return }
                let generation = liveVisibility.generation
                DispatchQueue.main.async {
                    guard liveVisibility.generation == generation, liveVisibility.isVisible else { return }
                    align()
                }
            }
    }
}

private struct FloatingBackToCurrentBar: View {
    @ObservedObject var visibility: ActiveVisibilityPublisher
    @ObservedObject var activeCaption: ActiveCaptionStore
    @ObservedObject var followUI: CaptionScrollFollowController.FollowUIState
    let onReturn: (String) -> Void

    var body: some View {
        if let activeID = activeCaption.activeID, !followUI.isFollowing || !visibility.isVisible {
            Button(action: { onReturn(activeID) }) {
                Label("回到当前", systemImage: "arrow.up")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(WarmPaperColor.bgSurface, in: Capsule())
                    .overlay(Capsule().stroke(WarmPaperColor.cardBorder, lineWidth: 0.75))
                    .shadow(color: WarmPaperColor.inkPrimary.opacity(0.08), radius: 6, x: 0, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("player.reading.backToCurrent")
            .padding(.bottom, 8)
        }
    }
}

/// The same feedback stays reachable across the guide and transcript tabs.
private struct EpisodeSeekFeedbackBar: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let episode: Episode
    @ObservedObject var player: PlayerModel
    let availability: PlaybackAvailability
    let notice: String?
    let returnAnchor: EpisodeSeekReturnAnchor?
    let onReturnBack: () -> Void
    let onDismissReturnBack: () -> Void

    var body: some View {
        let usesVerticalStack = typeSize >= .xLarge
            || (notice != nil && returnAnchor != nil
                && ((notice?.count ?? 0) > 10 || (returnAnchor?.previousSeconds ?? 0) >= 3600))
        let layout = usesVerticalStack
            ? AnyLayout(VStackLayout(alignment: .center, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        layout {
            if let notice {
                Text(notice)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("player.seek.notice")
            }
            if let anchor = returnAnchor {
                HStack(spacing: 0) {
                    // 第八十三关：jumpReturnBack → performPolicySeek 在不可播时直接 return → 置灰禁用。
                    Button(action: onReturnBack) {
                        Label("回到刚才 \(listenClock(anchor.previousSeconds))", systemImage: "arrow.uturn.left")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            .minimumScaleFactor(0.85)
                            .padding(.leading, 14)
                            .padding(.trailing, 4)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        episode.unavailableReason != nil
                            || !availability.isPlayable
                            || player.errorText != nil
                            || !player.isCurrent(episode)
                    )
                    .opacity(
                        (
                            episode.unavailableReason == nil
                                && availability.isPlayable
                                && player.errorText == nil
                                && player.isCurrent(episode)
                        ) ? 1 : 0.35
                    )
                    // 第一百二十三关：仅 player.isCurrent(episode) 时采信 player.errorText；
                    // 避免在播放器不是本集时，把另一集的错误（甚至「请点「重新读取」」）念进本集「回到刚才」按钮。
                    .accessibilityLabel(
                        episode.unavailableReasonLabel
                            ?? (player.isCurrent(episode) ? player.errorText : nil)
                            ?? "回到刚才 \(listenClock(anchor.previousSeconds))"
                    )
                    .accessibilityIdentifier("player.seek.returnBack")

                    Button(action: onDismissReturnBack) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                            .warmPaperControlTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭回到刚才")
                    .accessibilityIdentifier("player.seek.returnBack.dismiss")
                }
                .background(WarmPaperColor.bgSurface, in: Capsule())
                .overlay(Capsule().stroke(WarmPaperColor.cardBorder, lineWidth: 0.75))
                .shadow(color: WarmPaperColor.inkPrimary.opacity(0.08), radius: 6, x: 0, y: 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(WarmPaperColor.bgPaper)
    }
}

// MARK: - 导读页（位于播放器下方，默认配合折叠播放器条）

private struct EpisodeGuidePane: View {
    let episode: Episode
    @ObservedObject var extracts: ExtractStore
    let readingVersions: ReadingAssetVersions?
    let canJump: Bool
    let onJumpViewpoint: (ListenViewpoint) -> Void

    @State private var summaryExpanded = false

    var body: some View {
        let packet = episode.allowsExtraction ? extracts.packet(for: episode.mediaKey) : nil
        let summaryText: String? = {
            guard let packet else { return nil }
            return ExtractDisplay.guideHeadlineSummary(packet)
        }()

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if episode.pendingTranscript != nil {
                    VStack(spacing: 8) {
                        Text(episode.isTextReading ? "本篇导读尚未生成" : "本集导读尚未生成")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                        Text(
                            episode.isTextReading
                                ? "试听稿暂时没有导读，可切回「正文」查看试听稿。"
                                : "试听稿暂时没有导读，可切回「字幕」查看试听稿。"
                        )
                            .font(.system(size: 13))
                            .foregroundStyle(WarmPaperColor.inkTertiary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 44)
                    .accessibilityIdentifier("player.guide.pending")
                } else {
                    let visibleSummary = episode.isTextReading ? nil : summaryText
                    if let summary = visibleSummary {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(WarmPaperColor.accentPrimary)
                                    .frame(width: 5, height: 5)
                                Text("一句话导读")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(WarmPaperColor.inkSecondary)
                            }

                            Text(summary)
                                .font(WarmPaperFont.readingBody())
                                .foregroundStyle(WarmPaperColor.inkPrimary)
                                .lineSpacing(7)
                                .lineLimit(summaryExpanded || summary.count <= 90 ? nil : 4)
                                .fixedSize(horizontal: false, vertical: true)

                            if summary.count > 90 {
                                Button(summaryExpanded ? "收起" : "展开") {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        summaryExpanded.toggle()
                                    }
                                }
                                .font(.footnote)
                                .foregroundStyle(WarmPaperColor.accentPrimary)
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("player.guide.summary")
                        .padding(.bottom, 20)
                    }

                    ExtractDetailSection(
                        episode: episode,
                        extracts: extracts, readingVersions: readingVersions,
                        canJump: canJump, hasSummaryLine: visibleSummary != nil,
                        onJumpViewpoint: onJumpViewpoint
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, WarmPaperLayout.pageMargin)
            .padding(.vertical, 18)
        }
        .background(WarmPaperColor.bgPaper)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.guide.pane")
    }
}

// MARK: - 列表拖动与惯性滑动监控（供第 1 条防惯性误触 + 第 5 条停跟随）

private struct CaptionScrollMonitor: ViewModifier {
    let scrollController: CaptionScrollFollowController
    let isActive: Bool
    let onUserScroll: () -> Void

    @State private var settleTask: Task<Void, Never>?
    @State private var session = CaptionDragSessionGuard()
    @GestureState private var isTouching = false

    private func cancelScroll() {
        settleTask?.cancel()
        settleTask = nil
        session.cancelSession()
        scrollController.setScrolling(false)
    }

    func body(content: Content) -> some View {
        monitored(content)
            .onChange(of: isActive) { _, active in if !active { cancelScroll() } }
            .onDisappear(perform: cancelScroll)
    }

    @ViewBuilder
    private func monitored(_ content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, newPhase in
                guard isActive else { return }
                switch newPhase {
                case .interacting:
                    scrollController.setScrolling(true)
                    onUserScroll()
                case .decelerating:
                    scrollController.setScrolling(true)
                default:
                    scrollController.setScrolling(false)
                }
            }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .updating($isTouching) { _, touching, _ in touching = true }
                    .onChanged { _ in
                        guard isActive, session.handleChanged() else { return }
                        settleTask?.cancel()
                        scrollController.setScrolling(true)
                        onUserScroll()
                    }
                    .onEnded { value in
                        guard isActive, session.dragSessionActive else { return }
                        session.endSession()
                        let generation = session.settleGeneration
                        let inertia = abs(value.predictedEndTranslation.height - value.translation.height)
                        let delayNs: UInt64 = inertia > 24 ? 450_000_000 : 120_000_000
                        settleTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: delayNs)
                            guard !Task.isCancelled, session.canSettle(generation) else { return }
                            scrollController.setScrolling(false)
                            settleTask = nil
                        }
                    }
            )
            .onChange(of: isTouching) { _, touching in
                if !touching && session.dragSessionActive { cancelScroll() }
            }
        }
    }
}

/// 引用类型，异步补滚执行时读取的是最新可见性，不受排队时 View 值捕获影响。
final class CaptionPaneLiveVisibility {
    var isVisible = false
    var generation = 0
}
