import SwiftUI
import UIKit

/// Single Light Warm Paper visual tokens (authorized 2026-12-04).
enum WarmPaperColor {
    static let bgPaper = Color(red: 0xF8 / 255, green: 0xF6 / 255, blue: 0xF0 / 255)
    static let bgSurface = Color(red: 0xFD / 255, green: 0xFC / 255, blue: 0xF9 / 255)
    static let bgSubtle = Color(red: 0xF2 / 255, green: 0xED / 255, blue: 0xE4 / 255)
    static let bgPlaceholder = Color(red: 0xEF / 255, green: 0xEA / 255, blue: 0xE0 / 255)

    static let inkPrimary = Color(red: 0x1F / 255, green: 0x1D / 255, blue: 0x1A / 255)
    static let inkSubhead = Color(red: 0x52 / 255, green: 0x4E / 255, blue: 0x47 / 255)
    static let inkSecondary = Color(red: 0x6E / 255, green: 0x68 / 255, blue: 0x60 / 255)
    static let inkTertiary = Color(red: 0x9C / 255, green: 0x96 / 255, blue: 0x8D / 255)

    static let lineHairline = Color(red: 0xEA / 255, green: 0xE4 / 255, blue: 0xDA / 255)
    static let cardBorder = Color(red: 0xEA / 255, green: 0xE5 / 255, blue: 0xDC / 255)
    static let timelineLine = Color(red: 0xE2 / 255, green: 0xDC / 255, blue: 0xD2 / 255)
    static let trackInactive = Color(red: 0xE7 / 255, green: 0xE1 / 255, blue: 0xD6 / 255)
    static let starInactive = Color(red: 0xC8 / 255, green: 0xC1 / 255, blue: 0xB6 / 255)

    static let accentPrimary = Color(red: 0xA3 / 255, green: 0x37 / 255, blue: 0x26 / 255)
    static let artworkInnerBorder = inkPrimary.opacity(0.08)
    static let cardShadow = inkPrimary.opacity(0.04)

    static let uiBgPaper = UIColor(red: 0xF8 / 255, green: 0xF6 / 255, blue: 0xF0 / 255, alpha: 1)
    static let uiInkPrimary = UIColor(red: 0x1F / 255, green: 0x1D / 255, blue: 0x1A / 255, alpha: 1)
    static let uiInkSecondary = UIColor(red: 0x6E / 255, green: 0x68 / 255, blue: 0x60 / 255, alpha: 1)
    static let uiAccentPrimary = UIColor(red: 0xA3 / 255, green: 0x37 / 255, blue: 0x26 / 255, alpha: 1)
}

enum WarmPaperLayout {
    static let pageMargin: CGFloat = 20
}

extension View {
    /// Keep the visible circles small while giving adjacent actions independent targets.
    func warmPaperControlTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}

/// Strict typography split:
/// Serif (宋体) ONLY for the 4 authorized editorial headings; Sans-serif (苹方/SF) everywhere else.
enum WarmPaperFont {
    static func libraryTitle() -> Font {
        .system(.title, design: .serif, weight: .bold)
    }

    static func continueTitle() -> Font {
        .system(.title3, design: .serif, weight: .semibold)
    }

    static func playerExpandedTitle() -> Font {
        .system(.title3, design: .serif, weight: .semibold)
    }

    static func guideSectionTitle() -> Font {
        .system(.callout, design: .serif, weight: .semibold)
    }

    static func listTitle() -> Font {
        .callout.weight(.medium)
    }

    static func sectionHeader() -> Font {
        .callout.weight(.semibold)
    }

    /// 资料库同列表来源小节：次于「未听完 · N」计数标题，不对标分段控件。
    static func sourceSectionHeader(size: CGFloat) -> Font {
        .system(size: size, weight: .semibold)
    }

    static func readingBody() -> Font {
        .callout
    }

    static func meta() -> Font {
        .footnote
    }

    static func listMeta() -> Font {
        .footnote
    }

    static func timecode() -> Font {
        .caption.weight(.medium).monospacedDigit()
    }
}

