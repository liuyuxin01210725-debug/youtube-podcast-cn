#!/usr/bin/env python3
"""Shared sidecar validation, materialization, and point-listen verification.

Mirrors the iOS PrivateListen contracts (PlayerReading, PointListening,
ListenPicks, ExtractionModels, MockExtractor) so Mac publishing and backfill
never admit unverified or mismatched sidecars into objects/<sha>/.
"""
from __future__ import annotations

import hashlib
import copy
import json
import math
import re
import shutil
import stat
import subprocess
from datetime import datetime, timezone
from decimal import Decimal
from itertools import chain
from pathlib import Path

TRANSCRIPT_FILE = 'transcript_zh.json'
POINT_LISTEN_FILE = 'point-listen.json'
EXTRACT_FILES = ('extract.json', 'extract.live.json')
SIDECAR_FILES = (TRANSCRIPT_FILE, POINT_LISTEN_FILE, *EXTRACT_FILES)
SAMPLE_RATE = 24000
_HEX64 = re.compile(r'^[0-9a-f]{64}$')
_HEX_CHARS = set('0123456789abcdef')
_MIN_PICK_COUNT = 2
_MIN_PICK_DURATION_SEC = 1.0
OUTPUT_TIMELINE = 'output.mp3.seconds'
SEEK_DURATION_TOLERANCE_SEC = 0.12
FIRST_PUBLISH_BOUND_TIMING_EPS_SEC = 0.05
FIRST_PUBLISH_TIMELINE_ERROR = '新转首发译稿缺少成片轴（timeline 须为 output.mp3.seconds），禁止发布（一次做齐）'
FIRST_PUBLISH_AUDIO_SHA_ERROR = '新转首发译稿 audio_sha256 缺失或与成片不一致，禁止发布（一次做齐）'
FIRST_PUBLISH_TIMING_ERROR = '新转首发译稿句轴未落在成片时长内或缺起止时间，禁止发布（一次做齐）'
POINT_LISTEN_MISSING_TRANSCRIPT_LINES_ERROR = '缺少可核对的成片译稿句轴，无法验证点段绑句'
POINT_LISTEN_UNBOUND_REASON = 'point_listen_unbound_sentences'
REPUBLISH_TRANSCRIPT_DOWNGRADE_ERROR = '已成片轴译稿不得降级为非成片轴（timeline 须保持 output.mp3.seconds），禁止发布'
TRANSCRIPT_NOT_SEEKABLE_OUTPUT_AXIS = 'transcript_not_seekable_output_axis'
TRANSCRIPT_NOT_SEEKABLE_OUTPUT_AXIS_MESSAGE = '译稿不是可点句的成片轴（output.mp3.seconds），不得记为已齐'
SIDECAR_ALIGNMENT_MISMATCH_ERROR = (
    '侧车 transcript_hash 与当前译稿正文指纹不一致，不得记为已齐（请重抽导读或标 stale）'
)
INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR = (
    '校正译稿后提炼包未标过期且哈希已脱节，拒绝写入（增量诚实）'
)


class SidecarError(ValueError):
    """Raised when a sidecar fails structural or binding validation."""

    def __init__(self, message: str, *, reason: str | None = None) -> None:
        super().__init__(message)
        self.reason = reason


def _is_finite_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _trimmed_len(text: object) -> int:
    if not isinstance(text, str):
        return 0
    return len(''.join(text.split()))


def _reject_constant(token: str) -> object:
    raise SidecarError(f'JSON 包含非法数值常量：{token}')


def decode_json_strict(raw_bytes: bytes) -> dict:
    """Decode strict UTF-8 JSON object without NaN/Infinity."""
    try:
        text = raw_bytes.decode('utf-8')
        data = json.loads(text, parse_constant=_reject_constant)
    except SidecarError:
        raise
    except (UnicodeDecodeError, ValueError, RecursionError) as error:
        raise SidecarError(f'JSON 格式无效：{error}') from error
    if not isinstance(data, dict):
        raise SidecarError('JSON 顶层必须是对象')
    return data


def normalize_transcript_hash(value: object) -> str | None:
    """Mirror TranscriptFingerprint.normalized: strict 16 or 64 hex chars -> lower[:16]."""
    if not isinstance(value, str):
        return None
    lower = value.lower()
    if len(lower) not in (16, 64) or not all(ch in _HEX_CHARS for ch in lower):
        return None
    return lower[:16]


def compute_transcript_hash(text: str) -> str:
    """Compute 16-char hex transcript fingerprint matching studio_extract.transcript_hash."""
    return hashlib.sha256(text.encode('utf-8')).hexdigest()[:16]


def extract_transcript_lines(data: dict) -> list[dict]:
    """Mirror PlayerReading.Transcript.lines extraction rules."""
    segments = data.get('segments')
    trimmed_segments: list[dict] = []
    if isinstance(segments, list):
        for index, seg in enumerate(segments):
            if not isinstance(seg, dict):
                continue
            zh = seg.get('zh').strip() if isinstance(seg.get('zh'), str) else ''
            raw_text = seg.get('text').strip() if isinstance(seg.get('text'), str) else ''
            en = seg.get('en').strip() if isinstance(seg.get('en'), str) else ''
            valid_zh = zh or None
            valid_text = raw_text or None
            valid_en = en or None
            display = valid_zh if valid_zh is not None else valid_text
            if not display:
                continue
            if valid_en is not None and valid_en != display:
                original = valid_en
            elif valid_zh is not None and valid_text is not None and valid_text != display:
                original = valid_text
            else:
                original = None
            raw_start = seg.get('t_start')
            raw_end = seg.get('t_end')
            t_start = float(raw_start) if _is_finite_number(raw_start) else None
            t_end = float(raw_end) if _is_finite_number(raw_end) else None
            seg_id = seg.get('id')
            if isinstance(seg_id, str) and seg_id:
                line_id = seg_id
            elif isinstance(seg_id, int) and not isinstance(seg_id, bool):
                line_id = str(seg_id)
            else:
                line_id = f'line-{index}'
            trimmed_segments.append({
                'id': line_id,
                'display_text': display,
                'original_text': original,
                't_start': t_start,
                't_end': t_end,
            })
    if trimmed_segments:
        return trimmed_segments
    raw_text = data.get('text')
    if not isinstance(raw_text, str):
        return []
    lines: list[dict] = []
    for index, line in enumerate(raw_text.splitlines()):
        stripped = line.strip()
        if not stripped:
            continue
        lines.append({
            'id': f'line-{index}',
            'display_text': stripped,
            'original_text': None,
            't_start': None,
            't_end': None,
        })
    return lines


def _transcript_lines_and_sha256(data: dict) -> tuple[list[dict], str]:
    if not isinstance(data, dict):
        raise SidecarError('中文译稿顶层必须是对象')
    lines = extract_transcript_lines(data)
    if not lines or not any(line['display_text'].strip() for line in lines):
        raise SidecarError('中文译稿缺少可显示正文行')
    joined_text = '\n'.join(line['display_text'] for line in lines)
    th_64 = hashlib.sha256(joined_text.encode('utf-8')).hexdigest()
    return lines, th_64


def compute_transcript_data_hash(data: dict) -> str:
    """Compute canonical 16-hex body hash from decoded transcript_zh.json data."""
    _, th_64 = _transcript_lines_and_sha256(data)
    return th_64[:16]


def validate_transcript_zh(raw_bytes: bytes, *, expected_audio_sha256: str | None = None) -> dict:
    """Validate transcript_zh.json against PlayerReading.Transcript and D4 rules."""
    if expected_audio_sha256 is not None and not _HEX64.fullmatch(expected_audio_sha256):
        raise SidecarError('预期音频 SHA-256 格式无效')
    data = decode_json_strict(raw_bytes)
    lines, th_64 = _transcript_lines_and_sha256(data)
    audio_sha = data.get('audio_sha256')
    if audio_sha is not None:
        if not isinstance(audio_sha, str) or not _HEX64.fullmatch(audio_sha):
            raise SidecarError('中文译稿 audio_sha256 格式无效')
        if expected_audio_sha256 is not None and audio_sha != expected_audio_sha256:
            raise SidecarError('中文译稿 audio_sha256 与当前成片不匹配')
    timed_count = sum(
        1 for line in lines
        if line['t_start'] is not None and line['t_end'] is not None and line['t_end'] > line['t_start'] >= 0
    )
    return {
        'line_count': len(lines),
        'timed_line_count': timed_count,
        'transcript_hash': th_64[:16],
        'transcript_hash_sha256': th_64,
        'audio_sha256': audio_sha,
        'timeline': data.get('timeline'),
        'lines': lines,
        'data': data,
    }


def require_first_publish_seekable_transcript(
    transcript_summary: dict,
    *,
    expected_audio_sha256: str,
    duration_sec: float | None,
) -> None:
    """Require draft §4's output timeline, audio binding, and bounded sentence times."""
    if not isinstance(transcript_summary, dict) or transcript_summary.get('timeline') != OUTPUT_TIMELINE:
        raise SidecarError(FIRST_PUBLISH_TIMELINE_ERROR)

    audio_sha = transcript_summary.get('audio_sha256')
    if (
        not isinstance(expected_audio_sha256, str)
        or not isinstance(audio_sha, str)
        or not _HEX64.fullmatch(audio_sha)
        or audio_sha != expected_audio_sha256
    ):
        raise SidecarError(FIRST_PUBLISH_AUDIO_SHA_ERROR)

    data = transcript_summary.get('data')
    segments = data.get('segments') if isinstance(data, dict) else None
    lines = transcript_summary.get('lines')
    if not isinstance(segments, list) or not segments or not isinstance(lines, list) or not lines:
        raise SidecarError(FIRST_PUBLISH_TIMING_ERROR)

    try:
        if not _is_finite_number(duration_sec) or duration_sec <= 0:
            raise SidecarError(FIRST_PUBLISH_TIMING_ERROR)
        max_end = float(duration_sec) + SEEK_DURATION_TOLERANCE_SEC
        # Draft §4 bounds apply to raw segments and to displayed lines, including text fallback.
        for row in chain(segments, lines):
            if not isinstance(row, dict):
                raise SidecarError(FIRST_PUBLISH_TIMING_ERROR)
            start, end = row.get('t_start'), row.get('t_end')
            if not (_is_finite_number(start) and _is_finite_number(end) and 0 <= start < end <= max_end):
                raise SidecarError(FIRST_PUBLISH_TIMING_ERROR)
    except OverflowError as error:
        raise SidecarError(FIRST_PUBLISH_TIMING_ERROR) from error


