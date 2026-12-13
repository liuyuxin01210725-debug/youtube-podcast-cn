import Foundation

/// Rules for 资料库「继续播放」.
/// The rail reads saved progress and swipe-dismiss state. It does not
/// follow the 「听这段」 playhead. `PlayerModel` still refuses to write ListenMark
/// while a clip is active; `record` repeats that gate so the probe can lock it.
/// The rail is one card: the latest unfinished listen or saved replay cursor,
/// including a short play under the 5s 「在听」chip.
enum ContinueListening {
    struct Mark: Equatable {
        var seconds: Double
        var finished: Bool
        var touchedAt: TimeInterval
        var replaySeconds: Double? = nil
    }

    struct Item: Equatable, Identifiable {
        var id: String
        var seconds: Double
        var remaining: Double?
        var fraction: Double?
        var touchedAt: TimeInterval
    }

    /// How far the live playhead may sit from the saved resume point before a
    /// continue tap seeks back to ListenMark. Wider than the 5s progress checkpoint
    /// so ordinary playback still toggles, while a jump (听这段) seeks back.
    static let resumeTolerance = 8.0
    /// One resume card. Most recently touched eligible episode wins.
    /// Swipe-dismiss still only hides that card; the next eligible one can take the slot.
    static let displayLimit = 1
    /// Playhead must have moved. Zero does not steal the slot (open and leave
    /// before any audio). This is not the 5s 「在听」chip; a few seconds count.
    static let minimumPlayedSeconds = 0.0

    /// Whether the library draws the one continue card.
    ///
    /// Leaving the full player leaves the mini player on the episode you just
    /// heard. Hiding the card then removes the only row that names that episode,
    /// so the rail looks unchanged. A missing id draws nothing. `playerID` and
    /// `controlsUsable` stay so the view can pass mini-player state; they do not
    /// open a player and do not decide「听完」.
    static func showsContinueCard(
        continueID: String?,
        playerID: String?,
        controlsUsable: Bool
    ) -> Bool {
        guard let continueID, !continueID.isEmpty else { return false }
        _ = playerID
        _ = controlsUsable
        return true
    }

    /// A positive unfinished playhead or an explicit replay cursor, unless swipe-dismissed.
    /// Most recently touched first. Unknown touch time sinks below dated marks.
    /// Under 5 seconds still qualifies; `LibraryStore.isInProgress` keeps the 5s chip.
    static func items(
        marks: [String: Mark],
        durations: [String: Double],
        dismissed: Set<String>,
        limit: Int = displayLimit
    ) -> [Item] {
        let cap = max(0, limit)
        let ranked = marks.compactMap { id, mark -> Item? in
            guard !dismissed.contains(id) else { return nil }
            let seconds = mark.finished ? (mark.replaySeconds ?? 0) : mark.seconds
            guard seconds.isFinite, seconds > minimumPlayedSeconds else { return nil }
            let duration = durations[id] ?? 0
            let remaining: Double? = duration > 1 ? max(0, duration - seconds) : nil
            let fraction: Double? = duration > 1 ? min(1, max(0, seconds / duration)) : nil
            return Item(
                id: id,
                seconds: seconds,
                remaining: remaining,
                fraction: fraction,
                touchedAt: mark.touchedAt
            )
        }
        .sorted { lhs, rhs in
            let lhsDated = lhs.touchedAt > 0
            let rhsDated = rhs.touchedAt > 0
            if lhsDated != rhsDated { return lhsDated && !rhsDated }
            if lhs.touchedAt != rhs.touchedAt { return lhs.touchedAt > rhs.touchedAt }
            if lhs.seconds != rhs.seconds { return lhs.seconds > rhs.seconds }
            return lhs.id > rhs.id
        }
        return Array(ranked.prefix(cap))
    }

    static func remainingLabel(seconds: Double, duration: Double?) -> String {
        if let duration, duration > 1 {
            return "剩余 \(clock(max(0, duration - seconds)))"
        }
        return "上次听到 \(clock(seconds))"
    }

