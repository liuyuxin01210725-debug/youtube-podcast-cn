import ImageIO
import MediaPlayer
import UIKit

enum ArtworkImage {
    struct ThumbnailKey: Hashable, Sendable {
        let mediaKey: String
        let artworkFile: String
        let artworkKind: String
        let pixelSize: Int

        var cacheKey: NSString {
            "\(mediaKey)|\(artworkFile)|\(artworkKind)|\(pixelSize)" as NSString
        }
    }

    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 200
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private static let decodeCoordinator = ThumbnailDecodeCoordinator()

    static func thumbnailPixelBucket(for pointSize: CGFloat, displayScale: CGFloat) -> Int {
        let scale = max(displayScale, 1)
        let needed = Int((pointSize * scale).rounded(.up))
        if needed <= 168 { return 168 }
        if needed <= 204 { return 204 }
        return min(needed, 400)
    }

    static func thumbnailKey(for episode: Episode, pointSize: CGFloat, displayScale: CGFloat) -> ThumbnailKey {
        ThumbnailKey(
            mediaKey: episode.mediaKey,
            artworkFile: episode.artworkFile ?? "",
            artworkKind: episode.artworkKind ?? "",
            pixelSize: thumbnailPixelBucket(for: pointSize, displayScale: displayScale)
        )
    }

    static func clearThumbnailCache() {
        thumbnailCache.removeAllObjects()
    }

    static func cachedThumbnail(for episode: Episode, pointSize: CGFloat, displayScale: CGFloat) -> UIImage? {
        guard episode.artworkKind != "placeholder", episode.artworkURL != nil else { return nil }
        let key = thumbnailKey(for: episode, pointSize: pointSize, displayScale: displayScale)
        return thumbnailCache.object(forKey: key.cacheKey)
    }

    static func loadThumbnail(for episode: Episode, pointSize: CGFloat, displayScale: CGFloat) async -> UIImage? {
        guard episode.artworkKind != "placeholder", let url = episode.artworkURL else { return nil }
        let key = thumbnailKey(for: episode, pointSize: pointSize, displayScale: displayScale)
        if let cached = thumbnailCache.object(forKey: key.cacheKey) {
            return cached
        }
        return await decodeCoordinator.load(key: key, url: url, mediaKey: episode.mediaKey)
    }

    static func prewarmThumbnails(for episodes: [Episode], pointSize: CGFloat, displayScale: CGFloat) {
        let candidates = episodes.filter { $0.artworkKind != "placeholder" && $0.artworkURL != nil }
        guard !candidates.isEmpty else { return }
        Task.detached(priority: .utility) {
            for episode in candidates {
                if Task.isCancelled { break }
                if cachedThumbnail(for: episode, pointSize: pointSize, displayScale: displayScale) != nil {
                    continue
                }
                _ = await loadThumbnail(for: episode, pointSize: pointSize, displayScale: displayScale)
            }
        }
    }

    static func decodeThumbnail(at url: URL, maxPixelSize: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    fileprivate static func storeThumbnail(_ image: UIImage, for key: ThumbnailKey) {
        let cost: Int
        if let cgImage = image.cgImage {
            cost = cgImage.bytesPerRow * cgImage.height
        } else {
            cost = Int(image.size.width * image.size.height * 4)
        }
        thumbnailCache.setObject(image, forKey: key.cacheKey, cost: max(1, cost))
    }

    static func placeholderLabels(from title: String, explicitShow: String? = nil) -> (initial: String, subLabel: String) {
        let parts = EpisodeDisplayFormatter.clean(title: title, explicitShow: explicitShow)
        let useCleanTitleForInitial = EpisodeDisplayFormatter.isTextReading(title: title, explicitShow: explicitShow)
        let labelSource = (useCleanTitleForInitial ? parts.title : (parts.show ?? parts.title))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = firstDisplayInitial(in: labelSource) ?? "声"
        let subLabel = parts.show ?? "声间"
        return (initial, subLabel)
    }

    private static func firstDisplayInitial(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        if let meaningful = text.first(where: { ch in
            ch.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        }) {
            return String(meaningful).uppercased()
        }
        return text.first.map { String($0).uppercased() }
    }

    static func nowPlayingItem(for episode: Episode) -> MPMediaItemArtwork {
        let image = nowPlayingUIImage(for: episode)
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// Legacy synchronous path kept for compatibility; UI views must use cachedThumbnail/loadThumbnail.
    static func uiImage(for episode: Episode) -> UIImage {
        nowPlayingUIImage(for: episode)
    }

    private static func nowPlayingUIImage(for episode: Episode) -> UIImage {
        if episode.artworkKind != "placeholder",
           let url = episode.artworkURL,
           let image = loadImage(at: url) {
            return preparedForNowPlaying(image)
        }
        if let url = episode.artworkURL, episode.artworkKind != "placeholder" {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        return generated(from: episode.title, explicitShow: episode.show)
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
        if scale <= 1.01 && image.scale == 1 { return image }
        let size = CGSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func generated(from title: String, explicitShow: String? = nil) -> UIImage {
        let size = CGSize(width: 600, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let labels = placeholderLabels(from: title, explicitShow: explicitShow)
        let initial = labels.initial
        let subLabel = labels.subLabel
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

private actor ThumbnailDecodeCoordinator {
    private let maxConcurrent = 4
    private var activeCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var inFlight: [ArtworkImage.ThumbnailKey: Task<UIImage?, Never>] = [:]
    private var ubiquitousDownloadRequested: Set<String> = []

    func load(key: ArtworkImage.ThumbnailKey, url: URL, mediaKey: String) async -> UIImage? {
        if let existing = inFlight[key] {
            return await existing.value
        }

        let task = Task<UIImage?, Never> {
            await acquireSlot()
            let decoded = await Task.detached(priority: .utility) {
                ArtworkImage.decodeThumbnail(at: url, maxPixelSize: key.pixelSize)
            }.value
            releaseSlot()
            return decoded
        }

        inFlight[key] = task
        let image = await task.value
        inFlight[key] = nil

        if let image {
            ArtworkImage.storeThumbnail(image, for: key)
        } else if !ubiquitousDownloadRequested.contains(mediaKey) {
            ubiquitousDownloadRequested.insert(mediaKey)
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }

        return image
    }

    private func acquireSlot() async {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}
