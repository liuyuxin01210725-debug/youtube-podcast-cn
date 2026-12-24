import SwiftUI

struct ListenAlongSection: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let episode: Episode
    @ObservedObject var player: PlayerModel
    let reading: PlayerReading?
    let isAudioPlayable: Bool
    let isVisible: Bool
    let onJumpToSeconds: (Double) -> Void
    let onJumpToPoint: (ListenViewpoint, PlayerReading) -> Void
    let onScrollToListenNote: () -> Void

    @EnvironmentObject private var listenAlongNotes: ListenAlongNoteStore
    @EnvironmentObject private var listenNotes: ListenNoteStore

    @State private var isCapturing = false
    @State private var capturedPosition: Double?
    @State private var draftText = ""
    @State private var saveFailed = false
    /// 第九十关：删除失败时给可见反馈（旧：_ = delete 忽略返回值）。
    @State private var deleteFailed = false
    @FocusState private var captureFocused: Bool

    private var episodeNotes: [ListenAlongNote] {
        listenAlongNotes.notes(for: episode.mediaKey, legacyEpisodeId: episode.id)
    }

    /// 第八十四关：点听中笔记时间戳 / 关联点段跳播，与 performPolicySeek 闸对齐。
    private var canJumpPlayback: Bool {
        episode.unavailableReason == nil
            && isAudioPlayable
            && player.errorText == nil
            && player.isCurrent(episode)
    }

    /// 第一百二十一关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：播放器当前集不是本集时
    /// （例如上一集报错后返回资料库点进未校验的本集，player.open 还在等异步 verifyEpisodeNow），
    /// player.errorText 仍是上一集的错误。
    /// 旧直接读 player.errorText，顶栏已不显示上一集错误和「重新读取」（第一百一十八关），
    /// 听中笔记时间戳与关联点段的读屏却仍在念上一集错误（甚至含屏幕上不存在的「请点「重新读取」。」）。
    /// 新：仅 player.isCurrent(episode) 时采信 player.errorText；不是本集时只看本集 unavailableReason，
    /// 读屏回退到屏幕上已显示的「时间，笔记正文」/ 关联要点正文，canJumpPlayback 仍因 isCurrent 保持禁用置灰。
    private var jumpBlockedReason: String? {
        episode.unavailableReasonLabel ?? (player.isCurrent(episode) ? player.errorText : nil)
    }

    /// 第一百一十四关（同屏矛盾 / 弄坏主路径）：播放器当前集不是本集时（例如播放页刚打开未校验集、
    /// player.open 还在等异步 verifyEpisodeNow），player.current 是上一集（或空）的播放位置。
    /// 旧「+ 记下此刻（时间）」直接拿 player.current 显示并写入本集听中笔记，会把上一集时间戳错记到本集。
    /// 新：不是当前集时禁用置灰，且按钮不显示上一集时间；切回本集后恢复原样。
    private var captureBlocked: Bool {
        !player.isCurrent(episode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text("听中笔记")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                if deleteFailed {
                    Text("删除失败")
                        .font(.system(size: 12))
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                }
                Spacer(minLength: 0)
                if listenAlongNotes.isReadOnly {
                    Text("只读")
                        .font(.system(size: 12))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                } else {
                    if isVisible {
                        ListenAlongCaptureButton(clock: player.clock, captureBlocked: captureBlocked) { currentSec in
                            capturedPosition = currentSec
                            draftText = ""
                            saveFailed = false
                            deleteFailed = false
                            isCapturing = true
                            captureFocused = true
                        }
                    } else {
                        Button("+ 记下此刻") {}.disabled(true).buttonStyle(.plain)
                    }
                }
            }

            if listenAlongNotes.isReadOnly {
                Text("听中笔记读取或写入受限，原文件已保留。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重新读取") { listenAlongNotes.reload() }
                    .font(.footnote)
            } else if isCapturing {
                captureBox
            }

            if !episodeNotes.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(episodeNotes) { note in
                        noteRow(note)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: episode.mediaKey) { _, _ in
            cancelCapture()
            deleteFailed = false
        }
    }

    private var captureBox: some View {
        let position = capturedPosition ?? (player.current.isFinite ? max(0, player.current) : 0)
        return VStack(alignment: .leading, spacing: 8) {
            let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 12))
            actions {
                Text("记在 \(listenClock(position))")
                    .font(.caption.monospacedDigit())
                    .fixedSize()
                    .foregroundStyle(.secondary)
                if saveFailed {
                    Text("保存失败")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("取消") {
                    cancelCapture()
                }
                .font(.subheadline)
                Button("保存") {
                    saveCapture()
                }
                .font(.subheadline.weight(.semibold))
                .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("player.listenAlong.save")
            }
            // 复用标准 TextField，仅通过 iOS 系统键盘听写输入；不申请麦克风权限，不自建录音或云端 STT。
            TextField("记下此刻想法", text: $draftText)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(WarmPaperColor.inkPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(WarmPaperColor.bgSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(WarmPaperColor.cardBorder, lineWidth: 0.75)
                )
                .submitLabel(.done)
                .focused($captureFocused)
                .onSubmit { saveCapture() }
                .accessibilityIdentifier("player.listenAlong.editor")
        }
        .padding(12)
        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    @ViewBuilder
    private func noteRow(_ note: ListenAlongNote) -> some View {
        let links = ListenAlongAssociation.links(
            for: note,
            points: reading?.nodes ?? [],
            listenNote: listenNotes.note(for: episode.id)
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    onJumpToSeconds(note.positionSec)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(listenClock(note.positionSec))
                            .font(WarmPaperFont.timecode())
                            .fixedSize()
                            .foregroundStyle(WarmPaperColor.accentPrimary)
                        Text(note.text)
                            .font(.system(size: 15))
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 第八十四关：不可播时 onJumpToSeconds → performPolicySeek 直接 return → 置灰禁用。
                .disabled(!canJumpPlayback)
                .opacity(canJumpPlayback ? 1 : 0.35)
                // 第一百一十一关（读屏与屏幕不一致）：按钮禁用且没有原因句（播放器当前集不是本集，
                // 例如本集未校验、player.open 还在等 verifyEpisodeNow）时，旧读屏退回「跳到 时间」，像还能跳。
                // 新：这种情况改读屏幕上已显示的「时间，笔记正文」（与「先听这几段」同一拼法），不新编原因句。
                // 可跳时也读出正文，以便区分同一秒的多条笔记。
                .accessibilityLabel(
                    canJumpPlayback
                        ? "跳到 \(listenClock(note.positionSec))，\(note.text)"
                        : (jumpBlockedReason ?? "\(listenClock(note.positionSec))，\(note.text)")
                )
                .accessibilityIdentifier("player.listenAlong.note.\(note.id)")

                if !listenAlongNotes.isReadOnly {
                    Button {
                        if listenAlongNotes.delete(id: note.id) {
                            deleteFailed = false
                        } else {
                            deleteFailed = true
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除听中笔记")
                    .accessibilityIdentifier("player.listenAlong.delete.\(note.id)")
                }
            }

            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(links) { link in
                        linkRow(link)
                    }
                }
                .padding(.leading, 12)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func linkRow(_ link: ListenAlongLink) -> some View {
        switch link {
        case let .point(id, text, _, reason):
            Button {
                guard let reading, let node = reading.nodes.first(where: { $0.id == id }) else { return }
                onJumpToPoint(node, reading)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // 第八十四关：关联点段跳播同样在不可播时禁用。
            .disabled(!canJumpPlayback)
            .opacity(canJumpPlayback ? 1 : 0.35)
            .accessibilityLabel(
                canJumpPlayback ? text : (jumpBlockedReason ?? text)
            )
            .accessibilityIdentifier("player.listenAlong.link.\(link.id)")
        case let .listenNote(_, summary, reason):
            Button {
                onScrollToListenNote()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本期听后感 · \(summary)")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("player.listenAlong.link.\(link.id)")
        }
    }

    private func saveCapture() {
        let position = capturedPosition ?? (player.current.isFinite ? max(0, player.current) : 0)
        guard listenAlongNotes.add(
            mediaKey: episode.mediaKey,
            episodeId: episode.id,
            position: position,
            text: draftText
        ) != nil else {
            saveFailed = true
            return
        }
        cancelCapture()
    }

    private func cancelCapture() {
        draftText = ""
        capturedPosition = nil
        saveFailed = false
        isCapturing = false
        captureFocused = false
    }
}

private struct ListenAlongCaptureButton: View {
    @ObservedObject var clock: PlaybackClock
    let captureBlocked: Bool
    let onCapture: (Double) -> Void

    var body: some View {
        let currentSec = clock.seconds.isFinite ? max(0, clock.seconds) : 0
        Button(captureBlocked ? "+ 记下此刻" : "+ 记下此刻（\(listenClock(currentSec))）") {
            onCapture(currentSec)
        }
        .font(.system(size: 13.5, weight: .medium).monospacedDigit())
        .lineLimit(1).minimumScaleFactor(0.85)
        .foregroundStyle(WarmPaperColor.accentPrimary)
        .buttonStyle(.plain)
        .disabled(captureBlocked)
        // 挡住时 0.35，可用时 1。
        .opacity(captureBlocked ? 0.35 : 1)
        .accessibilityIdentifier("player.listenAlong.capture")
    }
}
