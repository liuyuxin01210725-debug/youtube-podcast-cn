import SwiftUI
import UIKit

/// 单集页顶部的播放器与页签区（浅色暖纸极简版）：
/// - 字幕页展开播放器；导读或键盘弹起时收成单行折叠条（支持快退 15s 与手动展开）。
/// - 展开态控制区压成「细进度条 + 单行 5 槽位控制栏」，去掉菱形时间芯片、四档倍速条与暂停态跳动行。
struct EpisodePlayerChromeView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let episode: Episode
    @ObservedObject var player: PlayerModel
    let availability: PlaybackAvailability
    let reading: PlayerReading?
    let visibleTabs: [EpisodeContentTab]
    @Binding var selectedTab: EpisodeContentTab
    let isExpanded: Bool
    let canManuallyCollapse: Bool
    let isFinished: Bool
    let isKeyboardVisible: Bool
    let isMarkingFinished: Bool
    let markFinishedError: String?
    let onToggleManualExpand: () -> Void
    let onRequestMarkFinished: () -> Void
    let onJumpNode: (ListenViewpoint, PlayerReading) -> Void
    let onOpenNodeSheet: (ListenViewpoint, PlayerReading) -> Void
    let onRetry: () -> Void
    @Binding var page: Int
    @Binding var pageReady: Bool
    @Binding var choosingSpeed: Bool
    let onScrubSeek: (Double) -> Void

    private func valid(_ target: PlayerModel.MediaSnapshot) -> Bool {
        pageReady && !transportDisabled && player.isCurrent(episode) && episode.isPlayableNow
            && player.accepts(target, page: page)
    }


    private var displayParts: EpisodeDisplayFormatter.DisplayParts {
        EpisodeDisplayFormatter.clean(title: episode.title, explicitShow: episode.show)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                if isExpanded {
                    expandedHeader
                    expandedControls
                } else {
                    collapsedBar
                }

                if episode.pendingTranscript != nil {
                    Text("中文原音 · 机器转写 · 尚未人工核对")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityIdentifier("player.pendingTranscript.label")
                }
            }
            .padding(.horizontal, WarmPaperLayout.pageMargin)
            .padding(.top, 6)
            .padding(.bottom, 10)

            EpisodeTabBar(
                visibleTabs: visibleTabs,
                selectedTab: $selectedTab,
                isTextReading: episode.isTextReading
            )
        }
        .background(WarmPaperColor.bgPaper)
    }

    // MARK: - 展开态抬头（封面 + 宋体 2-3 行完整标题 + 零状态跳动）

    private var expandedHeader: some View {
        HStack(alignment: .top, spacing: 14) {
            if !typeSize.isAccessibilitySize {
                WarmPaperArtwork(episode: episode, size: 64, cornerRadius: 10)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(displayParts.title)
                    .font(WarmPaperFont.playerExpandedTitle())
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .lineSpacing(4)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 3)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if !subtitleLine.isEmpty {
                    Text(subtitleLine)
                        .font(WarmPaperFont.meta())
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if canManuallyCollapse {
                Button(action: onToggleManualExpand) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .warmPaperControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起播放器")
                .accessibilityIdentifier("player.chrome.collapse")
            }
        }
    }

    private var subtitleLine: String {
        var parts: [String] = []
        if let show = displayParts.show, show != "未分类" {
            parts.append(show)
        }
        if let shortDate = EpisodeDisplayFormatter.shortDateLabel(episode.createdAt) {
            parts.append(shortDate)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 折叠态播放条

    private var collapsedBar: some View {
        HStack(spacing: 4) {
            if typeSize < .xxLarge {
                WarmPaperArtwork(episode: episode, size: 42, cornerRadius: 8)
                    .padding(.trailing, 6)
            }

            Text(displayParts.title)
                .font(.subheadline.weight(.medium))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                player.skip(-15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .warmPaperControlTarget()
            }
            .buttonStyle(.plain)
            .disabled(transportDisabled)
            // 第一百一十七关：plain 样式自定义颜色按钮仅 .disabled 不会变灰；挡住时 0.35，可用时 1。
            .opacity(transportDisabled ? 0.35 : 1)
            .accessibilityIdentifier("player.skip.back")
            .accessibilityLabel(skipAccessibilityLabel("后退 15 秒"))

            Button {
                player.toggle()
            } label: {
                Image(systemName: isCurrentPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WarmPaperColor.bgSurface)
                    .frame(width: 34, height: 34)
                    .background(WarmPaperColor.accentPrimary, in: Circle())
                    .warmPaperControlTarget()
            }
            .buttonStyle(.plain)
            .disabled(transportDisabled)
            .opacity(transportDisabled ? 0.35 : 1)
            .accessibilityIdentifier("player.transport")
            .accessibilityLabel(transportAccessibilityLabel)

            Button(action: onToggleManualExpand) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
                    .warmPaperControlTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开播放器")
            .accessibilityIdentifier("player.chrome.expand")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.chrome.collapsed")
    }

    // MARK: - 展开态控制区（2 层：细进度条 + 单行 5 槽位极简控制栏）

    private var expandedControls: some View {
        VStack(spacing: 10) {
            PlayerProgressSection(clock: player.clock, player: player, episode: episode, page: page,
                                  transportDisabled: transportDisabled, scrubberAccessibilityLabel: scrubberAccessibilityLabel,
                                  valid: valid, onScrubSeek: onScrubSeek)

            HStack(spacing: 0) {
                // 槽位 1：轻量「标为已听完」/「已听完」
                markFinishedSlot
                    .frame(minWidth: 44, maxWidth: .infinity, alignment: .leading)

                // 槽位 2：后退 15 秒
                Button { player.skip(-15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(transportDisabled)
                .opacity(transportDisabled ? 0.35 : 1)
                .accessibilityIdentifier("player.skip.back")
                .accessibilityLabel(skipAccessibilityLabel("后退 15 秒"))

                Spacer(minLength: 4)
                    .frame(maxWidth: 14)

                // 槽位 3：52×52pt 砖红实心大圆主播放/暂停钮
                Button { player.toggle() } label: {
                    Image(systemName: isCurrentPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(WarmPaperColor.bgSurface)
                        .frame(width: 52, height: 52)
                        .background(WarmPaperColor.accentPrimary, in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(transportDisabled)
                .opacity(transportDisabled ? 0.35 : 1)
                .accessibilityIdentifier("player.transport")
                .accessibilityLabel(transportAccessibilityLabel)

                Spacer(minLength: 4)
                    .frame(maxWidth: 14)

                // 槽位 4：前进 15 秒
                Button { player.skip(15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(transportDisabled)
                .opacity(transportDisabled ? 0.35 : 1)
                .accessibilityIdentifier("player.skip.forward")
                .accessibilityLabel(skipAccessibilityLabel("前进 15 秒"))

                // 槽位 5：单一倍速文字入口
                let target = player.snapshot(episode, page: page)
                let selected = player.isCurrent(episode) ? player.speed : player.expectedSpeed(episode)
                SpeedPicker(
                    choosingSpeed: $choosingSpeed, selected: selected, transportDisabled: transportDisabled,
                    blockedReason: episode.unavailableReasonLabel ?? currentPlayerError ?? "本集正在准备",
                    select: { choice in
                        guard valid(target) else { return }
                        player.setSpeed(choice, target: target, page: page)
                    },
                    cycle: {
                        guard valid(target) else { return }
                        player.setSpeed(player.speed.next, target: target, page: page)
                    }
                )
                .id(target)
            }

            if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {
                VStack(spacing: 6) {
                    Text(errorText)
                        .font(.footnote)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .multilineTextAlignment(.center)
                    // Unavailable media cannot be reverified here. Offer retry only for player errors.
                    if episode.unavailableReason == nil {
                        Button("重新读取", action: onRetry)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(WarmPaperColor.accentPrimary)
                    }
                }
            }

            if let markFinishedError {
                Text(markFinishedError)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WarmPaperColor.accentPrimary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("player.markFinished.error")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.chrome.expanded")
    }

    // 用互斥手势避免长按松手时再循环一次。选择器的本地状态随媒体和页面代次一起销毁。
    private struct SpeedPicker: View {
        @Binding var choosingSpeed: Bool
        let selected: ListenSpeed
        let transportDisabled: Bool
        let blockedReason: String
        let select: (ListenSpeed) -> Void
        let cycle: () -> Void
        @State private var presented = false

        var body: some View {
            Text(selected.label)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .foregroundStyle(WarmPaperColor.accentPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
                .gesture(
                    LongPressGesture(minimumDuration: 0.5).exclusively(before: TapGesture())
                        .onEnded { gesture in
                            switch gesture {
                            case .first: presented = true
                            case .second: cycle()
                            }
                        }
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { cycle() }
                .accessibilityAction(named: "选择倍速") { presented = true }
                .disabled(transportDisabled)
                .opacity(transportDisabled ? 0.35 : 1)
                .accessibilityLabel(transportDisabled ? blockedReason : "倍速 \(selected.label)")
                .accessibilityHint(transportDisabled ? "" : "轻点切换、长按直选")
                .accessibilityIdentifier("player.speed")
                .popover(isPresented: $presented) {
                    VStack(spacing: 0) {
                        ForEach(ListenSpeed.allCases) { choice in
                            Button {
                                presented = false
                                select(choice)
                            } label: {
                                HStack {
                                    Text(choice.label).monospacedDigit()
                                    Spacer()
                                    if choice == selected {
                                        Image(systemName: "checkmark").accessibilityHidden(true)
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(choice.label)
                            .accessibilityAddTraits(choice == selected ? .isSelected : [])
                        }
                    }
                    .frame(width: 132)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .presentationCompactAdaptation(.popover)
                    .onAppear { choosingSpeed = true }
                    .onDisappear { choosingSpeed = false }
                }
                .onChange(of: transportDisabled) { _, disabled in
                    if disabled { presented = false }
                }
        }
    }

    @ViewBuilder
    private var markFinishedSlot: some View {
        if EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(
            isFinished: isFinished,
            isChromeExpanded: isExpanded
        ) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                Text("已听完")
                    .font(.caption.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            }
            .foregroundStyle(WarmPaperColor.accentPrimary)
            .accessibilityIdentifier("player.markFinished.done")
        } else if EpisodeMarkFinishedPolicy.showsActionCapsule(
            isFinished: isFinished,
            isChromeExpanded: isExpanded,
            isKeyboardVisible: isKeyboardVisible
        ) {
            Button(action: onRequestMarkFinished) {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 14))
                    Text(isMarkingFinished ? "标记中…" : "标为已听完")
                        .font(.caption)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(WarmPaperColor.inkSecondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isMarkingFinished)
            .accessibilityLabel(EpisodeMarkFinishedPolicy.buttonTitle(isMarking: isMarkingFinished))
            .accessibilityIdentifier("player.markFinished")
        } else {
            Color.clear.frame(width: 68, height: 44)
        }
    }

    /// 第一百一十五关（同屏矛盾）：播放器当前集不是本集时（例如播放页刚打开未校验集、
    /// player.open 还在等异步 verifyEpisodeNow），顶栏标题已是本集 episode.title，
    /// 旧直接把 player.isPlaying / player.current / player.duration 画进图标、进度条与起止时间，
    /// 会把上一集的播放中图标、进度与时长错显示在本集上。
    /// 新：不是当前集时图标显示 play.fill、进度与已播时间归 0、总时长退回本集 episode.durationLabel；
    /// 切回本集后恢复原样。
    private var isCurrentPlaying: Bool {
        player.isCurrent(episode) && player.isPlaying
    }

    /// 第一百一十八关（同屏矛盾 / 读屏与屏幕不一致）：播放器当前集不是本集时（例如上一集报错
    /// 「这段音频打不开。」或「音频还在从 iCloud 下载…」，用户返回资料库点进未校验的本集，
    /// player.open 还在等异步 verifyEpisodeNow），player.errorText 仍是上一集的错误。
    /// 旧顶栏错误区与播控读屏直接读 player.errorText，会把上一集的错误文案、「重新读取」按钮和读屏原因错挂到本集。
    /// 新：仅 player.isCurrent(episode) 时采信 player.errorText；不是本集时只看本集 unavailableReason。
    private var currentPlayerError: String? {
        player.isCurrent(episode) ? player.errorText : nil
    }

    /// 第一百一十三关（同屏矛盾 / 点了没反应）：播放页出现时本集未校验，player.open 要等异步 verifyEpisodeNow，
    /// 这段时间播放器可能停在上一集。顶栏标题是本页 episode.title，但播放/暂停 toggle、快进退 skip、进度条 seek
    /// 都作用在播放器当前加载的内容上，会控制上一集（或没有内容时点了没反应），旧只看 errorText / unavailableReason。
    /// 新：与字幕正文（第一百零九关）、导读要点（第一百一十二关）同口径，播放器当前集不是本集时也禁用置灰。
    private var transportDisabled: Bool {
        player.errorText != nil || episode.unavailableReason != nil || !player.isCurrent(episode) || !pageReady || !availability.isPlayable
    }

    /// 第八十八关：播控禁用时读屏改读既有错误/不可用原因，避免仍说「播放」像还能点。
    /// 第一百一十六关（读屏与屏幕不一致）：播控因 !player.isCurrent(episode) 被禁用且无错误原因时，
    /// 屏幕图标已通过 isCurrentPlaying 显示 play.fill，旧回退仍读上一集的 player.isPlaying，会念「暂停」。
    /// 新：回退与启用态均改用 isCurrentPlaying，与屏幕图标保持同一口径。
    /// 第一百一十八关：仅 player.isCurrent(episode) 时读 player.errorText（currentPlayerError），不把上一集错误念给本集。
    private var transportAccessibilityLabel: String {
        if transportDisabled {
            return episode.unavailableReasonLabel
                ?? currentPlayerError
                ?? (isCurrentPlaying ? "暂停" : "播放")
        }
        return isCurrentPlaying ? "暂停" : "播放"
    }

    /// 第九十一关：快进退禁用时同样改读既有原因，避免仍说「后退/前进 15 秒」。
    private func skipAccessibilityLabel(_ enabledLabel: String) -> String {
        if transportDisabled {
            return episode.unavailableReasonLabel
                ?? currentPlayerError
                ?? enabledLabel
        }
        return enabledLabel
    }

    /// 第九十三关：进度条禁用时改读既有原因，避免仍说「播放进度」像还能拖。
    private var scrubberAccessibilityLabel: String {
        if transportDisabled {
            return episode.unavailableReasonLabel
                ?? currentPlayerError
                ?? "播放进度"
        }
        return "播放进度"
    }
}

enum ScrubberTouch {
    case idle, dragging, cancelled

    enum Change { case begin, move, ignore }

    mutating func change(disabled: Bool) -> Change {
        if disabled { self = .cancelled }
        switch self {
        case .idle:
            self = .dragging
            return .begin
        case .dragging: return .move
        case .cancelled: return .ignore
        }
    }

    mutating func cancel() {
        if self == .dragging { self = .cancelled }
    }

    mutating func end(disabled: Bool) -> Bool {
        defer { self = .idle }
        return self == .dragging && !disabled
    }
}

struct PlayerScrubState {
    var touch = ScrubberTouch.idle
    private(set) var dragging = false
    var scrub = 0.0
    private(set) var dragTarget: PlayerModel.MediaSnapshot?

    @MainActor
    func displayedCurrent(clock: PlaybackClock) -> Double {
        return dragging ? scrub : clock.seconds
    }

    mutating func begin(target: PlayerModel.MediaSnapshot, seconds: Double) {
        dragTarget = target
        scrub = seconds
        dragging = true
    }

    mutating func cancelScrub() {
        touch.cancel()
        dragging = false
        dragTarget = nil
    }

    mutating func finish(valid: (PlayerModel.MediaSnapshot) -> Bool, onSeek: (Double) -> Void) {
        let target = dragTarget
        cancelScrub()
        if let target, valid(target) { onSeek(scrub) }
    }
}

private struct PlayerProgressSection: View {
    @ObservedObject var clock: PlaybackClock
    @ObservedObject var player: PlayerModel
    let episode: Episode
    let page: Int
    let transportDisabled: Bool
    let scrubberAccessibilityLabel: String
    let valid: (PlayerModel.MediaSnapshot) -> Bool
    let onScrubSeek: (Double) -> Void
    @State private var state = PlayerScrubState()

    private var displayedCurrent: Double {
        guard player.isCurrent(episode) else { return 0 }
        return state.displayedCurrent(clock: clock)
    }

    private var displayedDurationLabel: String {
        (player.isCurrent(episode) && player.duration > 0)
            ? listenClock(player.duration)
            : episode.durationLabel
    }

    private var sliderUpper: Double {
        (player.isCurrent(episode) && player.duration > 1) ? player.duration : max(episode.durationSec ?? 0, 1)
    }

    private func cancelScrub() {
        state.cancelScrub()
    }

    var body: some View {
        VStack(spacing: 4) {
            WarmPaperScrubber(
                touch: $state.touch,
                value: Binding(
                    get: { min(max(0, displayedCurrent), sliderUpper) },
                    set: { state.scrub = $0 }
                ),
                upperBound: sliderUpper,
                // 第九十三关：与播控同一闸（含 errorText）；旧只闸 unavailableReason，
                // 下载失败/打不开时仍可拖，seek 早退无反馈。
                disabled: transportDisabled,
                onEditingChanged: { editing in
                    if editing {
                        state.begin(target: player.snapshot(episode, page: page), seconds: clock.seconds)
                    } else {
                        state.finish(valid: valid, onSeek: onScrubSeek)
                    }
                },
                onCancel: cancelScrub
            )
            .opacity(transportDisabled ? 0.4 : 1)
            .accessibilityLabel(scrubberAccessibilityLabel)
            .accessibilityIdentifier("player.timeline.slider")

            HStack {
                Text(listenClock(displayedCurrent))
                    .accessibilityIdentifier("player.elapsed")
                Spacer()
                Text(displayedDurationLabel)
            }
            .font(WarmPaperFont.timecode())
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .foregroundStyle(WarmPaperColor.inkSecondary)
        }
        .onChange(of: episode.mediaKey) { _, _ in cancelScrub() }
        .onChange(of: page) { _, _ in cancelScrub() }
        .onChange(of: transportDisabled) { _, disabled in
            if disabled { cancelScrub() }
        }
        .onDisappear(perform: cancelScrub)
    }
}

/// 3pt 暖灰细轨道 + 砖红已播段 + 14pt 轻影白圆滑块
private struct WarmPaperScrubber: View {
    @Binding var touch: ScrubberTouch
    @Binding var value: Double
    let upperBound: Double
    let disabled: Bool
    let onEditingChanged: (Bool) -> Void

    var onCancel: (() -> Void)? = nil
    @GestureState private var isTouching = false

    private func cancelDrag() {
        guard touch == .dragging else { return }
        onCancel?()
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let fraction = upperBound > 0 ? min(1, max(0, value / upperBound)) : 0
            let thumbX = width * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(WarmPaperColor.trackInactive)
                    .frame(height: 3)

                Capsule()
                    .fill(WarmPaperColor.accentPrimary)
                    .frame(width: max(0, thumbX), height: 3)

                Circle()
                    .fill(WarmPaperColor.bgSurface)
                    .frame(width: 14, height: 14)
                    .shadow(color: WarmPaperColor.inkPrimary.opacity(0.18), radius: 2, x: 0, y: 1)
                    .offset(x: min(max(0, thumbX - 7), width - 14))
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isTouching) { _, touching, _ in touching = true }
                    .onChanged { gesture in
                        switch touch.change(disabled: disabled) {
                        case .begin: onEditingChanged(true)
                        case .move: break
                        case .ignore: return
                        }
                        let ratio = min(1, max(0, gesture.location.x / width))
                        value = upperBound * ratio
                    }
                    .onEnded { gesture in
                        guard touch.end(disabled: disabled) else { onCancel?(); return }
                        let ratio = min(1, max(0, gesture.location.x / width))
                        value = upperBound * ratio
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 24)
        .onChange(of: disabled) { _, disabled in if disabled { cancelDrag() } }
        .onChange(of: isTouching, initial: true) { _, touching in
            // 系统中断可能没有 onEnded。两条结束路径均释放本次触摸，重复释放无副作用。
            if !touching {
                cancelDrag()
                touch = .idle
            }
        }
        .onDisappear(perform: cancelDrag)
    }
}

struct EpisodeTabBar: View {
    let visibleTabs: [EpisodeContentTab]
    @Binding var selectedTab: EpisodeContentTab
    var isTextReading: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(visibleTabs) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        VStack(spacing: 8) {
                            Text(tab.title(isTextReading: isTextReading))
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                                .foregroundStyle(isSelected ? WarmPaperColor.inkPrimary : WarmPaperColor.inkSecondary)
                            Rectangle()
                                .fill(isSelected ? WarmPaperColor.inkPrimary : Color.clear)
                                .frame(width: 28, height: 2)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(tab.accessibilityIdentifier)
                    .accessibilityValue(isSelected ? "已选中" : "")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, WarmPaperLayout.pageMargin)

            Rectangle()
                .fill(WarmPaperColor.lineHairline)
                .frame(height: 0.5)
        }
        .background(WarmPaperColor.bgPaper)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.tabs")
    }
}
