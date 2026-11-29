# 声间离线切点校对建议（默认关闭）

把「句边界对齐 + 重叠钳制」做成可复用的离线工具。只读已有的 `point-listen.json` 与中文译稿副本，只输出建议文件，不写回正式库、iCloud 库、手机或 published 包。

独立重写，不是 SubCast `highlights.rs` 的副本（两仓 AGPL-3.0；详见同目录 `NOTICE`）。

## 离线可选定位与零耦合边界

- 本工具仅用于**人工离线切点校对**。
- **未接入也不得接入** `scripts/studio_publish_icloud.py`、`scripts/shengjian_current_promote.py`、`scripts/shengjian_remote_tip.py`、`scripts/studio_push_iphone.py` 及任何上架、发布、App UI 或自动入队链路。

## 如何关闭 / 开启

- **默认关闭**：不传 `--enable` 时，脚本直接以退出码 `2` 退出，不写任何文件。

```bash
# 默认关闭验证示例（退出码 2，不写任何文件）
python3 scripts/offline/clip_suggest.py \
  --transcript /path/to/transcript_zh.json \
  --point-listen /path/to/point-listen.json \
  --out /tmp/disabled-check.json
```

- **显式开启（只出建议）**：

```bash
python3 scripts/offline/clip_suggest.py --enable \
  --transcript /path/to/transcript_zh.json \
  --point-listen /path/to/point-listen.json \
  --extract /path/to/extract.live.json \
  --out /tmp/suggestion.json
```

`--extract` 可选，有则对照「先听这几段」三条是否换 id。`--duration` 可省略，默认读 `point-listen.json` 的 `provenance.duration_gate_seconds`。

## 输出安全护栏

- `--out` 拒绝写入「中文播客私人库」路径下（非零退出且不创建目录/文件）。
- `--out` 拒绝覆盖输入文件自身（非零退出且不修改原文件）。

## 未验证实验开关

- 「提问作尾」**默认关闭**。N-AF-02 无样本、未验证，不要当作默认规则。
- 若需试用，必须显式传入 `--enable-unverified-question-tail`（输出与日志均会标明未验证）。

## 仓外夹具回归复跑

使用 `--fixture-dir` 指向仓外只读单集夹具目录（内含 `transcript_zh.json`、`point-listen.json`、`extract.live.json`）复跑 N-AF-02 回归门：

```bash
bash scripts/offline/selftest.sh --fixture-dir /path/to/readonly/fixtures/naf02
```

也可直接调用回归模式（将临时产物输出到 `/tmp`）：

```bash
python3 scripts/offline/clip_suggest.py --enable --regress \
  --fixture-dir /path/to/readonly/fixtures/naf02 \
  --out /tmp/naf02-suggestion.json
```

通过门（详见 `scripts/offline/expected/naf02-gates.json`）：
- 半句开切：`27 -> 1`
- 半句收尾：`9 -> 2`
- 重叠对齐与钳制：只对齐 `3` 对大重叠，钳制后重叠归零（`0`）
- 「先听这几段」三条 ID 保持：`trunk-M01`、`trunk-M02-A03`、`trunk-M03-A06`

## 禁止事项

- **严禁**将私人库正式包正文（`transcript_zh.json`、`point-listen.json`、`extract.live.json`）提交到本仓库。
- **严禁**写入 `/Users/liuyuxin/Library/Mobile Documents/com~apple~CloudDocs/中文播客私人库/`。
- **严禁**装机、提 CURRENT 或修改发布/App UI 默认行为。
