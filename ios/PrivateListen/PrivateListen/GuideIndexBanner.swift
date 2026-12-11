import Foundation

/// 导读页（ExtractDetailSection.verify）顶部状态提示的文案决策。第四十八关：
/// 「库里无点段」与「点段文件在但 App 严格 Codable 读不出」时，导读页 rows 相同（都回退读导读正文）、
/// 播放页点段都为空，所以两种情况给同一句温和提示；只有点段已经读出、之后成片/译稿核实失败时，
/// 才给出跳听相关的失败提示（第五十四关起为「本集暂时无法确认，暂不支持跳听」）。
enum GuideIndexBanner {
    /// 无可读点段：以下仅供阅读。
    static let noReadablePoints = PointListening.noReadablePointsLabel + "，以下仅供阅读。"
    /// 点段索引已读出，但成片 / 译稿后续核实失败。
    /// 第五十四关：旧句「本集索引或成片尚无法核实，跳转已停用。」里「索引」「核实」「停用」偏技术；
    /// 改为与第五十关小标签「本集暂不支持跳听」、第五十三关「本集版本暂时无法确认」同口径的人话。
    /// 句末无句号（与第五十 / 五十二关跳听相关句一致）。
    static let indexVerifiedButAudioUnverified = "本集暂时无法确认，暂不支持跳听"
    /// 文字朗读路径对应的确认失败文案；播客路径与常量 `indexVerifiedButAudioUnverified` 保持原样。
    static let textReadingIndexVerifiedButAudioUnverified = "本篇暂时无法确认，暂不支持跳听"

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

    /// 第五十一关：本集本身不可用（`episode.unavailableReason != nil`：音频 / 版本原因，第五十三关起小标签
    /// 分别为「本集音频暂不可用」/「本集版本暂时无法确认」）时，
    /// 导读页顶部提示。此时 `ExtractDetailSection.indexURL` 为 nil，readIndex 得 absent，
    /// 旧逻辑会显示「尚无可用点段索引」，与同屏小标签（当时「当前音轨缺失或校验失败」/「节目版本无法验证」）矛盾。
    static let episodeUnavailable = "本集暂时无法播放，以下仅供阅读。"
    static let textReadingEpisodeUnavailable = "本篇暂时无法播放，以下仅供阅读。"

    /// 导读页 `verificationError` 文案。
    /// - Parameter laterVerificationFailed: 索引已读出之后，成片 / 译稿核实抛错。
    /// - Parameter episodeUnavailable: 本集 `unavailableReason != nil`（第五十一关，优先于点段可读状态）。
    /// - Parameter isTextReading: 文字朗读路径选用「本篇…」文案。
    static func message(index: IndexReadState, laterVerificationFailed: Bool = false,
                        episodeUnavailable: Bool = false, isTextReading: Bool = false) -> String? {
        if episodeUnavailable {
            return isTextReading ? Self.textReadingEpisodeUnavailable : Self.episodeUnavailable
        }
        switch index {
        case .absent, .presentUnreadable:
            return noReadablePoints
        case .decoded:
            guard laterVerificationFailed else { return nil }
            return isTextReading ? Self.textReadingIndexVerifiedButAudioUnverified : Self.indexVerifiedButAudioUnverified
        }
    }
}
