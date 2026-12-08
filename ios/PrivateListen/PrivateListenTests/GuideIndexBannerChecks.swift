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

        // 点段已读出、之后成片 / 译稿核实失败：保留原「跳转已停用」文案（不回归）。
        check("decoded + 后续核实失败 → 保留「本集索引或成片尚无法核实，跳转已停用。」",
              GuideIndexBanner.message(index: .decoded, laterVerificationFailed: true)
                == "本集索引或成片尚无法核实，跳转已停用。")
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

        // 提炼包未就绪时，refusal 先返回「提炼尚未就绪或已过期」（不是本关要改的口径）。
        if var stale = loadPacket(root.appendingPathComponent("absent")) {
            stale.status = .stale
            let rows = PointListening.rows(packet: stale, index: nil)
            check("absent + 提炼包 stale → 小标签仍为「提炼尚未就绪或已过期」",
                  !rows.isEmpty && rows.allSatisfy {
                      PointListening.refusal(row: $0, index: nil, packet: stale, episodeID: stale.workId,
                                             audioHash: nil, duration: 0, seekableLines: []) == "提炼尚未就绪或已过期"
                  })
        } else {
            check("absent 导读包可解码", false)
        }

        if failures.isEmpty {
            print("GuideIndexBannerChecks: all passed")
        } else {
            print("GuideIndexBannerChecks: \(failures.count) failed")
            exit(1)
        }
    }
}
