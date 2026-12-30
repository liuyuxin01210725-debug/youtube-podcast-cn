import AVFoundation
import Combine
import MediaPlayer
import UIKit

@MainActor
final class PlaybackClock: ObservableObject {
    @Published private(set) var seconds: Double = 0

    fileprivate func updateFromPlayer(_ newValue: Double) {
        guard seconds != newValue else { return }
        seconds = newValue
    }
}

@MainActor
final class PlayerModel: ObservableObject {
    @Published private(set) var currentEpisode: Episode?
    var currentID: String? { currentEpisode?.id }

    func isCurrent(_ episode: Episode) -> Bool {
        currentEpisode?.matchesMedia(episode) == true
    }
    @Published private(set) var currentBookReference: BookPlaybackReference?
    var onBookProgress: ((BookPlaybackReference, Double, Double, Double, Bool) -> Void)?
    private var bookObservedClock: Double?
    @Published private(set) var title = ""
    @Published private(set) var isPlaying = false
    let clock = PlaybackClock()
    private(set) var current: Double {
        get { clock.seconds }
        set { clock.updateFromPlayer(newValue) }
    }
    @Published private(set) var duration: Double = 0
    @Published var speed: ListenSpeed
    @Published var errorText: String?
    /// Full-screen PlayerView is up; the library mini bar steps aside.
    @Published var fullPlayerOpen = false

    // Only a natural end reports completion. A seek followed by a tick is still progress.
    var onProgress: ((String, Double, Double, Bool) -> Bool)?

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var itemWatchers = Set<AnyCancellable>()
    private var lastSaved: Double = -1
    /// Ignore playhead ticks until a resume seek has landed. Otherwise the observer
    /// writes 0 over the saved episode and the next launch starts over.
    private var positionTrusted = false
    private var pendingResume: Double?
    private struct PendingSeek {
        let targetSeconds: Double
        let autoplay: Bool
        let clearClip: Bool
        let waitForPlaybackAdvance: Bool
        let keepTransportRunning: Bool
        let onLanding: ((Double?) -> Void)?
    }
    private var pendingSeek: PendingSeek?
    private var activeLanding: ((Double?) -> Void)?

    private func cancelLanding() {
        let callback = pendingSeek?.onLanding ?? activeLanding
        pendingSeek = nil
        activeLanding = nil
        callback?(nil)
    }
    private var playWhenReady = false
    private var reachedEnd = false
    private var openGeneration = 0
    private(set) var itemAudioVersion: PlayerReading.AssetVersion?
    private var resumeSeekID = 0
    private var resumeSeekInFlight = false
    private let speeds: PlaybackSpeeds
    private var noteDrafts: [String: ListenNoteDraft] = [:]

    func noteDraft(for id: String) -> ListenNoteDraft {
        if let draft = noteDrafts[id] { return draft }
        let draft = ListenNoteDraft()
        noteDrafts[id] = draft
        return draft
    }

    func leaveDraft(for id: String, store: ListenNoteStore) {
        guard let draft = noteDrafts[id] else { return }
        draft.leave(store: store)
        if !draft.editedDraft && draft.quote == nil && !draft.saveFailed {
            noteDrafts.removeValue(forKey: id)
        }
    }
    private var pausedAt: ContinuousClock.Instant?
    private var nowArtwork: MPMediaItemArtwork?
    private var artist = "声间"
    /// When set, auto-pause once playhead reaches this time (output.mp3 axis).
    private var clipStopAt: Double?
    /// While true, checkpoint/onProgress must not write ListenMark (§13.2 clip path).
    private var clipSuppressListenMark = false
    private var podcastProgress = PodcastProgressGate()

    /// 「听这段」 owns the playhead. The continue pill seeks back to ListenMark instead of toggling.
    var isClipPlayback: Bool { clipSuppressListenMark }

    #if DEBUG
    private(set) var debugAVPlayerSeekCount = 0
    var debugPositionTrusted: Bool { positionTrusted }
    var debugAllowsCheckpoint: Bool { podcastProgress.allowsCheckpoint }

    /// Read-only device evidence; never substitutes a requested seek for AVPlayer's clock.
    var pointListenProbeClock: (seconds: Double, playing: Bool) {
        (player.currentTime().seconds, player.timeControlStatus == .playing)
    }

