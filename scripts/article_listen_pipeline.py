#!/usr/bin/env python3
"""声间「单篇授权→长文中文可听」制作入口（article_listen）。

子命令：
  init        建作业目录（强制 --authorization）
  synthesize  按 sections/*.txt 实测分片 edge-tts 合成 + 拼接 + timeline.json
  package     装订 transcript_zh / extract / point-listen 并通过 studio_sidecars 校验

硬闸：
  - 单篇授权：init / synthesize / package 均强制校验非空 authorization
  - 中文长文：明确跳过 BaoCut（baocut=not_applicable_for_zh_article_listen）
  - 音色后端：默认 edge-tts；禁止默认或静默使用付费 Qwen TTS
  - 实测时间轴：章节时间轴仅来自 ffprobe 实测分片，禁止发明时间戳
  - 边界隔离：不写 library.json、不装机、不自动入队、不推私人桶
"""
from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import studio_sidecars as sidecars  # noqa: E402

DEFAULT_VOICE = 'zh-CN-YunyangNeural'
ALLOWED_TTS_BACKENDS = ('edge',)
BAOCUT_ZH_SKIP = 'not_applicable_for_zh_article_listen'
CONTENT_TYPE = 'article_listen'


class ArticleListenError(RuntimeError):
    """Raised when article_listen pipeline preconditions or validation fail."""


def ensure_authorization(value: str | None) -> str:
    """Validate single-article authorization token."""
    cleaned = (value or '').strip()
    if len(cleaned) < 4:
        raise ArticleListenError(
            '必须提供有效 authorization（单篇点选/明确授权标记，长度至少 4 个字符，例如 t1961u）'
        )
    return cleaned


def resolve_job_authorization(meta: dict | None, override: str | None = None) -> str:
    """Resolve authorization from CLI override or package-meta.json, failing if missing."""
    candidate = override if (override is not None and override.strip()) else (meta or {}).get('authorization')
    return ensure_authorization(candidate)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def ffprobe_duration(path: Path) -> float:
    """Measure exact audio duration in seconds via ffprobe."""
    proc = subprocess.run(
        [
            'ffprobe',
            '-v',
            'error',
            '-show_entries',
            'format=duration',
            '-of',
            'default=nw=1:nk=1',
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    dur = float(proc.stdout.strip())
    if not (0 < dur < 86400):
        raise ArticleListenError(f'音频时长异常 ({path}): {dur}')
    return dur


def work_id_from_source(source_url: str) -> str:
    return hashlib.sha256(source_url.encode('utf-8')).hexdigest()[:32]


def load_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding='utf-8'))


def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + '\n'
    path.write_text(raw, encoding='utf-8')


def _strip_leading_cue(body: str) -> str:
    return re.sub(r'^接下来是：[^\n]+\n+', '', body).strip()


