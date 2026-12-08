# 声间长文可听（`article_listen`）制作规范与边界

`article_listen` 是声间针对「单篇授权的中文长文」提供的可听制作入口（`scripts/article_listen_pipeline.py`），产出与声间一次做齐（one-pass）兼容的侧车文件。

## 1. 核心纪律与硬闸

1. **单篇授权（Mandatory Authorization）**
   - `init` / `synthesize` / `package` 均强制要求有效的 `--authorization`（或作业目录 `package-meta.json` 内已记录的非空授权串，长度至少 4 个字符）。
   - 无授权串直接拒绝初始化、合成与装订。
   - 单篇制作完成不代表自动入库或装机；写入私人库、推送手机或宣称 App 可听均须另行授权。

2. **与播客 / `article` / `book` 分轨**
   - 本条线的 `content_type` 固定为 `article_listen`，独立于 `scripts/studio_articles.py`（`content_type=article`）及播客/书听流水线。
   - **跳过 BaoCut**：中文长文直接设置 `baocut=not_applicable_for_zh_article_listen`，不走播客剪口播/BaoCut 流程。
   - **默认免费系统音色**：默认使用产品仓 `scripts/tts_backends.py` 的 `EdgeTTSBackend`（`edge-tts`），**禁止**默认或静默使用付费 Qwen TTS。

3. **朗读稿与导读纪律**
   - **不读图/动图**：遇到配图只口头说明或跳过，不朗读图片 OCR/无关图注。
   - **代码/提示词/表格**：改为口语化摘要，完整细节指向原文链接。
   - **链接**：只口头带过平台/路径名，不逐字朗读长 URL。
   - **第一人称归属**：正文第一人称归原作者，不篡改原文立场。
   - **实测时间轴**：章节时间戳仅来自 `ffprobe` 对分片音频与 `output.mp3` 的实测结果，**禁止**发明或估算时间戳。

4. **禁止公开电台与自动入队**
   - **禁止公开 RSS / 公开电台**：`article_listen` 仅服务于私人可听制作，不生成公开电台 Feed，不写入公开 RSS。
   - **不自动入队**：不修改监控表、不接入 `daily_scan` 自动入队。
   - **不写活库**：`package` 仅输出到作业目录下的 `sidecars/`，不写 `library.json`、不推私人桶、不自动装机。

## 2. CLI 用法

```bash
# 1) 初始化作业目录（必须带 --authorization）
python3 scripts/article_listen_pipeline.py init \
  --job /path/to/job \
  --authorization 't1961u 单篇点选：文章标题' \
  --title '文章标题' \
  --author '作者' \
  --source-url 'https://example.com/post' \
  --language zh

# 2) 按听感分章写稿到 <job>/sections/*.txt（可配 manifest.json），并在 <job>/GUIDE.md 填写「## 摘要」与至少 2 条「## 这一集里写到」

# 3) 实测分片合成（edge-tts + ffprobe）
python3 scripts/article_listen_pipeline.py synthesize --job /path/to/job

# 4) 装订并通过 studio_sidecars 校验
python3 scripts/article_listen_pipeline.py package --job /path/to/job
```

## 3. 侧车产物与校验

`package` 在 `<job>/sidecars/` 生成并校验以下文件：

- `transcript_zh.json`：通过 `studio_sidecars.validate_transcript_zh` 与 `require_first_publish_seekable_transcript`（绑定 `timeline=output.mp3.seconds` 与 `audio_sha256`）。
- `extract.live.json` / `extract.json`：通过 `studio_sidecars.validate_extract_packet`（`is_deep_ready=True`）。
- `point-listen.json`：由 `build_point_listen_from_bound_segments` 确定性构建，并通过 `validate_point_listen(..., transcript_summary=...)`（点段 ≥ 2 且绑定成片句轴）。
- `PACKAGE-RECEIPT.json` / `CHECKSUMS.json`：记录校验回执、SHA-256 与明确未执行边界（未写 `library.json`、未装机、未自动入队）。
