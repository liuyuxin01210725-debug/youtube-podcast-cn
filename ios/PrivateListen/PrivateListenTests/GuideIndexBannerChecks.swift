import Foundation

/// 第四十八关：导读页顶部状态提示。三组夹具（fixtures/guide-index-banner）：
/// 无点段 / 点段文件在但 App 严格 Codable 读不出 / 正常可读点段。
/// 前两组须输出同一句「无可读点段，回退导读」提示，且 rows 相同；正常可读组无提示，rows 来自点段。
/// 镜像 ExtractDetailSection：packet = ExtractPacketDecoding（extract.json → extract.live.json），
/// index = GuideIndexBanner.readIndex（verify() 调用的同一函数），banner = GuideIndexBanner.message，
/// rows = PointListening.rows(packet:index:)。
/// `swiftc -parse-as-library`：ExtractionModels / ExtractSchemaMap / ExtractDisplay / MockExtractor /
/// PointListening（+ 其 PlayerReading 依赖）/ GuideIndexBanner 和本文件。
@main
struct GuideIndexBannerChecks {
    struct Outcome {
        var state: GuideIndexBanner.IndexReadState
        var banner: String?
        var rows: [String]
        var showable: Bool
    }

    static func evaluate(_ dir: URL) -> Outcome {
        var packet: ExtractionPacket?
        for name in ["extract.json", "extract.live.json"] {
            if let d = try? Data(contentsOf: dir.appendingPathComponent(name)),
               let p = ExtractPacketDecoding.decode(d) { packet = p; break }
        }
        let (state, index) = GuideIndexBanner.readIndex(at: dir.appendingPathComponent(PointListening.indexFileName))
        let banner = GuideIndexBanner.message(index: state)
        let rows = packet.map { PointListening.rows(packet: $0, index: index).map(\.viewpointText) } ?? []
        let showable = packet.map(ExtractDisplay.isShowable) ?? false
        return Outcome(state: state, banner: banner, rows: rows, showable: showable)
    }

    /// 第四十九关：导读页每条目前的小标签。镜像 ExtractDetailSection.refusal(_:)（本集可用时）：
    /// PointListening.refusal(row:index:packet:...)，index 为 verify() 装入的那份（GuideIndexBanner.readIndex）。
    static func loadPacket(_ dir: URL) -> ExtractionPacket? {
        for name in ["extract.json", "extract.live.json"] {
            if let d = try? Data(contentsOf: dir.appendingPathComponent(name)),
               let p = ExtractPacketDecoding.decode(d) { return p }
        }
        return nil
    }

    static func rowLabels(_ dir: URL) -> [String?] {
        guard let packet = loadPacket(dir) else { return [] }
        let (_, index) = GuideIndexBanner.readIndex(at: dir.appendingPathComponent(PointListening.indexFileName))
        return PointListening.rows(packet: packet, index: index).map { row in
            PointListening.refusal(row: row, index: index, packet: packet, episodeID: packet.workId,
                                   audioHash: nil, duration: 0, seekableLines: [])
        }
    }