def _check_render_identity_cross(
    document: dict,
    render_identity: dict | None,
    non_ad: list[dict],
    *,
    audio_sha256: str,
    duration_sec: float | None,
) -> dict[str, tuple[float, float]] | None:
    """Verify all 5 C.5 cross-checks for output.mp3.seconds timeline."""
    if not isinstance(render_identity, dict) or not render_identity:
        return None
    if type(render_identity.get('schema_version')) is not int or render_identity['schema_version'] != 1:
        return None
    if type(render_identity.get('sample_rate')) is not int or render_identity['sample_rate'] != SAMPLE_RATE:
        return None
    if render_identity.get('audio_sha256') != audio_sha256:
        return None
    doc_sha = hashlib.sha256(
        json.dumps(document, sort_keys=True, ensure_ascii=False, allow_nan=False).encode('utf-8')
    ).hexdigest()
    if render_identity.get('document_sha256') != doc_sha:
        return None
    timeline = render_identity.get('timeline')
    if not isinstance(timeline, list) or not timeline:
        return None
    non_ad_ids = [seg.get('id') for seg in non_ad]
    if any(not isinstance(ident, str) or not ident for ident in non_ad_ids) or len(set(non_ad_ids)) != len(non_ad_ids):
        return None
    timeline_ids = [row.get('id') if isinstance(row, dict) else None for row in timeline]
    if timeline_ids != non_ad_ids:
        return None
    frames = 0
    mapping: dict[str, tuple[float, float]] = {}
    for row in timeline:
        start_f = row.get('start_frame')
        end_f = row.get('end_frame')
        if type(start_f) is not int or type(end_f) is not int:
            return None
        if start_f != frames or end_f <= start_f:
            return None
        frames = end_f
        mapping[row['id']] = (round(start_f / SAMPLE_RATE, 3), round(end_f / SAMPLE_RATE, 3))
    if not _is_finite_number(duration_sec) or float(duration_sec) <= 0:
        return None
    if abs(float(duration_sec) - frames / SAMPLE_RATE) > 0.12:
        return None
    return mapping


def materialize_transcript_zh_from_document(
    document: dict,
    render_identity: dict | None,
    *,
    audio_sha256: str,
    duration_sec: float | None,
    strict_all_non_ad: bool = True,
    generated_at: str | None = None,
) -> tuple[bytes, dict]:
    """Materialize transcript_zh.json from document.json and optional render-identity.json."""
    if not isinstance(document, dict) or not _HEX64.fullmatch(audio_sha256):
        raise SidecarError('物化译稿参数无效')
    raw_segments = document.get('segments')
    if not isinstance(raw_segments, list) or not raw_segments:
        raise SidecarError('document.json 缺少 segments，无法物化译稿（D4）')
    non_ad = [seg for seg in raw_segments if isinstance(seg, dict) and not bool(seg.get('is_ad'))]
    if not non_ad:
        raise SidecarError('document.json 缺少非广告段落，禁止发布（D4）')

    ad_skipped = len(raw_segments) - len(non_ad)
    if strict_all_non_ad:
        for seg in non_ad:
            ch = seg.get('chinese')
            if not isinstance(ch, str) or not ch.strip():
                raise SidecarError('非广告段缺少中文译文，禁止发布（D4）')

    output_timing = _check_render_identity_cross(
        document, render_identity, non_ad, audio_sha256=audio_sha256, duration_sec=duration_sec
    )
    if output_timing is not None:
        timeline_name = 'output.mp3.seconds'
        source_name = 'document.json+render-identity.json'
    else:
        timeline_name = 'source.seconds'
        source_name = 'document.json'

    out_segments: list[dict] = []
    for index, seg in enumerate(non_ad):
        ch = seg.get('chinese')
        if not isinstance(ch, str) or not ch.strip():
            continue
        zh_text = ch.strip()
        seg_id = seg.get('id')
        seg_id_str = seg_id if isinstance(seg_id, str) and seg_id else (
            str(seg_id) if isinstance(seg_id, int) and not isinstance(seg_id, bool) else f'seg-{index}'
        )
        item: dict[str, object] = {'id': seg_id_str, 'zh': zh_text}
        en_raw = seg.get('text')
        if isinstance(en_raw, str) and en_raw.strip():
            item['en'] = en_raw.strip()
        if output_timing is not None:
            t_start, t_end = output_timing[seg['id']]
            item['t_start'] = t_start
            item['t_end'] = t_end
        else:
            start_ms = seg.get('start_ms')
            end_ms = seg.get('end_ms')
            if type(start_ms) is int and type(end_ms) is int and 0 <= start_ms < end_ms:
                item['t_start'] = round(start_ms / 1000.0, 3)
                item['t_end'] = round(end_ms / 1000.0, 3)
        out_segments.append(item)

    if not out_segments:
        raise SidecarError('document.json 无有效非空中文段落，禁止发布（D4）')

    full_text = '\n'.join(str(seg['zh']) for seg in out_segments)
    payload = {
        'schema_version': 1,
        'generated_at': generated_at or datetime.now(timezone.utc).isoformat(timespec='seconds'),
        'source': source_name,
        'timeline': timeline_name,
        'audio_sha256': audio_sha256,
        'text': full_text,
        'segments': out_segments,
    }
    raw_bytes = (json.dumps(payload, indent=2, ensure_ascii=False, allow_nan=False) + '\n').encode('utf-8')
    meta = {
        'timeline': timeline_name,
        'source': source_name,
        'audio_sha256': audio_sha256,
        'transcript_hash': compute_transcript_hash(full_text),
        'segment_count': len(out_segments),
        'ad_skipped': ad_skipped,
    }
    return raw_bytes, meta


def is_placeholder_deep_packet(packet: dict) -> bool:
    """Mirror MockExtractor.isFixturePacket (all 7 rules)."""
    if not isinstance(packet, dict):
        return False
    if packet.get('mode') == 'light':
        return False
    packet_id = packet.get('packet_id')
    if isinstance(packet_id, str) and '-deep-mock' in packet_id:
        return True
    claims = {c.get('text') for c in (packet.get('claims') or []) if isinstance(c, dict)}
    methods = {m.get('title') for m in (packet.get('methods') or []) if isinstance(m, dict)}
    entities = {e.get('name_src') for e in (packet.get('entities') or []) if isinstance(e, dict)}
    questions = {q.get('text') for q in (packet.get('open_questions') or []) if isinstance(q, dict)}
    if (
        '收藏只是入口，抽成可行动卡片才算拥有。' in claims
        and 'Some Show' in entities
        and '这套方法换到中文语境是否仍成立？' in questions
    ):
        return True
    if '盐曲工艺' in methods and '短时高盐比会压住杂菌、风味更干净。' in claims:
        return True
    if '未来两年推理成本下降会重塑应用层毛利。' in claims and 'OpenAI' in entities:
        return True
    if '肌酸补充记录' in methods and '长期高剂量肌酸是否有额外收益仍有争议。' in claims:
        return True
    if '双栏笔记教法' in methods and 'AI 时代应先教提问与校对，再教标准答案。' in claims:
        return True
    if '三分钟身体扫描' in methods and packet.get('summary_line') == '抽出练习协议':
        return True
    return False


def validate_extract_packet(raw_bytes: bytes, *, episode_id: str) -> dict:
    """Validate an extract.json or extract.live.json packet."""
    packet = decode_json_strict(raw_bytes)
    packet_id = packet.get('packet_id')
    if not isinstance(packet_id, str) or not packet_id.strip():
        raise SidecarError('提炼包缺少有效 packet_id')
    if packet.get('work_id') != episode_id:
        raise SidecarError('提炼包 work_id 与节目编号不匹配')
    is_deep_ready = (
        packet.get('status') == 'ready'
        and packet.get('mode') != 'light'
        and not is_placeholder_deep_packet(packet)
    )
    return {
        'packet': packet,
        'packet_id': packet_id,
        'is_deep_ready': is_deep_ready,
        'normalized_transcript_hash': normalize_transcript_hash(packet.get('transcript_hash')),
    }


def _unique_slot_match(row: dict, packet: dict) -> tuple[str, dict | None]:
    """Mirror ListenPicks.uniqueSlotMatch (returns ('none'|'invalid'|'matched', item))."""
    source_point_id = row.get('source_point_id')
    if isinstance(source_point_id, str) and source_point_id.strip():
        target_id = source_point_id.strip()
    else:
        fallback = row.get('id')
        if not isinstance(fallback, str) or not fallback.strip():
            return 'none', None
        target_id = fallback.strip()

    kind = row.get('source_kind')
    kind_norm = kind.strip().lower() if isinstance(kind, str) else ''

    matches: list[dict] = []
    buckets = {
        'claim': packet.get('claims') or [],
        'method': packet.get('methods') or [],
        'quote': packet.get('quotes') or [],
        'open': packet.get('open_questions') or [],
    }
    if kind_norm == '':
        selected_lists = list(buckets.values())
    elif kind_norm == 'claim':
        selected_lists = [buckets['claim']]
    elif kind_norm == 'method':
        selected_lists = [buckets['method']]
    elif kind_norm == 'quote':
        selected_lists = [buckets['quote']]
    elif kind_norm in ('open', 'open_question', 'question'):
        selected_lists = [buckets['open']]
    else:
        return 'none', None

    for lst in selected_lists:
        if not isinstance(lst, list):
            continue
        for item in lst:
            if isinstance(item, dict) and item.get('id') == target_id:
                matches.append(item)

    if len(matches) != 1:
        return 'none', None
    matched = matches[0]
    if matched.get('status') == 'discarded' or matched.get('low_confidence') is True:
        return 'invalid', None
    return 'matched', matched


def _match_point_listen_packet(index_packet_id: str, episode_id: str, extract_packets: list[dict]) -> dict:
    matched_packet: dict | None = None
    for pkt in extract_packets:
        if not isinstance(pkt, dict):
            continue
        if (
            pkt.get('packet_id') == index_packet_id
            and pkt.get('work_id') == episode_id
            and pkt.get('status') == 'ready'
            and pkt.get('mode') != 'light'
            and not is_placeholder_deep_packet(pkt)
        ):
            matched_packet = pkt
            break
    if matched_packet is None:
        raise SidecarError('精选索引缺少对应的已就绪深度提炼包')
    return matched_packet


def _collect_qualified_point_listen_rows(index: dict, matched_packet: dict, dur: float) -> list[dict]:
    viewpoints = index.get('viewpoints')
    if not isinstance(viewpoints, list) or not viewpoints:
        raise SidecarError('精选索引缺少 viewpoints')

    seen_ids: set[str] = set()
    qualified_rows: list[dict] = []
    for row in viewpoints:
        if not isinstance(row, dict):
            raise SidecarError('精选条目必须是对象')
        row_id = row.get('id')
        if not isinstance(row_id, str) or not row_id or row_id in seen_ids:
            raise SidecarError('精选条目 id 无效或重复')
        seen_ids.add(row_id)

        if row.get('index_include') is False:
            continue
        t_start = row.get('t_start')
        t_end = row.get('t_end')
        if not (_is_finite_number(t_start) and _is_finite_number(t_end)):
            continue
        ts, te = float(t_start), float(t_end)
        if not (0 <= ts < te <= dur) or (te - ts) < _MIN_PICK_DURATION_SEC:
            continue
        vp_len = _trimmed_len(row.get('viewpoint_text'))
        if vp_len < 8:
            continue
        slot_state, _ = _unique_slot_match(row, matched_packet)
        if slot_state == 'invalid':
            continue
        if slot_state == 'none' and (_trimmed_len(row.get('span')) < 8 or vp_len < 12):
            continue
        qualified_rows.append(row)
    return qualified_rows


