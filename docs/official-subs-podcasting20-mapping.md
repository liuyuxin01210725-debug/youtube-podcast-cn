# Podcasting 2.0 `podcast:transcript` 字段映射与独立实现说明

本文档记录声间「官方字幕优先」功能的净室字段映射关系，仅依据 Podcasting 2.0 公开规范中的 `<podcast:transcript>` 字段语义与声间既有 `scripts/podcast_captions.py:parse_vtt_pieces()` 契约独立实现。

## 字段映射表

| Podcasting 2.0 公开规范字段 | 声间契约与校验规则 | 自制夹具 | 实现文件 | 对应测试 |
|---|---|---|---|---|
| 命名空间 `https://podcastindex.org/namespace/1.0` 下 `<podcast:transcript>` | 仅在完整 `</item>` 结束时从该 item 收集，禁止 DTD/实体扩展 | `tests/test_studio_official_subs.py` 自制 RSS XML | `scripts/studio_public_fetch.py` (`parse_rss_items_streaming`) | `tests/test_studio_official_subs.py` |
| `url` 属性 | 必须是无凭据的公开 `https://` URL，保留原始查询参数，不经 `canonical_url()` 删参 | 带 `?token=sig123` 的自制 VTT URL | `scripts/studio_rss_transcript.py` (`resolve_episode_vtt`) | `tests/test_studio_official_subs.py` |
| `type` 属性 | 仅接受 MIME 基型为 `text/vtt` 或 `application/vtt`（忽略参数、大小写规范化）；拒 SRT/JSON | SRT / JSON / `text/vtt; charset=utf-8` 夹具 | `scripts/studio_rss_transcript.py` (`normalize_vtt_mime`) | `tests/test_studio_official_subs.py` |
| `language` 属性 | 显式 `en` 或有效 `en-*`（如 `en-US`）；缺省或非英文拒绝；等价重复声明折叠，多条不同英文轨判 `ambiguous` 弃用 | 多轨歧义、无语言、重复轨夹具 | `scripts/studio_rss_transcript.py` (`resolve_episode_vtt`) | `tests/test_studio_official_subs.py` |
| WebVTT 响应体与 cue | 响应 MIME 须为 `text/vtt` 或 `application/vtt`，带有效 `WEBVTT` 头，经 `parse_vtt_pieces()` 与 `raw_reference_pieces()` 产出英文片段与引用，`transcript_source='subtitles'` | 自制 WebVTT 含 `[Music]`、片尾致谢与对白 | `scripts/studio_rss_transcript.py` (`validate_vtt_payload`), `scripts/podcast_captions.py` (`parse_vtt_pieces`), `scripts/studio_engine.py` | `tests/test_studio_official_subs.py`, `tests/test_studio_engine.py` |
