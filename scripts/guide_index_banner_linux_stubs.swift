// Linux-only stand-ins (AVFoundation / CryptoKit / PlayerReading / Episode) so the 第四十八关导读提示检查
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
    struct Line { var isSeekable: Bool { false }; func matchesPointListen(needle: Data, start: Double, end: Double) -> Bool { false } }
    struct TranscriptSnapshot { var seekableLines: [Line] { [] }; var bodyHash: String? { nil } }
    static func currentTranscript(for episode: Episode, audio: PointListenAudio) -> TranscriptSnapshot? { nil }
    static func pointListenWindow(start: Double, end: Double) -> (start: Double, end: Double)? { nil }
}
struct Episode { var id: String; var audioURL: URL }
