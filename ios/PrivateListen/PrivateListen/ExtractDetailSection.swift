import SwiftUI

/// 导读页「点段跳听」竖向时间线（去卡片墙，直落暖纸面）。
struct ExtractDetailSection: View {
    let episode: Episode
    @ObservedObject var extracts: ExtractStore
    var readingVersions: ReadingAssetVersions? = nil
    var canJump = true
    var hasSummaryLine: Bool = false
    var onJumpViewpoint: ((ListenViewpoint) -> Void)? = nil

    @EnvironmentObject private var pointStars: PointStarStore
    @State private var filterStarredOnly = false

    var body: some View {
        if let packet = extracts.packet(for: episode.mediaKey), ExtractDisplay.isShowable(packet) {
            PointListenTimeline(
                episode: episode,
                packet: packet,
                readingVersions: readingVersions,
                canJump: canJump,
                transcriptHash: extracts.lastObservedTranscriptHash(for: episode),
                filterStarredOnly: $filterStarredOnly,
                onRefusedJump: { extracts.loadAsync(episode: episode) },
                onJumpViewpoint: onJumpViewpoint
            )
        } else if !hasSummaryLine {
            Text(episode.isTextReading ? "这篇暂未提供导读" : "这期暂未提供导读")
                .font(WarmPaperFont.listTitle())
                .foregroundStyle(WarmPaperColor.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 44)
                .padding(.bottom, 24)
                .accessibilityIdentifier("player.guide.empty")
        }
    }
}

/// 提炼包文件变动不一定改变选中的 packet，不能只等 .task(id:) 重启。
@MainActor
func verifyGuideUntilStable<T>(isCurrent: () -> Bool, attempt: () async -> T?) async -> T? {
    var delay = 100
    while !Task.isCancelled, isCurrent() {
        let result = await attempt()
        guard !Task.isCancelled, isCurrent() else { return nil }
        if let result { return result }
        do {
            try await Task.sleep(for: .milliseconds(delay))
        } catch {
            return nil
        }
        delay = min(delay * 2, 2000)
    }
    return nil
}

private struct PointListenTimeline: View {
    let episode: Episode
    let packet: ExtractionPacket
    let readingVersions: ReadingAssetVersions?
    let canJump: Bool
    let transcriptHash: String?
    @Binding var filterStarredOnly: Bool
    let onRefusedJump: () -> Void
    var onJumpViewpoint: ((ListenViewpoint) -> Void)? = nil

    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var pointStars: PointStarStore
    @State private var index: PointListenIndex?
    @State private var audio: PointListenAudio?
    @State private var verifiedTranscript: PlayerReading.TranscriptSnapshot?
    @State private var verificationError: String?
    @State private var jumpRefused = false

    @State private var snapshotID = UUID()
    @State private var displayState: GuideDisplayState = .unverified
    @State private var verifyGeneration = 0
    @State private var currentSource: Source?

