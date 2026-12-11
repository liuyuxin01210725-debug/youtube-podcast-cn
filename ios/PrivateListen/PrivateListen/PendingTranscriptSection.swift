import SwiftUI

/// 第五十六关：字幕页「待核稿」区三句改人话（去掉「校验 / 绑定」）。只换字：读取、失败分类与重试逻辑不变。
/// 旧字：「正在校验稿件与音频…」/「稿件与本集音频的绑定校验失败。」/「重新校验」。
struct PendingTranscriptSection: View {
    let episodeID: String
    let audioURL: URL
    let reference: PendingTranscriptReference
    var isTextReading: Bool = false

    @State private var result: Result<PendingTranscript, PendingTranscript.ReadFailure>?
    @State private var attempt = 0
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("试听稿")
                .font(WarmPaperFont.sectionHeader())
                .foregroundStyle(WarmPaperColor.inkPrimary)
            switch result {
            case nil:
                Text("正在读取试听稿…")
                    .font(.system(size: 14))
                    .foregroundStyle(WarmPaperColor.inkSecondary)
            case .failure(let reason):
                Text(reason == .unavailable ? "缺少稿件或配套文件，暂时无法读取。" : (isTextReading ? "试听稿与本篇音频对不上，暂时无法显示。" : "试听稿与本集音频对不上，暂时无法显示。"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重新读取") { attempt += 1 }
                    .font(.subheadline)
            case .success(let transcript):
                Text("\(transcript.segments.count) 段 · \(range(transcript.start, transcript.end))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                DisclosureGroup("阅读分段稿", isExpanded: $expanded) {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(transcript.segments) { segment in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(range(segment.start, segment.end))
                                    .font(WarmPaperFont.timecode())
                                    .foregroundStyle(WarmPaperColor.inkSecondary)
                                Text(segment.text)
                                    .font(WarmPaperFont.readingBody())
                                    .foregroundStyle(WarmPaperColor.inkPrimary)
                                    .lineSpacing(6)
                            }
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: attempt) {
            result = nil
            let reader = Task.detached(priority: .utility) { [episodeID, audioURL, reference] in
                PendingTranscript.read(id: episodeID, audioURL: audioURL, reference: reference)
            }
            let checked = await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled else { return }
            result = checked
        }
    }

    private func range(_ start: Double, _ end: Double) -> String {
        "\(start.formatted(.number))–\(end.formatted(.number)) 秒"
    }
}