def _distinct_pick_rows(rows: list[dict], packet: dict) -> list[dict]:
    """Mirror the player's microsecond seek target and chapter identity, after validation."""
    starts: set[int] = set()
    chapters: set[str] = set()
    distinct = []
    for row in rows:
        # All qualified starts are nonnegative. Swift rounds half a tick upward.
        start = math.floor(float(row['t_start']) * 1_000_000 + 0.5)
        _, item = _unique_slot_match(row, packet)
        chapter = None
        if item:
            metadata = item.get('params') if item.get('point_type') == 'article_chapter' else item.get('attrs')
            if isinstance(metadata, dict) and isinstance(metadata.get('chapter_id'), str):
                chapter = metadata['chapter_id'].strip()
        if start in starts or (chapter and chapter in chapters):
            continue
        starts.add(start)
        if chapter:
            chapters.add(chapter)
        distinct.append(row)
    return distinct


def validate_point_listen(
    raw_bytes: bytes,
    *,
    episode_id: str,
    audio_sha256: str,
    duration_sec: float | None,
    extract_packets: list[dict],
    transcript_summary: dict | None = None,
) -> dict:
    """Validate the index and require sentence binding when given a transcript summary."""
    if not _is_finite_number(duration_sec) or float(duration_sec) <= 0:
        raise SidecarError('成片时长未核实，拒绝校验或入包精选')
    dur = float(duration_sec)
    if not _HEX64.fullmatch(audio_sha256):
        raise SidecarError('成片 audio_sha256 格式无效')

    index = decode_json_strict(raw_bytes)
    if index.get('work_id') != episode_id:
        raise SidecarError('精选索引 work_id 与节目编号不匹配')
    index_packet_id = index.get('packet_id')
    if not isinstance(index_packet_id, str) or not index_packet_id:
        raise SidecarError('精选索引缺少 packet_id')

    matched_packet = _match_point_listen_packet(index_packet_id, episode_id, extract_packets)

    idx_hash = normalize_transcript_hash(index.get('transcript_hash'))
    pkt_hash = normalize_transcript_hash(matched_packet.get('transcript_hash'))
    if idx_hash is None or pkt_hash is None or idx_hash != pkt_hash:
        raise SidecarError('精选索引 transcript_hash 与提炼包不一致或格式无效')

    if index.get('timeline') != 'output.mp3.seconds':
        raise SidecarError('精选索引 timeline 必须是 output.mp3.seconds')
    if index.get('audio_sha256') != audio_sha256:
        raise SidecarError('精选索引 audio_sha256 与当前成片不匹配')

    # Keep every row for sentence binding below, including duplicates with a bad span.
    qualified_rows = _collect_qualified_point_listen_rows(index, matched_packet, dur)
    if transcript_summary is not None:
        try:
            require_first_publish_seekable_transcript(
                transcript_summary, expected_audio_sha256=audio_sha256, duration_sec=dur,
            )
        except SidecarError as error:
            raise SidecarError(
                POINT_LISTEN_MISSING_TRANSCRIPT_LINES_ERROR,
                reason='point_listen_missing_transcript_lines',
            ) from error
        unbound = find_unbound_first_publish_point_listen_rows(
            index,
            episode_id=episode_id,
            duration_sec=dur,
            extract_packets=extract_packets,
            transcript_summary=transcript_summary,
        )
        if unbound:
            raise SidecarError(
                '点段未绑定成片译稿句子', reason=POINT_LISTEN_UNBOUND_REASON,
            ) from SidecarError('\n'.join(unbound))

    qualified_count = len(_distinct_pick_rows(qualified_rows, matched_packet))
    if qualified_count < _MIN_PICK_COUNT:
        raise SidecarError(f'精选合格候选不足 {_MIN_PICK_COUNT} 条（当前 {qualified_count} 个不同落点）')

    return {
        'index': index,
        'packet_id': index_packet_id,
        'transcript_hash': idx_hash,
        'qualified_count': qualified_count,
    }


def _is_deep_extract_packet(pkt: dict) -> bool:
    return isinstance(pkt, dict) and pkt.get('mode') != 'light' and not is_placeholder_deep_packet(pkt)


def _alignment_result(
    state: str,
    *,
    norm_tr: str | None,
    reason: str | None = None,
    aligned_packet_id: str | None = None,
    message: str | None = None,
) -> dict:
    return {
        'state': state,
        'can_mark_complete': False,
        'transcript_hash': norm_tr,
        'aligned_packet_id': aligned_packet_id,
        'reason': reason,
        'message': message,
    }


def classify_sidecar_transcript_alignment(
    transcript_hash: str | None,
    extract_packets: list[dict] | tuple[dict, ...] | None,
    point_listen_index: dict | None = None,
    *,
    require_point_listen: bool = True,
) -> dict:
    """Classify body hash alignment. Completion also requires directory-level sentence binding."""
    norm_tr = normalize_transcript_hash(transcript_hash)
    raw_packets = list(extract_packets or ())
    has_pl = point_listen_index is not None

    if any(not isinstance(pkt, dict) for pkt in raw_packets):
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=norm_tr,
            reason='extract_invalid',
            message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
        )

    deep_packets = [pkt for pkt in raw_packets if _is_deep_extract_packet(pkt)]

    if norm_tr is None:
        if deep_packets or has_pl:
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=norm_tr,
                reason='invalid_transcript_hash',
                message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
            )
        return _alignment_result('missing', norm_tr=norm_tr, reason='missing_transcript_hash')

    if not deep_packets:
        if has_pl:
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=norm_tr,
                reason='point_listen_orphan',
                message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
            )
        return _alignment_result('missing', norm_tr=norm_tr, reason='missing_deep_extract')

    ready_deep = [pkt for pkt in deep_packets if pkt.get('status') == 'ready']
    stale_deep = [pkt for pkt in deep_packets if pkt.get('status') == 'stale']

    # Every ready deep packet must honestly match the current transcript hash.
    if any(normalize_transcript_hash(pkt.get('transcript_hash')) != norm_tr for pkt in ready_deep):
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=norm_tr,
            reason='extract_hash_mismatch',
            message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
        )

    aligned_ready = ready_deep
    if not aligned_ready:
        if stale_deep:
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=norm_tr,
                reason='extract_stale',
                message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
            )
        has_other_mismatched = any(
            pkt.get('transcript_hash') is not None
            and normalize_transcript_hash(pkt.get('transcript_hash')) != norm_tr
            for pkt in deep_packets
        )
        if has_other_mismatched or has_pl:
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=norm_tr,
                reason='extract_not_ready_or_mismatch',
                message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
            )
        return _alignment_result('missing', norm_tr=norm_tr, reason='missing_ready_deep_extract')

    if not has_pl:
        if require_point_listen:
            return _alignment_result('missing', norm_tr=norm_tr, reason='missing_point_listen')
        pkt_id = aligned_ready[0].get('packet_id')
        return _alignment_result(
            'aligned',
            norm_tr=norm_tr,
            aligned_packet_id=pkt_id if isinstance(pkt_id, str) and pkt_id.strip() else None,
        )

    if not isinstance(point_listen_index, dict):
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=norm_tr,
            reason='point_listen_invalid',
            message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
        )

    pl_packet_id = point_listen_index.get('packet_id')
    if not isinstance(pl_packet_id, str) or not pl_packet_id.strip():
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=norm_tr,
            reason='point_listen_packet_mismatch',
            message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
        )

    matched_pkt = next((pkt for pkt in aligned_ready if pkt.get('packet_id') == pl_packet_id), None)
    if matched_pkt is None:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=norm_tr,
            reason='point_listen_packet_mismatch',
            message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
        )

    pl_hash = normalize_transcript_hash(point_listen_index.get('transcript_hash'))
    if pl_hash is None or pl_hash != norm_tr:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=norm_tr,
            reason='point_listen_hash_mismatch',
            message=SIDECAR_ALIGNMENT_MISMATCH_ERROR,
        )

    return _alignment_result('aligned', norm_tr=norm_tr, aligned_packet_id=pl_packet_id)


def assert_sidecar_transcript_alignment(
    transcript_hash: str | None,
    extract_packets: list[dict] | tuple[dict, ...] | None,
    point_listen_index: dict | None = None,
    *,
    require_point_listen: bool = True,
) -> dict:
    """Assert sidecars are honestly aligned; raises SidecarError on mismatch/stale or missing."""
    result = classify_sidecar_transcript_alignment(
        transcript_hash,
        extract_packets,
        point_listen_index,
        require_point_listen=require_point_listen,
    )
    if result['state'] == 'extract_stale_or_mismatch':
        raise SidecarError(result['message'] or SIDECAR_ALIGNMENT_MISMATCH_ERROR)
    if result['state'] != 'aligned':
        reason = result.get('reason') or 'missing'
        raise SidecarError(f'侧车尚未就绪，不得记为已齐（{reason}）')
    return result


def _read_regular_file_bytes(path: Path) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise SidecarError(f'{path.name} 为符号链接或非常规文件')
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode):
        raise SidecarError(f'{path.name} 不是普通文件')
    return path.read_bytes()