    var body: some View {
        let source = Source(episode: episode, packet: packet, unavailable: episode.unavailableReason,
                            audioVersion: readingVersions?.audioVersion, indexVersion: readingVersions?.indexVersion,
                            transcriptVersion: readingVersions?.transcriptVersion, transcriptHash: transcriptHash)
        Group {
            if currentSource == source, case let .ready(snapshot) = displayState {
                timeline(snapshot)
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .task(id: source) { await verify(source) }
        .onChange(of: episode.mediaKey) { _, _ in jumpRefused = false }
    }

    @ViewBuilder
    private func timeline(_ snapshot: GuideDisplaySnapshot) -> some View {
        let jumpableCount = snapshot.jumpableCount
        let displayedRows = filterStarredOnly
            ? snapshot.rows.filter { pointStars.isStarred(workId: episode.id, pointId: $0.pointID) }
            : snapshot.rows

        Group {
            if snapshot.hasAnyRow {
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(WarmPaperColor.accentPrimary)
                        .frame(width: 6, height: 6)

                    Text(jumpableCount > 0 && !playbackJumpBlocked ? "点段跳听" : (episode.isTextReading ? "小节" : "要点"))
                        .font(WarmPaperFont.guideSectionTitle())
                        .foregroundStyle(WarmPaperColor.inkPrimary)

                    if jumpableCount > 0 && !playbackJumpBlocked {
                        Text("\(jumpableCount)")
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(WarmPaperColor.inkTertiary)
                    }

                    Spacer(minLength: 0)

                    Button {
                        filterStarredOnly.toggle()
                    } label: {
                        Image(systemName: filterStarredOnly ? "star.fill" : "star")
                            .font(.system(size: 15))
                            .foregroundStyle(filterStarredOnly ? WarmPaperColor.accentPrimary : WarmPaperColor.starInactive)
                            .warmPaperControlTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(filterStarredOnly ? "显示全部要点" : "仅看星标要点")
                }
                .padding(.bottom, 18)

                if packet.status == .stale, episode.unavailableReason == nil {
                    Text(ExtractDisplay.detailStatusLabel(packet))
                        .font(WarmPaperFont.meta())
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .padding(.bottom, 18)
                } else if let error = verificationError ?? (jumpRefused ? PointListening.changedFinalAudioCannotJumpHere : nil) {
                    Text(error)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .padding(.bottom, 18)
                }

                if displayedRows.isEmpty && filterStarredOnly {
                    Text("还没有星标要点，轻点条目右侧星标可收藏。")
                        .font(.system(size: 14))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .padding(.vertical, 12)
                } else {
                    ForEach(displayedRows) { item in
                        GuideTimelineRow(
                            snapshotID: snapshotID, episodeMediaKey: episode.mediaKey, item: item,
                            isStarred: pointStars.isStarred(workId: episode.id, pointId: item.pointID),
                            isFirst: item.id == displayedRows.first?.id, isLast: item.id == displayedRows.last?.id,
                            playbackJumpBlocked: playbackJumpBlocked, playbackBlockedReason: playbackBlockedReason,
                            showRefusalReason: packet.status != .stale && verificationError == nil,
                            onJump: {
                                jumpRefused = !jump(item.row)
                                if jumpRefused { onRefusedJump() }
                            },
                            onStar: {
                                pointStars.toggle(workId: episode.id, pointId: item.pointID,
                                                  kind: item.row.sourceKind ?? "viewpoint")
                            }
                        ).equatable()
                    }
                }
            } else {
                Text(episode.isTextReading ? "暂时没有小节" : "暂时没有分段要点")
                    .font(WarmPaperFont.listTitle())
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 36)
            }
        }
    }

    private struct Source: Equatable, Sendable {
        let episode: Episode
        let packet: ExtractionPacket
        let unavailable: Episode.UnavailableReason?
        let audioVersion: PlayerReading.AssetVersion?
        let indexVersion: PlayerReading.AssetVersion?
        let transcriptVersion: PlayerReading.AssetVersion?
        let transcriptHash: String?

        var indexURL: URL? {
            guard episode.unavailableReason == nil else { return nil }
            return episode.publishedAsset(PointListening.indexFileName)
        }

        func snapshot(index: PointListenIndex?, audio: PointListenAudio?,
                      transcript: PlayerReading.TranscriptSnapshot?) -> GuideDisplaySnapshot {
            PointListening.buildGuideSnapshot(
                packet: packet, index: index, episodeID: episode.id,
                unavailableReasonLabel: episode.unavailableReasonLabel,
                audioHash: audio?.sha256, duration: audio?.duration ?? 0,
                seekableLines: transcript?.seekableLines ?? [],
                currentTranscriptHash: transcript?.bodyHash ?? transcriptHash,
                isTextReading: episode.isTextReading, formatTime: listenClock)
        }
    }

    /// 第一百零四关：播放器错误（非本集不可用）时，点段跳播会静默落空。
    /// 第一百二十关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：播放器当前集不是本集时（例如上一集 A 报错
    /// 「这段音频打不开。」或「未能恢复上次播放位置，请点「重新读取」。」，用户返回资料库点进未校验的本集 B
    /// 并切到「导读」，player.open 还在等异步 verifyEpisodeNow），player.errorText 仍是上一集的错误。
    /// 旧直接读 player.errorText，顶栏已不显示上一集错误和「重新读取」（第一百一十八关），导读页每条要点
    /// 的读屏提示却仍在念上一集错误（甚至把屏幕上不存在的「重新读取」念给本集）；同时在 onJumpViewpoint == nil
    /// 的独立/探针路径下还会借 playbackBlockedReason != nil 误禁用本集要点。
    /// 新：仅 player.isCurrent(episode) 时采信 player.errorText；不是本集时返回 nil，
    /// 播放页内 playbackJumpBlocked 仍因 (onJumpViewpoint != nil && !player.isCurrent(episode)) 为 true
    /// （保持禁用、0.35 置灰、读屏回退到空提示，只念要点正文，不再念上一集错误）。
    private var playbackBlockedReason: String? {
        guard player.isCurrent(episode),
              let text = player.errorText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }

    /// 第一百一十二关（点了没反应 / 读屏与屏幕不一致）：播放页 onJumpViewpoint → performPolicySeek，
    /// 开头在 !player.isCurrent(episode) 时直接 return；jump 在调用后返回 true，不出拒绝提示。
    /// 播放页出现时本集未校验，player.open 要等异步 verifyEpisodeNow，这段时间播放器可能不是本集。
    /// 旧只看 playbackBlockedReason（player.errorText）：此窗口要点能点、不变灰、点了不跳、无提示；
    /// 读屏仍念「跳到这一句对应处…」。与字幕正文（第一百零九关）、听中笔记（第八十四关）同口径补上 !isCurrent。
    /// 只在播放页接线（onJumpViewpoint 非空）时算；探针路径走 player.jumpContinue，不在本集时会自己 open。
    private var playbackJumpBlocked: Bool {
        playbackBlockedReason != nil || (onJumpViewpoint != nil && !player.isCurrent(episode)) || !canJump
    }

    private var currentTranscriptHash: String? {
        verifiedTranscript?.bodyHash ?? transcriptHash
    }

    private func updateTranscript(_ snapshot: PlayerReading.TranscriptSnapshot?) {
        guard let currentSource else { return }
        verifyGeneration += 1
        verifiedTranscript = snapshot
        if snapshot == nil { audio = nil }
        snapshotID = UUID()
        displayState = .ready(currentSource.snapshot(index: index, audio: audio, transcript: snapshot))
    }

    private func jump(_ row: ListenViewpoint) -> Bool {
        guard let audio, let index else { return false }
        if let onJumpViewpoint {
            guard PointListening.currentRefusal(
                row: row, index: index, packet: packet, episode: episode,
                audio: audio, knownTranscriptHash: currentTranscriptHash, refresh: updateTranscript
            ) == nil else { return false }
            onJumpViewpoint(row)
            return true
        }
        let didJump = player.jumpContinue(episode: episode, row: row, index: index, packet: packet,
                                          audio: audio, currentTranscriptHash: currentTranscriptHash)
        updateTranscript(PlayerReading.currentTranscript(for: episode, audio: audio))
        return didJump
    }

    private struct Verification: Sendable {
        let index: PointListenIndex?
        var audio: PointListenAudio?
        var transcript: PlayerReading.TranscriptSnapshot?
        var verificationError: String?
        var needsRefresh = false
        var display: GuideDisplaySnapshot?
    }

    @MainActor
    private func verify(_ expectedSource: Source) async {
        guard !Task.isCancelled else { return }
        verifyGeneration += 1
        let gen = verifyGeneration
        currentSource = expectedSource
        displayState = .unverified
        let previousAudio = audio
        let verifyAssets: @Sendable () async -> Verification? = {
            let episode = expectedSource.episode
            let packet = expectedSource.packet
            let before = ReadingAssetVersions(episode)
            if expectedSource.audioVersion != nil {
                guard before.audioVersion == expectedSource.audioVersion,
                      before.transcriptVersion == expectedSource.transcriptVersion,
                      before.indexVersion == expectedSource.indexVersion else { return nil }
            }
            let indexURL = expectedSource.indexURL
            let (indexState, loadedIndex) = GuideIndexBanner.readIndex(at: indexURL)
            var result = Verification(index: loadedIndex)
            if loadedIndex == nil {
                result.verificationError = GuideIndexBanner.message(
                    index: indexState, episodeUnavailable: episode.unavailableReason != nil,
                    isTextReading: episode.isTextReading)
            } else if packet.status == .ready {
                do {
                    guard LocalAudio.isPlayable(episode.audioURL) else { throw CocoaError(.fileReadNoSuchFile) }
                    let verified: PointListenAudio
                    if let previousAudio, previousAudio.url == episode.audioURL, previousAudio.isCurrent {
                        verified = previousAudio
                    } else {
                        verified = try await PointListenAudio.load(episode.audioURL)
                    }
                    try Task.checkCancellation()
                    guard let snapshot = PlayerReading.currentTranscript(for: episode, audio: verified) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    result.transcript = snapshot
                    let hash = snapshot.bodyHash ?? expectedSource.transcriptHash
                    if ExtractDisplay.reconcileTranscriptFingerprint(packet, currentTranscriptHash: hash).status == .ready {
                        result.audio = verified
                    } else {
                        result.needsRefresh = true
                    }
                } catch {
                    result.verificationError = GuideIndexBanner.message(
                        index: .decoded, laterVerificationFailed: true, isTextReading: episode.isTextReading)
                }
            }
            guard !Task.isCancelled else { return nil }
            result.display = expectedSource.snapshot(index: loadedIndex, audio: result.audio, transcript: result.transcript)
            guard before == ReadingAssetVersions(episode) else { return nil }
            return result
        }
        let result = await verifyGuideUntilStable(isCurrent: {
            gen == verifyGeneration && currentSource == expectedSource
        }) {
            await runCancellableDetached(priority: .utility, operation: verifyAssets)
        }
        guard !Task.isCancelled, gen == verifyGeneration, currentSource == expectedSource,
              let result, let display = result.display else { return }
        index = result.index
        audio = result.audio
        verifiedTranscript = result.transcript
        verificationError = result.verificationError
        snapshotID = UUID()
        displayState = .ready(display)
        if result.needsRefresh { onRefusedJump() }
    }
}

struct GuideTimelineRow: View, Equatable {
    let snapshotID: UUID
    let episodeMediaKey: String
    let item: GuideDisplayRow
    let isStarred: Bool
    let isFirst: Bool
    let isLast: Bool
    let playbackJumpBlocked: Bool
    let playbackBlockedReason: String?
    let showRefusalReason: Bool
    let onJump: () -> Void
    let onStar: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshotID == rhs.snapshotID && lhs.episodeMediaKey == rhs.episodeMediaKey
            && lhs.item == rhs.item && lhs.isStarred == rhs.isStarred
            && lhs.isFirst == rhs.isFirst && lhs.isLast == rhs.isLast
            && lhs.playbackJumpBlocked == rhs.playbackJumpBlocked
            && lhs.playbackBlockedReason == rhs.playbackBlockedReason
            && lhs.showRefusalReason == rhs.showRefusalReason
    }

