import SwiftUI
import UIKit

/// 单集页顶部的播放器与页签区：
/// - 字幕页展开播放器；导读等其它页收成一条折叠条（支持快退 15s 与手动展开）。
/// - 软键盘弹起时临时收窄为折叠条，不打断播放，不重置进度和倍速。
struct EpisodePlayerChromeView: View {
    let episode: Episode
    @ObservedObject var player: PlayerModel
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

    @State private var dragging = false
    @State private var scrub = 0.0

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                if isExpanded {
                    expandedHeader
                    expandedControls
                } else {
                    collapsedBar
                }

                if episode.pendingTranscript != nil {
                    Text("中文原音／自动识别／未人审")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityIdentifier("player.pendingTranscript.label")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 10)

            EpisodeTabBar(visibleTabs: visibleTabs, selectedTab: $selectedTab)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)

            Divider()
        }
        .background(.regularMaterial)
    }

    private var expandedHeader: some View {
        VStack(spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title)
                        .font(.headline)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text(episode.dateLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        contentStatusRow
                        if EpisodeMarkFinishedPolicy.showsExpandedDoneLabel(
                            isFinished: isFinished,
                            isChromeExpanded: isExpanded
                        ) {
                            Text(EpisodeMarkFinishedPolicy.doneBadgeText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("player.markFinished.done")
                        }
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if canManuallyCollapse {
                    Button(action: onToggleManualExpand) {
                        Image(systemName: "chevron.up.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起播放器")
                    .accessibilityIdentifier("player.chrome.collapse")
                }
            }
        }
    }

    private var contentStatusRow: some View {
        let status = EpisodeContentStatus.resolve(episode: episode)
        return HStack(spacing: 4) {
            Text(status.primaryLabel)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .accessibilityIdentifier("player.contentStatus")
            Text("·")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(status.detailLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("player.contentStatus.review")
        }
        .lineLimit(1)
    }

    private var collapsedBar: some View {
        HStack(spacing: 8) {
            Image(uiImage: ArtworkImage.uiImage(for: episode))
                .resizable()
                .scaledToFill()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(listenClock(player.current))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("player.elapsed")
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(player.speed.label)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("player.collapsed.speed")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                player.skip(-15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.body.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(transportDisabled)
            .accessibilityIdentifier("player.skip.back")
            .accessibilityLabel("后退 15 秒")

            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 32))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(transportDisabled)
            .accessibilityIdentifier("player.transport")
            .accessibilityLabel(transportAccessibilityLabel)

            Button(action: onToggleManualExpand) {
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开播放器")
            .accessibilityIdentifier("player.chrome.expand")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.chrome.collapsed")
    }

    private var expandedControls: some View {
        VStack(spacing: 8) {
            VStack(spacing: 4) {
                Slider(
                    value: Binding(
                        get: { min(max(0, dragging ? scrub : player.current), sliderUpper) },
                        set: { scrub = $0 }
                    ),
                    in: 0...sliderUpper,
                    onEditingChanged: { editing in
                        if editing {
                            scrub = player.current
                            dragging = true
                        } else {
                            dragging = false
                            player.seek(to: scrub)
                        }
                    }
                )
                .accessibilityLabel("播放进度")
                .accessibilityIdentifier("player.timeline.slider")
                .disabled(episode.unavailableReason != nil)

                HStack {
                    Text(listenClock(dragging ? scrub : player.current))
                        .accessibilityIdentifier("player.elapsed")
                    Spacer()
                    Text(player.duration > 0 ? listenClock(player.duration) : episode.durationLabel)
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if let reading, !reading.nodes.isEmpty {
                timelineNodes(reading)
            }

            if let continueCaption {
                Text(continueCaption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 32) {
                Button { player.skip(-15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player.skip.back")
                .accessibilityLabel("后退 15 秒")

                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 50))
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player.transport")
                .accessibilityLabel(transportAccessibilityLabel)

                Button { player.skip(15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player.skip.forward")
                .accessibilityLabel("前进 15 秒")
            }
            .buttonStyle(.plain)
            .disabled(transportDisabled)

            Picker("倍速", selection: Binding(
                get: { player.speed },
                set: { player.setSpeed($0) }
            )) {
                ForEach(ListenSpeed.allCases) { speed in
                    Text(speed.label).tag(speed)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("倍速")
            .accessibilityIdentifier("player.speed")

            if let errorText = episode.unavailableReason?.rawValue ?? player.errorText {
                VStack(spacing: 6) {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重新检查", action: onRetry)
                        .font(.footnote.weight(.medium))
                }
            }

            if EpisodeMarkFinishedPolicy.showsActionCapsule(
                isFinished: isFinished,
                isChromeExpanded: isExpanded,
                isKeyboardVisible: isKeyboardVisible
            ) {
                VStack(spacing: 6) {
                    Button(action: onRequestMarkFinished) {
                        Text(EpisodeMarkFinishedPolicy.buttonTitle(isMarking: isMarkingFinished))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 20)
                            .frame(minWidth: 160, minHeight: 44)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isMarkingFinished)
                    .padding(.horizontal, 8)
                    .accessibilityIdentifier("player.markFinished")

                    if let markFinishedError {
                        Text(markFinishedError)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("player.markFinished.error")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.chrome.expanded")
    }

    private func timelineNodes(_ reading: PlayerReading) -> some View {
        let activeID = activeNodeID(in: reading)
        return ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(reading.nodes) { node in
                    let isActive = node.id == activeID
                    Button {
                        onJumpNode(node, reading)
                    } label: {
                        Label(listenClock(node.tStart ?? 0), systemImage: "diamond.fill")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 32)
                            .background(
                                (isActive ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                            onOpenNodeSheet(node, reading)
                        }
                    )
                    .accessibilityLabel("\(listenClock(node.tStart ?? 0))，\(node.viewpointText)")
                    .accessibilityValue(isActive ? "当前段" : "")
                    .accessibilityIdentifier("player.timeline.node.\(node.id)")
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func activeNodeID(in reading: PlayerReading) -> String? {
        guard let audio = reading.audio else { return nil }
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

    private var sliderUpper: Double {
        player.duration > 1 ? player.duration : max(episode.durationSec ?? 0, 1)
    }

    private var transportDisabled: Bool {
        player.errorText != nil || episode.unavailableReason != nil
    }

    private var transportAccessibilityLabel: String {
        player.isPlaying ? "暂停" : (continueCaption == nil ? "播放" : "继续听")
    }

    private var continueCaption: String? {
        guard player.errorText == nil, !player.isPlaying else { return nil }
        let position = player.current
        guard position > 5 else { return nil }
        if player.duration > 1, position >= player.duration - 15 { return nil }
        return "继续听 · \(listenClock(position))"
    }
}

struct EpisodeTabBar: View {
    let visibleTabs: [EpisodeContentTab]
    @Binding var selectedTab: EpisodeContentTab

    var body: some View {
        HStack(spacing: 8) {
            ForEach(visibleTabs) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    Text(tab.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(tab.accessibilityIdentifier)
                .accessibilityValue(isSelected ? "已选中" : "")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.tabs")
    }
}