def _probe_audio_duration_local(path: Path) -> float | None:
    ffprobe = shutil.which('ffprobe')
    if not ffprobe:
        return None
    try:
        result = subprocess.run(
            [ffprobe, '-v', 'error', '-show_entries', 'format=duration', '-of', 'default=noprint_wrappers=1:nokey=1', str(path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    try:
        value = float(result.stdout.strip())
    except ValueError:
        return None
    if not _is_finite_number(value) or value <= 0:
        return None
    return round(value, 3)


def _resolve_episode_dir_context(
    episode_dir: Path,
    *,
    episode_id: str | None,
    audio_sha256: str | None,
    duration_sec: float | None,
) -> tuple[str | None, str | None, float | None]:
    meta_id: str | None = None
    meta_dur: float | None = None
    ep_meta_path = episode_dir / 'episode.json'
    if ep_meta_path.is_symlink():
        raise SidecarError('episode.json 为符号链接')
    if ep_meta_path.exists():
        ep_meta = decode_json_strict(_read_regular_file_bytes(ep_meta_path))
        raw_id = ep_meta.get('id')
        if isinstance(raw_id, str) and raw_id.strip():
            meta_id = raw_id.strip()
        raw_dur = ep_meta.get('duration_sec')
        if _is_finite_number(raw_dur) and float(raw_dur) > 0:
            meta_dur = float(raw_dur)

    file_audio_sha: str | None = None
    audio_path = episode_dir / 'output.mp3'
    if audio_path.is_symlink():
        raise SidecarError('output.mp3 为符号链接')
    if audio_path.exists():
        file_audio_sha = hashlib.sha256(_read_regular_file_bytes(audio_path)).hexdigest()

    cat_id: str | None = None
    cat_audio_sha: str | None = None
    cat_dur: float | None = None
    parent_name = episode_dir.parent.name
    catalog_path = episode_dir.parent.parent / 'library.json'
    if parent_name in ('objects', 'episodes') and catalog_path.exists() and not catalog_path.is_symlink():
        catalog_data = decode_json_strict(_read_regular_file_bytes(catalog_path))
        episodes = catalog_data.get('episodes')
        if isinstance(episodes, list):
            matched_row: dict | None = None
            if parent_name == 'objects':
                rel_obj = f'objects/{episode_dir.name}'
                for row in episodes:
                    if not isinstance(row, dict):
                        continue
                    rev = row.get('media_revision')
                    if isinstance(rev, dict) and rev.get('path') == rel_obj:
                        matched_row = row
                        break
                if matched_row is None and meta_id is not None and file_audio_sha is not None:
                    for row in episodes:
                        if not isinstance(row, dict):
                            continue
                        if row.get('id') == meta_id or row.get('source_job_id') == meta_id:
                            rev = row.get('media_revision')
                            files = rev.get('files') if isinstance(rev, dict) else None
                            if isinstance(files, dict) and files.get('output.mp3') == file_audio_sha:
                                matched_row = row
                                break
            else:
                for row in episodes:
                    if isinstance(row, dict) and row.get('id') == episode_dir.name:
                        matched_row = row
                        break
            if matched_row is not None:
                raw_cid = matched_row.get('id')
                if isinstance(raw_cid, str) and raw_cid.strip():
                    cat_id = raw_cid.strip()
                raw_cdur = matched_row.get('duration_sec')
                if _is_finite_number(raw_cdur) and float(raw_cdur) > 0:
                    cat_dur = float(raw_cdur)
                rev = matched_row.get('media_revision')
                files = rev.get('files') if isinstance(rev, dict) else None
                if isinstance(files, dict):
                    raw_csha = files.get('output.mp3')
                    if isinstance(raw_csha, str) and _HEX64.fullmatch(raw_csha):
                        cat_audio_sha = raw_csha

    if cat_id is not None and meta_id is not None and cat_id != meta_id:
        raise SidecarError('episode.json 与目录索引节目编号不一致')
    if file_audio_sha is not None and cat_audio_sha is not None and file_audio_sha != cat_audio_sha:
        raise SidecarError('output.mp3 与目录索引音频 SHA-256 不一致')

    resolved_ep_id = episode_id or cat_id or meta_id
    if resolved_ep_id is None and parent_name == 'episodes':
        resolved_ep_id = episode_dir.name
    resolved_audio_sha = audio_sha256 or file_audio_sha or cat_audio_sha
    resolved_duration = duration_sec if _is_finite_number(duration_sec) and float(duration_sec) > 0 else None
    if resolved_duration is None:
        resolved_duration = cat_dur if cat_dur is not None else meta_dur
    if resolved_duration is None and audio_path.exists():
        resolved_duration = _probe_audio_duration_local(audio_path)

    return resolved_ep_id, resolved_audio_sha, resolved_duration


def classify_episode_dir_alignment(
    episode_dir: Path,
    *,
    episode_id: str | None = None,
    audio_sha256: str | None = None,
    duration_sec: float | None = None,
    require_point_listen: bool = True,
) -> dict:
    """Read an episode or objects/<sha> directory and fail-closed classify sidecar alignment."""
    ep_dir = Path(episode_dir)
    if ep_dir.is_symlink() or not ep_dir.is_dir():
        return _alignment_result(
            'extract_stale_or_mismatch' if ep_dir.is_symlink() else 'missing',
            norm_tr=None,
            reason='invalid_episode_dir' if ep_dir.is_symlink() else 'missing_episode_dir',
            message='节目目录无效' if ep_dir.is_symlink() else None,
        )

    tr_path = ep_dir / TRANSCRIPT_FILE
    if tr_path.is_symlink() or (tr_path.exists() and not tr_path.is_file()):
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=None,
            reason='transcript_invalid',
            message='中文译稿为符号链接或非常规文件',
        )
    if not tr_path.exists():
        return _alignment_result('missing', norm_tr=None, reason='missing_transcript')

    try:
        resolved_ep_id, resolved_audio_sha, resolved_duration = _resolve_episode_dir_context(
            ep_dir,
            episode_id=episode_id,
            audio_sha256=audio_sha256,
            duration_sec=duration_sec,
        )
    except SidecarError as error:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=None,
            reason='context_invalid',
            message=str(error),
        )

    try:
        tr_summary = validate_transcript_zh(
            _read_regular_file_bytes(tr_path),
            expected_audio_sha256=resolved_audio_sha,
        )
    except SidecarError as error:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=None,
            reason='transcript_invalid',
            message=str(error),
        )

    tr_hash = normalize_transcript_hash(tr_summary.get('transcript_hash'))
    extract_packets: list[dict] = []
    for ext_name in EXTRACT_FILES:
        ext_path = ep_dir / ext_name
        if ext_path.is_symlink() or (ext_path.exists() and not ext_path.is_file()):
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=tr_hash,
                reason='extract_invalid',
                message=f'{ext_name} 为符号链接或非常规文件',
            )
        if not ext_path.exists():
            continue
        if resolved_ep_id is None:
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=tr_hash,
                reason='missing_episode_context',
                message='缺少可核验的 episode_id 上下文，无法校验提炼包',
            )
        try:
            ext_info = validate_extract_packet(_read_regular_file_bytes(ext_path), episode_id=resolved_ep_id)
        except SidecarError as error:
            return _alignment_result(
                'extract_stale_or_mismatch',
                norm_tr=tr_hash,
                reason='extract_invalid',
                message=f'{ext_name}: {error}',
            )
        extract_packets.append(ext_info['packet'])

    pl_path = ep_dir / POINT_LISTEN_FILE
    if pl_path.is_symlink() or (pl_path.exists() and not pl_path.is_file()):
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=tr_hash,
            reason='point_listen_invalid',
            message='point-listen.json 为符号链接或非常规文件',
        )

    if not pl_path.exists():
        return classify_sidecar_transcript_alignment(
            tr_hash,
            extract_packets,
            None,
            require_point_listen=require_point_listen,
        )

    try:
        pl_raw = _read_regular_file_bytes(pl_path)
        pl_index = decode_json_strict(pl_raw)
    except SidecarError as error:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=tr_hash,
            reason='point_listen_invalid',
            message=str(error),
        )

    alignment = classify_sidecar_transcript_alignment(
        tr_hash,
        extract_packets,
        pl_index,
        require_point_listen=require_point_listen,
    )
    if alignment['state'] != 'aligned':
        return alignment

    if (
        resolved_ep_id is None
        or resolved_audio_sha is None
        or not _is_finite_number(resolved_duration)
        or float(resolved_duration) <= 0
    ):
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=tr_hash,
            reason='missing_media_context',
            message='缺少可核验的 episode_id / audio_sha256 / duration_sec 上下文，无法校验精选索引',
        )

    try:
        require_first_publish_seekable_transcript(
            tr_summary,
            expected_audio_sha256=resolved_audio_sha,
            duration_sec=resolved_duration,
        )
    except SidecarError:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=tr_hash,
            reason=TRANSCRIPT_NOT_SEEKABLE_OUTPUT_AXIS,
            message=TRANSCRIPT_NOT_SEEKABLE_OUTPUT_AXIS_MESSAGE,
        )

    try:
        validate_point_listen(
            pl_raw,
            episode_id=resolved_ep_id,
            audio_sha256=resolved_audio_sha,
            duration_sec=resolved_duration,
            extract_packets=extract_packets,
            transcript_summary=tr_summary,
        )
    except SidecarError as error:
        return _alignment_result(
            'extract_stale_or_mismatch',
            norm_tr=tr_hash,
            reason=error.reason or 'point_listen_invalid',
            message=str(error),
        )
    return {**alignment, 'can_mark_complete': True}


def find_unbound_first_publish_point_listen_rows(
    index: dict,
    *,
    episode_id: str,
    duration_sec: float,
    extract_packets: list[dict],
    transcript_summary: dict,
) -> list[str]:
    """Check a validated index against the sentence windows in the seekable transcript."""
    lines = transcript_summary.get('lines')
    if not isinstance(lines, list) or not lines:
        return ['missing_transcript_lines']

    matched_packet = _match_point_listen_packet(index['packet_id'], episode_id, extract_packets)
    qualified_rows = _collect_qualified_point_listen_rows(index, matched_packet, duration_sec)
    timed_lines = [
        (''.join(line['display_text'].split()), Decimal(str(line['t_start'])), Decimal(str(line['t_end'])))
        for line in lines
        if line['t_start'] is not None and line['t_end'] is not None
    ]
    eps = Decimal(str(FIRST_PUBLISH_BOUND_TIMING_EPS_SEC))
    unbound: list[str] = []
    for row in qualified_rows:
        span = row.get('span')
        needle = ''.join(span.split()) if isinstance(span, str) else ''
        hand_start, hand_end = Decimal(str(row['t_start'])), Decimal(str(row['t_end']))
        hits = [(start, end) for display, start, end in timed_lines if needle and needle in display]
        if any(abs(start - hand_start) <= eps and abs(end - hand_end) <= eps for start, end in hits):
            continue
        windows = ', '.join(f'[{start}, {end}]' for start, end in hits)
        unbound.append(f"{row['id']}: hand=[{hand_start}, {hand_end}], lines={windows or 'no_matching_span'}")
    return unbound


def _find_bound_span_timing(
    span: object,
    bound_lines: list[dict],
    item_t_start: object,
    item_t_end: object,
    duration_sec: float,
) -> tuple[float, float] | None:
    """Return sentence timing only when span uniquely matches one valid segment; ignore item_t_start/item_t_end."""
    del item_t_start, item_t_end
    timed_lines = [
        line for line in bound_lines
        if line['t_start'] is not None and line['t_end'] is not None
        and 0 <= line['t_start'] < line['t_end'] <= duration_sec
    ]
    if not timed_lines or not isinstance(span, str):
        return None
    needle = ''.join(span.split())
    if not needle:
        return None
    hits = [line for line in timed_lines if needle in ''.join(line['display_text'].split())]
    if len(hits) != 1:
        return None
    ts, te = float(hits[0]['t_start']), float(hits[0]['t_end'])
    if te - ts < _MIN_PICK_DURATION_SEC:
        return None
    return round(ts, 3), round(te, 3)