    var body: some View {
        let row = item.row
        let reason = item.refusalReason
        return HStack(alignment: .top, spacing: 14) {
            Circle()
                .stroke(WarmPaperColor.accentPrimary, lineWidth: 1.5)
                .background(Circle().fill(WarmPaperColor.bgPaper))
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            HStack(alignment: .top, spacing: 8) {
                Button {
                    onJump()
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let label = item.timeLabel {
                            Text(label)
                                .font(WarmPaperFont.timecode())
                                .foregroundStyle(WarmPaperColor.accentPrimary)
                        } else if let reason, showRefusalReason {
                            Text(reason)
                                .font(WarmPaperFont.meta())
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                        }
                        Text(item.displayTitle)
                            .font(WarmPaperFont.readingBody())
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                            .lineSpacing(6)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(reason != nil || playbackJumpBlocked)
                .opacity(playbackJumpBlocked ? 0.35 : 1)
                .accessibilityIdentifier("point-listen-\(row.id)")
                .accessibilityHint(reason ?? playbackBlockedReason ?? (playbackJumpBlocked ? "" : "跳到这一句对应处，暂停时仅定位不出声"))

                Button {
                    onStar()
                } label: {
                    Image(systemName: isStarred ? "star.fill" : "star")
                        .font(.system(size: 15))
                        .foregroundStyle(isStarred ? WarmPaperColor.accentPrimary : WarmPaperColor.starInactive)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isStarred ? "取消收藏要点" : "收藏要点")
                .accessibilityAddTraits(isStarred ? .isSelected : [])
                .accessibilityIdentifier("point-star-\(row.id)")
            }
        }
        .padding(.bottom, isLast ? 0 : 22)
        .background(alignment: .topLeading) {
            if !(isFirst && isLast) {
                Rectangle()
                    .fill(WarmPaperColor.timelineLine)
                    .frame(width: 1, height: isLast ? 10 : nil)
                    .padding(.leading, 3.5)
                    .padding(.top, isFirst ? 10 : 0)
            }
        }
    }
}
