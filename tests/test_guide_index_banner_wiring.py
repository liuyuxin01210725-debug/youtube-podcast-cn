#!/usr/bin/env python3
"""第四十八关：导读页顶部状态提示接线检查（无 swiftc 的 Linux 也能跑）。

Swift 行为检查见 `make test-guide-index-banner`（GuideIndexBannerChecks，三组夹具）。
这里锁住源码接线：
  - ExtractDetailSection.verify() 通过 GuideIndexBanner 决定顶部提示，不再内联旧两套文案；
  - 无点段 / 点段读不出 → GuideIndexBanner.noReadablePoints；
  - 点段已读出、之后成片/译稿核实失败 → 保留原「跳转已停用」句；
  - 三组夹具齐全。
  - 第四十九关：导读页每条目前的小标签 `PointListening.refusal` 在 index == nil（无可读点段）时
    返回 `PointListening.noReadablePointsLabel`（「尚无可用点段索引」），顶部提示由它拼出，二者同口径；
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

UNIFIED = "尚无可用点段索引，以下仅供阅读。"
OLD_ABSENT = "尚无成片绑定索引，以下仅供阅读。"
OLD_LABEL = "尚无成片绑定索引"
LABEL = "尚无可用点段索引"
POINT_LISTENING = APP / "PointListening.swift"
LATER_FAIL = "本集索引或成片尚无法核实，跳转已停用。"


def verify_body(src: str) -> str:
    start = src.index("private func verify() async {")
    end = src.index("\n    }\n", start)
    return src[start:end]


class GuideIndexBannerWiring(unittest.TestCase):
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
        self.assertIn("verificationError = GuideIndexBanner.message(index: indexState)", body)
        self.assertIn(
            "verificationError = GuideIndexBanner.message(index: .decoded, laterVerificationFailed: true)",
            body,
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
        # 导读页条目小标签：timelineItem 在 refusal 非空时显示 reason。
        src = DETAIL.read_text(encoding="utf-8")
        start = src.index("private func timelineItem(")
        body = src[start:src.index("\n    }\n", start)]
        self.assertIn("let reason = refusal(row)", body)
        self.assertIn("} else if let reason {", body)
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


if __name__ == "__main__":
    unittest.main()
