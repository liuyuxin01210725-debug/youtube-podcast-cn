import SwiftUI

/// 资料库底部轻浮暖纸迷你播放条：仅在离开首屏「继续播放」卡后出现，不挤占顶部导航栏。
struct MiniPlayerBar: View {
    let episode: Episode
    let isPlaying: Bool
    let onToggle: () -> Void

    var body: some View {
        let parts = EpisodeDisplayFormatter.clean(title: episode.title, explicitShow: episode.show)
        HStack(spacing: 12) {
            NavigationLink(value: episode) {
                HStack(spacing: 10) {
                    WarmPaperArtwork(episode: episode, size: 36, cornerRadius: 8)
                    Text(parts.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WarmPaperColor.inkPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开 \(parts.title)")
            .accessibilityIdentifier("library.miniPlayer.open")

            Button(action: onToggle) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WarmPaperColor.bgSurface)
                    .frame(width: 34, height: 34)
                    .background(WarmPaperColor.accentPrimary, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "暂停" : "继续播放")
            .accessibilityIdentifier("library.miniPlayer.transport")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(WarmPaperColor.bgSurface)
                .shadow(color: WarmPaperColor.inkPrimary.opacity(0.08), radius: 12, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(WarmPaperColor.cardBorder, lineWidth: 0.75)
        )
    }
}
