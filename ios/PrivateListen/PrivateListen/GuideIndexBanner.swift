import Foundation

/// 导读页（ExtractDetailSection.verify）顶部状态提示的文案决策。第四十八关：
/// 「库里无点段」与「点段文件在但 App 严格 Codable 读不出」时，导读页 rows 相同（都回退读导读正文）、
/// 播放页点段都为空，所以两种情况给同一句温和提示；只有点段已经读出、之后成片/译稿核实失败时，
/// 才保留「跳转已停用」那句。
enum GuideIndexBanner {
    /// 无可读点段：以下仅供阅读。
    static let noReadablePoints = PointListening.noReadablePointsLabel + "，以下仅供阅读。"
    /// 点段索引已读出，但成片 / 译稿后续核实失败。
    static let indexVerifiedButAudioUnverified = "本集索引或成片尚无法核实，跳转已停用。"

    /// point-listen.json 对 App 的可读状态。
    enum IndexReadState: Equatable {
        /// 没有 point-listen.json（或本集不可用，拿不到索引路径）。
        case absent
        /// 文件在，但严格 Codable 读不出。
        case presentUnreadable
        /// 严格 Codable 已读出。
        case decoded
    }

    /// 与 ExtractDetailSection.verify() 相同的读取：
    /// 路径为空 / 文件不存在 → absent；读字节或严格解码失败 → presentUnreadable；否则 decoded（带回索引）。
    static func readIndex(at url: URL?) -> (state: IndexReadState, index: PointListenIndex?) {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return (.absent, nil) }
        guard let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(PointListenIndex.self, from: data) else {
            return (.presentUnreadable, nil)
        }
        return (.decoded, index)
    }

    /// 导读页 `verificationError` 文案。
    /// - Parameter laterVerificationFailed: 索引已读出之后，成片 / 译稿核实抛错。
    static func message(index: IndexReadState, laterVerificationFailed: Bool = false) -> String? {
        switch index {
        case .absent, .presentUnreadable:
            return noReadablePoints
        case .decoded:
            return laterVerificationFailed ? indexVerifiedButAudioUnverified : nil
        }
    }
}
