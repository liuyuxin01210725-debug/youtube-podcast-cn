import Combine
import Foundation

@MainActor
final class EpisodeBadgeSignal: ObservableObject {
    @Published fileprivate(set) var text: String?
    init(text: String? = nil) { self.text = text }
}

/// 已发布的提炼包只读。本机提炼与标注按音频修订存于 Application Support。
/// 已就绪的要点同时记一份本机 LKG。库刷新 / iCloud 占位 / 失败壳不能把详情打回「点星开始提炼」。
/// 无 Live API key 时不跑 MockExtractor，也不把占位四条写成 ready deep。
@MainActor
final class ExtractStore: ObservableObject {
    @Published private(set) var packets: [String: ExtractionPacket] = [:] {
        didSet {
            for key in Array(displayedBadges.keys) where oldValue[key] != packets[key] {
                setDisplayedBadge(nil, for: key)
            }
        }
    }
    @Published private(set) var starred: Set<String> = []
    /// 正在重抽、但界面仍展示上一包要点时为 true。
    @Published private(set) var refreshing: Set<String> = []
    /// 第九十九关：星标深抽失败提示记住是哪一集（episode.id）。旧为全局一个字符串，
    /// 在资料库星标 A 失败后打开 B 的播放页会显示 A 的失败句（播放页只在 episode.id 变化时清空，首次出现不清）。
    @Published var banner: ExtractStarBanner?

    private let starKey = "PrivateListen.starred"
    private var runningTasks: [String: Task<Void, Never>] = [:]
    private var jobs: [String: ExtractionPacket] = [:]
    private var jobTokens: [String: UUID] = [:]
    /// 最近一次可展示的包（进程内 + Application Support）。杀进程后 iCloud 读失败仍用它。
    private var blockedOriginals: Set<String> = []
    private var lastKnownReady: [String: ExtractionPacket] = [:]
    private var observedTranscriptFingerprints: [String: String] = [:]
    private var persistedTranscriptFingerprints: [String: String] = [:]
    private struct LKG: Codable {
        var packet: ExtractionPacket
        var transcriptHash: String?
    }
    private let supportRoot: URL?
    private let starDataWriter: (Data, String) -> Bool
    private let starDataReader: (String) -> Data?

    init(
        supportRoot: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        starDataWriter: ((Data, String) -> Bool)? = nil,
        starDataReader: ((String) -> Data?)? = nil
    ) {
        self.supportRoot = supportRoot
        self.starDataWriter = starDataWriter ?? { data, key in
            UserDefaults.standard.set(data, forKey: key)
            return true
        }
        self.starDataReader = starDataReader ?? { key in
            UserDefaults.standard.data(forKey: key)
        }
        if let data = self.starDataReader(starKey),
           let ids = try? JSONDecoder().decode([String].self, from: data) {
            starred = Set(ids)
        }
        loadPersistedLKG()
        if let url = badgeURL, let data = try? Data(contentsOf: url),
           let records = try? JSONDecoder().decode([String: VerifiedBadgeRecord].self, from: data) {
            verifiedBadges = records
        }
    }

    func isStarred(_ id: String) -> Bool { starred.contains(id) }

    /// 详情和徽章用的包：排队/失败壳让路给仍在的就绪包或 LKG。
    func packet(for id: String) -> ExtractionPacket? {
        guard !blockedOriginals.contains(id) else { return nil }
        return ExtractDisplay.merge(disk: nil, memory: packets[id], lkg: lastKnownReady[id],
                             currentTranscriptHash: observedTranscriptFingerprints[id])
    }

    nonisolated static func transcriptBodyFingerprint(for episode: Episode) -> String? {
        PlayerReading.transcriptBodyFingerprint(for: episode)
    }

    func lastObservedTranscriptHash(for episode: Episode) -> String? {
        observedTranscriptFingerprints[episode.mediaKey]
    }

    private func observeTranscript(for episode: Episode) {
        if let current = Self.transcriptBodyFingerprint(for: episode) {
            observedTranscriptFingerprints[episode.mediaKey] = current
        }
    }

    struct AssetStamp: Codable, Equatable, Hashable, Sendable {
        let urlPath: String
        let inode: UInt64?
        let byteCount: UInt64?
        let modified: TimeInterval?

        init(_ version: PlayerReading.AssetVersion) {
            self.urlPath = version.url.standardizedFileURL.path
            self.inode = version.inode
            self.byteCount = version.byteCount
            self.modified = version.modified
        }
    }

    struct BadgeValidationKey: Codable, Equatable, Hashable, Sendable {
        let mediaKey: String
        let episodeID: String
        let isTextReading: Bool
        let audioURLPath: String
        let audioStamp: AssetStamp?
        let legacyAudioStamp: AssetStamp?
        let transcriptStamp: AssetStamp?
        let indexStamp: AssetStamp?
        let packetDigest: String
    }

    private struct VerifiedBadgeRecord: Codable, Equatable, Sendable {
        let key: BadgeValidationKey
        let transcriptBodyHash: String?
        /// nil 表示已完整验证但不应展示徽标（负缓存，防坏文件反复重算）。
        let badgeText: String?
    }

    private struct WeakBadgeSignal { weak var value: EpisodeBadgeSignal? }
    private var badgeSignals: [String: WeakBadgeSignal] = [:]
    private var badgeSignalInsertsSincePrune = 0
    private var verifiedBadges: [String: VerifiedBadgeRecord] = [:]
    private var displayedBadges: [String: String] = [:]
    private var badgeURL: URL? { supportRoot?.appendingPathComponent("PrivateListenBadgeCache/badges-v1.json") }
    private let badgeQueue = DispatchQueue(label: "PrivateListen.badges", qos: .utility)
    private var fullReloadTask: Task<Void, Never>?
    private var fullReloadKeys: Set<String> = []
    private var incrementalTasks: [String: Task<Void, Never>] = [:]
    private var fullReloadSeq: UInt64 = 0
    private var episodeTasks: [String: Task<Void, Never>] = [:]
    private var episodeSeq: [String: UInt64] = [:]

