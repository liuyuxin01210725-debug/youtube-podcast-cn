import Foundation
import XCTest
@testable import PrivateListen

final class EpisodePresentationPolicyTests: XCTestCase {
    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        suiteNames.removeAll()
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let name = "EpisodePresentationPolicyTests.\(UUID().uuidString)"
        suiteNames.append(name)
        return UserDefaults(suiteName: name)!
    }

    // MARK: - 第 1 条：字幕点一句跳转与防出声策略

    func testSeekPolicyPausedEpisodeSeeksOnlyWithoutPlaying() {
        let decision = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: false,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 10,
                targetSeconds: 40,
                intent: .tapJump
            )
        )
        XCTAssertEqual(decision.action, .seekOnly(target: 40))
        XCTAssertFalse(decision.shouldAutoplay)
        XCTAssertEqual(decision.returnAnchor, EpisodeSeekReturnAnchor(previousSeconds: 10, targetSeconds: 40))
    }

    func testSeekPolicyPlayingCurrentEpisodeContinuesPlaying() {
        let decision = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: true,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 10,
                targetSeconds: 20,
                intent: .tapJump
            )
        )
        XCTAssertEqual(decision.action, .seekAndPlay(target: 20))
        XCTAssertTrue(decision.shouldAutoplay)
        // 跨度 10s < 15s 阈值，不弹「回到刚才」
        XCTAssertNil(decision.returnAnchor)
    }

    func testSeekPolicyOtherEpisodePlayingDoesNotCountAsCurrentEpisodePlaying() {
        let decision = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: false,
                isPlayerPlaying: true,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 5,
                targetSeconds: 60,
                intent: .tapJump
            )
        )
        XCTAssertEqual(decision.action, .seekOnly(target: 60))
        XCTAssertFalse(decision.shouldAutoplay)
        // 非当前集不拿另一集进度当本集「回到刚才」
        XCTAssertNil(decision.returnAnchor)
    }

    func testSeekPolicyIgnoresTapWhileScrollingOrBlocked() {
        let scrolling = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: true,
                isScrollDeceleratingOrDragging: true,
                isInteractionBlocked: false,
                currentSeconds: 10,
                targetSeconds: 45,
                intent: .tapJump
            )
        )
        XCTAssertEqual(scrolling, .ignored)

        let blocked = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: true,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: true,
                currentSeconds: 10,
                targetSeconds: 45,
                intent: .tapJump
            )
        )
        XCTAssertEqual(blocked, .ignored)
    }

    func testSeekPolicyExplicitPlayFromHereStartsPlaybackEvenWhenPaused() {
        let decision = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: false,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 5,
                targetSeconds: 42,
                intent: .explicitPlayFromHere
            )
        )
        XCTAssertEqual(decision.action, .seekAndPlay(target: 42))
        XCTAssertTrue(decision.shouldAutoplay)
        XCTAssertEqual(decision.returnAnchor, EpisodeSeekReturnAnchor(previousSeconds: 5, targetSeconds: 42))
    }

    func testSeekPolicyReturnBackThresholdAndNoRecursiveAnchor() {
        XCTAssertEqual(EpisodeSeekPolicy.returnBackThresholdSeconds, 15.0)
        XCTAssertFalse(EpisodeSeekPolicy.shouldOfferReturnBack(from: 20, to: 34.9))
        XCTAssertTrue(EpisodeSeekPolicy.shouldOfferReturnBack(from: 20, to: 35.0))
        XCTAssertTrue(EpisodeSeekPolicy.shouldOfferReturnBack(from: 45, to: 30.0))
        XCTAssertFalse(EpisodeSeekPolicy.shouldOfferReturnBack(from: .nan, to: 40))

        let back = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: false,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 80,
                targetSeconds: 10,
                intent: .returnBack
            )
        )
        XCTAssertEqual(back.action, .seekOnly(target: 10))
        XCTAssertNil(back.returnAnchor)
    }

    func testSeekPolicyPausedJumpFromZeroAndReturnBackToZero() {
        let forward = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: false,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 0,
                targetSeconds: 40,
                intent: .tapJump
            )
        )
        XCTAssertEqual(forward.action, .seekOnly(target: 40))
        XCTAssertFalse(forward.shouldAutoplay)
        XCTAssertEqual(forward.returnAnchor, EpisodeSeekReturnAnchor(previousSeconds: 0, targetSeconds: 40))

        let backToStart = EpisodeSeekPolicy.decide(
            EpisodeSeekContext(
                isCurrentEpisode: true,
                isPlayerPlaying: false,
                isScrollDeceleratingOrDragging: false,
                isInteractionBlocked: false,
                currentSeconds: 40,
                targetSeconds: 0,
                intent: .returnBack
            )
        )
        XCTAssertEqual(backToStart.action, .seekOnly(target: 0))
        XCTAssertFalse(backToStart.shouldAutoplay)
        XCTAssertNil(backToStart.returnAnchor)

        XCTAssertTrue(PlayerPlaybackPolicy.didLandSeek(finished: true, target: 0, liveClock: 0, tolerance: 1.0))
        XCTAssertEqual(PlayerPlaybackPolicy.progressAfterSeek(target: 0, liveClock: 0), 0)
        XCTAssertEqual(PlayerPlaybackPolicy.progressAfterSeek(target: 0, liveClock: 0.4), 0.4)
        XCTAssertEqual(PlayerPlaybackPolicy.progressAfterSeek(target: 0.5, liveClock: 1.2), 0.5)
    }

    func testReturnAnchorTimeoutConstantAndActiveWindow() {
        XCTAssertEqual(EpisodeSeekPolicy.returnBackTimeoutSeconds, 15.0)
        XCTAssertGreaterThanOrEqual(EpisodeSeekPolicy.returnBackTimeoutSeconds, 12.0)
        XCTAssertLessThanOrEqual(EpisodeSeekPolicy.returnBackTimeoutSeconds, 20.0)
        XCTAssertEqual(EpisodeSeekPolicy.returnBackThresholdSeconds, 15.0)

        let t0 = Date(timeIntervalSince1970: 1_764_000_000)
        let anchor = EpisodeSeekReturnAnchor(previousSeconds: 1301, targetSeconds: 490)

        XCTAssertTrue(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: t0))
        XCTAssertEqual(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: t0), anchor)

        let mid = t0.addingTimeInterval(7.5)
        XCTAssertTrue(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: mid))
        XCTAssertEqual(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: mid), anchor)

        let justBefore = t0.addingTimeInterval(14.9)
        XCTAssertTrue(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: justBefore))
        XCTAssertEqual(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: justBefore), anchor)

        let exactBoundary = t0.addingTimeInterval(15.0)
        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: exactBoundary))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: exactBoundary))

        let justAfter = t0.addingTimeInterval(15.1)
        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: justAfter))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: justAfter))

        let twentyFourMinutesLater = t0.addingTimeInterval(24 * 60)
        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: twentyFourMinutesLater))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: twentyFourMinutesLater))
    }

    func testReturnAnchorTimeoutEdgeCasesAndBackToCurrentIndependence() {
        let t0 = Date(timeIntervalSince1970: 1_764_000_000)
        let anchor = EpisodeSeekReturnAnchor(previousSeconds: 1301, targetSeconds: 490)

        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(nil, offeredAt: t0, at: t0))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: nil, at: t0))

        let clockRollback = t0.addingTimeInterval(-1.0)
        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: clockRollback))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: clockRollback))

        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: t0, timeout: 0))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: t0, timeout: 0))
        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: t0, timeout: -5))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: t0, timeout: -5))
        XCTAssertFalse(EpisodeSeekPolicy.isReturnAnchorActive(offeredAt: t0, at: t0, timeout: .nan))
        XCTAssertNil(EpisodeSeekPolicy.activeReturnAnchor(anchor, offeredAt: t0, at: t0, timeout: .nan))

        var followState = SegmentScrollFollowState()
        followState.userDidScroll()
        followState.nodeDisappeared("A")
        XCTAssertTrue(followState.showsBackToCurrentButton(activeID: "A"))
        XCTAssertNil(
            EpisodeSeekPolicy.activeReturnAnchor(
                anchor,
                offeredAt: t0,
                at: t0.addingTimeInterval(20.0)
            )
        )
        XCTAssertTrue(followState.showsBackToCurrentButton(activeID: "A"))
    }

    // MARK: - 第 2 条：句级底栏与长按防误触

    func testSentenceTapGuardBlocksReleaseTapRightAfterLongPress() {
        var guardState = EpisodeSentenceTapGuard()
        let t0 = Date(timeIntervalSince1970: 1_764_000_000)
        XCTAssertFalse(guardState.shouldSuppressTap(sheetPresented: false, at: t0))

        guardState.recordLongPress(at: t0)
        XCTAssertTrue(guardState.shouldSuppressTap(sheetPresented: true, at: t0))
        XCTAssertTrue(guardState.shouldSuppressTap(sheetPresented: false, at: t0.addingTimeInterval(0.3)))
        XCTAssertFalse(guardState.shouldSuppressTap(sheetPresented: false, at: t0.addingTimeInterval(0.7)))
    }

    func testSentenceSheetOnlyExposesAvailableFirstPhaseActions() {
        let nodeTarget = EpisodeSentenceTarget(
            sentenceID: "C",
            text: "这是一句有真实成片时间的分段",
            timeSeconds: 40,
            originalText: "English line",
            canPlayFromHere: true
        )
        XCTAssertEqual(
            EpisodeSentenceSheetPolicy.availableActions(for: nodeTarget, canWriteListenNote: true),
            [.note, .playFromHere, .copy, .viewOriginal]
        )

        let paragraphTarget = EpisodeSentenceTarget(
            sentenceID: "paragraph-0",
            text: "这是一段没有成片时间轴绑定的译稿",
            timeSeconds: nil,
            originalText: nil,
            canPlayFromHere: false
        )
        XCTAssertEqual(
            EpisodeSentenceSheetPolicy.availableActions(for: paragraphTarget, canWriteListenNote: false),
            [.copy, .viewOriginal]
        )
    }

    // MARK: - 第 3 条：单集页签按实货显隐

    func testEpisodeTabPolicyHidesDeepReadAndQAWhenUnavailable() {
        let phaseOne = EpisodeTabPolicy.visibleTabs()
        XCTAssertEqual(phaseOne, [.captions, .guide])
        XCTAssertEqual(EpisodeTabPolicy.defaultTab(visibleTabs: phaseOne), .captions)
        XCTAssertEqual(EpisodeTabPolicy.normalizedSelection(.deepRead, visibleTabs: phaseOne), .captions)
        XCTAssertEqual(EpisodeTabPolicy.normalizedSelection(.qa, visibleTabs: phaseOne), .captions)

        let withDeepRead = EpisodeTabPolicy.visibleTabs(hasIndependentDeepRead: true, hasSegmentQA: false)
        XCTAssertEqual(withDeepRead, [.captions, .guide, .deepRead])
        XCTAssertEqual(EpisodeTabPolicy.defaultTab(visibleTabs: withDeepRead), .captions)

        let allFour = EpisodeTabPolicy.visibleTabs(hasIndependentDeepRead: true, hasSegmentQA: true)
        XCTAssertEqual(allFour, [.captions, .guide, .deepRead, .qa])
    }

    // MARK: - 第 4 条：播放器展开与折叠策略

    func testPlayerChromeExpandsOnCaptionsCollapsesOnOtherTabsAndKeyboard() {
        XCTAssertTrue(EpisodePlayerChromePolicy.isExpanded(tab: .captions, manuallyExpanded: false, isKeyboardVisible: false))
        XCTAssertFalse(EpisodePlayerChromePolicy.isExpanded(tab: .guide, manuallyExpanded: false, isKeyboardVisible: false))
        XCTAssertTrue(EpisodePlayerChromePolicy.isExpanded(tab: .guide, manuallyExpanded: true, isKeyboardVisible: false))
        // 软键盘弹起时无论当前哪个页签，都临时收窄播放器
        XCTAssertFalse(EpisodePlayerChromePolicy.isExpanded(tab: .captions, manuallyExpanded: true, isKeyboardVisible: true))
        XCTAssertFalse(EpisodePlayerChromePolicy.isExpanded(tab: .guide, manuallyExpanded: true, isKeyboardVisible: true))
    }

    // MARK: - 第 5 条：分段跟随状态补缺口

    func testFollowStateShowsBackToCurrentWhenActiveNodeLeavesViewportAndResetsPerEpisode() {
        var state = SegmentScrollFollowState()
        state.nodeAppeared("A")
        XCTAssertFalse(state.showsBackToCurrentButton(activeID: "A"))
        state.nodeDisappeared("A")
        XCTAssertTrue(state.showsBackToCurrentButton(activeID: "A"))

        state.userDidScroll()
        XCTAssertFalse(state.isFollowing)
        state.resetForNewEpisode()
        XCTAssertTrue(state.isFollowing)
        XCTAssertTrue(state.visibleNodeIDs.isEmpty)
    }

    // MARK: - 第 6 条：「先听这几段」显隐与撤掉持久化

    func testListenPicksCardVisibilityAndDismissPersistence() {
        let sampleNode = ListenViewpoint(
            id: "A",
            viewpointText: "核心观点测试文本超过八字",
            span: "译稿依据片段超过八字",
            tStart: 10,
            tEnd: 25,
            indexInclude: true,
            sourceKind: "claim",
            sourcePointId: "claim-A"
        )
        let samplePick = ListenPick(
            id: "A",
            node: sampleNode,
            tStart: 10,
            tEnd: 25,
            durationSec: 15,
            anchorSpanLabel: "依据片段约 15 秒",
            reason: "核心观点 · 有译稿依据"
        )

        XCTAssertTrue(ListenPicksCardPolicy.shouldShow(picks: [samplePick], isDismissed: false, isUnavailable: false, isPendingTranscript: false))
        XCTAssertFalse(ListenPicksCardPolicy.shouldShow(picks: [], isDismissed: false, isUnavailable: false, isPendingTranscript: false))
        XCTAssertFalse(ListenPicksCardPolicy.shouldShow(picks: [samplePick], isDismissed: true, isUnavailable: false, isPendingTranscript: false))
        XCTAssertFalse(ListenPicksCardPolicy.shouldShow(picks: [samplePick], isDismissed: false, isUnavailable: true, isPendingTranscript: false))
        XCTAssertFalse(ListenPicksCardPolicy.shouldShow(picks: [samplePick], isDismissed: false, isUnavailable: false, isPendingTranscript: true))

        let defaults = makeIsolatedDefaults()
        let store1 = ListenPicksDismissStore(defaults: defaults)
        XCTAssertFalse(store1.isDismissed(mediaKey: "ep-1"))
        store1.dismiss(mediaKey: "ep-1")
        XCTAssertTrue(store1.isDismissed(mediaKey: "ep-1"))
        XCTAssertFalse(store1.isDismissed(mediaKey: "ep-2"))

        // 重建实例验证按单集持久化记住撤掉状态
        let store2 = ListenPicksDismissStore(defaults: defaults)
        XCTAssertTrue(store2.isDismissed(mediaKey: "ep-1"))
        XCTAssertFalse(store2.isDismissed(mediaKey: "ep-2"))
    }

    // MARK: - 第 7 条：本集搜词纯逻辑

    func testEpisodeTranscriptSearchMatchesNodesAndLinesWithoutFakingLineSeekTime() {
        let nodes = [
            ListenViewpoint(id: "A", viewpointText: "推理成本下降重塑毛利", span: "讨论 Token 推理成本曲线", tStart: 12, tEnd: 28, indexInclude: true, sourceKind: "claim", sourcePointId: "c1"),
            ListenViewpoint(id: "B", viewpointText: "米曲发酵需要控温", span: "室温密封发酵七天", tStart: 60, tEnd: 80, indexInclude: true, sourceKind: "claim", sourcePointId: "c2"),
        ]
        let lines = [
            PlayerReading.Line(id: "l1", displayText: "中文段落提到推理成本和开源模型", originalText: "Inference cost curve drops fast.", start: 10, end: 25),
            PlayerReading.Line(id: "l2", displayText: "另一段无关内容", originalText: nil, start: 30, end: 40),
        ]

        XCTAssertTrue(EpisodeTranscriptSearch.search(query: "   ", nodes: nodes, lines: lines, canSeekNodes: true).isEmpty)

        // 多词 AND 匹配，并同时命中分段与译稿
        let zhHits = EpisodeTranscriptSearch.search(query: "推理 成本", nodes: nodes, lines: lines, canSeekNodes: true)
        XCTAssertEqual(zhHits.map(\.id), ["node-A", "line-0-l1"])
        XCTAssertEqual(zhHits[0].timeSeconds, 12)
        XCTAssertTrue(zhHits[0].canSeek)
        // 译稿段落不伪造可跳转成片时间
        XCTAssertNil(zhHits[1].timeSeconds)
        XCTAssertFalse(zhHits[1].canSeek)

        // 英文大小写不敏感命中原文，带出 secondaryText
        let enHits = EpisodeTranscriptSearch.search(query: "inference CURVE", nodes: nodes, lines: lines, canSeekNodes: true)
        XCTAssertEqual(enHits.map(\.id), ["line-0-l1"])
        XCTAssertEqual(enHits[0].secondaryText, "Inference cost curve drops fast.")

        // 音频未就绪时节点也标记不可跳
        let unseekableHits = EpisodeTranscriptSearch.search(query: "发酵", nodes: nodes, lines: lines, canSeekNodes: false)
        XCTAssertEqual(unseekableHits.count, 1)
        XCTAssertFalse(unseekableHits[0].canSeek)
    }

    // MARK: - 第 8 条：句级「对这句留一句」草稿合并

    func testSentenceQuoteDraftMergesCleanlyWithoutOverwritingExistingNote() {
        let quote = EpisodeSentenceQuoteDraft(timeLabel: "0:40", quoteText: "推理成本下降重塑毛利")
        let first = ListenNoteSentenceDraftPolicy.mergedDraft(existing: "", quote: quote, thought: "值得复盘")
        XCTAssertEqual(first, "「0:40」推理成本下降重塑毛利\n值得复盘")

        let appended = ListenNoteSentenceDraftPolicy.mergedDraft(existing: "原有听后感", quote: quote, thought: "追加想法")
        XCTAssertEqual(appended, "原有听后感\n\n「0:40」推理成本下降重塑毛利\n追加想法")

        let quoteOnly = ListenNoteSentenceDraftPolicy.mergedDraft(existing: "", quote: quote, thought: "   ")
        XCTAssertEqual(quoteOnly, "「0:40」推理成本下降重塑毛利")
    }
}
