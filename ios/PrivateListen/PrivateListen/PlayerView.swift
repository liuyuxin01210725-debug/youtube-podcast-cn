import SwiftUI
import UIKit

struct PlayerView: View {
    private let routeEpisode: Episode
    private let opensPaused: Bool
    private let player: PlayerModel
    private let onPlayedEpisodeExit: () -> Void
    private let picksDismissStore = ListenPicksDismissStore()

    @Environment(\.dismiss) private var dismiss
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
    @State private var sentenceSheetSourceNode: ListenViewpoint?
    @State private var tapGuard = EpisodeSentenceTapGuard()
    @State private var pickRefusalMessage: String?
    @State private var picksDismissed = false
    @State private var seekNotice: (id: UUID, text: String)?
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
    @State private var showEpisodeInfo = false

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
        var pending: PendingTranscriptReference?
        var packetStatus: PacketStatus?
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
                    isVisible: selectedTab == .captions,
                    isFinished: library.isFinished(episode),
                    recordsOnOpen: !isPassiveOpen && episode.unavailableReason == nil,
                    picksDismissed: picksDismissed,
                    pickRefusalMessage: pickRefusalMessage,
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if seekNotice != nil || returnAnchor != nil {
                    EpisodeSeekFeedbackBar(
                        episode: episode, player: player, notice: seekNotice?.text, returnAnchor: returnAnchor,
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
        .onChange(of: selectedTab) { _, newTab in
            manualChromeExpanded = false
            if newTab != .captions {
                isEditingListenNote = false
            }
        }
        .onChange(of: isChromeExpanded) { _, expanded in
            if expanded, let error = player.errorText, seekNotice?.text == error {
                seekNotice = nil
            }
        }
        .onChange(of: episode.mediaKey) { _, newKey in
            picksDismissed = picksDismissStore.isDismissed(mediaKey: newKey)
            pickRefusalMessage = nil
            seekNotice = nil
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
                if episode.pendingTranscript == nil {
                    Button {
                        extracts.toggleStar(episode: episode)
                    } label: {
                        let starred = extracts.isStarred(episode.id)
                        Image(systemName: starred ? "star.fill" : "star")
                            .foregroundStyle(starred ? WarmPaperColor.accentPrimary : WarmPaperColor.inkPrimary)
                    }
                    .accessibilityLabel(extracts.isStarred(episode.id) ? "取消星标" : "星标")
                }

                Menu {
                    Button(episode.isTextReading ? "本篇信息" : "本集信息") {
                        showEpisodeInfo = true
                    }
                    // 第七十九关：performPolicySeek 在不可用 / 音频未落地 / 播放器错误时直接 return → 置灰禁用；播放逻辑不变。
                    Button("从头播放") {
                        performPolicySeek(to: 0, intent: .explicitPlayFromHere, ignoreScrollLock: true)
                    }
                    .disabled(
                        episode.unavailableReason != nil
                            || !episode.isPlayableNow
                            || player.errorText != nil
                            || !player.isCurrent(episode)
                    )
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                }
                .accessibilityLabel(episode.isTextReading ? "本篇更多" : "本集更多")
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
                                pending: episode.pendingTranscript, packetStatus: extracts.packet(for: episode.mediaKey)?.status)) {
            await watchReading(for: episode)
        }
        .onDisappear {
            viewActive = false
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
                canPlayFromHere: episode.unavailableReason == nil
                    && episode.isPlayableNow
                    && player.errorText == nil
                    && player.isCurrent(episode),
                // 第一百二十二关：仅 player.isCurrent(episode) 时采信 player.errorText；
                // 避免在播放器还没切到本集时，把上一集错误（甚至「请点「重新读取」」）念进本集句级底栏。
                playFromHereBlockedReason: episode.unavailableReasonLabel
                    ?? (player.isCurrent(episode) ? player.errorText : nil),
                onPlayFromHere: { _ in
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

        guard let target = decision.targetSeconds else { return }
        let requestedEpisode = episode
        seekNotice = nil
        player.seek(
            to: target,
            autoplay: decision.shouldAutoplay,
            waitForPlaybackAdvance: true,
            keepTransportRunning: decision.shouldAutoplay && intent != .explicitPlayFromHere
        ) { landed in
            guard viewActive, episode.matchesMedia(requestedEpisode), player.isCurrent(requestedEpisode) else { return }
            guard let landed else {
                handleSeekFailure()
                return
            }
            seekNotice = (UUID(), "已定位到 \(listenClock(landed))")
            updateReturnAnchor(decision.returnAnchor)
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
        guard canJumpPoint(node, in: reading),
              let seconds = node.tStart else { return }
        performPolicySeek(to: seconds, intent: .tapJump, ignoreScrollLock: ignoreScrollLock)
    }

    private func canJumpPoint(_ node: ListenViewpoint, in reading: PlayerReading) -> Bool {
        guard player.isCurrent(episode), let audio = reading.audio, let packet = reading.packet,
              extracts.packet(for: episode.mediaKey)?.status != .stale else { return false }
        let refusal = PointListening.currentRefusal(
            row: node, index: reading.index, packet: packet, episode: episode, audio: audio,
            knownTranscriptHash: extracts.lastObservedTranscriptHash(for: episode) ?? reading.transcriptBodyHash
        )
        if refusal != nil {
            extracts.load(episode: episode)
        }
        return refusal == nil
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
        // 第八十五关：不可跳的「译稿」命中也滚到该句，避免点了无反应；可跳时仍先跳播。
        switch hit.kind {
        case .node(let node):
            if hit.canSeek, let reading, node.tStart != nil {
                jumpNode(node, in: reading, ignoreScrollLock: false)
            }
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
        sentenceSheetSourceNode = node
        let canPlay = node.tStart != nil && canJumpPoint(node, in: reading)
        sentenceSheet = EpisodeSentenceTarget(
            sentenceID: node.id,
            text: node.viewpointText,
            timeSeconds: node.tStart,
            originalText: reading.originalText(for: node),
            canPlayFromHere: canPlay,
            isTextReading: episode.isTextReading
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
            isTextReading: episode.isTextReading
        )
    }

    private func watchReading(for episode: Episode) async {
        func versions() -> [PlayerReading.AssetVersion?] {
            [PlayerReading.transcriptVersion(for: episode)]
                + [PointListening.indexFileName, "extract.json", "extract.live.json"].map {
                    PlayerReading.assetVersion($0, for: episode)
                }
        }
        var previous: [PlayerReading.AssetVersion?] = []
        while !Task.isCancelled {
            let snapshot = versions()
            if snapshot != previous {
                previous = snapshot
                reading = nil
                if sentenceSheetSourceNode != nil { sentenceSheet = nil }
                extracts.load(episode: episode)
                var loaded = await PlayerReading.load(episode, knownTranscriptHash: extracts.lastObservedTranscriptHash(for: episode))
                guard !Task.isCancelled else { return }
                guard snapshot == versions() else { continue }
                if extracts.packet(for: episode.mediaKey)?.status == .stale {
                    loaded.nodes = []
                    loaded.picks = []
                }
                reading = loaded
            }
            try? await Task.sleep(for: .seconds(1))
        }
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
    @Environment(\.dynamicTypeSize) private var typeSize
    let episode: Episode
    @ObservedObject var player: PlayerModel
    let reading: PlayerReading?
    let isVisible: Bool
    let isFinished: Bool
    let recordsOnOpen: Bool
    let picksDismissed: Bool
    let pickRefusalMessage: String?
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
    let onOpenNodeSheet: (ListenViewpoint, PlayerReading, Bool) -> Void
    let onOpenLineSheet: (Int, PlayerReading.Line, PlayerReading) -> Void
    let onSelectSearchHit: (EpisodeSearchHit) -> Void
    let onScrollToListenNote: () -> Void

    @EnvironmentObject private var listenNotes: ListenNoteStore
    @State private var noteScrollSettleTask: Task<Void, Never>?
    @State private var searchBarExpanded = false
    @State private var pendingSearchFocus = false
    @FocusState private var searchFieldFocused: Bool
    @State private var showDelayedLoading = false
    /// 正文页签可见性的实时记录：切回可见时排入的补滚若在执行前又被切走，用它丢弃过期补滚。
    @State private var liveVisibility = CaptionPaneLiveVisibility()
    @AppStorage("PrivateListen.dismissedCaptionTip") private var dismissedCaptionTip = false

    private func autoScrollIfNeeded(scroll: ScrollViewProxy, targetID: String?) {
        guard isVisible, !isSearching,
              followState.shouldAutoScroll(to: targetID),
              let targetID else { return }
        if followState.lastAutoScrolledID == nil && !player.isPlaying
            && (player.current <= 0.5 || followState.visibleNodeIDs.contains(targetID)) {
            followState.markAutoScrolled(targetID)
            return
        }
        withAnimation {
            scroll.scrollTo(targetID, anchor: .center)
        }
        followState.markAutoScrolled(targetID)
    }

    private var activeCaptionID: String? {
        guard let reading, let audio = reading.audio else { return nil }
        return reading.activeCaptionAnchor(
            at: player.current,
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
    /// `episode.unavailableReason == nil, episode.isPlayableNow, player.isCurrent(episode)`。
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

    private var searchHits: [EpisodeSearchHit] {
        guard let reading, isSearching else { return [] }
        return EpisodeTranscriptSearch.search(
            query: searchQuery,
            nodes: reading.nodes,
            lines: reading.lines,
            canSeekNodes: canSeekNodes && !captionJumpBlocked,
            canSeekLines: canSeekLines && !captionJumpBlocked,
            paragraphByNodeID: reading.paragraphByNodeID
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
        VStack(spacing: 0) {
            if episode.pendingTranscript == nil {
                captionToolbar
            }
            ScrollViewReader { scroll in
                ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let reference = episode.pendingTranscript, episode.unavailableReason == nil {
                        PendingTranscriptSection(
                            episodeID: episode.id,
                            audioURL: episode.audioURL,
                            reference: reference,
                            isTextReading: episode.isTextReading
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
                        if showDelayedLoading {
                            Text(episode.isTextReading ? "正在载入正文…" : "正在载入字幕…")
                                .font(.system(size: 14))
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 36)
                        }
                    }

                    if !isSearching {
                        Rectangle()
                            .fill(WarmPaperColor.lineHairline)
                            .frame(height: 0.5)
                            .padding(.top, 10)
                        ListenNoteSection(
                            episodeId: episode.id,
                            isFinished: isFinished,
                            isTextReading: episode.isTextReading,
                            recordsOnOpen: recordsOnOpen,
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
                liveVisibility.generation += 1
                liveVisibility.isVisible = false
            }
            .onChange(of: activeCaptionID) { _, newID in
                autoScrollIfNeeded(scroll: scroll, targetID: newID)
            }
            .onChange(of: isVisible) { _, visible in
                // 每次切换页签都让此前排队的补滚永久失效（包括切走后又切回）。
                liveVisibility.generation += 1
                liveVisibility.isVisible = visible
                guard visible else { return }
                let scheduled = liveVisibility
                let generation = scheduled.generation
                DispatchQueue.main.async {
                    // 读实时状态，而不是排队时捕获的 isVisible；过期或已切走则不滚动、不标记。
                    guard scheduled.generation == generation, scheduled.isVisible else { return }
                    autoScrollIfNeeded(scroll: scroll, targetID: activeCaptionID)
                }
            }
            .onAppear {
                liveVisibility.isVisible = isVisible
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
                let anchor = reading?.captionAnchor(for: targetID) ?? targetID
                DispatchQueue.main.async {
                    withAnimation {
                        scroll.scrollTo(anchor, anchor: .center)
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
    }

    // MARK: - 轻量字幕工具行与本集搜词

    @ViewBuilder
    private var captionToolbar: some View {
        VStack(spacing: 0) {
            if searchBarExpanded || !searchQuery.isEmpty {
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                        TextField(episode.isTextReading ? "在本篇正文中搜词" : "在本集字幕中搜词", text: $searchQuery)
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
                                searchQuery = ""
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
                        searchQuery = ""
                        pendingSearchFocus = false
                        searchFieldFocused = false
                        withAnimation(.easeInOut(duration: 0.16)) {
                            searchBarExpanded = false
                        }
                    }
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
                        Text(episode.isTextReading ? "正文" : "本集译稿")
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
                                searchBarExpanded = true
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
        let hits = searchHits
        return LazyVStack(alignment: .leading, spacing: 10) {

            if hits.isEmpty {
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
                        searchBarExpanded = false
                        onSelectSearchHit(hit)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if let seconds = hit.timeSeconds, hit.canSeek {
                                    Text(listenClock(seconds))
                                        .font(WarmPaperFont.timecode())
                                        .foregroundStyle(WarmPaperColor.accentPrimary)
                                } else {
                                    Text(episode.isTextReading ? "正文" : "译稿")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(WarmPaperColor.inkSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            Text(hit.text)
                                .font(.subheadline)
                                .foregroundStyle(WarmPaperColor.inkPrimary)
                                .lineSpacing(4)
                                .multilineTextAlignment(.leading)
                            if let secondary = hit.secondaryText {
                                Text(secondary)
                                    .font(.footnote)
                                    .foregroundStyle(WarmPaperColor.inkSecondary)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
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
                                    || !episode.isPlayableNow
                                    || player.errorText != nil
                                    || !player.isCurrent(episode)
                            )
                    )
                    .opacity(
                        (
                            !hit.canSeek
                                || (
                                    episode.unavailableReason == nil
                                        && episode.isPlayableNow
                                        && player.errorText == nil
                                        && player.isCurrent(episode)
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
                        WarmPaperTimedRow(seconds: pick.tStart, emphasized: true) {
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
                            || !episode.isPlayableNow
                            || player.errorText != nil
                            || !player.isCurrent(episode)
                    )
                    .opacity(
                        (
                            episode.unavailableReason == nil
                                && episode.isPlayableNow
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
        let nodes = reading.standaloneNodes
        let hasNodes = !nodes.isEmpty
        let hasLines = !reading.lines.isEmpty
        let currentID = activeCaptionID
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
            isTextReading: episode.isTextReading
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
                let isActive = node.id == currentID
                HStack(alignment: .top, spacing: 6) {
                    if nodesSeekable {
                        Button {
                            // 第一百零五关：播放器有错误时不跳（不用 .disabled，避免连带挡掉长按打开句级底栏）。
                            guard !captionJumpBlocked else { return }
                            onJumpNode(node, reading)
                        } label: {
                            nodeRowLabel(node: node, isActive: isActive)
                        }
                        .buttonStyle(.plain)
                        .opacity(captionJumpBlocked ? 0.35 : 1)
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                                onOpenNodeSheet(node, reading, true)
                            }
                        )
                        .accessibilityIdentifier("player.reading.node.\(node.id)")
                        .accessibilityValue(isActive ? "当前段" : "")
                        // 第一百零五关：播放器有错误时轻点不跳，读屏不再说「轻点跳转」，改读既有错误句。
                        .accessibilityHint(captionJumpHint)

                        if isActive {
                            Button {
                                onOpenNodeSheet(node, reading, false)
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
                            .onLongPressGesture(minimumDuration: 0.45) {
                                onOpenNodeSheet(node, reading, true)
                            }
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
                .id(node.id)
                .onAppear { followState.nodeAppeared(node.id) }
                .onDisappear { followState.nodeDisappeared(node.id) }
            }
        }

        if hasLines {
            if hasNodes {
                Text(episode.isTextReading ? "全文" : "中文译稿")
                    .font(WarmPaperFont.sectionHeader())
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .padding(.top, 10)
            }
            ForEach(Array(reading.lines.enumerated()), id: \.offset) { index, line in
                let anchor = "paragraph-\(index)"
                let isActive = currentID == anchor
                if linesSeekable, let seconds = line.seekSeconds {
                    Button {
                        // 第一百零五关：同分段，播放器有错误时不跳；长按仍可打开句级底栏。
                        guard !captionJumpBlocked else { return }
                        onJumpLine(line, reading)
                    } label: {
                        WarmPaperTimedRow(seconds: seconds, emphasized: isActive) {
                            Text(line.displayText)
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
                            onOpenLineSheet(index, line, reading)
                        }
                    )
                    .opacity(captionJumpBlocked ? 0.35 : 1)
                    .id(anchor)
                    .onAppear { followState.nodeAppeared(anchor) }
                    .onDisappear { followState.nodeDisappeared(anchor) }
                    .accessibilityIdentifier("player.reading.paragraph.\(index)")
                    .accessibilityValue(isActive ? "当前段" : "")
                    .accessibilityHint(captionJumpHint)
                } else {
                    Text(line.displayText)
                        .font(WarmPaperFont.readingBody())
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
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
            VStack(spacing: 8) {
                Text(episode.isTextReading ? "这篇暂未提供同步正文" : "这期暂未提供字幕")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .multilineTextAlignment(.center)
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
            .accessibilityIdentifier("player.reading.empty")
        }
    }

    @ViewBuilder
    private func nodeRowLabel(node: ListenViewpoint, isActive: Bool) -> some View {
        let label = Text(node.viewpointText)
            .font(WarmPaperFont.readingBody())
            .foregroundStyle(WarmPaperColor.inkPrimary)
            .lineSpacing(6)
            .multilineTextAlignment(.leading)
        if let seconds = node.tStart, seconds.isFinite, seconds >= 0 {
            WarmPaperTimedRow(seconds: seconds, emphasized: isActive) { label }
        } else {
            label.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // 「回到当前」只滚动正文，不改变收听位置。
    @ViewBuilder
    private func floatingReturnBar(scroll: ScrollViewProxy) -> some View {
        if !isSearching, let activeID = activeCaptionID,
           followState.showsBackToCurrentButton(activeID: activeID) {
            Button {
                followState.returnToCurrent()
                withAnimation {
                    scroll.scrollTo(activeID, anchor: .center)
                }
                followState.markAutoScrolled(activeID)
            } label: {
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
                            || !episode.isPlayableNow
                            || player.errorText != nil
                            || !player.isCurrent(episode)
                    )
                    .opacity(
                        (
                            episode.unavailableReason == nil
                                && episode.isPlayableNow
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
    let onJumpViewpoint: (ListenViewpoint) -> Void

    @State private var summaryExpanded = false

    var body: some View {
        let packet = extracts.packet(for: episode.mediaKey)
        let summaryText: String? = {
            guard let packet else { return nil }
            return ExtractDisplay.guideHeadlineSummary(packet)
        }()

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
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
                    }

                    ExtractDetailSection(
                        episode: episode,
                        extracts: extracts,
                        hasSummaryLine: visibleSummary != nil,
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

/// 引用类型，异步补滚执行时读取的是最新可见性，不受排队时 View 值捕获影响。
final class CaptionPaneLiveVisibility {
    var isVisible = false
    var generation = 0
}
