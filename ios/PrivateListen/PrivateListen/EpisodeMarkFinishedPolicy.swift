import Foundation

/// 播放页「标为已听完」入口与已听完状态展示策略。
/// 列表左滑「已听完」已彻底移除，本策略不提供列表左滑开关。
enum EpisodeMarkFinishedPolicy {
    static let actionTitle = "标为已听完"
    static let markingTitle = "正在标记…"
    static let doneBadgeText = "· 已听完"
    static let dialogTitle = "标为已听完？"
    static let cancelTitle = "取消"
    static let saveFailedMessage = "未能标为已听完，本地进度未保存，请重试。"

    /// 居中胶囊入口仅在「展开态 + 键盘未弹出 + 该集未听完」时渲染。
    static func showsActionCapsule(
        isFinished: Bool,
        isChromeExpanded: Bool,
        isKeyboardVisible: Bool
    ) -> Bool {
        !isFinished && isChromeExpanded && !isKeyboardVisible
    }

    /// 非交互「· 已听完」状态标签仅在展开态头部元信息行渲染（避免挤占折叠态单行标题）。
    static func showsExpandedDoneLabel(
        isFinished: Bool,
        isChromeExpanded: Bool
    ) -> Bool {
        isFinished && isChromeExpanded
    }

    static func buttonTitle(isMarking: Bool) -> String {
        isMarking ? markingTitle : actionTitle
    }

    static func confirmationMessage(episodeTitle: String) -> String {
        "将「\(episodeTitle)」移入已听，不再留在未听完列表。"
    }
}