def build_point_listen_from_bound_segments(
    *,
    episode_id: str,
    audio_sha256: str,
    duration_sec: float | None,
    transcript_summary: dict,
    packet: dict,
) -> dict | None:
    """Deterministically build point-listen.json from bound output.mp3.seconds segments (0 AI calls)."""
    if not _is_finite_number(duration_sec) or float(duration_sec) <= 0:
        return None
    dur = float(duration_sec)
    if not _HEX64.fullmatch(audio_sha256):
        return None
    if transcript_summary.get('timeline') != 'output.mp3.seconds':
        return None
    if transcript_summary.get('audio_sha256') != audio_sha256:
        return None
    if (
        not isinstance(packet, dict)
        or packet.get('work_id') != episode_id
        or packet.get('status') != 'ready'
        or packet.get('mode') == 'light'
        or is_placeholder_deep_packet(packet)
    ):
        return None
    pkt_hash = normalize_transcript_hash(packet.get('transcript_hash'))
    packet_id = packet.get('packet_id')
    if not pkt_hash or not isinstance(packet_id, str) or not packet_id:
        return None

    bound_lines = transcript_summary.get('lines') or []
    viewpoints: list[dict] = []
    sources = (
        ('claim', packet.get('claims') or []),
        ('method', packet.get('methods') or []),
        ('quote', packet.get('quotes') or []),
        ('open', packet.get('open_questions') or []),
    )
    for kind, items in sources:
        if not isinstance(items, list):
            continue
        for item in items:
            if not isinstance(item, dict):
                continue
            if item.get('status') == 'discarded' or item.get('low_confidence') is True:
                continue
            item_id = item.get('id')
            if not isinstance(item_id, str) or not item_id.strip():
                continue
            if kind == 'method':
                title = (item.get('title') or '').strip() if isinstance(item.get('title'), str) else ''
                steps = item.get('steps') if isinstance(item.get('steps'), list) else []
                first_step = next((s.strip() for s in steps if isinstance(s, str) and s.strip()), '')
                if title and first_step and title != first_step:
                    vp_text = f'{title}：{first_step}'
                elif _trimmed_len(title) >= 8:
                    vp_text = title
                else:
                    continue
            else:
                raw_text = item.get('text')
                if not isinstance(raw_text, str) or not raw_text.strip():
                    continue
                vp_text = raw_text.strip()
            if _trimmed_len(vp_text) < 8:
                continue
            span = item.get('span')
            timing = _find_bound_span_timing(
                span, bound_lines, item.get('t_start'), item.get('t_end'), dur
            )
            if timing is None:
                continue
            ts, te = timing
            vp: dict[str, object] = {
                'id': f'{kind}-{item_id.strip()}',
                'viewpoint_text': vp_text,
                't_start': ts,
                't_end': te,
                'index_include': True,
                'source_kind': kind,
                'source_point_id': item_id.strip(),
            }
            if isinstance(span, str) and span.strip():
                vp['span'] = span.strip()
            viewpoints.append(vp)

    if packet.get('content_type') == 'article_listen':
        # Claims precede chapter headings, so preserve the actual takeaway when both match.
        viewpoints = _distinct_pick_rows(viewpoints, packet)
    if len(viewpoints) < _MIN_PICK_COUNT:
        return None
    candidate = {
        'schema_version': 1,
        'work_id': episode_id,
        'packet_id': packet_id,
        'transcript_hash': pkt_hash,
        'audio_sha256': audio_sha256,
        'timeline': 'output.mp3.seconds',
        'viewpoints': viewpoints,
    }
    raw_bytes = (json.dumps(candidate, indent=2, ensure_ascii=False, allow_nan=False) + '\n').encode('utf-8')
    try:
        validate_point_listen(
            raw_bytes,
            episode_id=episode_id,
            audio_sha256=audio_sha256,
            duration_sec=dur,
            extract_packets=[packet],
            transcript_summary=transcript_summary,
        )
    except SidecarError:
        return None
    return candidate


# 第二十二 / 二十三 / 二十四关：再发布 / 补绑不得用「非可展示」或预标 stale 的导读顶替库里已可展示的深度导读。
# 第二十五关：点段合格条数不得变薄（见 point_listen_thins_published）。
# 第三十二关：等量合格点段时，viewpoint_text 总长不得变薄（见同上 helper）。
# 第二十七关：可展示深度导读可见观点数不得变薄（见 extract_packet_downgrades_showable_deep）。
# 第三十关：等量（或更多）可见观点时，可见正文总长不得变薄（见同上 helper）。
# 对齐 App ExtractDisplay.shouldReplaceFile / isShowable（Python 侧只用仓内字段）。
_EXTRACT_POINT_LISTS = ('claims', 'methods', 'entities', 'quotes', 'open_questions')
_EXTRACT_NON_SHOWABLE_STATUSES = ('queued', 'running', 'failed')


def _extract_visible_point_count(packet: dict) -> int:
    count = 0
    for key in _EXTRACT_POINT_LISTS:
        items = packet.get(key)
        if not isinstance(items, list):
            continue
        for item in items:
            if isinstance(item, dict) and item.get('status') != 'discarded':
                count += 1
    return count


def _extract_item_visible_text_len(key: str, item: dict) -> int:
    """Sum user-visible body characters for one non-discarded extract point."""
    total = 0
    if key == 'methods':
        title = item.get('title')
        if isinstance(title, str):
            total += len(title.strip())
        steps = item.get('steps')
        if isinstance(steps, list):
            for step in steps:
                if isinstance(step, str):
                    total += len(step.strip())
        return total
    if key == 'entities':
        for field in ('name_zh', 'name_src', 'text'):
            value = item.get(field)
            if isinstance(value, str) and value.strip():
                return len(value.strip())
        return 0
    text = item.get('text')
    if isinstance(text, str):
        return len(text.strip())
    return 0


def _extract_visible_text_len(packet: dict) -> int:
    """Total visible body length across non-discarded extract points.

    第三十关度量：与 `_extract_visible_point_count` 同一批列表；比的是正文厚薄，
    不是条数。method 计 title+steps；entity 优先 name_zh / name_src / text；
    其余计 text。
    """
    total = 0
    for key in _EXTRACT_POINT_LISTS:
        items = packet.get(key)
        if not isinstance(items, list):
            continue
        for item in items:
            if isinstance(item, dict) and item.get('status') != 'discarded':
                total += _extract_item_visible_text_len(key, item)
    return total


def extract_packet_is_showable(packet: dict | None) -> bool:
    """Mirror App ExtractDisplay.isShowable for on-disk extract packets.

    排队 / 运行中 / 失败、占位 mock、以及 deep 但可见观点为 0 的 ready/stale，都不可展示。
    听完轻摘（mode=light）在 ready/stale 时算可展示，但不得盖掉可展示深度（见 downgrades helper）。
    """
    if not isinstance(packet, dict):
        return False
    if is_placeholder_deep_packet(packet):
        return False
    if packet.get('status') not in ('ready', 'stale'):
        return False
    if packet.get('mode') == 'light':
        return True
    return _extract_visible_point_count(packet) > 0


def extract_packet_downgrades_showable_deep(existing: dict | None, incoming: dict | None) -> bool:
    """True when `existing` 是可展示深度，而 `incoming` 按产品闸不得盖掉它。

    与 App shouldReplaceFile / isShowable 对齐，并多护一层发布残留壳：
    - 排队 / 运行中 / 失败壳、轻摘、占位 mock（第二十二关）
    - ready / stale deep 但可见观点 = 0 的空深度包（第二十三关）
    - 库里已是 **ready** 可展示深度时，任务带来的 **stale**（即便仍有观点）不得顶替
      （第二十四关）。真译稿 / 音频变化仍由 preserve_extract_on_republish 在保留字节上标 stale。
    - 双方都可展示深度，但 incoming 可见观点数严格更少（第二十七关）。
    - 双方都可展示深度，条数未更少，但 incoming 可见正文总长严格更短（第三十关）。

    带可见观点的 ready→ready 更新：等量或更多条目且正文不更短 → False，允许照写；
    条数或正文更薄 → True。
    """
    if not isinstance(existing, dict) or not isinstance(incoming, dict):
        return False
    existing_showable_deep = (
        existing.get('mode') != 'light'
        and extract_packet_is_showable(existing)
    )
    if not existing_showable_deep:
        return False
    # 第二十四关：ready 不得被预标 stale 的任务包顶掉（即使 incoming 仍可展示）。
    if existing.get('status') == 'ready' and incoming.get('status') == 'stale':
        return True
    incoming_can_replace = (
        incoming.get('mode') != 'light'
        and extract_packet_is_showable(incoming)
    )
    if not incoming_can_replace:
        return True
    # 第二十七关：可展示深度但仍更薄（条数）→ 不得顶掉库里更全导读。
    if _extract_visible_point_count(incoming) < _extract_visible_point_count(existing):
        return True
    # 第三十关：条数未更少，但可见正文总长严格更短 → 仍视为降级。
    return _extract_visible_text_len(incoming) < _extract_visible_text_len(existing)


def _qualified_point_listen_rows_or_none(
    index: dict | None,
    *,
    episode_id: str,
    extract_packets: list[dict],
    duration_sec: float | None,
) -> list[dict] | None:
    """Return qualified point-listen rows, or None when they cannot be counted."""
    if not isinstance(index, dict):
        return None
    if not _is_finite_number(duration_sec) or float(duration_sec) <= 0:
        return None
    packet_id = index.get('packet_id')
    if not isinstance(packet_id, str) or not packet_id:
        return None
    try:
        matched = _match_point_listen_packet(packet_id, episode_id, extract_packets)
        return _collect_qualified_point_listen_rows(index, matched, float(duration_sec))
    except SidecarError:
        return None


def _qualified_viewpoint_text_len(rows: list[dict]) -> int:
    """Sum trimmed viewpoint_text length across qualified point-listen rows."""
    total = 0
    for row in rows:
        total += _trimmed_len(row.get('viewpoint_text'))
    return total


def count_qualified_point_listen_viewpoints(
    index: dict | None,
    *,
    episode_id: str,
    extract_packets: list[dict],
    duration_sec: float | None,
) -> int | None:
    """Count distinct qualified destinations against ready deep extract packets.

    Returns None when the index cannot be matched or counted (invalid shape /
    missing ready deep packet / bad duration). Callers that only need a thinness
    comparison should treat None as "do not gate; let validate_point_listen decide".
    """
    rows = _qualified_point_listen_rows_or_none(
        index,
        episode_id=episode_id,
        extract_packets=extract_packets,
        duration_sec=duration_sec,
    )
    if rows is None:
        return None
    packet = _match_point_listen_packet(index['packet_id'], episode_id, extract_packets)
    return len(_distinct_pick_rows(rows, packet))


