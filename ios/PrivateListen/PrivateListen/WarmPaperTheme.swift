import SwiftUI
import UIKit

/// Single Light Warm Paper visual tokens (authorized 2026-12-04).
enum WarmPaperColor {
    static let bgPaper = Color(red: 0xF8 / 255, green: 0xF6 / 255, blue: 0xF0 / 255)
    static let bgSurface = Color(red: 0xFD / 255, green: 0xFC / 255, blue: 0xF9 / 255)
    static let bgSubtle = Color(red: 0xF2 / 255, green: 0xED / 255, blue: 0xE4 / 255)
    static let bgPlaceholder = Color(red: 0xEF / 255, green: 0xEA / 255, blue: 0xE0 / 255)

    static let inkPrimary = Color(red: 0x1F / 255, green: 0x1D / 255, blue: 0x1A / 255)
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

/// Strict typography split:
/// Serif (宋体) ONLY for the 4 authorized editorial headings; Sans-serif (苹方/SF) everywhere else.
enum WarmPaperFont {
    static func libraryTitle() -> Font {
        .system(size: 28, weight: .bold, design: .serif)
    }

    static func continueTitle() -> Font {
        .system(size: 19, weight: .semibold, design: .serif)
    }

    static func playerExpandedTitle() -> Font {
        .system(size: 19, weight: .semibold, design: .serif)
    }

    static func guideSectionTitle() -> Font {
        .system(size: 16, weight: .semibold, design: .serif)
    }

    static func listTitle() -> Font {
        .system(size: 16, weight: .medium, design: .default)
    }

    static func sectionHeader() -> Font {
        .system(size: 16, weight: .semibold, design: .default)
    }

    static func readingBody() -> Font {
        .system(size: 16, weight: .regular, design: .default)
    }

    static func meta() -> Font {
        .system(size: 13, weight: .regular, design: .default)
    }

    static func listMeta() -> Font {
        .system(size: 12.5, weight: .regular, design: .default)
    }

    static func timecode() -> Font {
        .system(size: 12, weight: .medium, design: .default).monospacedDigit()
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
                WarmPaperPlaceholderArtwork(title: episode.title, size: size)
            } else {
                WarmPaperColor.bgPlaceholder
            }
        }
        .frame(width: size, height: size)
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
    let size: CGFloat

    var body: some View {
        let labels = ArtworkImage.placeholderLabels(from: title)
        let inset = size * (28.0 / 600.0)
        let innerRadius = max(2, size * (24.0 / 600.0))
        let initialSize = max(12, size * (176.0 / 600.0))
        let subSize = max(5.5, size * (30.0 / 600.0))

        ZStack {
            WarmPaperColor.bgSubtle

            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                .stroke(WarmPaperColor.lineHairline, lineWidth: max(0.5, size * (2.0 / 600.0)))
                .padding(inset)

            VStack(spacing: size * 0.05) {
                Spacer(minLength: 0)
                Text(labels.initial)
                    .font(.system(size: initialSize, weight: .semibold, design: .serif))
                    .foregroundStyle(WarmPaperColor.inkPrimary.opacity(0.78))
                    .lineLimit(1)
                Text(labels.subLabel)
                    .font(.system(size: subSize, weight: .medium))
                    .foregroundStyle(WarmPaperColor.inkSecondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, inset * 2)
                Spacer(minLength: 0)
            }
        }
    }
}

/// Cleans duplicated show prefixes from episode titles so list rows and player headers
/// never show double-truncated copies of the same title.
enum EpisodeDisplayFormatter {
    struct DisplayParts: Equatable {
        let show: String?
        let title: String
    }

    private static let separators = [" · ", " | ", "｜", " - "]

    static func clean(title: String, explicitShow: String?) -> DisplayParts {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedExplicitShow = explicitShow?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmptyOrUncategorized

        if let show = cleanedExplicitShow {
            let stripped = stripLeadingShowPrefix(from: trimmedTitle, show: show)
            return DisplayParts(show: show, title: stripped.isEmpty ? trimmedTitle : stripped)
        }

        // Infer leading show name when title follows "Show · Episode Title" (short prefix before separator).
        for sep in [" · ", " | ", "｜"] {
            guard let range = trimmedTitle.range(of: sep) else { continue }
            let prefix = String(trimmedTitle[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(trimmedTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty, !rest.isEmpty, prefix.count <= 24,
               !prefix.contains("。"), !prefix.contains("？"), !prefix.contains("！") {
                let stripped = stripAliasRepeat(from: rest, show: prefix)
                return DisplayParts(show: prefix, title: stripped.isEmpty ? rest : stripped)
            }
        }

        return DisplayParts(show: nil, title: trimmedTitle)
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
        // Under 90 seconds, a clock (剩余 0:55) is more honest than rounding to "还剩 1 分钟".
        if rem < 90 {
            let whole = max(0, Int(rem.rounded()))
            return String(format: "剩余 %d:%02d", whole / 60, whole % 60)
        }
        let totalMinutes = max(1, Int((rem / 60).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "剩 \(hours) 小时 \(minutes) 分" : "剩 \(hours) 小时"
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

    private static func stripLeadingShowPrefix(from title: String, show: String) -> String {
        for sep in separators {
            let candidate = show + sep
            if title.localizedCaseInsensitiveHasPrefix(candidate) {
                let rest = String(title.dropFirst(candidate.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return stripAliasRepeat(from: rest, show: show)
            }
        }
        return stripAliasRepeat(from: title, show: show)
    }

    /// Strips a secondary alias prefix such as "中女电台 058 期 | ..." when show is "中女 Radio".
    private static func stripAliasRepeat(from title: String, show: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.localizedCaseInsensitiveHasPrefix(show) {
            let after = trimmed.dropFirst(show.count).trimmingCharacters(in: .whitespacesAndNewlines)
            for sep in ["·", "|", "｜", "-", "：", ":"] {
                if after.hasPrefix(sep) {
                    return String(after.dropFirst(sep.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        // Handle bilingual show alias e.g. "中女 Radio" -> "中女电台 058 期..."
        let showLead = String(show.prefix(2))
        if showLead.count == 2,
           trimmed.hasPrefix(showLead),
           let spaceIdx = trimmed.firstIndex(of: " "),
           trimmed.distance(from: trimmed.startIndex, to: spaceIdx) <= 8 {
            let firstToken = trimmed[..<spaceIdx]
            let rest = trimmed[trimmed.index(after: spaceIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if firstToken.contains("电台") || firstToken.contains("播客") || firstToken.localizedCaseInsensitiveContains("radio") {
                if !rest.isEmpty {
                    return rest
                }
            }
        }
        return trimmed
    }
}

private extension String {
    var nilIfEmptyOrUncategorized: String? {
        isEmpty || self == "未分类" ? nil : self
    }

    func localizedCaseInsensitiveHasPrefix(_ prefix: String) -> Bool {
        guard count >= prefix.count else { return false }
        let start = self.prefix(prefix.count)
        return start.compare(prefix, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