    nonisolated static func packetDigest(for packet: ExtractionPacket) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(packet) else { return "" }
        return LibrarySnapshot.digest(data)
    }

    nonisolated private static func eligible(_ episode: Episode) -> Bool {
        episode.allowsExtraction && !episode.downloading && episode.pendingTranscript == nil
            && episode.unavailableReason == nil
    }

    nonisolated private static func ready(_ packet: ExtractionPacket) -> Bool {
        packet.status == .ready && packet.mode != .light && ExtractDisplay.isShowable(packet)
    }

    private func isBadgeGateOpen(for episode: Episode) -> Bool {
        Self.eligible(episode) && allowsExtraction(episode) && packet(for: episode.mediaKey).map(Self.ready) == true
    }

    private func setDisplayedBadge(_ text: String?, for key: String) {
        guard displayedBadges[key] != text else { return }
        displayedBadges[key] = text
        badgeSignals[key]?.value?.text = text
    }

    func currentBadge(for episode: Episode) -> String? {
        guard isBadgeGateOpen(for: episode) else {
            setDisplayedBadge(nil, for: episode.mediaKey)
            return nil
        }
        return displayedBadges[episode.mediaKey]
    }

    func badgeSignal(for episode: Episode) -> EpisodeBadgeSignal {
        let key = episode.mediaKey
        let text = currentBadge(for: episode)
        if let signal = badgeSignals[key]?.value { return signal }
        let signal = EpisodeBadgeSignal(text: text)
        badgeSignals[key] = WeakBadgeSignal(value: signal)
        badgeSignalInsertsSincePrune += 1
        if badgeSignalInsertsSincePrune == 256 {
            badgeSignals = badgeSignals.filter { $0.value.value != nil }
            badgeSignalInsertsSincePrune = 0
        }
        return signal
    }

    private struct BadgeRead {
        let episode: Episode
        var revoked = false
        var merged: ExtractionPacket?
        var hash: String?
        var record: VerifiedBadgeRecord?
    }

    nonisolated private static func readBadge(
        _ episode: Episode, root: URL?, memory: ExtractionPacket?, lkg: ExtractionPacket?,
        cached: VerifiedBadgeRecord?, invalidate: @Sendable () async -> Void
    ) async -> BadgeRead {
        if episode.declaresChineseOriginal && episode.originalAssetsAreCurrent?(episode) != true {
            return BadgeRead(episode: episode, revoked: true)
        }
        let disk = readPacket(for: episode, root: root, hash: nil)
        let audio = PlayerReading.audioVersion(for: episode).map(AssetStamp.init)
        var legacy: AssetStamp?
        if let old = episode.legacyCompanions, episode.publishedAsset("transcript_zh.json") == nil {
            var companion = episode
            companion.audioURL = old.folder.appendingPathComponent("output.mp3")
            legacy = PlayerReading.audioVersion(for: companion).map(AssetStamp.init)
        }
        let transcript = PlayerReading.transcriptVersion(for: episode).map(AssetStamp.init)
        let index = PlayerReading.assetVersion(PointListening.indexFileName, for: episode).map(AssetStamp.init)
        func validationKey(_ packet: ExtractionPacket) -> BadgeValidationKey {
            BadgeValidationKey(mediaKey: episode.mediaKey, episodeID: episode.id, isTextReading: episode.isTextReading,
                               audioURLPath: episode.audioURL.standardizedFileURL.path, audioStamp: audio,
                               legacyAudioStamp: legacy, transcriptStamp: transcript, indexStamp: index,
                               packetDigest: packetDigest(for: packet))
        }
        func merge(_ hash: String?) -> ExtractionPacket? {
            ExtractDisplay.merge(disk: disk, memory: memory, lkg: lkg, currentTranscriptHash: hash)
        }
        if let cached, let candidate = merge(cached.transcriptBodyHash),
           !cached.key.packetDigest.isEmpty, validationKey(candidate) == cached.key,
           eligible(episode), ready(candidate) {
            return BadgeRead(episode: episode, merged: candidate, hash: cached.transcriptBodyHash, record: cached)
        }
        if cached != nil { await invalidate() }
        let hash = PlayerReading.transcriptBodyFingerprint(for: episode)
        let merged = merge(hash)
        var read = BadgeRead(episode: episode, merged: merged, hash: hash)
        if let merged, eligible(episode), ready(merged), !Task.isCancelled {
            let text = await PlayerReading.listBadge(for: episode, packet: merged)
            read.record = VerifiedBadgeRecord(key: validationKey(merged), transcriptBodyHash: hash, badgeText: text)
        }
        return read
    }

    func syncOriginalVerificationAsync(_ episodes: [Episode]) {
        for episode in episodes {
            if episode.declaresChineseOriginal {
                startSingle(episode, mayUnblock: true)
            } else if !Self.eligible(episode) {
                prepare(episode)
            }
        }
    }

    func syncEpisodesAsync(_ episodes: [Episode]) {
        syncOriginalVerificationAsync(episodes)
        let missing = episodes.filter { episode in
            let key = episode.mediaKey
            return !episode.declaresChineseOriginal && Self.eligible(episode)
                && verifiedBadges[key] == nil && episodeTasks[key] == nil
                && incrementalTasks[key] == nil && !fullReloadKeys.contains(key)
        }
        guard !missing.isEmpty else { return }
        let task = schedule(missing, full: nil, mayUnblock: true)
        for episode in missing { incrementalTasks[episode.mediaKey] = task }
    }

    private func prepare(_ episode: Episode) {
        let key = episode.mediaKey
        if !episode.allowsExtraction {
            revoke(key)
        } else if !Self.eligible(episode) {
            incrementalTasks[key] = nil
            episodeTasks.removeValue(forKey: key)?.cancel()
            episodeSeq[key, default: 0] &+= 1
            setDisplayedBadge(nil, for: key)
        }
    }

    func reloadAllAsync(episodes: [Episode]) {
        episodes.forEach { prepare($0) }
        fullReloadTask?.cancel()
        fullReloadSeq &+= 1
        fullReloadKeys = Set(episodes.map(\.mediaKey))
        // Supersede only overlapping incremental reads. A shared batch can still serve other keys.
        for key in fullReloadKeys where incrementalTasks.removeValue(forKey: key) != nil {
            episodeSeq[key, default: 0] &+= 1
        }
        fullReloadTask = schedule(episodes, full: fullReloadSeq, mayUnblock: true)
    }

    func loadAsync(episode: Episode) { startSingle(episode, mayUnblock: false) }

    func loadAsyncAndWait(episode: Episode) async {
        loadAsync(episode: episode)
        await episodeTasks[episode.mediaKey]?.value
    }

    private func startSingle(_ episode: Episode, mayUnblock: Bool) {
        prepare(episode)
        let key = episode.mediaKey
        guard episode.allowsExtraction, mayUnblock || !blockedOriginals.contains(key) else { return }
        incrementalTasks[key] = nil
        episodeTasks[key]?.cancel()
        episodeSeq[key, default: 0] &+= 1
        episodeTasks[key] = schedule([episode], full: nil, mayUnblock: mayUnblock)
    }

    private func schedule(_ episodes: [Episode], full: UInt64?, mayUnblock: Bool) -> Task<Void, Never> {
        let sequences = episodeSeq
        let memory = packets
        let lkg = lastKnownReady
        let cached = verifiedBadges
        let observed = observedTranscriptFingerprints
        let root = supportRoot
        return Task.detached(priority: .utility) { [weak self] in
            var reads: [BadgeRead] = []
            var lastCommit = ContinuousClock.now
            for episode in episodes where episode.allowsExtraction && episode.pendingTranscript == nil {
                guard !Task.isCancelled else { return }
                let key = episode.mediaKey
                let read = await Self.readBadge(episode, root: root, memory: memory[key],
                                                lkg: lkg[key], cached: cached[key]) { [weak self] in
                    await self?.invalidate(key, sequence: sequences[key], full: full)
                }
                reads.append(read)
                if reads.count == 8 || lastCommit.duration(to: .now) >= .milliseconds(1500) {
                    await self?.commit(reads, full: full, sequences: sequences, memory: memory,
                                       observed: observed, mayUnblock: mayUnblock)
                    reads.removeAll(keepingCapacity: true)
                    lastCommit = .now
                }
            }
            guard !Task.isCancelled else { return }
            if !reads.isEmpty {
                await self?.commit(reads, full: full, sequences: sequences, memory: memory,
                                   observed: observed, mayUnblock: mayUnblock)
            }
            await self?.finishReads(episodes, full: full, sequences: sequences)
        }
    }

    private func finishReads(_ episodes: [Episode], full: UInt64?, sequences: [String: UInt64]) {
        if let full {
            if full == fullReloadSeq { fullReloadKeys.removeAll() }
            return
        }
        for episode in episodes {
            let key = episode.mediaKey
            guard sequences[key] == episodeSeq[key] else { continue }
            episodeTasks[key] = nil
            incrementalTasks[key] = nil
        }
    }

    private func invalidate(_ key: String, sequence: UInt64?, full: UInt64?) {
        guard !Task.isCancelled, full == nil || full == fullReloadSeq, episodeSeq[key] == sequence else { return }
        setDisplayedBadge(nil, for: key)
    }

    private func commit(_ reads: [BadgeRead], full: UInt64?, sequences: [String: UInt64],
                        memory: [String: ExtractionPacket], observed: [String: String], mayUnblock: Bool) {
        guard !Task.isCancelled, full == nil || full == fullReloadSeq else { return }
        let previous = verifiedBadges
        var accepted: [BadgeRead] = []
        for read in reads {
            let key = read.episode.mediaKey
            guard sequences[key] == episodeSeq[key] else { continue }
            if read.revoked { revoke(key); verifiedBadges[key] = nil; continue }
            if mayUnblock { blockedOriginals.remove(key) }
            guard !blockedOriginals.contains(key) else { continue }
            guard memory[key] == packets[key], observed[key] == observedTranscriptFingerprints[key] else {
                loadAsync(episode: read.episode)
                continue
            }
            accepted.append(read)
        }
        var next = packets
        for read in accepted {
            let key = read.episode.mediaKey
            if let hash = read.hash { observedTranscriptFingerprints[key] = hash }
            if let packet = read.merged {
                rememberIfShowable(key, packet)
                next[key] = packet
            }
        }
        if packets != next { packets = next }
        for read in accepted {
            let key = read.episode.mediaKey
            if let record = read.record, let packet = packet(for: key), isBadgeGateOpen(for: read.episode) {
                guard !record.key.packetDigest.isEmpty, Self.packetDigest(for: packet) == record.key.packetDigest else {
                    setDisplayedBadge(nil, for: key)
                    if !record.key.packetDigest.isEmpty { loadAsync(episode: read.episode) }
                    continue
                }
                verifiedBadges[key] = record
                setDisplayedBadge(record.badgeText, for: key)
            } else {
                verifiedBadges[key] = nil
                setDisplayedBadge(nil, for: key)
            }
        }
        if previous != verifiedBadges, let url = badgeURL {
            badgeQueue.async { [verifiedBadges] in
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try JSONEncoder().encode(verifiedBadges).write(to: url, options: .atomic)
                } catch {
                    // A missing cache is safe. The next cold load validates from scratch.
                }
            }
            #if DEBUG
            if let badgeBatchForTesting {
                badgeQueue.sync {}
                badgeBatchForTesting()
            }
            #endif
        }
    }

    #if DEBUG
    var badgeBatchForTesting: (() -> Void)?

    func waitForBadgesForTesting() async {
        await fullReloadTask?.value
        for task in incrementalTasks.values { await task.value }
        for task in episodeTasks.values { await task.value }
        badgeQueue.sync {}
    }
    #endif

    struct BadgeSource: Equatable {
        let episode: Episode
        let packet: ExtractionPacket
        let indexVersion: PlayerReading.AssetVersion?
        let transcriptVersion: PlayerReading.AssetVersion?
        let audioVersion: PlayerReading.AssetVersion?
    }

    private func allowsExtraction(_ episode: Episode) -> Bool {
        episode.allowsExtraction && !blockedOriginals.contains(episode.mediaKey)
    }

    // A lightweight reload can revoke an already visible packet. Keep a previously
    // verified LKG intact, but never expose it or finish an old job while blocked.
    private func updateVerification(_ episode: Episode, mayUnblock: Bool = true) {
        let key = episode.mediaKey
        if !Self.eligible(episode) { setDisplayedBadge(nil, for: key) }
        if episode.allowsExtraction && (!episode.declaresChineseOriginal || episode.originalAssetsAreCurrent?(episode) == true) {
            if mayUnblock { blockedOriginals.remove(key) }
        } else {
            revoke(key)
        }
    }

    private func revoke(_ key: String) {
        setDisplayedBadge(nil, for: key)
        incrementalTasks[key] = nil
        episodeTasks.removeValue(forKey: key)?.cancel()
        episodeSeq[key, default: 0] &+= 1
        if blockedOriginals.insert(key).inserted {
            jobTokens[key] = nil
            jobs[key] = nil
            runningTasks.removeValue(forKey: key)?.cancel()
            refreshing.remove(key)
            packets[key] = nil
        }
    }

    func syncOriginalVerification(_ episodes: [Episode]) {
        for episode in episodes where episode.declaresChineseOriginal {
            let wasBlocked = blockedOriginals.contains(episode.mediaKey)
            updateVerification(episode)
            if wasBlocked && allowsExtraction(episode) {
                load(episode: episode)
            }
        }
    }

    func badgeSource(for episode: Episode) -> BadgeSource? {
        guard allowsExtraction(episode), episode.pendingTranscript == nil, !episode.downloading, episode.unavailableReason == nil,
              let packet = packet(for: episode.mediaKey), packet.status == .ready,
              packet.mode != .light, ExtractDisplay.isShowable(packet) else { return nil }
        return BadgeSource(
            episode: episode,
            packet: packet,
            indexVersion: PlayerReading.assetVersion(PointListening.indexFileName, for: episode),
            transcriptVersion: PlayerReading.transcriptVersion(for: episode),
            audioVersion: PlayerReading.audioVersion(for: episode)
        )
    }

    func load(episode: Episode) {
        // A detail view can retain an old verified value. Only a library update may unblock it.
        updateVerification(episode, mayUnblock: false)
        guard allowsExtraction(episode), episode.pendingTranscript == nil else { return }
        observeTranscript(for: episode)
        let disk = readPacket(for: episode)
        guard let merged = ExtractDisplay.merge(
            disk: disk,
            memory: packets[episode.mediaKey],
            lkg: lastKnownReady[episode.mediaKey],
            currentTranscriptHash: lastObservedTranscriptHash(for: episode)
        ) else { return }
        rememberIfShowable(episode.mediaKey, merged)
        if packets[episode.mediaKey] != merged {
            packets[episode.mediaKey] = merged
        }
    }

    func reloadAll(episodes: [Episode]) {
        episodes.forEach { updateVerification($0) }
        let reads = episodes.filter { allowsExtraction($0) && $0.pendingTranscript == nil }.map { episode in
            observeTranscript(for: episode)
            return ExtractDisplay.DiskRead(
                id: episode.mediaKey,
                packet: readPacket(for: episode),
                transcriptHash: lastObservedTranscriptHash(for: episode)
            )
        }
        let merged = ExtractDisplay.reload(previous: packets, lkg: lastKnownReady, reads: reads)
        for (id, packet) in merged {
            rememberIfShowable(id, packet)
        }
        if packets != merged {
            packets = merged
        }
    }

    /// 星标 → deep（有译稿才跑）。取消星标且 queued/running → 撤销不扣满额。
    func toggleStar(episode: Episode, lensIds: [String] = [], schemaOverride: ExtractSchemaID? = nil) {
        guard allowsExtraction(episode), episode.pendingTranscript == nil else { return }
        if starred.contains(episode.id) {
            unstar(episode: episode)
        } else {
            star(episode: episode, lensIds: lensIds, schemaOverride: schemaOverride)
        }
    }

    func star(episode: Episode, lensIds: [String] = [], schemaOverride: ExtractSchemaID? = nil) {
        guard allowsExtraction(episode), episode.pendingTranscript == nil else { return }
        var candidate = starred
        candidate.insert(episode.id)
        guard persistStars(candidate) else {
            banner = ExtractStarBanner(
                episodeID: episode.id,
                text: ExtractStarBanner.starSaveFailed
            )
            return
        }
        starred = candidate
        if episode.isTextReading {
            return
        }
        let resolved = ExtractSchemaMap.resolve(lensIds: lensIds, explicit: schemaOverride)
        guard Self.hasTranscript(for: episode) else {
            let failed = failedPacket(
                episode: episode,
                schema: resolved.schemaId,
                reason: "no_transcript",
                summary: "无译稿，无法深抽。请先完成听译。"
            )
            if hasShowablePoints(for: episode) {
                if banner?.episodeID == episode.id {
                    banner = nil
                }
            } else {
                banner = ExtractStarBanner(
                    episodeID: episode.id,
                    text: ExtractStarBanner.starredButPointsUnavailable
                )
            }
            publishIfNoShowable(episode, failed)
            return
        }
        let queued = ExtractionPacket(
            packetId: "\(episode.id)-deep-q",
            workId: episode.id,
            schemaId: resolved.schemaId,
            mode: .deep,
            status: .queued,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            summaryLine: "深抽排队中",
            degradedFrom: resolved.degradedFrom?.rawValue,
            claims: [], methods: [], entities: [], quotes: [], openQuestions: [],
            secondarySchemas: resolved.secondary.map(\.rawValue)
        )
        beginJob(episode: episode, queued: queued, schema: resolved.schemaId)
    }

    func unstar(episode: Episode) {
        var candidate = starred
        candidate.remove(episode.id)
        guard persistStars(candidate) else {
            banner = ExtractStarBanner(
                episodeID: episode.id,
                text: ExtractStarBanner.starSaveFailed
            )
            return
        }
        starred = candidate
        // 第一百零一关：提示句以「已星标」开头；取消这一集的星标后清掉，避免与空心星矛盾。
        if banner?.episodeID == episode.id {
            banner = nil
        }
        jobTokens[episode.mediaKey] = nil
        jobs[episode.mediaKey] = nil
        refreshing.remove(episode.mediaKey)
        runningTasks[episode.mediaKey]?.cancel()
        runningTasks[episode.mediaKey] = nil
        guard allowsExtraction(episode), var packet = packets[episode.mediaKey] else { return }
        if packet.mode == .deep || packet.mode == .manual {
            if packet.status == .queued || packet.status == .running {
                packet.status = .failed
                packet.failureReason = "cancelled_unstar"
                packet.costUnits = 0
                packet.summaryLine = "已取消星标，深抽任务已撤销"
                packets[episode.mediaKey] = packet
                save(packet, episode: episode)
            }
        }
    }

    /// 自然播放结束后补轻摘。
    /// 已有 deep 要点时不写轻摘，避免盖掉 `extract.json`。
    func maybeLightOnFinished(episode: Episode, seconds: Double, duration: Double) {
        guard allowsExtraction(episode), episode.pendingTranscript == nil, !episode.isTextReading else { return }
        guard duration > 1, seconds >= max(0, duration - 15) else { return }
        observeTranscript(for: episode)
        finishLight(episode, disk: readPacket(for: episode))
    }

    func maybeLightOnFinishedAsync(episode: Episode, seconds: Double, duration: Double) async {
        guard allowsExtraction(episode), episode.pendingTranscript == nil, !episode.isTextReading,
              duration > 1, seconds >= max(0, duration - 15) else { return }
        let key = episode.mediaKey
        let prior = observedTranscriptFingerprints[key]
        let (hash, disk) = await Task.detached(priority: .utility) { [supportRoot] in
            let hash = Self.transcriptBodyFingerprint(for: episode)
            return (hash, Self.readPacket(for: episode, root: supportRoot, hash: hash ?? prior))
        }.value
        guard !Task.isCancelled, allowsExtraction(episode),
              observedTranscriptFingerprints[key] == prior || observedTranscriptFingerprints[key] == hash else { return }
        if let hash { observedTranscriptFingerprints[key] = hash }
        finishLight(episode, disk: disk)
    }

    private func finishLight(_ episode: Episode, disk: ExtractionPacket?) {
        if let existing = packet(for: episode.mediaKey) {
            if existing.mode != .light, ExtractDisplay.isShowable(existing) {
                rememberIfShowable(episode.mediaKey, existing)
                if packets[episode.mediaKey] != existing { packets[episode.mediaKey] = existing }
                return
            }
            if existing.status == .queued || existing.status == .running { return }
            if existing.mode == .light, existing.status == .ready { return }
        }
        if let disk, disk.mode != .light, ExtractDisplay.isShowable(disk) {
            rememberIfShowable(episode.mediaKey, disk)
            packets[episode.mediaKey] = disk
            return
        }
        let schema = ExtractSchemaMap.resolve(lensIds: []).schemaId
        let light = MockExtractor.lightSummary(workId: episode.id, schema: schema, title: episode.title)
        guard ExtractDisplay.shouldReplaceFile(existing: lastKnownReady[episode.mediaKey] ?? packets[episode.mediaKey], incoming: light) else {
            return
        }
        packets[episode.mediaKey] = light
        savePrepared(light, episode: episode, onDisk: disk)
    }

    /// 详情「本集改主题重抽」。
    func reextract(episode: Episode, schema: ExtractSchemaID) {
        guard allowsExtraction(episode), episode.pendingTranscript == nil, !episode.isTextReading else { return }
        if var old = packets[episode.mediaKey] {
            old.status = .stale
            packets[episode.mediaKey] = old
            rememberIfShowable(episode.mediaKey, old)
            save(old, episode: episode)
        }
        star(episode: episode, schemaOverride: schema)
    }

    func setItemStatus(episode: Episode, itemId: String, status: ItemStatus) {
        guard allowsExtraction(episode), var packet = packets[episode.mediaKey] else { return }
        packet.claims = packet.claims.map { var x = $0; if x.id == itemId { x.status = status }; return x }
        packet.methods = packet.methods.map { var x = $0; if x.id == itemId { x.status = status }; return x }
        packet.entities = packet.entities.map { var x = $0; if x.id == itemId { x.status = status }; return x }
        packet.quotes = packet.quotes.map { var x = $0; if x.id == itemId { x.status = status }; return x }
        packet.openQuestions = packet.openQuestions.map { var x = $0; if x.id == itemId { x.status = status }; return x }
        packet.pendingConfirmCount = packet.computedPendingCount
        packets[episode.mediaKey] = packet
        rememberIfShowable(episode.mediaKey, packet)
        save(packet, episode: episode)
    }

    func exportMarkdown(for episode: Episode) -> String? {
        guard allowsExtraction(episode), let packet = packet(for: episode.mediaKey) else { return nil }
        return Self.markdown(from: packet)
    }

    // MARK: - private

    private func beginJob(episode: Episode, queued: ExtractionPacket, schema: ExtractSchemaID) {
        let token = UUID()
        jobTokens[episode.mediaKey] = token
        jobs[episode.mediaKey] = queued
        refreshing.insert(episode.mediaKey)
        publishIfNoShowable(episode, queued)
        runDeep(episode: episode, schema: schema, token: token)
    }

    /// 已有可展示要点（就绪包或 LKG）时，星标后无需误报「暂时无法生成要点」。
    private func hasShowablePoints(for episode: Episode) -> Bool {
        guard let existing = packet(for: episode.mediaKey) else { return false }
        return ExtractDisplay.isShowable(existing)
    }

    /// 没有可展示要点时才把排队/失败壳放上界面并落盘。已有要点则继续展示，不改 `extract.json`。
    private func publishIfNoShowable(_ episode: Episode, _ shell: ExtractionPacket) {
        let id = episode.mediaKey
        let display = packet(for: id)
        if let display, ExtractDisplay.isShowable(display) {
            packets[id] = display
            return
        }
        packets[id] = shell
        save(shell, episode: episode)
        if let kept = lastKnownReady[id], ExtractDisplay.isShowable(kept) {
            packets[id] = kept
        }
    }

    private func runDeep(episode: Episode, schema: ExtractSchemaID, token: UUID) {
        runningTasks[episode.mediaKey]?.cancel()
        runningTasks[episode.mediaKey] = Task { @MainActor in
            guard jobTokens[episode.mediaKey] == token, var job = jobs[episode.mediaKey] else { return }
            job.status = .running
            jobs[episode.mediaKey] = job
            publishIfNoShowable(episode, job)
            do {
                if Task.isCancelled { throw ExtractRuntimeError.cancelled }
                guard case .live(let key) = ExtractorGate.route(apiKey: ExtractorGate.apiKey) else {
                    throw ExtractRuntimeError.missingApiKey
                }
                let transcript: String
                if let published = Self.readTranscript(for: episode) {
                    transcript = published
                } else if episode.mediaRevision == nil {
                    transcript = Self.mockTranscript(for: schema)
                } else {
                    throw ExtractRuntimeError.noTranscript
                }
                let extractor: any EpisodeExtracting = LiveExtractor(apiKey: key)
                var ready = try await extractor.deepExtract(
                    workId: episode.id,
                    schema: schema,
                    transcript: transcript,
                    durationSec: episode.durationSec ?? 600
                )
                guard jobTokens[episode.mediaKey] == token else { return }
                if Task.isCancelled {
                    jobs[episode.mediaKey] = nil
                    jobTokens[episode.mediaKey] = nil
                    refreshing.remove(episode.mediaKey)
                    return
                }
                guard ExtractDisplay.readyDeepForDisk(apiKey: key, packet: ready) != nil else {
                    throw ExtractRuntimeError.missingApiKey
                }
                if let old = packet(for: episode.mediaKey),
                   !ExtractDisplay.isPlaceholderDeep(old),
                   old.status == .ready || old.status == .stale {
                    ready = Self.merge(old: old, incoming: ready)
                }
                guard ExtractDisplay.readyDeepForDisk(apiKey: key, packet: ready) != nil else {
                    throw ExtractRuntimeError.missingApiKey
                }
                jobs[episode.mediaKey] = nil
                jobTokens[episode.mediaKey] = nil
                refreshing.remove(episode.mediaKey)
                rememberIfShowable(episode.mediaKey, ready)
                packets[episode.mediaKey] = ready
                save(ready, episode: episode)
            } catch is CancellationError {
                guard jobTokens[episode.mediaKey] == token else { return }
                jobs[episode.mediaKey] = nil
                jobTokens[episode.mediaKey] = nil
                refreshing.remove(episode.mediaKey)
            } catch {
                guard jobTokens[episode.mediaKey] == token else { return }
                jobs[episode.mediaKey] = nil
                jobTokens[episode.mediaKey] = nil
                refreshing.remove(episode.mediaKey)
                let reason: String
                switch error as? ExtractRuntimeError {
                case .noTranscript:
                    reason = "no_transcript"
                case .missingApiKey:
                    reason = ExtractDisplay.missingLiveKeyReason
                default:
                    reason = "error"
                }
                let failed = failedPacket(
                    episode: episode,
                    schema: schema,
                    reason: reason,
                    summary: error.localizedDescription
                )
                if hasShowablePoints(for: episode) {
                    if banner?.episodeID == episode.id {
                        banner = nil
                    }
                } else {
                    banner = ExtractStarBanner(
                        episodeID: episode.id,
                        text: failed.summaryLine ?? ExtractStarBanner.starredButPointsUnavailable
                    )
                }
                publishIfNoShowable(episode, failed)
            }
        }
    }

    private func failedPacket(episode: Episode, schema: ExtractSchemaID, reason: String, summary: String) -> ExtractionPacket {
        ExtractionPacket(
            packetId: "\(episode.id)-deep-fail",
            workId: episode.id,
            schemaId: schema,
            mode: .deep,
            status: .failed,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            summaryLine: summary,
            failureReason: reason,
            claims: [], methods: [], entities: [], quotes: [], openQuestions: []
        )
    }

    /// 先读 `extract.json`，没有可展示要点时再看 `extract.live.json`。
    /// 排队/失败壳不会压过另一份里已经就绪的 deep。
    private func readPacket(for episode: Episode) -> ExtractionPacket? {
        guard allowsExtraction(episode) else { return nil }
        return Self.readPacket(for: episode, root: supportRoot, hash: lastObservedTranscriptHash(for: episode))
    }

    nonisolated private static func readPacket(for episode: Episode, root: URL?, hash: String?) -> ExtractionPacket? {
        let local = EpisodeID.isMediaKey(episode.mediaKey)
            ? root?.appendingPathComponent("PrivateListenLocalExtracts/\(episode.mediaKey).json") : nil
        return ExtractDisplay.merge(disk: local.flatMap(readOne),
                                    memory: episode.publishedAsset("extract.json").flatMap(readOne),
                                    lkg: episode.publishedAsset("extract.live.json").flatMap(readOne),
                                    currentTranscriptHash: hash)
    }

    nonisolated private static func readOne(_ url: URL) -> ExtractionPacket? {
        if Self.cloudWaiting(url) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        guard let data = Self.coordinatedData(url) else { return nil }
        return ExtractPacketDecoding.decode(data)
    }

    nonisolated static func readTranscriptData(at url: URL) -> Data? {
        if cloudWaiting(url) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            return nil
        }
        guard LocalAudio.isPlayable(url) else { return nil }
        return coordinatedData(url)
    }

    private nonisolated static func cloudWaiting(_ url: URL) -> Bool {
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
              let status = values.ubiquitousItemDownloadingStatus else {
            return false
        }
        return status != .current
    }

    private nonisolated static func coordinatedData(_ url: URL) -> Data? {
        let coordinator = NSFileCoordinator()
        var result: Data?
        var error: NSError?
        coordinator.coordinate(readingItemAt: url, options: [], error: &error) { readURL in
            result = try? Data(contentsOf: readURL)
        }
        if result == nil {
            result = try? Data(contentsOf: url)
        }
        if let result, result.isEmpty { return nil }
        return result
    }

    private func save(_ packet: ExtractionPacket, episode: Episode) {
        guard allowsExtraction(episode) else { return }
        observeTranscript(for: episode)
        savePrepared(packet, episode: episode, onDisk: readPacket(for: episode))
    }

    private func savePrepared(_ packet: ExtractionPacket, episode: Episode, onDisk: ExtractionPacket?) {
        let id = episode.mediaKey
        let remembered = lastKnownReady[id]
        if ExtractDisplay.blocksFileWrite(disk: onDisk, remembered: remembered, incoming: packet) {
            if let onDisk { rememberIfShowable(id, onDisk) }
            if let remembered { rememberIfShowable(id, remembered) }
            return
        }
        guard let url = localPacketURL(for: episode) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(packet) else { return }
        try? data.write(to: url, options: .atomic)
        rememberIfShowable(id, packet)
    }

    private func rememberIfShowable(_ id: String, _ packet: ExtractionPacket) {
        let transcriptHash = observedTranscriptFingerprints[id]
        let packet = ExtractDisplay.reconcileTranscriptFingerprint(packet, currentTranscriptHash: transcriptHash)
        guard EpisodeID.isMediaKey(id),
              ExtractDisplay.isShowable(packet) || (packet.status == .stale && transcriptHash != nil) else { return }
        if packet.mode == .light,
           let existing = lastKnownReady[id],
           existing.mode != .light,
           ExtractDisplay.isShowable(existing) {
            return
        }
        if lastKnownReady[id] == packet, persistedTranscriptFingerprints[id] == transcriptHash { return }
        lastKnownReady[id] = packet
        guard let dir = lkgDirectory() else { return }
        let url = dir.appendingPathComponent("\(id).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(LKG(packet: packet, transcriptHash: transcriptHash)) else { return }
        if (try? data.write(to: url, options: .atomic)) != nil {
            persistedTranscriptFingerprints[id] = transcriptHash
        }
    }

    private func loadPersistedLKG() {
        guard let dir = lkgDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard EpisodeID.isMediaKey(id), let data = try? Data(contentsOf: url) else { continue }
            let cached = try? JSONDecoder().decode(LKG.self, from: data)
            let transcriptHash = TranscriptFingerprint.normalized(cached?.transcriptHash)
            guard let cachedPacket = cached?.packet ?? ExtractPacketDecoding.decode(data) else { continue }
            let packet = ExtractDisplay.reconcileTranscriptFingerprint(cachedPacket, currentTranscriptHash: transcriptHash)
            guard ExtractDisplay.isShowable(packet) || (packet.status == .stale && transcriptHash != nil) else { continue }
            observedTranscriptFingerprints[id] = transcriptHash
            persistedTranscriptFingerprints[id] = transcriptHash
            lastKnownReady[id] = packet
            if packets[id] == nil {
                packets[id] = packet
            }
        }
    }

    private func localPacketURL(for episode: Episode) -> URL? {
        guard EpisodeID.isMediaKey(episode.mediaKey) else { return nil }
        return supportDirectory("PrivateListenLocalExtracts")?.appendingPathComponent("\(episode.mediaKey).json")
    }

    private func lkgDirectory() -> URL? {
        supportDirectory("PrivateListenExtractLKG")
    }

    private func supportDirectory(_ name: String) -> URL? {
        guard let dir = supportRoot?.appendingPathComponent(name) else { return nil }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    private func persistStars(_ candidate: Set<String>) -> Bool {
        let ids = Array(candidate).sorted()
        guard let data = try? JSONEncoder().encode(ids),
              starDataWriter(data, starKey),
              let readBack = starDataReader(starKey),
              let decoded = try? JSONDecoder().decode([String].self, from: readBack),
              Set(decoded) == candidate else {
            return false
        }
        return true
    }

    nonisolated static func hasTranscript(for episode: Episode) -> Bool {
        guard episode.allowsExtraction else { return false }
        let candidates = [
            "transcript_zh.json", "transcript.json", "translation.json",
            "translations.json", "mock_transcript.txt", "document.json"
        ]
        let fm = FileManager.default
        for name in candidates {
            if let url = episode.publishedAsset(name), fm.fileExists(atPath: url.path) { return true }
        }
        guard episode.mediaRevision == nil else { return false }
        let folder = episode.audioURL.deletingLastPathComponent()
        // MVP 冒烟：若存在 `.allow_mock_extract` 或 DEBUG 默认允许 mock 译稿
        if fm.fileExists(atPath: folder.appendingPathComponent(".allow_mock_extract").path) {
            return true
        }
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    nonisolated static func readTranscript(for episode: Episode) -> String? {
        guard episode.allowsExtraction else { return nil }
        if let txt = episode.publishedAsset("mock_transcript.txt"), let data = try? Data(contentsOf: txt), let s = String(data: data, encoding: .utf8), !s.isEmpty {
            return s
        }
        for name in ["document.json", "transcript_zh.json", "transcript.json"] {
            if let url = episode.publishedAsset(name), let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let text = obj["text"] as? String, !text.isEmpty { return text }
                if let segs = obj["segments"] as? [[String: Any]] {
                    if name == "document.json" {
                        let spoken = segs.filter { $0["is_ad"] as? Bool != true }
                        let translated = spoken.compactMap { $0["chinese"] as? String }
                        let joined = translated.joined(separator: "\n")
                        if translated.count == spoken.count,
                           !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return joined }
                    } else {
                        let joined = segs.compactMap { $0["zh"] as? String ?? $0["text"] as? String }.joined()
                        if !joined.isEmpty { return joined }
                    }
                }
            }
        }
        return nil
    }

    nonisolated static func mockTranscript(for schema: ExtractSchemaID) -> String {
        switch schema {
        case .ferment:
            return "今天讲盐曲。盐曲按两斤盐一斤曲，密封室温发酵七天。米曲是小众原料可用于家用发酵。短时高盐比会压住杂菌风味更干净。勿用碘盐。"
        case .biz_invest:
            return "嘉宾判断未来两年推理成本下降会重塑应用层毛利。也提到 OpenAI 作为观察标的而非荐股。成本曲线这个框架很有用。"
        case .health:
            return "今天讨论肌酸补充。肌酸每日约5克，仅作记录非处方，配足量水。长期高剂量肌酸是否有额外收益仍有争议，不可当医嘱。"
        case .edu:
            return "AI 时代应先教提问与校对再教标准答案。双栏笔记左摘录右重述课后互评。"
        case .embodied:
            return "三分钟身体扫描从头到脚不做评判。注意力回到身体感受比直接改想法更稳。"
        case .general:
            return "收藏只是入口抽成可行动卡片才算拥有。本期嘉宾提到一个值得关注的人。也提到另一个节目值得候选关注。这套方法换到中文语境是否仍成立。"
        }
    }

    nonisolated static func merge(old: ExtractionPacket, incoming: ExtractionPacket) -> ExtractionPacket {
        var out = incoming
        func mergeList<T>(_ keyPath: WritableKeyPath<ExtractionPacket, [T]>, id: (T) -> String, status: WritableKeyPath<T, ItemStatus>) {
            let prev = Dictionary(uniqueKeysWithValues: old[keyPath: keyPath].map { (id($0), $0) })
            out[keyPath: keyPath] = out[keyPath: keyPath].map { item in
                var copy = item
                if let p = prev[id(item)] {
                    copy[keyPath: status] = p[keyPath: status]
                }
                return copy
            }
        }
        mergeList(\.claims, id: { $0.id }, status: \.status)
        mergeList(\.methods, id: { $0.id }, status: \.status)
        mergeList(\.entities, id: { $0.id }, status: \.status)
        mergeList(\.quotes, id: { $0.id }, status: \.status)
        mergeList(\.openQuestions, id: { $0.id }, status: \.status)
        if let actions = old.actions, !actions.isEmpty {
            out.actions = actions
        }
        out.pendingConfirmCount = out.computedPendingCount
        return out
    }

    nonisolated static func markdown(from packet: ExtractionPacket) -> String {
        var lines: [String] = [
            "# 抽取 · \(packet.workId)",
            "",
            "- schema: `\(packet.schemaId.rawValue)`",
            "- mode: `\(packet.mode.rawValue)`",
            "- status: `\(packet.status.rawValue)`",
            "- summary: \(packet.summaryLine ?? "")",
            ""
        ]
        if !packet.claims.isEmpty {
            lines.append("## 观点 Claim")
            lines.append("")
            for c in packet.claims {
                lines.append("- [\(c.status.rawValue)] \(c.text) (\(c.tStart ?? 0)–\(c.tEnd ?? 0)s)")
            }
            lines.append("")
        }
        if !packet.methods.isEmpty {
            lines.append("## 方法 Method")
            lines.append("")
            for m in packet.methods {
                lines.append("- [\(m.status.rawValue)] \(m.title) (\(m.tStart ?? 0)–\(m.tEnd ?? 0)s)")
            }
            lines.append("")
        }
        if !packet.entities.isEmpty {
            lines.append("## 实体 Entity")
            lines.append("")
            for e in packet.entities {
                lines.append("- [\(e.status.rawValue)] \(e.type) \(e.nameSrc)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

/// 第九十九关：星标深抽失败提示 + 所属集。
struct ExtractStarBanner: Equatable {
    let episodeID: String
    let text: String

    /// 只有当前集自己的提示才显示。
    func text(for episodeID: String) -> String? {
        self.episodeID == episodeID ? displayText : nil
    }

    /// 消费者界面文案：不暴露「深抽」等内部术语；星标已写入成功，
    /// 确实没有可用要点时才说明「已星标，暂时无法生成要点」。
    static let starredSuccess = "已星标"
    static let starredButPointsUnavailable = "已星标，暂时无法生成要点"
    static let starSaveFailed = "星标未保存，请稍后再试"

    var displayText: String {
        let misleading = [
            "无译稿，无法深抽。请先完成听译。",
            ExtractDisplay.missingLiveKeySummary,
            "真模型抽取尚未接线",
            "已星标。这集暂时不能深抽。",
        ]
        if misleading.contains(text) || text.contains("深抽") {
            return Self.starredButPointsUnavailable
        }
        return text
    }
}
