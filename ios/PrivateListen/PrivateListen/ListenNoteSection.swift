import SwiftUI

@MainActor
final class ListenNoteDraft: ObservableObject {
    @Published var quote: EpisodeSentenceQuoteDraft?
    @Published var draftText: String = ""
    @Published var tags: [String] = []
    @Published var loadedEpisodeId: String?
    @Published var commitTask: Task<Void, Never>?
    @Published var saveFailed: Bool = false
    @Published var editedDraft: Bool = false
    @Published var sentenceThought: String = ""

    func leave(store: ListenNoteStore) {
        commitTask?.cancel()
        commitTask = nil
        guard let id = loadedEpisodeId, editedDraft, !store.isReadOnly else { return }
        saveFailed = !store.saveDraft(episodeId: id, text: draftText, tags: tags)
        editedDraft = saveFailed
    }

    func saveQuote(_ quote: EpisodeSentenceQuoteDraft, save: (String) -> Bool) -> Bool {
        guard let merged = ListenNoteSentenceDraftPolicy.mergedDraft(
            existing: draftText, quote: quote, thought: sentenceThought
        ) else { return false }
        commitTask?.cancel()
        saveFailed = !save(merged)
        guard !saveFailed else { return false }
        editedDraft = false
        draftText = merged
        sentenceThought = ""
        return true
    }
}


/// 播放页「听后感」：输入极简（单一多行框）；价值在写完后的下游动作卡。
struct ListenNoteSection: View {
    static let editorScrollID = "listenNoteEditor"

    static func defaultHideDownstream(isTextReading: Bool) -> Bool {
        isTextReading
    }

    static func showsLibraryRelateCard(isTextReading: Bool) -> Bool {
        !isTextReading
    }

    let episodeId: String
    let isFinished: Bool
    var isTextReading: Bool = false
    var recordsOnOpen = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var draft: ListenNoteDraft
    @Binding var isEditing: Bool
    @Binding var pendingSentenceQuote: EpisodeSentenceQuoteDraft?
    @EnvironmentObject private var listenNotes: ListenNoteStore
    @EnvironmentObject private var library: LibraryStore

    private var draftText: String {
        get { draft.draftText }
        nonmutating set { draft.draftText = newValue }
    }
    private var tags: [String] {
        get { draft.tags }
        nonmutating set { draft.tags = newValue }
    }
    private var loadedEpisodeId: String? {
        get { draft.loadedEpisodeId }
        nonmutating set { draft.loadedEpisodeId = newValue }
    }
    private var commitTask: Task<Void, Never>? {
        get { draft.commitTask }
        nonmutating set { draft.commitTask = newValue }
    }
    @State private var savedFlash = false
    /// 第七十五关：清除成功后的闪示显示「已清除」，保存成功仍显示「已保存至本机」。
    @State private var flashCleared = false
    private var saveFailed: Bool {
        get { draft.saveFailed }
        nonmutating set { draft.saveFailed = newValue }
    }
    /// 第七十七关：最近一次失败是清除（显示「听后感清除失败」），否则是保存（「听后感保存失败」）。
    @State private var clearFailed = false
    @State private var confirmClear = false
    @State private var hideDownstream = false
    @State private var insightSaved = false
    @State private var libraryHit: ListenNoteDownstream.LibraryHit?
    @State private var libraryChecked = false
    private var editedDraft: Bool {
        get { draft.editedDraft }
        nonmutating set { draft.editedDraft = newValue }
    }
    /// Bumped on load / episode switch so the editor reveals the end of a long note.
    @State private var revealEndToken = 0
    private var sentenceThought: String {
        get { draft.sentenceThought }
        nonmutating set { draft.sentenceThought = newValue }
    }
    @FocusState private var sentenceThoughtFocused: Bool

