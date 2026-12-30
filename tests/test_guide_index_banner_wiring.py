#!/usr/bin/env python3
"""第四十八关：导读页顶部状态提示接线检查（无 swiftc 的 Linux 也能跑）。

Swift 行为检查见 `make test-guide-index-banner`（GuideIndexBannerChecks，三组夹具）。
这里锁住源码接线：
  - ExtractDetailSection.verify() 通过 GuideIndexBanner 决定顶部提示，不再内联旧两套文案；
  - 无点段 / 点段读不出 → GuideIndexBanner.noReadablePoints；
  - 点段已读出、之后成片/译稿核实失败 → 保留原「跳转已停用」句；
  - 三组夹具齐全。
  - 第四十九关：导读页每条目前的小标签 `PointListening.refusal` 在 index == nil（无可读点段）时
    返回 `PointListening.noReadablePointsLabel`（「暂不支持跳听」），顶部提示由它拼出，二者同口径；
    App 源码不再有「尚无成片绑定索引」。
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
APP = REPO_ROOT / "ios/PrivateListen/PrivateListen"
DETAIL = APP / "ExtractDetailSection.swift"
BANNER = APP / "GuideIndexBanner.swift"
FIXTURES = REPO_ROOT / "fixtures/guide-index-banner"

UNIFIED = "暂不支持跳听，以下仅供阅读。"
OLD_ABSENT = "尚无成片绑定索引，以下仅供阅读。"
OLD_LABEL = "尚无成片绑定索引"
LABEL = "暂不支持跳听"
POINT_LISTENING = APP / "PointListening.swift"
# 第五十四关起的人话；旧句「本集索引或成片尚无法核实，跳转已停用。」
LATER_FAIL = "本集暂时无法确认，暂不支持跳听"
LATER_FAIL_OLD = "本集索引或成片尚无法核实，跳转已停用。"


def verify_body(src: str) -> str:
    start = src.index("private func verify(_ expectedSource: Source) async {")
    end = src.index("\n    }\n", start)
    return src[start:end]


class GuideIndexBannerWiring(unittest.TestCase):
    def test_render_paths_use_memory_and_actions_recheck_the_file(self):
        chrome = (APP / "EpisodePlayerChromeView.swift").read_text()
        player = PLAYER.read_text()
        for src, allowed in ((chrome, ["private func valid("]), (player, ["private func performPolicySeek(", "private func watchReading("])):
            for name in allowed:
                start = src.index(name)
                end = src.index("\n    }", start)
                self.assertIn("episode.isPlayableNow", src[start:end])
                src = src[:start] + src[end:]
            self.assertNotIn("episode.isPlayableNow", src)
            self.assertNotIn("audio.isCurrent", src)
        along = (APP / "ListenAlongSection.swift").read_text()
        self.assertIn("if isVisible {", along)
        self.assertIn("ListenAlongCaptureButton(clock: player.clock", along)
        self.assertIn("isAudioPlayable: availability.isPlayable", player)
        self.assertNotIn("episode.isPlayableNow", DETAIL.read_text())

    def test_scrub_cancels_on_disable_interruption_or_media_change(self):
        chrome = (APP / "EpisodePlayerChromeView.swift").read_text()
        progress = chrome.split("private struct PlayerProgressSection:", 1)[1].split("private struct WarmPaperScrubber:", 1)[0]
        for key in ("episode.mediaKey", "page", "transportDisabled"):
            self.assertIn(".onChange(of: " + key + ")", progress)
        self.assertIn("if disabled { cancelScrub() }", progress)
        self.assertIn("onCancel: cancelScrub", progress)
        self.assertIn(".onDisappear(perform: cancelScrub)", progress)
        scrubber = chrome.split("private struct WarmPaperScrubber:", 1)[1].split("struct EpisodeTabBar:", 1)[0]
        self.assertIn("touch: $state.touch", progress)
        self.assertIn("touch.cancel()", chrome.split("struct PlayerScrubState {", 1)[1].split("private struct PlayerProgressSection:", 1)[0])
        self.assertIn("switch touch.change(disabled: disabled)", scrubber)
        self.assertIn("case .ignore: return", scrubber)
        self.assertIn("guard touch.end(disabled: disabled) else { onCancel?(); return }", scrubber)
        self.assertRegex(scrubber, r"if !touching \{\s+cancelDrag\(\)\s+touch = \.idle")
        self.assertIn("if disabled { cancelDrag() }", scrubber)
        self.assertIn(".onDisappear(perform: cancelDrag)", scrubber)
        self.assertEqual(scrubber.count("onEditingChanged(false)"), 1)

    def test_banner_constants(self) -> None:
        src = BANNER.read_text(encoding="utf-8")
        self.assertIn(
            f'static let noReadablePoints = PointListening.noReadablePointsLabel + "，以下仅供阅读。"',
            src,
        )
        self.assertIn(f'static let indexVerifiedButAudioUnverified = "{LATER_FAIL}"', src)
        # 两种「无可读点段」同一分支返回统一文案。
        self.assertRegex(src, r"case \.absent, \.presentUnreadable:\s*\n\s*return noReadablePoints")

    def test_view_uses_banner_helper(self) -> None:
        body = verify_body(DETAIL.read_text(encoding="utf-8"))
        self.assertIn("GuideIndexBanner.readIndex(at: indexURL)", body)
        # 第五十一关：同一调用多传 episodeUnavailable（本集不可用优先）。
        self.assertRegex(
            body,
            r"verificationError = GuideIndexBanner\.message\(\s*"
            r"index: indexState,\s*episodeUnavailable: episode\.unavailableReason != nil,\s*"
            r"isTextReading: episode\.isTextReading\s*\)",
        )
        self.assertRegex(
            body,
            r"verificationError = GuideIndexBanner\.message\(\s*"
            r"index: \.decoded,\s*laterVerificationFailed: true,\s*"
            r"isTextReading: episode\.isTextReading\s*\)",
        )
        self.assertNotIn(OLD_ABSENT, body)
        self.assertNotIn(LATER_FAIL, body)

    def test_old_absent_wording_gone_from_app(self) -> None:
        hits = [
            p for p in APP.rglob("*.swift")
            if OLD_ABSENT in p.read_text(encoding="utf-8")
        ]
        self.assertEqual(hits, [], f"旧提示仍在: {hits}")

    def test_row_label_shares_banner_prefix(self) -> None:
        src = POINT_LISTENING.read_text(encoding="utf-8")
        self.assertIn(f'static let noReadablePointsLabel = "{LABEL}"', src)
        # index == nil 分支返回共享常量，而不是内联旧「成片绑定」小标签。
        self.assertIn("guard let index else { return noReadablePointsLabel }", src)
        self.assertTrue(UNIFIED.startswith(LABEL))

    def test_old_label_gone_from_app(self) -> None:
        hits = [
            p for p in APP.rglob("*.swift")
            if OLD_LABEL in p.read_text(encoding="utf-8")
        ]
        self.assertEqual(hits, [], f"旧小标签仍在: {hits}")

    def test_guide_item_label_uses_refusal(self) -> None:
        # 整页已有失效提示时不逐行重复，单条失败仍需说明且禁用跳转。
        src = DETAIL.read_text(encoding="utf-8")
        start = src.index("struct GuideTimelineRow: View, Equatable {")
        body = src[start:]
        self.assertIn("let reason = item.refusalReason", body)
        self.assertIn("if let label = item.timeLabel", body)
        self.assertIn("Text(label)", body)
        hot = src[src.index("private struct PointListenTimeline"):src.index("private struct Source:")]
        for call in ("refusal(", "PointListening.guideRows", "PointListening.jumpableCount", "assetVersion(", "transcriptVersion("):
            self.assertNotIn(call, hot)
        pane = PLAYER.read_text(encoding="utf-8")
        pane = pane[pane.index("private struct EpisodeGuidePane: View {"):]
        self.assertIn("LazyVStack(alignment: .leading, spacing: 0)", pane)
        self.assertIn("ExtractDetailSection(", pane)
        self.assertNotIn("VStack(alignment: .leading, spacing: 20)", pane)
        self.assertIn("PointListening.buildGuideSnapshot(", src)
        factory = POINT_LISTENING.read_text().split("static func buildGuideSnapshot(", 1)[1]
        self.assertIn("PointListening.refusal(", factory)
        self.assertIn("guideRows(", factory)
        self.assertIn("jumpableCount(", factory)
        self.assertIn("} else if let reason, showRefusalReason {", body)
        self.assertIn("showRefusalReason: packet.status != .stale && verificationError == nil", src)
        self.assertIn(".disabled(reason != nil || playbackJumpBlocked)", body)
        self.assertIn("Text(reason)", body)

    def test_fixtures(self) -> None:
        self.assertFalse((FIXTURES / "absent/point-listen.json").exists())
        self.assertTrue((FIXTURES / "absent/extract.json").exists())
        self.assertTrue((FIXTURES / "unreadable/point-listen.json").exists())
        self.assertTrue((FIXTURES / "readable/point-listen.json").exists())
        # 无点段与读不出两组用同一份导读，rows 才能直接对比。
        self.assertEqual(
            (FIXTURES / "absent/extract.json").read_bytes(),
            (FIXTURES / "unreadable/extract.json").read_bytes(),
        )
        bad = json.loads((FIXTURES / "unreadable/point-listen.json").read_text(encoding="utf-8"))
        # App ListenViewpoint.indexInclude 是 Bool?；字符串 "false" 让严格 Codable 整体解码失败。
        self.assertTrue(any(isinstance(v.get("index_include"), str) for v in bad["viewpoints"]))
        good = json.loads((FIXTURES / "readable/point-listen.json").read_text(encoding="utf-8"))
        self.assertTrue(all(not isinstance(v.get("index_include"), str) for v in good["viewpoints"]))


OLD_TECHNICAL_LABELS = [
    "提炼尚未就绪或已过期", "索引不属于当前提炼包", "索引译稿版本已过期", "索引不是中文成片秒轴",
    "索引条目标识无效", "成片音频绑定未通过", "成片时长尚未核实", "本条暂无成片起点", "本条起点无效",
    "本条起点超出成片", "本条时间范围无效", "本条终点超出成片", "暂无可核对的成片译稿句轴",
    "本条未绑定成片译稿句子",
]


def refusal_body(src: str) -> str:
    start = src.index("    static func refusal(\n")
    end = src.index("    private static func isHex(", start)
    return src[start:end]


class GuideRowLabelPlainWordsFiftieth(unittest.TestCase):
    """第五十关：导读页条目小标签其余 refusal 分支按「整集 / 单条」两套人话口径。"""

    def test_constants(self) -> None:
        src = POINT_LISTENING.read_text(encoding="utf-8")
        self.assertIn('static let episodeNotJumpableLabel = "本集暂不支持跳听"', src)
        self.assertIn('static let rowNotJumpableLabel = "本条暂不支持跳听"', src)

    def test_refusal_returns_only_plain_labels(self) -> None:
        body = refusal_body(POINT_LISTENING.read_text(encoding="utf-8"))
        returned = re.findall(r"return ([A-Za-z]+|\"[^\"]*\")", body)
        # 只允许 nil、四十九的「暂不支持跳听」、第五十的整集 / 单条两句。
        allowed = {"nil", "noReadablePointsLabel", "episodeNotJumpableLabel", "rowNotJumpableLabel"}
        self.assertTrue(returned, "refusal 没有 return？")
        self.assertEqual(set(returned) - allowed, set(), f"refusal 仍返回其它字符串: {returned}")
        # 分支数不变（只换字，不增删判定）。
        self.assertEqual(body.count("guard "), 16)

    def test_old_technical_labels_gone_from_app_sources(self) -> None:
        # 只看 App 源码；测试文件里保留旧词是为了断言它们不再出现。
        ios = APP
        hits = []
        for p in ios.rglob("*.swift"):
            text = p.read_text(encoding="utf-8")
            for w in OLD_TECHNICAL_LABELS:
                if f'"{w}"' in text:
                    hits.append((str(p.relative_to(REPO_ROOT)), w))
        self.assertEqual(hits, [], f"旧技术口吻小标签仍被引用: {hits}")

    def test_display_site_unchanged(self) -> None:
        # 小标签仍只在导读页条目上方由 refusal 决定（四十九已核）；本关不动显示位置。
        src = DETAIL.read_text(encoding="utf-8")
        self.assertIn("let reason = item.refusalReason", src)


class GuideBannerEpisodeUnavailableFiftyFirst(unittest.TestCase):
    """第五十一关：本集不可用时导读页顶部提示。"""

    def test_banner_constant_and_priority(self) -> None:
        src = BANNER.read_text(encoding="utf-8")
        self.assertIn('static let episodeUnavailable = "本集暂时无法播放，以下仅供阅读。"', src)
        self.assertIn('static let textReadingEpisodeUnavailable = "本篇暂时无法播放，以下仅供阅读。"', src)
        self.assertRegex(
            src,
            r"if episodeUnavailable \{\s*return isTextReading \? Self\.textReadingEpisodeUnavailable : Self\.episodeUnavailable\s*\}",
        )

    def test_index_url_nil_when_episode_unavailable(self) -> None:
        # 现象来源：本集不可用时 indexURL 为 nil → readIndex 得 absent。
        src = DETAIL.read_text(encoding="utf-8")
        start = src.index("var indexURL: URL? {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("guard episode.unavailableReason == nil else { return nil }", body)

    def test_shared_unavailable_enum_unchanged(self) -> None:
        # 共用枚举（资料库行 / 播放器错误区 / 导读小标签）不在第五十一关改动范围；
        # 第五十三关只换其展示字，case 名不变。
        src = (APP / "Episode.swift").read_text(encoding="utf-8")
        self.assertIn('case audio = "', src)
        self.assertIn('case revision = "', src)


PLAYER = APP / "PlayerView.swift"
UI_TESTS = REPO_ROOT / "ios/PrivateListen/PrivateListenUITests"
CHANGED_AUDIO_NEW = "内容已变化，暂时无法跳到这里"
CHANGED_AUDIO_OLD = [
    "成片已变化或无法定位，请重新打开本集核对。",
    "成片已变化，无法跳到该精选",
    "成片已变化，请重新打开本集核对",
]


class ChangedFinalAudioCopyFiftySecond(unittest.TestCase):
    """第五十二关：导读页与播放页「成片已变化」两句统一为共用常量。"""

    def test_shared_constant(self) -> None:
        src = POINT_LISTENING.read_text(encoding="utf-8")
        self.assertIn(f'static let changedFinalAudioCannotJumpHere = "{CHANGED_AUDIO_NEW}"', src)

    def test_guide_top_uses_shared_constant(self) -> None:
        src = DETAIL.read_text(encoding="utf-8")
        self.assertIn(
            "if let error = verificationError ?? (jumpRefused ? PointListening.changedFinalAudioCannotJumpHere : nil) {",
            src,
        )

    def test_player_pick_refusal_uses_shared_constant(self) -> None:
        src = PLAYER.read_text(encoding="utf-8")
        start = src.index("private func jumpToPick(")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("pickRefusalMessage = PointListening.changedFinalAudioCannotJumpHere", body)

    def test_current_refusal_nil_transcript_uses_shared_constant(self) -> None:
        src = POINT_LISTENING.read_text(encoding="utf-8")
        start = src.index("    static func currentRefusal(")
        body = src[start:src.index("\n    }\n", start)]
        self.assertRegex(body, r"guard let transcript else \{\s*return changedFinalAudioCannotJumpHere\s*\}")

    def test_old_changed_audio_wording_gone(self) -> None:
        hits = []
        for root in (APP, UI_TESTS):
            for p in root.rglob("*.swift"):
                text = p.read_text(encoding="utf-8")
                for w in CHANGED_AUDIO_OLD:
                    # 注释里记录旧句不算；只看字符串字面量。
                    for line in text.splitlines():
                        if f'"{w}"' in line and not line.lstrip().startswith("//"):
                            hits.append((str(p.relative_to(REPO_ROOT)), w))
        self.assertEqual(hits, [], f"旧「成片已变化」句仍是字面量: {hits}")


EPISODE = APP / "Episode.swift"
UNAVAILABLE_NEW = {"audio": "本集音频暂不可用", "revision": "本集版本暂时无法确认"}
UNAVAILABLE_OLD = ["当前音轨缺失或校验失败", "节目版本无法验证"]


class UnavailableReasonPlainWordsFiftyThird(unittest.TestCase):
    """第五十三关：共用枚举 Episode.UnavailableReason 展示字改人话。"""

    def test_enum_raw_values(self) -> None:
        src = EPISODE.read_text(encoding="utf-8")
        for case, text in UNAVAILABLE_NEW.items():
            self.assertIn(f'case {case} = "{text}"', src)

    def test_display_sites_still_use_unavailable_label(self) -> None:
        # 三处显示位置不变：均通过 UnavailableReason.label(isTextReading:) / episode.unavailableReasonLabel 分流。
        lib = (APP / "LibraryView.swift").read_text(encoding="utf-8")
        self.assertIn("unavailableLabel: episode.unavailableReason?.label(isTextReading: episode.isTextReading)", lib)
        self.assertIn("segments: [unavailableLabel]", (APP / "LibraryShelf.swift").read_text(encoding="utf-8"))
        chrome = (APP / "EpisodePlayerChromeView.swift").read_text(encoding="utf-8")
        self.assertIn("episode.unavailableReasonLabel ?? currentPlayerError", chrome)
        detail = DETAIL.read_text(encoding="utf-8")
        self.assertIn("unavailableReasonLabel: episode.unavailableReasonLabel", detail)
        self.assertIn("let reason = unavailableReasonLabel ?? PointListening.refusal(", POINT_LISTENING.read_text())

    def test_consistent_with_fifty_first_top(self) -> None:
        top = "本集暂时无法播放"
        banner = BANNER.read_text(encoding="utf-8")
        self.assertIn(f'static let episodeUnavailable = "{top}，以下仅供阅读。"', banner)
        for text in UNAVAILABLE_NEW.values():
            self.assertTrue(text.startswith("本集"), text)
            self.assertIn("暂", text)
            self.assertNotEqual(text, top)

    def test_old_technical_unavailable_wording_gone(self) -> None:
        hits = []
        for root in (APP, UI_TESTS):
            for p in root.rglob("*.swift"):
                for line in p.read_text(encoding="utf-8").splitlines():
                    if line.lstrip().startswith("//"):
                        continue
                    for w in UNAVAILABLE_OLD:
                        if f'"{w}"' in line:
                            hits.append((str(p.relative_to(REPO_ROOT)), w))
        self.assertEqual(hits, [], f"旧技术口吻仍是字面量: {hits}")


if __name__ == "__main__":
    unittest.main()


LATER_FAIL_TECH_WORDS = ["索引", "核实", "停用"]


class GuideLaterFailBannerPlainWordsFiftyFourth(unittest.TestCase):
    """第五十四关：点段已读出、后续成片 / 译稿核实失败时，导读页顶部句改人话。"""

    def test_constant(self) -> None:
        src = BANNER.read_text(encoding="utf-8")
        self.assertIn(f'static let indexVerifiedButAudioUnverified = "{LATER_FAIL}"', src)

    def test_branch_unchanged(self) -> None:
        # 只换字：decoded 且 laterVerificationFailed 才给这句；episodeUnavailable 仍优先。
        src = BANNER.read_text(encoding="utf-8")
        self.assertRegex(
            src,
            r"case \.decoded:\s*\n\s*guard laterVerificationFailed else \{ return nil \}\s*\n\s*return isTextReading \? Self\.textReadingIndexVerifiedButAudioUnverified : Self\.indexVerifiedButAudioUnverified",
        )
        self.assertRegex(
            src,
            r"if episodeUnavailable \{\s*return isTextReading \? Self\.textReadingEpisodeUnavailable : Self\.episodeUnavailable\s*\}",
        )
        body = verify_body(DETAIL.read_text(encoding="utf-8"))
        self.assertRegex(
            body,
            r"verificationError = GuideIndexBanner\.message\(\s*"
            r"index: \.decoded,\s*laterVerificationFailed: true,\s*"
            r"isTextReading: episode\.isTextReading\s*\)",
        )

    def test_plain_words(self) -> None:
        for w in LATER_FAIL_TECH_WORDS:
            self.assertNotIn(w, LATER_FAIL)
        # 与第五十关整集小标签同口径。
        self.assertTrue(LATER_FAIL.endswith("暂不支持跳听"))
        # 与第五十一 / 五十二句不同（分别是本集不可播、成片已变化）。
        self.assertNotEqual(LATER_FAIL, "本集暂时无法播放，以下仅供阅读。")
        self.assertNotEqual(LATER_FAIL, CHANGED_AUDIO_NEW)
        self.assertFalse(LATER_FAIL.endswith("。"))

    def test_old_later_fail_wording_gone(self) -> None:
        hits = []
        for root in (APP, UI_TESTS, REPO_ROOT / "ios/PrivateListen/PrivateListenTests"):
            for p in root.rglob("*.swift"):
                for line in p.read_text(encoding="utf-8").splitlines():
                    if line.lstrip().startswith("//"):
                        continue
                    if f'"{LATER_FAIL_OLD}"' in line:
                        hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"旧「跳转已停用」句仍是字面量: {hits}")


CONTENT_STATUS = APP / "EpisodeContentStatus.swift"
CONTENT_STATUS_OLD = [
    "待核听样（校验失败）", "待核听样·校验失败",
    "版本待核", "版本校验未通过 · 暂不可播",
    "音轨不可用", "暂无可用音频",
]


def content_status_branch(src: str, cond: str) -> str:
    start = src.index(cond)
    end = src.index("\n        }\n", start)
    return src[start:end]


class ContentStatusPlainWordsFiftyFifth(unittest.TestCase):
    """第五十五关：内容状态标签（本集信息弹窗 / 资料库行待核稿徽章）改人话，与第五十三关共用枚举同句。"""

    def test_pending_invalid_branch(self) -> None:
        b = content_status_branch(CONTENT_STATUS.read_text(encoding="utf-8"), "if episode.pendingTranscript == .invalid {")
        self.assertIn('primaryLabel: "试听稿暂时无法读取"', b)
        self.assertIn('listBadgeLabel: "试听稿暂时无法读取"', b)
        self.assertNotIn("校验失败", b)

    def test_revision_branch_uses_shared_enum(self) -> None:
        b = content_status_branch(CONTENT_STATUS.read_text(encoding="utf-8"), "if episode.unavailableReason == .revision {")
        self.assertIn("primaryLabel: Episode.UnavailableReason.revision.label(isTextReading: episode.isTextReading)", b)
        self.assertIn("listBadgeLabel: Episode.UnavailableReason.revision.label(isTextReading: episode.isTextReading)", b)
        self.assertNotIn("校验未通过", b)

    def test_audio_branch_uses_shared_enum(self) -> None:
        b = content_status_branch(CONTENT_STATUS.read_text(encoding="utf-8"), "if episode.unavailableReason == .audio || !(isPlayableNow ?? episode.isPlayableNow) {")
        self.assertIn("primaryLabel: Episode.UnavailableReason.audio.label(isTextReading: episode.isTextReading)", b)
        self.assertIn("listBadgeLabel: Episode.UnavailableReason.audio.label(isTextReading: episode.isTextReading)", b)

    def test_branch_order_unchanged(self) -> None:
        src = CONTENT_STATUS.read_text(encoding="utf-8")
        order = [src.index(c) for c in (
            "if episode.pendingTranscript == .invalid {",
            "if episode.unavailableReason == .revision {",
            "if episode.downloading {",
            "if episode.unavailableReason == .audio || !(isPlayableNow ?? episode.isPlayableNow) {",
            "if episode.pendingTranscript != nil {",
        )]
        self.assertEqual(order, sorted(order))

    def test_display_sites_unchanged(self) -> None:
        player = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        self.assertIn('Text("\\(episode.dateLabel) · \\(status.primaryLabel) · \\(status.detailLabel)")', player)
        lib = (APP / "LibraryView.swift").read_text(encoding="utf-8")
        self.assertIn("EpisodeContentStatus.resolve(episode: episode, isPlayableNow: episode.cachedPlayableAtLoad ?? true).listBadgeLabel", lib)
        self.assertIn("pendingStatusLabel: pendingStatusLabel", lib)
        self.assertIn("segments.append(pendingStatusLabel)", (APP / "LibraryShelf.swift").read_text(encoding="utf-8"))

    def test_old_content_status_wording_gone(self) -> None:
        hits = []
        for root in (APP, UI_TESTS):
            for p in root.rglob("*.swift"):
                for line in p.read_text(encoding="utf-8").splitlines():
                    if line.lstrip().startswith("//"):
                        continue
                    for w in CONTENT_STATUS_OLD:
                        if f'"{w}' in line:
                            hits.append((str(p.relative_to(REPO_ROOT)), w))
        self.assertEqual(hits, [], f"旧内容状态字仍是字面量: {hits}")


PENDING_SECTION = APP / "PendingTranscriptSection.swift"


class PendingTranscriptPlainWordsFiftySixth(unittest.TestCase):
    """第五十六关：字幕页「待核稿」区三句改人话。"""

    def test_new_wording(self) -> None:
        src = PENDING_SECTION.read_text(encoding="utf-8")
        # 第六十七关：字幕页分区「待核稿」→「试听稿」，与第六十四/六十六关同词。
        self.assertIn('Text("正在读取试听稿…")', src)
        self.assertIn('Button("重新读取") { attempt += 1 }', src)
        self.assertIn(
            'Text(reason == .unavailable ? "缺少稿件或配套文件，暂时无法读取。" : (isTextReading ? "试听稿与本篇音频对不上，暂时无法显示。" : "试听稿与本集音频对不上，暂时无法显示。"))',
            src,
        )

    def test_old_wording_gone_from_app(self) -> None:
        hits = []
        for root in (APP, UI_TESTS):
            for p in root.rglob("*.swift"):
                for line in p.read_text(encoding="utf-8").splitlines():
                    if line.lstrip().startswith("//"):
                        continue
                    for w in ("正在校验稿件与音频", "绑定校验失败", '"重新校验"'):
                        if w in line:
                            hits.append((str(p.relative_to(REPO_ROOT)), w))
        self.assertEqual(hits, [], f"旧「校验」句仍在: {hits}")

    def test_read_logic_unchanged(self) -> None:
        src = PENDING_SECTION.read_text(encoding="utf-8")
        self.assertIn("PendingTranscript.read(id: episodeID, audioURL: audioURL, reference: reference)", src)
        self.assertIn(".task(id: attempt)", src)


class DiscoverArticlePastePlainWordsFiftySeventh(unittest.TestCase):
    """第五十七关：发现页「粘贴文章链接」说明与放入后的回执改人话（去掉 DeepSeek / Edge / TTS / Mac / 入队）。"""

    NEW_HINT = "放入收件箱后，会在电脑上抽取正文并加入待处理；默认只记账，不会马上整篇朗读。"
    NEW_NOTE = "文章链接已放入收件箱。之后会在电脑上抽取正文并加入待处理，不会马上整篇朗读。"

    def test_hint(self) -> None:
        src = (APP / "DiscoverView.swift").read_text(encoding="utf-8")
        self.assertIn(f'Text("{self.NEW_HINT}")', src)

    def test_submit_note(self) -> None:
        src = (APP / "LibraryStore.swift").read_text(encoding="utf-8")
        self.assertIn(f'message = "{self.NEW_NOTE}"', src)
        # 非文章分享的回执见第五十八关。
        self.assertIn('message = "已放入收件箱。之后会在电脑上开始转换。"', src)

    def test_no_model_or_tts_in_app_literals(self) -> None:
        hits = []
        for p in APP.rglob("*.swift"):
            for line in p.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                if re.search(r'"[^"]*(DeepSeek|TTS|整篇 TTS)[^"]*"', line):
                    hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"App 可见字仍有模型名 / TTS: {hits}")


class NonArticleInboxReceiptPlainWordsFiftyEighth(unittest.TestCase):
    """第五十八关：非文章分享放入收件箱的回执（主 App 分享入口 + 选库后补写暂存分享）改人话，去掉「Mac」「监听」。"""

    NEW = "已放入收件箱。之后会在电脑上开始转换。"
    OLD = "已放入收件箱。Mac 上的监听会开始转换。"

    def test_both_receipts_use_new_words(self) -> None:
        src = (APP / "LibraryStore.swift").read_text(encoding="utf-8")
        self.assertEqual(src.count(f'message = "{self.NEW}"'), 2)

    def test_article_receipt_unchanged(self) -> None:
        src = (APP / "LibraryStore.swift").read_text(encoding="utf-8")
        self.assertIn('message = "文章链接已放入收件箱。之后会在电脑上抽取正文并加入待处理，不会马上整篇朗读。"', src)

    def test_old_wording_gone(self) -> None:
        hits = []
        for root in (APP, REPO_ROOT / "ios/PrivateListen/Shared", REPO_ROOT / "ios/PrivateListen/ShareExtension"):
            for p in root.rglob("*.swift"):
                for line in p.read_text(encoding="utf-8").splitlines():
                    if line.lstrip().startswith("//"):
                        continue
                    if self.OLD in line or re.search(r'"[^"]*监听[^"]*"', line):
                        hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"旧回执 / 「监听」仍在: {hits}")


class GuidePendingEmptyPlainWordsFiftyNinth(unittest.TestCase):
    """第五十九关：导读页待核听样空态说明改人话，去掉「成片导读」；与同块标题「本集导读尚未生成」同说「导读」。"""

    NEW = "试听稿暂时没有导读，可切回「字幕」查看试听稿。"  # 第六十六关：与六十四关同词「试听稿」
    OLD = "待核听样暂不提供成片导读，可切回「字幕」查看待核稿。"

    def test_new_words_and_title(self) -> None:
        src = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        self.assertIn(f'"{self.NEW}"', src)
        self.assertIn('episode.isTextReading ? "本篇导读尚未生成" : "本集导读尚未生成"', src)

    def test_pending_branch_unchanged(self) -> None:
        src = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        start = src.index('Text(episode.isTextReading ? "本篇导读尚未生成" : "本集导读尚未生成")')
        block = src[start - 200:start + 800]
        self.assertIn("if episode.pendingTranscript != nil {", block)
        self.assertIn('.accessibilityIdentifier("player.guide.pending")', block)

    def test_old_wording_gone(self) -> None:
        hits = []
        for p in (REPO_ROOT / "ios").rglob("*.swift"):
            for line in p.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                if self.OLD in line or "成片导读" in line:
                    hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"旧空态句 / 「成片导读」仍在: {hits}")


class PlayerErrorRetryPlainWordsSixtieth(unittest.TestCase):
    """第六十关：播放器错误区重试按钮「重新检查」→「重新读取」，与第五十六关字幕页待核稿区、听中/听后感区重试按钮同词。"""

    def test_button_uses_reread(self) -> None:
        src = (APP / "EpisodePlayerChromeView.swift").read_text(encoding="utf-8")
        self.assertIn('Button("重新读取", action: onRetry)', src)
        self.assertNotIn('Button("重新检查"', src)

    def test_button_action_unchanged(self) -> None:
        src = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        self.assertRegex(src, r"onRetry: \{\s*library\.reload\(\)\s*openEpisode\(force: true\)\s*\}")

    def test_other_reread_buttons_unchanged(self) -> None:
        for name in ("PendingTranscriptSection.swift", "ListenNoteSection.swift", "ListenAlongSection.swift"):
            src = (APP / name).read_text(encoding="utf-8")
            self.assertIn('Button("重新读取")', src, name)


class InboxWaitingComputerPlainWordsSixtyFirst(unittest.TestCase):
    """第六十一关：资料库收件箱行状态默认分支「等待 Mac」→「等待电脑」，与第五十八关收件箱回执「之后会在电脑上开始转换」同说「电脑」。"""

    SHARED = REPO_ROOT / "ios/PrivateListen/Shared"

    def test_default_status_label_uses_computer(self) -> None:
        src = (self.SHARED / "InboxDrop.swift").read_text(encoding="utf-8")
        self.assertIn('default: return "等待电脑"', src)
        for label in ("正在转换", "转换失败", "已经收过", "已发布"):
            self.assertIn(f'return "{label}"', src, label)

    def test_status_mapping_unchanged(self) -> None:
        src = (self.SHARED / "InboxDrop.swift").read_text(encoding="utf-8")
        for raw, label in (("queued", "正在转换"), ("failed", "转换失败"), ("duplicate", "已经收过"), ("published", "已发布")):
            self.assertIn(f'case "{raw}": return "{label}"', src, raw)

    def test_no_mac_in_app_literals(self) -> None:
        hits = []
        for root in (APP, self.SHARED, REPO_ROOT / "ios/PrivateListen/ShareExtension"):
            for p in root.rglob("*.swift"):
                for line in p.read_text(encoding="utf-8").splitlines():
                    if line.lstrip().startswith("//"):
                        continue
                    if re.search(r'"[^"]*Mac[^"]*"', line):
                        hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"App 可见字仍有「Mac」: {hits}")


class ResumePositionErrorPlainWordsSixtySecond(unittest.TestCase):
    """第六十二关：恢复上次播放位置失败的错误句里「请重新检查音频」→「请点「重新读取」」，指向同块下方第六十关按钮「重新读取」。"""

    NEW = 'self.errorText = "未能恢复上次播放位置，请点「重新读取」。"'
    OLD = "请重新检查音频"

    def test_error_sentence_points_to_reread_button(self) -> None:
        src = (APP / "PlayerModel.swift").read_text(encoding="utf-8")
        self.assertEqual(src.count(self.NEW), 1)
        chrome = (APP / "EpisodePlayerChromeView.swift").read_text(encoding="utf-8")
        # 第一百一十八关起：错误区经 currentPlayerError 门控 isCurrent；本集恢复位置失败仍可见。
        block = chrome[chrome.index("if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {"):]
        # 第九十七关起：按钮在 unavailableReason == nil 闸内；恢复位置失败属 player.errorText，仍应可见。
        self.assertIn("if episode.unavailableReason == nil {", block[:800])
        self.assertIn('Button("重新读取", action: onRetry)', block[:800])

    def test_retry_then_error_logic_unchanged(self) -> None:
        src = (APP / "PlayerModel.swift").read_text(encoding="utf-8")
        i = src.index(self.NEW)
        block = src[i - 500:i + 200]
        self.assertIn("if allowRetry {", block)
        self.assertIn("self.seekToResumePoint(start, generation: generation, seekID: seekID, allowRetry: false)", block)
        self.assertIn("self.resumeSeekInFlight = false", block)
        self.assertIn("self.playWhenReady = false", block)

    def test_old_wording_gone_and_sibling_unchanged(self) -> None:
        hits = []
        for p in (REPO_ROOT / "ios").rglob("*.swift"):
            for line in p.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                if self.OLD in line:
                    hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"旧句「请重新检查音频」仍在: {hits}")
        src = (APP / "PlayerModel.swift").read_text(encoding="utf-8")
        self.assertIn('self.errorText = "未能定位到这一段，请点「重新读取」。"', src)

class PointSeekErrorPlainWordsSixtyThird(unittest.TestCase):
    """第六十三关：点段定位失败错误句「请重新打开音频」→「请点「重新读取」」，与同屏第六十关按钮「重新读取」、第六十二关恢复位置失败句同词。"""

    NEW = '未能定位到这一段，请点「重新读取」。'
    OLD = '请重新打开音频'
    ASSIGN = 'self.errorText = "未能定位到这一段，请点「重新读取」。"'

    def test_error_sentence_points_to_reread_button(self) -> None:
        src = (APP / "PlayerModel.swift").read_text(encoding="utf-8")
        self.assertEqual(src.count(self.ASSIGN), 1)
        self.assertEqual(src.count(self.NEW), 2)  # 报错赋值 + 成功后清错比对
        chrome = (APP / "EpisodePlayerChromeView.swift").read_text(encoding="utf-8")
        # 第一百一十八关起：错误区经 currentPlayerError 门控 isCurrent；本集点段定位失败仍可见。
        block = chrome[chrome.index("if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {"):]
        # 第九十七关起：按钮在 unavailableReason == nil 闸内；点段定位失败属 player.errorText，仍应可见。
        self.assertIn("if episode.unavailableReason == nil {", block[:800])
        self.assertIn('Button("重新读取", action: onRetry)', block[:800])

    def test_seek_fail_logic_unchanged(self) -> None:
        src = (APP / "PlayerModel.swift").read_text(encoding="utf-8")
        i = src.index(self.ASSIGN)
        block = src[i - 450:i + 280]
        self.assertIn("self.playWhenReady = false", block)
        self.assertIn("self.player.pause()", block)
        self.assertIn("self.isPlaying = false", block)
        self.assertIn("self.updateNowPlaying()", block)
        self.assertIn(f'if self.errorText == "{self.NEW}"', block)
        self.assertIn("self.errorText = nil", block)

    def test_old_wording_gone(self) -> None:
        hits = []
        for p in (REPO_ROOT / "ios").rglob("*.swift"):
            for line in p.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                if self.OLD in line:
                    hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"旧句「请重新打开音频」仍在: {hits}")

class ContentStatusPlainWordsSixtyFourth(unittest.TestCase):
    """第六十四关：内容状态「来源待核」「未人审」「待核听样*」与播放器待核听样标签改人话；只换字，不改分支与显示条件。"""

    STATUS = APP / "EpisodeContentStatus.swift"
    CHROME = APP / "EpisodePlayerChromeView.swift"

    def test_status_labels_plain(self) -> None:
        src = self.STATUS.read_text(encoding="utf-8")
        self.assertIn('let reviewText = "尚未人工核对"', src)
        self.assertIn('primaryLabel: "来源未确认"', src)
        self.assertIn('listBadgeLabel: "来源未确认"', src)
        self.assertIn('primaryLabel: "试听稿"', src)
        self.assertIn('listBadgeLabel: "试听稿"', src)
        self.assertIn('primaryLabel: "试听稿暂时无法读取"', src)
        self.assertIn('listBadgeLabel: "试听稿暂时无法读取"', src)
        self.assertIn(r'detailLabel: "中文原音 · 机器转写 · \(reviewText)"', src)
        self.assertIn(r'detailLabel: "机器转写 · \(reviewText)"', src)

    def test_player_pending_label_aligned(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertIn('Text("中文原音 · 机器转写 · 尚未人工核对")', src)
        self.assertNotIn("中文原音／自动识别／未人审", src)

    def test_no_internal_words_in_runtime_literals(self) -> None:
        hits = []
        for path in (self.STATUS, self.CHROME):
            for line in path.read_text(encoding="utf-8").splitlines():
                s = line.lstrip()
                if s.startswith("//") or s.startswith("///"):
                    continue
                if any(w in line for w in ("待核", "人审", "自动识别")):
                    hits.append(f"{path.name}:{line.strip()}")
        self.assertEqual(hits, [], f"运行时字面量仍有内部词: {hits}")

    def test_branch_order_and_pending_condition_unchanged(self) -> None:
        src = self.STATUS.read_text(encoding="utf-8")
        order = [src.index(c) for c in (
            "if episode.pendingTranscript == .invalid {",
            "if episode.unavailableReason == .revision {",
            "if episode.downloading {",
            "if episode.unavailableReason == .audio || !(isPlayableNow ?? episode.isPlayableNow) {",
            "if episode.pendingTranscript != nil {",
        )]
        self.assertEqual(order, sorted(order))
        chrome = self.CHROME.read_text(encoding="utf-8")
        self.assertIn("if episode.pendingTranscript != nil {", chrome)

class DiscoverLensPlainWordsSixtyFifth(unittest.TestCase):
    """第六十五关：发现页副标题与未选提示去掉内部词「透镜」，只换字；不改 lens 选择逻辑与 DiscoverCatalog。"""

    VIEW = APP / "DiscoverView.swift"
    NEW_SUB = "按主题听，不按网红货架。人和节目都挂在主题下。"
    OLD_SUB = "人与节目挂在透镜里。"
    NEW_HINT = "选一个主题"
    OLD_HINT = "选一个主题透镜"

    def test_subtitle_and_hint_plain(self) -> None:
        src = self.VIEW.read_text(encoding="utf-8")
        self.assertIn(f'Text("{self.NEW_SUB}")', src)
        self.assertIn(f'Text("{self.NEW_HINT}")', src)
        self.assertNotIn(self.OLD_SUB, src)
        self.assertNotIn(self.OLD_HINT, src)

    def test_no_lens_word_in_discover_view_literals(self) -> None:
        hits = []
        for line in self.VIEW.read_text(encoding="utf-8").splitlines():
            s = line.lstrip()
            if s.startswith("//") or s.startswith("///"):
                continue
            if "透镜" in line and '"' in line:
                hits.append(line.strip())
        self.assertEqual(hits, [], f"DiscoverView 可见字仍有「透镜」: {hits}")

    def test_selection_logic_unchanged(self) -> None:
        src = self.VIEW.read_text(encoding="utf-8")
        self.assertIn("ForEach(DiscoverCatalog.lenses)", src)
        self.assertIn("selected = lens", src)
        self.assertIn("selected = DiscoverCatalog.lenses.first", src)
        self.assertIn("lensDetail(lens)", src)


class GuidePendingEmptyShitingPlainWordsSixtySixth(unittest.TestCase):
    """第六十六关：导读页试听稿空态说明去掉「待核听样 / 待核稿」，与第六十四关「试听稿」同词；只换字，不改切回字幕与显示条件。"""

    NEW = "试听稿暂时没有导读，可切回「字幕」查看试听稿。"
    OLD = "待核听样暂时没有导读，可切回「字幕」查看待核稿。"

    def test_new_words_and_title(self) -> None:
        src = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        self.assertEqual(src.count(f'"{self.NEW}"'), 1)
        self.assertIn('Text(episode.isTextReading ? "本篇导读尚未生成" : "本集导读尚未生成")', src)

    def test_no_daihe_in_guide_pending_block(self) -> None:
        src = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        start = src.index('Text(episode.isTextReading ? "本篇导读尚未生成" : "本集导读尚未生成")')
        end = src.index('.accessibilityIdentifier("player.guide.pending")', start)
        block = src[start:end]
        for line in block.splitlines():
            if line.lstrip().startswith("//"):
                continue
            self.assertNotIn("待核", line, line.strip())

    def test_pending_branch_unchanged(self) -> None:
        src = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        start = src.index('Text(episode.isTextReading ? "本篇导读尚未生成" : "本集导读尚未生成")')
        block = src[start - 200:start + 800]
        self.assertIn("if episode.pendingTranscript != nil {", block)
        self.assertIn('.accessibilityIdentifier("player.guide.pending")', block)

    def test_old_wording_gone(self) -> None:
        hits = []
        for p in (REPO_ROOT / "ios").rglob("*.swift"):
            for line in p.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                if self.OLD in line or "待核听样暂时没有导读" in line:
                    hits.append(str(p.relative_to(REPO_ROOT)))
        self.assertEqual(hits, [], f"旧空态句仍在: {hits}")


class PendingTranscriptSectionShitingPlainWordsSixtySeventh(unittest.TestCase):
    """第六十七关：字幕页分区「待核稿」三句改「试听稿」，与第六十四/六十六关同词；只换字，不改读取、失败分类与重试逻辑。"""

    NEW_TITLE = '            Text("试听稿")\n'
    NEW_LOADING = 'Text("正在读取试听稿…")'
    NEW_MISMATCH = 'Text(reason == .unavailable ? "缺少稿件或配套文件，暂时无法读取。" : (isTextReading ? "试听稿与本篇音频对不上，暂时无法显示。" : "试听稿与本集音频对不上，暂时无法显示。"))'

    def test_new_wording(self) -> None:
        src = PENDING_SECTION.read_text(encoding="utf-8")
        self.assertEqual(src.count(self.NEW_TITLE), 1)
        self.assertIn(self.NEW_LOADING, src)
        self.assertIn(self.NEW_MISMATCH, src)

    def test_no_daihe_in_section_literals(self) -> None:
        hits = []
        for line in PENDING_SECTION.read_text(encoding="utf-8").splitlines():
            s = line.lstrip()
            if s.startswith("//"):
                continue
            if "待核" in line:
                hits.append(line.strip())
        self.assertEqual(hits, [], f"字幕页分区可见字仍有「待核」: {hits}")

    def test_read_and_failure_branches_unchanged(self) -> None:
        src = PENDING_SECTION.read_text(encoding="utf-8")
        self.assertIn(".task(id: attempt)", src)
        self.assertIn("PendingTranscript.read(id: episodeID, audioURL: audioURL, reference: reference)", src)
        self.assertIn("case nil:", src)
        self.assertIn("case .failure(let reason):", src)
        self.assertIn("case .success(let transcript):", src)
        self.assertIn('reason == .unavailable ? "缺少稿件或配套文件，暂时无法读取。"', src)
        self.assertIn('Button("重新读取") { attempt += 1 }', src)
        self.assertIn('DisclosureGroup("阅读分段稿", isExpanded: $expanded)', src)


class LibraryMissingPickerPlainWordsSixtyEighth(unittest.TestCase):
    """第六十八关：资料库提示不再指向 App 内不存在的「选择资料库」按钮（post67 Neon 裁定升项 1）。
    只换字：restore() 书签解析失败后的回落（knownLibraryURL / release）、reload() 本机副本回落、
    分享暂存 pendingShares 与写入收件箱逻辑一律不变。adopt() 失败句只被单测调用，本关不动。"""

    STORE = REPO_ROOT / "ios/PrivateListen/PrivateListen/LibraryStore.swift"
    LIBRARY_VIEW = REPO_ROOT / "ios/PrivateListen/PrivateListen/LibraryView.swift"
    SHARE_EXT = REPO_ROOT / "ios/PrivateListen/ShareExtension/ShareViewController.swift"

    NEW_AUTH = 'message = "iCloud 资料库暂时连不上了。"'
    NEW_WRITE_FAIL = 'message = "没能写入收件箱，请稍后再试。"'
    NEW_NO_FOLDER = 'message = "还没连上「中文播客私人库」，这条链接暂时放不进收件箱。"'
    OLD_AUTH = "iCloud 资料库的授权失效了，请点「选择资料库」重新选中「中文播客私人库」。"
    OLD_WRITE_FAIL = "没能写入收件箱，请重新选择资料库。"
    OLD_NO_FOLDER = "先选择「中文播客私人库」，这条链接会放进收件箱。"

    def test_new_wording(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        self.assertEqual(src.count(self.NEW_AUTH), 1)
        self.assertEqual(src.count(self.NEW_WRITE_FAIL), 1)
        self.assertEqual(src.count(self.NEW_NO_FOLDER), 1)

    def test_old_wording_gone(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        for old in (self.OLD_AUTH, self.OLD_WRITE_FAIL, self.OLD_NO_FOLDER):
            self.assertNotIn(old, src)

    def test_main_app_never_names_missing_picker_button(self) -> None:
        # 主 App 源码（非注释行）不再出现「选择资料库」这颗不存在的按钮名。
        hits = []
        app = REPO_ROOT / "ios/PrivateListen/PrivateListen"
        for path in sorted(app.rglob("*.swift")):
            if path.name.startswith("Debug"):
                continue
            for line in path.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                if "选择资料库" in line:
                    hits.append(f"{path.name}: {line.strip()}")
        self.assertEqual(hits, [], f"主 App 仍指向不存在的「选择资料库」: {hits}")

    def test_main_app_has_no_folder_picker(self) -> None:
        # 事实前提：主 App 没有文件夹选择器；只有分享扩展有，且按钮叫「选择中文播客私人库」。
        app = REPO_ROOT / "ios/PrivateListen/PrivateListen"
        for path in sorted(app.rglob("*.swift")):
            src = path.read_text(encoding="utf-8")
            self.assertNotIn("UIDocumentPickerViewController", src, path.name)
            self.assertNotIn(".fileImporter(", src, path.name)
        ext = self.SHARE_EXT.read_text(encoding="utf-8")
        self.assertIn('chooseButton.setTitle("选择中文播客私人库", for: .normal)', ext)

    def test_restore_and_share_logic_unchanged(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        start = src.index("    private func restore() {")
        restore = src[start:src.index("\n    }\n", start)]
        self.assertIn("URL(resolvingBookmarkData: data", restore)
        self.assertIn(self.NEW_AUTH, restore)
        self.assertIn("if allowHostCloudDiscovery, let known = knownLibraryURL() {", restore)
        self.assertIn("release()", restore)
        self.assertIn("pendingShares.append(PendingShare(url: url.absoluteString", src)
        self.assertIn("try InboxDrop.write(url: url, sourceApp: sourceApp, into: folderURL", src)
        self.assertIn("let root = folderURL ?? documentsLibraryURL()", src)
        # adopt() 失败句本关不动
        self.assertIn('message = "无法记住这个文件夹，请再选一次「中文播客私人库」。"', src)

    def test_library_view_still_shows_store_message(self) -> None:
        view = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        self.assertIn("if let message = library.message, !message.isEmpty {", view)


class ListenNoteRationaleLensPlainWordsSixtyNinth(unittest.TestCase):
    """第六十九关：听后感「库内关联」理由句去掉内部词「透镜」（post67 Neon 裁定升项 3）。
    只换字：L14 关键词表（匹配用，不显示）与命中打分 / 排序不变。"""

    DOWNSTREAM = REPO_ROOT / "ios/PrivateListen/PrivateListen/ListenNoteDownstream.swift"
    NOTE_SECTION = REPO_ROOT / "ios/PrivateListen/PrivateListen/ListenNoteSection.swift"

    NEW = 'let rationale = "听后感提到「\\(matched.prefix(3).joined(separator: "、"))」；和这期的标题、主题或嘉宾有重合"'
    OLD = "库内本集标题/透镜/嘉宾有重合"

    def test_new_wording(self) -> None:
        src = self.DOWNSTREAM.read_text(encoding="utf-8")
        self.assertEqual(src.count(self.NEW), 1)
        self.assertNotIn(self.OLD, src)

    def test_rationale_literal_has_no_lens_word(self) -> None:
        src = self.DOWNSTREAM.read_text(encoding="utf-8")
        line = next(l for l in src.splitlines() if "let rationale = " in l)
        self.assertNotIn("透镜", line)

    def test_matching_logic_unchanged(self) -> None:
        src = self.DOWNSTREAM.read_text(encoding="utf-8")
        # 关键词表仍含「透镜」（只用于匹配，不显示），本关不动
        self.assertIn('"透镜", "待回看", "灵感", "研究",', src)
        self.assertIn("guard score >= 10, !matched.isEmpty else { continue }", src)
        self.assertIn("rationaleZh: rationale,", src)
        note = self.NOTE_SECTION.read_text(encoding="utf-8")
        self.assertIn("Text(hit.rationaleZh)", note)


class LibraryUnreadableMissingPickerPlainWordsSeventieth(unittest.TestCase):
    """第七十关：资料库 reload() 读不出已连的 iCloud 文件夹时的提示「打不开资料库，请重新选择「中文播客私人库」。」
    不再让用户去「重新选择」（主 App 没有文件夹选择器；只有分享扩展有，按钮叫「选择中文播客私人库」）。
    这是第六十八关同文件遗漏的同族句（post69 Neon 裁定升项 1）。
    只换字：reload() 里赋值 / 清错仍用同一常量 unreadableMessage；root = folderURL ?? documentsLibraryURL() 不变。"""

    STORE = REPO_ROOT / "ios/PrivateListen/PrivateListen/LibraryStore.swift"
    LIBRARY_VIEW = REPO_ROOT / "ios/PrivateListen/PrivateListen/LibraryView.swift"
    APP = REPO_ROOT / "ios/PrivateListen/PrivateListen"

    NEW = 'private let unreadableMessage = "暂时打不开资料库。"'
    OLD = "打不开资料库，请重新选择「中文播客私人库」。"

    def test_new_wording(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        self.assertEqual(src.count(self.NEW), 1)
        self.assertNotIn(self.OLD, src)

    def test_main_app_never_asks_to_reselect_library_folder(self) -> None:
        # 主 App 可见字面量（非注释行）不再出现「重新选择…私人库」「再选一次…私人库」「重新选中」这类指向不存在选择器的说法。
        # adopt() 的失败句只被单测调用、无 App 界面入口（post67 已定不动），按行排除。
        pattern = re.compile(r'"[^"]*(重新选择|再选一次|重新选中)[^"]*中文播客私人库[^"]*"')
        hits = []
        for path in sorted(self.APP.rglob("*.swift")):
            if path.name.startswith("Debug"):
                continue
            for line in path.read_text(encoding="utf-8").splitlines():
                stripped = line.lstrip()
                if stripped.startswith("//"):
                    continue
                if 'message = "无法记住这个文件夹，请再选一次「中文播客私人库」。"' in line:
                    continue
                if pattern.search(line):
                    hits.append(f"{path.name}: {stripped}")
        self.assertEqual(hits, [], f"主 App 仍让用户重新选择资料库文件夹: {hits}")

    def test_reload_uses_same_constant_and_logic_unchanged(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        start = src.index("    func reload() {")
        reload = src[start:src.index("\n    }\n", start)]
        self.assertIn("if FileManager.default.isReadableFile(atPath: folderURL.path) || scopeHeld {", reload)
        self.assertIn("if message == unreadableMessage { message = nil }", reload)
        self.assertIn("message = unreadableMessage", reload)
        self.assertIn("let root = folderURL ?? documentsLibraryURL()", reload)

    def test_library_view_still_shows_store_message(self) -> None:
        view = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        self.assertIn("if let message = library.message, !message.isEmpty {", view)
        self.assertIn("Text(message)", view)


class LibraryLocalCopyFooterGateSeventyFirst(unittest.TestCase):
    """第七十一关：资料库底部页脚「当前浏览本机副本 · 新节目随下次同步更新」只在真的只读本机副本
    （library.readingLocalCopyOnly = hasFolder && !hasCloudFolder）时显示（post69 Neon 裁定升项 2）。
    暖纸改版 cee5210 删掉了旧的条件横幅（if library.readingLocalCopyOnly）与 iCloud 选择器，换成无条件页脚；
    连着 iCloud 资料库时，节目行可显示「正在从 iCloud 下载」，与页脚「本机副本」同屏矛盾。
    窄显示闸：页脚文字、列表数据、reload 逻辑不变。"""

    STORE = REPO_ROOT / "ios/PrivateListen/PrivateListen/LibraryStore.swift"
    LIBRARY_VIEW = REPO_ROOT / "ios/PrivateListen/PrivateListen/LibraryView.swift"
    FOOTER = 'Text("当前浏览本机副本 · 新节目随下次同步更新")'

    def _scroll_content(self) -> str:
        view = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        start = view.index("    private var scrollContent: some View {")
        return view[start:view.index("\n    }\n", start)]

    def test_footer_text_unchanged(self) -> None:
        view = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        self.assertEqual(view.count(self.FOOTER), 1)

    def test_footer_gated_by_reading_local_copy_only(self) -> None:
        body = self._scroll_content()
        gated = re.search(
            r"if library\.readingLocalCopyOnly && !library\.catalogLoadFailed \{\s*localCopyFooter\s*"
            r"\.padding\(\.bottom, 16\)\s*"
            r"\.modifier\(WarmPaperListRow\(\)\)\s*\}",
            body,
        )
        self.assertIsNotNone(gated, "只在本机副本读取成功时显示页脚，失败时不应声称正在浏览")
        # 列表里不再有闸外的无条件 localCopyFooter
        self.assertEqual(body.count("localCopyFooter"), 1)

    def test_reading_local_copy_only_definition_unchanged(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        self.assertIn("var readingLocalCopyOnly: Bool { hasFolder && !hasCloudFolder }", src)
        self.assertIn("hasCloudFolder = folderURL != nil", src)

    def test_downloading_row_label_is_icloud_only(self) -> None:
        # 矛盾前提：行「正在从 iCloud 下载」只在读 iCloud 文件夹（!localCopy）时出现，此时页脚被闸隐藏。
        view = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        self.assertIn("downloading: episode.downloading", view)
        self.assertIn('segments: ["正在从 iCloud 下载"]', (APP / "LibraryShelf.swift").read_text(encoding="utf-8"))
        src = self.STORE.read_text(encoding="utf-8")
        self.assertIn("downloading: !localCopy,", src)
        self.assertIn("localCopy: folderURL == nil,", src)


class CaptionsEmptyPlayableClaimGateSeventySecond(unittest.TestCase):
    """字幕或正文缺失时只说明实际情况，不以暂无报错推断音频可听。"""

    PLAYER_VIEW = APP / "PlayerView.swift"
    CHROME = APP / "EpisodePlayerChromeView.swift"
    PLAYER_MODEL = APP / "PlayerModel.swift"
    READING = APP / "PlayerReading.swift"
    SUBTITLE = 'Text("可以点「听后感」记下想法")'
    GATE = "if episode.pendingTranscript == nil {"

    def _empty_block(self) -> str:
        src = self.PLAYER_VIEW.read_text(encoding="utf-8")
        start = src.index('Text(episode.isTextReading ? "这篇暂未提供同步正文" : "这期暂未提供字幕")')
        end = src.index(".accessibilityElement(children: .contain)", start)
        self.assertIn('.accessibilityIdentifier("player.reading.empty")', src[start:end])
        return src[start:end]

    def test_empty_text_does_not_claim_playability(self) -> None:
        src = self.PLAYER_VIEW.read_text(encoding="utf-8")
        self.assertNotIn("音频可以正常收听", src)
        self.assertEqual(src.count(self.SUBTITLE), 1)
        self.assertEqual(
            src.count('Text(episode.isTextReading ? "这篇暂未提供同步正文" : "这期暂未提供字幕")'),
            1,
        )

    def test_note_tip_only_when_toolbar_exists(self) -> None:
        block = self._empty_block()
        gated = re.search(
            re.escape(self.GATE) + r"\s*" + re.escape(self.SUBTITLE),
            block,
        )
        self.assertIsNotNone(gated, "试听稿不显示听后感工具栏，不应指向隐藏入口")
        # 空态块里不再有闸外的无条件副标题
        self.assertEqual(block.count(self.SUBTITLE), 1)
        self.assertRegex(
            self.PLAYER_VIEW.read_text(),
            r"if episode\.pendingTranscript == nil \{\s+captionToolbar",
        )

    def test_gate_matches_error_area_condition(self) -> None:
        # 矛盾前提：错误区显示条件为 unavailableReason?.rawValue ?? currentPlayerError 非空；闸与之互补。
        chrome = self.CHROME.read_text(encoding="utf-8")
        self.assertIn("if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {", chrome)
        self.assertIn('Button("重新读取", action: onRetry)', chrome)
        self.assertIn("player.errorText != nil || episode.unavailableReason != nil", chrome)

    def test_unavailable_episode_has_empty_reading(self) -> None:
        # 确定性可达前提：本集不可用时阅读数据为空 → 字幕页空态。
        reading = self.READING.read_text(encoding="utf-8")
        self.assertIn(
            "guard episode.unavailableReason == nil, episode.pendingTranscript == nil else { return Self() }",
            reading,
        )
        model = self.PLAYER_MODEL.read_text(encoding="utf-8")
        self.assertIn("errorText = unavailable.label(isTextReading: episode?.isTextReading ?? false)", model)


class ListenNoteLibraryHitOpenViewWordsSeventyFourth(unittest.TestCase):
    """第七十四关（软口径）：听后感「库内关联」卡副标题「点开即播 · 库内已有」→「点开查看 · 库内已有」。
    点卡走资料库 navigationDestination(for: Episode.self) → PlayerView.openEpisode()，
    autoplay: !library.isFinished(episode) && !isPassiveOpen；已听完 / 试听稿（isPassiveOpen 含 pendingTranscript）/
    不可用 / 音频未落地时点开不自动播，「即播」承诺过满（post72 Neon D 可选下一轴 1；t134u 按合理默认开刀）。
    只换字，不引入按目标集状态分别显示的新判断；卡片跳转、日志、无障碍标签不变。"""

    NOTE_SECTION = APP / "ListenNoteSection.swift"
    PLAYER_VIEW = APP / "PlayerView.swift"

    NEW = 'Text("点开查看 · 库内已有")'
    OLD = "点开即播"

    def _card(self) -> str:
        src = self.NOTE_SECTION.read_text(encoding="utf-8")
        start = src.index("    private var libraryRelateCard: some View {")
        return src[start:src.index("\n    }\n", start)]

    def test_new_wording(self) -> None:
        src = self.NOTE_SECTION.read_text(encoding="utf-8")
        self.assertEqual(src.count(self.NEW), 1)
        self.assertNotIn(self.OLD, src)

    def test_card_caption_does_not_promise_autoplay(self) -> None:
        card = self._card()
        self.assertIn(self.NEW, card)
        self.assertNotIn("即播", card)
        self.assertNotIn("自动播放", card)

    def test_card_navigation_unchanged(self) -> None:
        card = self._card()
        self.assertIn("NavigationLink(value: ep) {", card)
        self.assertIn('.accessibilityLabel("库内关联 \\(ep.listenerTitle)")', card)
        self.assertIn('"listen_note_library_hit_open"', card)

    def test_target_open_does_not_always_autoplay(self) -> None:
        # 过满前提：打开播放页时 autoplay 取决于已听完 / 被动打开（试听稿），不是恒为 true。
        player = self.PLAYER_VIEW.read_text(encoding="utf-8")
        self.assertIn("autoplay: !library.isFinished(episode) && !isPassiveOpen", player)
        self.assertIn("private var isPassiveOpen: Bool { opensPaused || episode.pendingTranscript != nil }", player)


class ListenNoteClearFlashWordsSeventyFifth(unittest.TestCase):
    """第七十五关（软口径）：清除听后感成功后的闪示由「已保存至本机」改为「已清除」。
    旧：确认框「清除」成功后调用 flashSaved()，标题行右侧约 1.4 秒显示「已保存至本机」（反馈措辞不准；
    post72 Neon D 可选下一轴 2；t134u 按合理默认开刀）。
    新：flashSaved(cleared: Bool = false)；清除分支传 cleared: true → 显示「已清除」、
    无障碍「听后感已清除」。保存路径（结束编辑 commitNow、句级草稿保存、「写下」给后续）仍是默认 false →
    「已保存至本机」。清除逻辑、确认框文案、闪示时长不变。"""

    NOTE_SECTION = APP / "ListenNoteSection.swift"

    FLASH_TEXT = 'Text(flashCleared ? "已清除" : "已保存至本机")'
    FLASH_A11Y = '.accessibilityLabel(flashCleared ? "听后感已清除" : "听后感已保存")'

    def _src(self) -> str:
        return self.NOTE_SECTION.read_text(encoding="utf-8")

    def _clear_branch(self) -> str:
        src = self._src()
        start = src.index('            Button("清除", role: .destructive) {')
        return src[start:src.index('            Button("取消", role: .cancel) {}', start)]

    def test_flash_text_switches_on_cleared(self) -> None:
        src = self._src()
        self.assertEqual(src.count(self.FLASH_TEXT), 1)
        self.assertEqual(src.count(self.FLASH_A11Y), 1)
        self.assertNotIn('Text("已保存至本机")', src)
        self.assertIn("@State private var flashCleared = false", src)

    def test_clear_success_flashes_cleared(self) -> None:
        branch = self._clear_branch()
        self.assertIn("guard listenNotes.clear(episodeId: episodeId) else {", branch)
        self.assertIn("flashSaved(cleared: true)", branch)
        # 清除成功分支不再调用默认（保存）闪示
        self.assertNotRegex(branch, r"flashSaved\(\)")

    def test_save_paths_still_flash_saved(self) -> None:
        src = self._src()
        self.assertIn("private func flashSaved(cleared: Bool = false) {", src)
        self.assertIn("        flashCleared = cleared\n", src)
        # 全部调用：清除 1 处 cleared: true；保存 2 处默认
        self.assertEqual(len(re.findall(r"flashSaved\(cleared: true\)", src)), 1)
        self.assertEqual(len(re.findall(r"flashSaved\(\)", src)), 2)

    def test_clear_logic_and_flash_duration_unchanged(self) -> None:
        branch = self._clear_branch()
        self.assertIn("commitTask?.cancel()", branch)
        self.assertIn('UIEventLog.note("listen_note_clear", episodeId: episodeId)', branch)
        src = self._src()
        self.assertIn('            Text("仅本机删除这期听后感。")', src)
        self.assertIn("try? await Task.sleep(nanoseconds: 1_400_000_000)", src)


class LibraryUnavailableRowPlayDisabledSeventySixth(unittest.TestCase):
    """第七十六关（软口径 · 交互）：资料库不可用集行右侧播放圆钮置灰并禁用。
    旧：LibraryEpisodeRow 右侧圆钮照常可点，但 playFromLibrary 开头
    `guard episode.unavailableReason == nil else { return }` → 点了无反应（post72 Neon 不升项 2，属交互；
    t134u「继续改」允许置灰/禁用、不改播放逻辑）。
    新：圆钮 `.disabled(episode.unavailableReason != nil)` + `.opacity(... ? 0.35 : 1)`；
    无障碍标签在不可用时读同行已有的不可用原因（「本集音频暂不可用」/「本集版本暂时无法确认」）。
    playFromLibrary、行左侧 NavigationLink（仍可进播放页）、继续听卡片不变。"""

    LIBRARY_VIEW = APP / "LibraryView.swift"

    DISABLED = ".disabled(episode.unavailableReason != nil)"
    DIMMED = ".opacity(episode.unavailableReason != nil ? 0.35 : 1)"
    A11Y = (
        ".accessibilityLabel(\n"
        '                episode.unavailableReasonLabel ?? (isPlaying ? "暂停 \\(title)" : "播放 \\(title)")\n'
        "            )"
    )

    def _row_play_button(self) -> str:
        src = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        start = src.index("private struct LibraryEpisodeRow: View, Equatable {")
        row = src[start:src.index("struct LibraryEpisodeMetaLine: View {", start)]
        b = row.index("            Button {\n                onPlay()\n            } label: {")
        return row[b:row.index("        .padding(.horizontal, WarmPaperLayout.pageMargin)", b)]

    def test_row_play_button_disabled_when_unavailable(self) -> None:
        btn = self._row_play_button()
        self.assertIn(self.DISABLED, btn)
        self.assertIn('.buttonStyle(.plain)\n', btn)
        self.assertLess(btn.index('.buttonStyle(.plain)'), btn.index(self.DISABLED))

    def test_row_play_button_greyed_when_unavailable(self) -> None:
        btn = self._row_play_button()
        self.assertIn(self.DIMMED, btn)

    def test_row_play_button_accessibility_reads_unavailable_reason(self) -> None:
        btn = self._row_play_button()
        self.assertIn(self.A11Y, btn)

    def test_play_logic_unchanged(self) -> None:
        src = self.LIBRARY_VIEW.read_text(encoding="utf-8")
        start = src.index("    private func playFromLibrary(_ episode: Episode) {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("        guard episode.unavailableReason == nil else { return }", body)
        self.assertIn("onPlay: playFromLibrary", src)
        # 行左侧仍是进播放页的 NavigationLink
        self.assertIn('.accessibilityIdentifier("library.episode.\\(episode.id)")', src)


class ListenNoteClearFailedWordsSeventySeventh(unittest.TestCase):
    """第七十七关（软口径 · 第七十五关姊妹项）：清除听后感失败时标题行显示「听后感清除失败」。
    旧：清除分支失败时 `saveFailed = true`，与保存失败共用同一标志 → 显示「听后感保存失败」。
    新：新增 `clearFailed`，清除失败分支置 true；失败提示 `Text(clearFailed ? "听后感清除失败" : "听后感保存失败")`。
    真正执行一次保存（commit 里 saveDraft）后、或重新载入本集时 clearFailed 复位；保存失败仍显示「听后感保存失败」。
    saveFailed 的赋值与清除 / 保存逻辑、句级草稿 `if !saveFailed` 不变。"""

    NOTE_SECTION = APP / "ListenNoteSection.swift"
    FAIL_TEXT = 'Text(clearFailed ? "听后感清除失败" : "听后感保存失败")'

    def _src(self) -> str:
        return self.NOTE_SECTION.read_text(encoding="utf-8")

    def _clear_branch(self) -> str:
        src = self._src()
        start = src.index('            Button("清除", role: .destructive) {')
        return src[start:src.index('            Button("取消", role: .cancel) {}', start)]

    def _commit(self) -> str:
        src = self._src()
        start = src.index("    private func commit() -> Bool {")
        return src[start:src.index("\n    }\n", start)]

    def test_failure_text_switches_on_clear_failed(self) -> None:
        src = self._src()
        self.assertEqual(src.count(self.FAIL_TEXT), 1)
        self.assertNotIn('Text("听后感保存失败")', src)
        self.assertIn("@State private var clearFailed = false", src)

    def test_clear_failure_marks_clear_failed(self) -> None:
        branch = self._clear_branch()
        failed = re.search(
            r"guard listenNotes\.clear\(episodeId: episodeId\) else \{\s*"
            r"saveFailed = true\s*clearFailed = true\s*return\s*\}",
            branch,
        )
        self.assertIsNotNone(failed, "清除失败分支应同时置 clearFailed = true")

    def test_save_attempt_and_reload_reset_clear_failed(self) -> None:
        commit = self._commit()
        self.assertIn(
            "        let saved = listenNotes.saveDraft(episodeId: loadedEpisodeId, text: draftText, tags: tags)\n"
            "        saveFailed = !saved\n"
            "        clearFailed = false\n",
            commit,
        )
        src = self._src()
        self.assertIn(
            "        editedDraft = false\n        saveFailed = false\n        clearFailed = false\n",
            src,
        )

    def test_save_failed_flag_and_logic_unchanged(self) -> None:
        src = self._src()
        self.assertIn("} else if saveFailed {", src)
        self.assertIn("        if !saveFailed {", src)
        branch = self._clear_branch()
        self.assertIn("draftText = \"\"", branch)
        self.assertIn("flashSaved(cleared: true)", branch)


class GuideEmptyListenAudioClaimGateSeventyEighth(unittest.TestCase):
    """无导读时不承诺有字幕或音频。导读列表只在有真实落点且播放器可用时写跳听。"""

    DETAIL = APP / "ExtractDetailSection.swift"
    CHROME = APP / "EpisodePlayerChromeView.swift"

    def _empty_block(self) -> str:
        src = self.DETAIL.read_text(encoding="utf-8")
        start = src.index('} else if !hasSummaryLine {')
        return src[start:src.index('.accessibilityIdentifier("player.guide.empty")', start)]

    def test_empty_guide_only_describes_what_is_missing(self) -> None:
        block = self._empty_block()
        self.assertIn('Text(episode.isTextReading ? "这篇暂未提供导读" : "这期暂未提供导读")', block)
        self.assertNotIn("切回", block)

    def test_no_unconditional_listen_audio_claim(self) -> None:
        src = self.DETAIL.read_text(encoding="utf-8")
        self.assertNotIn("或直接听音频", src)
        self.assertNotIn("跳听", self._empty_block())

    def test_no_jump_heading_when_player_blocked(self) -> None:
        src = self.DETAIL.read_text(encoding="utf-8")
        self.assertIn('Text(jumpableCount > 0 && !playbackJumpBlocked ? "点段跳听"', src)
        self.assertIn("if jumpableCount > 0 && !playbackJumpBlocked {", src)
        self.assertIn(".disabled(reason != nil || playbackJumpBlocked)", src)
        self.assertIn("@EnvironmentObject private var player: PlayerModel", src)
        self.assertIn(".environmentObject(player)", (APP / "PrivateListenApp.swift").read_text())

    def test_pending_wording_unchanged(self) -> None:
        player_view = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        self.assertEqual(player_view.count('"试听稿暂时没有导读，可切回「字幕」查看试听稿。"'), 1)
        self.assertEqual(player_view.count('"试听稿暂时没有导读，可切回「正文」查看试听稿。"'), 1)
        chrome = self.CHROME.read_text(encoding="utf-8")
        self.assertIn("player.errorText != nil || episode.unavailableReason != nil", chrome)


class PlayerMenuReplayFromStartDisabledSeventyNinth(unittest.TestCase):
    """第七十九关（交互 · 第七十六关同款）：播放器「…」菜单「从头播放」在不可播时置灰禁用。
    旧：菜单项照常可点，但 performPolicySeek 开头
    `guard episode.unavailableReason == nil, episode.isPlayableNow, player.isCurrent(episode) else { return }`，
    且 seek 在 errorText 非空时也无可用音轨 → 点了无反应（post72 扫过；t136u 按合理默认置灰/禁用）。
    新：Button("从头播放") 加 .disabled(不可用 || !isPlayableNow || errorText != nil || !isCurrent)。
    播放逻辑、本集信息项不变；顶栏更多使用原生 popover。"""

    PLAYER_VIEW = APP / "PlayerView.swift"

    def _menu(self) -> str:
        src = self.PLAYER_VIEW.read_text(encoding="utf-8")
        start = src.index("    private var episodeMoreButton: some View {")
        actions = src.index("    private struct EpisodeActions: View {", start)
        return src[start:src.index("\n    }\n", actions)]

    def test_more_uses_compact_popover_and_dismisses_both_actions(self) -> None:
        menu = self._menu()
        self.assertNotIn("Menu {", menu)
        self.assertIn(".popover(isPresented: $showEpisodeActions, arrowEdge: .top)", menu)
        self.assertIn(".presentationCompactAdaptation(.popover)", menu)
        self.assertRegex(menu, r"infoRequested = true\s+dismiss\(\)")
        self.assertRegex(menu, r'Button\("从头播放"\) \{\s*dismiss\(\)\s+onReplay\(\)')
        self.assertIn("onReplay: {", menu)

    def test_replay_from_start_disabled_when_unplayable(self) -> None:
        menu = self._menu()
        self.assertIn('Button("从头播放") {', menu)
        self.assertIn(
            "performPolicySeek(to: 0, intent: .explicitPlayFromHere, ignoreScrollLock: true)",
            menu,
        )
        disabled = re.search(
            r'Button\("从头播放"\) \{[\s\S]*?\}\s*'
            r"\.disabled\(\s*"
            r"episode\.unavailableReason != nil\s*"
            r"\|\| !availability\.isPlayable\s*"
            r"\|\| player\.errorText != nil\s*"
            r"\|\| !player\.isCurrent\(episode\)\s*"
            r"\)",
            menu,
        )
        self.assertIsNotNone(disabled, "从头播放应在不可播时 .disabled")

    def test_seek_guard_unchanged(self) -> None:
        src = self.PLAYER_VIEW.read_text(encoding="utf-8")
        start = src.index("    private func performPolicySeek(")
        end = src.index("\n    }\n", start)
        body = src[start:end]
        self.assertIn("        guard episode.unavailableReason == nil,", body)
        self.assertIn("              episode.isPlayableNow,", body)
        self.assertIn("              player.isCurrent(episode) else { return }", body)

    def test_info_item_still_enabled(self) -> None:
        menu = self._menu()
        self.assertIn('Button(episode.isTextReading ? "本篇信息" : "本集信息") {', menu)
        info_to_replay = menu[menu.index('Button(episode.isTextReading ? "本篇信息" : "本集信息")'): menu.index('Button("从头播放")')]
        self.assertNotIn(".disabled(", info_to_replay)

    def test_menu_label_unchanged(self) -> None:
        menu = self._menu()
        self.assertIn('Image(systemName: "ellipsis")', menu)
        self.assertIn('.accessibilityLabel(episode.isTextReading ? "本篇更多" : "本集更多")', menu)


class MiniPlayerTransportDisabledEightieth(unittest.TestCase):
    """第八十关（交互 · 第七十六关同款）：迷你播放条有播放器错误时圆钮置灰禁用。
    旧：圆钮照常可点；`toggleMini` → `player.toggle` → `resume()` 开头 `guard errorText == nil … else { return }` → 点了无反应
    （错误句只在播放页；t136u 按合理默认置灰/禁用）。
    新：`MiniPlayerBar` 加 `transportUsable` / `transportBlockedReason`；资料库传入 `miniTransportUsable` 与 `player.errorText`；
    圆钮 `.disabled(!transportUsable)` + opacity 0.35；无障碍禁用时读既有 errorText（不新造指路）。
    `toggleMini` / `resume` / 迷你条显示条件不变。"""

    MINI = APP / "MiniPlayerBar.swift"
    LIBRARY = APP / "LibraryView.swift"
    PLAYER = APP / "PlayerModel.swift"

    def test_mini_bar_disables_transport_when_unusable(self) -> None:
        src = self.MINI.read_text(encoding="utf-8")
        self.assertIn("var transportUsable: Bool = true", src)
        self.assertIn("var transportBlockedReason: String? = nil", src)
        self.assertIn(".disabled(!transportUsable)", src)
        self.assertIn(".opacity(transportUsable ? 1 : 0.35)", src)
        self.assertIn(
            'transportUsable\n'
            '                    ? (isPlaying ? "暂停" : "继续播放")\n'
            '                    : (transportBlockedReason ?? (isPlaying ? "暂停" : "继续播放"))',
            src,
        )

    def test_library_passes_mini_transport_usable(self) -> None:
        view = self.LIBRARY.read_text(encoding="utf-8")
        call = re.search(
            r"MiniPlayerBar\(\s*"
            r"episode: episode,\s*"
            r"isPlaying: player\.isCurrent\(episode\) && player\.isPlaying,\s*"
            r"transportUsable: miniTransportUsable,\s*"
            r"transportBlockedReason: player\.errorText,\s*"
            r"onToggle: \{ onToggleMini\(episode\) \}\s*"
            r"\)",
            view,
        )
        self.assertIsNotNone(call, "资料库应把 miniTransportUsable / errorText 传给迷你条")
        self.assertIn("miniTransportUsable: miniTransportUsable, onToggleMini: toggleMini", view)

    def test_mini_transport_usable_matches_error_text(self) -> None:
        view = self.LIBRARY.read_text(encoding="utf-8")
        start = view.index("    private var miniTransportUsable: Bool {")
        body = view[start:view.index("\n    }\n", start)]
        self.assertIn("if let error = player.errorText?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {", body)
        self.assertIn("return false", body)

    def test_resume_guard_unchanged(self) -> None:
        model = self.PLAYER.read_text(encoding="utf-8")
        start = model.index("    func resume() {")
        body = model[start:model.index("\n    }\n", start)]
        self.assertIn("guard errorText == nil, let item = player.currentItem else { return }", body)


class SentencePlayFromHereDisabledEightyFirst(unittest.TestCase):
    """第八十一关（交互 · 第七十六关同款）：句级底栏「从这里播放」在不可播时置灰禁用。
    旧：按钮照常可点；关闭底栏后 `onPlayFromHere` → `performPolicySeek` / `canSeekLines` 在不可用、
    音频未落地、播放器错误时直接 return → 点了无反应（t136u 按合理默认置灰/禁用）。
    新：`EpisodeSentenceSheetView` 加 `canPlayFromHere` / `playFromHereBlockedReason`；播放页传入
    `unavailableReason == nil && isPlayableNow && errorText == nil && isCurrent`；按钮禁用并置灰；
    无障碍禁用时读既有不可用原因 / errorText。播放逻辑、其它动作（留一句 / 复制）不变。"""

    SHEET = APP / "EpisodeSentenceSheetView.swift"
    PLAYER = APP / "PlayerView.swift"

    def test_sheet_disables_play_from_here_when_unplayable(self) -> None:
        src = self.SHEET.read_text(encoding="utf-8")
        self.assertIn("var canPlayFromHere: Bool = true", src)
        self.assertIn("var playFromHereBlockedReason: String? = nil", src)
        row = src[src.index("        case .playFromHere:"): src.index("        case .copy:")]
        self.assertIn(".disabled(!canPlayFromHere)", row)
        self.assertIn(".opacity(canPlayFromHere ? 1 : 0.35)", row)
        self.assertIn('Label("从这里播放", systemImage: "play.fill")', row)

    def test_player_passes_playability_gate(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        call = re.search(
            r"EpisodeSentenceSheetView\(\s*"
            r"target: target,\s*"
            r"canWriteListenNote: !listenNotes\.isReadOnly,\s*"
            r"canPlayFromHere: readingBindingValid && episode\.unavailableReason == nil\s*"
            r"&& availability\.isPlayable\s*"
            r"&& player\.errorText == nil\s*"
            r"&& player\.isCurrent\(episode\),\s*"
            # 第一百二十二关起：仅 player.isCurrent(episode) 时采信 player.errorText，避免把上一集错误念进本集句级底栏。
            r"(?://[^\n]*\n\s*)*"
            r"playFromHereBlockedReason: episode\.unavailableReasonLabel\s*"
            r"\?\? \(player\.isCurrent\(episode\) \? player\.errorText : nil\),\s*"
            r"onPlayFromHere:",
            src,
        )
        self.assertIsNotNone(call, "播放页应按不可播闸传入 canPlayFromHere")

    def test_seek_guard_still_present(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func performPolicySeek(")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("        guard episode.unavailableReason == nil,", body)
        self.assertIn("              episode.isPlayableNow,", body)

    def test_other_actions_not_gated(self) -> None:
        src = self.SHEET.read_text(encoding="utf-8")
        note = src[src.index("        case .note:"): src.index("        case .playFromHere:")]
        self.assertNotIn(".disabled(", note)
        self.assertIn('Label("对这句留一句", systemImage: "square.and.pencil")', note)


class GuideSeekFeedback(unittest.TestCase):
    def test_timestamp_and_paragraph_share_one_button_with_a_separate_star(self):
        source = DETAIL.read_text(encoding="utf-8")
        start = source.index("struct GuideTimelineRow: View, Equatable {")
        row = source[start:]
        self.assertEqual(row.count("Button {"), 2)
        seek, star = row.split("Button {")[1:]
        self.assertIn("onJump()", seek)
        self.assertIn("if let label = item.timeLabel", seek)
        self.assertIn("Text(label)", seek)
        self.assertIn("Text(item.displayTitle)", seek)
        self.assertIn(".contentShape(Rectangle())", seek)
        self.assertNotIn("▶", seek)
        self.assertNotIn('"play.', seek)
        self.assertIn("onStar()", star)
        self.assertNotIn("onJump()", star)
        call = source[source.index("GuideTimelineRow("):source.index(".equatable()", source.index("GuideTimelineRow("))]
        self.assertIn("jump(item.row)", call)
        self.assertIn("pointStars.toggle(", call)

    def test_guide_and_captions_share_the_return_control(self):
        source = PLAYER.read_text(encoding="utf-8")
        guide = source.index(".accessibilityHidden(selectedTab != .guide)")
        inset = source.index(".safeAreaInset(edge: .bottom", guide)
        shared = source[inset:source.index(".task(id: seekNotice?.id)", inset)]
        self.assertIn("EpisodeSeekFeedbackBar(", shared)
        self.assertIn("onReturnBack: jumpReturnBack", shared)
        self.assertNotIn("selectedTab", shared)

    def test_feedback_uses_only_a_confirmed_current_landing(self):
        src = (APP / "PlayerModel.swift").read_text(encoding="utf-8")
        seek = src[src.index("func seek(to seconds:"):src.index("private func clearClipPlayback(")]
        self.assertLess(seek.index("self.resumeSeekID == seekID"), seek.index("PlayerPlaybackPolicy.didLandSeek("))
        self.assertLess(seek.index("self.current = landed"), seek.index("onLanding?(landed)"))
        self.assertIn("onLanding?(nil)", seek)
        player = PLAYER.read_text(encoding="utf-8")
        body = player[player.index("private func performPolicySeek("):player.index("private func jumpToPick(")]
        self.assertIn("autoplay: decision.shouldAutoplay", body)
        self.assertIn("waitForPlaybackAdvance: true", body)
        self.assertLess(body.index("guard let landed else"), body.index("updateReturnAnchor(decision.returnAnchor)"))
        self.assertIn(r'"已定位到 \(listenClock(landed))"', body)


class ReturnBackDisabledWhenUnplayableEightyThird(unittest.TestCase):
    """第八十三关（交互 · 第七十六关同款）：字幕页「回到刚才」浮条在不可播时置灰禁用。
    旧：浮条按钮照常可点；`jumpReturnBack` → `performPolicySeek` 在不可用 / 音频未落地 /
    非当前集时直接 return（errorText 非空时也常无可用音轨）→ 点了无反应（t137u 继续改）。
    新：按钮 `.disabled(不可用 || !isPlayableNow || errorText || !isCurrent)` + opacity 0.35；
    无障碍禁用时读既有不可用原因 / errorText。关闭钮、「回到当前」（仅滚屏）不变。"""

    PLAYER = APP / "PlayerView.swift"

    def _return_back_button(self) -> str:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("private struct EpisodeSeekFeedbackBar: View {")
        body = src[start:src.index("\n    }\n", start)]
        b = body.index("Button(action: onReturnBack)")
        return body[b:body.index('.accessibilityIdentifier("player.seek.returnBack")', b) + len('.accessibilityIdentifier("player.seek.returnBack")')]

    def test_return_back_disabled_when_unplayable(self) -> None:
        btn = self._return_back_button()
        self.assertIn("Button(action: onReturnBack)", btn)
        self.assertIn(".disabled(", btn)
        self.assertIn("episode.unavailableReason != nil", btn)
        self.assertIn("!availability.isPlayable", btn)
        self.assertIn("player.errorText != nil", btn)
        self.assertIn("!player.isCurrent(episode)", btn)
        self.assertIn(".opacity(", btn)

    def test_a11y_reuses_existing_reason(self) -> None:
        btn = self._return_back_button()
        self.assertIn("episode.unavailableReasonLabel", btn)
        self.assertIn("player.errorText", btn)

    def test_dismiss_and_back_to_current_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("private struct EpisodeSeekFeedbackBar: View {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn('Button(action: onDismissReturnBack)', body)
        self.assertIn('.accessibilityIdentifier("player.seek.returnBack.dismiss")', body)
        self.assertIn('Label("回到当前", systemImage: "arrow.up")', src)
        self.assertNotIn('Label("回到当前", systemImage: "arrow.up")', body)
        # 关闭钮本身无 .disabled
        dismiss = body[body.index("Button(action: onDismissReturnBack)"): body.index('.accessibilityIdentifier("player.seek.returnBack.dismiss")')]
        self.assertNotIn(".disabled(", dismiss)

    def test_seek_guard_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func performPolicySeek(")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("        guard episode.unavailableReason == nil,", body)
        self.assertIn("              episode.isPlayableNow,", body)


class ListenAlongJumpDisabledEightyFourth(unittest.TestCase):
    """第八十四关（交互 · 第七十六关同款）：听中笔记时间戳 / 关联点段在不可播时置灰禁用。
    旧：笔记行与关联点段照常可点；`onJumpToSeconds` / `onJumpToPoint` → `performPolicySeek` 在不可播时
    直接 return → 点了无反应（t137u 继续改）。
    新：`canJumpPlayback`（unavailableReason == nil && isPlayableNow && errorText == nil && isCurrent）；
    两处跳播按钮 `.disabled(!canJumpPlayback)` + opacity 0.35；无障碍读既有原因。
    「记下此刻」、删除、滚到听后感、保存失败文案不变。"""

    ALONG = APP / "ListenAlongSection.swift"

    def test_can_jump_playback_gate(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        self.assertIn("private var canJumpPlayback: Bool {", src)
        self.assertIn("episode.unavailableReason == nil", src)
        self.assertIn("&& isAudioPlayable", src)
        self.assertNotIn("episode.isPlayableNow", src)
        self.assertIn("player.errorText == nil", src)
        self.assertIn("player.isCurrent(episode)", src)
        self.assertIn("private var jumpBlockedReason: String? {", src)

    def test_note_row_jump_disabled(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        start = src.index("    private func noteRow(_ note: ListenAlongNote) -> some View {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("onJumpToSeconds(note.positionSec)", body)
        self.assertIn(".disabled(!canJumpPlayback)", body)
        self.assertIn(".opacity(canJumpPlayback ? 1 : 0.35)", body)

    def test_point_link_jump_disabled(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        start = src.index("        case let .point(id, text, _, reason):")
        body = src[start:src.index("        case let .listenNote", start)]
        self.assertIn("onJumpToPoint(node, reading)", body)
        self.assertIn(".disabled(!canJumpPlayback)", body)

    def test_capture_delete_listen_note_link_unchanged(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        self.assertIn('"+ 记下此刻（\\(listenClock(currentSec))）"', src)
        self.assertIn('Text("保存失败")', src)
        self.assertIn("listenAlongNotes.delete(id: note.id)", src)
        # 滚到听后感的链接不加跳播闸
        listen = src[src.index("        case let .listenNote"): src.index("    private func saveCapture()")]
        self.assertIn("onScrollToListenNote()", listen)
        self.assertNotIn(".disabled(!canJumpPlayback)", listen)


class CaptionsSearchHitUnplayableGateEightyFifth(unittest.TestCase):
    """第八十五关：字幕搜词命中两类点了无反应收口。
    1) 标「译稿」、canSeek=false 的节点命中：旧 handleSearchHit 直接 return → 点了无反应；
       新：与句子命中一样滚到该句（scrollToNodeID），可跳时仍先 jumpNode。
    2) canSeek=true 的命中：不可播时跳播会空返 → 按钮 .disabled + opacity 0.35；
       「译稿」不可跳命中不禁用，以便滚屏。
    搜词空态文案、长按打开句级底栏手势接线不变。"""

    PLAYER = APP / "PlayerView.swift"

    def test_non_seekable_node_hit_still_scrolls(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func handleSearchHit(_ hit: EpisodeSearchHit) {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertNotIn("guard let reading, hit.canSeek, node.tStart != nil else { return }", body)
        self.assertIn("if hit.canSeek, let reading, node.tStart != nil {", body)
        self.assertIn("search.select(hit.id)", body)
        self.assertNotIn("search.cancel()", body)
        self.assertNotIn('searchQuery = ""', body)
        self.assertIn("dismissKeyboard()", body[:body.rindex("switch hit.kind")])
        node, line = body.rsplit("case .line(let index, let line):", 1)
        self.assertIn("jumpNode(node, in: reading, ignoreScrollLock: false, source: .search)", node)
        self.assertIn("scrollToNodeID = node.id", node)
        self.assertIn("if hit.canSeek, let reading", line)
        self.assertIn("jumpLine(line, in: reading, ignoreScrollLock: false, source: .search)", line)
        self.assertIn("scrollToParagraphIndex = index", line)

    def test_seekable_hit_disabled_when_unplayable(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func searchResultsSection(reading: PlayerReading) -> some View {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("onSelectSearchHit(hit)", body)
        self.assertIn("hit.canSeek", body)
        self.assertIn("episode.unavailableReason != nil", body)
        self.assertIn("!availability.isPlayable", body)
        self.assertIn("player.errorText != nil", body)
        self.assertIn("!player.isCurrent(episode)", body)
        self.assertIn(".disabled(", body)
        self.assertIn(".opacity(", body)

    def test_search_empty_copy_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn('"本篇正文中未找到「\\(EpisodeTranscriptSearch.normalizedQuery(searchQuery))」。"', src)
        self.assertIn('"本集字幕中未找到「\\(EpisodeTranscriptSearch.normalizedQuery(searchQuery))」。"', src)
        self.assertNotIn("没有找到匹配句子", src)
        self.assertIn('Text("找到 \\(hits.count) 处匹配")', src)
        self.assertIn("if hits.isEmpty {", src)
        self.assertIn("canSeekLines: canSeekLines && !captionJumpBlocked", src)
        self.assertIn("canSeekNodes: canSeekNodes && !captionJumpBlocked", src)

    def test_long_press_sheet_wiring_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func searchResultsSection(reading: PlayerReading) -> some View {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("LongPressGesture(minimumDuration: 0.45)", body)
        self.assertIn("onOpenNodeSheet(node, reading, true)", body)
        self.assertIn("onOpenLineSheet(index, line, reading)", body)


class ListenPicksDisabledWhenUnplayableEightySixth(unittest.TestCase):
    """第八十六关（交互）：「先听这几段」条目在不可播时置灰禁用。
    旧：条目照常可点；`jumpToPick` → `performPolicySeek` 在不可播时可能直接 return（或先拒绝提示）；
    卡片显示闸不含 isPlayableNow，下载中等态仍可能露出条目。
    新：每条 `.disabled(不可用 || !isPlayableNow || errorText || !isCurrent)` + opacity 0.35。
    撤掉按钮、卡片显示策略、jumpToPick 逻辑不变。"""

    PLAYER = APP / "PlayerView.swift"

    def _picks_card(self) -> str:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func listenPicksCard(reading: PlayerReading) -> some View {")
        return src[start:src.index("\n    }\n", start)]

    def test_pick_rows_disabled_when_unplayable(self) -> None:
        body = self._picks_card()
        self.assertIn("onJumpPick(pick, reading)", body)
        self.assertIn(".disabled(", body)
        self.assertIn("episode.unavailableReason != nil", body)
        self.assertIn("!availability.isPlayable", body)
        self.assertIn("player.errorText != nil", body)
        self.assertIn("!player.isCurrent(episode)", body)
        self.assertIn(".opacity(", body)

    def test_dismiss_unchanged(self) -> None:
        body = self._picks_card()
        self.assertIn("Button(action: onDismissPicks)", body)
        self.assertIn('Text("先听这几段")', body)
        dismiss = body[body.index("Button(action: onDismissPicks)"): body.index('accessibilityIdentifier("player.picks.dismiss")')]
        self.assertNotIn(".disabled(", dismiss)

    def test_show_policy_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("isUnavailable: episode.unavailableReason != nil", src)
        policy = (APP / "EpisodePresentationPolicy.swift").read_text(encoding="utf-8")
        self.assertIn("guard !isUnavailable, !isPendingTranscript, !isDismissed else { return false }", policy)

    def test_jump_to_pick_logic_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func jumpToPick(_ pick: ListenPick, in reading: PlayerReading) {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("guard canJumpPoint(pick.node, in: reading) else {", body)
        self.assertIn("pickRefusalMessage = PointListening.changedFinalAudioCannotJumpHere", body)


class ChromeTransportA11yWhenDisabledEightyEighth(unittest.TestCase):
    """第八十八关（读屏）：播放器主播控禁用时，accessibilityLabel 改读既有不可用原因 / errorText。
    旧：transportDisabled 时按钮已 .disabled，但标签仍是「播放」/「暂停」，读屏像还能点（t138u 换角度）。
    新：transportDisabled 时优先 episode.unavailableReason?.rawValue ?? player.errorText；
    可播时仍「播放」/「暂停」。transportDisabled 定义与播控 .disabled 接线不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def test_a11y_uses_reason_when_disabled(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        start = src.index("    private var transportAccessibilityLabel: String {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("if transportDisabled {", body)
        self.assertIn("episode.unavailableReasonLabel", body)
        # 第一百一十八关起：经 currentPlayerError 只采信当前集的 player.errorText。
        self.assertIn("currentPlayerError", body)
        # 第一百一十六关起：改用 isCurrentPlaying 与屏幕图标同源，避免非当前集时念出上一集的「暂停」。
        self.assertIn('isCurrentPlaying ? "暂停" : "播放"', body)

    def test_transport_disabled_definition_unchanged(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertIn(
            "    private var transportDisabled: Bool {\n"
            "        player.errorText != nil || episode.unavailableReason != nil || !player.isCurrent(episode) || !pageReady || !availability.isPlayable\n"
            "    }",
            src,
        )

    def test_play_buttons_still_use_shared_label(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertEqual(src.count(".accessibilityLabel(transportAccessibilityLabel)"), 2)
        self.assertEqual(src.count(".disabled(transportDisabled)"), 6)

    def test_skip_labels_wired(self) -> None:
        # 第九十一关起：快进退标签经 skipAccessibilityLabel；此处只锁仍有后退/前进文案入口。
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertGreaterEqual(src.count("后退 15 秒"), 2)
        self.assertGreaterEqual(src.count("前进 15 秒"), 1)


class LibraryVerifyFailOpensPlayerEightyNinth(unittest.TestCase):
    """第八十九关（失败静默）：资料库点播放后异步校验失败时，打开播放页而不是无反应。
    旧：`playFromLibrary` / `toggleMini` 的 verify Task 在 `unavailableReason != nil`（或 play 路径
    再加 `!isPlayableNow`）时直接 `return` → 用户点了圆钮后界面无变化（t138u 换角度）。
    新：校验失败时 `path.append(verified)`，进入播放页由错误区展示既有原因；成功路径不变。"""

    LIBRARY = APP / "LibraryView.swift"

    def _play_from_library(self) -> str:
        src = self.LIBRARY.read_text(encoding="utf-8")
        start = src.index("    private func playFromLibrary(_ episode: Episode) {")
        return src[start:src.index("\n    }\n", start)]

    def _toggle_mini(self) -> str:
        src = self.LIBRARY.read_text(encoding="utf-8")
        start = src.index("    private func toggleMini(_ episode: Episode) {")
        return src[start:src.index("\n    }\n", start)]

    def test_play_from_library_opens_on_verify_fail(self) -> None:
        body = self._play_from_library()
        self.assertIn("let verified = await library.verifyEpisodeNow(episode)", body)
        self.assertIn("path.append(verified)", body)
        self.assertNotRegex(
            body,
            r"guard !Task\.isCancelled, verified\.unavailableReason == nil, verified\.isPlayableNow else \{ return \}",
        )
        self.assertIn(
            "guard verified.unavailableReason == nil, verified.isPlayableNow else {\n"
            "                path.append(verified)\n"
            "                return\n"
            "            }",
            body,
        )

    def test_toggle_mini_opens_on_verify_unavailable(self) -> None:
        body = self._toggle_mini()
        self.assertIn("path.append(verified)", body)
        self.assertNotRegex(
            body,
            r"guard !Task\.isCancelled, verified\.unavailableReason == nil else \{ return \}",
        )

    def test_unplayable_still_opens_player_before_verify(self) -> None:
        body = self._play_from_library()
        self.assertIn("guard episode.isPlayableNow else {\n            path.append(episode)\n            return\n        }", body)

    def test_unavailable_guard_unchanged(self) -> None:
        body = self._play_from_library()
        self.assertIn("guard episode.unavailableReason == nil else { return }", body)


class ListenAlongDeleteFailedFeedbackNinetieth(unittest.TestCase):
    """第九十关（失败静默）：听中笔记删除失败时显示「删除失败」。
    旧：`_ = listenAlongNotes.delete(id:)` 忽略返回值，写盘失败时界面无反馈（上一轮 pause 第 16 项；
    t138u 换角度重审：可复用同区失败提示风格，不误导）。
    新：`deleteFailed` 状态；失败时标题旁显示「删除失败」；成功清掉。保存失败文案、只读闸、
    delete 实现不变。"""

    ALONG = APP / "ListenAlongSection.swift"

    def test_delete_failed_banner(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        self.assertIn("@State private var deleteFailed = false", src)
        self.assertIn('Text("删除失败")', src)
        self.assertIn("if deleteFailed {", src)

    def test_delete_uses_return_value(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        self.assertNotIn("_ = listenAlongNotes.delete(id: note.id)", src)
        self.assertIn("if listenAlongNotes.delete(id: note.id) {", src)
        self.assertIn("deleteFailed = false", src)
        self.assertIn("deleteFailed = true", src)

    def test_save_failed_copy_unchanged(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        self.assertEqual(src.count('Text("保存失败")'), 1)
        self.assertIn("@State private var saveFailed = false", src)

    def test_readonly_hides_delete(self) -> None:
        src = self.ALONG.read_text(encoding="utf-8")
        self.assertIn("if !listenAlongNotes.isReadOnly {", src)
        self.assertIn('Image(systemName: "trash")', src)


class ChromeSkipA11yWhenDisabledNinetyFirst(unittest.TestCase):
    """第九十一关（读屏 · 第八十八关姊妹）：快进退禁用时改读既有错误/不可用原因。
    旧：.disabled(transportDisabled) 后仍 accessibilityLabel「后退/前进 15 秒」（t138u 换角度）。
    新：skipAccessibilityLabel(_:) 禁用时优先 unavailableReason / errorText；可播时原标签。
    播控禁用条件、跳秒逻辑不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def test_skip_helper_reuses_reason(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        start = src.index("    private func skipAccessibilityLabel(_ enabledLabel: String) -> String {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("if transportDisabled {", body)
        self.assertIn("episode.unavailableReasonLabel", body)
        # 第一百一十八关起：经 currentPlayerError 只采信当前集的 player.errorText。
        self.assertIn("currentPlayerError", body)

    def test_skip_buttons_use_helper(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertEqual(src.count('skipAccessibilityLabel("后退 15 秒")'), 2)
        self.assertEqual(src.count('skipAccessibilityLabel("前进 15 秒")'), 1)
        self.assertNotIn('.accessibilityLabel("后退 15 秒")', src)
        self.assertNotIn('.accessibilityLabel("前进 15 秒")', src)

    def test_transport_a11y_from_eighty_eighth_kept(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertIn("private var transportAccessibilityLabel: String {", src)
        self.assertEqual(src.count(".accessibilityLabel(transportAccessibilityLabel)"), 2)

    def test_disabled_wiring_unchanged(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertEqual(src.count(".disabled(transportDisabled)"), 6)

class ChromeScrubberDisabledOnErrorNinetyThird(unittest.TestCase):
    """第九十三关（点了没反应）：展开态进度条在 errorText 时也要禁用。
    旧：`disabled: episode.unavailableReason != nil`，errorText（下载中/打不开等）时仍可拖，
    松手 `seek` 因无 currentItem 早退，进度弹回且无反馈（t139u 逐控件盘点）。
    新：`disabled: transportDisabled`（与播控同一闸）；置灰 opacity；禁用时读屏改读原因。
    播控 .disabled(transportDisabled) 计数与 seek 逻辑不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def test_scrubber_uses_transport_disabled(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertIn("disabled: transportDisabled,", src)
        self.assertNotIn("disabled: episode.unavailableReason != nil,", src)

    def test_old_unavailable_only_gate_gone(self) -> None:
        """证明能抓旧行为：只闸 unavailableReason、固定「播放进度」标签不再出现在接线处。"""
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertNotRegex(
            src,
            r"WarmPaperScrubber\([\s\S]*?disabled: episode\.unavailableReason != nil,",
        )
        self.assertIn(".accessibilityLabel(scrubberAccessibilityLabel)", src)
        self.assertNotIn('.accessibilityLabel("播放进度")', src)

    def test_scrubber_a11y_reuses_reason(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        start = src.index("    private var scrubberAccessibilityLabel: String {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("if transportDisabled {", body)
        self.assertIn("episode.unavailableReasonLabel", body)
        # 第一百一十八关起：经 currentPlayerError 只采信当前集的 player.errorText。
        self.assertIn("currentPlayerError", body)
        self.assertIn('"播放进度"', body)

    def test_opacity_when_disabled(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertIn(".opacity(transportDisabled ? 0.4 : 1)", src)

    def test_transport_disabled_wiring_unchanged(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertEqual(src.count(".disabled(transportDisabled)"), 6)
        self.assertIn(
            "    private var transportDisabled: Bool {\n"
            "        player.errorText != nil || episode.unavailableReason != nil || !player.isCurrent(episode) || !pageReady || !availability.isPlayable\n"
            "    }",
            src,
        )

class RemoteCommandsDisableWhenUnplayableNinetyFourth(unittest.TestCase):
    """第九十四关（点了没反应 / 失败无反馈）：锁屏与控制中心在不可播时关掉播控键。
    旧：`installRemoteCommands` 只挂 handler 且一律 `.success`，从不设 `isEnabled`；
    `errorText` 时 App 内播控已禁用，但系统键仍可点 → `resume`/`seek` 早退无反馈（t139u 盘点）。
    新：`syncRemoteCommandAvailability()` 按 `remoteTransportAllowed`（无 errorText 且 item 可用）
    关掉 play / toggle（不可播时）/ skip / changePlaybackPosition；有会话时 pause 保持；
    `updateNowPlaying` 与 `installRemoteCommands` 末尾同步。handler 签名不变。"""

    PLAYER = APP / "PlayerModel.swift"

    def test_sync_helper_gates_transport_commands(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("private func syncRemoteCommandAvailability()", src)
        self.assertIn("private var remoteTransportAllowed: Bool", src)
        start = src.index("    private func syncRemoteCommandAvailability() {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("center.playCommand.isEnabled = allowed", body)
        self.assertIn("center.skipForwardCommand.isEnabled = allowed", body)
        self.assertIn("center.skipBackwardCommand.isEnabled = allowed", body)
        self.assertIn("center.changePlaybackPositionCommand.isEnabled = allowed", body)
        self.assertIn("center.pauseCommand.isEnabled = hasSession", body)

    def test_allowed_matches_error_and_item(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private var remoteTransportAllowed: Bool {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("errorText == nil", body)
        self.assertIn("player.currentItem != nil", body)
        self.assertIn("player.currentItem?.status != .failed", body)

    def test_update_now_playing_syncs(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func updateNowPlaying() {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertEqual(body.count("syncRemoteCommandAvailability()"), 2)

    def test_install_calls_sync(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func installRemoteCommands() {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("syncRemoteCommandAvailability()", body)

    def test_old_no_isenabled_wiring_caught(self) -> None:
        """证明能抓旧行为：远程播控区若完全没有 isEnabled 赋值则失败。"""
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("    private func installRemoteCommands() {")
        # Through end of sync helper
        end = src.index("    private func updateNowPlaying() {")
        region = src[start:end]
        self.assertGreaterEqual(region.count(".isEnabled"), 6)

class StarDeepExtractBannerNinetySixth(unittest.TestCase):
    """第九十六关（失败无反馈 / 说法不准）：星标深抽失败结果要能看见；读屏不承诺「并深抽」。
    旧：`ExtractStore.banner` 在无译稿/缺密钥等失败时写入 summaryLine，但全 App 无 View 读取；
    播放页星标 accessibilityLabel「星标并深抽」，资料库滑动/长按仅「星标」。导读区对 failed
    包 `isShowable==false`，只显示空态，看不到失败句（t140u）。
    新：播放页展示 `extracts.banner`（既有文案）；读屏改为「星标」；切集清空 banner。
    star()/failedPacket 文案与资料库滑动「星标」不变。"""

    PLAYER = APP / "PlayerView.swift"
    STORE = APP / "ExtractStore.swift"
    LIBRARY = APP / "LibraryView.swift"

    def test_banner_is_shown_in_player(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        # 第九十九关起：播放页只显示当前集的提示（extracts.banner?.text(for: episode.id)）。
        self.assertIn("if let banner = extracts.banner", src)
        self.assertIn("Text(banner)", src)
        self.assertIn('accessibilityIdentifier("player.extract.banner")', src)
        return
        self.assertIn("Text(banner)", src)
        self.assertIn('accessibilityIdentifier("player.extract.banner")', src)

    def test_store_still_sets_banner_on_failure(self) -> None:
        """证明能抓旧行为：失败仍写 banner；若播放页不再读取则本测与展示测一起红。"""
        src = self.STORE.read_text(encoding="utf-8")
        # 第九十九关起：banner 记住所属集（ExtractStarBanner）。
        self.assertIn("@Published var banner: ExtractStarBanner?", src)
        self.assertEqual(src.count("if hasShowablePoints(for: episode) {"), 2)
        self.assertGreaterEqual(src.count("banner = ExtractStarBanner("), 2)
        self.assertIn("ExtractStarBanner.starSaveFailed", src)
        self.assertIn('"无译稿，无法深抽。请先完成听译。"', src)

    def test_player_a11y_no_longer_promises_deep(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertNotIn("星标并深抽", src)
        self.assertIn(
            '.accessibilityLabel(extracts.isStarred(episode.id) ? "取消星标" : "星标")',
            src,
        )

    def test_library_swipe_still_says_star_only(self) -> None:
        src = self.LIBRARY.read_text(encoding="utf-8")
        self.assertIn('isStarred ? "取消星标" : "星标"', src)
        self.assertNotIn("星标并深抽", src)

    def test_banner_cleared_on_episode_change(self) -> None:
        # 第九十九关起不再靠「切集清空」：banner 带 episodeID，播放页按当前集过滤，
        # 首次打开 B 也不会串出 A 的提示；回到 A 仍能看到 A 的提示。
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("extracts.banner?.text(for: episode.id)", src)
        self.assertNotIn("extracts.banner = nil", src)

    def test_no_view_only_write_regression(self) -> None:
        """旧病：banner 只出现在 ExtractStore 赋值。新：PlayerView 也引用 extracts.banner。"""
        store_hits = [
            p for p in APP.rglob("*.swift")
            if "extracts.banner" in p.read_text(encoding="utf-8")
            or "if let banner = extracts.banner" in p.read_text(encoding="utf-8")
        ]
        names = {p.name for p in store_hits}
        self.assertIn("PlayerView.swift", names)

class RetryOnlyWhenRecoverableNinetySeventh(unittest.TestCase):
    """第九十七关（假指路）：「重新读取」只在可能有效的播放器错误时显示。
    旧：`unavailableReason?.rawValue ?? player.errorText` 有值就画「重新读取」；
    对「本集音频暂不可用」「本集版本暂时无法确认」，`onRetry`→`library.reload()`+
    `openEpisode(force:)` 不会重验（`verifyEpisodeNow` 在 `unavailableReason != nil` 时直接
    返回原集；`openEpisode` 对已 unavailable 直接 `player.open` 同集）→ 按钮假指路（t140u）。
    新：仅 `episode.unavailableReason == nil` 时显示按钮（保留 iCloud 下载中 / 打不开 /
    未能恢复位置等 errorText）；错误正文仍显示。onRetry 闭包不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"
    PLAYER = APP / "PlayerView.swift"
    LIBRARY = APP / "LibraryStore.swift"
    EPISODE = APP / "Episode.swift"

    def test_retry_gated_on_nil_unavailable(self) -> None:
        src = self.CHROME.read_text(encoding="utf-8")
        self.assertIn("if episode.unavailableReason == nil {", src)
        self.assertIn('Button("重新读取", action: onRetry)', src)
        # 按钮必须包在 unavailable == nil 分支内，不能与 Text(errorText) 同级无条件。
        start = src.index("if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {")
        block = src[start:src.index("\n            }\n", start)]
        self.assertIn("if episode.unavailableReason == nil {", block)
        btn_at = block.index('Button("重新读取", action: onRetry)')
        gate_at = block.index("if episode.unavailableReason == nil {")
        self.assertLess(gate_at, btn_at)

    def test_old_ungated_retry_caught(self) -> None:
        """证明能抓旧行为：错误 VStack 里若无条件直接 Button 重新读取则失败。"""
        src = self.CHROME.read_text(encoding="utf-8")
        start = src.index("if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {")
        block = src[start:src.index("\n            }\n", start)]
        # 旧写法：Text 后直接 Button，中间没有 unavailable == nil 闸。
        self.assertNotRegex(
            block,
            r'Text\(errorText\)[\s\S]*?\.multilineTextAlignment\(\.center\)\n\s+Button\("重新读取"',
        )

    def test_unavailable_copy_unchanged(self) -> None:
        src = self.EPISODE.read_text(encoding="utf-8")
        self.assertIn('case audio = "本集音频暂不可用"', src)
        self.assertIn('case revision = "本集版本暂时无法确认"', src)

    def test_verify_still_skips_already_unavailable(self) -> None:
        src = self.LIBRARY.read_text(encoding="utf-8")
        start = src.index("    func verifyEpisodeNow(_ episode: Episode) async -> Episode {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("current.unavailableReason == nil", body)

    def test_on_retry_wiring_unchanged(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("onRetry: {\n                    library.reload()\n                    openEpisode(force: true)\n                }", src)

class StarBannerBoundToEpisodeNinetyNinth(unittest.TestCase):
    """第九十九关（串集）：星标深抽失败提示记住所属集。
    旧：`ExtractStore.banner: String?` 全局一个字符串；`PlayerView` 只在 `episode.id` 变化时清空，
    首次出现不清。资料库滑动星标 A（失败）→ 打开 B 播放页，B 显示 A 的失败句（t140u 复核）。
    新：`banner: ExtractStarBanner?`（episodeID + text）；两处失败赋值都带 episode.id；
    播放页 `extracts.banner?.text(for: episode.id)` 只显示当前集；去掉切集清空。
    失败句内容不变（第一百零一关另处理）。"""

    PLAYER = APP / "PlayerView.swift"
    STORE = APP / "ExtractStore.swift"

    def test_banner_type_carries_episode(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        self.assertIn("struct ExtractStarBanner: Equatable {", src)
        self.assertIn("    let episodeID: String\n    let text: String", src)
        # 第一百零一关起：返回 displayText（按集过滤不变）。
        self.assertIn("        self.episodeID == episodeID ? displayText : nil", src)

    def test_both_failure_writes_carry_episode(self) -> None:
        src = self.STORE.read_text(encoding="utf-8")
        self.assertEqual(
            len(re.findall(
                r"banner = ExtractStarBanner\(\s*episodeID: episode\.id,\s*"
                r"text: (?:failed\.summaryLine \?\? )?ExtractStarBanner\.starredButPointsUnavailable\s*\)", src
            )), 2
        )

    def test_player_filters_by_current_episode(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("if let banner = extracts.banner?.text(for: episode.id) {", src)

    def test_old_global_string_banner_gone(self) -> None:
        """证明能抓旧行为：全局 String banner 或不带集过滤的显示都不再存在。"""
        store = self.STORE.read_text(encoding="utf-8")
        player = self.PLAYER.read_text(encoding="utf-8")
        self.assertNotIn("@Published var banner: String?", store)
        self.assertNotIn("if let banner = extracts.banner {\n", player)
        self.assertNotIn("extracts.banner = nil", player)

class LibraryStarBannerHundredth(unittest.TestCase):
    """资料库星标失败时，浮动提示显示所属集的失败信息，旧计时器不得清掉新提示。"""

    LIBRARY = APP / "LibraryView.swift"
    PLAYER = APP / "PlayerView.swift"

    def test_library_shows_star_banner(self) -> None:
        src = self.LIBRARY.read_text(encoding="utf-8")
        self.assertIn("if let feedback = activeStarFeedbackText {", src)
        self.assertIn("starFeedbackToast(feedback)", src)
        self.assertIn('accessibilityIdentifier("library.extract.banner")', src)

    def test_library_failure_is_bound_to_episode_and_banner(self) -> None:
        src = self.LIBRARY.read_text(encoding="utf-8")
        self.assertIn("if let banner = extracts.banner, banner.episodeID == episode.id {", src)
        self.assertIn("scheduleStarFeedbackClear(after: 3.6, expectedBanner: banner)", src)
        self.assertIn("if let expectedBanner, extracts.banner == expectedBanner {", src)

    def test_feedback_appears_above_mini_player(self) -> None:
        src = self.LIBRARY.read_text(encoding="utf-8")
        self.assertLess(src.index("starFeedbackToast(feedback)"), src.index("if shouldShowFloatingMiniBar, let episode"))

    def test_player_binding_from_ninety_ninth_kept(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("if let banner = extracts.banner?.text(for: episode.id) {", src)

class StarBannerPlainCopyHundredFirst(unittest.TestCase):
    """播放页和资料库使用读者能理解的星标结果，原始失败原因仍保留在制作侧。"""

    STORE = APP / "ExtractStore.swift"
    LIBRARY = APP / "LibraryView.swift"
    PLAYER = APP / "PlayerView.swift"
    MOCK = APP / "MockExtractor.swift"

    def _banner_struct(self) -> str:
        src = self.STORE.read_text(encoding="utf-8")
        return src[src.index("struct ExtractStarBanner: Equatable {"):]

    def test_display_maps_three_misleading_sentences(self) -> None:
        b = self._banner_struct()
        self.assertIn('static let starredButPointsUnavailable = "已星标，暂时无法生成要点"', b)
        self.assertIn('"无译稿，无法深抽。请先完成听译。",', b)
        self.assertIn("ExtractDisplay.missingLiveKeySummary,", b)
        self.assertIn('"真模型抽取尚未接线",', b)
        self.assertIn('if misleading.contains(text) || text.contains("深抽") {', b)
        self.assertIn("return Self.starredButPointsUnavailable", b)

    def test_player_and_library_use_display_text(self) -> None:
        b = self._banner_struct()
        self.assertIn("self.episodeID == episodeID ? displayText : nil", b)
        lib = self.LIBRARY.read_text(encoding="utf-8")
        self.assertIn("extracts.banner?.displayText ?? starNoticeText", lib)
        self.assertIn("starNoticeText: starNotice?.text", lib)
        player = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("extracts.banner?.text(for: episode.id)", player)

    def test_stored_summary_unchanged(self) -> None:
        store = self.STORE.read_text(encoding="utf-8")
        mock = self.MOCK.read_text(encoding="utf-8")
        self.assertIn('summary: "无译稿，无法深抽。请先完成听译。"', store)
        self.assertIn('case .notWired: return "真模型抽取尚未接线"', mock)

    def test_live_extractor_still_not_wired(self) -> None:
        mock = self.MOCK.read_text(encoding="utf-8")
        start = mock.index("struct LiveExtractor: EpisodeExtracting {")
        self.assertIn("throw ExtractRuntimeError.notWired", mock[start:])

    def test_unstar_clears_own_banner(self) -> None:
        store = self.STORE.read_text(encoding="utf-8")
        start = store.index("    func unstar(episode: Episode) {")
        body = store[start:store.index("\n    }\n", start)]
        self.assertIn("if banner?.episodeID == episode.id {", body)
        self.assertIn("banner = nil", body)



class PointStarA11yStateHundredThird(unittest.TestCase):
    """第一百零三关（读屏与屏幕不一致）：导读页每条要点右侧的星标按钮。
    旧：`.accessibilityLabel("收藏要点")` 固定一句；屏幕上已收藏是实心星、未收藏是空心星，
    读屏听不出是否已收藏，已收藏时再点其实是取消收藏。
    新：已收藏念「取消收藏要点」并加 `.isSelected`；未收藏仍念「收藏要点」。
    屏幕图标、pointStars.toggle 行为不变。"""

    GUIDE = APP / "ExtractDetailSection.swift"
    PLAYER = APP / "PlayerView.swift"

    def _point_star_button(self) -> str:
        src = self.GUIDE.read_text(encoding="utf-8")
        start = src.index("pointStars.toggle(")
        end = src.index('.accessibilityIdentifier("point-star-', start)
        return src[start:end]

    def test_point_star_a11y_follows_starred_state(self) -> None:
        body = self._point_star_button()
        self.assertIn('Image(systemName: isStarred ? "star.fill" : "star")', body)
        self.assertIn('.accessibilityLabel(isStarred ? "取消收藏要点" : "收藏要点")', body)
        self.assertIn(".accessibilityAddTraits(isStarred ? .isSelected : [])", body)

    def test_old_fixed_label_is_caught(self) -> None:
        """证明能抓旧行为：旧固定 `.accessibilityLabel("收藏要点")` 单独一行不再存在。"""
        body = self._point_star_button()
        self.assertNotIn('.accessibilityLabel("收藏要点")', body)

    def test_toggle_behavior_unchanged(self) -> None:
        body = self._point_star_button()
        self.assertIn("pointStars.toggle(", body)

    def test_episode_star_a11y_still_state_dependent(self) -> None:
        player = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn('.accessibilityLabel(extracts.isStarred(episode.id) ? "取消星标" : "星标")', player)


class GuidePointJumpDisabledOnPlayerErrorHundredFourth(unittest.TestCase):
    """第一百零四关（点了没反应）：导读页点段条目在播放器有错误时仍可点、点了没反应。
    旧：导读点段按钮只 `.disabled(reason != nil)`；reason 只含本集不可用 / 点段不可跳。
    播放器 errorText（这段音频打不开 / 音频还在从 iCloud 下载 / 未能恢复上次播放位置）时，
    点击经 onJumpViewpoint → performPolicySeek（不看 errorText）→ player.seek 在 item 失败/为空时早退；
    jump() 走 onJumpViewpoint 分支返回 true，不出拒绝提示。导读 Tab 播放器默认折叠，错误区不显示。
    新：与听中笔记跳播（第八十四关 canJumpPlayback）同口径，播放器有 errorText 时置灰禁用，
    读屏 hint 改读该错误句。点段收藏星标、跳转逻辑不变。"""

    GUIDE = APP / "ExtractDetailSection.swift"
    PLAYER = APP / "PlayerView.swift"
    ALONG = APP / "ListenAlongSection.swift"

    def _src(self) -> str:
        return self.GUIDE.read_text(encoding="utf-8")

    def _jump_button(self) -> str:
        src = self._src()
        row_src = src[src.index("struct GuideTimelineRow: View, Equatable {"):]
        start = row_src.index("                Button {\n                    onJump()")
        src = row_src
        return src[start:src.index('.accessibilityIdentifier("point-listen-', start) + 260]

    def test_guide_point_button_disabled_when_player_error(self) -> None:
        body = self._jump_button()
        self.assertIn(".disabled(reason != nil || playbackJumpBlocked)", body)
        self.assertIn(".opacity(playbackJumpBlocked ? 0.35 : 1)", body)

    def test_old_reason_only_gate_is_caught(self) -> None:
        """证明能抓旧行为：旧单独一行 `.disabled(reason != nil)` 不再存在。"""
        self.assertNotIn("\n                .disabled(reason != nil)\n", self._src())

    def test_voiceover_hint_reads_player_error(self) -> None:
        body = self._jump_button()
        self.assertIn(
            '.accessibilityHint(reason ?? playbackBlockedReason ?? (playbackJumpBlocked ? "" : "跳到这一句对应处，暂停时仅定位不出声"))',
            body,
        )

    def test_blocked_reason_comes_from_player_error_text(self) -> None:
        src = self._src()
        start = src.index("    private var playbackBlockedReason: String? {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("player.errorText?.trimmingCharacters", body)

    def test_seek_path_still_ignores_error_text(self) -> None:
        """前提仍成立：performPolicySeek 不看 errorText；player.seek 在 item 失败/为空时早退。"""
        player = self.PLAYER.read_text(encoding="utf-8")
        start = player.index("    private func performPolicySeek(")
        body = player[start:player.index("\n    }\n", start)]
        self.assertNotIn("errorText", body)

    def test_listen_along_same_gate_precedent(self) -> None:
        along = self.ALONG.read_text(encoding="utf-8")
        start = along.index("    private var canJumpPlayback: Bool {")
        body = along[start:along.index("\n    }\n", start)]
        self.assertIn("player.errorText == nil", body)


class CaptionsTapJumpBlockedOnPlayerErrorHundredFifth(unittest.TestCase):
    """第一百零五关（点了没反应）：字幕页分段 / 译稿句轻点跳播不看播放器 errorText。
    旧：可跳的分段 / 译稿句是 Button，点击 → jumpNode / jumpLine → performPolicySeek（不看 errorText）
    → player.seek 在 item 为空或失败时早退，没有任何提示。
    这些 Button 上挂着 simultaneousGesture 长按打开句级底栏；句级底栏里「复制该句」「对这句留一句」
    「查看对应原文」在播放器出错时仍可用，只有「从这里播放」被禁用（第八十一关）。
    所以不能对整行 .disabled（会连带挡掉长按）。
    新：Button 保持可用，只在点击动作里先判 captionJumpBlockedReason（= player.errorText），有错误就不跳；
    行置灰 0.35；读屏 hint 由「轻点跳转，长按打开句级底栏」改为该错误句。长按手势原样保留。"""

    PLAYER = APP / "PlayerView.swift"

    def _src(self) -> str:
        return self.PLAYER.read_text(encoding="utf-8")

    def _node_button(self) -> str:
        src = self._src()
        node = src[src.index("struct CaptionNodeRow: View, Equatable {"):src.index("struct CaptionLineRow: View, Equatable {")]
        start = node.index("            if nodesSeekable {\n                Button {")
        return node[start:node.index("if isActive {\n                    Button {", start)]

    def _line_button(self) -> str:
        src = self._src()
        line = src[src.index("struct CaptionLineRow: View, Equatable {"):]
        start = line.index("        if let seconds = seekSeconds {\n            Button {")
        return line[start:line.index("        } else if context.hasQuery {", start)]

    def test_blocked_reason_from_player_error(self) -> None:
        src = self._src()
        start = src.index("    private var captionJumpBlockedReason: String? {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("player.errorText?.trimmingCharacters", body)

    def test_node_tap_guarded_without_disabling_row(self) -> None:
        body = self._node_button()
        self.assertIn("guard !context.jumpBlocked else { return }\n                    onJump()", body)
        self.assertIn("onJump: { onJumpNode(node, reading) }", self._src())
        self.assertIn("jumpBlocked: captionJumpBlocked", self._src())
        self.assertIn(".opacity(context.jumpBlocked ? 0.35 : 1)", body)
        self.assertNotIn(".disabled(", body)
        self.assertIn("LongPressGesture(minimumDuration: 0.45).onEnded { _ in\n                        onOpenSheet(true)", body)
        self.assertIn("onOpenSheet: { onOpenNodeSheet(node, reading, $0) }", self._src())

    def test_line_tap_guarded_without_disabling_row(self) -> None:
        body = self._line_button()
        self.assertIn("guard !context.jumpBlocked else { return }\n                onJump()", body)
        self.assertIn("onJump: { onJumpLine(line, reading) }", self._src())
        self.assertIn(".opacity(context.jumpBlocked ? 0.35 : 1)", body)
        self.assertNotIn(".disabled(", body)
        self.assertIn("LongPressGesture(minimumDuration: 0.45).onEnded { _ in\n                    onOpenSheet()", body)
        self.assertIn("onOpenSheet: { onOpenLineSheet(index, line, reading) }", self._src())

    def test_hint_reads_error_instead_of_tap_jump(self) -> None:
        # 第一百零六关起：hint 改为 captionJumpHint（错误句 + 长按仍可打开句级底栏），仍不含「轻点跳转」承诺。
        hint = '.accessibilityHint(context.jumpHint)'
        self.assertIn(hint, self._node_button())
        self.assertIn(hint, self._line_button())
        self.assertEqual(self._src().count("jumpHint: captionJumpHint"), 2)

    def test_old_unguarded_tap_is_caught(self) -> None:
        """证明能抓旧行为：旧分段按钮直接 onJumpNode，没有前置判断。"""
        body = self._node_button()
        self.assertNotIn("Button {\n                    onJump()\n", body)
        line = self._line_button()
        self.assertNotIn("Button {\n                onJump()\n", line)

    def test_sentence_sheet_non_play_actions_still_available(self) -> None:
        policy = (APP / "EpisodePresentationPolicy.swift").read_text(encoding="utf-8")
        start = policy.index("    static func availableActions(")
        body = policy[start:policy.index("\n    }\n", start)]
        self.assertIn("actions.append(.copy)", body)
        self.assertIn("actions.append(.viewOriginal)", body)
        self.assertIn("actions.append(.note)", body)


class CaptionsBlockedHintKeepsLongPressHundredSixth(unittest.TestCase):
    """第一百零六关（读屏与实际行为不一致）：第一百零五关在播放器有错误时，
    字幕页分段 / 译稿句读屏 hint 整句换成播放器错误句；长按打开句级底栏其实仍可用
    （底栏复制 / 留一句 / 对应原文可用），读屏用户听不到「还能长按」。
    新：captionJumpHint = 错误句（补句号）+ 「长按仍可打开句级底栏。」；不恢复「轻点跳转」。
    无错误时仍为「轻点跳转，长按打开句级底栏」。点击不跳与置灰（第一百零五关）不变。"""

    PLAYER = APP / "PlayerView.swift"

    def _src(self) -> str:
        return self.PLAYER.read_text(encoding="utf-8")

    def _hint_body(self) -> str:
        src = self._src()
        start = src.index("    private var captionJumpHint: String {")
        return src[start:src.index("\n    }\n", start)]

    def test_blocked_hint_combines_error_and_long_press(self) -> None:
        body = self._hint_body()
        self.assertIn("guard let reason = captionJumpBlockedReason else {", body)
        self.assertIn(': "轻点跳转，长按打开句级底栏"', body)
        self.assertIn('let sentence = reason.hasSuffix("。") ? reason : reason + "。"', body)
        self.assertIn('return sentence + "长按仍可打开句级底栏。"', body)

    def test_both_caption_rows_use_combined_hint(self) -> None:
        src = self._src()
        self.assertEqual(src.count(".accessibilityHint(context.jumpHint)"), 2)
        self.assertEqual(src.count("jumpHint: captionJumpHint"), 2)

    def test_old_error_only_hint_is_caught(self) -> None:
        """证明能抓旧行为：第一百零五关的 `.accessibilityHint(captionJumpBlockedReason ?? …)` 不再存在。"""
        self.assertNotIn(".accessibilityHint(captionJumpBlockedReason ??", self._src())

    def test_blocked_hint_does_not_promise_tap_jump(self) -> None:
        body = self._hint_body()
        tail = body[body.index('let sentence ='):]
        self.assertNotIn("轻点跳转", tail)

    def test_tap_guard_and_long_press_unchanged(self) -> None:
        src = self._src()
        self.assertIn("guard !context.jumpBlocked else { return }\n                    onJump()", src)
        self.assertIn("guard !context.jumpBlocked else { return }\n                onJump()", src)
        self.assertIn("onJump: { onJumpNode(node, reading) }", src)
        self.assertIn("onJump: { onJumpLine(line, reading) }", src)
        self.assertIn("onOpenNodeSheet(node, reading, true)", src)
        self.assertIn("onOpenLineSheet(index, line, reading)", src)
        self.assertEqual(src.count("jumpBlocked: captionJumpBlocked"), 2)


class CaptionsTipNoTapJumpOnPlayerErrorHundredSeventh(unittest.TestCase):
    """第一百零七关（同屏矛盾 / 假指路）：字幕页操作提示条在播放器有错误时仍说「点分段 / 译稿句跳转」。
    旧：提示按 nodesSeekable / linesSeekable 取句；这两个不含 player.errorText，
    而第一百零五关起播放器有错误时轻点分段 / 译稿句已不跳。提示指路到一个点了没反应的动作。
    新：只对提示把可跳当作 false（&& captionJumpBlockedReason == nil），
    落到既有句「长按任意一段打开句级底栏」/「长按任意一句打开句级底栏」。
    行是否为按钮、长按手势、提示策略本身的分支不变。"""

    PLAYER = APP / "PlayerView.swift"
    POLICY = APP / "EpisodePresentationPolicy.swift"

    def _tip_call(self) -> str:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("        if let hintText = EpisodeCaptionsHintPolicy.hintText(")
        return src[start:src.index("), !dismissedCaptionTip {", start)]

    def test_tip_treats_player_error_as_not_seekable(self) -> None:
        body = self._tip_call()
        self.assertIn("canSeekNodes: nodesSeekable && !captionJumpBlocked,", body)
        self.assertIn("canSeekLines: linesSeekable && !captionJumpBlocked,", body)

    def test_old_tip_gate_is_caught(self) -> None:
        """证明能抓旧行为：旧 `canSeekNodes: nodesSeekable,` 单独传参不再存在。"""
        body = self._tip_call()
        self.assertNotIn("canSeekNodes: nodesSeekable,\n", body)
        self.assertNotIn("canSeekLines: linesSeekable,\n", body)

    def test_rows_still_buttons_when_seekable(self) -> None:
        src = self.PLAYER.read_text(encoding="utf-8")
        self.assertIn("            if nodesSeekable {\n                Button {", src)
        self.assertIn("        if let seconds = seekSeconds {\n            Button {", src)
        self.assertIn("seekSeconds: linesSeekable ? line.seekSeconds : nil", src)

    def test_policy_has_long_press_only_sentences(self) -> None:
        policy = self.POLICY.read_text(encoding="utf-8")
        start = policy.index("enum EpisodeCaptionsHintPolicy {")
        body = policy[start:]
        self.assertIn('return "长按任意一句打开句级底栏"', body)
        self.assertIn('return "长按任意一段打开句级底栏"', body)


class CaptionsTapJumpBlockedWhenPlayerNotCurrentHundredNinth(unittest.TestCase):
    """第一百零九关（点了没反应 / 假指路）：字幕正文分段 / 译稿句在「播放器当前集不是本集」时轻点静默不跳。
    performPolicySeek 开头 guard episode.unavailableReason == nil, episode.isPlayableNow, player.isCurrent(episode)；
    jumpNode 的 canJumpPoint、jumpLine 也要求 player.isCurrent(episode)。
    播放页 onAppear → openEpisode()；本集未校验时 player.open 等异步 verifyEpisodeNow，
    这段时间播放器可能停在上一集或没有当前集。
    旧：captionJumpBlockedReason 只看 player.errorText；此窗口轻点不跳、不变灰，提示条与读屏仍说「点…跳转」。
    新：captionJumpBlocked = 有错误句 || !player.isCurrent(episode)；轻点判断、置灰、提示条都用它（不用 .disabled，长按仍开句级底栏）。
    读屏 hint：有错误句时仍为错误句 + 「长按仍可打开句级底栏。」；只有 !isCurrent 时没有可复用的原因句，
    用既有片段「长按仍可打开句级底栏。」，不新编说法。"""

    PLAYER = APP / "PlayerView.swift"

    def _src(self) -> str:
        return self.PLAYER.read_text(encoding="utf-8")

    def _blocked_body(self) -> str:
        src = self._src()
        start = src.index("    private var captionJumpBlocked: Bool {")
        return src[start:src.index("\n    }\n", start)]

    def test_blocked_includes_player_not_current(self) -> None:
        body = self._blocked_body()
        self.assertIn("captionJumpBlockedReason != nil || !player.isCurrent(episode)", body)

    def test_open_episode_defers_player_open_until_verified(self) -> None:
        """依据：未校验时 openEpisode 不立刻 player.open，而是等 verifyEpisodeNow。"""
        src = self._src()
        start = src.index("    private func openEpisode(force: Bool = false, replacingAudio: Bool = false) {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("if current.unavailableReason != nil || library.isEpisodeVerified(current) {", body)
        self.assertIn("let verified = await library.verifyEpisodeNow(current)", body)
        self.assertEqual(src.count("openEpisode(force: true, replacingAudio: true)"), 1)
        self.assertLess(body.index("page += 1"), body.index("player.pauseForAudioReplacement(of: current)"))
        self.assertEqual(body.count("replacement: replacement"), 2)
        for target in ("episode", "verified"):
            self.assertIn(f"autoplay: !library.isFinished({target}) && !isPassiveOpen", body)

    def test_seek_paths_require_player_current(self) -> None:
        src = self._src()
        start = src.index("    private func performPolicySeek(")
        self.assertIn("player.isCurrent(episode) else { return }", src[start:start + 400])
        start = src.index("    private func canJumpPoint(")
        self.assertIn("guard player.isCurrent(episode),", src[start:start + 300])
        start = src.index("    private func jumpLine(")
        self.assertIn("guard player.isCurrent(episode),", src[start:start + 300])

    def test_tap_opacity_tip_use_blocked(self) -> None:
        src = self._src()
        self.assertEqual(src.count("guard !context.jumpBlocked else { return }"), 2)
        self.assertEqual(src.count(".opacity(context.jumpBlocked ? 0.35 : 1)"), 2)
        self.assertEqual(src.count("jumpBlocked: captionJumpBlocked"), 2)
        self.assertIn("canSeekNodes: nodesSeekable && !captionJumpBlocked,", src)
        self.assertIn("canSeekLines: linesSeekable && !captionJumpBlocked,", src)

    def test_rows_not_disabled_long_press_kept(self) -> None:
        src = self._src()
        node_src = src[src.index("struct CaptionNodeRow: View, Equatable {"):src.index("struct CaptionLineRow: View, Equatable {")]
        start = node_src.index("            if nodesSeekable {\n                Button {")
        node = node_src[start:node_src.index("if isActive {\n                    Button {", start)]
        disabled_mods = [ln for ln in node.splitlines() if ".disabled(" in ln and not ln.lstrip().startswith("//")]
        self.assertEqual(disabled_mods, [])
        self.assertIn("onOpenSheet(true)", node)
        self.assertIn("onOpenSheet: { onOpenNodeSheet(node, reading, $0) }", src)

    def test_hint_without_reason_drops_tap_jump_only(self) -> None:
        src = self._src()
        start = src.index("    private var captionJumpHint: String {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn('return captionJumpBlocked ? "长按仍可打开句级底栏。" : "轻点跳转，长按打开句级底栏"', body)
        self.assertIn('return sentence + "长按仍可打开句级底栏。"', body)

    def test_old_error_only_gate_is_caught(self) -> None:
        """证明能抓旧行为：旧只看错误句的判断不再出现在轻点 / 置灰 / 提示条。"""
        src = self._src()
        self.assertNotIn("guard captionJumpBlockedReason == nil else { return }", src)
        self.assertNotIn("captionJumpBlockedReason == nil ? 1 : 0.35", src)
        self.assertNotIn("&& captionJumpBlockedReason == nil,", src)


class CaptionsBlockedOpacityDirectionHundredTenth(unittest.TestCase):
    """第一百一十关（置灰写反，编译修补）：第一百零九关把置灰从
    `.opacity(captionJumpBlockedReason == nil ? 1 : 0.35)` 改名为 captionJumpBlocked 时，
    三元两个结果没跟着对调，写成了 `.opacity(captionJumpBlocked ? 1 : 0.35)`。
    captionJumpBlocked 为真表示挡住：正常能播、播放器就是本集时字幕正文反而变灰；
    播放器有错误或还没切到本集、轻点不跳时反而正常亮度。
    新：`.opacity(context.jumpBlocked ? 0.35 : 1)`——挡住时 0.35，能跳时 1。
    轻点 guard !captionJumpBlocked、提示条 && !captionJumpBlocked、长按不变。"""

    PLAYER = APP / "PlayerView.swift"

    def _src(self) -> str:
        return self.PLAYER.read_text(encoding="utf-8")

    def test_blocked_is_dim_unblocked_is_full(self) -> None:
        src = self._src()
        self.assertEqual(src.count(".opacity(context.jumpBlocked ? 0.35 : 1)"), 2)
        self.assertEqual(src.count("jumpBlocked: captionJumpBlocked"), 2)

    def test_reversed_opacity_is_caught(self) -> None:
        """证明能抓写反：第一百零九关的反写法 `.opacity(captionJumpBlocked ? 1 : 0.35)` 不得出现。"""
        self.assertNotIn(".opacity(captionJumpBlocked ? 1 : 0.35)", self._src())
        self.assertNotIn(".opacity(context.jumpBlocked ? 1 : 0.35)", self._src())

    def test_tap_guard_and_tip_direction_unchanged(self) -> None:
        src = self._src()
        self.assertEqual(src.count("guard !context.jumpBlocked else { return }"), 2)
        self.assertEqual(src.count("jumpBlocked: captionJumpBlocked"), 2)
        self.assertIn("canSeekNodes: nodesSeekable && !captionJumpBlocked,", src)
        self.assertIn("canSeekLines: linesSeekable && !captionJumpBlocked,", src)
        self.assertNotIn(".disabled(captionJumpBlocked", src)


class ListenAlongNoteA11yNoJumpWhenBlockedHundredEleventh(unittest.TestCase):
    """第一百一十一关（读屏与屏幕不一致）：听中笔记时间戳按钮在禁用且没有原因句时，读屏退回「跳到 时间」。
    canJumpPlayback 含 player.isCurrent(episode)；jumpBlockedReason 只有 unavailableReason ?? errorText。
    播放器当前集不是本集、又没有错误句时（例如本集未校验，player.open 还在等 verifyEpisodeNow），
    按钮置灰禁用，读屏却念「跳到 …」，像还能跳。
    新：这种情况改读屏幕上已显示的「时间，笔记正文」（与「先听这几段」同一拼法），不新编原因句。
    可跳时读「跳到 时间，笔记正文」，有原因句时仍读原因句。禁用条件、置灰方向不变。
    关联点段禁用且无原因句时读的是屏幕上的点段原文，不含「跳到」，不改。
    「回到刚才」禁用且无原因句时读的是屏幕上的按钮名「回到刚才 …」，不改。"""

    SECTION = APP / "ListenAlongSection.swift"

    def _note_label(self) -> str:
        src = self.SECTION.read_text(encoding="utf-8")
        start = src.index('.accessibilityIdentifier("player.listenAlong.note.')
        return src[src.rindex(".accessibilityLabel(", 0, start):start]

    def test_blocked_without_reason_reads_visible_time_and_text(self) -> None:
        body = self._note_label()
        self.assertIn(': (jumpBlockedReason ?? "\\(listenClock(note.positionSec))，\\(note.text)")', body)

    def test_enabled_reads_jump_time_and_note_and_blocked_keeps_reason(self) -> None:
        body = self._note_label()
        self.assertIn('canJumpPlayback\n                        ? "跳到 \\(listenClock(note.positionSec))，\\(note.text)"', body)
        self.assertIn("(jumpBlockedReason ??", body)

    def test_old_jump_fallback_is_caught(self) -> None:
        """证明能抓旧行为：禁用分支不再退回「跳到 时间」。"""
        body = self._note_label()
        self.assertNotIn('jumpBlockedReason ?? "跳到', body)

    def test_disabled_and_opacity_direction_unchanged(self) -> None:
        src = self.SECTION.read_text(encoding="utf-8")
        start = src.index("    private func noteRow(")
        body = src[start:src.index('.accessibilityIdentifier("player.listenAlong.note.', start)]
        self.assertIn(".disabled(!canJumpPlayback)", body)
        self.assertIn(".opacity(canJumpPlayback ? 1 : 0.35)", body)
        self.assertNotIn(".opacity(canJumpPlayback ? 0.35 : 1)", body)


class GuidePointJumpBlockedWhenPlayerNotCurrentHundredTwelfth(unittest.TestCase):
    """第一百一十二关（点了没反应 / 读屏与屏幕不一致）：导读 Tab 要点在「播放器当前集不是本集」时能点、不变灰、点了不跳、无提示。
    播放页 EpisodeGuidePane.onJumpViewpoint → performPolicySeek，开头 !player.isCurrent(episode) 直接 return；
    jump 在调用 onJumpViewpoint 后返回 true，jumpRefused 为 false，不出拒绝提示。
    播放页 onAppear → openEpisode()，本集未校验时 player.open 等异步 verifyEpisodeNow。
    旧：.disabled(reason != nil || playbackBlockedReason != nil)、.opacity(playbackBlockedReason == nil ? 1 : 0.35)，
    playbackBlockedReason 只看 player.errorText。
    新：playbackJumpBlocked = 有错误句 || (播放页接线 onJumpViewpoint 非空 && !player.isCurrent(episode))；
    禁用、置灰（挡住 0.35，能跳 1）都用它；读屏 hint 在禁用且无原因句时为空，只念屏幕上的要点正文，不新编原因句。
    探针路径不传 onJumpViewpoint，走 player.jumpContinue（不在本集时自己 open），不受影响。"""

    GUIDE = APP / "ExtractDetailSection.swift"
    PLAYER = APP / "PlayerView.swift"

    def _src(self) -> str:
        return self.GUIDE.read_text(encoding="utf-8")

    def _jump_button(self) -> str:
        src = self._src()
        row_src = src[src.index("struct GuideTimelineRow: View, Equatable {"):]
        start = row_src.index("                Button {\n                    onJump()")
        src = row_src
        return src[start:src.index('.accessibilityIdentifier("point-listen-', start) + 320]

    def test_blocked_includes_not_current_only_when_player_wired(self) -> None:
        src = self._src()
        start = src.index("    private var playbackJumpBlocked: Bool {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("playbackBlockedReason != nil || (onJumpViewpoint != nil && !player.isCurrent(episode))", body)

    def test_disabled_and_opacity_direction(self) -> None:
        body = self._jump_button()
        self.assertIn(".disabled(reason != nil || playbackJumpBlocked)", body)
        self.assertIn(".opacity(playbackJumpBlocked ? 0.35 : 1)", body)
        self.assertNotIn(".opacity(playbackJumpBlocked ? 1 : 0.35)", body)
        self.assertNotIn("playbackBlockedReason == nil ? 1 : 0.35", body)

    def test_hint_drops_jump_promise_when_blocked_without_reason(self) -> None:
        body = self._jump_button()
        self.assertIn('(playbackJumpBlocked ? "" : "跳到这一句对应处，暂停时仅定位不出声")', body)

    def test_player_wires_on_jump_viewpoint_to_policy_seek(self) -> None:
        player = self.PLAYER.read_text(encoding="utf-8")
        start = player.index("                    ExtractDetailSection(\n                        episode: episode,")
        self.assertIn("onJumpViewpoint: onJumpViewpoint", player[start:start + 300])
        start = player.index("                    EpisodeGuidePane(\n                        episode: episode,")
        guide = player[start:player.index("\n                )", start)]
        self.assertIn("canJump: readingBindingValid && availability.canSeekEpisodeRuntime", guide)
        self.assertIn("guard readingBindingValid, let seconds = viewpoint.tStart", guide)
        self.assertIn("performPolicySeek(to: seconds, intent: .tapJump", guide)
        self.assertIn("|| !canJump", self._src())

    def test_probe_path_without_closure_opens_itself(self) -> None:
        """依据：不传 onJumpViewpoint 的探针路径走 jumpContinue；它在不在本集时自己 open。"""
        src = self._src()
        start = src.index("    private func jump(_ row: ListenViewpoint) -> Bool {")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("player.jumpContinue(episode: episode", body)


class ChromeTransportBlockedWhenPlayerNotCurrentHundredThirteenth(unittest.TestCase):
    """第一百一十三关（同屏矛盾 / 点了没反应）：播放页顶栏播控在「播放器当前集不是本集」时会控制上一集。
    播放页 onAppear → openEpisode()，本集未校验时 player.open 等异步 verifyEpisodeNow，这段时间播放器可能停在上一集。
    顶栏标题是本页 episode.title；播放/暂停 player.toggle()、快进退 player.skip、进度条 player.seek
    作用在播放器当前加载的内容上，不看是不是本集。
    旧：transportDisabled = player.errorText != nil || episode.unavailableReason != nil。
    新：再加 || !player.isCurrent(episode)；折叠态、展开态的播放/暂停、后退/前进 15 秒、进度条都接这个判断。
    进度条置灰 transportDisabled ? 0.4 : 1 方向不变（禁用时 0.4）。
    读屏在禁用且无原因句时退回按钮名「播放」/「后退 15 秒」/「播放进度」，不新编原因句，不改。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"
    MODEL = APP / "PlayerModel.swift"

    def _src(self) -> str:
        return self.CHROME.read_text(encoding="utf-8")

    def _disabled_body(self) -> str:
        src = self._src()
        start = src.index("    private var transportDisabled: Bool {")
        return src[start:src.index("\n    }\n", start)]

    def test_transport_disabled_includes_not_current(self) -> None:
        self.assertIn(
            "player.errorText != nil || episode.unavailableReason != nil || !player.isCurrent(episode)",
            self._disabled_body(),
        )

    def test_all_transport_controls_use_transport_disabled(self) -> None:
        src = self._src()
        self.assertEqual(src.count(".disabled(transportDisabled)"), 6)
        self.assertIn("disabled: transportDisabled,", src)

    def test_scrubber_opacity_direction_unchanged(self) -> None:
        src = self._src()
        self.assertIn(".opacity(transportDisabled ? 0.4 : 1)", src)
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.4)", src)

    def test_controls_act_on_loaded_player_content(self) -> None:
        model = self.MODEL.read_text(encoding="utf-8")
        start = model.index("    func toggle() {")
        self.assertNotIn("isCurrent", model[start:model.index("\n    }\n", start)])
        start = model.index("    func skip(_ delta: Double) {")
        self.assertNotIn("isCurrent", model[start:model.index("\n    }\n", start)])

    def test_old_gate_without_not_current_is_caught(self) -> None:
        """证明能抓旧行为：旧 transportDisabled 不含 !player.isCurrent(episode)。"""
        self.assertIn("!player.isCurrent(episode)", self._disabled_body())


class ListenAlongCaptureBlockedWhenPlayerNotCurrentHundredFourteenth(unittest.TestCase):
    """第一百一十四关（同屏矛盾 / 弄坏主路径）：听中笔记「+ 记下此刻」在播放器当前集不是本集时，
    显示上一集的 player.current 时间，且可点并把上一集时间戳错写入本集听中笔记。
    播放页 onAppear → openEpisode()，本集未校验时 player.open 等异步 verifyEpisodeNow，这段时间播放器可能停在上一集。
    旧：Button("+ 记下此刻（\\(listenClock(currentSec))）") 无禁用、无置灰、直接读 player.current。
    新：captureBlocked = !player.isCurrent(episode)；挡住时按钮文字改为「+ 记下此刻」（不显示上一集时间），
    .disabled(captureBlocked) 且 .opacity(captureBlocked ? 0.35 : 1)（挡住 0.35，可用 1）。"""

    SECTION = APP / "ListenAlongSection.swift"

    def _src(self) -> str:
        return self.SECTION.read_text(encoding="utf-8")

    def _capture_blocked_body(self) -> str:
        src = self._src()
        start = src.index("    private var captureBlocked: Bool {")
        return src[start:src.index("\n    }\n", start)]

    def _capture_button(self) -> str:
        src = self._src()
        start = src.index("let currentSec = clock.seconds.isFinite")
        return src[start:src.index('.accessibilityIdentifier("player.listenAlong.capture")', start) + 60]

    def test_capture_blocked_checks_player_not_current(self) -> None:
        self.assertIn("!player.isCurrent(episode)", self._capture_blocked_body())

    def test_capture_button_hides_stale_time_when_blocked(self) -> None:
        body = self._capture_button()
        self.assertIn('Button(captureBlocked ? "+ 记下此刻" : "+ 记下此刻（\\(listenClock(currentSec))）")', body)

    def test_capture_button_disabled_and_opacity_direction(self) -> None:
        body = self._capture_button()
        self.assertIn(".disabled(captureBlocked)", body)
        self.assertIn(".opacity(captureBlocked ? 0.35 : 1)", body)
        self.assertNotIn(".opacity(captureBlocked ? 1 : 0.35)", body)

    def test_old_unconditional_capture_button_is_caught(self) -> None:
        """证明能抓旧行为：旧写法无条件把 player.current 拼进按钮并允许点击。"""
        body = self._capture_button()
        self.assertNotIn('Button("+ 记下此刻（\\(listenClock(currentSec))）")', body)

    def test_episode_switch_still_cancels_open_capture(self) -> None:
        src = self._src()
        start = src.index(".onChange(of: episode.mediaKey)")
        body = src[start:src.index("\n        }", start)]
        self.assertIn("cancelCapture()", body)


class ChromeDisplayNotStaleWhenPlayerNotCurrentHundredFifteenth(unittest.TestCase):
    """第一百一十五关（同屏矛盾）：播放器当前集不是本集时（播放页刚打开未校验集、
    player.open 等异步 verifyEpisodeNow），顶栏标题已是本集 episode.title，
    旧直接读 player.isPlaying / player.current / player.duration，把上一集的暂停图标、
    进度条位置、已播时间和总时长错画在本集顶栏上。
    新：isCurrentPlaying / displayedCurrent / displayedDurationLabel / sliderUpper 均先判断
    player.isCurrent(episode)，不是当前集时图标显示 play.fill、进度与已播时间归 0、
    总时长退回本集 episode.durationLabel；倍速按钮与播控禁用逻辑不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def _src(self) -> str:
        return self.CHROME.read_text(encoding="utf-8")

    def _prop_body(self, header: str) -> str:
        src = self._src()
        start = src.index(header)
        return src[start:src.index("\n    }\n", start)]

    def test_play_icon_uses_current_episode_playing_state(self) -> None:
        src = self._src()
        body = self._prop_body("    private var isCurrentPlaying: Bool {")
        self.assertIn("player.isCurrent(episode) && player.isPlaying", body)
        self.assertEqual(src.count('Image(systemName: isCurrentPlaying ? "pause.fill" : "play.fill")'), 2)
        self.assertNotIn('Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")', src)

    def test_scrubber_and_elapsed_use_displayed_current(self) -> None:
        src = self._src()
        body = self._prop_body("    private var displayedCurrent: Double {")
        self.assertIn("guard player.isCurrent(episode) else { return 0 }", body)
        self.assertIn("return state.displayedCurrent(clock: clock)", body)
        section = src.split("private struct PlayerProgressSection: View", 1)[1].split("private struct WarmPaperScrubber", 1)[0]
        self.assertIn("@ObservedObject var clock: PlaybackClock", section)
        self.assertIn("return dragging ? scrub : clock.seconds", src.split("struct PlayerScrubState {", 1)[1].split("private struct PlayerProgressSection", 1)[0])
        self.assertIn("onCancel: cancelScrub", section)
        self.assertIn(".onChange(of: transportDisabled)", section)
        self.assertIn("get: { min(max(0, displayedCurrent), sliderUpper) }", src)
        self.assertIn("Text(listenClock(displayedCurrent))", src)
        self.assertNotIn("get: { min(max(0, dragging ? scrub : player.current), sliderUpper) }", src)
        self.assertNotIn("Text(listenClock(dragging ? scrub : player.current))", src)

    def test_duration_and_slider_upper_gate_on_is_current(self) -> None:
        src = self._src()
        dur_body = self._prop_body("    private var displayedDurationLabel: String {")
        self.assertIn("player.isCurrent(episode) && player.duration > 0", dur_body)
        self.assertIn("episode.durationLabel", dur_body)
        self.assertIn("Text(displayedDurationLabel)", src)
        self.assertNotIn("Text(player.duration > 0 ? listenClock(player.duration) : episode.durationLabel)", src)

        upper_body = self._prop_body("    private var sliderUpper: Double {")
        self.assertIn("player.isCurrent(episode) && player.duration > 1", upper_body)
        self.assertIn("max(episode.durationSec ?? 0, 1)", upper_body)

    def test_speed_tap_and_long_press_are_exclusive_and_all_choices_accessible(self) -> None:
        src = self._src()
        start = src.index("private struct SpeedPicker:")
        picker = src[start:src.index("private var markFinishedSlot:", start)]
        self.assertNotIn("Menu {", picker)
        self.assertIn("LongPressGesture(minimumDuration: 0.5).exclusively(before: TapGesture())", picker)
        self.assertIn("case .first: presented = true", picker)
        self.assertIn("case .second: cycle()", picker)
        self.assertIn(".popover(isPresented: $presented)", picker)
        self.assertIn("ForEach(ListenSpeed.allCases)", picker)
        self.assertIn("select(choice)", picker)
        self.assertIn(".accessibilityAddTraits(choice == selected ? .isSelected : [])", picker)

    def test_scrubber_opacity_and_speed_menu_guarded(self) -> None:
        src = self._src()
        self.assertIn(".opacity(transportDisabled ? 0.4 : 1)", src)
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.4)", src)
        speed_start = src.index("// 槽位 5：单一倍速文字入口")
        speed_block = src[speed_start:src.index('.accessibilityIdentifier("player.speed")', speed_start) + 45]
        self.assertIn("SpeedPicker(", speed_block)
        self.assertIn(".disabled(transportDisabled)", speed_block)
        self.assertIn(".opacity(transportDisabled ? 0.35 : 1)", speed_block)
        self.assertEqual(speed_block.count("guard valid(target)"), 2)
        self.assertIn("player.accepts(target, page: page)", src)
        self.assertIn(".id(target)", speed_block)

    def test_old_stale_player_reads_are_caught(self) -> None:
        """证明能抓旧行为：旧写法直接把上一集的 isPlaying / current / duration 画进顶栏。"""
        src = self._src()
        self.assertNotIn('Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")', src)
        self.assertNotIn("get: { min(max(0, dragging ? scrub : player.current), sliderUpper) }", src)
        self.assertNotIn("Text(listenClock(dragging ? scrub : player.current))", src)
        self.assertNotIn("Text(player.duration > 0 ? listenClock(player.duration) : episode.durationLabel)", src)
        self.assertNotIn(
            "    private var sliderUpper: Double {\n"
            "        player.duration > 1 ? player.duration : max(episode.durationSec ?? 0, 1)\n"
            "    }",
            src,
        )


class ChromeTransportA11yMatchesIconHundredSixteenth(unittest.TestCase):
    """第一百一十六关（读屏与屏幕不一致）：播放器当前集不是本集且无错误原因时，
    播放/暂停按钮图标已通过 isCurrentPlaying 显示 play.fill，
    旧 transportAccessibilityLabel 回退仍读上一集 player.isPlaying，会念「暂停」。
    新：transportAccessibilityLabel 的禁用回退与启用态均改用 isCurrentPlaying，
    与屏幕图标共用同一口径；禁用态仍优先念 unavailableReason / errorText；
    倍速按钮与置灰方向不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def _src(self) -> str:
        return self.CHROME.read_text(encoding="utf-8")

    def _prop_body(self, header: str) -> str:
        src = self._src()
        start = src.index(header)
        return src[start:src.index("\n    }\n", start)]

    def test_transport_a11y_uses_is_current_playing(self) -> None:
        body = self._prop_body("    private var transportAccessibilityLabel: String {")
        self.assertEqual(body.count('isCurrentPlaying ? "暂停" : "播放"'), 2)
        self.assertNotIn("player.isPlaying", body)

    def test_transport_a11y_preserves_error_reason_priority(self) -> None:
        body = self._prop_body("    private var transportAccessibilityLabel: String {")
        self.assertIn("if transportDisabled {", body)
        self.assertIn("episode.unavailableReasonLabel", body)
        # 第一百一十八关起：经 currentPlayerError 只采信当前集的 player.errorText。
        self.assertIn("currentPlayerError", body)

    def test_transport_a11y_and_icon_share_is_current_playing_source(self) -> None:
        src = self._src()
        playing_body = self._prop_body("    private var isCurrentPlaying: Bool {")
        self.assertIn("player.isCurrent(episode) && player.isPlaying", playing_body)
        self.assertEqual(src.count('Image(systemName: isCurrentPlaying ? "pause.fill" : "play.fill")'), 2)
        self.assertEqual(src.count(".accessibilityLabel(transportAccessibilityLabel)"), 2)

    def test_old_stale_transport_a11y_is_caught(self) -> None:
        """证明能抓旧行为：旧写法在 transportAccessibilityLabel 里直接读 player.isPlaying。"""
        body = self._prop_body("    private var transportAccessibilityLabel: String {")
        self.assertNotIn('player.isPlaying ? "暂停" : "播放"', body)
        self.assertNotIn("player.isPlaying", body)

    def test_scrubber_opacity_and_speed_menu_guarded(self) -> None:
        src = self._src()
        self.assertIn(".opacity(transportDisabled ? 0.4 : 1)", src)
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.4)", src)
        speed_start = src.index("// 槽位 5：单一倍速文字入口")
        speed_block = src[speed_start:src.index('.accessibilityIdentifier("player.speed")', speed_start) + 45]
        self.assertIn("SpeedPicker(", speed_block)
        self.assertIn(".disabled(transportDisabled)", speed_block)
        self.assertIn(".opacity(transportDisabled ? 0.35 : 1)", speed_block)
        self.assertEqual(speed_block.count("guard valid(target)"), 2)
        self.assertIn("player.accepts(target, page: page)", src)
        self.assertIn(".id(target)", speed_block)


class ChromeTransportButtonsOpacityWhenDisabledHundredSeventeenth(unittest.TestCase):
    """第一百一十七关（点了没反应 / 同屏矛盾）：播放页顶栏全部 5 个播控按钮
    （折叠态后退 15 秒、折叠态播放/暂停；展开态后退 15 秒、展开态播放/暂停、展开态前进 15 秒）
    均使用 .buttonStyle(.plain) 与显式颜色/砖红圆底，仅设 .disabled(transportDisabled) 不会变灰。
    旧：禁用时进度条已 .opacity(transportDisabled ? 0.4 : 1) 变灰，但 5 个播控按钮仍鲜亮如可点
    （折叠态甚至无错误区提示），点下去毫无反应。
    新：5 个播控按钮统一补 .opacity(transportDisabled ? 0.35 : 1)（挡住时 0.35，可用时 1）；
    进度条置灰与倍速按钮不变，不改播放逻辑。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def _src(self) -> str:
        return self.CHROME.read_text(encoding="utf-8")

    def _section(self, start_marker: str, end_marker: str) -> str:
        src = self._src()
        start = src.index(start_marker)
        return src[start:src.index(end_marker, start)]

    def test_all_six_transport_buttons_dim_when_disabled(self) -> None:
        src = self._src()
        self.assertEqual(src.count(".disabled(transportDisabled)"), 6)
        self.assertEqual(src.count(".opacity(transportDisabled ? 0.35 : 1)"), 6)

    def test_each_collapsed_and_expanded_button_dims_when_disabled(self) -> None:
        collapsed = self._section("    private var collapsedBar: some View {", "    // MARK: - 展开态控制区")
        self.assertEqual(collapsed.count(".disabled(transportDisabled)"), 2)
        self.assertEqual(collapsed.count(".opacity(transportDisabled ? 0.35 : 1)"), 2)

        expanded = self._section("    private var expandedControls: some View {", "    @ViewBuilder\n    private var markFinishedSlot:")
        self.assertEqual(expanded.count(".disabled(transportDisabled)"), 4)
        self.assertEqual(expanded.count(".opacity(transportDisabled ? 0.35 : 1)"), 4)

    def test_opacity_direction_is_dim_when_disabled(self) -> None:
        src = self._src()
        matches = re.findall(r"\.opacity\(transportDisabled\s*\?\s*([0-9.]+)\s*:\s*([0-9.]+)\)", src)
        # 6 个播控按钮（0.35 : 1）+ 1 个进度条（0.4 : 1）= 7 处
        self.assertEqual(len(matches), 7)
        for when_disabled, when_enabled in matches:
            self.assertLess(
                float(when_disabled),
                float(when_enabled),
                f"transportDisabled 为 true 时应更暗，实际 {when_disabled} vs {when_enabled}",
            )
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.35)", src)

    def test_old_undimmed_transport_buttons_are_caught(self) -> None:
        """证明能抓旧行为：旧写法在 .disabled(transportDisabled) 后直接接 accessibilityIdentifier，无置灰。"""
        src = self._src()
        old_pattern = re.compile(
            r"\.disabled\(transportDisabled\)\s*\n\s*\.accessibilityIdentifier\(\"player\.(skip\.back|skip\.forward|transport)\"\)"
        )
        self.assertIsNone(old_pattern.search(src))

    def test_scrubber_opacity_and_speed_menu_guarded(self) -> None:
        src = self._src()
        self.assertIn(".opacity(transportDisabled ? 0.4 : 1)", src)
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.4)", src)
        speed_start = src.index("// 槽位 5：单一倍速文字入口")
        speed_block = src[speed_start:src.index('.accessibilityIdentifier("player.speed")', speed_start) + 45]
        self.assertIn("SpeedPicker(", speed_block)
        self.assertIn(".disabled(transportDisabled)", speed_block)
        self.assertIn(".opacity(transportDisabled ? 0.35 : 1)", speed_block)
        self.assertEqual(speed_block.count("guard valid(target)"), 2)
        self.assertIn("player.accepts(target, page: page)", src)
        self.assertIn(".id(target)", speed_block)


class ChromeErrorNotStaleWhenPlayerNotCurrentHundredEighteenth(unittest.TestCase):
    """第一百一十八关（同屏矛盾 / 读屏与屏幕不一致）：播放器当前集不是本集时（例如上一集 A
    报错「这段音频打不开。」/「音频还在从 iCloud 下载…」，用户返回资料库点进未校验的本集 B，
    player.open 等异步 verifyEpisodeNow），player.errorText 仍是上一集的错误。
    旧：顶栏错误区与 3 处播控读屏（播放/暂停、快进退、进度条）直接读 player.errorText，
    把上一集的错误文案、「重新读取」按钮和读屏错误原因错挂到本集。
    新：新增 currentPlayerError = player.isCurrent(episode) ? player.errorText : nil，
    错误区与 3 处读屏全部改用 currentPlayerError；本集 unavailableReason 优先不变，
    transportDisabled / 置灰方向 / 倍速按钮不变。"""

    CHROME = APP / "EpisodePlayerChromeView.swift"

    def _src(self) -> str:
        return self.CHROME.read_text(encoding="utf-8")

    def _prop_body(self, header: str) -> str:
        src = self._src()
        start = src.index(header)
        return src[start:src.index("\n    }\n", start)]

    def test_current_player_error_gates_on_is_current(self) -> None:
        body = self._prop_body("    private var currentPlayerError: String? {")
        self.assertIn("player.isCurrent(episode) ? player.errorText : nil", body)

    def test_error_banner_uses_current_player_error(self) -> None:
        src = self._src()
        self.assertIn("if let errorText = episode.unavailableReasonLabel ?? currentPlayerError {", src)
        self.assertNotIn("if let errorText = episode.unavailableReason?.rawValue ?? player.errorText {", src)

    def test_all_three_a11y_labels_use_current_player_error(self) -> None:
        for header in (
            "    private var transportAccessibilityLabel: String {",
            "    private func skipAccessibilityLabel(_ enabledLabel: String) -> String {",
            "    private var scrubberAccessibilityLabel: String {",
        ):
            body = self._prop_body(header)
            self.assertIn("?? currentPlayerError", body, f"{header} 应使用 currentPlayerError")
            self.assertNotIn("?? player.errorText", body, f"{header} 不应直接读未门控的 player.errorText")

    def test_old_ungated_player_error_reads_are_caught(self) -> None:
        """证明能抓旧行为：顶栏错误区与 3 处播控读屏里不再出现未按 isCurrent 门控的 ?? player.errorText。"""
        src = self._src()
        self.assertNotIn("?? player.errorText", src)

    def test_transport_disabled_opacity_and_speed_menu_guarded(self) -> None:
        src = self._src()
        disabled_body = self._prop_body("    private var transportDisabled: Bool {")
        self.assertIn(
            "player.errorText != nil || episode.unavailableReason != nil || !player.isCurrent(episode)",
            disabled_body,
        )
        self.assertEqual(src.count(".opacity(transportDisabled ? 0.35 : 1)"), 6)
        self.assertIn(".opacity(transportDisabled ? 0.4 : 1)", src)
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.35)", src)
        self.assertNotIn(".opacity(transportDisabled ? 1 : 0.4)", src)
        speed_start = src.index("// 槽位 5：单一倍速文字入口")
        speed_block = src[speed_start:src.index('.accessibilityIdentifier("player.speed")', speed_start) + 45]
        self.assertIn("SpeedPicker(", speed_block)
        self.assertIn(".disabled(transportDisabled)", speed_block)
        self.assertIn(".opacity(transportDisabled ? 0.35 : 1)", speed_block)
        self.assertEqual(speed_block.count("guard valid(target)"), 2)
        self.assertIn("player.accepts(target, page: page)", src)
        self.assertIn(".id(target)", speed_block)


class CaptionJumpBlockedReasonNotStaleWhenPlayerNotCurrentHundredNineteenth(unittest.TestCase):
    """第一百一十九关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：播放器当前集不是本集时
    （例如上一集 A 报错「这段音频打不开。」或「未能恢复上次播放位置，请点「重新读取」。」，
    用户返回资料库点进未校验的本集 B，player.open 还在等异步 verifyEpisodeNow），
    player.errorText 仍是上一集的错误。
    第一百一十八关已让顶栏不再显示上一集错误和「重新读取」按钮，但字幕页
    captionJumpBlockedReason 仍直接读未门控的 player.errorText，导致字幕正文每条分段与
    译稿句的读屏 captionJumpHint 仍在念上一集错误（甚至叫人去点屏幕上不存在的「重新读取」）。
    新：captionJumpBlockedReason 仅在 player.isCurrent(episode) 时采信 player.errorText；
    不是本集时返回 nil，captionJumpBlocked 仍因 !player.isCurrent(episode) 为 true，
    保持轻点拦阻、0.35 置灰与长按可用，读屏回退到「长按仍可打开句级底栏。」。"""

    PLAYER_VIEW = APP / "PlayerView.swift"

    def _src(self) -> str:
        return self.PLAYER_VIEW.read_text(encoding="utf-8")

    def _prop_body(self, header: str) -> str:
        src = self._src()
        start = src.index(header)
        return src[start:src.index("\n    }\n", start)]

    def test_caption_jump_blocked_reason_gates_on_is_current(self) -> None:
        body = self._prop_body("    private var captionJumpBlockedReason: String? {")
        self.assertIn("guard player.isCurrent(episode),", body)
        self.assertIn("let text = player.errorText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {", body)
        self.assertLess(
            body.index("player.isCurrent(episode)"),
            body.index("player.errorText"),
            "必须先判 player.isCurrent(episode) 再读 player.errorText",
        )

    def test_old_ungated_caption_jump_blocked_reason_is_caught(self) -> None:
        """证明能抓旧行为：旧写法直接 guard let text = player.errorText?.trimmingCharacters，不检查 isCurrent。"""
        body = self._prop_body("    private var captionJumpBlockedReason: String? {")
        self.assertNotIn("guard let text = player.errorText?.trimmingCharacters", body)

    def test_caption_jump_still_blocked_when_not_current(self) -> None:
        body = self._prop_body("    private var captionJumpBlocked: Bool {")
        self.assertIn("captionJumpBlockedReason != nil || !player.isCurrent(episode)", body)

    def test_caption_jump_hint_falls_back_to_long_press_only_when_reason_nil(self) -> None:
        src = self._src()
        hint_body = self._prop_body("    private var captionJumpHint: String {")
        self.assertIn("guard let reason = captionJumpBlockedReason else {", hint_body)
        self.assertIn('return captionJumpBlocked ? "长按仍可打开句级底栏。" : "轻点跳转，长按打开句级底栏"', hint_body)
        self.assertEqual(src.count(".accessibilityHint(context.jumpHint)"), 2)
        self.assertEqual(src.count("jumpHint: captionJumpHint"), 2)

    def test_opacity_direction_and_no_row_disabled_unchanged(self) -> None:
        src = self._src()
        self.assertEqual(src.count(".opacity(context.jumpBlocked ? 0.35 : 1)"), 2)
        self.assertEqual(src.count("jumpBlocked: captionJumpBlocked"), 2)
        self.assertNotIn(".opacity(captionJumpBlocked ? 1 : 0.35)", src)
        self.assertIn("canSeekNodes: nodesSeekable && !captionJumpBlocked,", src)
        self.assertIn("canSeekLines: linesSeekable && !captionJumpBlocked,", src)


class GuidePointBlockedReasonNotStaleWhenPlayerNotCurrentHundredTwentieth(unittest.TestCase):
    """第一百二十关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：
    播放器当前集不是本集时，导读页「点段跳听」要点的 playbackBlockedReason 仍直接读上一集的 player.errorText。
    旧：guard let text = player.errorText?.trimmingCharacters(...) 不检查 player.isCurrent(episode)。
    第一百一十八关已让顶栏不显示上一集错误和「重新读取」按钮，但导读页每条要点的读屏提示仍念上一集错误
    （若含「请点「重新读取」。」更是屏幕上不存在控件的假指路）；且在 onJumpViewpoint == nil 的路径下
    还会借 playbackBlockedReason != nil 误禁用本集要点。
    新：playbackBlockedReason 先判 guard player.isCurrent(episode),；不是本集时返回 nil。
    播放页内 playbackJumpBlocked 仍因 (onJumpViewpoint != nil && !player.isCurrent(episode)) 为 true
    （保持禁用与 0.35 置灰），读屏回退到空提示，只念要点正文。"""

    EXTRACT = APP / "ExtractDetailSection.swift"

    def _src(self) -> str:
        return self.EXTRACT.read_text(encoding="utf-8")

    def _prop_body(self, header: str) -> str:
        src = self._src()
        start = src.index(header)
        return src[start:src.index("\n    }\n", start)]

    def test_playback_blocked_reason_gates_on_is_current(self) -> None:
        body = self._prop_body("    private var playbackBlockedReason: String? {")
        self.assertIn("guard player.isCurrent(episode),", body)
        self.assertIn("let text = player.errorText?.trimmingCharacters", body)
        self.assertLess(
            body.index("player.isCurrent(episode)"),
            body.index("player.errorText"),
        )

    def test_old_ungated_playback_blocked_reason_is_caught(self) -> None:
        """证明能抓旧行为：旧写法直接 guard let text = player.errorText?.trimmingCharacters，不检查 isCurrent。"""
        body = self._prop_body("    private var playbackBlockedReason: String? {")
        self.assertNotIn("guard let text = player.errorText?.trimmingCharacters", body)

    def test_playback_jump_still_blocked_when_not_current_in_player(self) -> None:
        body = self._prop_body("    private var playbackJumpBlocked: Bool {")
        self.assertIn("playbackBlockedReason != nil || (onJumpViewpoint != nil && !player.isCurrent(episode))", body)

    def test_voiceover_hint_falls_back_to_empty_when_reason_nil_and_blocked(self) -> None:
        src = self._src()
        self.assertIn(
            '.accessibilityHint(reason ?? playbackBlockedReason ?? (playbackJumpBlocked ? "" : "跳到这一句对应处，暂停时仅定位不出声"))',
            src,
        )

    def test_opacity_direction_and_disabled_unchanged(self) -> None:
        src = self._src()
        self.assertIn(".disabled(reason != nil || playbackJumpBlocked)", src)
        self.assertIn(".opacity(playbackJumpBlocked ? 0.35 : 1)", src)
        self.assertNotIn(".opacity(playbackJumpBlocked ? 1 : 0.35)", src)


class ListenAlongJumpBlockedReasonNotStaleWhenPlayerNotCurrentHundredTwentyFirst(unittest.TestCase):
    """第一百二十一关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：
    播放器当前集不是本集时，听中笔记（ListenAlongSection）的 jumpBlockedReason 仍直接读上一集的 player.errorText。
    旧：episode.unavailableReason?.rawValue ?? player.errorText 不检查 player.isCurrent(episode)。
    第一百一十八关已让顶栏不显示上一集错误和「重新读取」按钮，但听中笔记每条时间戳按钮与关联点段按钮的
    读屏仍念上一集错误（若含「请点「重新读取」。」更是屏幕上不存在控件的假指路）。
    新：仅在 player.isCurrent(episode) 时采信 player.errorText；不是本集时返回本集 unavailableReason 或 nil，
    canJumpPlayback 仍因 player.isCurrent(episode) 为 false 保持禁用与 0.35 置灰，
    读屏回退到屏幕上已显示的「时间，笔记正文」与关联要点正文。"""

    SECTION = APP / "ListenAlongSection.swift"

    def _src(self) -> str:
        return self.SECTION.read_text(encoding="utf-8")

    def _prop_body(self, header: str) -> str:
        src = self._src()
        start = src.index(header)
        return src[start:src.index("\n    }\n", start)]

    def test_jump_blocked_reason_gates_on_is_current(self) -> None:
        body = self._prop_body("    private var jumpBlockedReason: String? {")
        self.assertIn("episode.unavailableReasonLabel ?? (player.isCurrent(episode) ? player.errorText : nil)", body)
        self.assertLess(
            body.index("player.isCurrent(episode)"),
            body.index("player.errorText"),
            "必须先判 player.isCurrent(episode) 再读 player.errorText",
        )

    def test_old_ungated_jump_blocked_reason_is_caught(self) -> None:
        """证明能抓旧行为：旧写法直接 ?? player.errorText，不检查 player.isCurrent(episode)。"""
        body = self._prop_body("    private var jumpBlockedReason: String? {")
        self.assertNotIn("episode.unavailableReason?.rawValue ?? player.errorText", body)

    def test_can_jump_playback_still_requires_is_current(self) -> None:
        body = self._prop_body("    private var canJumpPlayback: Bool {")
        self.assertIn("&& player.isCurrent(episode)", body)
        self.assertIn("&& player.errorText == nil", body)

    def test_voiceover_labels_fall_back_to_visible_text_when_reason_nil(self) -> None:
        src = self._src()
        self.assertIn(
            ': (jumpBlockedReason ?? "\\(listenClock(note.positionSec))，\\(note.text)")',
            src,
        )
        self.assertIn(
            "canJumpPlayback ? text : (jumpBlockedReason ?? text)",
            src,
        )

    def test_opacity_direction_and_disabled_unchanged(self) -> None:
        src = self._src()
        self.assertEqual(src.count(".disabled(!canJumpPlayback)"), 2)
        self.assertEqual(src.count(".opacity(canJumpPlayback ? 1 : 0.35)"), 2)
        self.assertNotIn(".opacity(canJumpPlayback ? 0.35 : 1)", src)
        self.assertIn(".opacity(captureBlocked ? 0.35 : 1)", src)
        self.assertNotIn(".opacity(captureBlocked ? 1 : 0.35)", src)


class SentenceSheetBlockedReasonNotStaleWhenPlayerNotCurrentHundredTwentySecond(unittest.TestCase):
    """第一百二十二关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：
    播放器当前集不是本集时，字幕长按打开的句级底栏（EpisodeSentenceSheetView）仍直接传入上一集的 player.errorText。
    旧：PlayerView 传 playFromHereBlockedReason: episode.unavailableReason?.rawValue ?? player.errorText，
    不检查 player.isCurrent(episode)。第一百零五至一百零九关、一百一十九关明确保留长按字幕打开句级底栏，
    第一百一十八关已让顶栏不显示上一集错误和「重新读取」按钮，但句级底栏「从这里播放」的读屏仍把上一集错误
    念给本集（若含「请点「重新读取」。」更是屏幕上不存在控件的假指路）。
    新：仅在 player.isCurrent(episode) 时采信 player.errorText；不是本集时返回本集 unavailableReason 或 nil，
    canPlayFromHere 仍因 player.isCurrent(episode) 为 false 保持禁用与 0.35 置灰，
    读屏回退到屏幕上显示的「从这里播放」。"""

    PLAYER = APP / "PlayerView.swift"
    SHEET = APP / "EpisodeSentenceSheetView.swift"

    def _sheet_call(self) -> str:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index(".sheet(item: $sentenceSheet)")
        return src[start:src.index("onPlayFromHere:", start)]

    def test_play_from_here_blocked_reason_gates_on_is_current(self) -> None:
        call = self._sheet_call()
        self.assertRegex(
            call,
            r"playFromHereBlockedReason:\s*episode\.unavailableReasonLabel\s*"
            r"\?\?\s*\(player\.isCurrent\(episode\) \? player\.errorText : nil\)",
        )
        reason_line = call[call.index("playFromHereBlockedReason:"):]
        self.assertLess(
            reason_line.index("player.isCurrent(episode)"),
            reason_line.index("player.errorText"),
            "必须先判 player.isCurrent(episode) 再读 player.errorText",
        )

    def test_old_ungated_play_from_here_blocked_reason_is_caught(self) -> None:
        """证明能抓旧行为：旧写法直接 ?? player.errorText，不检查 player.isCurrent(episode)。"""
        call = self._sheet_call()
        self.assertNotIn(
            "playFromHereBlockedReason: episode.unavailableReason?.rawValue ?? player.errorText",
            call,
        )

    def test_can_play_from_here_still_requires_is_current(self) -> None:
        call = self._sheet_call()
        self.assertIn("&& player.isCurrent(episode)", call)
        self.assertIn("&& player.errorText == nil", call)

    def test_sheet_voiceover_falls_back_to_visible_label_when_reason_nil(self) -> None:
        src = self.SHEET.read_text(encoding="utf-8")
        row = src[src.index("        case .playFromHere:"): src.index("        case .copy:")]
        self.assertIn('(playFromHereBlockedReason ?? "从这里播放")', row)

    def test_opacity_direction_and_disabled_unchanged(self) -> None:
        src = self.SHEET.read_text(encoding="utf-8")
        row = src[src.index("        case .playFromHere:"): src.index("        case .copy:")]
        self.assertIn(".disabled(!canPlayFromHere)", row)
        self.assertIn(".opacity(canPlayFromHere ? 1 : 0.35)", row)
        self.assertNotIn(".opacity(canPlayFromHere ? 0.35 : 1)", row)


class ReturnBackA11yNotStaleWhenPlayerNotCurrentHundredTwentyThird(unittest.TestCase):
    """第一百二十三关（同屏矛盾 / 读屏与屏幕不一致 / 假指路）：
    播放页底部浮条「回到刚才」按钮（player.seek.returnBack）在 .disabled / .opacity 中已按
    player.isCurrent(episode) 禁用置灰，但 .accessibilityLabel 仍直接写 ?? player.errorText，
    不检查 player.isCurrent(episode)。
    当播放器当前集不是本集且另一集存在 player.errorText（例如「这段音频打不开。」或
    「未能恢复上次播放位置，请点「重新读取」。」）时，顶栏已不再显示非本集错误与「重新读取」
    （第一百一十八关），但「回到刚才」按钮的读屏仍把非本集错误（甚至屏幕上不存在的「重新读取」）
    念给本集。
    新：仅在 player.isCurrent(episode) 时采信 player.errorText；不是本集时只看本集
    unavailableReason，无本集不可用原因时回退到屏幕上已显示的「回到刚才 时间」；
    按钮的禁用条件与置灰方向（可播 1 / 不可播 0.35）保持不变。"""

    PLAYER = APP / "PlayerView.swift"

    def _return_back_button(self) -> str:
        src = self.PLAYER.read_text(encoding="utf-8")
        start = src.index("Button(action: onReturnBack)")
        end = src.index('.accessibilityIdentifier("player.seek.returnBack")', start)
        return src[start:end]

    def _a11y_block(self) -> str:
        btn = self._return_back_button()
        return btn[btn.index(".accessibilityLabel("):]

    def test_return_back_a11y_gates_error_text_on_is_current(self) -> None:
        a11y = self._a11y_block()
        self.assertRegex(
            a11y,
            r"episode\.unavailableReasonLabel\s*"
            r"\?\?\s*\(player\.isCurrent\(episode\) \? player\.errorText : nil\)\s*"
            r'\?\?\s*"回到刚才 \\\(listenClock\(anchor\.previousSeconds\)\)"',
        )
        self.assertLess(
            a11y.index("player.isCurrent(episode)"),
            a11y.index("player.errorText"),
            "必须先判 player.isCurrent(episode) 再读 player.errorText",
        )

    def test_old_ungated_error_text_in_return_back_a11y_is_caught(self) -> None:
        """证明能抓旧行为：旧写法直接 ?? player.errorText，不检查 player.isCurrent(episode)。"""
        a11y = self._a11y_block()
        self.assertNotRegex(
            a11y,
            r"\?\?\s*player\.errorText\b",
        )

    def test_disabled_and_opacity_direction_unchanged(self) -> None:
        btn = self._return_back_button()
        self.assertIn("|| !player.isCurrent(episode)", btn)
        self.assertIn("&& player.isCurrent(episode)", btn)
        self.assertIn(") ? 1 : 0.35", btn)
        self.assertNotIn(") ? 0.35 : 1", btn)


class TextReadingBenjiLabelWiringTests(unittest.TestCase):
    """文字朗读路径「本集」→「本篇」接线测试（播客路径与常量保持「本集」不变）。"""

    def test_point_listening_keeps_podcast_constant_and_adds_text_reading_branch(self) -> None:
        src = POINT_LISTENING.read_text(encoding="utf-8")
        self.assertIn('static let episodeNotJumpableLabel = "本集暂不支持跳听"', src)
        self.assertIn('static let textReadingNotJumpableLabel = "本篇暂不支持跳听"', src)
        self.assertIn("static func localizedRefusalLabel(_ label: String, isTextReading: Bool) -> String", src)
        detail = DETAIL.read_text(encoding="utf-8")
        self.assertIn("isTextReading: episode.isTextReading", detail)

    def test_guide_index_banner_has_text_reading_branches(self) -> None:
        src = BANNER.read_text(encoding="utf-8")
        self.assertIn('static let indexVerifiedButAudioUnverified = "本集暂时无法确认，暂不支持跳听"', src)
        self.assertIn('static let textReadingIndexVerifiedButAudioUnverified = "本篇暂时无法确认，暂不支持跳听"', src)
        self.assertIn('static let episodeUnavailable = "本集暂时无法播放，以下仅供阅读。"', src)
        self.assertIn('static let textReadingEpisodeUnavailable = "本篇暂时无法播放，以下仅供阅读。"', src)

    def test_player_and_sub_views_have_text_reading_benpian_branches(self) -> None:
        player = (APP / "PlayerView.swift").read_text(encoding="utf-8")
        self.assertIn('Button(episode.isTextReading ? "本篇信息" : "本集信息")', player)
        self.assertIn('.accessibilityLabel(episode.isTextReading ? "本篇更多" : "本集更多")', player)
        self.assertIn('.alert(episode.isTextReading ? "本篇信息" : "本集信息"', player)

        sheet = (APP / "EpisodeSentenceSheetView.swift").read_text(encoding="utf-8")
        self.assertIn('Text(target.isTextReading ? "本篇没有对应原文" : "本集没有对应原文")', sheet)

        note = (APP / "ListenNoteSection.swift").read_text(encoding="utf-8")
        self.assertIn(
            'isTextReading ? "点「保存」后写入本篇听后感；未经本人确认，不会写入人生星图。" : "点「保存」后写入本集听后感；未经本人确认，不会写入人生星图。"',
            note,
        )

        episode = EPISODE.read_text(encoding="utf-8")
        self.assertIn('case audio = "本集音频暂不可用"', episode)
        self.assertIn('case revision = "本集版本暂时无法确认"', episode)
        self.assertIn('case .audio: return "本篇音频暂不可用"', episode)
        self.assertIn('case .revision: return "本篇版本暂时无法确认"', episode)