def point_listen_thins_published(
    published: dict | None,
    incoming: dict | None,
    *,
    episode_id: str,
    extract_packets: list[dict],
    duration_sec: float | None,
) -> bool:
    """True when incoming thins published point-listen (count or equal-count text).

    第二十五关：再发布 / 补绑不得用「仍合格但条数更少」的点段顶掉库里更全的点段。
    第三十二关：条数相等时，合格条目 viewpoint_text 总长严格更短也算变薄，保留库里。
    条数更多，或条数相等且正文不更短 → False（允许照写）；任一侧无法计数 → False。
    """
    if not isinstance(published, dict) or not isinstance(incoming, dict):
        return False
    if not extract_packets:
        return False
    published_rows = _qualified_point_listen_rows_or_none(
        published,
        episode_id=episode_id,
        extract_packets=extract_packets,
        duration_sec=duration_sec,
    )
    incoming_rows = _qualified_point_listen_rows_or_none(
        incoming,
        episode_id=episode_id,
        extract_packets=extract_packets,
        duration_sec=duration_sec,
    )
    if published_rows is None or incoming_rows is None:
        return False
    published_n = len(published_rows)
    incoming_n = len(incoming_rows)
    if incoming_n < published_n:
        return True
    if incoming_n > published_n:
        return False
    # Equal qualified count: 第三十二关比 viewpoint_text 总长。
    return _qualified_viewpoint_text_len(incoming_rows) < _qualified_viewpoint_text_len(published_rows)


def transcript_lines_contain_cjk(transcript_summary: dict | None) -> bool:
    """True when any displayed transcript line (zh, else text) contains a CJK character."""
    if not isinstance(transcript_summary, dict):
        return False
    lines = transcript_summary.get('lines')
    if not isinstance(lines, list):
        return False
    for line in lines:
        text = line.get('display_text') if isinstance(line, dict) else None
        if isinstance(text, str) and any('\u4e00' <= char <= '\u9fff' for char in text):
            return True
    return False


def _transcript_cjk_non_cjk_display_counts(transcript_summary: dict | None) -> tuple[int, int] | None:
    """Count displayed transcript lines that contain CJK vs those that do not.

    Blank / missing display_text lines are skipped. Returns None when the summary
    shape cannot be read.
    """
    if not isinstance(transcript_summary, dict):
        return None
    lines = transcript_summary.get('lines')
    if not isinstance(lines, list):
        return None
    cjk = 0
    non_cjk = 0
    for line in lines:
        text = line.get('display_text') if isinstance(line, dict) else None
        if not isinstance(text, str) or not text.strip():
            continue
        if any(chr(0x4e00) <= char <= chr(0x9fff) for char in text):
            cjk += 1
        else:
            non_cjk += 1
    return cjk, non_cjk


def transcript_loses_published_chinese(
    published_summary: dict | None,
    incoming_summary: dict | None,
) -> bool:
    """True when a republish / backfill would lose published Chinese transcript copy.

    第三十三关：库里已发布译稿的显示行含中文，而任务 / 补绑带来的译稿显示行完全没有中文
    （例如 chinese/zh 被英文原文顶掉）→ 保留库里那份译稿。调用方只在同音频时使用。

    第三十八关（加严）：库里含中文显示行，任务使「含中文的显示行数量下降」且「纯英文 /
    无中文显示行数量上升」→ 同样视为丢失中文译稿并保留库里字节。合法中文重译若只是
    合句 / 精简（中文行变少但没有新增纯英文行）→ False，不误伤。
    任一侧无法解析 → False（交给既有校验）。
    """
    if not isinstance(published_summary, dict) or not isinstance(incoming_summary, dict):
        return False
    if transcript_lines_contain_cjk(published_summary) and not transcript_lines_contain_cjk(incoming_summary):
        return True
    counts = _transcript_cjk_non_cjk_display_counts(published_summary)
    incoming_counts = _transcript_cjk_non_cjk_display_counts(incoming_summary)
    if counts is None or incoming_counts is None:
        return False
    published_cjk, published_non = counts
    incoming_cjk, incoming_non = incoming_counts
    if published_cjk <= 0:
        return False
    return incoming_cjk < published_cjk and incoming_non > published_non


def _displayed_transcript_texts(transcript_summary: dict | None) -> list[str] | None:
    """Displayed transcript lines (zh, else text) the App lists, stripped; blank lines skipped.

    Uses validate_transcript_zh(...)['lines'] so it mirrors PlayerReading.Transcript.
    """
    if not isinstance(transcript_summary, dict):
        return None
    lines = transcript_summary.get('lines')
    if not isinstance(lines, list):
        return None
    texts: list[str] = []
    for line in lines:
        text = line.get('display_text') if isinstance(line, dict) else None
        if isinstance(text, str) and text.strip():
            texts.append(text.strip())
    return texts


_TRANSCRIPT_TOP_OPTIONAL = (
    ('text', 'string'),
    ('audio_sha256', 'string'),
    ('timeline', 'string'),
)


def transcript_app_decodable(data: object) -> bool:
    """True when the App's `JSONDecoder().decode(PlayerReading.Transcript.self, …)` would succeed.

    第四十四关：`PlayerReading.Transcript` 顶层为合成 Codable（segments: [Segment]?、text /
    audio_sha256 / timeline: String?）；Segment 自身字段用 try? 容错，但 segments 不是数组、
    数组元素不是对象、顶层 text 等不是字符串、被解码字符串含孤立代理项 → 整份 Transcript 解码失败，
    播放页字幕正文为空。
    """
    if not isinstance(data, dict):
        return False
    for key, kind in _TRANSCRIPT_TOP_OPTIONAL:
        if not _swift_optional_ok(data, key, kind):
            return False
    segments = data.get('segments', _SWIFT_MISSING)
    if segments is _SWIFT_MISSING or segments is None:
        return True
    if not isinstance(segments, list):
        return False
    return all(isinstance(seg, dict) for seg in segments)


def transcript_incoming_undecodable_by_app(
    published_summary: dict | None,
    incoming_summary: dict | None,
) -> bool:
    """True when incoming transcript would not decode in the App but the library's would.

    第四十四关：同音频再发布 / 补绑带来的 transcript_zh.json 会被 App 严格 Codable 解码失败
    （播放页中文译稿正文读不出）→ 保留库里那份译稿字节。发布 / 补绑仍成功。
    入参为 validate_transcript_zh 的 summary（取其 'data'）。
    """
    if not isinstance(published_summary, dict) or not isinstance(incoming_summary, dict):
        return False
    published = published_summary.get('data')
    incoming = incoming_summary.get('data')
    if not isinstance(published, dict) or not isinstance(incoming, dict):
        return False
    if transcript_app_decodable(incoming):
        return False
    return transcript_app_decodable(published)


def transcript_drops_published_lines(
    published_summary: dict | None,
    incoming_summary: dict | None,
) -> bool:
    """True when a same-audio republish / backfill would delete published transcript lines.

    第四十一关：同音频再发布 / 补绑带来的译稿，其显示行全部是库里已有的显示行（没有带来
    任何新句子：不是重译、不是合句、不是改写），但库里至少有一条显示行在带来的译稿里
    不再出现（整句被删，或被另一句的复制顶替）→ 保留库里那份译稿字节。
    保留后其后的导读 preserve / 点段保留按库里译稿哈希判断，点段不再因这次删句被剥。

    不拦：带来任何库里没有的显示行（新译文 / 合句 / 改写 / 标点变动）；显示行完全相同
    （含只改 en 原文）；任务显示行为空；库里显示行不含中文。任一侧无法读取 → False。
    """
    published = _displayed_transcript_texts(published_summary)
    incoming = _displayed_transcript_texts(incoming_summary)
    if not published or not incoming:
        return False
    if not any(_text_has_chinese(text) for text in published):
        return False
    published_set = set(published)
    if any(text not in published_set for text in incoming):
        return False
    incoming_set = set(incoming)
    return any(text not in incoming_set for text in published)


def extract_summary_line_text(packet: dict | None) -> str:
    """Trimmed summary_line of an extract packet ('' when missing / not a string)."""
    if not isinstance(packet, dict):
        return ''
    value = packet.get('summary_line')
    return value.strip() if isinstance(value, str) else ''


def extract_loses_published_summary_line(published: dict | None, incoming: dict | None) -> bool:
    """True when a republish / backfill would drop or de-Chinese the library's 一句话导读.

    第三十四关：App 播放页「导读」面板顶部的「一句话导读」取自 extract 包的 summary_line，
    且只在包为 ready 深度、summary_line 去空白后非空时显示。
    - 库里 summary_line 非空，任务 / 补绑带来的同名导读 summary_line 缺失或空白 → True。
    - 库里 summary_line 含中文，带来的 summary_line 非空但完全没有中文（纯英文）→ True。
    其余（新 summary 仍含中文、库里本无 summary）→ False。调用方只在同音频时使用，
    且只把库里的 summary_line 字段补回带来的包，不整包替换。
    """
    published_text = extract_summary_line_text(published)
    if not published_text:
        return False
    incoming_text = extract_summary_line_text(incoming)
    if not incoming_text:
        return True
    published_cjk = any('\u4e00' <= char <= '\u9fff' for char in published_text)
    incoming_cjk = any('\u4e00' <= char <= '\u9fff' for char in incoming_text)
    return published_cjk and not incoming_cjk