    /// Left swipe removes the card from the rail. The ListenMark seconds stay,
    /// `finished` is not set, the file is not deleted, and the star is untouched
    /// (stars live outside this set). Playback progress does not undo this;
    /// opening or pressing the continue pill does (`acknowledging`).
    static func dismissing(_ dismissed: Set<String>, id: String) -> Set<String> {
        guard !id.isEmpty else { return dismissed }
        var next = dismissed
        next.insert(id)
        return next
    }

    static func acknowledging(_ dismissed: Set<String>, id: String) -> Set<String> {
        guard !id.isEmpty else { return dismissed }
        var next = dismissed
        next.remove(id)
        return next
    }

    /// Same gate as `PlayerModel.checkpoint`: a clip window must not create a continue card.
    static func acceptsProgressSample(clipSuppressListenMark: Bool) -> Bool {
        !clipSuppressListenMark
    }

    /// A point-listen checkpoint alone is never a natural end.
    /// When `clipSuppressListenMark` is true the map is returned unchanged.
    static func record(
        marks: [String: Mark],
        id: String,
        seconds: Double,
        duration: Double,
        touchedAt: TimeInterval,
        clipSuppressListenMark: Bool,
        ended: Bool = false
    ) -> [String: Mark] {
        guard acceptsProgressSample(clipSuppressListenMark: clipSuppressListenMark) else { return marks }
        guard seconds.isFinite, seconds >= 0, !id.isEmpty else { return marks }
        let replay = marks[id]?.finished == true
        var next = marks
        next[id] = Mark(seconds: seconds, finished: replay || ended, touchedAt: touchedAt,
                        replaySeconds: replay && !ended && seconds > 0 ? seconds : nil)
        return next
    }

    /// Seconds to store when leaving the player.
    /// The periodic observer is half a second behind, and the first tick waits too.
    /// `liveClock` is the player clock at leave. A premature 0 must not wipe a
    /// trusted playhead (a resume seek can still report 0). A non-finite clock
    /// keeps `observed`.
    static func playheadToPersist(observed: Double, liveClock: Double) -> Double {
        let fallback = observed.isFinite && observed >= 0 ? observed : 0
        guard liveClock.isFinite, liveClock >= 0 else { return fallback }
        // Resume seek and a disappeared item can still report 0. Do not wipe
        // a playhead we already accepted, including a short tick under 1s.
        if liveClock == 0, fallback > 0 { return fallback }
        if liveClock < 1, fallback >= 1 { return fallback }
        return liveClock
    }

    struct LibrarySnapshot: Equatable {
        var marks: [String: Mark]
        var dismissed: Set<String>
        /// The card the library would draw. Nil when the slot is empty.
        var cardID: String?
    }

    /// Open the episode, play, leave back to the library.
    /// Opening acknowledges a swipe-dismiss (it does not add one). The sample
    /// is the playhead written on leave, including under 5 seconds. A clip
    /// window does not write ListenMark, so the previous card stays.
    /// `playerID` is the mini player after you pop the full player — usually
    /// this same episode, with transport usable. The card still names it.
    static func afterLeavingPlayer(
        marks: [String: Mark],
        dismissed: Set<String>,
        durations: [String: Double],
        episodeID: String,
        seconds: Double,
        duration: Double,
        touchedAt: TimeInterval,
        clipSuppressListenMark: Bool,
        playerID: String? = nil,
        controlsUsable: Bool = true,
        ended: Bool = false
    ) -> LibrarySnapshot {
        let dismissedNext = acknowledging(dismissed, id: episodeID)
        let marksNext = record(
            marks: marks,
            id: episodeID,
            seconds: seconds,
            duration: duration,
            touchedAt: touchedAt,
            clipSuppressListenMark: clipSuppressListenMark,
            ended: ended
        )
        let ranked = items(marks: marksNext, durations: durations, dismissed: dismissedNext)
        let cardID: String?
        if let id = ranked.first?.id,
           showsContinueCard(continueID: id, playerID: playerID, controlsUsable: controlsUsable) {
            cardID = id
        } else {
            cardID = nil
        }
        return LibrarySnapshot(marks: marksNext, dismissed: dismissedNext, cardID: cardID)
    }