    init(
        episodeId: String,
        isFinished: Bool,
        isTextReading: Bool = false,
        recordsOnOpen: Bool = true,
        draft: ListenNoteDraft,
        isEditing: Binding<Bool>,
        pendingSentenceQuote: Binding<EpisodeSentenceQuoteDraft?> = .constant(nil)
    ) {
        self.episodeId = episodeId
        self.isFinished = isFinished
        self.isTextReading = isTextReading
        self.recordsOnOpen = recordsOnOpen
        self.draft = draft
        self._isEditing = isEditing
        self._pendingSentenceQuote = pendingSentenceQuote
        self._hideDownstream = State(initialValue: Self.defaultHideDownstream(isTextReading: isTextReading))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if listenNotes.shouldShowFinishedPrompt(episodeId: episodeId, isFinished: isFinished) {
                finishedPrompt
            }

            HStack(alignment: .firstTextBaseline) {
                Text("听后感")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WarmPaperColor.inkPrimary)
                Spacer(minLength: 0)
                if listenNotes.isReadOnly {
                    Text("只读")
                        .font(.system(size: 12))
                        .foregroundStyle(WarmPaperColor.inkSecondary)
                } else if saveFailed {
                    Text(clearFailed ? "听后感清除失败" : "听后感保存失败")
                        .font(.system(size: 12))
                        .foregroundStyle(WarmPaperColor.accentPrimary)
                } else if savedFlash {
                    Text(flashCleared ? "已清除" : "已保存至本机")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(WarmPaperColor.inkTertiary)
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                        .accessibilityLabel(flashCleared ? "听后感已清除" : "听后感已保存")
                }
            }
            if listenNotes.isReadOnly {
                Text("听后感读取或写入受限，原文件已保留。")
                    .font(.footnote)
                Button("重新读取") { listenNotes.reload() }
                    .font(.footnote)
            }

            if let quote = pendingSentenceQuote, !listenNotes.isReadOnly {
                sentenceDraftCard(quote)
            }

            // 单一多行白纸轻输入卡：placeholder 即引导；移除系统键盘听写说明书
            ZStack(alignment: .topLeading) {
                if ListenNote.trimmed(draftText).isEmpty {
                    Text(isTextReading ? "这篇对你真正想记住的是什么？" : "这期对你真正想记住的是什么？")
                        .font(.system(size: 16))
                        .lineSpacing(6)
                        .foregroundStyle(WarmPaperColor.inkTertiary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 16)
                        .accessibilityIdentifier("player.listenNote.placeholder")
                        .allowsHitTesting(false)
                }
                // Fixed height + UITextView: scrolls the full body inside the player ScrollView,
                // and reopens / first-focuses at the end so append is safe.
                ListenNoteEditor(
                    text: Binding(get: { draftText }, set: {
                        editedDraft = true
                        draftText = $0
                    }),
                    revealEndToken: revealEndToken,
                    isEditable: !listenNotes.isReadOnly
                ) { editing in
                    if isEditing, !editing {
                        commitNow(flash: true)
                    }
                    isEditing = editing
                }
                .frame(minHeight: 132, maxHeight: 180)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .accessibilityLabel("听后感")
            }
            .background(WarmPaperColor.bgSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(WarmPaperColor.cardBorder, lineWidth: 1)
            )

            if hasDraftContent && !listenNotes.isReadOnly {
                HStack {
                    Spacer(minLength: 0)
                    Button("清除听后感", role: .destructive) {
                        confirmClear = true
                    }
                    .font(.footnote)
                }
            }

