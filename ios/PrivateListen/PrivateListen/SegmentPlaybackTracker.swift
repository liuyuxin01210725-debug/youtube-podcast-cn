import Foundation
import Combine

enum SegmentPlaybackTracker {
    static func activeNodeID(
        at seconds: Double,
        in nodes: [ListenViewpoint],
        duration: Double,
        isCurrentEpisode: Bool,
        isAudioCurrent: Bool,
        isPendingTranscript: Bool,
        isUnavailable: Bool
    ) -> String? {
        guard isCurrentEpisode, isAudioCurrent, !isPendingTranscript, !isUnavailable else {
            return nil
        }
        return activeNodeID(at: seconds, in: nodes, duration: duration)
    }

    static func activeNodeID(
        at seconds: Double,
        in nodes: [ListenViewpoint],
        duration: Double
    ) -> String? {
        guard seconds.isFinite, seconds >= 0,
              duration.isFinite, duration > 0,
              !nodes.isEmpty else {
            return nil
        }

        var validNodes: [(index: Int, node: ListenViewpoint, start: Double, end: Double?)] = []
        for (index, node) in nodes.enumerated() {
            guard let start = node.tStart,
                  start.isFinite, start >= 0, start < duration else {
                continue
            }
            if let end = node.tEnd {
                guard end.isFinite, end > start, end <= duration else {
                    continue
                }
                validNodes.append((index, node, start, end))
            } else {
                validNodes.append((index, node, start, nil))
            }
        }

        let started = validNodes.filter { $0.start <= seconds }
        guard !started.isEmpty else { return nil }

        let covering = started.filter { item in
            guard let end = item.end else { return false }
            return seconds < end
        }
        if let exact = covering.max(by: { lhs, rhs in
            lhs.start == rhs.start ? lhs.index < rhs.index : lhs.start < rhs.start
        }) {
            return exact.node.id
        }

        return started.max(by: { lhs, rhs in
            lhs.start == rhs.start ? lhs.index < rhs.index : lhs.start < rhs.start
        })?.node.id
    }
}

struct SegmentScrollFollowState: Equatable {
    var isFollowing: Bool = true
    var visibleNodeIDs: Set<String> = []
    var lastAutoScrolledID: String? = nil

    var seekSerial = 0
    var readingIntent = 0
    var pendingLanding: Int?
    var scrollToken = 0
    var needsAlignment = false

    mutating func beginSeek() -> (serial: Int, intent: Int) {
        seekSerial += 1
        pendingLanding = seekSerial
        needsAlignment = false
        return (seekSerial, readingIntent)
    }

    mutating func finish(_ ticket: (serial: Int, intent: Int), success: Bool) -> Bool {
        guard ticket.serial == pendingLanding else { return false }
        pendingLanding = nil
        return success && readingIntent == ticket.intent
    }

    mutating func resumeFollowingAfterUserSeek(atAnchor anchor: String?) {
        isFollowing = true
        lastAutoScrolledID = anchor
        needsAlignment = anchor == nil
        scrollToken += 1
    }

    mutating func userDidScroll() {
        readingIntent += 1
        needsAlignment = false
        isFollowing = false
    }

    mutating func nodeAppeared(_ id: String) {
        visibleNodeIDs.insert(id)
    }

    mutating func nodeDisappeared(_ id: String) {
        visibleNodeIDs.remove(id)
    }

    mutating func returnToCurrent() {
        readingIntent += 1
        needsAlignment = false
        isFollowing = true
        lastAutoScrolledID = nil
    }

    mutating func markAutoScrolled(_ id: String?) {
        lastAutoScrolledID = id
        needsAlignment = false
    }

    mutating func resetForNewEpisode() {
        readingIntent += 1
        pendingLanding = nil
        needsAlignment = false
        isFollowing = true
        visibleNodeIDs.removeAll()
        lastAutoScrolledID = nil
    }

    func shouldAutoScroll(to activeID: String?) -> Bool {
        guard isFollowing, let activeID else { return false }
        return activeID != lastAutoScrolledID
    }