    static func main() {
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool) {
            if ok { print("ok  \(name)") } else { failures.append(name); print("FAIL \(name)") }
        }

        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "fixtures/guide-index-banner")
        let absent = evaluate(root.appendingPathComponent("absent"))
        let unreadable = evaluate(root.appendingPathComponent("unreadable"))
        let readable = evaluate(root.appendingPathComponent("readable"))

        for (name, o) in [("absent", absent), ("unreadable", unreadable), ("readable", readable)] {
            print("fixture \(name): state=\(o.state) banner=\(o.banner ?? "-") rows=\(o.rows)")
        }

        let unified = "尚无可用点段索引，以下仅供阅读。"
        // 第五十四关：点段已读出、后续核实失败的导读顶部句。
        let laterFailPlain = "本集暂时无法确认，暂不支持跳听"

        check("absent: 无 point-listen.json → absent", absent.state == .absent)
        check("unreadable: 文件在但严格 Codable 读不出 → presentUnreadable", unreadable.state == .presentUnreadable)
        check("readable: 严格 Codable 读出 → decoded", readable.state == .decoded)

        check("absent: 提示 = 温和统一文案", absent.banner == unified)
        check("unreadable: 提示 = 温和统一文案", unreadable.banner == unified)
        check("absent 与 unreadable 提示一致", absent.banner == unreadable.banner)
        check("absent / unreadable 导读页可见（有可展示导读包）", absent.showable && unreadable.showable)
        check("absent 与 unreadable 导读 rows 相同且非空", absent.rows == unreadable.rows && !absent.rows.isEmpty)

        check("readable: 无顶部提示", readable.banner == nil)
        check("readable: rows 来自点段（v1..v5，index_include=false 的 greeting 不列）",
              readable.rows == [
                "跳播应从成片的秒数落点开始，连续越过本条终点。",
                "短播三至五秒退出，续听卡是否指向刚才跳到的本集？",
                "在同一集再次点另一句，播放头应随新落点继续前进。",
                "缺少成片绑定时只能阅读观点，不能凭字幕时间猜测跳转。",
                "末十五秒内点击不等于完成，实际播放后仍沿用原完成规则。",
              ])

        // 点段已读出、之后成片 / 译稿核实失败：第五十四关起为人话「本集暂时无法确认，暂不支持跳听」。
        check("decoded + 后续核实失败 → 「本集暂时无法确认，暂不支持跳听」（第五十四关）",
              GuideIndexBanner.message(index: .decoded, laterVerificationFailed: true)
                == laterFailPlain)
        check("absent / unreadable 即使标记后续核实失败也不换成吓人句",
              GuideIndexBanner.message(index: .absent, laterVerificationFailed: true) == unified
                && GuideIndexBanner.message(index: .presentUnreadable, laterVerificationFailed: true) == unified)

        // 旧的两套口吻不再出现在导读页顶部提示。
        check("统一文案不含「成片绑定」「无法核实」",
              !unified.contains("成片绑定") && !unified.contains("无法核实"))

        // 第四十九关：条目小标签在「无可读点段」时与顶部提示同口径。
        let label = "尚无可用点段索引"
        let absentLabels = rowLabels(root.appendingPathComponent("absent"))
        let unreadableLabels = rowLabels(root.appendingPathComponent("unreadable"))
        let readableLabels = rowLabels(root.appendingPathComponent("readable"))
        for (name, labels) in [("absent", absentLabels), ("unreadable", unreadableLabels), ("readable", readableLabels)] {
            print("row labels \(name): \(labels.map { $0 ?? "-" })")
        }
        check("absent: 每条目前小标签 = 「尚无可用点段索引」",
              !absentLabels.isEmpty && absentLabels.allSatisfy { $0 == label })
        check("unreadable: 每条目前小标签 = 「尚无可用点段索引」",
              !unreadableLabels.isEmpty && unreadableLabels.allSatisfy { $0 == label })
        check("absent 与 unreadable 小标签一致", absentLabels == unreadableLabels)
        check("小标签是顶部提示的前半句（同口径）",
              GuideIndexBanner.noReadablePoints == label + "，以下仅供阅读。")
        check("readable: 小标签不出现「尚无可用点段索引」（点段已读出）",
              !readableLabels.isEmpty && !readableLabels.contains(label))
        check("index == nil 时 refusal 不再返回旧「尚无成片绑定索引」",
              PointListening.noReadablePointsLabel == label
                && !(absentLabels + unreadableLabels).contains("尚无成片绑定索引"))

        // 提炼包未就绪时，refusal 先于 index 判断；第五十关起该分支小标签为「本集暂不支持跳听」。
        if var stale = loadPacket(root.appendingPathComponent("absent")) {
            stale.status = .stale
            let rows = PointListening.rows(packet: stale, index: nil)
            check("absent + 提炼包 stale → 小标签为「本集暂不支持跳听」（第五十关）",
                  !rows.isEmpty && rows.allSatisfy {
                      PointListening.refusal(row: $0, index: nil, packet: stale, episodeID: stale.workId,
                                             audioHash: nil, duration: 0, seekableLines: []) == "本集暂不支持跳听"
                  })
        } else {
            check("absent 导读包可解码", false)
        }

        // 第五十关：导读页条目小标签其余 refusal 分支按「整集 / 单条」两套人话口径。
        // 用 readable 夹具（点段 + 导读包一致）+ 与点段句轴对齐的可 seek 译稿句，逐个分支改坏一个条件。
        do {
            let dir = root.appendingPathComponent("readable")
            let packet0 = loadPacket(dir)!
            let (_, index0) = GuideIndexBanner.readIndex(at: dir.appendingPathComponent(PointListening.indexFileName))
            let index0u = index0!
            let rows0 = PointListening.rows(packet: packet0, index: index0u)
            let lines: [PlayerReading.Line] = index0u.viewpoints.compactMap { vp in
                guard let span = vp.span, let a = vp.tStart, let b = vp.tEnd else { return nil }
                return PlayerReading.Line(id: vp.id, displayText: span, originalText: nil, start: a, end: b, isSeekable: true)
            }
            let audio = index0u.audioSHA256
            let dur = 90.0
            func label(_ row: ListenViewpoint, index: PointListenIndex? = nil, useNilIndex: Bool = false,
                       packet: ExtractionPacket? = nil, audioHash: String? = nil, duration: Double? = nil,
                       seekable: [PlayerReading.Line]? = nil, current: String? = nil) -> String? {
                PointListening.refusal(row: row, index: useNilIndex ? nil : (index ?? index0u),
                                       packet: packet ?? packet0, episodeID: packet0.workId,
                                       audioHash: audioHash ?? audio, duration: duration ?? dur,
                                       seekableLines: seekable ?? lines, currentTranscriptHash: current)
            }
            let ep = PointListening.episodeNotJumpableLabel
            let one = PointListening.rowNotJumpableLabel
            let r0 = rows0[0]
            check("第五十关 对照：readable + 对齐句轴 + 成片哈希 → 首条可跳（小标签为 ▶ 时间）", label(r0) == nil)
            check("第五十关 对照：readable 所有条目可跳", rows0.allSatisfy { label($0) == nil })

            // 整集类
            var stale = packet0; stale.status = .stale
            check("第五十关 1 提炼包 stale → 整集「\(ep)」", label(r0, packet: stale) == ep)
            check("第五十关 2 index == nil → 仍「尚无可用点段索引」（四十九，不变）",
                  label(r0, useNilIndex: true) == "尚无可用点段索引")
            var otherPacket = index0u; otherPacket.packetId = "some-other-packet"
            check("第五十关 3 点段不属于当前提炼包 → 整集「\(ep)」", label(r0, index: otherPacket) == ep)
            var oldHash = index0u; oldHash.transcriptHash = "0000000000000000"
            check("第五十关 4 点段译稿版本 ≠ 提炼包 → 整集「\(ep)」", label(r0, index: oldHash) == ep)
            check("第五十关 4b 点段译稿版本 ≠ 当前译稿 → 整集「\(ep)」",
                  label(r0, current: "1111111111111111") == ep)
            var axis = index0u; axis.timeline = "source.seconds"
            check("第五十关 5 点段不是中文成片秒轴 → 整集「\(ep)」", label(r0, index: axis) == ep)
            var dup = index0u; dup.viewpoints[1].id = dup.viewpoints[0].id
            check("第五十关 6 点段条目标识重复 → 整集「\(ep)」", label(r0, index: dup) == ep)
            check("第五十关 7 成片音频哈希不同 → 整集「\(ep)」",
                  label(r0, audioHash: String(repeating: "a", count: 64)) == ep)
            check("第五十关 8 成片时长无效 → 整集「\(ep)」", label(r0, duration: 0) == ep)
            check("第五十关 12 无可 seek 译稿句 → 整集「\(ep)」", label(r0, seekable: []) == ep)

            // 单条类：同一集其它条目仍可跳
            var noStart = index0u
            let i0 = noStart.viewpoints.firstIndex(of: r0)!
            noStart.viewpoints[i0].tStart = nil
            let noStartRow = noStart.viewpoints[i0]
            check("第五十关 9 本条无起点 → 单条「\(one)」", label(noStartRow, index: noStart) == one)
            var badStart = index0u; badStart.viewpoints[i0].tStart = -1
            check("第五十关 10a 本条起点无效 → 单条「\(one)」",
                  label(badStart.viewpoints[i0], index: badStart) == one)
            check("第五十关 10b 本条起点超出成片 → 单条「\(one)」", label(r0, duration: 1) == one)
            var badRange = index0u; badRange.viewpoints[i0].tEnd = badRange.viewpoints[i0].tStart
            check("第五十关 11a 本条时间范围无效 → 单条「\(one)」",
                  label(badRange.viewpoints[i0], index: badRange) == one)
            var endOver = index0u; endOver.viewpoints[i0].tEnd = 200
            check("第五十关 11b 本条终点超出成片 → 单条「\(one)」",
                  label(endOver.viewpoints[i0], index: endOver) == one)
            // 首条对应的译稿句整体后移 5 秒（同 id 行）；PlayerReading.Line 起止为 fileprivate，故重建。
            let movedLines: [PlayerReading.Line] = index0u.viewpoints.compactMap { vp in
                guard let span = vp.span, let a = vp.tStart, let b = vp.tEnd else { return nil }
                let shift = vp.id == r0.id ? 5.0 : 0.0
                return PlayerReading.Line(id: vp.id, displayText: span, originalText: nil,
                                          start: a + shift, end: b + shift, isSeekable: true)
            }
            check("第五十关 13 本条对不上成片译稿句（句子被挪走）→ 单条「\(one)」",
                  label(r0, seekable: movedLines) == one)
            check("第五十关 13 同集其它条目仍可跳",
                  rows0.dropFirst().allSatisfy { label($0, seekable: movedLines) == nil })

            // 旧技术口吻不再由 refusal 返回
            let oldWords = ["提炼尚未就绪或已过期", "索引不属于当前提炼包", "索引译稿版本已过期",
                            "索引不是中文成片秒轴", "索引条目标识无效", "成片音频绑定未通过",
                            "成片时长尚未核实", "本条暂无成片起点", "本条起点无效", "本条起点超出成片",
                            "本条时间范围无效", "本条终点超出成片", "暂无可核对的成片译稿句轴",
                            "本条未绑定成片译稿句子"]
            check("第五十关 新小标签是人话：不含 索引/绑定/提炼包/秒轴/句轴/校验",
                  [ep, one].allSatisfy { t in
                      ["索引", "绑定", "提炼包", "秒轴", "句轴", "校验"].allSatisfy { !t.contains($0) } })
            check("第五十关 新小标签 = 「本集暂不支持跳听」/「本条暂不支持跳听」",
                  ep == "本集暂不支持跳听" && one == "本条暂不支持跳听" && !oldWords.contains(ep))
        }

        // 第五十一关：本集不可用（episode.unavailableReason != nil）时，导读页顶部不再说「尚无可用点段索引」。
        // 镜像 ExtractDetailSection：indexURL = unavailable ? nil : publishedAsset(...)；
        // verify() 在 loaded == nil 时 verificationError = GuideIndexBanner.message(index:state, episodeUnavailable:)。
        do {
            let unavailableTop = "本集暂时无法播放，以下仅供阅读。"
            for fixture in ["absent", "unreadable", "readable"] {
                let dir = root.appendingPathComponent(fixture)
                let packet = loadPacket(dir)!
                for epUnavailable in [false, true] {
                    let indexURL: URL? = epUnavailable ? nil : dir.appendingPathComponent(PointListening.indexFileName)
                    let (state, loaded) = GuideIndexBanner.readIndex(at: indexURL)
                    let top: String? = loaded == nil
                        ? GuideIndexBanner.message(index: state, episodeUnavailable: epUnavailable)
                        : GuideIndexBanner.message(index: .decoded)
                    print("第五十一关 fixture=\(fixture) episodeUnavailable=\(epUnavailable) 顶部=\(top ?? "-")")
                    if epUnavailable {
                        check("第五十一关 \(fixture) + 本集不可用 → 顶部「\(unavailableTop)」", top == unavailableTop)
                        check("第五十一关 \(fixture) + 本集不可用 → 顶部不再说「尚无可用点段索引」",
                              !(top ?? "").contains("尚无可用点段索引"))
                    }
                }
            }
            check("第五十一关 本集可用 + 无点段 → 顶部仍「尚无可用点段索引，以下仅供阅读。」（四十八不变）",
                  GuideIndexBanner.message(index: .absent, episodeUnavailable: false) == unified
                    && GuideIndexBanner.message(index: .presentUnreadable) == unified)
            check("第五十一关 本集可用 + 点段已读出后续核实失败 → 顶部跳听失败句（第五十四关人话）",
                  GuideIndexBanner.message(index: .decoded, laterVerificationFailed: true)
                    == laterFailPlain)
            check("第五十一关 本集可用 + 点段已读出 → 无顶部提示",
                  GuideIndexBanner.message(index: .decoded) == nil)
        }

        // 第五十二关：导读页跳听被拒顶部提示 与 播放页精选跳转被拒提示，共用 PointListening.changedFinalAudioCannotJumpHere。
        do {
            let shared = PointListening.changedFinalAudioCannotJumpHere
            print("第五十二关 共用「成片已变化」句=\(shared)")
            check("第五十二关 共用句 = 「成片已变化，暂时无法跳到这里」", shared == "成片已变化，暂时无法跳到这里")
            check("第五十二关 共用句不再说「或无法定位」/「请重新打开本集核对」/「该精选」",
                  !shared.contains("或无法定位") && !shared.contains("请重新打开本集核对") && !shared.contains("精选"))
            check("第五十二关 与五十一顶部「本集暂时无法播放」不同句（跳听被拒 ≠ 本集不可播）",
                  shared != GuideIndexBanner.episodeUnavailable)
        }

        // 第五十四关：点段已读出、后续核实失败时的导读顶部句改人话。
        do {
            let later = GuideIndexBanner.indexVerifiedButAudioUnverified
            print("第五十四关 后续核实失败顶部句=\(later)")
            check("第五十四关 后续核实失败句 = 「本集暂时无法确认，暂不支持跳听」", later == laterFailPlain)
            check("第五十四关 不再有「索引」「核实」「停用」",
                  !later.contains("索引") && !later.contains("核实") && !later.contains("停用"))
            check("第五十四关 与五十一顶部「本集暂时无法播放，以下仅供阅读。」、五十二「成片已变化…」不同句",
                  later != GuideIndexBanner.episodeUnavailable && later != PointListening.changedFinalAudioCannotJumpHere)
            check("第五十四关 与五十关整集小标签「本集暂不支持跳听」同口径（同以「暂不支持跳听」收尾）",
                  later.hasSuffix("暂不支持跳听") && PointListening.episodeNotJumpableLabel.hasSuffix("暂不支持跳听"))
        }

        if failures.isEmpty {
            print("GuideIndexBannerChecks: all passed")
        } else {
            print("GuideIndexBannerChecks: \(failures.count) failed")
            exit(1)
        }
    }
}
