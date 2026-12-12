import SwiftUI

/// 资料库底部轻浮暖纸迷你播放条：仅在离开首屏「继续播放」卡后出现，不挤占顶部导航栏。
struct MiniPlayerBar: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let episode: Episode
    let isPlaying: Bool
    /// 第八十关：与 `LibraryView.miniTransportUsable` 对齐；有播放器错误时禁用圆钮。
    var transportUsable: Bool = true
    /// 禁用时无障碍读既有 `player.errorText`（不新造指路）；可播时忽略。
    var transportBlockedReason: String? = nil
    let onToggle: () -> Void

    var body: some View {
        let parts = EpisodeDisplayFormatter.clean(title: episode.title, explicitShow: episode.show)
        HStack(spacing: 12) {
            NavigationLink(value: episode) {
                HStack(spacing: 10) {
                    if !typeSize.isAccessibilitySize {
                        WarmPaperArtwork(episode: episode, size: 36, cornerRadius: 8)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(parts.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(WarmPaperColor.inkPrimary)
                            .lineLimit(typeSize >= .xxLarge ? 2 : 1)
                        if !transportUsable, let reason = transportBlockedReason {
                            Text(reason)
                                .font(.caption)
                                .foregroundStyle(WarmPaperColor.inkSecondary)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 44)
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
                    .warmPaperControlTarget()
            }
            .buttonStyle(.plain)
            // 第八十关：errorText 非空时 resume() 直接 return → 置灰禁用；播放逻辑不变。
            .disabled(!transportUsable)
            .opacity(transportUsable ? 1 : 0.35)
            .accessibilityLabel(
                transportUsable
                    ? (isPlaying ? "暂停" : "继续播放")
                    : (transportBlockedReason ?? (isPlaying ? "暂停" : "继续播放"))
            )
            .accessibilityIdentifier("library.miniPlayer.transport")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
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