def unique_span(text: str, used: set[str], min_len: int = 12) -> str:
    """Pick a compact unique span from chapter text for extract/point-listen binding."""
    compact = ''.join(text.split())
    parts = re.split(r'[。！？；\n]+', text)
    candidates = []
    for part in parts:
        segment = part.strip()
        if len(''.join(segment.split())) >= min_len:
            candidates.append(segment)
    for n in (24, 18, 30, 36):
        if len(compact) >= n:
            candidates.append(compact[:n])
            mid = max(0, len(compact) // 3)
            candidates.append(compact[mid:mid + n])
    for cand in candidates:
        needle = ''.join(cand.split())
        if len(needle) < min_len or needle in used:
            continue
        used.add(needle)
        return cand.strip()
    fallback = compact[: max(min_len, min(40, len(compact)))]
    used.add(fallback)
    return fallback


def init_job(
    *,
    job_dir: Path,
    authorization: str,
    title: str,
    author: str,
    source_url: str,
    language: str = 'zh',
) -> dict:
    """Initialize an article_listen job directory with explicit single-article authorization."""
    auth = ensure_authorization(authorization)
    job = Path(job_dir).resolve()
    if job.exists() and any(job.iterdir()):
        raise ArticleListenError(f'job 目录非空，拒绝覆盖: {job}')

    (job / 'sections').mkdir(parents=True, exist_ok=True)
    (job / 'audio' / 'fragments').mkdir(parents=True, exist_ok=True)

    baocut_mode = BAOCUT_ZH_SKIP if language.startswith('zh') else 'evaluate_separately'
    meta = {
        'content_type': CONTENT_TYPE,
        'title': title,
        'author': author,
        'source_url': source_url,
        'authorization': auth,
        'language': language,
        'audio_relpath': 'audio/output.mp3',
        'timeline_relpath': 'audio/timeline.json',
        'guide_relpath': 'GUIDE.md',
        'sections_dir': 'sections',
        'baocut': baocut_mode,
        'tts_backend': 'edge',
    }
    write_json(job / 'package-meta.json', meta)
    (job / 'SOURCE.md').write_text(
        f'# 原文来源\n\n- 标题：{title}\n- 作者：{author}\n- 原文：{source_url}\n'
        f'- 授权：{auth}\n- 语言：{language}\n- BaoCut：{baocut_mode}\n',
        encoding='utf-8',
    )
    (job / 'GUIDE.md').write_text(
        '# 导读 · 这一集里写到\n\n## 摘要\n\n（待填）\n\n## 这一集里写到\n\n- （待填）\n\n'
        '## 时间轴\n\n（synthesize / package 后由实测轴覆盖）\n',
        encoding='utf-8',
    )
    (job / 'reading-script.md').write_text(
        '# 朗读稿\n\n（按章节写入 sections/ 后可拼接）\n',
        encoding='utf-8',
    )
    return {
        'job': str(job),
        'content_type': CONTENT_TYPE,
        'authorization': auth,
        'baocut': baocut_mode,
        'next': '填写 sections/*.txt 与 GUIDE.md 后执行 synthesize → package',
    }


def _resolve_sections(job: Path, sec_dir: Path) -> tuple[list[Path], dict[str, str]]:
    manifest_path = sec_dir / 'manifest.json'
    if manifest_path.exists():
        order = json.loads(manifest_path.read_text(encoding='utf-8'))
        files = [
            job / item['path'] if 'path' in item else sec_dir / f"{item['id']}.txt"
            for item in order
        ]
        titles = {item.get('id'): item.get('title') for item in order if item.get('id')}
        return files, titles
    files = sorted(sec_dir.glob('*.txt'))
    return files, {}


def _concat_mp3_fragments(paths: list[Path], listing_path: Path, final_path: Path) -> None:
    listing_path.write_text(''.join(f"file '{p.resolve()}'\n" for p in paths), encoding='utf-8')
    partial = final_path.with_suffix('.partial.mp3')
    partial.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            'ffmpeg',
            '-nostdin',
            '-y',
            '-f',
            'concat',
            '-safe',
            '0',
            '-i',
            str(listing_path),
            '-c:a',
            'libmp3lame',
            '-b:a',
            '64k',
            '-ar',
            '24000',
            '-ac',
            '1',
            str(partial),
        ],
        check=True,
        capture_output=True,
    )
    partial.replace(final_path)


