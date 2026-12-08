// Linux-only stand-ins (AVFoundation / CryptoKit / PlayerReading / Episode) so the 第四十八–五十关导读提示/小标签检查
// can compile the App's real PointListening / ExtractDisplay decoders on Linux. Never part of the iOS target.
import Foundation
// Hashing is stubbed (zeros); the checks only exercise JSON decoding and row selection.
struct SHA256 {
    init() {}
    struct Digest: Sequence {
        let b: [UInt8]
        func makeIterator() -> IndexingIterator<[UInt8]> { b.makeIterator() }
    }
    mutating func update(data: Data) {}
    func finalize() -> Digest { Digest(b: Array(repeating: 0, count: 32)) }
    static func hash(data: Data) -> Digest { Digest(b: Array(repeating: 0, count: 32)) }
}
enum AVAsyncProperty { case duration }
struct AVURLAsset {
    init(url: URL) {}
    struct Loaded { var seconds: Double { 1 } }
    func load(_ k: AVAsyncProperty) async throws -> Loaded { Loaded() }
    static let duration = AVAsyncProperty.duration
}
enum PlayerReading {
    // 第五十关：替身句轴只为让 refusal 走到「本条对不上成片译稿句」分支；匹配规则与 PlayerReading.Line 同口径
    // （seekable + 起止秒在 0.05s 容差内 + 句文本 UTF-8 包含 span）。
    struct Line {
        var id: String = ""
        var displayText: String = ""
        var originalText: String? = nil
        var start: Double? = nil
        var end: Double? = nil
        var seekable: Bool = false
        init(id: String = "", displayText: String, originalText: String? = nil, start: Double?, end: Double?, isSeekable: Bool = false) {
            self.id = id; self.displayText = displayText; self.originalText = originalText
            self.start = start; self.end = end; self.seekable = isSeekable
        }
        var isSeekable: Bool { seekable }
        func matchesPointListen(needle: Data, start rowStart: Double, end rowEnd: Double) -> Bool {
            guard seekable, let start, let end, abs(start - rowStart) <= 0.05, abs(end - rowEnd) <= 0.05 else { return false }
            return Data(TranscriptFingerprint.removingPythonWhitespace(displayText).utf8).range(of: needle) != nil
        }
    }
    struct TranscriptSnapshot { var seekableLines: [Line] { [] }; var bodyHash: String? { nil } }
    static func currentTranscript(for episode: Episode, audio: PointListenAudio) -> TranscriptSnapshot? { nil }
    // 与 PlayerReading.pointListenWindow 同：起止有限即返回窗口。
    static func pointListenWindow(start: Double, end: Double) -> (start: Double, end: Double)? {
        guard start.isFinite, end.isFinite else { return nil }
        return (start, end)
    }
}
struct Episode { var id: String; var audioURL: URL }
