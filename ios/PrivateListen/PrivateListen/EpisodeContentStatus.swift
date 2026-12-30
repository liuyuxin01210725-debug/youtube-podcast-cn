import Foundation

enum HumanReviewState: Equatable {
    case pending
}

enum EpisodeContentKind: Equatable {
    case chineseOriginal
    case verifying
    case chineseMaster
    case pendingSample
    case pendingSampleInvalid
    case unverifiedAudio
    case downloading
    case unavailableAudio
    case unavailableRevision
}

/// 第五十五关：「本集信息」弹窗（PlayerView）与资料库行待核稿徽章（LibraryView）的内容状态字改人话。
/// 版本 / 音频不可用两支的主标签与徽章直接取第五十三关共用枚举 `Episode.UnavailableReason` 的展示字
/// （「本集版本暂时无法确认」/「本集音频暂不可用」），与资料库行 meta、播放器错误区同句。
/// 旧字：「待核听样（校验失败）」/「待核听样·校验失败」、「版本待核」/「版本校验未通过 · 暂不可播」、「音轨不可用」/「暂无可用音频」。
/// 只换字：分支顺序、kind 与 humanReview 判定不变。
struct EpisodeContentStatus: Equatable {
    let kind: EpisodeContentKind
    let humanReview: HumanReviewState
    let primaryLabel: String
    let reviewLabel: String
    let detailLabel: String
    let listBadgeLabel: String?

    var playerSummaryLabel: String {
        "\(primaryLabel) · \(detailLabel)"
    }

    static func resolve(episode: Episode, isPlayableNow: Bool? = nil) -> EpisodeContentStatus {
        let review: HumanReviewState = .pending
        let reviewText = "尚未人工核对"

        if episode.pendingTranscript == .invalid {
            return EpisodeContentStatus(
                kind: .pendingSampleInvalid,
                humanReview: review,
                primaryLabel: "试听稿暂时无法读取",
                reviewLabel: reviewText,
                detailLabel: "机器转写 · \(reviewText)",
                listBadgeLabel: "试听稿暂时无法读取"
            )
        }
        if episode.unavailableReason == .revision {
            return EpisodeContentStatus(
                kind: .unavailableRevision,
                humanReview: review,
                primaryLabel: Episode.UnavailableReason.revision.label(isTextReading: episode.isTextReading),
                reviewLabel: reviewText,
                detailLabel: "暂不可播 · \(reviewText)",
                listBadgeLabel: Episode.UnavailableReason.revision.label(isTextReading: episode.isTextReading)
            )
        }
        if episode.downloading {
            return EpisodeContentStatus(
                kind: .downloading,
                humanReview: review,
                primaryLabel: "下载中",
                reviewLabel: reviewText,
                detailLabel: "正在从 iCloud 下载 · \(reviewText)",
                listBadgeLabel: nil
            )
        }
        if episode.declaresChineseOriginal && !episode.originalVerified && episode.unavailableReason == nil {
            return EpisodeContentStatus(kind: .verifying, humanReview: review, primaryLabel: "正在核验",
                                        reviewLabel: reviewText, detailLabel: reviewText, listBadgeLabel: nil)
        }
        if episode.unavailableReason == .audio || !(isPlayableNow ?? episode.isPlayableNow) {
            return EpisodeContentStatus(
                kind: .unavailableAudio,
                humanReview: review,
                primaryLabel: Episode.UnavailableReason.audio.label(isTextReading: episode.isTextReading),
                reviewLabel: reviewText,
                detailLabel: reviewText,
                listBadgeLabel: Episode.UnavailableReason.audio.label(isTextReading: episode.isTextReading)
            )
        }
        if episode.pendingTranscript != nil {
            return EpisodeContentStatus(
                kind: .pendingSample,
                humanReview: review,
                primaryLabel: "试听稿",
                reviewLabel: reviewText,
                detailLabel: "中文原音 · 机器转写 · \(reviewText)",
                listBadgeLabel: "试听稿"
            )
        }
        if episode.isChineseOriginal {
            return EpisodeContentStatus(kind: .chineseOriginal, humanReview: review, primaryLabel: "中文原声",
                                        reviewLabel: reviewText, detailLabel: "机器转写 · 尚未人工核对", listBadgeLabel: nil)
        }
        let hasCompleteRevision = episode.mediaRevision != nil
            && (episode.revisionFiles?.isSuperset(of: MediaRevision.requiredFiles) == true)
        let hasLegacyRenderSidecar = episode.mediaRevision == nil && episode.hasChineseRenderSidecar
        if episode.audioKind == "tts" || hasCompleteRevision || hasLegacyRenderSidecar {
            return EpisodeContentStatus(
                kind: .chineseMaster,
                humanReview: review,
                primaryLabel: "中文成片",
                reviewLabel: reviewText,
                detailLabel: reviewText,
                listBadgeLabel: nil
            )
        }
        return EpisodeContentStatus(
            kind: .unverifiedAudio,
            humanReview: review,
            primaryLabel: "来源未确认",
            reviewLabel: reviewText,
            detailLabel: "有音频 · 缺成片信息 · \(reviewText)",
            listBadgeLabel: "来源未确认"
        )
    }
}