            if hasDraftContent && !listenNotes.isReadOnly {
                if hideDownstream {
                    // 文字类默认收起「写完之后」，但仍保留可展开入口（不含库内关联）。
                    Button {
                        hideDownstream = false
                        UIEventLog.note("listen_note_downstream_expand", episodeId: episodeId)
                    } label: {
                        HStack {
                            Text("写完之后")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Text("展开")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("展开写完之后")
                } else {
                    downstreamCards
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: loadFromStore)
        .onChange(of: episodeId) { _, _ in
            commitTask?.cancel()
            _ = commit()
            loadFromStore()
            savedFlash = false
            hideDownstream = Self.defaultHideDownstream(isTextReading: isTextReading)
            sentenceThoughtFocused = false
        }
        .onChange(of: pendingSentenceQuote?.id) { _, newID in
            if newID == nil { sentenceThought = "" }
            sentenceThoughtFocused = newID != nil
        }
        .onChange(of: draftText) { _, _ in scheduleCommit() }
        .onChange(of: listenNotes.isReadOnly) { _, isReadOnly in
            commitTask?.cancel()
            if !isReadOnly && !editedDraft && pendingSentenceQuote == nil {
                loadedEpisodeId = nil
                loadFromStore()
            }
        }
        .onAppear {
            if recordsOnOpen, listenNotes.shouldShowFinishedPrompt(episodeId: episodeId, isFinished: isFinished) {
                listenNotes.markPromptShown(episodeId: episodeId)
            }
        }
        .confirmationDialog(
            "清除这期听后感？",
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button("清除", role: .destructive) {
                commitTask?.cancel()
                guard listenNotes.clear(episodeId: episodeId) else {
                    saveFailed = true
                    clearFailed = true
                    return
                }
                saveFailed = false
                clearFailed = false
                editedDraft = false
                draftText = ""
                tags = []
                libraryHit = nil
                libraryChecked = false
                insightSaved = false
                UIEventLog.note("listen_note_clear", episodeId: episodeId)
                flashSaved(cleared: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅本机删除这期听后感。")
        }
    }

    // MARK: - Sentence quote draft（须本人明确保存，绝不自动写人生星图）

    private func sentenceDraftCard(_ quote: EpisodeSentenceQuoteDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 8))
            actions {
                Text("对这句留一句")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button("取消") {
                    sentenceThought = ""
                    sentenceThoughtFocused = false
                    pendingSentenceQuote = nil
                }
                .font(.subheadline)
                .accessibilityIdentifier("player.listenNote.sentenceDraft.cancel")
                Button("保存") {
                    saveSentenceQuoteDraft(quote)
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("player.listenNote.sentenceDraft.save")
            }

            VStack(alignment: .leading, spacing: 2) {
                if let time = quote.timeLabel, !time.isEmpty {
                    Text(time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(quote.quoteText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextField("写下这句让你想到什么（可留空仅保留引用）", text: $draft.sentenceThought, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .focused($sentenceThoughtFocused)
                .accessibilityIdentifier("player.listenNote.sentenceDraft.editor")

            Text(isTextReading ? "点「保存」后写入本篇听后感；未经本人确认，不会写入人生星图。" : "点「保存」后写入本集听后感；未经本人确认，不会写入人生星图。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.listenNote.sentenceDraft")
    }

    private func saveSentenceQuoteDraft(_ quote: EpisodeSentenceQuoteDraft) {
        guard loadedEpisodeId == episodeId, !listenNotes.isReadOnly, pendingSentenceQuote?.id == quote.id else { return }
        clearFailed = false
        guard draft.saveQuote(quote, save: { text in
            listenNotes.saveDraft(episodeId: episodeId, text: text, tags: tags)
        }) else { return }
        if !saveFailed {
            revealEndToken += 1
            sentenceThoughtFocused = false
            pendingSentenceQuote = nil
            flashSaved(cleared: false)
            refreshDownstream(writeInsightIfNeeded: true)
        }
    }

    // MARK: - Downstream（最多 2 卡）

    @ViewBuilder
    private var downstreamCards: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("写完之后")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("收起") {
                    hideDownstream = true
                    UIEventLog.note("listen_note_downstream_dismiss", episodeId: episodeId)
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            if Self.showsLibraryRelateCard(isTextReading: isTextReading) {
                // 卡 1：库内关联 或 诚实「暂无」
                libraryRelateCard
            }

            // 卡 2：记一笔给后续（insights sidecar）
            insightCard

            // 极轻：标待回看（只加 tag，不占「动作卡」名额以外的视觉重量）
            if !tags.contains(where: { $0 == "待回看" }) {
                Button {
                    editedDraft = true
                    tags = ListenNote.normalizeTags(tags + ["待回看"])
                    commitNow(flash: true)
                    UIEventLog.note(
                        "listen_note_tag_add",
                        episodeId: episodeId,
                        fields: ["tag": "待回看"]
                    )
                } label: {
                    Text("标待回看")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                Text("已标 · 待回看")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onAppear { refreshDownstream(writeInsightIfNeeded: recordsOnOpen) }
        .onChange(of: draftText) { _, _ in
            // 文案变了：重新匹配；insights 在 commit 时写
            libraryChecked = false
            refreshDownstream(writeInsightIfNeeded: false)
        }
    }

    @ViewBuilder
    private var libraryRelateCard: some View {
        if let hit = resolvedLibraryHit, let ep = library.episodes.first(where: { $0.id == hit.episodeId }) {
            VStack(alignment: .leading, spacing: 6) {
                Text("库内关联")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(hit.rationaleZh)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                NavigationLink(value: ep) {
                    HStack(spacing: 10) {
                        WarmPaperArtwork(episode: ep, size: 36, cornerRadius: 7, showsInnerBorder: false)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ep.listenerTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text("点开查看 · 库内已有")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("库内关联 \(ep.listenerTitle)")
                .simultaneousGesture(TapGesture().onEnded {
                    UIEventLog.note(
                        "listen_note_library_hit_open",
                        episodeId: episodeId,
                        fields: [
                            "to_episode_id": hit.episodeId,
                            "source": hit.source,
                        ]
                    )
                })
            }
        } else if libraryChecked {
            Text("暂无库内关联")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("暂无库内关联")
        }
    }

    private var insightCard: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: insightSaved ? "checkmark.circle.fill" : "tray.and.arrow.down")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(insightSaved ? "已留给后续关联" : "记一笔给后续")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !insightSaved {
                Button("写下") {
                    commitTask?.cancel()
                    guard commit() else { return }
                    insightSaved = ListenNoteDownstream.writeInsight(episodeId: episodeId, noteText: draftText) != nil
                    if insightSaved { flashSaved() }
                }
                .font(.caption.weight(.semibold))
            }
        }
        .accessibilityLabel(insightSaved ? "已留给后续关联" : "记一笔给后续")
    }

    private var resolvedLibraryHit: ListenNoteDownstream.LibraryHit? {
        libraryHit
    }

    private func refreshDownstream(writeInsightIfNeeded: Bool) {
        let text = ListenNote.trimmed(draftText)
        guard !text.isEmpty else {
            libraryHit = nil
            libraryChecked = false
            insightSaved = false
            return
        }
        if !libraryChecked {
            libraryHit = ListenNoteDownstream.findLibraryHit(
                currentEpisodeId: episodeId,
                noteText: text,
                ownedEpisodes: library.episodes,
                noteLookup: { listenNotes.note(for: $0) }
            )
            libraryChecked = true
            if recordsOnOpen || editedDraft {
                if let hit = libraryHit {
                    UIEventLog.note(
                        "listen_note_library_hit",
                        episodeId: episodeId,
                        fields: [
                            "to_episode_id": hit.episodeId,
                            "source": hit.source,
                        ]
                    )
                } else {
                    UIEventLog.note("listen_note_library_miss", episodeId: episodeId)
                }
            }
        }
        if writeInsightIfNeeded {
            if ListenNoteDownstream.insight(for: episodeId) != nil {
                insightSaved = true
            } else {
                _ = ListenNoteDownstream.writeInsight(episodeId: episodeId, noteText: text)
                insightSaved = true
            }
        } else if ListenNoteDownstream.insight(for: episodeId) != nil {
            insightSaved = true
        }
    }

    // MARK: - Prompt / load / commit

    private var finishedPrompt: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lightbulb")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("听完了 · 留下一句？")
                    .font(.subheadline.weight(.semibold))
                Text(isTextReading ? "写完后可留给后续。" : "写完后可看库内关联或留给后续。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("以后") {
                listenNotes.dismissPrompt(episodeId: episodeId)
            }
            .font(.caption.weight(.semibold))
        }
        .padding(12)
        .background(WarmPaperColor.bgSubtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("听完轻提示：留下听后感，或点以后关闭")
    }

    private var hasDraftContent: Bool {
        !ListenNote.trimmed(draftText).isEmpty || !tags.isEmpty
    }

    private func loadFromStore() {
        guard loadedEpisodeId != episodeId else { return }
        if loadedEpisodeId != nil { draft.leave(store: listenNotes) }
        loadedEpisodeId = episodeId
        editedDraft = false
        saveFailed = false
        clearFailed = false
        if let n = listenNotes.note(for: episodeId) {
            draftText = ListenNoteDownstream.mergedDisplayText(headline: n.headline, body: n.body)
            tags = n.tags
            insightSaved = ListenNoteDownstream.insight(for: episodeId) != nil
            libraryChecked = false
            if n.hasContent {
                refreshDownstream(writeInsightIfNeeded: false)
            }
            if ListenNoteEditorPolicy.shouldRevealEndOnLoad(text: draftText) {
                revealEndToken += 1
            }
        } else {
            draftText = ""
            tags = []
            libraryHit = nil
            libraryChecked = false
            insightSaved = false
            revealEndToken += 1
        }
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        guard editedDraft, !listenNotes.isReadOnly else { return }
        commitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            _ = commit()
        }
    }

    private func commitNow(flash: Bool) {
        commitTask?.cancel()
        guard editedDraft, !listenNotes.isReadOnly else { return }
        guard commit() else { return }
        if flash { flashSaved() }
        if hasDraftContent {
            // 保存后刷新下游 + 自动写 insights
            libraryChecked = false
            refreshDownstream(writeInsightIfNeeded: true)
        }
    }

    private func commit() -> Bool {
        guard let loadedEpisodeId else { return false }
        guard !listenNotes.isReadOnly else { return false }
        guard editedDraft else { return true }
        let saved = listenNotes.saveDraft(episodeId: loadedEpisodeId, text: draftText, tags: tags)
        saveFailed = !saved
        clearFailed = false
        if saved { editedDraft = false }
        return saved
    }

    private func flashSaved(cleared: Bool = false) {
        flashCleared = cleared
        withAnimation(.easeInOut(duration: 0.15)) {
            savedFlash = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            withAnimation(.easeInOut(duration: 0.25)) {
                savedFlash = false
            }
        }
    }
}
