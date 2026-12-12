import SwiftUI

/// 资料库「继续播放」：书签式暖纸轻卡片（#FDFCF9 + 细描边 + 微影）。
/// 最多展示一条最近未听完节目；不堆倍速、快进退、要点标签或「标为已听完」。
struct ContinueListeningSection: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    struct Row: Identifiable {
        let episode: Episode
        let item: ContinueListening.Item
        let playing: Bool

        var id: String { episode.id }
    }

    let rows: [Row]
    let onPlay: (Episode) -> Void
    let onDismiss: (Episode) -> Void

    var body: some View {
        ForEach(rows) { row in
            let parts = EpisodeDisplayFormatter.clean(title: row.episode.title, explicitShow: row.episode.show)
            let remaining = EpisodeDisplayFormatter.formattedRemaining(
                seconds: row.item.seconds,
                duration: row.episode.durationSec
            ) ?? ContinueListening.remainingLabel(seconds: row.item.seconds, duration: row.episode.durationSec)

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                    Text("继续播放")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                    Spacer(minLength: 0)
                }

                NavigationLink(value: row.episode) {
                    HStack(alignment: .center, spacing: 14) {
                        Text(parts.title)
                            .font(WarmPaperFont.continueTitle())
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                            .lineSpacing(5)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !typeSize.isAccessibilitySize {
                            WarmPaperArtwork(episode: row.episode, size: 60, cornerRadius: 11)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.continue.open.\(row.id)")
                .accessibilityLabel("继续播放 \(parts.title)")
                .accessibilityValue(remaining)

                HStack(alignment: .center, spacing: 14) {
                    Button {
                        onPlay(row.episode)
                    } label: {
                        Image(systemName: row.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(WarmPaperColor.bgSurface)
                            .frame(width: 44, height: 44)
                            .background(WarmPaperColor.inkPrimary, in: Circle())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.continue.transport.\(row.id)")
                    .accessibilityLabel(row.playing ? "暂停" : "继续播放")

                    VStack(alignment: .leading, spacing: 6) {
                        if let fraction = row.item.fraction {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(WarmPaperColor.trackInactive)
                                    Capsule()
                                        .fill(WarmPaperColor.accentPrimary)
                                        .frame(width: min(geo.size.width, max(fraction > 0 ? 4 : 0, geo.size.width * fraction)))
                                }
                            }
                            .frame(height: 3)
                        }

                        Text(remaining)
                            .font(WarmPaperFont.listMeta().monospacedDigit())
                            .foregroundStyle(WarmPaperColor.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(WarmPaperColor.bgSurface)
                    .shadow(color: WarmPaperColor.cardShadow, radius: 10, x: 0, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(WarmPaperColor.cardBorder, lineWidth: 1)
            )
            .contextMenu {
                Button(role: .destructive) {
                    onDismiss(row.episode)
                } label: {
                    Label("从继续播放移除", systemImage: "xmark.circle")
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}
