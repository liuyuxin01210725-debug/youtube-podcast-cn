import SwiftUI

/// 导读页「点段跳听」竖向时间线（去卡片墙，直落暖纸面）。
struct ExtractDetailSection: View {
    let episode: Episode
    @ObservedObject var extracts: ExtractStore
    var hasSummaryLine: Bool = false
    var onJumpViewpoint: ((ListenViewpoint) -> Void)? = nil

    @EnvironmentObject private var pointStars: PointStarStore
    /// 第七十八关：导读页空态「或直接听音频」与第七十二关同款窄显示闸，需要播放器错误状态。
    @EnvironmentObject private var player: PlayerModel
    @State private var filterStarredOnly = false

    var body: some View {
        if let packet = extracts.packet(for: episode.mediaKey), ExtractDisplay.isShowable(packet) {
            PointListenTimeline(
                episode: episode,
                packet: packet,
                transcriptHash: extracts.lastObservedTranscriptHash(for: episode),
                filterStarredOnly: $filterStarredOnly,
                onRefusedJump: { extracts.load(episode: episode) },
                onJumpViewpoint: onJumpViewpoint
            )
        } else if !hasSummaryLine {
            let tabName = episode.isTextReading ? "正文" : "字幕"
            VStack(spacing: 8) {
                Text(episode.isTextReading ? "这篇暂未整理导读与点段" : "这期暂未整理导读与点段")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .multilineTextAlignment(.center)
                Text(
                    episode.unavailableReason == nil && player.errorText == nil
                        ? "可以先切回「\(tabName)」或直接听音频"
                        : "可以先切回「\(tabName)」。"
                )
                    .font(.system(size: 13))
                    .foregroundStyle(WarmPaperColor.inkTertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 44)
            .padding(.bottom, 24)
            .accessibilityIdentifier("player.guide.empty")
        }
    }
}

private struct PointListenTimeline: View {
    let episode: Episode
    let packet: ExtractionPacket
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