def synthesize_job(
    *,
    job_dir: Path,
    voice: str = DEFAULT_VOICE,
    backend_name: str = 'edge',
    authorization: str | None = None,
) -> dict:
    """Synthesize sections/*.txt using EdgeTTSBackend and record measured ffprobe timeline."""
    if backend_name not in ALLOWED_TTS_BACKENDS:
        raise ArticleListenError(
            f'禁止使用付费或未授权 TTS 后端 ({backend_name!r})；article_listen 仅允许 {ALLOWED_TTS_BACKENDS}'
        )

    job = Path(job_dir).resolve()
    meta_path = job / 'package-meta.json'
    if not meta_path.exists():
        raise ArticleListenError(f'缺少 package-meta.json，请先执行 init: {job}')
    meta = load_json(meta_path)
    resolve_job_authorization(meta, override=authorization)

    sec_dir = job / meta.get('sections_dir', 'sections')
    files, titles = _resolve_sections(job, sec_dir)
    if not files:
        raise ArticleListenError(f'sections 目录无 .txt 章节文件: {sec_dir}')

    # Lazy import so init/package/unit tests do not require edge_tts/aiohttp unless synthesizing.
    from tts_backends import EdgeTTSBackend, SynthesisRequest

    voice_map = {
        'default': voice,
        'male_1': voice,
        'male_2': voice,
        'male_3': voice,
        'female_1': voice,
        'female_2': voice,
    }
    backend = EdgeTTSBackend(voice_map=voice_map, book_synthesis=True)
    frag_dir = job / 'audio' / 'fragments'
    frag_dir.mkdir(parents=True, exist_ok=True)

    async def _run() -> tuple[list[dict], list[Path]]:
        chapters: list[dict] = []
        paths: list[Path] = []
        cursor = 0.0
        for path in files:
            text = path.read_text(encoding='utf-8').strip()
            if not text:
                raise ArticleListenError(f'章节文本为空: {path}')
            out = frag_dir / f'{path.stem}.mp3'
            print('SYNTH', path.name, 'chars', len(text), flush=True)
            await backend.synthesize(
                SynthesisRequest(text=text, voice_slot='default', style='documentary'),
                out,
            )
            dur = ffprobe_duration(out)
            cid = path.stem
            chapters.append({
                'id': cid,
                'title': titles.get(cid) or cid,
                'start_seconds': round(cursor, 3),
                'duration_seconds': round(dur, 3),
                'start_mmss': f'{int(cursor) // 60:02d}:{int(cursor) % 60:02d}',
                'path': str(out.relative_to(job)),
            })
            cursor += dur
            paths.append(out)
        return chapters, paths

    chapters, paths = asyncio.run(_run())
    final = job / meta['audio_relpath']
    _concat_mp3_fragments(paths, job / 'audio' / 'concat.txt', final)
    total = ffprobe_duration(final)
    timeline = {
        'voice': voice,
        'backend': 'edge-tts',
        'note': 'measured chapter timeline; no fake stamps',
        'total_duration_seconds': round(total, 3),
        'total_mmss': f'{int(total) // 60:02d}:{int(total) % 60:02d}',
        'chapters': chapters,
    }
    write_json(job / meta['timeline_relpath'], timeline)
    return {
        'audio': str(final),
        'duration': round(total, 3),
        'chapters': len(chapters),
        'backend': 'edge-tts',
        'baocut': meta.get('baocut', BAOCUT_ZH_SKIP),
    }


def build_transcript(
    *,
    chapters: list[dict],
    section_texts: dict[str, str],
    audio_sha256: str,
    generated_at: str,
) -> dict:
    segments = []
    for i, ch in enumerate(chapters):
        cid = ch['id']
        body = _strip_leading_cue(section_texts[cid])
        start = float(ch['start_seconds'])
        end = start + float(ch['duration_seconds'])
        segments.append({
            'id': f'seg-{i + 1:04d}-{cid}',
            'zh': body,
            'text': body,
            't_start': round(start, 3),
            't_end': round(end, 3),
            'chapter_id': cid,
            'chapter_title': ch['title'],
        })
    full_text = '\n'.join(seg['zh'] for seg in segments)
    return {
        'schema_version': 1,
        'generated_at': generated_at,
        'source': 'article-listen-measured-chapters',
        'timeline': sidecars.OUTPUT_TIMELINE,
        'audio_sha256': audio_sha256,
        'content_type': CONTENT_TYPE,
        'text': full_text,
        'segments': segments,
    }