    var pointListenTransportState: (item: AVPlayerItem?, seekID: Int) {
        (player.currentItem, resumeSeekID)
    }
    #endif

    init(speeds: PlaybackSpeeds = PlaybackSpeeds()) {
        self.speeds = speeds
        speed = speeds.value(for: nil)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        installRemoteCommands()
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleTimeUpdate() }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated { self?.handleInterruption(note) }
        }
    }

    func revokeUnavailableEpisode(in episodes: [Episode], resumeAt: (Episode) -> Double) {
        guard let current = currentEpisode, current.unavailableReason == nil,
              let failed = episodes.first(where: { $0.id == current.id && $0.unavailableReason != nil }) else { return }
        open(failed, resumeAt: resumeAt(failed), force: true, autoplay: false)
    }

    struct AudioReplacement {
        let resumeAt: Double
        let wantsPlayback: Bool
    }

    func pauseForAudioReplacement(of episode: Episode) -> AudioReplacement? {
        guard isCurrent(episode) else { return nil }
        let replacement = AudioReplacement(resumeAt: current, wantsPlayback: isPlaying || player.rate > 0 || playWhenReady)
        // 旧音频的暂停和强制重开都可能尝试 checkpoint，先撤销写入资格。
        resetPodcastProgress(for: episode)
        cancelLanding()
        pause()
        return replacement
    }

    func open(_ episode: Episode, resumeAt: Double, force: Bool = false, autoplay: Bool = true,
              replacement: AudioReplacement? = nil) {
        guard replacement == nil || isCurrent(episode) else { return }
        if episode.unavailableReason != nil,
           episode.declaresChineseOriginal || (currentEpisode?.declaresChineseOriginal == true && currentID == episode.id) {
            // A declaration/path failure may leave audioURL at the library root.
            guard let current = currentEpisode, current.id == episode.id,
                  let revision = current.mediaRevision, revision == episode.mediaRevision else { return }
            player.currentItem?.cancelPendingSeeks()
        } else if episode.declaresChineseOriginal && !episode.isChineseOriginal {
            return
        }
        let title = episode.listenerTitle
        openMedia(episode: episode, book: nil, mediaTitle: title, mediaArtist: Self.showName(in: title), url: episode.audioURL, artwork: ArtworkImage.nowPlayingItem(for: episode), mediaDuration: episode.durationSec ?? 0,
                  resumeAt: replacement?.resumeAt ?? resumeAt, force: force,
                  autoplay: autoplay && (replacement?.wantsPlayback ?? true))
    }

    func openBook(reference: BookPlaybackReference, title: String, bookTitle: String, url: URL, duration: Double, resumeAt: Double) {
        openMedia(episode: nil, book: reference, mediaTitle: title, mediaArtist: bookTitle, url: url, artwork: nil, mediaDuration: duration, resumeAt: resumeAt, force: false, autoplay: true)
        // A Continue tap must resume an already-open paused chapter too.
        resume()
    }

    private func openMedia(episode: Episode?, book: BookPlaybackReference?, mediaTitle: String, mediaArtist: String, url: URL, artwork: MPMediaItemArtwork?, mediaDuration: Double, resumeAt: Double, force: Bool, autoplay: Bool) {
        let sameMedia = currentEpisode == episode && currentBookReference == book
        let unavailable = episode?.unavailableReason
        if !force, sameMedia, unavailable == nil, errorText == nil, player.currentItem != nil,
           autoplay || podcastProgress.allowsCheckpoint || current == resumeAt {
            // Cover may have arrived after the first open — refresh Now Playing artwork.
            artist = mediaArtist
            nowArtwork = artwork
            if episode != nil, autoplay, !clipSuppressListenMark, !isPlaying, !playWhenReady, player.rate == 0 {
                resume()
            }
            updateNowPlaying()
            return
        }
        // A passive open of the same episode may follow a manual "已听完".
        // Do not overwrite that mark with the outgoing item's old playhead.
        if (autoplay || !sameMedia), unavailable == nil || currentEpisode?.id != episode?.id {
            checkpoint(allowNearEndFinish: !sameMedia)
        }
        player.pause()
        isPlaying = false
        cancelLanding()
        openGeneration += 1
        let generation = openGeneration
        pendingResume = nil
        pendingSeek = nil
        playWhenReady = false
        reachedEnd = false
        positionTrusted = false
        resumeSeekInFlight = false
        resumeSeekID += 1
        podcastProgress.reset()
        clearClipPlayback(restoreListenMarkWrites: true)
        pausedAt = nil
        speed = episode.map(expectedSpeed) ?? speeds.value(for: nil).bookSpeed
        currentEpisode = episode
        itemAudioVersion = episode.flatMap { PlayerReading.audioVersion(for: $0) }
        currentBookReference = book
        bookObservedClock = nil
        self.title = mediaTitle
        artist = mediaArtist
        nowArtwork = artwork
        errorText = nil
        let start = resumeAt.isFinite ? max(0, resumeAt) : 0
        current = start
        duration = mediaDuration
        lastSaved = -1
        itemWatchers.removeAll()
        if let unavailable {
            errorText = unavailable.label(isTextReading: episode?.isTextReading ?? false)
            player.replaceCurrentItem(with: nil)
            updateNowPlaying()
            return
        }
        guard LocalAudio.isPlayable(url) else {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            errorText = "音频还在从 iCloud 下载，稍后再播放。"
            player.replaceCurrentItem(with: nil)
            isPlaying = false
            updateNowPlaying()
            return
        }
        let item = AVPlayerItem(url: url)
        if start > 0 {
            pendingResume = start
        } else {
            positionTrusted = true
            if currentID != nil, !clipSuppressListenMark {
                podcastProgress.noteTrustedOrigin(0)
            }
        }
        item.publisher(for: \.status)
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.openGeneration == generation else { return }
                if status == .failed {
                    self.pendingResume = nil
                    self.cancelLanding()
                    self.playWhenReady = false
                    self.errorText = "这段音频打不开。"
                    self.isPlaying = false
                    self.updateNowPlaying()
                } else if status == .readyToPlay {
                    self.applyPendingResume(generation: generation)
                    self.applyPendingSeek(generation: generation)
                    if self.playWhenReady, !self.resumeSeekInFlight, self.pendingSeek == nil { self.resume() }
                }
            }
            .store(in: &itemWatchers)
        item.publisher(for: \.duration)
            .receive(on: RunLoop.main)
            .sink { [weak self] time in
                let seconds = time.seconds
                guard let self, self.openGeneration == generation, seconds.isFinite, seconds > 0 else { return }
                self.duration = seconds
                self.updateNowPlaying()
            }
            .store(in: &itemWatchers)
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.openGeneration == generation else { return }
                self.handleEnded()
            }
        }
        player.replaceCurrentItem(with: item)
        if item.status == .readyToPlay {
            applyPendingResume(generation: generation)
        }
        if autoplay {
            resume()
        }
        updateNowPlaying()
    }

    private func applyPendingResume(generation: Int) {
        guard openGeneration == generation, let saved = pendingResume else { return }
        pendingResume = nil
        resumeSeekID += 1
        resumeSeekInFlight = true
        let seekID = resumeSeekID
        let itemDuration = player.currentItem?.duration.seconds ?? .nan
        let start = itemDuration.isFinite && itemDuration > 0 && saved >= itemDuration ? 0 : saved
        seekToResumePoint(start, generation: generation, seekID: seekID, allowRetry: true)
    }

    private func applyPendingSeek(generation: Int) {
        guard openGeneration == generation, let pending = pendingSeek else { return }
        pendingSeek = nil
        seek(
            to: pending.targetSeconds,
            autoplay: pending.autoplay,
            clearClip: pending.clearClip,
            waitForPlaybackAdvance: pending.waitForPlaybackAdvance,
            keepTransportRunning: pending.keepTransportRunning,
            onLanding: pending.onLanding
        )
    }

    private func seekToResumePoint(_ start: Double, generation: Int, seekID: Int, allowRetry: Bool) {
        let target = Self.seekCMTime(for: start)
        #if DEBUG
        debugAVPlayerSeekCount += 1
        #endif
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.openGeneration == generation, self.resumeSeekID == seekID else { return }
                let landed = PlayerPlaybackPolicy.sanitizedSeekLanding(rawClock: self.player.currentTime().seconds)
                guard PlayerPlaybackPolicy.didLandSeek(finished: finished, target: start, liveClock: landed) else {
                    if allowRetry {
                        self.seekToResumePoint(start, generation: generation, seekID: seekID, allowRetry: false)
                    } else {
                        self.resumeSeekInFlight = false
                        self.playWhenReady = false
                        self.errorText = "未能恢复上次播放位置，请点「重新读取」。"
                        self.updateNowPlaying()
                    }
                    return
                }
                self.resumeSeekInFlight = false
                self.current = landed
                self.positionTrusted = true
                if self.currentID != nil, !self.clipSuppressListenMark {
                    self.podcastProgress.noteTrustedOrigin(landed)
                }
                if self.playWhenReady { self.startPlayback(anchor: landed) }
                self.updateNowPlaying()
            }
        }
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
        guard errorText == nil, let item = player.currentItem else { return }
        if pendingResume != nil || pendingSeek != nil || resumeSeekInFlight || item.status != .readyToPlay {
            playWhenReady = true
            return
        }
        // AVPlayer playImmediately is a no-op when the item is already at the end.
        // Restart from 0 so a finished isolate (e.g. 0:08/0:08) still plays on tap.
        if reachedEnd || PlayerPlaybackPolicy.shouldRestartFromBeginning(
            current: current,
            duration: item.duration.seconds,
            liveClock: player.currentTime().seconds,
            epsilon: currentBookReference == nil ? PlayerPlaybackPolicy.endEpsilon : 1
        ) {
            seek(to: 0, autoplay: true)
            return
        }
        if let pausedAt {
            self.pausedAt = nil
            let elapsed = pausedAt.duration(to: .now)
            let clock = player.currentTime().seconds
            if let target = PlayerPlaybackPolicy.smartResumeTarget(current: clock, pausedFor: elapsed) {
                seek(to: target, autoplay: true)
                return
            }
        }
        startPlayback()
        updateNowPlaying()
    }

    private func startPlayback(anchor: Double? = nil) {
        playWhenReady = false
        try? AVAudioSession.sharedInstance().setActive(true)
        if currentID != nil, !clipSuppressListenMark,
           let startAnchor = PlayerPlaybackPolicy.playbackStartAnchor(
               preferred: anchor,
               liveClock: player.currentTime().seconds,
               fallback: positionTrusted ? current : nil
           ) {
            podcastProgress.beginPlayback(at: startAnchor)
        }
        player.playImmediately(atRate: speed.rate)
        isPlaying = true
    }

    private func recordPauseIfPlaying() {
        if pausedAt == nil, currentEpisode != nil, !clipSuppressListenMark, isPlaying || player.rate > 0 {
            pausedAt = .now
        }
    }

    func pause() {
        let wasPlaying = isPlaying || player.rate > 0
        recordPauseIfPlaying()
        playWhenReady = false
        player.pause()
        isPlaying = false
        let suppress = clipSuppressListenMark
        clearClipPlayback(restoreListenMarkWrites: !suppress)
        if !suppress {
            checkpoint(wasPlaying: wasPlaying, allowNearEndFinish: true)
        }
        if !podcastProgress.allowsCheckpoint { podcastProgress.reset() }
        updateNowPlaying()
    }

    /// A manual mark invalidates any pending writes from the current player session.
    func resetPodcastProgress(for episode: Episode) {
        guard isCurrent(episode) else { return }
        podcastProgress.reset()
        playWhenReady = false
        lastSaved = -1
    }

    func skip(_ delta: Double) {
        seek(to: current + delta, autoplay: isPlaying)
    }

    /// Slice A「听这段」：按最小窗口扩窗后 seek → 播 → 到终点暂停。Does not write ListenMark (§13.2).
    ///
    /// 产品规则（听这段最小窗口 · 2026-10-30）：
    /// - `clipStart = max(0, t_start - leadIn)`，leadIn 默认 2.5s，给一点上文。
    /// - 有合法 `t_end`：`clipEnd = max(t_end, t_start + minDuration)`，minDuration 默认 28s，
    ///   避免真抽短 span（常 <10s）只播十几字就停。
    /// - 缺 `t_end` 或 `t_end ≤ t_start`：回退 `t_start + fallbackSeconds`（默认 = minDuration）。
    /// - softCap 默认 60s（相对 clipStart）：偶发 150s 长 span 不强制听到底；用户可自己拖进度。
    func playClip(
        from start: Double,
        to end: Double?,
        leadIn: Double = 2.5,
        minDuration: Double = 28,
        softCap: Double = 60,
        fallbackSeconds: Double = 28
    ) {
        let window = Self.resolveClipWindow(
            start: start,
            end: end,
            leadIn: leadIn,
            minDuration: minDuration,
            softCap: softCap,
            fallbackSeconds: fallbackSeconds
        )
        clipSuppressListenMark = true
        clipStopAt = window.end
        seek(to: window.start, autoplay: true, clearClip: false)
    }

    /// 返回扩窗后的 (clipStart, clipEnd)。`resolveClipStop` 取 `.end`，便于单测。
    static func resolveClipWindow(
        start: Double,
        end: Double?,
        leadIn: Double = 2.5,
        minDuration: Double = 28,
        softCap: Double = 60,
        fallbackSeconds: Double = 28
    ) -> (start: Double, end: Double) {
        let clipStart = max(0, start - max(0, leadIn))
        let rawEnd: Double
        if let end, end > start {
            rawEnd = max(end, start + max(0, minDuration))
        } else {
            rawEnd = start + max(1, fallbackSeconds)
        }
        var clipEnd = rawEnd
        let cap = max(1, softCap)
        if clipEnd - clipStart > cap {
            clipEnd = clipStart + cap
        }
        if clipEnd <= clipStart {
            clipEnd = clipStart + max(1, fallbackSeconds)
        }
        return (clipStart, clipEnd)
    }

    static func resolveClipStop(
        start: Double,
        end: Double?,
        leadIn: Double = 2.5,
        minDuration: Double = 28,
        softCap: Double = 60,
        fallbackSeconds: Double = 28
    ) -> Double {
        resolveClipWindow(
            start: start,
            end: end,
            leadIn: leadIn,
            minDuration: minDuration,
            softCap: softCap,
            fallbackSeconds: fallbackSeconds
        ).end
    }

    /// Main point-listen path: exact final-audio seconds, no clip window, no mark on click.
    @discardableResult
    func jumpContinue(
        episode: Episode, row: ListenViewpoint, index: PointListenIndex,
        packet: ExtractionPacket, audio: PointListenAudio, currentTranscriptHash: String? = nil
    ) -> Bool {
        guard episode.publishedAsset(PointListening.indexFileName) != nil,
              audio.url.lastPathComponent == "output.mp3",
              PointListening.currentRefusal(row: row, index: index, packet: packet, episode: episode,
                  audio: audio, knownTranscriptHash: currentTranscriptHash) == nil,
              let start = row.tStart else { return false }
        if !isCurrent(episode) || player.currentItem == nil || errorText != nil {
            open(episode, resumeAt: 0, force: true, autoplay: false)
        }
        guard errorText == nil else { return false }
        duration = audio.duration
        seek(to: start, autoplay: true, waitForPlaybackAdvance: true)
        return true
    }

    /// Only the latest seek on the current item may report a landing. Never echo the requested time.
    func seek(to seconds: Double, autoplay: Bool? = nil, clearClip: Bool = true,
              waitForPlaybackAdvance: Bool = false, keepTransportRunning: Bool = false,
              onLanding: ((Double?) -> Void)? = nil) {
        guard seconds.isFinite, let item = player.currentItem, item.status != .failed else {
            onLanding?(nil)
            return
        }
        cancelLanding()
        pausedAt = nil
        if clearClip {
            clearClipPlayback(restoreListenMarkWrites: true)
        }
        if waitForPlaybackAdvance || !podcastProgress.allowsCheckpoint { podcastProgress.reset() }
        bookObservedClock = nil
        let upper = duration > 0 ? duration : max(seconds, 0)
        let targetSeconds = min(max(0, seconds), upper)
        let continueRunning = keepTransportRunning && (isPlaying || player.rate > 0)
        let shouldPlay = autoplay ?? (continueRunning || isPlaying || (keepTransportRunning && playWhenReady))
        playWhenReady = shouldPlay
        if !continueRunning {
            player.pause()
            isPlaying = false
        }
        positionTrusted = false
        pendingResume = nil
        resumeSeekID += 1
        if item.status != .readyToPlay {
            resumeSeekInFlight = false
            pendingSeek = PendingSeek(
                targetSeconds: targetSeconds,
                autoplay: shouldPlay,
                clearClip: clearClip,
                waitForPlaybackAdvance: waitForPlaybackAdvance,
                keepTransportRunning: keepTransportRunning,
                onLanding: onLanding
            )
            return
        }
        pendingSeek = nil
        activeLanding = onLanding
        resumeSeekInFlight = true
        let seekID = resumeSeekID
        let generation = openGeneration
        #if DEBUG
        debugAVPlayerSeekCount += 1
        #endif
        player.seek(
            to: Self.seekCMTime(for: targetSeconds),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, self.openGeneration == generation, self.resumeSeekID == seekID else { return }
                self.activeLanding = nil
                self.resumeSeekInFlight = false
                let landed = PlayerPlaybackPolicy.sanitizedSeekLanding(rawClock: self.player.currentTime().seconds)
                let tolerance = waitForPlaybackAdvance || !clearClip || self.currentBookReference != nil ? 1.0 : 0.1
                guard PlayerPlaybackPolicy.didLandSeek(
                    finished: finished, target: targetSeconds, liveClock: landed, tolerance: tolerance
                ) else {
                    self.playWhenReady = false
                    self.player.pause()
                    self.isPlaying = false
                    self.errorText = "未能定位到这一段，请点「重新读取」。"
                    onLanding?(nil)
                    self.updateNowPlaying()
                    return
                }
                if self.errorText == "未能定位到这一段，请点「重新读取」。" {
                    self.errorText = nil
                }
                self.reachedEnd = false
                self.positionTrusted = true
                self.current = landed
                if self.currentID != nil, !self.clipSuppressListenMark {
                    self.podcastProgress.reset()
                    self.podcastProgress.noteTrustedOrigin(landed, fromSeek: true)
                }
                if waitForPlaybackAdvance {
                    self.lastSaved = -1
                } else if !self.clipSuppressListenMark {
                    if let ref = self.currentBookReference {
                        self.lastSaved = self.current
                        self.onBookProgress?(ref, self.current, self.duration, 0, false)
                    } else if self.podcastProgress.allowsCheckpoint, let id = self.currentID {
                        self.lastSaved = self.current
                        _ = self.onProgress?(id, self.current, self.duration, false)
                    }
                }
                if self.playWhenReady, continueRunning, self.player.rate > 0 {
                    if self.currentID != nil, !self.clipSuppressListenMark {
                        self.podcastProgress.beginPlayback(at: landed)
                    }
                    self.playWhenReady = false
                    self.isPlaying = true
                } else if self.playWhenReady {
                    self.startPlayback(anchor: landed)
                }
                self.updateNowPlaying()
                onLanding?(landed)
            }
        }
    }

    private func clearClipPlayback(restoreListenMarkWrites: Bool) {
        clipStopAt = nil
        if restoreListenMarkWrites {
            clipSuppressListenMark = false
        }
    }

    struct MediaSnapshot: Hashable {
        let mediaKey: String
        let audioURL: URL
        let openGeneration: Int
        let page: Int
    }

    func snapshot(_ episode: Episode, page: Int) -> MediaSnapshot {
        MediaSnapshot(mediaKey: episode.mediaKey, audioURL: episode.audioURL, openGeneration: openGeneration, page: page)
    }

    func expectedSpeed(_ episode: Episode) -> ListenSpeed {
        speeds.value(for: episode.mediaKey, legacyID: episode.id, show: episode.show)
    }

    func accepts(_ target: MediaSnapshot, page: Int) -> Bool {
        guard let episode = currentEpisode, target == snapshot(episode, page: page),
              errorText == nil, episode.isPlayableNow, player.currentItem != nil else { return false }
        return true
    }

    func setSpeed(_ newSpeed: ListenSpeed, target: MediaSnapshot, page: Int) {
        guard accepts(target, page: page) else { return }
        setSpeed(newSpeed)
    }

    func setSpeed(_ newSpeed: ListenSpeed) {
        speed = newSpeed
        speeds.set(newSpeed, for: currentEpisode?.mediaKey, show: currentEpisode?.show)
        if isPlaying {
            player.playImmediately(atRate: newSpeed.rate)
        }
        updateNowPlaying()
    }

    private(set) var isPeriodicCheckpointInProgress = false

    /// Returns true when the corresponding progress writer received the live playhead.
    @discardableResult
    func checkpoint(wasPlaying: Bool? = nil, allowNearEndFinish: Bool = false, periodic: Bool = false) -> Bool {
        guard !clipSuppressListenMark, positionTrusted else { return false }
        let liveClock = player.currentTime().seconds
        if let ref = currentBookReference {
            current = ContinueListening.playheadToPersist(observed: current, liveClock: liveClock)
            guard let onBookProgress else { return false }
            onBookProgress(ref, current, duration, 0, false)
            return true
        }
        let playing = wasPlaying ?? (isPlaying || player.rate > 0)
        guard let currentID, let onProgress,
              let playhead = podcastProgress.persistPlayhead(
                  observed: current,
                  liveClock: liveClock,
                  wasPlaying: playing
              ) else { return false }
        // Observer ticks are 0.5s apart. Leaving must store the clock the
        // listener reached, including a short play that has not crossed 5s.
        current = playhead
        let finishedNearEnd = allowNearEndFinish
            && podcastProgress.shouldFinishNearEnd(playhead: playhead, duration: duration)
        if finishedNearEnd {
            podcastProgress.reset()
            lastSaved = -1
        } else {
            lastSaved = current
        }
        isPeriodicCheckpointInProgress = periodic
        defer { isPeriodicCheckpointInProgress = false }
        _ = onProgress(currentID, current, duration, finishedNearEnd)
        return true
    }

    private func handleTimeUpdate() {
        applyObservedTimeUpdate(seconds: player.currentTime().seconds,
                                itemDuration: player.currentItem?.duration.seconds,
                                isPlaying: player.timeControlStatus == .playing)
    }

    internal func applyObservedTimeUpdate(seconds: Double, itemDuration: Double?, isPlaying playing: Bool) {
        guard positionTrusted, seconds.isFinite, seconds >= 0 else { return }
        current = seconds
        if let itemDuration, itemDuration.isFinite, itemDuration > 0, duration != itemDuration {
            duration = itemDuration
        }
        if isPlaying != playing { isPlaying = playing }
        if let ref = currentBookReference {
            let delta = BookProgressPolicy.actualAdvance(previous: bookObservedClock, current: seconds, playing: isPlaying, rate: speed.rate)
            if isPlaying { bookObservedClock = seconds }
            if delta > 0 { onBookProgress?(ref, seconds, duration, delta, false) }
            updateNowPlayingProgress()
            return
        }
        if let stop = clipStopAt, seconds >= stop {
            // Clip end: pause in place; do not write ListenMark (§13.2).
            playWhenReady = false
            player.pause()
            isPlaying = false
            current = stop
            clearClipPlayback(restoreListenMarkWrites: false)
            updateNowPlaying()
            return
        }
        if !clipSuppressListenMark, currentID != nil {
            _ = podcastProgress.observeTimeUpdate(seconds: seconds, isPlaying: isPlaying || player.rate > 0)
        }
        if lastSaved < 0 || abs(seconds - lastSaved) >= 5 {
            checkpoint(periodic: true)
        }
        // Only nudge elapsed/rate — rewriting full Now Playing (with artwork) every 0.5s
        // can leave the lock-screen artwork blank on recent iOS.
        updateNowPlayingProgress()
    }

    private func handleEnded() {
        guard positionTrusted, !resumeSeekInFlight, pendingSeek == nil else { return }
        let liveClock = player.currentTime().seconds
        let itemDuration = player.currentItem?.duration.seconds ?? .nan
        // A notification queued before a restart can arrive after its seek lands.
        if itemDuration.isFinite, itemDuration > 0,
           !PlayerPlaybackPolicy.shouldRestartFromBeginning(
               current: 0, duration: itemDuration, liveClock: liveClock, epsilon: min(1, itemDuration / 2)
           ) {
            return
        }
        reachedEnd = true
        let suppress = clipSuppressListenMark
        clearClipPlayback(restoreListenMarkWrites: !suppress)
        isPlaying = false
        playWhenReady = false
        if itemDuration.isFinite, itemDuration > 0 {
            duration = itemDuration
        }
        if duration > 0 {
            current = duration
        }
        if let ref = currentBookReference {
            // Keep the final genuine fragment at natural EOF (important at 2x).
            // Explicit seeks clear bookObservedClock, so seek-to-end still earns zero.
            let endDelta = BookProgressPolicy.actualAdvance(previous: bookObservedClock, current: current, playing: positionTrusted && !resumeSeekInFlight, rate: speed.rate)
            onBookProgress?(ref, current, duration, endDelta, true)
            bookObservedClock = nil
        } else if !suppress, let currentID,
                  let playhead = podcastProgress.persistPlayhead(
                      observed: current,
                      liveClock: liveClock,
                      wasPlaying: true
                  ) {
            current = playhead
            podcastProgress.reset()
            lastSaved = -1
            _ = onProgress?(currentID, current, duration, true)
        }
        updateNowPlaying()
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        if type == .began {
            let wasPlaying = isPlaying || player.rate > 0
            recordPauseIfPlaying()
            isPlaying = false
            checkpoint(wasPlaying: wasPlaying, allowNearEndFinish: true)
            updateNowPlaying()
        }
    }

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.resume() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.toggle() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: 15)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: 15)]
        center.skipForwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.skip(15) }
            return .success
        }
        center.skipBackwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.skip(-15) }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            DispatchQueue.main.async { self?.seek(to: position.positionTime) }
            return .success
        }
        syncRemoteCommandAvailability()
    }

    /// 统一将秒数四舍五入为微秒整数刻度，避免 `CMTime(seconds:preferredTimescale: 600)` 向零截断导致暂停跳段高亮落回上一段。
    static func seekCMTime(for seconds: Double) -> CMTime {
        let timescale: CMTimeScale = 1_000_000
        guard seconds.isFinite, seconds > 0 else {
            return CMTime(value: 0, timescale: timescale)
        }
        let scaled = PointListening.landingTick(seconds)
        guard scaled.isFinite, scaled >= 0 else {
            return CMTime(value: 0, timescale: timescale)
        }
        if scaled >= Double(Int64.max) {
            return CMTime(value: Int64.max, timescale: timescale)
        }
        return CMTime(value: Int64(scaled), timescale: timescale)
    }

    /// 第九十四关：锁屏/控制中心在不可播时关掉播/跳/拖，避免系统键仍亮、点了 resume/seek 静默无反应。
    /// 与 App 内 transportDisabled 同口径（errorText 或无可用 item）；暂停键在有会话时保持可用。
    private var remoteTransportAllowed: Bool {
        errorText == nil
            && player.currentItem != nil
            && player.currentItem?.status != .failed
    }

    private func syncRemoteCommandAvailability() {
        let center = MPRemoteCommandCenter.shared()
        let hasSession = currentID != nil || currentBookReference != nil
        let allowed = hasSession && remoteTransportAllowed
        center.playCommand.isEnabled = allowed
        center.pauseCommand.isEnabled = hasSession
        center.togglePlayPauseCommand.isEnabled = hasSession && (allowed || isPlaying)
        center.skipForwardCommand.isEnabled = allowed
        center.skipBackwardCommand.isEnabled = allowed
        center.changePlaybackPositionCommand.isEnabled = allowed
    }

    private func updateNowPlaying() {
        guard currentID != nil || currentBookReference != nil else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            syncRemoteCommandAvailability()
            return
        }
        let topic = Self.topicName(in: title)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: topic,
            MPMediaItemPropertyArtist: artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: current,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed.rate) : 0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let nowArtwork {
            info[MPMediaItemPropertyArtwork] = nowArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        syncRemoteCommandAvailability()
    }

    private func updateNowPlayingProgress() {
        guard currentID != nil || currentBookReference != nil else { return }
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo, !info.isEmpty else {
            updateNowPlaying()
            return
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = current
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(speed.rate) : 0
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let nowArtwork {
            info[MPMediaItemPropertyArtwork] = nowArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private static func topicName(in title: String) -> String {
        guard let range = title.range(of: " · ") else { return title }
        let topic = title[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return topic.isEmpty ? title : String(topic)
    }

    private static func showName(in title: String) -> String {
        guard let range = title.range(of: " · ") else { return "声间" }
        let show = title[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return show.isEmpty ? "声间" : String(show)
    }
}