def restore_published_summary_line(staged_raw: bytes, published_raw: bytes) -> bytes | None:
    """Return staged extract bytes with the published summary_line restored, or None if no change.

    Only the summary_line field changes; every other field of the staged packet is kept.
    Unparseable input → None (leave the staged bytes to the existing validation).
    """
    try:
        staged = decode_json_strict(staged_raw)
        published = decode_json_strict(published_raw)
    except (SidecarError, ValueError, RecursionError):
        return None
    if not isinstance(staged, dict) or not isinstance(published, dict):
        return None
    if not extract_loses_published_summary_line(published, staged):
        return None
    staged['summary_line'] = published['summary_line']
    return (json.dumps(staged, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


def _displayed_point_listen_texts(index: dict | None) -> list[str] | None:
    """viewpoint_text of point-listen rows the App lists (index_include != false, non-blank).

    Mirrors PointListening.rows: `index.viewpoints.filter { $0.indexInclude != false && !text.isEmpty }`.
    Returns None when the index / viewpoints shape cannot be read.
    """
    if not isinstance(index, dict):
        return None
    viewpoints = index.get('viewpoints')
    if not isinstance(viewpoints, list):
        return None
    texts: list[str] = []
    for row in viewpoints:
        if not isinstance(row, dict) or row.get('index_include') is False:
            continue
        text = row.get('viewpoint_text')
        if isinstance(text, str) and text.strip():
            texts.append(text)
    return texts


def _rebind_kept_point_listen_to_incoming(
    kept: dict | None,
    incoming: dict | None,
    stage_extract_packets: list[dict],
    staged_transcript_hash: str | None,
):
    """Retarget a retained library point-listen onto the packet_id of the incoming index, if valid.

    第四十二关：保留库里点段时，若库里点段的 packet_id 已不对应本轮任何 ready 深度导读，
    而任务 / 补绑带来的点段 packet_id 对应当前译稿哈希对齐的 ready 深度导读 → 仅改 packet_id。
    否则返回 None（不改）。
    """
    if not isinstance(kept, dict) or not isinstance(incoming, dict):
        return None
    staged_hash = normalize_transcript_hash(staged_transcript_hash)
    if not staged_hash:
        return None
    kept_pid = kept.get('packet_id')
    incoming_pid = incoming.get('packet_id')
    if not isinstance(incoming_pid, str) or not incoming_pid.strip():
        return None
    if normalize_transcript_hash(kept.get('transcript_hash')) != staged_hash:
        return None
    ready_ids: set[str] = set()
    for pkt in stage_extract_packets:
        if not isinstance(pkt, dict):
            continue
        if pkt.get('status') != 'ready' or pkt.get('mode') == 'light' or is_placeholder_deep_packet(pkt):
            continue
        if normalize_transcript_hash(pkt.get('transcript_hash')) != staged_hash:
            continue
        pid = pkt.get('packet_id')
        if isinstance(pid, str) and pid.strip():
            ready_ids.add(pid.strip())
    if isinstance(kept_pid, str) and kept_pid.strip() in ready_ids:
        return None
    if incoming_pid.strip() not in ready_ids:
        return None
    updated = copy.deepcopy(kept)
    updated['packet_id'] = incoming_pid.strip()
    return updated


_SWIFT_MISSING = object()


def _swift_optional_ok(container: dict, key: str, kind: str) -> bool:
    """Mirrors `try values.decodeIfPresent(T.self, forKey:)`: absent / null OK; wrong type fails."""
    value = container.get(key, _SWIFT_MISSING)
    if value is _SWIFT_MISSING or value is None:
        return True
    return _swift_value_ok(value, kind)


def _swift_value_ok(value: object, kind: str) -> bool:
    if kind == 'string':
        if not isinstance(value, str):
            return False
        try:
            # JSONDecoder rejects unpaired UTF-16 surrogates (\ud800–\udfff) in decoded strings.
            value.encode('utf-8')
        except UnicodeEncodeError:
            return False
        return True
    if kind == 'bool':
        return isinstance(value, bool)
    if kind == 'double':
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return False
        try:
            # JSONDecoder rejects number literals outside the Double range (e.g. 1e400).
            return math.isfinite(float(value))
        except OverflowError:
            return False
    raise ValueError(kind)


_POINT_LISTEN_TOP_REQUIRED = (
    ('work_id', 'string'),
    ('packet_id', 'string'),
    ('transcript_hash', 'string'),
    ('audio_sha256', 'string'),
    ('timeline', 'string'),
)
_POINT_LISTEN_TOP_OPTIONAL = (('output_version', 'string'),)
_POINT_LISTEN_ROW_REQUIRED = (('id', 'string'), ('viewpoint_text', 'string'))
_POINT_LISTEN_ROW_OPTIONAL = (
    ('span', 'string'),
    ('t_start', 'double'),
    ('t_end', 'double'),
    ('index_include', 'bool'),
    ('source_kind', 'string'),
    ('source_point_id', 'string'),
)


def point_listen_app_decodable(index: object) -> bool:
    """True when the App's `JSONDecoder().decode(PointListenIndex.self, …)` would succeed.

    第四十四关：App `PointListening` 用严格 Codable 读 point-listen.json（`ListenViewpoint` 无自定义
    解码；`PointListenIndex.init(from:)` 逐字段 `decode`）。任一被解码字段类型不符（如
    `index_include` 为字符串 "false" / 0、`output_version` 为数字、隐藏条目的 span / t_start /
    source_point_id 类型不符）、必填字段缺失、被解码字符串含孤立代理项、数字超出 Double 范围，
    整份索引解码失败：播放页点段（reading.nodes）为空，导读页「点段跳听」退回只读的 claims /
    open_questions 并停用跳转。未知键 App 忽略，这里也不看。
    """
    if not isinstance(index, dict):
        return False
    for key, kind in _POINT_LISTEN_TOP_REQUIRED:
        if key not in index or not _swift_value_ok(index[key], kind):
            return False
    for key, kind in _POINT_LISTEN_TOP_OPTIONAL:
        if not _swift_optional_ok(index, key, kind):
            return False
    if 'viewpoints' not in index:
        return False
    viewpoints = index['viewpoints']
    if not isinstance(viewpoints, list):
        return False
    for row in viewpoints:
        if not isinstance(row, dict):
            return False
        for key, kind in _POINT_LISTEN_ROW_REQUIRED:
            if key not in row or not _swift_value_ok(row[key], kind):
                return False
        for key, kind in _POINT_LISTEN_ROW_OPTIONAL:
            if not _swift_optional_ok(row, key, kind):
                return False
    return True


def point_listen_incoming_undecodable_by_app(
    published: dict | None,
    incoming: dict | None,
) -> bool:
    """True when incoming point-listen would not decode in the App but the library's would.

    第四十四关：同音频再发布 / 补绑带来的 point-listen.json 会被 App 严格 Codable 解码失败
    （整份点段读不出）→ 调用方并入 keep_published_pl，保留库里那份点段。发布 / 补绑仍成功。
    库里那份本身也读不出、或任一侧不是对象 → False（保留无意义）。
    """
    if not isinstance(published, dict) or not isinstance(incoming, dict):
        return False
    if point_listen_app_decodable(incoming):
        return False
    return point_listen_app_decodable(published)


def point_listen_drops_published_rows(
    published: dict | None,
    incoming: dict | None,
) -> bool:
    """True when incoming point-listen visible rows are all published rows, yet a published row is gone.

    第四十二关：任务 / 补绑带来的点段可见 viewpoint_text 全部是库里已有的可见点段文案，
    但库里至少一条可见点段文案不再出现（整条被删，或被另一条的复制顶替）→ 保留库里点段。
    """
    published_texts = _displayed_point_listen_texts(published)
    incoming_texts = _displayed_point_listen_texts(incoming)
    if not published_texts or not incoming_texts:
        return False
    if not any(_text_has_chinese(t) for t in published_texts):
        return False
    pub = {t.strip() for t in published_texts}
    inc = {t.strip() for t in incoming_texts}
    if any(t not in pub for t in inc):
        return False
    return any(t not in inc for t in pub)


def point_listen_loses_published_chinese(
    published: dict | None,
    incoming: dict | None,
) -> bool:
    """True when a republish / backfill would replace Chinese point-listen copy with all non-Chinese copy.

    第三十五关：库里已发布 point-listen.json 的可见点段 viewpoint_text 含中文，而任务 / 补绑带来的
    point-listen.json 可见点段 viewpoint_text 完全没有中文（整份纯英文）→ 保留库里那份点段字节。
    部分条变英文（incoming 仍有中文点段）→ False（产品口径，不拦）。调用方只在同音频时使用。
    任一侧无法读取 → False（交给既有校验 / 第二十五、三十二关）。
    """
    published_texts = _displayed_point_listen_texts(published)
    incoming_texts = _displayed_point_listen_texts(incoming)
    if published_texts is None or incoming_texts is None:
        return False
    published_cjk = any('\u4e00' <= char <= '\u9fff' for text in published_texts for char in text)
    incoming_cjk = any('\u4e00' <= char <= '\u9fff' for text in incoming_texts for char in text)
    return published_cjk and not incoming_cjk


def _point_listen_row_keys(row: dict) -> list[tuple[str, str]]:
    keys: list[tuple[str, str]] = []
    source_point_id = row.get('source_point_id')
    if isinstance(source_point_id, str) and source_point_id.strip():
        kind = row.get('source_kind')
        kind_norm = kind.strip().lower() if isinstance(kind, str) else ''
        keys.append(('source:' + kind_norm, source_point_id.strip()))
    row_id = row.get('id')
    if isinstance(row_id, str) and row_id.strip():
        keys.append(('id', row_id.strip()))
    return keys


def _is_displayed_point_listen_row(row: object) -> bool:
    if not isinstance(row, dict) or row.get('index_include') is False:
        return False
    text = row.get('viewpoint_text')
    return isinstance(text, str) and bool(text.strip())


def _merge_published_point_listen_texts(staged: dict, published: dict) -> dict | None:
    """Copy the library's Chinese viewpoint_text into matching incoming rows (text only)."""
    staged_rows = staged.get('viewpoints')
    published_rows = published.get('viewpoints')
    if not isinstance(staged_rows, list) or not isinstance(published_rows, list):
        return None
    published_displayed = [row for row in published_rows if _is_displayed_point_listen_row(row)]
    staged_displayed = [row for row in staged_rows if _is_displayed_point_listen_row(row)]
    if not published_displayed or not staged_displayed:
        return None
    merged = copy.deepcopy(staged)
    merged_rows = merged['viewpoints']
    merged_displayed = [row for row in merged_rows if _is_displayed_point_listen_row(row)]
    used: set[int] = set()
    matched = 0
    for row in merged_displayed:
        row_keys = _point_listen_row_keys(row)
        for idx, pub in enumerate(published_displayed):
            if idx in used:
                continue
            if any(key in _point_listen_row_keys(pub) for key in row_keys):
                row['viewpoint_text'] = pub['viewpoint_text']
                used.add(idx)
                matched += 1
                break
    if matched == 0 and len(merged_displayed) == len(published_displayed):
        # 条目编号全换但条数相同：按顺序对应。
        for row, pub in zip(merged_displayed, published_displayed):
            row['viewpoint_text'] = pub['viewpoint_text']
        matched = len(merged_displayed)
    if matched == 0 or not any(
        '\u4e00' <= char <= '\u9fff'
        for row in merged_displayed for char in row.get('viewpoint_text', '')
    ):
        return None
    return merged


def restore_published_point_listen_chinese(staged_raw: bytes, published_raw: bytes) -> bytes | None:
    """Return point-listen bytes that keep the library's Chinese 点段 copy, or None if no change.

    第三十五关：库里 point-listen.json 可见点段 viewpoint_text 含中文，而任务 / 补绑带来的可见点段
    viewpoint_text 整份没有中文（纯英文）→
    - 两侧绑定字段（packet_id / transcript_hash）相同：返回库里那份点段字节（整份保留）。
    - 绑定字段不同（换了导读编号或译稿版本）：以 incoming 为底，只把对应条目的 viewpoint_text
      换成库里的中文文案；span / 时间 / 绑定字段跟 incoming，避免旧 span 与新译稿对不上而拒绝发布。
    部分条变英文（incoming 仍有中文点段）→ None（产品口径，不拦）。无法解析 / 对不上条目 → None。
    """
    try:
        staged = decode_json_strict(staged_raw)
        published = decode_json_strict(published_raw)
    except (SidecarError, ValueError, RecursionError):
        return None
    if not isinstance(staged, dict) or not isinstance(published, dict):
        return None
    if not point_listen_loses_published_chinese(published, staged):
        return None
    if all(staged.get(field) == published.get(field) for field in ('packet_id', 'transcript_hash')):
        return published_raw
    merged = _merge_published_point_listen_texts(staged, published)
    if merged is None:
        return None
    return (json.dumps(merged, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


def rebind_point_listen_to_ready_deep(
    index: dict | None,
    *,
    ready_deep_packets: list[dict],
    staged_transcript_hash: str | None,
) -> dict | None:
    """Retarget inherited point-listen.packet_id onto a same-hash ready deep extract.

    第三十七关：同音频补绑 / 再发布换了导读编号（extract packet_id），但任务 / 补绑未带
    point-listen.json 时，不得剥掉库里已有点段；把 packet_id 改绑到与当前译稿哈希对齐的
    第一条 ready 深度导读，viewpoint_text 等其余字段原样保留。发布 / 补绑仍成功。

    不适用（返回 None）时：
    - 点段本就已对齐某条 ready deep；
    - 点段 transcript_hash 与当前译稿不一致（真 stale，交给既有剥除 / 校验）；
    - 没有可对齐的 ready deep。
    """
    if not isinstance(index, dict):
        return None
    staged_hash = normalize_transcript_hash(staged_transcript_hash)
    if not staged_hash:
        return None
    pl_pid = index.get('packet_id')
    if not isinstance(pl_pid, str) or not pl_pid.strip():
        return None
    pl_hash = normalize_transcript_hash(index.get('transcript_hash'))
    if pl_hash != staged_hash:
        return None

    candidates: list[str] = []
    for pkt in ready_deep_packets:
        if not isinstance(pkt, dict):
            continue
        if pkt.get('status') != 'ready' or pkt.get('mode') == 'light':
            continue
        if is_placeholder_deep_packet(pkt):
            continue
        if normalize_transcript_hash(pkt.get('transcript_hash')) != staged_hash:
            continue
        pid = pkt.get('packet_id')
        if isinstance(pid, str) and pid.strip() and pid.strip() not in candidates:
            candidates.append(pid.strip())
    if not candidates:
        return None
    if pl_pid.strip() in candidates:
        return None
    updated = copy.deepcopy(index)

    updated['packet_id'] = candidates[0]
    return updated


_EXTRACT_BODY_LISTS = ('claims', 'methods', 'open_questions')


def _text_has_chinese(value: object) -> bool:
    return isinstance(value, str) and any('\u4e00' <= char <= '\u9fff' for char in value)


def _extract_displayed_body_texts(packet: dict | None) -> list[str] | None:
    """User-visible extract body strings from claims / methods / open_questions.

    claims / open_questions → text；methods → title + steps。discarded 条目不计。
    Returns None when packet is not a dict (caller treats as unread).
    """
    if not isinstance(packet, dict):
        return None
    texts: list[str] = []
    for key in _EXTRACT_BODY_LISTS:
        items = packet.get(key)
        if not isinstance(items, list):
            continue
        for item in items:
            if not isinstance(item, dict) or item.get('status') == 'discarded':
                continue
            if key == 'methods':
                title = item.get('title')
                if isinstance(title, str) and title.strip():
                    texts.append(title)
                steps = item.get('steps')
                if isinstance(steps, list):
                    for step in steps:
                        if isinstance(step, str) and step.strip():
                            texts.append(step)
            else:
                text = item.get('text')
                if isinstance(text, str) and text.strip():
                    texts.append(text)
    return texts


def extract_packet_body_has_chinese(packet: dict | None) -> bool:
    """True when extract claims/methods/open_questions visible body contains Chinese."""
    texts = _extract_displayed_body_texts(packet)
    if not texts:
        return False
    return any(_text_has_chinese(text) for text in texts)


def _point_listen_is_app_readable_chinese_main_path(index: dict | None) -> bool:
    """True when the point-listen.json is a Chinese point-listen main path the App can actually show.

    第四十五关：第四十关把「点段含中文」当作中文点段主路径，从而不恢复被整份英文化的 extract 正文。
    但 point-listen.json 若会被 App 严格 Codable 解码失败（如 index_include 为字符串 "false"），
    App 导读页的 index 为 nil，退回读 extract claims / open_questions；此时点段不是用户能看到的主路径。
    所以只有「含中文可见点段」且「App 能解码」的点段才算中文点段主路径。
    """
    if not isinstance(index, dict):
        return False
    return published_has_chinese_point_listen(index) and point_listen_app_decodable(index)


def published_has_chinese_point_listen(published: dict | None) -> bool:
    """True when library point-listen.json has at least one displayed Chinese viewpoint_text."""
    texts = _displayed_point_listen_texts(published)
    if not texts:
        return False
    return any(_text_has_chinese(text) for text in texts)


def point_listen_incoming_all_non_chinese(incoming: dict | None) -> bool:
    """True when incoming displayed viewpoint_text rows exist and none contain Chinese."""
    texts = _displayed_point_listen_texts(incoming)
    if texts is None or not texts:
        return False
    return not any(_text_has_chinese(text) for text in texts)


def should_skip_english_point_listen_when_absent(
    incoming: dict | None,
    *,
    published_pl_present: bool,
    published_extract_packets: list[dict] | None,
) -> bool:
    """第三十九关：库里无点段，任务点段可见文案全无中文，库里 extract 仍有中文正文 → 不写入。

    首发 / 音频变化由调用方排除。任务点段含中文 → False（照写）。
    """
    if published_pl_present:
        return False
    if not point_listen_incoming_all_non_chinese(incoming):
        return False
    packets = published_extract_packets or []
    return any(extract_packet_body_has_chinese(packet) for packet in packets)


def should_skip_undecodable_point_listen_when_absent(
    incoming: dict | None,
    *,
    published_pl_present: bool,
) -> bool:
    """第四十七关：库里无点段，任务/补绑点段会被 App 严格 Codable 读不出 → 不写入。

    避免写入后永久挡住后续干净再发布的自动生成可读中文点段（库侧车中毒）。
    首发 / 音频变化由调用方排除。库里已有点段 → False（交第四十四关保留可读库份）。
    来料 App 能读 → False（照写，含纯英文可读点段由第三十九关另判）。
    """
    if published_pl_present:
        return False
    if not isinstance(incoming, dict):
        return False
    return not point_listen_app_decodable(incoming)


def extract_loses_published_body_chinese(
    published: dict | None,
    incoming: dict | None,
) -> bool:
    """True when published extract body has Chinese and incoming body is wholly non-Chinese.

    第四十关（整份）：claims / methods / open_questions 可见正文从中文变成纯英文。
    部分条仍含中文 → False。任一侧无正文可计 → False。
    """
    published_texts = _extract_displayed_body_texts(published)
    incoming_texts = _extract_displayed_body_texts(incoming)
    if not published_texts or not incoming_texts:
        return False
    published_cjk = any(_text_has_chinese(text) for text in published_texts)
    incoming_cjk = any(_text_has_chinese(text) for text in incoming_texts)
    return published_cjk and not incoming_cjk


def _extract_body_item_keys(key: str, item: dict) -> list[tuple[str, str]]:
    keys: list[tuple[str, str]] = []
    item_id = item.get('id')
    if item_id is not None and str(item_id).strip():
        keys.append(('id', str(item_id).strip()))
    point_type = item.get('point_type')
    if isinstance(point_type, str) and point_type.strip():
        keys.append(('point_type', point_type.strip()))
    return keys


def _copy_extract_body_fields(key: str, dest: dict, source: dict) -> None:
    if key == 'methods':
        if 'title' in source:
            dest['title'] = source['title']
        if 'steps' in source:
            dest['steps'] = copy.deepcopy(source['steps'])
        return
    if 'text' in source:
        dest['text'] = source['text']


def _merge_published_extract_body_texts(staged: dict, published: dict) -> dict | None:
    """Copy library Chinese body fields into matching incoming extract rows (body only)."""
    merged = copy.deepcopy(staged)
    matched_any = False
    for key in _EXTRACT_BODY_LISTS:
        staged_items = merged.get(key)
        published_items = published.get(key)
        if not isinstance(staged_items, list) or not isinstance(published_items, list):
            continue
        published_live = [
            item for item in published_items
            if isinstance(item, dict) and item.get('status') != 'discarded'
        ]
        staged_live = [
            item for item in staged_items
            if isinstance(item, dict) and item.get('status') != 'discarded'
        ]
        if not published_live or not staged_live:
            continue
        used: set[int] = set()
        matched = 0
        for item in staged_live:
            item_keys = _extract_body_item_keys(key, item)
            for idx, pub in enumerate(published_live):
                if idx in used:
                    continue
                if any(k in _extract_body_item_keys(key, pub) for k in item_keys):
                    _copy_extract_body_fields(key, item, pub)
                    used.add(idx)
                    matched += 1
                    break
        if matched == 0 and len(staged_live) == len(published_live):
            for item, pub in zip(staged_live, published_live):
                _copy_extract_body_fields(key, item, pub)
            matched = len(staged_live)
        if matched:
            matched_any = True
    if not matched_any or not extract_packet_body_has_chinese(merged):
        return None
    return merged


def restore_published_extract_body_chinese(staged_raw: bytes, published_raw: bytes) -> bytes | None:
    """Return extract bytes with library Chinese body restored, or None if no change.

    第四十关：库里 extract 正文含中文，任务 / 补绑整份纯英文 → 以 incoming 为底，
    只把对应条目的正文（claims/open_questions 的 text，methods 的 title+steps）换回库里中文；
    其余字段（含 summary_line、packet_id、status）跟带来的那份。
    调用方仅在「无中文点段主路径」时启用（见 published_has_chinese_point_listen）。
    """
    try:
        staged = decode_json_strict(staged_raw)
        published = decode_json_strict(published_raw)
    except (SidecarError, ValueError, RecursionError):
        return None
    if not isinstance(staged, dict) or not isinstance(published, dict):
        return None
    if not extract_loses_published_body_chinese(published, staged):
        return None
    merged = _merge_published_extract_body_texts(staged, published)
    if merged is None:
        return None
    return (json.dumps(merged, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