def build_extract(
    *,
    work_id: str,
    packet_id: str,
    transcript_hash: str,
    guide_bullets: list[str],
    chapters: list[dict],
    section_texts: dict[str, str],
    summary_line: str,
    generated_at: str,
) -> dict:
    used_spans: set[str] = set()
    claims = []
    content_chapters = [c for c in chapters if c['id'] != '01-opening'] or chapters
    for idx, (bullet, ch) in enumerate(zip(guide_bullets, content_chapters), start=1):
        body = _strip_leading_cue(section_texts[ch['id']])
        span = unique_span(body, used_spans)
        start = float(ch['start_seconds'])
        end = start + float(ch['duration_seconds'])
        claims.append({
            'id': f'c-article-{idx}',
            'kind': 'claim',
            'status': 'candidate',
            'confidence': 0.8,
            'span': span,
            't_start': round(start, 3),
            't_end': round(end, 3),
            'point_type': 'article_takeaway',
            'text': bullet.strip(),
            'stance': 'neutral',
            'default_action': 'listen_seek',
            'attrs': {
                'chapter_id': ch['id'],
                'chapter_title': ch['title'],
            },
        })
    methods = []
    for idx, ch in enumerate(content_chapters[:4], start=1):
        body = _strip_leading_cue(section_texts[ch['id']])
        span = unique_span(body, used_spans, min_len=10)
        start = float(ch['start_seconds'])
        end = start + float(ch['duration_seconds'])
        methods.append({
            'id': f'm-chapter-{idx}',
            'kind': 'method',
            'status': 'candidate',
            'confidence': 0.8,
            'span': span,
            't_start': round(start, 3),
            't_end': round(end, 3),
            'point_type': 'article_chapter',
            'title': ch['title'],
            'steps': [ch['title'], f"从 {ch['start_mmss']} 听起"],
            'params': {'chapter_id': ch['id']},
            'cautions': ['完整细节请对照原文'],
            'default_action': 'listen_seek',
        })
    return {
        'packet_id': packet_id,
        'work_id': work_id,
        'schema_id': CONTENT_TYPE,
        'mode': 'deep',
        'status': 'ready',
        'created_at': generated_at,
        'model_meta': {
            'provider': 'article-listen-packager',
            'version': '2026-12-08',
            'note': '导读/先听由实测章节轴确定性装订，无新开付费 API',
        },
        'cost_units': 0,
        'summary_line': summary_line,
        'transcript_hash': transcript_hash,
        'claims': claims,
        'methods': methods,
        'entities': [],
        'quotes': [],
        'open_questions': [],
        'actions': [],
        'degraded_from': None,
        'pending_confirm_count': 0,
        'guide_bullets': guide_bullets,
        'content_type': CONTENT_TYPE,
    }


def parse_guide_bullets(guide_md: str) -> tuple[str, list[str]]:
    summary = ''
    bullets: list[str] = []
    mode = None
    for line in guide_md.splitlines():
        if line.startswith('## 摘要'):
            mode = 'summary'
            continue
        if line.startswith('## 这一集里写到'):
            mode = 'bullets'
            continue
        if line.startswith('## '):
            mode = None
            continue
        if mode == 'summary' and line.strip() and not line.startswith('#'):
            summary = (summary + ' ' + line.strip()).strip()
        if mode == 'bullets' and line.startswith('- '):
            bullets.append(line[2:].strip())
    if not bullets:
        raise ArticleListenError('GUIDE.md 缺少「这一集里写到」条目')
    if not summary:
        summary = bullets[0][:40]
    return summary, bullets


