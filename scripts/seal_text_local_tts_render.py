#!/usr/bin/env python3
"""Offline sealing script for an existing text_local_tts isolation task.

Reads ONLY within the isolated job directory tree (package-meta.json,
PROBE-RECEIPT.md, and task_dir/*). Never opens the original Xingtu library or
raw/, never calls `say` / `edge-tts` / network APIs, and never modifies output.mp3.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from shengjian_audio_preflight import run_preflight, sha256_file
from studio_publish_icloud import (
    AUDIO_NAME,
    POINT_LISTEN_FILE,
    TRANSCRIPT_FILE,
    _compute_text_script_sha256,
    _probe_audio_metrics,
    atomic_write_json,
)

_HEX64_RE = re.compile(r'^[0-9a-f]{64}$')
_FORBIDDEN_METADATA_KEYS = ('audio_url', 'enclosure_url', 'feed_url')


class SealError(RuntimeError):
    pass


def _read_json_dict(path: Path) -> dict:
    if not path.is_file() or path.is_symlink():
        raise SealError(f'缺少或非法文件（禁止符号链接）：{path}')
    try:
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, json.JSONDecodeError) as exc:
        raise SealError(f'JSON 解析失败：{path}: {exc}') from exc
    if not isinstance(data, dict):
        raise SealError(f'JSON 顶层必须是对象：{path}')
    return data


def _find_isolated_root(task_dir: Path) -> Path:
    for candidate in (task_dir.parent, task_dir.parent.parent):
        if (candidate / 'package-meta.json').is_file() and (
            (candidate / 'PROBE-RECEIPT.md').is_file() or (candidate / 'PROBE-RECEIPT').is_file()
        ):
            return candidate
    raise SealError('未在隔离任务上级目录找到 package-meta.json 与 PROBE-RECEIPT')


def _parse_probe_receipt(receipt_path: Path) -> dict:
    if not receipt_path.is_file() or receipt_path.is_symlink():
        raise SealError(f'PROBE-RECEIPT 不存在或为符号链接：{receipt_path}')
    text = receipt_path.read_text(encoding='utf-8')
    sha_m = re.search(r'快照\s*sha256[：:]\s*`?([0-9a-f]{64})`?', text)
    bytes_m = re.search(r'选定页字节[：:]\s*`?(\d+)`?', text)
    backend_m = re.search(r'backend=([a-z0-9-]+)', text)
    voice_m = re.search(r'音色\s+([^\s，,]+)', text)
    if not sha_m or not bytes_m:
        raise SealError(f'PROBE-RECEIPT 缺少快照 sha256 或选定页字节：{receipt_path}')
    snap_sha = sha_m.group(1)
    snap_bytes = int(bytes_m.group(1))
    if not _HEX64_RE.fullmatch(snap_sha) or snap_bytes <= 0:
        raise SealError('PROBE-RECEIPT 快照 sha256 或字节数无效')
    return {
        'snapshot_sha256': snap_sha,
        'snapshot_bytes': snap_bytes,
        'backend': backend_m.group(1) if backend_m else 'macos-say-local',
        'voice': voice_m.group(1) if voice_m else 'Tingting',
    }


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def seal_task(task_dir: Path, *, run_preflight_check: bool = True) -> dict:
    task_dir = task_dir.expanduser().resolve()
    if not task_dir.is_dir() or task_dir.is_symlink():
        raise SealError(f'任务目录不存在或为符号链接：{task_dir}')

    iso_root = _find_isolated_root(task_dir)
    pkg_meta = _read_json_dict(iso_root / 'package-meta.json')
    receipt_file = iso_root / 'PROBE-RECEIPT.md'
    if not receipt_file.is_file():
        receipt_file = iso_root / 'PROBE-RECEIPT'
    probe_receipt = _parse_probe_receipt(receipt_file)

    pkg_sha = pkg_meta.get('snapshot_sha256')
    if not isinstance(pkg_sha, str) or not _HEX64_RE.fullmatch(pkg_sha):
        raise SealError('package-meta.json 缺少有效的 snapshot_sha256')
    if pkg_sha != probe_receipt['snapshot_sha256']:
        raise SealError('package-meta.json#snapshot_sha256 与 PROBE-RECEIPT 快照哈希不一致')

    mp3_path = task_dir / AUDIO_NAME
    if not mp3_path.is_file() or mp3_path.is_symlink():
        raise SealError(f'缺少成片音频：{mp3_path}')
    audio_bytes = mp3_path.stat().st_size
    audio_sha = sha256_file(mp3_path)
    if pkg_sha == audio_sha:
        raise SealError('快照哈希不得等于成片 audio_sha256')

    probed = _probe_audio_metrics(mp3_path)
    meta_path = task_dir / 'metadata.json'
    metadata = _read_json_dict(meta_path)
    if any(k in metadata for k in _FORBIDDEN_METADATA_KEYS):
        raise SealError('metadata.json 包含播客 URL 字段，禁止按文本合成封存')
    for key in ('work_id', 'source_kind', 'source_key', 'rev'):
        if metadata.get(key) != pkg_meta.get(key):
            raise SealError(f'metadata.json.{key} 与 package-meta.json 不一致')

    backend = probe_receipt['backend']
    voice = probe_receipt['voice']
    if backend != 'macos-say-local':
        raise SealError(f'不支持的本机合成后端：{backend}')
    if 'backend' in metadata and metadata['backend'] != backend:
        raise SealError('metadata.json 既有 backend 与 PROBE-RECEIPT 不一致')
    if 'voice' in metadata and metadata['voice'] != voice:
        raise SealError('metadata.json 既有 voice 与 PROBE-RECEIPT 不一致')
    if 'content_type' in metadata and metadata['content_type'] != 'article_listen':
        raise SealError('metadata.json 既有 content_type 不为 article_listen')

    updated_metadata = {
        **metadata,
        'backend': backend,
        'voice': voice,
        'content_type': 'article_listen',
    }
    if updated_metadata != metadata:
        atomic_write_json(meta_path, updated_metadata)

    tr_obj = _read_json_dict(task_dir / TRANSCRIPT_FILE)
    if tr_obj.get('content_type') != 'article_listen':
        raise SealError('transcript_zh.json content_type 必须为 article_listen')
    if tr_obj.get('audio_sha256') != audio_sha:
        raise SealError('transcript_zh.json audio_sha256 与 output.mp3 不一致')
    tr_segments = tr_obj.get('segments')
    if not isinstance(tr_segments, list) or not tr_segments:
        raise SealError('transcript_zh.json 缺少 segments')

    pl_path = task_dir / POINT_LISTEN_FILE
    if pl_path.exists():
        pl_obj = _read_json_dict(pl_path)
        if 'audio_sha256' in pl_obj and pl_obj.get('audio_sha256') != audio_sha:
            raise SealError('point-listen.json audio_sha256 与 output.mp3 不一致')

    source_identity = {
        'schema_version': 1,
        'kind': 'text_snapshot',
        'source_kind': metadata['source_kind'],
        'value': metadata['source_key'],
        'rev': metadata['rev'],
        'title': metadata.get('title') or pkg_meta.get('title'),
        'sha256': pkg_sha,
        'bytes': probe_receipt['snapshot_bytes'],
        'encoding': 'utf-8',
        'snapshot_provenance': 'receipt:package-meta.json#snapshot_sha256+PROBE-RECEIPT#bytes',
    }

    doc_segments = []
    measured_segments = []
    for idx, seg in enumerate(tr_segments):
        if not isinstance(seg, dict):
            raise SealError(f'transcript_zh.json 第 {idx} 段格式无效')
        doc_segments.append({
            'id': seg['id'],
            'order': idx,
            'chapter_id': seg['chapter_id'],
            'chapter_title': seg['chapter_title'],
            'text': seg['text'],
            'chinese': seg['zh'],
            'is_ad': False,
            'rendered_start_sec': float(seg['t_start']),
            'rendered_end_sec': float(seg['t_end']),
        })
        measured_segments.append({
            'id': seg['id'],
            't_start': float(seg['t_start']),
            't_end': float(seg['t_end']),
        })

    script_sha256 = _compute_text_script_sha256(doc_segments)
    document = {
        'schema_version': 1,
        'content_type': 'article_listen',
        'source_kind': 'text_snapshot',
        'timeline_basis': 'rendered_audio_measured',
        'script_sha256': script_sha256,
        'segments': doc_segments,
    }

    source_identity_path = task_dir / 'source-identity.json'
    document_path = task_dir / 'document.json'
    render_identity_path = task_dir / 'render-identity.json'

    atomic_write_json(source_identity_path, source_identity)
    atomic_write_json(document_path, document)

    source_identity_sha = _sha256_bytes(source_identity_path.read_bytes())
    document_sha = _sha256_bytes(document_path.read_bytes())

    render_identity = {
        'schema_version': 1,
        'render_mode': 'text_local_tts',
        'backend': backend,
        'voice': voice,
        'document_sha256': document_sha,
        'source_identity_sha256': source_identity_sha,
        'script_sha256': script_sha256,
        'audio_sha256': audio_sha,
        'audio_bytes': audio_bytes,
        'audio_duration_sec': round(probed['duration_sec'], 3),
        'sample_rate': probed['sample_rate'],
        'channels': probed['channels'],
        'measured_segments': measured_segments,
    }
    atomic_write_json(render_identity_path, render_identity)

    verdict = None
    if run_preflight_check:
        report = run_preflight(mp3_path, output_dir=task_dir / 'preflight', studio_job=task_dir)
        verdict = report.get('verdict')
        if verdict != 'CLEAR':
            raise SealError(f'封存后预检未通过 CLEAR（verdict={verdict}）')

    return {
        'task_dir': str(task_dir),
        'audio_sha256': audio_sha,
        'snapshot_sha256': pkg_sha,
        'snapshot_bytes': probe_receipt['snapshot_bytes'],
        'verdict': verdict,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='为已有本机文本合成试听离线封存三文件', allow_abbrev=False)
    parser.add_argument('--task-dir', required=True, type=Path, help='隔离发布任务目录')
    parser.add_argument('--no-preflight', action='store_true', help='仅写三文件与 metadata，跳过 preflight 自检')
    args = parser.parse_args(argv)
    try:
        result = seal_task(args.task_dir, run_preflight_check=not args.no_preflight)
    except Exception as exc:
        print(f'封存失败：{exc}', file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
