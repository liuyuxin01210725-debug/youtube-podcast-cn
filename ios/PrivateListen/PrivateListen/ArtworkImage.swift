import MediaPlayer
import UIKit

enum ArtworkImage {
    static func nowPlayingItem(for episode: Episode) -> MPMediaItemArtwork {
        let image = uiImage(for: episode)
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    static func uiImage(for episode: Episode) -> UIImage {
        if episode.artworkKind != "placeholder",
           let url = episode.artworkURL,
           let image = loadImage(at: url) {
            return preparedForNowPlaying(image)
        }
        if let url = episode.artworkURL, episode.artworkKind != "placeholder" {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        return generated(from: episode.title)
    }

    /// Do not reuse LocalAudio.isPlayable — that rejects iCloud placeholders and is meant for mp3.
    private static func loadImage(at url: URL) -> UIImage? {
        if let data = try? Data(contentsOf: url),
           let image = UIImage(data: data),
           image.size.width > 1 {
            return image
        }
        if FileManager.default.fileExists(atPath: url.path),
           let image = UIImage(contentsOfFile: url.path),
           image.size.width > 1 {
            return image
        }
        return nil
    }

    /// Lock screen artwork looks blank or soft when the source is a small YouTube thumb.
    private static func preparedForNowPlaying(_ image: UIImage) -> UIImage {
        let minSide: CGFloat = 600
        let width = image.size.width
        let height = image.size.height
        guard width > 0, height > 0 else { return image }
        let scale = max(minSide / width, minSide / height, 1)
        if scale <= 1.01 { return image }
        let size = CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func generated(from title: String) -> UIImage {
        let size = CGSize(width: 600, height: 600)
        let renderer = UIGraphicsImageRenderer(size: size)
        let parts = EpisodeDisplayFormatter.clean(title: title, explicitShow: nil)
        let labelSource = (parts.show ?? parts.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = labelSource.first.map { String($0).uppercased() } ?? "声"
        let subLabel = parts.show ?? "声间"
        return renderer.image { _ in
            UIColor(red: 0xF2 / 255, green: 0xED / 255, blue: 0xE4 / 255, alpha: 1).setFill()
            UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()

            let inkPrimary = UIColor(red: 0x1F / 255, green: 0x1D / 255, blue: 0x1A / 255, alpha: 0.78)
            let inkSecondary = UIColor(red: 0x6E / 255, green: 0x68 / 255, blue: 0x60 / 255, alpha: 0.85)
            let hairline = UIColor(red: 0xEA / 255, green: 0xE4 / 255, blue: 0xDA / 255, alpha: 1)

            hairline.setStroke()
            let insetRect = CGRect(x: 28, y: 28, width: 544, height: 544)
            let borderPath = UIBezierPath(roundedRect: insetRect, cornerRadius: 24)
            borderPath.lineWidth = 2
            borderPath.stroke()

            let initialStyle = NSMutableParagraphStyle()
            initialStyle.alignment = .center
            let serifDescriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .largeTitle).withDesign(.serif)
            let initialFont = serifDescriptor.map { UIFont(descriptor: $0, size: 176) } ?? UIFont.systemFont(ofSize: 176, weight: .semibold)
            (initial as NSString).draw(in: CGRect(x: 48, y: 155, width: 504, height: 220), withAttributes: [
                .font: initialFont,
                .foregroundColor: inkPrimary,
                .paragraphStyle: initialStyle,
            ])

            let showStyle = NSMutableParagraphStyle()
            showStyle.alignment = .center
            showStyle.lineBreakMode = .byTruncatingTail
            (subLabel as NSString).draw(in: CGRect(x: 56, y: 430, width: 488, height: 64), withAttributes: [
                .font: UIFont.systemFont(ofSize: 30, weight: .medium),
                .foregroundColor: inkSecondary,
                .paragraphStyle: showStyle,
            ])
        }
    }
}
