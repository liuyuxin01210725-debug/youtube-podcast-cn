import SwiftUI
import UIKit

/// 句级底栏：长按任意一句与当前句右侧「…」共用同一张底栏。
/// 钉住打开那一刻的 `EpisodeSentenceTarget`，不随播放推进滑到下一句。
struct EpisodeSentenceSheetView: View {
    let target: EpisodeSentenceTarget
    let canWriteListenNote: Bool
    /// 第八十一关：不可播时禁用「从这里播放」（与 performPolicySeek 闸对齐）。
    var canPlayFromHere: Bool = true
    /// 禁用时无障碍读既有不可用原因 / errorText（不新造指路）。
    var playFromHereBlockedReason: String? = nil
    let onPlayFromHere: (Double) -> Void
    let onStartNote: (EpisodeSentenceTarget) -> Void
    let onClose: () -> Void

    @State private var copied = false
    @State private var showingOriginal = false

    private var actions: [EpisodeSentenceAction] {
        EpisodeSentenceSheetPolicy.availableActions(
            for: target,
            canWriteListenNote: canWriteListenNote
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    quoteBlock

                    VStack(spacing: 10) {
                        ForEach(actions) { action in
                            actionRow(action)
                        }
                    }

                    if showingOriginal && !target.isChineseOriginal {
                        Divider()
                        originalSection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(WarmPaperLayout.pageMargin)
            }
            .background(WarmPaperColor.bgPaper)
            .navigationTitle(target.timeLabel)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭", action: onClose)
                        .accessibilityIdentifier("player.sentence.sheet.close")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.sentence.sheet")
        .presentationDetents([.medium, .large])
    }

    private var quoteBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(target.text)
                .font(.body)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("player.sentence.sheet.quote")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func actionRow(_ action: EpisodeSentenceAction) -> some View {
        switch action {
        case .note:
            Button {
                onClose()
                onStartNote(target)
            } label: {
                Label("对这句留一句", systemImage: "square.and.pencil")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(WarmPaperColor.accentPrimary)
            .accessibilityIdentifier("player.sentence.action.note")

        case .playFromHere:
            if let seconds = target.timeSeconds {
                Button {
                    onPlayFromHere(seconds)
                    onClose()
                } label: {
                    HStack {
                        Label("从这里播放", systemImage: "play.fill")
                        Spacer()
                        Text(listenClock(seconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(WarmPaperColor.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(WarmPaperColor.cardBorder, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                // 第八十一关：performPolicySeek / canSeekLines 在不可播时直接 return → 置灰禁用；播放逻辑不变。
                .disabled(!canPlayFromHere)
                .opacity(canPlayFromHere ? 1 : 0.35)
                .accessibilityLabel(
                    canPlayFromHere
                        ? "从这里播放"
                        : (playFromHereBlockedReason ?? "从这里播放")
                )
                .accessibilityIdentifier("player.sentence.action.playFromHere")
            }

        case .copy:
            Button {
                UIPasteboard.general.string = target.text
                copied = true
            } label: {
                HStack {
                    Label(copied ? "已复制该句" : "复制该句", systemImage: copied ? "checkmark" : "doc.on.doc")
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(WarmPaperColor.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(WarmPaperColor.cardBorder, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("player.sentence.action.copy")

        case .viewOriginal:
            if !target.isChineseOriginal {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showingOriginal.toggle()
                }
            } label: {
                HStack {
                    Label(showingOriginal ? "收起对应原文" : "查看对应原文", systemImage: "text.alignleft")
                    Spacer()
                    Image(systemName: showingOriginal ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(WarmPaperColor.bgSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(WarmPaperColor.cardBorder, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("player.sentence.action.original")
            }
        }
    }

    private var originalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let original = target.originalText, !original.isEmpty {
                Text("对应原文")
                    .font(.headline)
                Text(original)
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("player.reading.original")
            } else {
                Text(target.isTextReading ? "本篇没有对应原文" : "本集没有对应原文")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("player.reading.original.unavailable")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