    /// Continue pill: seek back to ListenMark when this episode is loaded but the
    /// playhead has moved away (听这段). Otherwise the caller toggles play/pause.
    static func shouldReopenAtListenMark(
        currentID: String?,
        episodeID: String,
        playhead: Double,
        resumeAt: Double,
        clipInProgress: Bool = false,
        tolerance: Double = resumeTolerance
    ) -> Bool {
        if clipInProgress { return true }
        guard currentID == episodeID else { return true }
        guard playhead.isFinite, resumeAt.isFinite else { return true }
        return abs(playhead - resumeAt) > tolerance
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}

/// Arm on transport start, after any seek has landed. A loaded or scrubbed
/// playhead only becomes a checkpoint once playback advances the live clock.
struct PodcastProgressGate {
    static let armedAdvanceEpsilon = 0.01
    static let unarmedAdvanceFloor = 2.5
    /// Long-episode near-end completion tolerance when pausing/leaving during outro.
    /// Separates "explicit seek to last segment" from "continuous listening into the outro".
    static let tailCompletionWindow = 15.0
    static let tailCompletionMinDuration = 300.0
    static let tailCompletionMinAdvanceAfterResume = 5.0
    static let tailCompletionMinAdvanceAfterSeek = 120.0

    private var playbackStart: Double?
    private(set) var trustedOrigin: Double?
    private(set) var arrivedBySeek = false
    private(set) var allowsCheckpoint = false

    mutating func noteTrustedOrigin(_ seconds: Double, fromSeek: Bool = false) {
        guard seconds.isFinite, seconds >= 0 else { return }
        trustedOrigin = seconds
        arrivedBySeek = fromSeek
    }

    mutating func beginPlayback(at seconds: Double) {
        guard !allowsCheckpoint, playbackStart == nil, seconds.isFinite, seconds >= 0 else { return }
        playbackStart = seconds
    }

    mutating func reset() { self = Self() }

    mutating func observe(seconds: Double) -> Bool {
        if allowsCheckpoint { return true }
        guard let playbackStart, seconds.isFinite, seconds > playbackStart + 0.01 else { return false }
        allowsCheckpoint = true
        return true
    }

    mutating func observeTimeUpdate(seconds: Double, isPlaying: Bool) -> Bool {
        if allowsCheckpoint { return true }
        if playbackStart == nil {
            guard isPlaying, let origin = trustedOrigin else { return false }
            playbackStart = origin
        }
        guard let playbackStart, seconds.isFinite, seconds > playbackStart + Self.armedAdvanceEpsilon else {
            return false
        }
        allowsCheckpoint = true
        return true
    }

    mutating func observeForCheckpoint(seconds: Double, wasPlaying: Bool) -> Bool {
        if allowsCheckpoint { return true }
        guard seconds.isFinite else { return false }
        if let playbackStart {
            guard seconds > playbackStart + Self.armedAdvanceEpsilon else { return false }
            allowsCheckpoint = true
            return true
        }
        guard let origin = trustedOrigin else { return false }
        let advanced = wasPlaying
            ? seconds > origin + Self.armedAdvanceEpsilon
            : seconds >= origin + Self.unarmedAdvanceFloor
        guard advanced else { return false }
        allowsCheckpoint = true
        return true
    }

    mutating func persistPlayhead(observed: Double, liveClock: Double, wasPlaying: Bool) -> Double? {
        let playhead = ContinueListening.playheadToPersist(observed: observed, liveClock: liveClock)
        guard playhead.isFinite, playhead > 0,
              observeForCheckpoint(seconds: playhead, wasPlaying: wasPlaying) else {
            return nil
        }
        return playhead
    }

    /// True only when a long episode (>= 5 min) was listened continuously from before the
    /// final 15s window into the final 15s (never on a point-listen jump to the last segment).
    func shouldFinishNearEnd(playhead: Double, duration: Double) -> Bool {
        guard allowsCheckpoint,
              duration.isFinite, duration >= Self.tailCompletionMinDuration,
              playhead.isFinite, playhead >= duration - Self.tailCompletionWindow,
              let origin = trustedOrigin, origin < duration - Self.tailCompletionWindow else {
            return false
        }
        let requiredAdvance = arrivedBySeek
            ? min(Self.tailCompletionMinAdvanceAfterSeek, duration * 0.25)
            : Self.tailCompletionMinAdvanceAfterResume
        return playhead - origin >= requiredAdvance
    }
}