def package_job(
    job_dir: Path,
    *,
    out_dir: Path | None = None,
    authorization: str | None = None,
    duration_probe: Callable[[Path], float] | None = None,
) -> dict:
    """Package a measured article_listen job into validated 声间 sidecars."""
    job = Path(job_dir).resolve()
    out = (out_dir or (job / 'sidecars')).resolve()
    out.mkdir(parents=True, exist_ok=True)

    meta_path = job / 'package-meta.json'
    if not meta_path.exists():
        raise ArticleListenError(f'缺少 package-meta.json，拒绝装订: {job}')
    meta = load_json(meta_path)
    auth = resolve_job_authorization(meta, override=authorization)
    probe = duration_probe or ffprobe_duration

    audio_path = job / meta['audio_relpath']
    if not audio_path.exists():
        raise ArticleListenError(f'缺少成片音频: {audio_path}')
    timeline = load_json(job / meta['timeline_relpath'])
    chapters = timeline['chapters']
    if not chapters:
        raise ArticleListenError('timeline.json 缺少 chapters')

    guide_md = (job / meta['guide_relpath']).read_text(encoding='utf-8')
    summary_line, bullets = parse_guide_bullets(guide_md)

    section_texts: dict[str, str] = {}
    sec_dir = job / meta['sections_dir']
    for ch in chapters:
        p = sec_dir / f"{ch['id']}.txt"
        if not p.exists():
            raise ArticleListenError(f'缺少章节文本: {p}')
        section_texts[ch['id']] = p.read_text(encoding='utf-8')

    audio_sha = sha256_file(audio_path)
    duration = probe(audio_path)
    tl_total = float(timeline.get('total_duration_seconds') or duration)
    if abs(tl_total - duration) > 0.5:
        raise ArticleListenError(f'成片时长与 timeline 不一致: audio={duration} timeline={tl_total}')

    for ch in chapters:
        frag_rel = ch.get('path')
        if not frag_rel:
            continue
        frag = job / frag_rel
        if frag.exists():
            d = probe(frag)
            if abs(d - float(ch['duration_seconds'])) > 0.25:
                raise ArticleListenError(
                    f"章节 {ch['id']} 时长漂移: measured={d} recorded={ch['duration_seconds']}"
                )

    generated_at = datetime.now(timezone.utc).isoformat(timespec='seconds')
    work_id = meta.get('work_id') or work_id_from_source(meta['source_url'])
    transcript = build_transcript(
        chapters=chapters,
        section_texts=section_texts,
        audio_sha256=audio_sha,
        generated_at=generated_at,
    )
    tr_bytes = (json.dumps(transcript, ensure_ascii=False, indent=2, allow_nan=False) + '\n').encode('utf-8')
    tr_summary = sidecars.validate_transcript_zh(tr_bytes, expected_audio_sha256=audio_sha)
    sidecars.require_first_publish_seekable_transcript(
        tr_summary, expected_audio_sha256=audio_sha, duration_sec=duration
    )
    transcript_hash = tr_summary['transcript_hash']

    packet_id = f"{work_id}-article-listen-{generated_at.replace(':', '').replace('+', '')}"
    extract = build_extract(
        work_id=work_id,
        packet_id=packet_id,
        transcript_hash=transcript_hash,
        guide_bullets=bullets,
        chapters=chapters,
        section_texts=section_texts,
        summary_line=summary_line[:80],
        generated_at=generated_at,
    )
    ex_bytes = (json.dumps(extract, ensure_ascii=False, indent=2, allow_nan=False) + '\n').encode('utf-8')
    ex_summary = sidecars.validate_extract_packet(ex_bytes, episode_id=work_id)
    if not ex_summary['is_deep_ready']:
        raise ArticleListenError('extract packet 未达到 deep-ready')

    point = sidecars.build_point_listen_from_bound_segments(
        episode_id=work_id,
        audio_sha256=audio_sha,
        duration_sec=duration,
        transcript_summary=tr_summary,
        packet=extract,
    )
    if point is None:
        raise ArticleListenError('无法从绑定分片构建 point-listen（请检查 unique span）')
    pl_bytes = (json.dumps(point, ensure_ascii=False, indent=2, allow_nan=False) + '\n').encode('utf-8')
    sidecars.validate_point_listen(
        pl_bytes,
        episode_id=work_id,
        audio_sha256=audio_sha,
        duration_sec=duration,
        extract_packets=[extract],
        transcript_summary=tr_summary,
    )

    tr_path = out / sidecars.TRANSCRIPT_FILE
    ex_live_path = out / 'extract.live.json'
    ex_path = out / 'extract.json'
    pl_path = out / sidecars.POINT_LISTEN_FILE
    tr_path.write_bytes(tr_bytes)
    ex_live_path.write_bytes(ex_bytes)
    ex_path.write_bytes(ex_bytes)
    pl_path.write_bytes(pl_bytes)

    (out / 'GUIDE.md').write_text(guide_md, encoding='utf-8')
    write_json(out / 'chapters-timeline.json', timeline)

    receipt = {
        'schema_version': 1,
        'content_type': CONTENT_TYPE,
        'work_id': work_id,
        'packet_id': packet_id,
        'title': meta.get('title'),
        'author': meta.get('author'),
        'source_url': meta.get('source_url'),
        'authorization': auth,
        'baocut': meta.get('baocut', BAOCUT_ZH_SKIP),
        'audio_path': str(audio_path.relative_to(job)) if audio_path.is_relative_to(job) else str(audio_path),
        'audio_sha256': audio_sha,
        'duration_seconds': round(duration, 3),
        'transcript_hash': transcript_hash,
        'transcript_hash_sha256': tr_summary['transcript_hash_sha256'],
        'line_count': tr_summary['line_count'],
        'timed_line_count': tr_summary['timed_line_count'],
        'point_listen_count': len(point.get('viewpoints') or []),
        'claim_count': len(extract['claims']),
        'method_count': len(extract['methods']),
        'sidecars': {
            sidecars.TRANSCRIPT_FILE: sha256_file(tr_path),
            'extract.live.json': sha256_file(ex_live_path),
            'extract.json': sha256_file(ex_path),
            sidecars.POINT_LISTEN_FILE: sha256_file(pl_path),
        },
        'validation': {
            'transcript_zh': 'pass',
            'first_publish_seekable': 'pass',
            'extract_deep_ready': True,
            'point_listen': 'pass',
        },
        'not_done': [
            'not written to library.json',
            'not installed to phone',
            'not claimed App-listenable',
            'not auto-enqueued',
        ],
        'generated_at': generated_at,
        'timezone_note': 'generated_at is UTC; user zone Asia/Shanghai',
    }
    write_json(out / 'PACKAGE-RECEIPT.json', receipt)
    rows = [
        {'path': p.name, 'bytes': p.stat().st_size, 'sha256': sha256_file(p)}
        for p in sorted(out.iterdir())
        if p.is_file()
    ]
    write_json(out / 'CHECKSUMS.json', {'files': rows})
    return receipt