    func showsBackToCurrentButton(activeID: String?) -> Bool {
        showsBackToCurrentButton(activeID: activeID, isActiveVisible: activeID.map(visibleNodeIDs.contains) ?? false)
    }

    func showsBackToCurrentButton(activeID: String?, isActiveVisible: Bool) -> Bool {
        activeID != nil && (!isFollowing || !isActiveVisible)
    }
}

@MainActor
final class ActiveVisibilityPublisher: ObservableObject {
    @Published fileprivate(set) var isVisible: Bool = false
}

@MainActor
final class CaptionVisibilityTracker {
    let activeVisibility = ActiveVisibilityPublisher()
    private(set) var mediaGeneration = 0
    private var visibleIDs: Set<String> = []
    private var activeID: String?

    func nodeAppeared(_ id: String, generation: Int) {
        guard generation == mediaGeneration else { return }
        visibleIDs.insert(id)
        if activeID == id { updateActiveID(id) }
    }

    func nodeDisappeared(_ id: String, generation: Int) {
        guard generation == mediaGeneration else { return }
        visibleIDs.remove(id)
        if activeID == id { updateActiveID(id) }
    }

    func updateActiveID(_ id: String?) {
        activeID = id
        let visible = isVisible(id)
        if visible != activeVisibility.isVisible { activeVisibility.isVisible = visible }
    }

    func isVisible(_ id: String?) -> Bool {
        id.map(visibleIDs.contains) ?? false
    }

    func reset(forNewEpisode: Bool) {
        if forNewEpisode {
            mediaGeneration += 1
            visibleIDs.removeAll()
        }
        updateActiveID(nil)
    }
}

struct CaptionDragSessionGuard {
    private(set) var dragSessionActive = false
    private(set) var settleGeneration = 0

    mutating func handleChanged() -> Bool {
        guard !dragSessionActive else { return false }
        dragSessionActive = true
        settleGeneration += 1
        return true
    }

    mutating func endSession() { dragSessionActive = false }

    mutating func cancelSession() {
        endSession()
        settleGeneration += 1
    }

    func canSettle(_ generation: Int) -> Bool {
        !dragSessionActive && generation == settleGeneration
    }
}

@MainActor
final class CaptionScrollFollowController {
    @MainActor
    final class FollowUIState: ObservableObject {
        @Published fileprivate(set) var isFollowing: Bool = true
        @Published fileprivate(set) var seekScrollToken: Int = 0
        @Published fileprivate(set) var alignmentCheckToken: Int = 0
    }

    let uiState = FollowUIState()
    private(set) var isListScrolling: Bool = false
    private(set) var state = SegmentScrollFollowState()

    func setScrolling(_ scrolling: Bool) {
        guard isListScrolling != scrolling else { return }
        isListScrolling = scrolling
        if !scrolling && state.isFollowing && state.needsAlignment && state.pendingLanding == nil {
            uiState.alignmentCheckToken &+= 1
        }
    }

    func userDidScroll() {
        state.userDidScroll()
        if uiState.isFollowing {
            uiState.isFollowing = false
        }
    }

    func returnToCurrent() {
        state.returnToCurrent()
        if !uiState.isFollowing {
            uiState.isFollowing = true
        }
        // 注意：returnToCurrent() 不递增 state.scrollToken，也不递增 uiState.seekScrollToken，
        // 避免与「回到当前」按钮直接 scrollTo 发生重复滚动。
    }

    func markAutoScrolled(_ id: String?) {
        state.markAutoScrolled(id)
    }

    func replaceState(_ next: SegmentScrollFollowState) {
        let old = state
        state = next
        if uiState.isFollowing != next.isFollowing {
            uiState.isFollowing = next.isFollowing
        }
        if next.scrollToken != old.scrollToken {
            uiState.seekScrollToken = next.scrollToken
        }
        if old.pendingLanding != nil && next.pendingLanding == nil
            && !isListScrolling && next.isFollowing && next.needsAlignment {
            uiState.alignmentCheckToken &+= 1
        }
    }
}
