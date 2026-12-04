import XCTest
import MediaPlayer
import UIKit
@testable import PrivateListen

final class ArtworkThumbnailCacheTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        ArtworkImage.clearThumbnailCache()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtworkThumbnailCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ArtworkImage.clearThumbnailCache()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testDecodeThumbnailDownsamplesLargeAndDoesNotUpscaleSmall() throws {
        let largeURL = tempDir.appendingPathComponent("large.png")
        let smallURL = tempDir.appendingPathComponent("small.png")
        try writePNG(width: 1200, height: 900, to: largeURL)
        try writePNG(width: 120, height: 90, to: smallURL)

        let bucket = ArtworkImage.thumbnailPixelBucket(for: 56, displayScale: 3)
        XCTAssertEqual(bucket, 168)

        let largeThumb = try XCTUnwrap(ArtworkImage.decodeThumbnail(at: largeURL, maxPixelSize: bucket))
        let largeCG = try XCTUnwrap(largeThumb.cgImage)
        XCTAssertLessThanOrEqual(max(largeCG.width, largeCG.height), 168)
        XCTAssertLessThan(max(largeCG.width, largeCG.height), 600)
        XCTAssertEqual(largeThumb.scale, 1)

        let smallThumb = try XCTUnwrap(ArtworkImage.decodeThumbnail(at: smallURL, maxPixelSize: bucket))
        let smallCG = try XCTUnwrap(smallThumb.cgImage)
        XCTAssertLessThanOrEqual(max(smallCG.width, smallCG.height), 168)
        XCTAssertLessThan(max(smallCG.width, smallCG.height), 600)
    }

    func testNowPlayingItemStays600pxAtScale1() throws {
        let coverURL = tempDir.appendingPathComponent("cover.png")
        try writePNG(width: 240, height: 240, to: coverURL)

        let episode = makeEpisode(id: "ep-nowplaying", artworkFile: "cover.png", artworkKind: "thumbnail")
        let artwork = ArtworkImage.nowPlayingItem(for: episode)
        let image = try XCTUnwrap(artwork.image(at: CGSize(width: 600, height: 600)))
        let cg = try XCTUnwrap(image.cgImage)

        XCTAssertEqual(image.scale, 1)
        XCTAssertGreaterThanOrEqual(cg.width, 600)
        XCTAssertGreaterThanOrEqual(cg.height, 600)
        XCTAssertLessThan(cg.width, 1800)
        XCTAssertLessThan(cg.height, 1800)
    }

    func testThumbnailCacheHitInvalidationAndClear() async throws {
        let coverPNG = tempDir.appendingPathComponent("cover.png")
        try writePNG(width: 800, height: 800, to: coverPNG)

        let ep1 = makeEpisode(id: "ep-cache", artworkFile: "cover.png", artworkKind: "thumbnail", mediaRevision: "rev1")
        let loaded = await ArtworkImage.loadThumbnail(for: ep1, pointSize: 56, displayScale: 3)
        XCTAssertNotNil(loaded)

        // Delete file from disk; cached lookup & load must still hit memory cache.
        try FileManager.default.removeItem(at: coverPNG)
        XCTAssertNotNil(ArtworkImage.cachedThumbnail(for: ep1, pointSize: 56, displayScale: 3))
        let hitAfterDelete = await ArtworkImage.loadThumbnail(for: ep1, pointSize: 56, displayScale: 3)
        XCTAssertNotNil(hitAfterDelete)

        // Changing mediaRevision or artworkFile must not hit the stale cache entry.
        let epRevised = makeEpisode(id: "ep-cache", artworkFile: "cover.png", artworkKind: "thumbnail", mediaRevision: "rev2")
        XCTAssertNil(ArtworkImage.cachedThumbnail(for: epRevised, pointSize: 56, displayScale: 3))

        let epOtherFile = makeEpisode(id: "ep-cache", artworkFile: "cover.jpg", artworkKind: "thumbnail", mediaRevision: "rev1")
        XCTAssertNil(ArtworkImage.cachedThumbnail(for: epOtherFile, pointSize: 56, displayScale: 3))

        // Clearing cache removes all entries.
        ArtworkImage.clearThumbnailCache()
        XCTAssertNil(ArtworkImage.cachedThumbnail(for: ep1, pointSize: 56, displayScale: 3))
    }

    func testPlaceholderEpisodeReturnsNilThumbnailAndConsistentLabels() async throws {
        let coverURL = tempDir.appendingPathComponent("cover.png")
        try writePNG(width: 800, height: 800, to: coverURL)

        let placeholderEp = makeEpisode(id: "ep-placeholder", title: "词元之外 · #011 测试标题", artworkFile: "cover.png", artworkKind: "placeholder")
        XCTAssertNil(ArtworkImage.cachedThumbnail(for: placeholderEp, pointSize: 56, displayScale: 3))
        let loaded = await ArtworkImage.loadThumbnail(for: placeholderEp, pointSize: 56, displayScale: 3)
        XCTAssertNil(loaded)

        let labels = ArtworkImage.placeholderLabels(from: "词元之外 · #011 测试标题")
        XCTAssertEqual(labels.initial, "词")
        XCTAssertEqual(labels.subLabel, "词元之外")
    }

    private func makeEpisode(
        id: String,
        title: String = "测试节目 · 第 1 期",
        artworkFile: String?,
        artworkKind: String?,
        mediaRevision: String? = nil
    ) -> Episode {
        Episode(
            id: id,
            title: title,
            show: nil,
            guests: [],
            lensIds: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSec: 600,
            audioURL: tempDir.appendingPathComponent("audio.mp3"),
            downloading: false,
            artworkFile: artworkFile,
            artworkKind: artworkKind,
            pendingTranscript: nil,
            mediaRevision: mediaRevision
        )
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let data = try XCTUnwrap(image.pngData())
        try data.write(to: url)
    }
}
