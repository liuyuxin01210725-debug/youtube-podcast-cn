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
        XCTAssertEqual(nodeTarget.timeLabel, "0:40")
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
        XCTAssertEqual(paragraphTarget.timeLabel, "译稿句")
        XCTAssertEqual(
            EpisodeSentenceSheetPolicy.availableActions(for: paragraphTarget, canWriteListenNote: false),
            [.copy, .viewOriginal]
        )

        let textReadingNoTimeTarget = EpisodeSentenceTarget(
            sentenceID: "paragraph-1",
            text: "星图无时间码句",
            timeSeconds: nil,
            originalText: nil,
            canPlayFromHere: false,
            isTextReading: true
        )
        XCTAssertEqual(textReadingNoTimeTarget.timeLabel, "正文句")

        let textReadingSeekableTarget = EpisodeSentenceTarget(
            sentenceID: "paragraph-2",
            text: "星图有时间码句",
            timeSeconds: 125,
            originalText: nil,
            canPlayFromHere: true,
            isTextReading: true
        )
        XCTAssertEqual(textReadingSeekableTarget.timeLabel, "2:05")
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
        let unseekableLines = [
            PlayerReading.Line(id: "l1", displayText: "中文段落提到推理成本和开源模型", originalText: "Inference cost curve drops fast.", start: 10, end: 25, isSeekable: false),
            PlayerReading.Line(id: "l2", displayText: "另一段无关内容", originalText: nil, start: 30, end: 40, isSeekable: false),
        ]

        XCTAssertTrue(EpisodeTranscriptSearch.search(query: "   ", nodes: nodes, lines: unseekableLines, canSeekNodes: true, canSeekLines: true).isEmpty)

        // N-AF-02 混合：分段可跳，无安全轴译稿（isSeekable == false）即使传 canSeekLines == true 也绝不伪造秒数
        let mixedHits = EpisodeTranscriptSearch.search(query: "推理 成本", nodes: nodes, lines: unseekableLines, canSeekNodes: true, canSeekLines: true)
        XCTAssertEqual(mixedHits.map(\.id), ["node-A", "line-0-l1"])
        XCTAssertEqual(mixedHits[0].timeSeconds, 12)
        XCTAssertTrue(mixedHits[0].canSeek)
        XCTAssertNil(mixedHits[1].timeSeconds)
        XCTAssertFalse(mixedHits[1].canSeek)

        // 英文大小写不敏感命中原文，带出 secondaryText
        let enHits = EpisodeTranscriptSearch.search(query: "inference CURVE", nodes: nodes, lines: unseekableLines, canSeekNodes: true, canSeekLines: false)
        XCTAssertEqual(enHits.map(\.id), ["line-0-l1"])
        XCTAssertEqual(enHits[0].secondaryText, "Inference cost curve drops fast.")
        XCTAssertNil(enHits[0].timeSeconds)
        XCTAssertFalse(enHits[0].canSeek)

        // 音频未就绪时节点与可跳译稿均标记不可跳
        let seekableLines = [
            PlayerReading.Line(id: "l1", displayText: "中文段落提到推理成本和开源模型", originalText: "Inference cost curve drops fast.", start: 10, end: 25, isSeekable: true),
        ]
        let runtimeBlockedHits = EpisodeTranscriptSearch.search(query: "推理 成本", nodes: nodes, lines: seekableLines, canSeekNodes: false, canSeekLines: false)
        XCTAssertEqual(runtimeBlockedHits.count, 2)
        XCTAssertFalse(runtimeBlockedHits[0].canSeek)
        XCTAssertNil(runtimeBlockedHits[1].timeSeconds)
        XCTAssertFalse(runtimeBlockedHits[1].canSeek)

        // 成片轴 + canSeekLines == true + isSeekable == true → 译稿命中可跳且带真实秒数
        let seekableLineHits = EpisodeTranscriptSearch.search(query: "推理 成本", nodes: [], lines: seekableLines, canSeekNodes: false, canSeekLines: true)
        XCTAssertEqual(seekableLineHits.map(\.id), ["line-0-l1"])
        XCTAssertEqual(seekableLineHits[0].timeSeconds, 10)
        XCTAssertTrue(seekableLineHits[0].canSeek)

        // N-AF-02 典型调用：canSeekNodes == true, canSeekLines == false
        let naf02Hits = EpisodeTranscriptSearch.search(query: "推理 成本", nodes: nodes, lines: seekableLines, canSeekNodes: true, canSeekLines: false)
        XCTAssertEqual(naf02Hits.count, 2)
        XCTAssertTrue(naf02Hits[0].canSeek)
        XCTAssertEqual(naf02Hits[0].timeSeconds, 12)
        XCTAssertFalse(naf02Hits[1].canSeek)
        XCTAssertNil(naf02Hits[1].timeSeconds)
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

    // MARK: - 第 9 条：成片译稿轴门闩与提示矩阵

    func testTranscriptSeekGateMatrix() {
        let validSHA = String(repeating: "a", count: 64)
        let otherSHA = String(repeating: "b", count: 64)
        let validTimings = [
            TranscriptSeekGate.SegmentTiming(start: 0.0, end: 12.5),
            TranscriptSeekGate.SegmentTiming(start: 12.5, end: 120.1), // 在 120.0 + 0.12 容差内
        ]

        // 安全轴通过
        XCTAssertNil(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: true,
                timeline: TranscriptSeekGate.expectedTimeline,
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: validSHA.uppercased(),
                audioDuration: 120.0,
                segmentTimings: validTimings
            )
        )

        // matchesAudio 为 false 拒绝
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: false,
                isStructuredSegments: true,
                timeline: TranscriptSeekGate.expectedTimeline,
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: validSHA,
                audioDuration: 120.0,
                segmentTimings: validTimings
            ),
            .audioHashMismatchOrNotVerified
        )

        // 缺 timeline 拒绝（Lauren Tan 类：有合法哈希、句轴在时长内仍拒绝）
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: true,
                timeline: nil,
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: validSHA,
                audioDuration: 120.0,
                segmentTimings: validTimings
            ),
            .invalidTimeline
        )

        // 非精确匹配 timeline（源轴/前缀）拒绝
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: true,
                timeline: "output.mp3.seconds.v1",
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: validSHA,
                audioDuration: 120.0,
                segmentTimings: validTimings
            ),
            .invalidTimeline
        )

        // 缺 audio_sha256 拒绝（Karol / 豆腐西传类，即使句轴在时长内）
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: true,
                timeline: TranscriptSeekGate.expectedTimeline,
                declaredAudioSHA256: nil,
                actualAudioSHA256: validSHA,
                audioDuration: 120.0,
                segmentTimings: validTimings
            ),
            .missingOrInvalidAudioSHA256
        )

        // 哈希不一致拒绝
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: true,
                timeline: TranscriptSeekGate.expectedTimeline,
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: otherSHA,
                audioDuration: 120.0,
                segmentTimings: validTimings
            ),
            .missingOrInvalidAudioSHA256
        )

        // NaN / ±infinity 拒绝
        for badTiming in [
            TranscriptSeekGate.SegmentTiming(start: .nan, end: 5),
            TranscriptSeekGate.SegmentTiming(start: 0, end: .infinity),
            TranscriptSeekGate.SegmentTiming(start: -.infinity, end: 5),
        ] {
            XCTAssertEqual(
                TranscriptSeekGate.evaluate(
                    matchesAudio: true,
                    isStructuredSegments: true,
                    timeline: TranscriptSeekGate.expectedTimeline,
                    declaredAudioSHA256: validSHA,
                    actualAudioSHA256: validSHA,
                    audioDuration: 120.0,
                    segmentTimings: [badTiming]
                ),
                .invalidSegmentTiming
            )
        }

        // 缺 start 或 end 拒绝（不得被 0 兜底放行）
        for missingTiming in [
            TranscriptSeekGate.SegmentTiming(start: nil, end: 5),
            TranscriptSeekGate.SegmentTiming(start: 0, end: nil),
        ] {
            XCTAssertEqual(
                TranscriptSeekGate.evaluate(
                    matchesAudio: true,
                    isStructuredSegments: true,
                    timeline: TranscriptSeekGate.expectedTimeline,
                    declaredAudioSHA256: validSHA,
                    actualAudioSHA256: validSHA,
                    audioDuration: 120.0,
                    segmentTimings: [missingTiming]
                ),
                .invalidSegmentTiming
            )
        }

        // 部分句越界整份拒绝（end > duration + 0.12 或 start >= duration 或 start < 0 或 start >= end）
        for outOfBounds in [
            TranscriptSeekGate.SegmentTiming(start: 10, end: 120.13),
            TranscriptSeekGate.SegmentTiming(start: 120.0, end: 120.05),
            TranscriptSeekGate.SegmentTiming(start: -0.01, end: 5.0),
            TranscriptSeekGate.SegmentTiming(start: 10.0, end: 10.0),
        ] {
            XCTAssertEqual(
                TranscriptSeekGate.evaluate(
                    matchesAudio: true,
                    isStructuredSegments: true,
                    timeline: TranscriptSeekGate.expectedTimeline,
                    declaredAudioSHA256: validSHA,
                    actualAudioSHA256: validSHA,
                    audioDuration: 120.0,
                    segmentTimings: [
                        TranscriptSeekGate.SegmentTiming(start: 0, end: 10),
                        outOfBounds,
                    ]
                ),
                .invalidSegmentTiming
            )
        }

        // 空段 / 纯 text 拆段拒绝
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: false,
                timeline: TranscriptSeekGate.expectedTimeline,
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: validSHA,
                audioDuration: 120.0,
                segmentTimings: validTimings
            ),
            .unstructuredOrEmptyLines
        )
        XCTAssertEqual(
            TranscriptSeekGate.evaluate(
                matchesAudio: true,
                isStructuredSegments: true,
                timeline: TranscriptSeekGate.expectedTimeline,
                declaredAudioSHA256: validSHA,
                actualAudioSHA256: validSHA,
                audioDuration: 120.0,
                segmentTimings: []
            ),
            .unstructuredOrEmptyLines
        )
    }

    func testEpisodeCaptionsHintMatrixStates1Through7() {
        // 1. 仅可 seek 译稿、无分段：不含「…」
        let s1 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: false, canSeekNodes: false, hasLines: true, canSeekLines: true, hasSeekableTranscript: true
        )
        XCTAssertEqual(s1, "点一句译稿跳转（暂停时仅定位不出声）；长按任意一句打开句级底栏")
        XCTAssertFalse(s1?.contains("…") == true)

        // 2. 仅不可 seek 译稿（无安全轴）、无分段：不含「点一句跳转」和「…」
        let s2 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: false, canSeekNodes: false, hasLines: true, canSeekLines: false, hasSeekableTranscript: false
        )
        XCTAssertEqual(s2, "当前译稿暂不支持点句跳转；长按任意一句打开句级底栏")
        XCTAssertFalse(s2?.contains("点一句跳转") == true)
        XCTAssertFalse(s2?.contains("…") == true)

        // 3. 可 seek 分段 + 无安全轴译稿（N-AF-02）
        let s3 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: true, hasLines: true, canSeekLines: false, hasSeekableTranscript: false
        )
        XCTAssertEqual(s3, "点分段跳转（暂停时仅定位不出声）；长按分段或译稿句、或点当前分段「…」打开句级底栏（下方译稿暂不支持点句跳转）")

        // 4. 可 seek 分段 + 可 seek 译稿
        let s4 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: true, hasLines: true, canSeekLines: true, hasSeekableTranscript: true
        )
        XCTAssertEqual(s4, "点分段或译稿句跳转（暂停时仅定位不出声）；长按分段或译稿句、或点当前分段「…」打开句级底栏")

        // 文字类：译稿 / 译稿句替换为 正文 / 正文句
        let t1 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: false, canSeekNodes: false, hasLines: true, canSeekLines: true, hasSeekableTranscript: true, isTextReading: true
        )
        XCTAssertEqual(t1, "点一句正文跳转（暂停时仅定位不出声）；长按任意一句打开句级底栏")

        let t2 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: false, canSeekNodes: false, hasLines: true, canSeekLines: false, hasSeekableTranscript: false, isTextReading: true
        )
        XCTAssertEqual(t2, "当前正文暂不支持点句跳转；长按任意一句打开句级底栏")

        let t3 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: true, hasLines: true, canSeekLines: false, hasSeekableTranscript: false, isTextReading: true
        )
        XCTAssertEqual(t3, "点分段跳转（暂停时仅定位不出声）；长按分段或正文句、或点当前分段「…」打开句级底栏（下方正文暂不支持点句跳转）")

        let t4 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: true, hasLines: true, canSeekLines: true, hasSeekableTranscript: true, isTextReading: true
        )
        XCTAssertEqual(t4, "点分段或正文句跳转（暂停时仅定位不出声）；长按分段或正文句、或点当前分段「…」打开句级底栏")

        // 5. 仅可 seek 分段、无译稿
        let s5 = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: true, hasLines: false, canSeekLines: false, hasSeekableTranscript: false
        )
        XCTAssertEqual(s5, "点分段跳转（暂停时仅定位不出声）；长按任意一段或点当前分段「…」打开句级底栏")

        // 6a. 运行时均不可 seek，有译稿（含有安全轴但运行时未就绪，不得用状态 2 文案）
        let s6aSafe = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: false, canSeekNodes: false, hasLines: true, canSeekLines: false, hasSeekableTranscript: true
        )
        XCTAssertEqual(s6aSafe, "长按任意一句打开句级底栏")
        XCTAssertNotEqual(s6aSafe, s2)

        let s6aMixed = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: false, hasLines: true, canSeekLines: false, hasSeekableTranscript: false
        )
        XCTAssertEqual(s6aMixed, "长按任意一句打开句级底栏")

        // 6b. 运行时均不可 seek，仅分段无译稿
        let s6b = EpisodeCaptionsHintPolicy.hintText(
            hasNodes: true, canSeekNodes: false, hasLines: false, canSeekLines: false, hasSeekableTranscript: false
        )
        XCTAssertEqual(s6b, "长按任意一段打开句级底栏")

        // 7. 既无分段也无译稿
        XCTAssertNil(
            EpisodeCaptionsHintPolicy.hintText(
                hasNodes: false, canSeekNodes: false, hasLines: false, canSeekLines: false, hasSeekableTranscript: false
            )
        )
    }

    func testPlayerViewCaptionsBodyWiresEpisodeCaptionsHintPolicy() throws {
        // 通过 #filePath 定位仓内 PlayerView.swift，不依赖运行目录
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var playerViewURL: URL?
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("PrivateListen/PlayerView.swift")
            if FileManager.default.fileExists(atPath: candidate.path) {
                playerViewURL = candidate
                break
            }
            let altCandidate = dir.appendingPathComponent("ios/PrivateListen/PrivateListen/PlayerView.swift")
            if FileManager.default.fileExists(atPath: altCandidate.path) {
                playerViewURL = altCandidate
                break
            }
            dir = dir.deletingLastPathComponent()
        }

        let resolvedURL = try XCTUnwrap(
            playerViewURL,
            "未能从 #filePath 向上定位到 PrivateListen/PlayerView.swift"
        )
        let source = try String(contentsOf: resolvedURL, encoding: .utf8)

        // 1) 全文件禁止再出现硬编码说谎文案或其关键片段
        XCTAssertFalse(
            source.contains("轻点句子跳到此处，长按可留一句"),
            "PlayerView.swift 仍包含已废止的硬编码字幕提示"
        )
        XCTAssertFalse(
            source.contains("轻点句子跳到此处"),
            "PlayerView.swift 不得硬编码点句跳转提示，必须由 EpisodeCaptionsHintPolicy 决策"
        )
        XCTAssertFalse(
            source.contains("长按可留一句"),
            "PlayerView.swift 不得保留过时的「长按可留一句」提示"
        )

        // 2) 精确截取 EpisodeCaptionsPane.captionsBody(reading:) 函数体
        let signature = "private func captionsBody(reading: PlayerReading)"
        let sigRange = try XCTUnwrap(
            source.range(of: signature),
            "PlayerView.swift 中未找到 \(signature)"
        )
        let bodyStart = try XCTUnwrap(
            source[sigRange.upperBound...].firstIndex(of: "{"),
            "未找到 captionsBody 函数体起始花括号"
        )

        var depth = 0
        var bodyEnd: String.Index?
        var idx = bodyStart
        while idx < source.endIndex {
            let ch = source[idx]
            if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    bodyEnd = source.index(after: idx)
                    break
                }
            }
            idx = source.index(after: idx)
        }

        let resolvedEnd = try XCTUnwrap(bodyEnd, "未能匹配 captionsBody 函数体闭合花括号")
        let captionsBodySlice = String(source[sigRange.lowerBound..<resolvedEnd])

        // 3) 锁定 if-let 判空门控（hintText == nil 不展示）、同一调用收口、5 个入参映射、Text(hintText) 绑定、dismiss 外壳与 UITest 无障碍 id
        XCTAssertFalse(
            captionsBodySlice.contains("if (hasNodes || hasLines)"),
            "captionsBody 不得保留旧的 (hasNodes || hasLines) 恒显条件，必须由 hintText != nil 门控"
        )

        let callAnchor = "if let hintText = EpisodeCaptionsHintPolicy.hintText("
        let callRange = try XCTUnwrap(
            captionsBodySlice.range(of: callAnchor),
            "captionsBody 必须通过 if let hintText = EpisodeCaptionsHintPolicy.hintText(...) 解包门控"
        )
        let afterCall = captionsBodySlice[callRange.lowerBound...]
        let headerEnd = try XCTUnwrap(
            afterCall.firstIndex(of: "{"),
            "未找到 if let hintText = EpisodeCaptionsHintPolicy.hintText(...) 条件块的起始花括号"
        )
        let callHeaderRaw = String(afterCall[...headerEnd])
        let callHeaderCompact = callHeaderRaw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        XCTAssertFalse(
            callHeaderCompact.contains("??"),
            "hintText 门控不得使用 ?? 空壳兜底，必须在 nil 时整块不展示"
        )
        XCTAssertTrue(
            callHeaderCompact.hasSuffix("), !dismissedCaptionTip {"),
            "同一 EpisodeCaptionsHintPolicy.hintText(...) 调用必须直接以 ), !dismissedCaptionTip { 收口"
        )
        XCTAssertTrue(
            callHeaderCompact.contains("hasNodes: hasNodes"),
            "captionsBody 必须透传 hasNodes: hasNodes"
        )
        XCTAssertTrue(
            callHeaderCompact.contains("canSeekNodes: nodesSeekable"),
            "captionsBody 必须透传 canSeekNodes: nodesSeekable"
        )
        XCTAssertTrue(
            callHeaderCompact.contains("hasLines: hasLines"),
            "captionsBody 必须透传 hasLines: hasLines"
        )
        XCTAssertTrue(
            callHeaderCompact.contains("canSeekLines: linesSeekable"),
            "captionsBody 必须透传 canSeekLines: linesSeekable"
        )
        XCTAssertTrue(
            callHeaderCompact.contains("hasSeekableTranscript: reading.hasSeekableTranscript"),
            "captionsBody 必须透传 reading.hasSeekableTranscript 给策略矩阵"
        )

        var tipDepth = 0
        var tipEnd: String.Index?
        var tipIdx = headerEnd
        while tipIdx < afterCall.endIndex {
            let ch = afterCall[tipIdx]
            if ch == "{" {
                tipDepth += 1
            } else if ch == "}" {
                tipDepth -= 1
                if tipDepth == 0 {
                    tipEnd = afterCall.index(after: tipIdx)
                    break
                }
            }
            tipIdx = afterCall.index(after: tipIdx)
        }
        let resolvedTipEnd = try XCTUnwrap(tipEnd, "未能匹配 if let hintText 条件块闭合花括号")
        let tipBranchSlice = String(afterCall[..<resolvedTipEnd])

        let textRange = try XCTUnwrap(
            tipBranchSlice.range(of: "Text(hintText)"),
            "captionsBody 顶部 tip 正文必须直接渲染策略返回值 Text(hintText)"
        )
        let idRange = try XCTUnwrap(
            tipBranchSlice.range(of: ".accessibilityIdentifier(\"player.reading.originalHint\")"),
            "captionsBody 顶部 tip 文本必须恢复 player.reading.originalHint 标识符"
        )
        XCTAssertLessThan(
            textRange.upperBound,
            idRange.lowerBound,
            "player.reading.originalHint 必须挂在 Text(hintText) 链上"
        )
        let betweenTextAndID = String(tipBranchSlice[textRange.upperBound..<idRange.lowerBound])
        XCTAssertFalse(
            betweenTextAndID.contains("Spacer(") || betweenTextAndID.contains("Button"),
            "player.reading.originalHint 必须直接附着在 Text(hintText) 上，不得挂到其他控件"
        )
        XCTAssertTrue(
            tipBranchSlice.contains("dismissedCaptionTip = true"),
            "captionsBody 必须保留关闭按钮写入 dismissedCaptionTip = true 的行为"
        )
    }

    func testSeekableTranscriptLineSentenceSheetAndNoBackToCurrentRegression() {
        let seekableLineTarget = EpisodeSentenceTarget(
            sentenceID: "paragraph-0",
            text: "这是一句通过成片译稿轴门闩的句子",
            timeSeconds: 42.5,
            originalText: "This line passed the gate.",
            canPlayFromHere: true
        )
        XCTAssertEqual(
            EpisodeSentenceSheetPolicy.availableActions(for: seekableLineTarget, canWriteListenNote: true),
            [.note, .playFromHere, .copy, .viewOriginal]
        )

        let unseekableLineTarget = EpisodeSentenceTarget(
            sentenceID: "paragraph-1",
            text: "未通过门闩的译稿句",
            timeSeconds: nil,
            originalText: nil,
            canPlayFromHere: false
        )
        XCTAssertEqual(
            EpisodeSentenceSheetPolicy.availableActions(for: unseekableLineTarget, canWriteListenNote: true),
            [.note, .copy, .viewOriginal]
        )

        // 7 个安全集在 audio != nil 且 nodes.isEmpty 时，不会触发 activeNodeID 或「回到当前」
        XCTAssertNil(
            SegmentPlaybackTracker.activeNodeID(
                at: 25,
                in: [],
                duration: 120,
                isCurrentEpisode: true,
                isAudioCurrent: true,
                isPendingTranscript: false,
                isUnavailable: false
            )
        )
        var followState = SegmentScrollFollowState()
        followState.userDidScroll()
        XCTAssertFalse(followState.showsBackToCurrentButton(activeID: nil))

        // Line.seekSeconds 仅在 isSeekable == true 且有限非负时返回秒数
        let seekableLine = PlayerReading.Line(id: "s1", displayText: "可跳", originalText: nil, start: 12.5, end: 18.0, isSeekable: true)
        XCTAssertEqual(seekableLine.seekSeconds, 12.5)
        let lockedLine = PlayerReading.Line(id: "s2", displayText: "不可跳", originalText: nil, start: 12.5, end: 18.0, isSeekable: false)
        XCTAssertNil(lockedLine.seekSeconds)
    }
}