def _cmd_init(args: argparse.Namespace) -> None:
    res = init_job(
        job_dir=Path(args.job),
        authorization=args.authorization,
        title=args.title,
        author=args.author,
        source_url=args.source_url,
        language=args.language,
    )
    print(json.dumps(res, ensure_ascii=False, indent=2))


def _cmd_synthesize(args: argparse.Namespace) -> None:
    res = synthesize_job(
        job_dir=Path(args.job),
        voice=args.voice,
        backend_name=args.backend,
        authorization=args.authorization,
    )
    print(json.dumps(res, ensure_ascii=False, indent=2))


def _cmd_package(args: argparse.Namespace) -> None:
    res = package_job(
        Path(args.job),
        out_dir=Path(args.out) if args.out else None,
        authorization=args.authorization,
    )
    print(json.dumps(res, ensure_ascii=False, indent=2))


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__)
    sp = ap.add_subparsers(dest='cmd', required=True)

    p0 = sp.add_parser('init', help='新建单篇授权 article_listen 作业目录')
    p0.add_argument('--job', required=True)
    p0.add_argument('--authorization', required=True, help='单篇授权标记（必填，>=4字符）')
    p0.add_argument('--title', required=True)
    p0.add_argument('--author', required=True)
    p0.add_argument('--source-url', required=True)
    p0.add_argument('--language', default='zh')
    p0.set_defaults(func=_cmd_init)

    p1 = sp.add_parser('synthesize', help='实测分片 edge-tts 合成并生成 timeline.json')
    p1.add_argument('--job', required=True)
    p1.add_argument('--voice', default=DEFAULT_VOICE)
    p1.add_argument('--backend', default='edge', help='仅允许 edge（默认 edge-tts）')
    p1.add_argument('--authorization', default=None, help='可选覆盖授权标记')
    p1.set_defaults(func=_cmd_synthesize)

    p2 = sp.add_parser('package', help='装订并通过 studio_sidecars 校验')
    p2.add_argument('--job', required=True)
    p2.add_argument('--out', default=None)
    p2.add_argument('--authorization', default=None, help='可选覆盖授权标记')
    p2.set_defaults(func=_cmd_package)

    return ap


def main(argv: list[str] | None = None) -> int:
    ap = build_parser()
    args = ap.parse_args(argv)
    try:
        args.func(args)
    except ArticleListenError as exc:
        print(f'ERROR: {exc}', file=sys.stderr)
        return 2
    except sidecars.SidecarError as exc:
        print(f'SIDECAR_ERROR: {exc}', file=sys.stderr)
        return 3
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