    var body: some View {
        let allGuideRows = PointListening.guideRows(
            packet: packet,
            index: index,
            isTextReading: episode.isTextReading
        )
        let allRows = allGuideRows.map(\.row)
        let jumpableCount = PointListening.jumpableCount(rows: allRows, refusal: refusal)
        let displayedRows = filterStarredOnly
            ? allGuideRows.filter { pointStars.isStarred(workId: episode.id, pointId: $0.row.sourcePointId ?? $0.row.id) }
            : allGuideRows

        VStack(alignment: .leading, spacing: 18) {
            if !allRows.isEmpty {
                HStack(alignment: .center, spacing: 8) {
                    Circle()
                        .fill(WarmPaperColor.accentPrimary)
                        .frame(width: 6, height: 6)

                    Text("点段跳听")
                        .font(WarmPaperFont.guideSectionTitle())
                        .foregroundStyle(WarmPaperColor.inkPrimary)

                    Text("\(jumpableCount)")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(WarmPaperColor.inkTertiary)

                    if packet.status == .stale {
                        Text(ExtractDisplay.detailStatusLabel(packet))
                            .font(.system(size: 12))
                            .foregroundStyle(WarmPaperColor.inkTertiary)
                    }

                    Spacer(minLength: 0)

                    Button {
                        filterStarredOnly.toggle()
                    } label: {
                        Image(systemName: filterStarredOnly ? "star.fill" : "star")
                            .font(.system(size: 15))
                            .foregroundStyle(filterStarredOnly ? WarmPaperColor.accentPrimary : WarmPaperColor.starInactive)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(filterStarredOnly ? "显示全部要点" : "仅看星标要点")
                }

                if let error = verificationError ?? (jumpRefused ? PointListening.changedFinalAudioCannotJumpHere : nil) {
                    Text(error)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                }

                if displayedRows.isEmpty && filterStarredOnly {
                    Text("还没有星标要点，轻点条目右侧星标可收藏。")
                        .font(.system(size: 14))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                        .padding(.vertical, 12)
                } else {
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(WarmPaperColor.timelineLine)
                            .frame(width: 1)
                            .padding(.leading, 3.5)
                            .padding(.top, 8)
                            .padding(.bottom, 8)

                        VStack(alignment: .leading, spacing: 22) {
                            ForEach(displayedRows) { item in
                                timelineItem(item.row, displayTitle: item.displayTitle)
                            }
                        }
                    }
                }
            } else {
                Text(episode.isTextReading ? "这篇暂未整理导读与点段" : "这期暂未整理导读与点段")
                    .font(.system(size: 15.5, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 36)
            }
        }
        .task(id: Source(packet: packet, url: episode.audioURL,
                         indexVersion: PlayerReading.assetVersion(PointListening.indexFileName, for: episode),
                         transcriptVersion: PlayerReading.transcriptVersion(for: episode),
                         transcriptHash: transcriptHash)) { await verify() }
    }

    private func timelineItem(_ row: ListenViewpoint, displayTitle: String) -> some View {
        let reason = refusal(row)
        let pointID = row.sourcePointId ?? row.id
        let isStarred = pointStars.isStarred(workId: episode.id, pointId: pointID)

        return HStack(alignment: .top, spacing: 14) {
            Circle()
                .stroke(WarmPaperColor.accentPrimary, lineWidth: 1.5)
                .background(Circle().fill(WarmPaperColor.bgPaper))
                .frame(width: 8, height: 8)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    if let start = row.tStart, reason == nil {
                        Text("▶ \(listenClock(start))")
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(WarmPaperColor.accentPrimary)
                    } else if let reason {
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundStyle(WarmPaperColor.inkTertiary)
                    }

                    Spacer(minLength: 0)

                    Button {
                        pointStars.toggle(
                            workId: episode.id,
                            pointId: pointID,
                            kind: row.sourceKind ?? "viewpoint"
                        )
                    } label: {
                        Image(systemName: isStarred ? "star.fill" : "star")
                            .font(.system(size: 14))
                            .foregroundStyle(isStarred ? WarmPaperColor.accentPrimary : WarmPaperColor.starInactive)
                            .frame(width: 28, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // 第一百零三关：读屏与屏幕不一致。旧读屏不论要点是否已收藏都念「收藏要点」，
                    // 已收藏（实心星）时读屏用户听不出状态，再点其实是取消收藏。
                    // 新：已收藏时念「取消收藏要点」并标「已选中」，与播放页整集星标「取消星标」同口径。
                    .accessibilityLabel(isStarred ? "取消收藏要点" : "收藏要点")
                    .accessibilityAddTraits(isStarred ? .isSelected : [])
                }

                Button {
                    jumpRefused = !jump(row)
                    if jumpRefused { onRefusedJump() }
                } label: {
                    Text(displayTitle)
                        .font(.system(size: 15.5, weight: .regular))
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .lineSpacing(6)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 第一百零四关（点了没反应）：旧只在 reason（本集不可用 / 点段不可跳）时禁用；
                // 播放器 errorText（这段音频打不开 / 音频还在从 iCloud 下载 / 未能恢复上次播放位置）时，
                // 点击经 onJumpViewpoint → performPolicySeek 不看 errorText，落到 player.seek 早退，
                // 且 jump 返回 true 不出拒绝提示。导读 Tab 播放器默认折叠，错误区也不显示。
                // 新：与听中笔记跳播（第八十四关）同口径，播放器有错误时置灰禁用；读屏改读该错误句。
                .disabled(reason != nil || playbackJumpBlocked)
                // 挡住时 0.35，能跳时 1。
                .opacity(playbackJumpBlocked ? 0.35 : 1)
                .accessibilityIdentifier("point-listen-\(row.id)")
                // 第一百一十二关：禁用且没有原因句时不念「跳到…」；hint 为空时读屏只念屏幕上的要点正文。
                .accessibilityHint(reason ?? playbackBlockedReason ?? (playbackJumpBlocked ? "" : "跳到这一句对应处，暂停时仅定位不出声"))
            }
        }
    }

    private struct Source: Hashable {
        let packet: ExtractionPacket
        let url: URL
        let indexVersion: PlayerReading.AssetVersion?
        let transcriptVersion: PlayerReading.AssetVersion?
        let transcriptHash: String?
    }

    private var indexURL: URL? {
        guard episode.unavailableReason == nil else { return nil }
        return episode.publishedAsset(PointListening.indexFileName)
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
        playbackBlockedReason != nil || (onJumpViewpoint != nil && !player.isCurrent(episode))
    }

    private func refusal(_ row: ListenViewpoint) -> String? {
        if let unavailable = episode.unavailableReason {
            return unavailable.label(isTextReading: episode.isTextReading)
        }
        return PointListening.refusal(row: row, index: index, packet: packet, episodeID: episode.id,
            audioHash: audio?.sha256, duration: audio?.duration ?? 0,
            seekableLines: verifiedTranscript?.seekableLines ?? [], currentTranscriptHash: currentTranscriptHash,
            isTextReading: episode.isTextReading)
    }

    private var currentTranscriptHash: String? {
        verifiedTranscript?.bodyHash ?? transcriptHash
    }

    private func updateTranscript(_ snapshot: PlayerReading.TranscriptSnapshot?) {
        verifiedTranscript = snapshot
        if snapshot == nil { audio = nil }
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
        if !didJump {
            updateTranscript(PlayerReading.currentTranscript(for: episode, audio: audio))
        }
        return didJump
    }

    @MainActor
    private func verify() async {
        let previousAudio = audio
        index = nil
        audio = nil
        verifiedTranscript = nil
        verificationError = nil
        let (indexState, loadedIndex) = GuideIndexBanner.readIndex(at: indexURL)
        guard let loaded = loadedIndex else {
            // 无点段 / 点段读不出：同一句「无可读点段，回退导读」提示（第四十八关）。
            // 第五十一关：本集不可用时先说本集无法播放，不再说「尚无可用点段索引」。
            verificationError = GuideIndexBanner.message(
                index: indexState,
                episodeUnavailable: episode.unavailableReason != nil,
                isTextReading: episode.isTextReading
            )
            return
        }
        do {
            index = loaded
            guard packet.status == .ready else { return }
            let source = PlayerReading.transcriptVersion(for: episode)
            guard LocalAudio.isPlayable(episode.audioURL) else { throw CocoaError(.fileReadNoSuchFile) }
            let verified: PointListenAudio
            if let previousAudio, previousAudio.url == episode.audioURL, previousAudio.isCurrent {
                verified = previousAudio
            } else {
                verified = try await PointListenAudio.load(episode.audioURL)
            }
            guard !Task.isCancelled else { return }
            guard source == PlayerReading.transcriptVersion(for: episode) else {
                onRefusedJump()
                return
            }
            guard let snapshot = PlayerReading.currentTranscript(for: episode, audio: verified) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            verifiedTranscript = snapshot
            guard ExtractDisplay.reconcileTranscriptFingerprint(packet, currentTranscriptHash: currentTranscriptHash).status == .ready else {
                onRefusedJump()
                return
            }
            audio = verified
        } catch {
            guard !Task.isCancelled else { return }
            verificationError = GuideIndexBanner.message(
                index: .decoded,
                laterVerificationFailed: true,
                isTextReading: episode.isTextReading
            )
        }
    }
}