/// A shared clock column for picks, segments and the transcript. At accessibility
/// sizes stack the clock above the text so it never takes half a narrow screen.
struct WarmPaperTimedRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var clockWidth: CGFloat = 56
    @ScaledMetric(relativeTo: .caption) private var hourWidth: CGFloat = 68
    let seconds: Double
    var hasHours = false
    var emphasized = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        layout {
            ZStack(alignment: .leading) {
                if !stacked {
                    Text(hasHours ? "0:00:00" : "00:00").hidden().accessibilityHidden(true)
                }
                Text(listenClock(seconds))
            }
            .font(WarmPaperFont.timecode())
            .foregroundStyle(emphasized ? WarmPaperColor.accentPrimary : WarmPaperColor.inkSecondary)
            .fixedSize()
            .frame(minWidth: stacked ? nil : (hasHours ? hourWidth : clockWidth), alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Cover artwork with 0.5pt warm-ink inner border so both light and dark covers sit cleanly on paper.
struct WarmPaperArtwork: View {
    @Environment(\.displayScale) private var displayScale
    let episode: Episode
    var size: CGFloat
    var cornerRadius: CGFloat = 10
    var showsInnerBorder: Bool = true

    @State private var loaded: (key: ArtworkImage.ThumbnailKey, image: UIImage)?
    @State private var failedKey: ArtworkImage.ThumbnailKey?

    var body: some View {
        let currentKey = ArtworkImage.thumbnailKey(for: episode, pointSize: size, displayScale: displayScale)
        let isPlaceholderSource = episode.artworkKind == "placeholder" || episode.artworkURL == nil
        let resolvedImage = (loaded?.key == currentKey ? loaded?.image : nil)
            ?? ArtworkImage.cachedThumbnail(for: episode, pointSize: size, displayScale: displayScale)

        Group {
            if let image = resolvedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if isPlaceholderSource || failedKey == currentKey {
                WarmPaperPlaceholderArtwork(
                    title: episode.title,
                    explicitShow: episode.show,
                    size: size
                )
            } else {
                WarmPaperColor.bgPlaceholder
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            if showsInnerBorder {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(WarmPaperColor.artworkInnerBorder, lineWidth: 0.5)
            }
        }
        .task(id: currentKey) {
            guard !isPlaceholderSource else { return }
            if let cached = ArtworkImage.cachedThumbnail(for: episode, pointSize: size, displayScale: displayScale) {
                loaded = (currentKey, cached)
                failedKey = nil
                return
            }
            let image = await ArtworkImage.loadThumbnail(for: episode, pointSize: size, displayScale: displayScale)
            guard !Task.isCancelled else { return }
            if let image {
                loaded = (currentKey, image)
                failedKey = nil
            } else {
                failedKey = currentKey
            }
        }
    }
}

private struct WarmPaperPlaceholderArtwork: View {
    let title: String
    var explicitShow: String? = nil
    let size: CGFloat

    var body: some View {
        let labels = ArtworkImage.placeholderLabels(from: title, explicitShow: explicitShow)
        let inset = size * (28.0 / 600.0)
        let innerRadius = max(2, size * (24.0 / 600.0))
        let initialSize = max(12, size * (176.0 / 600.0))

        ZStack {
            WarmPaperColor.bgSubtle

            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                .stroke(WarmPaperColor.lineHairline, lineWidth: max(0.5, size * (2.0 / 600.0)))
                .padding(inset)

            Text(labels.initial)
                .font(.system(size: initialSize, weight: .semibold, design: .serif))
                .foregroundStyle(WarmPaperColor.inkPrimary.opacity(0.78))
                .lineLimit(1)
        }
    }
}

/// Cleans duplicated show prefixes from episode titles so list rows and player headers
/// never show double-truncated copies of the same title.
enum EpisodeDisplayFormatter {
    typealias DisplayParts = EpisodeTitleParser.DisplayParts
    typealias SourceKindHint = EpisodeTitleParser.SourceKindHint

    static func sourceKindHint(for title: String) -> SourceKindHint? {
        EpisodeTitleParser.sourceKindHint(for: title)
    }

    static func isTextReading(title: String, explicitShow: String?) -> Bool {
        EpisodeTitleParser.isTextReading(title: title, explicitShow: explicitShow)
    }

    static func clean(title: String, explicitShow: String?) -> DisplayParts {
        EpisodeTitleParser.clean(title: title, explicitShow: explicitShow)
    }

    static func formattedDuration(_ durationSec: Double?) -> String? {
        guard let durationSec, durationSec.isFinite, durationSec > 1 else { return nil }
        let totalMinutes = max(1, Int((durationSec / 60).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分" : "\(hours) 小时"
        }
        return "\(totalMinutes) 分钟"
    }

    static func formattedRemaining(seconds: Double, duration: Double?) -> String? {
        guard let duration, duration.isFinite, duration > 1 else { return nil }
        let rem = max(0, duration - seconds)
        // Under 90 seconds, a clock (还剩 0:55) is more honest than rounding to "还剩 1 分钟".
        if rem < 90 {
            let whole = max(0, Int(rem.rounded()))
            return String(format: "还剩 %d:%02d", whole / 60, whole % 60)
        }
        let totalMinutes = max(1, Int((rem / 60).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "还剩 \(hours) 小时 \(minutes) 分" : "还剩 \(hours) 小时"
        }
        return "还剩 \(totalMinutes) 分钟"
    }

    static func shortDateLabel(_ date: Date) -> String? {
        guard date.timeIntervalSince1970 > 0 else { return nil }
        let calendar = Calendar.current
        let month = calendar.component(.month, from: date)
        let day = calendar.component(.day, from: date)
        let currentYear = calendar.component(.year, from: Date())
        let year = calendar.component(.year, from: date)
        if year == currentYear {
            return "\(month) 月 \(day) 日"
        }
        return "\(year) 年 \(month) 月 \(day) 日"
    }
}
