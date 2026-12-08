"""Targeted regression tests for sidecar packaging, D4 gate, point-listen rules, and legacy refresh."""
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
from array import array
import math
import wave
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import studio_original_pending as original_pending
import studio_publish_icloud as publisher
from studio_recovery import fingerprint
from studio_sidecars import (
    SidecarError,
    build_point_listen_from_bound_segments,
    compute_transcript_hash,
    materialize_transcript_zh_from_document,
    normalize_transcript_hash,
    validate_point_listen,
    validate_transcript_zh,
)
from temporary_audio import sha256_file


@pytest.fixture(autouse=True)
def _stub_hooks(monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_snapshot_library_or_refuse', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_restore_library_snapshot', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_discard_library_snapshot', lambda *a, **k: None)
    monkeypatch.setattr('studio_artwork.attach_cover', lambda *a, **k: None)


def _write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def _make_wav_and_mp3(folder: Path, freq: int = 440, seconds: int = 2) -> tuple[Path, Path]:
    rate = 24000
    wav = folder / 'src.wav'
    frames = array('h', (int(3000 * math.sin(2 * math.pi * freq * n / rate)) for n in range(rate * seconds)))
    with wave.open(str(wav), 'wb') as handle:
        handle.setparams((1, 2, rate, 0, 'NONE', 'not compressed'))
        handle.writeframes(frames.tobytes())
    mp3 = folder / 'output.mp3'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', str(wav), str(mp3)], check=True)
    return wav, mp3


def _make_render_job(job: Path, *, freq: int = 440, zh1: str = '第一段中文译稿内容足够长',
                     zh2: str = '第二段中文译稿内容足够长', include_ad: bool = False) -> tuple[dict, str]:
    job.mkdir(parents=True, exist_ok=True)
    wav, mp3 = _make_wav_and_mp3(job, freq=freq, seconds=2)
    source = {'kind': 'youtube', 'value': 'https://www.youtube.com/watch?v=MM-C3JqCXBk'}
    lock = job / 'source-identity.json'
    _write_json(lock, {**source, 'sha256': sha256_file(wav), 'bytes': wav.stat().st_size, 'duration_ms': 2000})
    _write_json(job / 'config.json', {'source': source, 'expected_speakers': 1})
    _write_json(job / 'state.json', {'title': '侧车测试节目'})
    segments = [
        {'id': 'seg-1', 'speaker_id': 'host', 'start_ms': 0, 'end_ms': 1000,
         'text': 'First segment', 'chinese': zh1, 'ambiguous': False},
        {'id': 'seg-2', 'speaker_id': 'host', 'start_ms': 1000, 'end_ms': 2000,
         'text': 'Second segment', 'chinese': zh2, 'ambiguous': False},
    ]
    if include_ad:
        segments.insert(1, {'id': 'ad-1', 'speaker_id': 'host', 'start_ms': 900, 'end_ms': 1000,
                            'text': 'Ad break', 'is_ad': True})
    document = {'speakers': {'host': {'voice_slot': 'male_1'}}, 'references': {}, 'segments': segments}
    _write_json(job / 'document.json', document)
    _write_json(job / 'render-identity.json', {
        'schema_version': 1,
        'sample_rate': 24000,
        'audio_sha256': sha256_file(mp3),
        'document_sha256': fingerprint(document),
        'source_identity_sha256': sha256_file(lock),
        'timeline': [
            {'id': 'seg-1', 'start_frame': 0, 'end_frame': 24000},
            {'id': 'seg-2', 'start_frame': 24000, 'end_frame': 48000},
        ],
    })
    return document, sha256_file(mp3)


def _deep_packet(work_id: str, th_hash: str, *, packet_id: str = 'pkt-deep-1') -> dict:
    return {
        'packet_id': packet_id,
        'work_id': work_id,
        'schema_id': 'general',
        'mode': 'deep',
        'status': 'ready',
        'created_at': '2026-11-26T00:00:00+00:00',
        'transcript_hash': th_hash,
        'claims': [
            {
                'id': '1',
                'text': '第一条深度提炼观点文本足够长',
                'span': '第一段中文译稿内容足够长',
                'status': 'confirmed',
                'point_type': 'claim_core',
            }
        ],
        'methods': [
            {
                'id': '1',
                'title': '实操方法一',
                'steps': ['按照第二段中文译稿执行步骤'],
                'span': '第二段中文译稿内容足够长',
                'status': 'candidate',
                'point_type': 'method_craft',
            }
        ],
        'entities': [],
        'quotes': [],
        'open_questions': [],
        'actions': [],
    }


def test_first_render_publishes_directly_to_objects_with_all_sidecars(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-sidecar-01'
    _make_render_job(job)
    tr_text = '第一段中文译稿内容足够长\n第二段中文译稿内容足够长'
    th64 = hashlib.sha256(tr_text.encode('utf-8')).hexdigest()
    pkt = _deep_packet(job.name, th64)
    _write_json(job / 'extract.json', pkt)
    _write_json(job / 'extract.live.json', {**pkt, 'packet_id': 'pkt-live-1'})

    result = publisher.publish_job(job, library)
    rev = result['media_revision']
    assert rev['path'] == f"objects/{rev['sha256']}"
    assert rev['previous_path'] == ''
    for name in ('transcript_zh.json', 'extract.json', 'extract.live.json', 'point-listen.json'):
        assert name in rev['files']
    assert original_pending.digest(original_pending.json_bytes(dict(sorted(rev['files'].items())))) == rev['sha256']
    assert not (library / 'revisions').exists()


def test_d4_gate_blocks_missing_or_partial_transcript_across_all_paths(tmp_path):
    library = tmp_path / 'library'
    # 1) First publish without render and without transcript_zh.json -> PublishError
    job_plain = tmp_path / 'jobs' / 'ep-plain'
    job_plain.mkdir(parents=True)
    (job_plain / 'output.mp3').write_bytes(b'plain-audio')
    with pytest.raises(publisher.PublishError, match='D4'):
        publisher.publish_job(job_plain, library)
    assert not (library / 'library.json').exists()

    # 2) Partial document (2 non-ad segments, 2nd missing chinese) -> PublishError
    job_partial = tmp_path / 'jobs' / 'ep-partial'
    _make_render_job(job_partial, zh2='')
    with pytest.raises(publisher.PublishError, match='译文'):
        publisher.publish_job(job_partial, library)

    # 3) Positive: ad segment without chinese is skipped and published
    job_ad = tmp_path / 'jobs' / 'ep-ad-ok'
    _make_render_job(job_ad, include_ad=True)
    tr_text = '第一段中文译稿内容足够长\n第二段中文译稿内容足够长'
    th64 = hashlib.sha256(tr_text.encode('utf-8')).hexdigest()
    _write_json(job_ad / 'extract.json', _deep_packet(job_ad.name, th64))
    res = publisher.publish_job(job_ad, library)
    tr = json.loads((Path(res['episode_dir']) / 'transcript_zh.json').read_text(encoding='utf-8'))
    assert [seg['id'] for seg in tr['segments']] == ['seg-1', 'seg-2']


def test_republish_objects_refresh_and_stale_and_point_listen_stripping(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-repub'
    _make_render_job(job)
    tr_text = '第一段中文译稿内容足够长\n第二段中文译稿内容足够长'
    th64 = hashlib.sha256(tr_text.encode('utf-8')).hexdigest()
    _write_json(job / 'extract.json', _deep_packet(job.name, th64))
    _write_json(job / 'extract.live.json', _deep_packet(job.name, th64, packet_id='pkt-live'))

    first = publisher.publish_job(job, library)
    first_dir = Path(first['episode_dir'])
    assert (first_dir / 'point-listen.json').is_file()

    # 4a: non-render same-audio refresh on objects/<old_sha>
    job_refresh = tmp_path / 'jobs_refresh' / job.name
    job_refresh.mkdir(parents=True)
    (job_refresh / 'output.mp3').write_bytes((job / 'output.mp3').read_bytes())
    _write_json(job_refresh / 'state.json', {'title': '刷新标题'})
    refreshed = publisher.publish_job(job_refresh, library)
    ref_dir = Path(refreshed['episode_dir'])
    assert refreshed['media_revision']['previous_path'] == first['media_revision']['path']
    assert first_dir.is_dir()
    assert (ref_dir / 'point-listen.json').is_file()

    # 4b: render republish with same transcript text -> extract stays ready, point-listen kept
    (job / 'extract.json').unlink()
    (job / 'extract.live.json').unlink()
    _write_json(job / 'state.json', {'title': '再次渲染同译稿'})
    same_tr = publisher.publish_job(job, library)
    same_dir = Path(same_tr['episode_dir'])
    assert json.loads((same_dir / 'extract.json').read_text(encoding='utf-8'))['status'] == 'ready'
    assert json.loads((same_dir / 'extract.live.json').read_text(encoding='utf-8'))['status'] == 'ready'
    assert (same_dir / 'point-listen.json').is_file()

    # 4c-1: changed transcript text -> extract stale(transcript_hash_changed), point-listen stripped
    _make_render_job(job, zh1='修改后的第一段译稿内容足够长')
    changed_tr = publisher.publish_job(job, library)
    chg_dir = Path(changed_tr['episode_dir'])
    assert json.loads((chg_dir / 'extract.json').read_text(encoding='utf-8'))['stale_reason'] == 'transcript_hash_changed'
    assert not (chg_dir / 'point-listen.json').exists()

    # 4c-2: same transcript text but audio_changed=True -> extract stale(audio_changed), point-listen stripped
    _make_render_job(job, freq=880, zh1='修改后的第一段译稿内容足够长')
    new_th = compute_transcript_hash('修改后的第一段译稿内容足够长\n第二段中文译稿内容足够长')
    _write_json(job / 'extract.json', _deep_packet(job.name, new_th))
    publisher.publish_job(job, library)
    (job / 'extract.json').unlink()
    _make_render_job(job, freq=660, zh1='修改后的第一段译稿内容足够长')
    changed_audio = publisher.publish_job(job, library)
    ca_dir = Path(changed_audio['episode_dir'])
    assert json.loads((ca_dir / 'extract.json').read_text(encoding='utf-8'))['stale_reason'] == 'audio_changed'
    assert not (ca_dir / 'point-listen.json').exists()


def test_legacy_episodes_refresh_point_listen_keep_and_strip_r5(tmp_path):
    """R5 positive A, positive B, and negative (transcript changed -> unlink legacy point-listen.json)."""
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-legacy-r5'
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job, freq=440, seconds=4)
    _write_json(job / 'state.json', {'title': '旧集点段刷新测试'})
    audio_sha = sha256_file(mp3)
    tr_data = {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.5},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 2.0, 't_end': 3.5},
        ],
    }
    _write_json(job / 'transcript_zh.json', tr_data)
    th = compute_transcript_hash('第一段中文译稿内容足够长\n第二段中文译稿内容足够长')
    pkt = _deep_packet(job.name, th)
    _write_json(job / 'extract.json', pkt)
    pl_v1 = {
        'schema_version': 1, 'work_id': job.name, 'packet_id': pkt['packet_id'],
        'transcript_hash': th, 'audio_sha256': audio_sha, 'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'viewpoint_text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
             't_start': 0.0, 't_end': 1.5, 'source_kind': 'claim', 'source_point_id': '1'},
            {'id': 'method-1', 'viewpoint_text': '实操方法一：按照第二段中文译稿执行步骤', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '1'},
        ],
    }
    _write_json(job / 'point-listen.json', pl_v1)
    publisher.publish_job(job, library)
    legacy = library / 'episodes' / job.name
    assert (legacy / 'point-listen.json').is_file()

    # Positive A: same audio, same transcript, job/ omits point-listen.json -> keep legacy point-listen.json
    (job / 'point-listen.json').unlink()
    (job / 'extract.json').unlink()
    _write_json(job / 'state.json', {'title': '正例A标题'})
    publisher.publish_job(job, library)
    assert json.loads((legacy / 'extract.json').read_text(encoding='utf-8'))['status'] == 'ready'
    assert (legacy / 'point-listen.json').is_file()
    assert json.loads((legacy / 'point-listen.json').read_text(encoding='utf-8'))['viewpoints'][0]['t_end'] == 1.5

    # Positive B: an updated point-listen window matches the retimed transcript.
    retimed_tr = {
        **tr_data,
        'segments': [{**tr_data['segments'][0], 't_end': 1.8}, tr_data['segments'][1]],
    }
    _write_json(job / 'transcript_zh.json', retimed_tr)
    pl_v2 = {**pl_v1, 'viewpoints': [{**pl_v1['viewpoints'][0], 't_end': 1.8}, pl_v1['viewpoints'][1]]}
    _write_json(job / 'point-listen.json', pl_v2)
    publisher.publish_job(job, library)
    assert (legacy / 'point-listen.json').read_bytes() == (job / 'point-listen.json').read_bytes()

    # Negative: transcript changed -> extract stale, stage stripped, legacy/point-listen.json unlinked
    (job / 'point-listen.json').unlink()
    _write_json(job / 'transcript_zh.json', {
        **tr_data,
        'segments': [
            {'id': 's1', 'zh': '改稿后的第一段中文译稿内容', 't_start': 0.0, 't_end': 2.0},
            tr_data['segments'][1],
        ],
    })
    publisher.publish_job(job, library)
    assert json.loads((legacy / 'extract.json').read_text(encoding='utf-8'))['status'] == 'stale'
    assert not (legacy / 'point-listen.json').exists()


def test_point_listen_contracts_and_materialization_signature(tmp_path):
    # 3b: normalize_transcript_hash strict 16/64
    assert normalize_transcript_hash('A' * 16) == 'a' * 16
    assert normalize_transcript_hash('F' * 64) == 'f' * 16
    for bad in ('a' * 15, 'a' * 17, 'a' * 32, 'g' * 16, '', None):
        assert normalize_transcript_hash(bad) is None

    # 3a & 3c: refuse unlabelled timeline / source.seconds; method without text & id prefix
    audio_sha = 'b' * 64
    th = compute_transcript_hash('第一段中文译稿内容足够长\n第二段中文译稿内容足够长')
    pkt = _deep_packet('ep-1', th)
    src_summary = validate_transcript_zh(json.dumps({
        'timeline': 'source.seconds', 'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.5},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 1.5, 't_end': 3.0},
        ],
    }).encode('utf-8'))
    assert build_point_listen_from_bound_segments(
        episode_id='ep-1', audio_sha256=audio_sha, duration_sec=4.0,
        transcript_summary=src_summary, packet=pkt,
    ) is None

    out_summary = validate_transcript_zh(json.dumps({
        'timeline': 'output.mp3.seconds', 'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.5},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 1.5, 't_end': 3.0},
        ],
    }).encode('utf-8'))
    built = build_point_listen_from_bound_segments(
        episode_id='ep-1', audio_sha256=audio_sha, duration_sec=4.0,
        transcript_summary=out_summary, packet=pkt,
    )
    assert built is not None
    assert [vp['id'] for vp in built['viewpoints']] == ['claim-1', 'method-1']

    # 3d: duration_sec fail-closed
    raw_pl = json.dumps(built).encode('utf-8')
    for bad_dur in (None, 0, -1, float('nan')):
        with pytest.raises(SidecarError):
            validate_point_listen(raw_pl, episode_id='ep-1', audio_sha256=audio_sha,
                                  duration_sec=bad_dur, extract_packets=[pkt])

    # 8c: duration_sec is required keyword-only argument
    doc = {'segments': [{'id': 's1', 'chinese': '第一段', 'start_ms': 0, 'end_ms': 1000}]}
    with pytest.raises(TypeError):
        materialize_transcript_zh_from_document(doc, {}, audio_sha256=audio_sha)  # type: ignore[call-arg]


def test_v2_snapshot_l1079_and_fail_closed_and_read_translations(tmp_path, monkeypatch):
    library = tmp_path / 'library'
    library.mkdir()
    listing = library / 'library.json'
    v2_init = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 4,
        'episodes': [{'id': 'old-1', 'title': 'Old', 'created_at': '2026-11-20T00:00:00+00:00'}],
    }
    _write_json(listing, v2_init)
    before_bytes = listing.read_bytes()

    # 6c-2: _write_snapshot old_index=None fail-closed on non-empty v2 catalog
    with pytest.raises(publisher.PublishError, match='基线字节'):
        publisher._write_snapshot(listing, v2_init, {'old-1': v2_init['episodes'][0]}, old_index=None)
    assert listing.read_bytes() == before_bytes

    # 6c-1: non-render first publish on v2 catalog passes old_index at L1079
    job = tmp_path / 'jobs' / 'ep-v2-plain'
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job, freq=440, seconds=4)
    audio_sha = sha256_file(mp3)
    tr_text = '第一段中文译稿内容足够长\n第二段中文译稿内容足够长'
    _write_json(job / 'transcript_zh.json', {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 2.0},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 2.0, 't_end': 4.0},
        ],
    })
    _write_json(job / 'extract.json', _deep_packet(job.name, compute_transcript_hash(tr_text)))
    _write_json(job / 'state.json', {'title': '侧车测试节目'})
    publisher.publish_job(job, library)
    after = json.loads(listing.read_bytes())
    assert next(ep for ep in after['episodes'] if ep['id'] == job.name)['title'] == '侧车测试节目'
    assert after['generation'] == 5
    assert after['parent'] == original_pending.digest(before_bytes)

    # 6c-3: _read_library_index error translations
    broken_listing = tmp_path / 'broken.json'
    broken_listing.write_bytes(b'\xff\xfe')
    with pytest.raises(publisher.PublishError, match='索引格式无效'):
        publisher._read_library_index(broken_listing)

    monkeypatch.setattr(publisher, '_read_library_bytes', lambda p: (_ for _ in ()).throw(PermissionError('denied')))
    with pytest.raises(publisher.PublishError, match='无法读取现有资料库索引'):
        publisher._read_library_index(listing)


# ---------------------------------------------------------------------------
# 第二十二关：再发布不得用任务目录里未就绪（queued/running/failed）、轻摘或占位的导读
# 顶掉库里已就绪的深度导读；点段跟随保留。
# ---------------------------------------------------------------------------

_TR_TEXT = '第一段中文译稿内容足够长\n第二段中文译稿内容足够长'


def _current_revision_dir(library: Path, ep_id: str) -> Path:
    listing = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    row = next(ep for ep in listing['episodes'] if ep['id'] == ep_id)
    return library / row['media_revision']['path']


def _downgraded(packet: dict, kind: str) -> dict:
    out = json.loads(json.dumps(packet))
    if kind == 'light':
        out['mode'] = 'light'
    elif kind == 'placeholder':
        out['packet_id'] = f"{out['packet_id']}-deep-mock"
    else:
        out['status'] = kind
        out['claims'] = []
        out['methods'] = []
    return out


def _published_revision_with_deep_extract(tmp_path: Path) -> tuple[Path, Path, dict[str, bytes], bytes]:
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c22'
    _make_render_job(job)
    th = compute_transcript_hash(_TR_TEXT)
    _write_json(job / 'extract.json', _deep_packet(job.name, th))
    _write_json(job / 'extract.live.json', _deep_packet(job.name, th, packet_id='pkt-live'))
    first = publisher.publish_job(job, library)
    first_dir = Path(first['episode_dir'])
    published = {name: (first_dir / name).read_bytes() for name in ('extract.json', 'extract.live.json')}
    assert (first_dir / 'point-listen.json').is_file()
    return library, job, published, (first_dir / 'point-listen.json').read_bytes()


@pytest.mark.parametrize('kind', ['queued', 'running', 'failed', 'light', 'placeholder'])
def test_c22_revision_republish_keeps_published_deep_extract_and_point_listen(tmp_path, kind):
    library, job, published, pl_bytes = _published_revision_with_deep_extract(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    _write_json(job / 'extract.json', _downgraded(_deep_packet(job.name, th), kind))
    _write_json(job / 'extract.live.json', _downgraded(_deep_packet(job.name, th, packet_id='pkt-live'), kind))

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


@pytest.mark.parametrize('downgraded_name', ['extract.json', 'extract.live.json'])
def test_c22_revision_republish_keeps_per_file_when_only_one_job_extract_downgrades(tmp_path, downgraded_name):
    library, job, published, pl_bytes = _published_revision_with_deep_extract(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    pid = 'pkt-deep-1' if downgraded_name == 'extract.json' else 'pkt-live'
    _write_json(job / downgraded_name, _downgraded(_deep_packet(job.name, th, packet_id=pid), 'queued'))

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c22_revision_republish_controls_no_job_extract_and_new_ready_deep_unchanged(tmp_path):
    # 对照 F：任务目录不带导读 → 继承库里 ready deep，点段保留
    library, job, published, pl_bytes = _published_revision_with_deep_extract(tmp_path)
    (job / 'extract.json').unlink()
    (job / 'extract.live.json').unlink()
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes

    # 任务带来新的 ready deep → 照写
    th = compute_transcript_hash(_TR_TEXT)
    new_deep = _deep_packet(job.name, th)
    new_deep['claims'][0]['text'] = '更新后的第一条深度提炼观点文本足够长'
    _write_json(job / 'extract.json', new_deep)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    written = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert written['claims'][0]['text'] == '更新后的第一条深度提炼观点文本足够长'
    assert written['status'] == 'ready'
    assert (cur / 'point-listen.json').is_file()


def _legacy_published(tmp_path: Path) -> tuple[Path, Path, dict, dict]:
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c22-legacy'
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job, freq=440, seconds=4)
    _write_json(job / 'state.json', {'title': '旧集导读刷新测试'})
    audio_sha = sha256_file(mp3)
    tr_data = {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.5},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 2.0, 't_end': 3.5},
        ],
    }
    _write_json(job / 'transcript_zh.json', tr_data)
    th = compute_transcript_hash(_TR_TEXT)
    pkt = _deep_packet(job.name, th)
    _write_json(job / 'extract.json', pkt)
    _write_json(job / 'point-listen.json', {
        'schema_version': 1, 'work_id': job.name, 'packet_id': pkt['packet_id'],
        'transcript_hash': th, 'audio_sha256': audio_sha, 'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'viewpoint_text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
             't_start': 0.0, 't_end': 1.5, 'source_kind': 'claim', 'source_point_id': '1'},
            {'id': 'method-1', 'viewpoint_text': '实操方法一：按照第二段中文译稿执行步骤', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '1'},
        ],
    })
    publisher.publish_job(job, library)
    return library, job, pkt, tr_data


@pytest.mark.parametrize('kind', ['queued', 'failed', 'light'])
def test_c22_legacy_in_place_refresh_keeps_published_deep_extract_and_point_listen(tmp_path, kind):
    library, job, pkt, _ = _legacy_published(tmp_path)
    legacy = library / 'episodes' / job.name
    published_extract = (legacy / 'extract.json').read_bytes()
    pl_bytes = (legacy / 'point-listen.json').read_bytes()
    assert not (library / 'objects').exists()

    (job / 'point-listen.json').unlink()
    _write_json(job / 'extract.json', _downgraded(pkt, kind))
    publisher.publish_job(job, library)

    assert (legacy / 'extract.json').read_bytes() == published_extract
    assert (legacy / 'point-listen.json').read_bytes() == pl_bytes
    assert not (library / 'objects').exists()


def _rewrite_render_document(job: Path, *, zh1: str | None = None, freq: int | None = None) -> None:
    if freq is not None:
        _make_wav_and_mp3(job, freq=freq, seconds=2)
    doc = json.loads((job / 'document.json').read_text(encoding='utf-8'))
    if zh1 is not None:
        doc['segments'][0]['chinese'] = zh1
    _write_json(job / 'document.json', doc)
    identity = json.loads((job / 'render-identity.json').read_text(encoding='utf-8'))
    identity['document_sha256'] = fingerprint(doc)
    identity['audio_sha256'] = sha256_file(job / 'output.mp3')
    _write_json(job / 'render-identity.json', identity)


@pytest.mark.parametrize('change,reason', [('transcript', 'transcript_hash_changed'), ('audio', 'audio_changed')])
def test_c22_transcript_or_audio_change_still_marks_stale_and_strips_point_listen(tmp_path, change, reason):
    """译稿 / 音频变化 → stale + 点段剥离 的设计不变；任务带 queued 壳时也按同一设计标 stale。"""
    for job_extract in ('queued', 'absent'):
        case_dir = tmp_path / f'{change}-{job_extract}'
        case_dir.mkdir()
        library, job, _, _ = _published_revision_with_deep_extract(case_dir)
        if change == 'transcript':
            _rewrite_render_document(job, zh1='修改后的第一段译稿内容足够长')
        else:
            _rewrite_render_document(job, freq=880)
        if job_extract == 'queued':
            th = compute_transcript_hash(_TR_TEXT)
            _write_json(job / 'extract.json', _downgraded(_deep_packet(job.name, th), 'queued'))
            _write_json(job / 'extract.live.json', _downgraded(_deep_packet(job.name, th, packet_id='pkt-live'), 'queued'))
        else:
            (job / 'extract.json').unlink()
            (job / 'extract.live.json').unlink()
        publisher.publish_job(job, library)
        cur = _current_revision_dir(library, job.name)
        extract = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
        assert extract['status'] == 'stale', job_extract
        assert extract['stale_reason'] == reason, job_extract
        assert not (cur / 'point-listen.json').exists(), job_extract


@pytest.mark.parametrize('status', ['ready', 'stale'])
def test_c23_revision_republish_keeps_published_deep_when_job_extract_empty(tmp_path, status):
    """第二十三关：任务 ready/stale deep 但 0 可见观点，不得顶掉库里可展示深度；点段保留。"""
    library, job, published, pl_bytes = _published_revision_with_deep_extract(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    for name, pid in (('extract.json', 'pkt-deep-1'), ('extract.live.json', 'pkt-live')):
        empty = _deep_packet(job.name, th, packet_id=pid)
        empty['status'] = status
        empty['claims'] = []
        empty['methods'] = []
        empty['entities'] = []
        empty['quotes'] = []
        empty['open_questions'] = []
        _write_json(job / name, empty)

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c23_legacy_in_place_refresh_keeps_published_deep_when_job_extract_empty(tmp_path):
    library, job, pkt, _ = _legacy_published(tmp_path)
    legacy = library / 'episodes' / job.name
    published_extract = (legacy / 'extract.json').read_bytes()
    pl_bytes = (legacy / 'point-listen.json').read_bytes()

    (job / 'point-listen.json').unlink()
    empty = json.loads(json.dumps(pkt))
    empty['claims'] = []
    empty['methods'] = []
    empty['entities'] = []
    empty['quotes'] = []
    empty['open_questions'] = []
    _write_json(job / 'extract.json', empty)
    publisher.publish_job(job, library)

    assert (legacy / 'extract.json').read_bytes() == published_extract
    assert (legacy / 'point-listen.json').read_bytes() == pl_bytes


def test_c23_revision_republish_still_writes_ready_deep_with_equal_or_more_visible_points(tmp_path):
    """对照：等量 / 更多可见观点的 ready deep 仍照写（第二十七关只挡更薄）。"""
    library, job, published, pl_bytes = _published_revision_with_deep_extract(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    equal = _deep_packet(job.name, th)
    equal['claims'][0]['text'] = '刷新后的深度提炼观点文本足够长'
    _write_json(job / 'extract.json', equal)
    # Keep live extract aligned so PL binding still finds a ready deep packet.
    live = _deep_packet(job.name, th, packet_id='pkt-live')
    live['claims'][0]['text'] = '刷新后的深度提炼观点文本足够长'
    _write_json(job / 'extract.live.json', live)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    written = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert written['claims'][0]['text'].startswith('刷新后的')
    assert len(written['methods']) == 1
    assert written['status'] == 'ready'
    assert (cur / 'extract.json').read_bytes() != published['extract.json']
    assert (cur / 'point-listen.json').is_file()


def test_c24_revision_republish_keeps_ready_deep_when_job_extract_stale_with_points(tmp_path):
    """第二十四关：任务 stale deep（仍有观点）不得顶掉库里 ready；点段保留。"""
    library, job, published, pl_bytes = _published_revision_with_deep_extract(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    for name, pid in (('extract.json', 'pkt-deep-1'), ('extract.live.json', 'pkt-live')):
        stale = _deep_packet(job.name, th, packet_id=pid)
        stale['status'] = 'stale'
        stale['stale_reason'] = 'transcript_hash_changed'
        _write_json(job / name, stale)

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw
    assert json.loads((cur / 'extract.json').read_text(encoding='utf-8'))['status'] == 'ready'
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c24_legacy_in_place_refresh_keeps_ready_deep_when_job_extract_stale_with_points(tmp_path):
    library, job, pkt, _ = _legacy_published(tmp_path)
    legacy = library / 'episodes' / job.name
    published_extract = (legacy / 'extract.json').read_bytes()
    pl_bytes = (legacy / 'point-listen.json').read_bytes()

    (job / 'point-listen.json').unlink()
    stale = json.loads(json.dumps(pkt))
    stale['status'] = 'stale'
    stale['stale_reason'] = 'transcript_hash_changed'
    _write_json(job / 'extract.json', stale)
    publisher.publish_job(job, library)

    assert (legacy / 'extract.json').read_bytes() == published_extract
    assert json.loads((legacy / 'extract.json').read_text(encoding='utf-8'))['status'] == 'ready'
    assert (legacy / 'point-listen.json').read_bytes() == pl_bytes


def test_c24_helper_ready_vs_stale_with_points_is_downgrade():
    from studio_sidecars import extract_packet_downgrades_showable_deep
    th = compute_transcript_hash(_TR_TEXT)
    ready = _deep_packet('ep-h', th)
    stale = json.loads(json.dumps(ready))
    stale['status'] = 'stale'
    assert extract_packet_downgrades_showable_deep(ready, stale) is True
    assert extract_packet_downgrades_showable_deep(ready, ready) is False


# ---------------------------------------------------------------------------
# 第二十五关：再发布不得用合格但更薄的点段顶掉库里更全的点段。
# ---------------------------------------------------------------------------


def _rich_deep_packet(work_id: str, th_hash: str, *, packet_id: str = 'pkt-deep-1', methods: int = 4) -> dict:
    pkt = _deep_packet(work_id, th_hash, packet_id=packet_id)
    pkt['methods'] = [
        {
            'id': str(i),
            'title': f'实操方法{i}',
            'steps': [f'按照第二段中文译稿执行步骤{i}'],
            'span': '第二段中文译稿内容足够长',
            'status': 'candidate',
            'point_type': 'method_craft',
        }
        for i in range(1, methods + 1)
    ]
    return pkt


def _thin_point_listen(pl: dict, keep: int = 2) -> dict:
    out = json.loads(json.dumps(pl))
    out['viewpoints'] = out['viewpoints'][:keep]
    return out


def _published_revision_with_rich_point_listen(tmp_path: Path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c25'
    _make_render_job(job)
    th = compute_transcript_hash(_TR_TEXT)
    _write_json(job / 'extract.json', _rich_deep_packet(job.name, th, methods=4))
    _write_json(job / 'extract.live.json', _rich_deep_packet(job.name, th, packet_id='pkt-live', methods=4))
    first = publisher.publish_job(job, library)
    first_dir = Path(first['episode_dir'])
    pl = json.loads((first_dir / 'point-listen.json').read_text(encoding='utf-8'))
    assert len(pl['viewpoints']) >= 4
    return library, job, first_dir, pl


def test_c25_revision_republish_keeps_richer_point_listen_when_job_pl_thinner(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    extract_bytes = (first_dir / 'extract.json').read_bytes()
    _write_json(job / 'extract.json', json.loads(extract_bytes))
    _write_json(job / 'extract.live.json', json.loads((first_dir / 'extract.live.json').read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', _thin_point_listen(pl, keep=2))

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    assert len(json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))['viewpoints']) == len(pl['viewpoints'])
    assert (cur / 'extract.json').read_bytes() == extract_bytes


def test_c25_revision_republish_keeps_richer_pl_when_job_omits_extract(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    (job / 'extract.json').unlink()
    (job / 'extract.live.json').unlink()
    _write_json(job / 'point-listen.json', _thin_point_listen(pl, keep=2))

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c25_revision_republish_writes_equal_count_point_listen(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    same = json.loads(json.dumps(pl))
    same['viewpoints'][0]['viewpoint_text'] = '第一条深度提炼观点文本足够长（微调）'
    _write_json(job / 'extract.json', json.loads((first_dir / 'extract.json').read_text(encoding='utf-8')))
    _write_json(job / 'extract.live.json', json.loads((first_dir / 'extract.live.json').read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', same)

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert len(after['viewpoints']) == len(pl['viewpoints'])
    assert after['viewpoints'][0]['viewpoint_text'].endswith('（微调）')


def test_c25_legacy_in_place_refresh_keeps_richer_point_listen(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c25-legacy'
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job, freq=440, seconds=4)
    _write_json(job / 'state.json', {'title': '旧集点段变薄测试'})
    audio_sha = sha256_file(mp3)
    tr_data = {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.5},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 2.0, 't_end': 3.5},
        ],
    }
    _write_json(job / 'transcript_zh.json', tr_data)
    th = compute_transcript_hash(_TR_TEXT)
    pkt = _rich_deep_packet(job.name, th, methods=3)
    _write_json(job / 'extract.json', pkt)
    rich_pl = {
        'schema_version': 1, 'work_id': job.name, 'packet_id': pkt['packet_id'],
        'transcript_hash': th, 'audio_sha256': audio_sha, 'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'viewpoint_text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
             't_start': 0.0, 't_end': 1.5, 'source_kind': 'claim', 'source_point_id': '1'},
            {'id': 'method-1', 'viewpoint_text': '实操方法1：按照第二段中文译稿执行步骤1', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '1'},
            {'id': 'method-2', 'viewpoint_text': '实操方法2：按照第二段中文译稿执行步骤2', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '2'},
            {'id': 'method-3', 'viewpoint_text': '实操方法3：按照第二段中文译稿执行步骤3', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '3'},
        ],
    }
    _write_json(job / 'point-listen.json', rich_pl)
    publisher.publish_job(job, library)
    legacy = library / 'episodes' / job.name
    pl_bytes = (legacy / 'point-listen.json').read_bytes()
    assert len(json.loads(pl_bytes)['viewpoints']) == 4

    _write_json(job / 'point-listen.json', _thin_point_listen(rich_pl, keep=2))
    publisher.publish_job(job, library)
    assert (legacy / 'point-listen.json').read_bytes() == pl_bytes


def test_c25_helper_thinner_qualified_count_is_downgrade():
    from studio_sidecars import point_listen_thins_published
    th = compute_transcript_hash(_TR_TEXT)
    pkt = _rich_deep_packet('ep-h', th, methods=3)
    rich = {
        'schema_version': 1, 'work_id': 'ep-h', 'packet_id': pkt['packet_id'],
        'transcript_hash': th, 'audio_sha256': 'a' * 64, 'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'viewpoint_text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
             't_start': 0.0, 't_end': 1.5, 'source_kind': 'claim', 'source_point_id': '1'},
            {'id': 'method-1', 'viewpoint_text': '实操方法1：按照第二段中文译稿执行步骤1', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '1'},
            {'id': 'method-2', 'viewpoint_text': '实操方法2：按照第二段中文译稿执行步骤2', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '2'},
        ],
    }
    thin = _thin_point_listen(rich, keep=2)
    assert point_listen_thins_published(
        rich, thin, episode_id='ep-h', extract_packets=[pkt], duration_sec=4.0,
    ) is True
    assert point_listen_thins_published(
        rich, rich, episode_id='ep-h', extract_packets=[pkt], duration_sec=4.0,
    ) is False


# ---------------------------------------------------------------------------
# 第三十二关：等量合格点段时，更短 viewpoint_text 不得顶掉库里更长文案。
# ---------------------------------------------------------------------------


def _shorten_point_listen_texts(pl: dict, *, keep_prefix: int = 10) -> dict:
    out = json.loads(json.dumps(pl))
    for row in out.get('viewpoints') or []:
        vt = row.get('viewpoint_text') if isinstance(row, dict) else None
        if not isinstance(vt, str):
            continue
        trimmed = vt.strip()
        if len(trimmed) > keep_prefix + 2:
            row['viewpoint_text'] = trimmed[:keep_prefix] + '够长'
        elif len(trimmed) < 8:
            row['viewpoint_text'] = '观点文本够长了'
    return out


def test_c32_revision_republish_keeps_longer_pl_text_when_equal_count(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    len0 = sum(len((v.get('viewpoint_text') or '').strip()) for v in pl['viewpoints'])
    shorter = _shorten_point_listen_texts(pl)
    len1 = sum(len((v.get('viewpoint_text') or '').strip()) for v in shorter['viewpoints'])
    assert len(shorter['viewpoints']) == len(pl['viewpoints'])
    assert len1 < len0
    _write_json(job / 'extract.json', json.loads((first_dir / 'extract.json').read_text(encoding='utf-8')))
    _write_json(job / 'extract.live.json', json.loads((first_dir / 'extract.live.json').read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', shorter)

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c32_revision_republish_writes_longer_or_equal_pl_text(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    richer = json.loads(json.dumps(pl))
    richer['viewpoints'][0]['viewpoint_text'] = (pl['viewpoints'][0]['viewpoint_text'] + '，补充一句更长说明')
    _write_json(job / 'extract.json', json.loads((first_dir / 'extract.json').read_text(encoding='utf-8')))
    _write_json(job / 'extract.live.json', json.loads((first_dir / 'extract.live.json').read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', richer)

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert after['viewpoints'][0]['viewpoint_text'].endswith('补充一句更长说明')


def test_c32_helper_equal_count_shorter_text_is_downgrade():
    from studio_sidecars import point_listen_thins_published
    th = compute_transcript_hash(_TR_TEXT)
    pkt = _rich_deep_packet('ep-h32', th, methods=3)
    rich = {
        'schema_version': 1, 'work_id': 'ep-h32', 'packet_id': pkt['packet_id'],
        'transcript_hash': th, 'audio_sha256': 'a' * 64, 'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'viewpoint_text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
             't_start': 0.0, 't_end': 1.5, 'source_kind': 'claim', 'source_point_id': '1'},
            {'id': 'method-1', 'viewpoint_text': '实操方法1：按照第二段中文译稿执行步骤1', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '1'},
            {'id': 'method-2', 'viewpoint_text': '实操方法2：按照第二段中文译稿执行步骤2', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '2'},
        ],
    }
    shorter = _shorten_point_listen_texts(rich)
    assert point_listen_thins_published(
        rich, shorter, episode_id='ep-h32', extract_packets=[pkt], duration_sec=4.0,
    ) is True
    longer = json.loads(json.dumps(rich))
    longer['viewpoints'][0]['viewpoint_text'] += '，再补一句'
    assert point_listen_thins_published(
        rich, longer, episode_id='ep-h32', extract_packets=[pkt], duration_sec=4.0,
    ) is False
    assert point_listen_thins_published(
        rich, rich, episode_id='ep-h32', extract_packets=[pkt], duration_sec=4.0,
    ) is False

# ---------------------------------------------------------------------------
# 第二十七关：再发布不得用更薄但仍可展示的深度导读顶掉更全导读。
# ---------------------------------------------------------------------------


def test_c27_revision_republish_keeps_richer_extract_when_job_methods_thinner(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    extract_bytes = (first_dir / 'extract.json').read_bytes()
    live_bytes = (first_dir / 'extract.live.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    th = compute_transcript_hash(_TR_TEXT)
    thin = _rich_deep_packet(job.name, th, methods=1)
    _write_json(job / 'extract.json', thin)
    _write_json(job / 'extract.live.json', _rich_deep_packet(job.name, th, packet_id='pkt-live', methods=1))
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'extract.json').read_bytes() == extract_bytes
    assert (cur / 'extract.live.json').read_bytes() == live_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert len(after.get('methods') or []) == 4


def test_c27_revision_republish_keeps_richer_extract_when_job_only_open_questions(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    extract_bytes = (first_dir / 'extract.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    th = compute_transcript_hash(_TR_TEXT)
    only_oq = {
        'packet_id': 'pkt-oq', 'work_id': job.name, 'schema_id': 'general', 'mode': 'deep',
        'status': 'ready', 'created_at': '2026-11-26T00:00:00+00:00', 'transcript_hash': th,
        'claims': [], 'methods': [], 'entities': [], 'quotes': [],
        'open_questions': [{
            'id': '1', 'text': '仅剩一条开放问题仍算可展示', 'span': '第一段中文译稿内容足够长',
            'status': 'candidate',
        }],
        'actions': [],
    }
    _write_json(job / 'extract.json', only_oq)
    _write_json(job / 'extract.live.json', {**only_oq, 'packet_id': 'pkt-oq-live'})
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'extract.json').read_bytes() == extract_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert len(after.get('claims') or []) == 1
    assert len(after.get('methods') or []) == 4


def test_c27_revision_republish_writes_richer_extract(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    richer = _rich_deep_packet(job.name, th, methods=6)
    richer['claims'] = [
        {'id': '1', 'text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
         'status': 'confirmed', 'point_type': 'claim_core'},
        {'id': '2', 'text': '第二条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
         'status': 'confirmed', 'point_type': 'claim_core'},
    ]
    _write_json(job / 'extract.json', richer)
    _write_json(job / 'extract.live.json', {**richer, 'packet_id': 'pkt-live'})
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert len(after.get('methods') or []) == 6
    assert len(after.get('claims') or []) == 2


def test_c27_legacy_in_place_refresh_keeps_richer_extract(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c27-legacy'
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job, freq=440, seconds=4)
    _write_json(job / 'state.json', {'title': '旧集导读变薄测试'})
    audio_sha = sha256_file(mp3)
    tr_data = {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.5},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 2.0, 't_end': 3.5},
        ],
    }
    _write_json(job / 'transcript_zh.json', tr_data)
    th = compute_transcript_hash(_TR_TEXT)
    pkt = _rich_deep_packet(job.name, th, methods=3)
    _write_json(job / 'extract.json', pkt)
    rich_pl = {
        'schema_version': 1, 'work_id': job.name, 'packet_id': pkt['packet_id'],
        'transcript_hash': th, 'audio_sha256': audio_sha, 'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'viewpoint_text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
             't_start': 0.0, 't_end': 1.5, 'source_kind': 'claim', 'source_point_id': '1'},
            {'id': 'method-1', 'viewpoint_text': '实操方法1：按照第二段中文译稿执行步骤1', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '1'},
            {'id': 'method-2', 'viewpoint_text': '实操方法2：按照第二段中文译稿执行步骤2', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '2'},
            {'id': 'method-3', 'viewpoint_text': '实操方法3：按照第二段中文译稿执行步骤3', 'span': '第二段中文译稿内容足够长',
             't_start': 2.0, 't_end': 3.5, 'source_kind': 'method', 'source_point_id': '3'},
        ],
    }
    _write_json(job / 'point-listen.json', rich_pl)
    publisher.publish_job(job, library)
    legacy = library / 'episodes' / job.name
    extract_bytes = (legacy / 'extract.json').read_bytes()
    assert len(json.loads(extract_bytes)['methods']) == 3

    _write_json(job / 'extract.json', _rich_deep_packet(job.name, th, methods=1))
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()
    publisher.publish_job(job, library)
    assert (legacy / 'extract.json').read_bytes() == extract_bytes


def test_c27_helper_thinner_visible_count_is_downgrade():
    from studio_sidecars import extract_packet_downgrades_showable_deep
    th = compute_transcript_hash(_TR_TEXT)
    rich = _rich_deep_packet('ep-h', th, methods=4)
    thin = _rich_deep_packet('ep-h', th, methods=1)
    only_oq = {
        'packet_id': 'pkt-oq', 'work_id': 'ep-h', 'schema_id': 'general', 'mode': 'deep',
        'status': 'ready', 'created_at': '2026-11-26T00:00:00+00:00', 'transcript_hash': th,
        'claims': [], 'methods': [], 'entities': [], 'quotes': [],
        'open_questions': [{'id': '1', 'text': '仅剩开放问题', 'span': '第一段中文译稿内容足够长', 'status': 'candidate'}],
        'actions': [],
    }
    assert extract_packet_downgrades_showable_deep(rich, thin) is True
    assert extract_packet_downgrades_showable_deep(rich, only_oq) is True
    assert extract_packet_downgrades_showable_deep(rich, rich) is False
    richer = _rich_deep_packet('ep-h', th, methods=6)
    assert extract_packet_downgrades_showable_deep(rich, richer) is False


# ---------------------------------------------------------------------------
# 第三十关：再发布不得用等量但更短导读正文顶掉更长导读。
# ---------------------------------------------------------------------------


def _with_claim_text(packet: dict, text: str) -> dict:
    out = json.loads(json.dumps(packet))
    claims = out.get('claims') or []
    if not claims:
        out['claims'] = [{
            'id': '1',
            'text': text,
            'span': '第一段中文译稿内容足够长',
            'status': 'confirmed',
            'point_type': 'claim_core',
        }]
    else:
        claims[0] = {**claims[0], 'text': text}
        out['claims'] = claims
    return out


def test_c30_revision_republish_keeps_longer_extract_text_when_points_equal(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    extract_bytes = (first_dir / 'extract.json').read_bytes()
    live_bytes = (first_dir / 'extract.live.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    before = json.loads(extract_bytes)
    long_text = before['claims'][0]['text']
    th = compute_transcript_hash(_TR_TEXT)
    short = _with_claim_text(_rich_deep_packet(job.name, th, methods=4), '肌酸有用')
    _write_json(job / 'extract.json', short)
    _write_json(job / 'extract.live.json', _with_claim_text(
        _rich_deep_packet(job.name, th, packet_id='pkt-live', methods=4), '肌酸有用',
    ))
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'extract.json').read_bytes() == extract_bytes
    assert (cur / 'extract.live.json').read_bytes() == live_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert after['claims'][0]['text'] == long_text
    assert after['claims'][0]['text'] != '肌酸有用'


def test_c30_revision_republish_writes_longer_extract_text(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    th = compute_transcript_hash(_TR_TEXT)
    longer = '这是一条比原先更完整的深度提炼观点，补充了肌酸剂量与认知表现的细节说明'
    richer = _with_claim_text(_rich_deep_packet(job.name, th, methods=4), longer)
    _write_json(job / 'extract.json', richer)
    _write_json(job / 'extract.live.json', _with_claim_text(
        _rich_deep_packet(job.name, th, packet_id='pkt-live', methods=4), longer,
    ))
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert after['claims'][0]['text'] == longer


def test_c30_revision_republish_equal_text_refresh_writes(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    before = json.loads((first_dir / 'extract.json').read_text(encoding='utf-8'))
    th = compute_transcript_hash(_TR_TEXT)
    same = _with_claim_text(_rich_deep_packet(job.name, th, methods=4), before['claims'][0]['text'])
    _write_json(job / 'extract.json', same)
    _write_json(job / 'extract.live.json', _with_claim_text(
        _rich_deep_packet(job.name, th, packet_id='pkt-live', methods=4), before['claims'][0]['text'],
    ))
    if (job / 'point-listen.json').exists():
        (job / 'point-listen.json').unlink()

    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert after['claims'][0]['text'] == before['claims'][0]['text']
    assert len(after.get('methods') or []) == 4


def test_c30_helper_shorter_visible_text_is_downgrade():
    from studio_sidecars import (
        _extract_visible_point_count,
        _extract_visible_text_len,
        extract_packet_downgrades_showable_deep,
    )
    th = compute_transcript_hash(_TR_TEXT)
    rich = _with_claim_text(
        _rich_deep_packet('ep-h', th, methods=2),
        '这是一条非常完整的深度提炼观点，详细说明肌酸如何影响认知表现与训练恢复',
    )
    thin_text = _with_claim_text(_rich_deep_packet('ep-h', th, methods=2), '肌酸有用')
    assert _extract_visible_point_count(rich) == _extract_visible_point_count(thin_text)
    assert _extract_visible_text_len(thin_text) < _extract_visible_text_len(rich)
    assert extract_packet_downgrades_showable_deep(rich, thin_text) is True
    assert extract_packet_downgrades_showable_deep(rich, rich) is False
    longer = _with_claim_text(
        _rich_deep_packet('ep-h', th, methods=2),
        '这是一条非常完整的深度提炼观点，详细说明肌酸如何影响认知表现与训练恢复，并补充剂量建议',
    )
    assert extract_packet_downgrades_showable_deep(rich, longer) is False
    # 第二十七关邻居：条数更薄仍为降级。
    thinner_count = _rich_deep_packet('ep-h', th, methods=1)
    assert extract_packet_downgrades_showable_deep(rich, thinner_count) is True


# ---------------------------------------------------------------------------
# 第三十三关：同音频再发布时，任务译稿显示行完全没有中文，不得顶掉库里中文译稿。
# ---------------------------------------------------------------------------


def _rewrite_job_transcript_zh(job: Path, new_zh) -> None:
    if (job / 'transcript_zh.json').is_file():
        tr = json.loads((job / 'transcript_zh.json').read_text(encoding='utf-8'))
        for i, seg in enumerate(tr['segments']):
            seg['zh'] = new_zh(i, seg['zh'])
        _write_json(job / 'transcript_zh.json', tr)
    doc = json.loads((job / 'document.json').read_text(encoding='utf-8'))
    j = 0
    for seg in doc['segments']:
        if seg.get('is_ad'):
            continue
        seg['chinese'] = new_zh(j, seg['chinese'])
        j += 1
    _write_json(job / 'document.json', doc)
    ri = json.loads((job / 'render-identity.json').read_text(encoding='utf-8'))
    ri['document_sha256'] = fingerprint(doc)
    _write_json(job / 'render-identity.json', ri)
    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)


def _zh_lines(folder: Path) -> list[str]:
    tr = json.loads((folder / 'transcript_zh.json').read_text(encoding='utf-8'))
    return [seg.get('zh') for seg in tr['segments']]


def test_c33_revision_republish_keeps_chinese_transcript_when_job_all_english(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    tr_bytes = (first_dir / 'transcript_zh.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    extract_status = json.loads((first_dir / 'extract.json').read_text(encoding='utf-8'))['status']
    assert extract_status == 'ready'

    _rewrite_job_transcript_zh(job, lambda i, z: 'English only sentence here long')
    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    assert json.loads((cur / 'extract.json').read_text(encoding='utf-8'))['status'] == 'ready'


def test_c33_revision_republish_allows_chinese_retranslation(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    _rewrite_job_transcript_zh(job, lambda i, z: z + '，重新翻译补充')
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert all(line.endswith('，重新翻译补充') for line in _zh_lines(cur))


def test_c33_helper_chinese_to_all_english_is_loss():
    from studio_sidecars import transcript_loses_published_chinese
    zh = validate_transcript_zh(json.dumps({'segments': [{'id': 'a', 'zh': '中文译稿内容'}]}).encode())
    en = validate_transcript_zh(json.dumps({'segments': [{'id': 'a', 'zh': 'English only'}]}).encode())
    mixed = validate_transcript_zh(json.dumps({'segments': [
        {'id': 'a', 'zh': '中文译稿内容'}, {'id': 'b', 'zh': 'English only'}]}).encode())
    assert transcript_loses_published_chinese(zh, en) is True
    assert transcript_loses_published_chinese(zh, zh) is False
    assert transcript_loses_published_chinese(en, zh) is False
    # 一行中文 + 多一行英文：中文行数未下降 → 不拦；中文行数下降见第三十八关
    assert transcript_loses_published_chinese(zh, mixed) is False
    assert transcript_loses_published_chinese(None, en) is False


# ---------------------------------------------------------------------------
# 第三十四关：同音频再发布时，任务导读丢掉库里的一句话导读（summary_line 缺失 / 空白），
# 或库里中文 summary_line 被纯英文顶掉 → 只把库里的 summary_line 补回，其余字段照写。
# ---------------------------------------------------------------------------

_C34_SUMMARY = '一句话导读：肌酸对认知和力量的作用'


def _c34_published_with_summary(tmp_path: Path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c34'
    _make_render_job(job)
    th = compute_transcript_hash(_TR_TEXT)
    for name, pid in (('extract.json', 'pkt-deep-1'), ('extract.live.json', 'pkt-live')):
        pkt = _rich_deep_packet(job.name, th, packet_id=pid, methods=4)
        pkt['summary_line'] = _C34_SUMMARY
        _write_json(job / name, pkt)
    first = publisher.publish_job(job, library)
    first_dir = Path(first['episode_dir'])
    assert json.loads((first_dir / 'extract.json').read_text(encoding='utf-8'))['summary_line'] == _C34_SUMMARY
    return library, job, first_dir


def _c34_job_extract_from_library(job: Path, published_dir: Path, mutate) -> None:
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((published_dir / name).read_text(encoding='utf-8'))
        mutate(pkt)
        _write_json(job / name, pkt)
    (job / 'point-listen.json').unlink(missing_ok=True)


def _c34_summaries(folder: Path) -> dict:
    return {
        name: json.loads((folder / name).read_text(encoding='utf-8')).get('summary_line')
        for name in ('extract.json', 'extract.live.json')
    }


def test_c34_revision_republish_restores_dropped_summary_line(tmp_path):
    library, job, first_dir = _c34_published_with_summary(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()

    def drop(pkt):
        pkt.pop('summary_line', None)

    _c34_job_extract_from_library(job, first_dir, drop)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert _c34_summaries(cur) == {'extract.json': _C34_SUMMARY, 'extract.live.json': _C34_SUMMARY}
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    for name in ('extract.json', 'extract.live.json'):
        assert json.loads((cur / name).read_text(encoding='utf-8'))['status'] == 'ready'


def test_c34_revision_republish_restores_blank_summary_line(tmp_path):
    library, job, first_dir = _c34_published_with_summary(tmp_path)

    def blank(pkt):
        pkt['summary_line'] = '   '

    _c34_job_extract_from_library(job, first_dir, blank)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert _c34_summaries(cur) == {'extract.json': _C34_SUMMARY, 'extract.live.json': _C34_SUMMARY}


def test_c34_revision_republish_restores_chinese_summary_line_over_english(tmp_path):
    library, job, first_dir = _c34_published_with_summary(tmp_path)

    def english(pkt):
        pkt['summary_line'] = 'One-line guide about creatine'

    _c34_job_extract_from_library(job, first_dir, english)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert _c34_summaries(cur) == {'extract.json': _C34_SUMMARY, 'extract.live.json': _C34_SUMMARY}


def test_c34_revision_republish_keeps_other_extract_updates_when_restoring_summary(tmp_path):
    library, job, first_dir = _c34_published_with_summary(tmp_path)

    def drop_and_add(pkt):
        pkt.pop('summary_line', None)
        pkt['claims'].append({
            'id': 'c34-new', 'text': '新增的第二条深度观点文本足够长', 'span': '第二段中文译稿内容足够长',
            'status': 'confirmed', 'point_type': 'claim_core',
        })

    _c34_job_extract_from_library(job, first_dir, drop_and_add)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    pkt = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert pkt['summary_line'] == _C34_SUMMARY
    assert 'c34-new' in [c.get('id') for c in pkt['claims']]


def test_c34_revision_republish_allows_new_chinese_summary_line(tmp_path):
    library, job, first_dir = _c34_published_with_summary(tmp_path)

    def new_zh(pkt):
        pkt['summary_line'] = '一句话导读：新的中文概括'

    _c34_job_extract_from_library(job, first_dir, new_zh)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert _c34_summaries(cur) == {
        'extract.json': '一句话导读：新的中文概括', 'extract.live.json': '一句话导读：新的中文概括',
    }


def test_c34_helper_summary_line_loss_rules():
    from studio_sidecars import extract_loses_published_summary_line
    zh = {'summary_line': '一句话导读：中文概括'}
    assert extract_loses_published_summary_line(zh, {}) is True
    assert extract_loses_published_summary_line(zh, {'summary_line': '  '}) is True
    assert extract_loses_published_summary_line(zh, {'summary_line': 'English only'}) is True
    assert extract_loses_published_summary_line(zh, {'summary_line': '另一句中文概括'}) is False
    assert extract_loses_published_summary_line({}, {'summary_line': 'English only'}) is False
    assert extract_loses_published_summary_line({'summary_line': 'English published'}, {}) is True
    assert extract_loses_published_summary_line(None, zh) is False


# ---------------------------------------------------------------------------
# 第三十五关：同音频再发布时，任务 point-listen.json 可见点段 viewpoint_text 整份纯英文，
# 不得顶掉库里中文点段文案。
# ---------------------------------------------------------------------------

_C35_EN = 'English viewpoint text long enough to keep length comparable'


def _c35_english_pl(pl: dict) -> dict:
    out = json.loads(json.dumps(pl))
    for row in out['viewpoints']:
        row['viewpoint_text'] = _C35_EN
    return out


def _c35_pl_texts(folder: Path) -> list[str]:
    pl = json.loads((folder / 'point-listen.json').read_text(encoding='utf-8'))
    return [row.get('viewpoint_text') for row in pl['viewpoints']]


def _c35_copy_extracts_to_job(job: Path, published_dir: Path) -> None:
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((published_dir / name).read_text(encoding='utf-8')))


def test_c35_revision_republish_keeps_chinese_point_listen_when_job_all_english(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    _c35_copy_extracts_to_job(job, first_dir)
    _write_json(job / 'point-listen.json', _c35_english_pl(pl))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c35_revision_republish_keeps_chinese_point_listen_when_job_more_rows_all_english(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    incoming = _c35_english_pl(pl)
    extra = json.loads(json.dumps(incoming['viewpoints'][0]))
    extra['id'] = extra['id'] + '-extra'
    incoming['viewpoints'].append(extra)
    _c35_copy_extracts_to_job(job, first_dir)
    _write_json(job / 'point-listen.json', incoming)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c35_revision_republish_restores_texts_when_packet_id_changes(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    zh_texts = [row.get('viewpoint_text') for row in pl['viewpoints']]
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((first_dir / name).read_text(encoding='utf-8'))
        pkt['packet_id'] = pkt['packet_id'] + '-new'
        _write_json(job / name, pkt)
    incoming = _c35_english_pl(pl)
    incoming['packet_id'] = incoming['packet_id'] + '-new'
    _write_json(job / 'point-listen.json', incoming)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    staged = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert staged['packet_id'] == incoming['packet_id']
    assert [row.get('viewpoint_text') for row in staged['viewpoints']] == zh_texts


def test_c35_revision_republish_allows_partial_english_point_listen(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    incoming = json.loads(json.dumps(pl))
    incoming['viewpoints'][0]['viewpoint_text'] = _C35_EN
    _c35_copy_extracts_to_job(job, first_dir)
    _write_json(job / 'point-listen.json', incoming)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert _c35_pl_texts(cur)[0] == _C35_EN


def test_c35_revision_republish_allows_new_chinese_point_listen_text(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    incoming = json.loads(json.dumps(pl))
    for row in incoming['viewpoints']:
        row['viewpoint_text'] = row['viewpoint_text'] + '（新译）'
    _c35_copy_extracts_to_job(job, first_dir)
    _write_json(job / 'point-listen.json', incoming)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert all(text.endswith('（新译）') for text in _c35_pl_texts(cur))


def test_c35_helper_point_listen_chinese_loss_rules():
    from studio_sidecars import point_listen_loses_published_chinese, restore_published_point_listen_chinese

    def idx(texts, **extra):
        doc = {'packet_id': 'p', 'transcript_hash': 'h', 'viewpoints': [
            {'id': f'r{i}', 'viewpoint_text': t} for i, t in enumerate(texts)]}
        doc.update(extra)
        return doc

    zh = idx(['中文点段文案一足够长', '中文点段文案二足够长'])
    en = idx(['English point one text', 'English point two text'])
    mixed = idx(['English point one text', '中文点段文案二足够长'])
    assert point_listen_loses_published_chinese(zh, en) is True
    assert point_listen_loses_published_chinese(zh, mixed) is False
    assert point_listen_loses_published_chinese(zh, zh) is False
    assert point_listen_loses_published_chinese(en, zh) is False
    assert point_listen_loses_published_chinese(None, en) is False
    hidden = idx(['中文点段文案一足够长'])
    hidden['viewpoints'][0]['index_include'] = False
    assert point_listen_loses_published_chinese(hidden, en) is False

    dump = lambda d: (json.dumps(d, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    assert restore_published_point_listen_chinese(dump(en), dump(zh)) == dump(zh)
    en_new_pid = idx(['English point one text', 'English point two text'], packet_id='p2')
    restored = json.loads(restore_published_point_listen_chinese(dump(en_new_pid), dump(zh)))
    assert restored['packet_id'] == 'p2'
    assert [r['viewpoint_text'] for r in restored['viewpoints']] == ['中文点段文案一足够长', '中文点段文案二足够长']
    assert restore_published_point_listen_chinese(dump(mixed), dump(zh)) is None


# ---------------------------------------------------------------------------
# 第三十七关：同音频再发布换导读编号且任务不带点段 → 保留库里点段并改绑，不失败、不剥掉。
# ---------------------------------------------------------------------------


def test_c37_revision_republish_rebinds_point_listen_when_extract_pid_changes_job_no_pl(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    zh_texts = [row.get('viewpoint_text') for row in pl['viewpoints']]
    old_pid = pl['packet_id']
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((first_dir / name).read_text(encoding='utf-8'))
        pkt['packet_id'] = pkt['packet_id'] + '-new'
        _write_json(job / name, pkt)
    (job / 'point-listen.json').unlink(missing_ok=True)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    staged = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert staged['packet_id'] != old_pid
    assert staged['packet_id'].endswith('-new')
    assert [row.get('viewpoint_text') for row in staged['viewpoints']] == zh_texts


def test_c37_helper_rebind_point_listen_to_ready_deep():
    from studio_sidecars import normalize_transcript_hash, rebind_point_listen_to_ready_deep
    th = normalize_transcript_hash('a' * 64)
    other = normalize_transcript_hash('b' * 64)
    index = {'packet_id': 'old-pid', 'transcript_hash': th, 'viewpoints': [{'id': '1', 'viewpoint_text': '中文'}]}
    ready = [{'packet_id': 'new-pid', 'status': 'ready', 'mode': 'deep', 'transcript_hash': th}]
    out = rebind_point_listen_to_ready_deep(index, ready_deep_packets=ready, staged_transcript_hash=th)
    assert out is not None
    assert out['packet_id'] == 'new-pid'
    assert out['viewpoints'][0]['viewpoint_text'] == '中文'
    # already aligned
    assert rebind_point_listen_to_ready_deep(
        {**index, 'packet_id': 'new-pid'}, ready_deep_packets=ready, staged_transcript_hash=th,
    ) is None
    # hash mismatch
    assert rebind_point_listen_to_ready_deep(
        index, ready_deep_packets=ready, staged_transcript_hash=other,
    ) is None


# ---------------------------------------------------------------------------
# 第三十八关：同音频再发布时，含中文显示行数量下降且纯英文行上升 → 保留库里译稿。
# ---------------------------------------------------------------------------


def test_c38_helper_partial_english_line_count_drop_is_loss():
    from studio_sidecars import transcript_loses_published_chinese
    zh2 = validate_transcript_zh(json.dumps({'segments': [
        {'id': 'a', 'zh': '第一段中文译稿'}, {'id': 'b', 'zh': '第二段中文译稿'},
    ]}).encode())
    # 一行变英文：中文行下降且纯英文行上升 → 拦
    partial = validate_transcript_zh(json.dumps({'segments': [
        {'id': 'a', 'zh': '第一段中文译稿'}, {'id': 'b', 'zh': 'English only line'},
    ]}).encode())
    assert transcript_loses_published_chinese(zh2, partial) is True
    # 合句精简：中文行变少但没有新增纯英文行 → 不拦
    merged = validate_transcript_zh(json.dumps({'segments': [
        {'id': 'a', 'zh': '第一段中文译稿和第二段合在一起'},
    ]}).encode())
    assert transcript_loses_published_chinese(zh2, merged) is False
    # 整份英文：仍拦（三十三）
    en = validate_transcript_zh(json.dumps({'segments': [
        {'id': 'a', 'zh': 'English only'}, {'id': 'b', 'zh': 'More English'},
    ]}).encode())
    assert transcript_loses_published_chinese(zh2, en) is True


def test_c38_revision_republish_keeps_chinese_when_some_lines_turn_english(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    tr_bytes = (first_dir / 'transcript_zh.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    # 把一半显示行换成英文（含中文行数下降 + 纯英文行上升）
    def _half_en(i, z):
        return z if i % 2 == 0 else 'English replacement line that has no chinese'
    _rewrite_job_transcript_zh(job, _half_en)
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((first_dir / name).read_text(encoding='utf-8')))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


# ---------------------------------------------------------------------------
# 第三十九关：库里无点段时，再发布纯英文点段不得写入（extract 仍有中文正文）。
# 第四十关：无中文点段主路径时，再发布不得把 extract 正文整份换成纯英文。
# ---------------------------------------------------------------------------

_C39_EN_VP = 'English viewpoint text long enough for the point listen row'


def _c39_remove_library_point_listen(library: Path, ep_id: str) -> Path:
    """Move the episode to a new CAS object that truly has no point-listen.json."""
    import shutil
    import tempfile

    cur = _current_revision_dir(library, ep_id)
    listing = library / 'library.json'
    data = json.loads(listing.read_text(encoding='utf-8'))
    row = next(r for r in data['episodes'] if r.get('id') == ep_id)
    old_rev = row['media_revision']
    with tempfile.TemporaryDirectory(prefix='.c39-nopl-', dir=library) as tmp:
        stage = Path(tmp)
        for entry in cur.iterdir():
            if entry.name == 'point-listen.json':
                continue
            shutil.copy2(entry, stage / entry.name)
        files = {entry.name: original_pending.file_digest(entry) for entry in sorted(stage.iterdir())}
        new_sha = original_pending.digest(original_pending.json_bytes(files))
        final = library / 'objects' / new_sha
        if final.exists():
            raise AssertionError(f'unexpected existing object {new_sha}')
        stage.rename(final)
        # tempfile cleanup must not remove renamed dir: recreate empty tmp
        stage.mkdir()
    row['media_revision'] = {
        **old_rev,
        'sha256': new_sha,
        'path': f'objects/{new_sha}',
        'previous_path': old_rev.get('path') or '',
        'files': files,
    }
    _write_json(listing, data)
    assert not (final / 'point-listen.json').exists()
    return final


def _c39_english_pl_from_extract(job: Path, extract_dir: Path) -> dict:
    pkt = json.loads((extract_dir / 'extract.json').read_text(encoding='utf-8'))
    audio_sha = sha256_file(extract_dir / 'output.mp3')
    return {
        'schema_version': 1,
        'work_id': job.name,
        'packet_id': pkt['packet_id'],
        'transcript_hash': pkt['transcript_hash'],
        'audio_sha256': audio_sha,
        'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {
                'id': 'claim-1',
                'viewpoint_text': _C39_EN_VP,
                'span': '第一段中文译稿内容足够长',
                't_start': 0.0,
                't_end': 1.0,
                'source_kind': 'claim',
                'source_point_id': '1',
            },
            {
                'id': 'method-1',
                'viewpoint_text': _C39_EN_VP + ' method',
                'span': '第二段中文译稿内容足够长',
                't_start': 1.0,
                't_end': 2.0,
                'source_kind': 'method',
                'source_point_id': '1',
            },
        ],
    }


def _c40_english_extract_body(pkt: dict) -> dict:
    out = json.loads(json.dumps(pkt))
    for claim in out.get('claims') or []:
        if isinstance(claim, dict):
            claim['text'] = 'English claim text about the topic that is long enough to be comparable'
    for method in out.get('methods') or []:
        if isinstance(method, dict):
            method['title'] = 'English method title long enough to compare'
            method['steps'] = ['English step content that is long enough to compare here']
    for question in out.get('open_questions') or []:
        if isinstance(question, dict):
            question['text'] = 'English open question text long enough to compare'
    return out


def _c40_body_texts(folder: Path, name: str = 'extract.json') -> list[str]:
    pkt = json.loads((folder / name).read_text(encoding='utf-8'))
    texts: list[str] = []
    for claim in pkt.get('claims') or []:
        if isinstance(claim, dict) and isinstance(claim.get('text'), str):
            texts.append(claim['text'])
    for method in pkt.get('methods') or []:
        if not isinstance(method, dict):
            continue
        if isinstance(method.get('title'), str):
            texts.append(method['title'])
        for step in method.get('steps') or []:
            if isinstance(step, str):
                texts.append(step)
    for question in pkt.get('open_questions') or []:
        if isinstance(question, dict) and isinstance(question.get('text'), str):
            texts.append(question['text'])
    return texts


def test_c39_revision_republish_skips_english_point_listen_when_library_has_none(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, job.name)
    zh_claims = json.loads((cur0 / 'extract.json').read_text(encoding='utf-8'))['claims'][0]['text']
    assert any('\u4e00' <= ch <= '\u9fff' for ch in zh_claims)

    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((cur0 / name).read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', _c39_english_pl_from_extract(job, cur0))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    if (cur / 'point-listen.json').is_file():
        texts = [
            row.get('viewpoint_text')
            for row in json.loads((cur / 'point-listen.json').read_text(encoding='utf-8')).get('viewpoints') or []
            if isinstance(row, dict)
        ]
        assert any('\u4e00' <= ch <= '\u9fff' for text in texts for ch in (text or ''))
        assert all(_C39_EN_VP not in (text or '') for text in texts)
    else:
        # 无点段 → App 回退读中文 extract
        assert any('\u4e00' <= ch <= '\u9fff' for ch in zh_claims)


def test_c39_revision_republish_writes_chinese_point_listen_when_library_has_none(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, job.name)
    incoming = json.loads(json.dumps(pl))
    incoming['viewpoints'][0]['viewpoint_text'] = incoming['viewpoints'][0]['viewpoint_text'] + '（新）'
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((cur0 / name).read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', incoming)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    staged = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert staged['viewpoints'][0]['viewpoint_text'].endswith('（新）')


def test_c39_helper_skip_english_point_listen_rules():
    from studio_sidecars import should_skip_english_point_listen_when_absent

    en_pl = {
        'viewpoints': [
            {'id': '1', 'viewpoint_text': 'English only viewpoint text'},
            {'id': '2', 'viewpoint_text': 'Another english viewpoint'},
        ]
    }
    zh_pl = {'viewpoints': [{'id': '1', 'viewpoint_text': '中文点段文案足够长'}]}
    zh_extract = {
        'mode': 'deep',
        'status': 'ready',
        'claims': [{'id': '1', 'text': '中文观点正文足够长', 'status': 'confirmed'}],
        'methods': [],
        'open_questions': [],
    }
    en_extract = {
        'mode': 'deep',
        'status': 'ready',
        'claims': [{'id': '1', 'text': 'English claim only', 'status': 'confirmed'}],
        'methods': [],
        'open_questions': [],
    }
    assert should_skip_english_point_listen_when_absent(
        en_pl, published_pl_present=False, published_extract_packets=[zh_extract],
    ) is True
    assert should_skip_english_point_listen_when_absent(
        zh_pl, published_pl_present=False, published_extract_packets=[zh_extract],
    ) is False
    assert should_skip_english_point_listen_when_absent(
        en_pl, published_pl_present=True, published_extract_packets=[zh_extract],
    ) is False
    assert should_skip_english_point_listen_when_absent(
        en_pl, published_pl_present=False, published_extract_packets=[en_extract],
    ) is False


def test_c40_revision_republish_restores_chinese_extract_body_when_no_point_listen(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, job.name)
    zh_body = _c40_body_texts(cur0)
    assert any('一' <= ch <= '鿿' for text in zh_body for ch in text)

    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((cur0 / name).read_text(encoding='utf-8'))
        _write_json(job / name, _c40_english_extract_body(pkt))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    after = _c40_body_texts(cur)
    assert any('一' <= ch <= '鿿' for text in after for ch in text)
    assert 'English claim text about the topic that is long enough to be comparable' not in after


def test_c40_revision_republish_allows_english_extract_when_chinese_point_listen_exists(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((first_dir / name).read_text(encoding='utf-8'))
        _write_json(job / name, _c40_english_extract_body(pkt))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    after = _c40_body_texts(cur)
    assert 'English claim text about the topic that is long enough to be comparable' in after


def test_c40_helper_extract_body_chinese_loss_rules():
    from studio_sidecars import (
        extract_loses_published_body_chinese,
        restore_published_extract_body_chinese,
        published_has_chinese_point_listen,
    )

    zh = {
        'packet_id': 'p',
        'claims': [{'id': '1', 'text': '中文观点正文足够长', 'status': 'confirmed'}],
        'methods': [{'id': '1', 'title': '中文方法标题', 'steps': ['中文步骤足够长'], 'status': 'candidate'}],
        'open_questions': [{'id': '1', 'text': '中文开放问题', 'status': 'candidate'}],
    }
    en = {
        'packet_id': 'p2',
        'claims': [{'id': '1', 'text': 'English claim text', 'status': 'confirmed'}],
        'methods': [{'id': '1', 'title': 'English method', 'steps': ['English step'], 'status': 'candidate'}],
        'open_questions': [{'id': '1', 'text': 'English question', 'status': 'candidate'}],
    }
    mixed = json.loads(json.dumps(en))
    mixed['claims'][0]['text'] = '仍有中文的观点'
    assert extract_loses_published_body_chinese(zh, en) is True
    assert extract_loses_published_body_chinese(zh, mixed) is False
    assert extract_loses_published_body_chinese(zh, zh) is False
    assert extract_loses_published_body_chinese(en, zh) is False

    dump = lambda d: (json.dumps(d, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    restored = json.loads(restore_published_extract_body_chinese(dump(en), dump(zh)))
    assert restored['packet_id'] == 'p2'
    assert restored['claims'][0]['text'] == '中文观点正文足够长'
    assert restored['methods'][0]['title'] == '中文方法标题'
    assert restored['methods'][0]['steps'] == ['中文步骤足够长']
    assert restored['open_questions'][0]['text'] == '中文开放问题'
    assert restore_published_extract_body_chinese(dump(mixed), dump(zh)) is None

    assert published_has_chinese_point_listen(
        {'viewpoints': [{'id': '1', 'viewpoint_text': '中文点段'}]}
    ) is True
    assert published_has_chinese_point_listen(
        {'viewpoints': [{'id': '1', 'viewpoint_text': 'English only'}]}
    ) is False
    assert published_has_chinese_point_listen(None) is False


# ---------------------------------------------------------------------------
# 第四十一关：同音频再发布，任务译稿显示行全部来自库里已有显示行、却少了库里某条显示行
# （整句被删 / 被复制句顶替）→ 保留库里译稿字节；点段、导读状态随之保留。
# ---------------------------------------------------------------------------


def _c41_job_transcript_from(first_dir: Path, job: Path, mutate) -> None:
    tr = json.loads((first_dir / 'transcript_zh.json').read_text(encoding='utf-8'))
    mutate(tr)
    tr['text'] = '\n'.join((seg.get('zh') or '') for seg in tr['segments'])
    _write_json(job / 'transcript_zh.json', tr)
    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)


def _c41_drop_last(tr: dict) -> None:
    tr['segments'] = tr['segments'][:-1]


def _c41_duplicate_first_over_last(tr: dict) -> None:
    tr['segments'][-1]['zh'] = tr['segments'][0]['zh']


def test_c41_revision_republish_keeps_transcript_when_job_drops_a_line(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    tr_bytes = (first_dir / 'transcript_zh.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    extract_before = json.loads((first_dir / 'extract.json').read_text(encoding='utf-8'))
    assert len(json.loads(tr_bytes)['segments']) >= 2
    _c41_job_transcript_from(first_dir, job, _c41_drop_last)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    assert json.loads((cur / 'extract.json').read_text(encoding='utf-8'))['status'] == extract_before['status']


def test_c41_revision_republish_keeps_transcript_when_line_replaced_by_duplicate(tmp_path):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    tr_bytes = (first_dir / 'transcript_zh.json').read_bytes()
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    _c41_job_transcript_from(first_dir, job, _c41_duplicate_first_over_last)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_bytes
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c41_revision_republish_allows_chinese_retranslation_with_new_lines(tmp_path):
    """任务带来库里没有的新中文显示行（重译）→ 照写；译稿变化按设计标 stale / 剥点段。"""
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)

    def _retranslate(tr: dict) -> None:
        tr['segments'][-1]['zh'] = '最后一段换了一种中文说法内容'

    _c41_job_transcript_from(first_dir, job, _retranslate)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert _zh_lines(cur)[-1] == '最后一段换了一种中文说法内容'


def test_c41_helper_dropped_display_lines_rules():
    from studio_sidecars import transcript_drops_published_lines

    def summary(*texts):
        return validate_transcript_zh(json.dumps({'segments': [
            {'id': str(i), 'zh': text} for i, text in enumerate(texts)
        ]}).encode())

    pub = summary('第一段中文译稿', '第二段中文译稿', '第三段中文译稿')
    assert transcript_drops_published_lines(pub, summary('第一段中文译稿', '第三段中文译稿')) is True
    assert transcript_drops_published_lines(pub, summary('第一段中文译稿', '第一段中文译稿', '第三段中文译稿')) is True
    # 顺序调换但句子都在 → 不拦
    assert transcript_drops_published_lines(pub, summary('第三段中文译稿', '第二段中文译稿', '第一段中文译稿')) is False
    # 新的中文译文 → 不拦
    assert transcript_drops_published_lines(pub, summary('第一段中文译稿', '第二段另一种中文译法')) is False
    # 合句 → 不拦
    assert transcript_drops_published_lines(pub, summary('第一段中文译稿和第二段中文译稿合在一起')) is False
    # 完全相同 → 不拦
    assert transcript_drops_published_lines(pub, pub) is False
    assert transcript_drops_published_lines(None, pub) is False


# ---------------------------------------------------------------------------
# 第四十二关：同音频再发布，任务点段可见 viewpoint_text 全部来自库里已有可见点段文案、
# 却少了库里某条可见点段文案（整条被删 / 被另一条的复制顶替；含导读换编号导致第二十五关
# 按合格条数比较失效的情形）→ 保留库里点段；保留的点段若绑旧导读编号则只改绑 packet_id。
# ---------------------------------------------------------------------------


def _c42_job_point_listen(first_dir: Path, job: Path, mutate, *, renumber: bool = False) -> dict:
    pl = json.loads((first_dir / 'point-listen.json').read_text(encoding='utf-8'))
    mutate(pl)
    for name in ('extract.json', 'extract.live.json'):
        (job / name).unlink(missing_ok=True)
        pkt = json.loads((first_dir / name).read_text(encoding='utf-8'))
        if renumber:
            pkt['packet_id'] = 'pkt-c42-new' if name == 'extract.json' else 'pkt-c42-new-live'
        _write_json(job / name, pkt)
    if renumber:
        pl['packet_id'] = 'pkt-c42-new'
    _write_json(job / 'point-listen.json', pl)
    return pl


def _c42_duplicate_first_over_last(pl: dict) -> None:
    pl['viewpoints'][-1]['viewpoint_text'] = pl['viewpoints'][0]['viewpoint_text']


def _c42_drop_last(pl: dict) -> None:
    pl['viewpoints'] = pl['viewpoints'][:-1]


def _c42_texts(folder: Path) -> list[str]:
    pl = json.loads((folder / 'point-listen.json').read_text(encoding='utf-8'))
    return [row.get('viewpoint_text') for row in pl['viewpoints'] if row.get('index_include') is not False]


def test_c42_revision_republish_keeps_point_listen_when_row_replaced_by_duplicate(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    before = _c42_texts(first_dir)
    assert len(set(before)) == len(before)
    _c42_job_point_listen(first_dir, job, _c42_duplicate_first_over_last)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes
    assert before[-1] in _c42_texts(cur)


def test_c42_revision_republish_keeps_and_rebinds_point_listen_when_extract_renumbered(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    before = _c42_texts(first_dir)
    _c42_job_point_listen(first_dir, job, _c42_duplicate_first_over_last, renumber=True)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert _c42_texts(cur) == before
    assert after['packet_id'] == 'pkt-c42-new'


def test_c42_revision_republish_keeps_point_listen_when_row_dropped_and_extract_renumbered(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    before = _c42_texts(first_dir)
    _c42_job_point_listen(first_dir, job, _c42_drop_last, renumber=True)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert _c42_texts(cur) == before


def test_c42_revision_republish_allows_new_chinese_point_listen_text(tmp_path):
    """任务点段带来库里没有的新中文文案（改写）→ 照写。"""
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)

    def _rewrite(index: dict) -> None:
        index['viewpoints'][-1]['viewpoint_text'] = '最后一条换了一种更完整的中文说法内容足够长了'

    _c42_job_point_listen(first_dir, job, _rewrite)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert _c42_texts(cur)[-1] == '最后一条换了一种更完整的中文说法内容足够长了'


def test_c42_helper_point_listen_dropped_rows_rules():
    from studio_sidecars import point_listen_drops_published_rows

    def index(*texts, excluded=()):
        return {'viewpoints': [
            {'id': str(i), 'viewpoint_text': text, 'index_include': i not in excluded}
            for i, text in enumerate(texts)
        ]}

    pub = index('中文点段一足够长', '中文点段二足够长', '中文点段三足够长')
    assert point_listen_drops_published_rows(pub, index('中文点段一足够长', '中文点段二足够长')) is True
    assert point_listen_drops_published_rows(
        pub, index('中文点段一足够长', '中文点段二足够长', '中文点段一足够长')) is True
    # 任务把库里一条标为不进索引 → 该条对用户不再可见 → 视为丢
    assert point_listen_drops_published_rows(
        pub, index('中文点段一足够长', '中文点段二足够长', '中文点段三足够长', excluded=(2,))) is True
    # 顺序调换 → 不拦
    assert point_listen_drops_published_rows(
        pub, index('中文点段三足够长', '中文点段二足够长', '中文点段一足够长')) is False
    # 新的中文文案 → 不拦
    assert point_listen_drops_published_rows(pub, index('中文点段一足够长', '另一条新的中文点段')) is False
    assert point_listen_drops_published_rows(pub, pub) is False
    assert point_listen_drops_published_rows(None, pub) is False


# ---------------------------------------------------------------------------
# 第四十四关：同音频再发布带来的 point-listen.json / transcript_zh.json 会被 App 严格 Codable
# 解码失败（如点段 index_include 为字符串 "false" / 0、output_version 为数字、隐藏条目字段类型不符、
# 译稿顶层 text 非字符串），而库里那份 App 能读 → 保留库里那份。发布仍成功。
# ---------------------------------------------------------------------------


def _c44_job_copy_sidecars(first_dir: Path, job: Path) -> None:
    for name in ('extract.json', 'extract.live.json', 'point-listen.json', 'transcript_zh.json'):
        (job / name).unlink(missing_ok=True)
        if (first_dir / name).is_file():
            (job / name).write_bytes((first_dir / name).read_bytes())


def _c44_pl_bytes(folder: Path, mutate) -> bytes:
    pl = json.loads((folder / 'point-listen.json').read_text(encoding='utf-8'))
    mutate(pl)
    return (json.dumps(pl, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


def _c44_ii_str_false(pl: dict) -> None:
    pl['viewpoints'][-1]['index_include'] = 'false'


def _c44_ii_zero(pl: dict) -> None:
    pl['viewpoints'][-1]['index_include'] = 0


def _c44_output_version_num(pl: dict) -> None:
    pl['output_version'] = 1


def _c44_hidden_row_bad_span(pl: dict) -> None:
    extra = json.loads(json.dumps(pl['viewpoints'][-1]))
    extra['id'] = 'hidden-c44'
    extra['index_include'] = False
    extra['span'] = 3
    pl['viewpoints'].append(extra)


@pytest.mark.parametrize('mutate', [
    _c44_ii_str_false, _c44_ii_zero, _c44_output_version_num, _c44_hidden_row_bad_span,
])
def test_c44_revision_republish_keeps_point_listen_when_incoming_undecodable_by_app(tmp_path, mutate):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    pl_bytes = (first_dir / 'point-listen.json').read_bytes()
    _c44_job_copy_sidecars(first_dir, job)
    (job / 'point-listen.json').write_bytes(_c44_pl_bytes(first_dir, mutate))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == pl_bytes


def test_c44_revision_republish_allows_null_or_missing_index_include(tmp_path):
    """index_include 为 null / 缺失：App decodeIfPresent → nil，照常列出 → 照写，不拦。"""
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    _c44_job_copy_sidecars(first_dir, job)
    incoming = _c44_pl_bytes(first_dir, lambda p: p['viewpoints'][-1].__setitem__('index_include', None))
    (job / 'point-listen.json').write_bytes(incoming)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    after = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert after['viewpoints'][-1]['index_include'] is None


def _c44_transcript_text_num(folder: Path) -> bytes:
    tr = json.loads((folder / 'transcript_zh.json').read_text(encoding='utf-8'))
    tr['text'] = 5
    return (json.dumps(tr, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


def test_c44_revision_republish_keeps_transcript_when_incoming_undecodable_by_app(tmp_path):
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    tr_bytes = (first_dir / 'transcript_zh.json').read_bytes()
    _c44_job_copy_sidecars(first_dir, job)
    (job / 'transcript_zh.json').write_bytes(_c44_transcript_text_num(first_dir))

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_bytes


def test_c44_helper_app_decodable_rules():
    from studio_sidecars import (
        point_listen_app_decodable,
        point_listen_incoming_undecodable_by_app,
        transcript_app_decodable,
    )

    base = {
        'work_id': 'w', 'packet_id': 'p', 'transcript_hash': '47c6d0a618ac7bb5',
        'audio_sha256': 'a' * 64, 'timeline': 'output.mp3.seconds',
    }
    row = {'id': 'r1', 'viewpoint_text': '中文点段文案足够长', 't_start': 0.0, 't_end': 1.0,
           'span': '中文', 'index_include': True, 'source_kind': 'claim', 'source_point_id': '1'}

    def pl(**row_changes):
        r = dict(row)
        for k, v in row_changes.items():
            if v == '__del__':
                r.pop(k, None)
            else:
                r[k] = v
        return {**base, 'viewpoints': [r]}

    assert point_listen_app_decodable(pl()) is True
    assert point_listen_app_decodable(pl(index_include=None)) is True
    assert point_listen_app_decodable(pl(index_include='__del__')) is True
    assert point_listen_app_decodable(pl(index_include=False)) is True
    assert point_listen_app_decodable(pl(index_include='false')) is False
    assert point_listen_app_decodable(pl(index_include=0)) is False
    assert point_listen_app_decodable(pl(t_start=True)) is False
    assert point_listen_app_decodable(pl(t_start=float('inf'))) is False
    assert point_listen_app_decodable(pl(viewpoint_text='中文\ud800')) is False
    assert point_listen_app_decodable({**base, 'output_version': 1, 'viewpoints': [row]}) is False
    assert point_listen_app_decodable({**base, 'output_version': None, 'viewpoints': [row]}) is True
    assert point_listen_app_decodable({**base, 'unknown_extra': 1e400, 'viewpoints': [row]}) is True
    assert point_listen_app_decodable({**base}) is False
    assert point_listen_app_decodable(pl(id='__del__')) is False

    assert point_listen_incoming_undecodable_by_app(pl(), pl(index_include='false')) is True
    assert point_listen_incoming_undecodable_by_app(pl(), pl()) is False
    # 库里那份本身也读不出 → 保留无意义
    assert point_listen_incoming_undecodable_by_app(pl(index_include=0), pl(index_include='false')) is False

    assert transcript_app_decodable({'segments': [{'zh': '中文'}], 'text': '中文'}) is True
    assert transcript_app_decodable({'segments': [{'zh': '中文', 'id': [1]}], 'text': '中文'}) is True
    assert transcript_app_decodable({'segments': [{'zh': 7, 'text': 'English'}]}) is True
    assert transcript_app_decodable({'segments': [{'zh': '中文'}], 'text': 5}) is False
    assert transcript_app_decodable({'segments': [{'zh': '中文'}], 'text': 'a\ud800b'}) is False
    assert transcript_app_decodable({'segments': 'x', 'text': '中文'}) is False
    assert transcript_app_decodable({'segments': ['x'], 'text': '中文'}) is False


# ---------------------------------------------------------------------------
# 第四十五关：库里 point-listen 含中文但 App 严格 Codable 读不出（如 index_include "false"），
# 再发布带来整份纯英文的 extract 正文 → 第四十关不得把这份读不出的点段当作「中文点段主路径」；
# 恢复库里中文导读正文（App 导读页 index 为 nil，退回读 extract）。再发布仍成功。
# ---------------------------------------------------------------------------


def _c45_rewrite_library_point_listen(library: Path, ep_id: str, mutate) -> Path:
    """Move the episode to a new CAS object whose point-listen.json is mutated."""
    import shutil
    import tempfile

    cur = _current_revision_dir(library, ep_id)
    listing = library / 'library.json'
    data = json.loads(listing.read_text(encoding='utf-8'))
    row = next(r for r in data['episodes'] if r.get('id') == ep_id)
    old_rev = row['media_revision']
    with tempfile.TemporaryDirectory(prefix='.c45-badpl-', dir=library) as tmp:
        stage = Path(tmp)
        for entry in cur.iterdir():
            if entry.name == 'point-listen.json':
                pl = json.loads(entry.read_text(encoding='utf-8'))
                mutate(pl)
                (stage / entry.name).write_text(json.dumps(pl, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
            else:
                shutil.copy2(entry, stage / entry.name)
        files = {entry.name: original_pending.file_digest(entry) for entry in sorted(stage.iterdir())}
        new_sha = original_pending.digest(original_pending.json_bytes(files))
        final = library / 'objects' / new_sha
        if final.exists():
            raise AssertionError(f'unexpected existing object {new_sha}')
        stage.rename(final)
        stage.mkdir()
    row['media_revision'] = {
        **old_rev,
        'sha256': new_sha,
        'path': f'objects/{new_sha}',
        'previous_path': old_rev.get('path') or '',
        'files': files,
    }
    listing.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    return _current_revision_dir(library, ep_id)


def _c45_ii_str_false(pl: dict) -> None:
    pl['viewpoints'][-1]['index_include'] = 'false'


@pytest.mark.parametrize('job_carries_pl', [False, True])
def test_c45_revision_republish_restores_chinese_extract_when_library_point_listen_undecodable(tmp_path, job_carries_pl):
    library, job, first_dir, _pl = _published_revision_with_rich_point_listen(tmp_path)
    cur0 = _c45_rewrite_library_point_listen(library, job.name, _c45_ii_str_false)
    zh_body = _c40_body_texts(cur0)
    assert any('\u4e00' <= ch <= '\u9fff' for text in zh_body for ch in text)
    bad_pl_bytes = (cur0 / 'point-listen.json').read_bytes()

    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((cur0 / name).read_text(encoding='utf-8'))
        _write_json(job / name, _c40_english_extract_body(pkt))
    if job_carries_pl:
        (job / 'point-listen.json').write_bytes(bad_pl_bytes)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    after = _c40_body_texts(cur)
    assert 'English claim text about the topic that is long enough to be comparable' not in after
    assert any('\u4e00' <= ch <= '\u9fff' for text in after for ch in text)


def test_c45_helper_app_readable_chinese_main_path_rules():
    from studio_sidecars import _point_listen_is_app_readable_chinese_main_path

    base = {
        'work_id': 'ep',
        'packet_id': 'pkt',
        'transcript_hash': '0123456789abcdef',
        'audio_sha256': 'a' * 64,
        'timeline': 'output.mp3.seconds',
    }
    row = {'id': 'p1', 'viewpoint_text': '中文点段文案足够长', 'span': '句子', 't_start': 0.0, 't_end': 1.0}
    assert _point_listen_is_app_readable_chinese_main_path({**base, 'viewpoints': [row]}) is True
    assert _point_listen_is_app_readable_chinese_main_path(
        {**base, 'viewpoints': [{**row, 'index_include': 'false'}]}
    ) is False
    assert _point_listen_is_app_readable_chinese_main_path(
        {**base, 'output_version': 1, 'viewpoints': [row]}
    ) is False
    assert _point_listen_is_app_readable_chinese_main_path(
        {**base, 'viewpoints': [{**row, 'viewpoint_text': 'English only viewpoint'}]}
    ) is False
    assert _point_listen_is_app_readable_chinese_main_path(None) is False


# ---------------------------------------------------------------------------
# 第四十七关：库里无点段时，再发布带来 App 读不出的点段不得写入（侧车中毒会挡后续自动生成）。
# 发布仍成功；同一次或随后不带点段的干净再发布应能自动生成 App 可读的中文点段。
# 不改第四十四关：库里已有可读点段时仍保留库份。
# ---------------------------------------------------------------------------


def test_c47_helper_skip_undecodable_point_listen_when_absent_rules():
    from studio_sidecars import should_skip_undecodable_point_listen_when_absent

    base = {
        'work_id': 'ep',
        'packet_id': 'pkt',
        'transcript_hash': '0123456789abcdef',
        'audio_sha256': 'a' * 64,
        'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {
                'id': 'p1',
                'viewpoint_text': '中文点段文案足够长',
                'span': '句子',
                't_start': 0.0,
                't_end': 1.0,
            }
        ],
    }
    bad = json.loads(json.dumps(base))
    bad['viewpoints'][0]['index_include'] = 'false'
    assert should_skip_undecodable_point_listen_when_absent(bad, published_pl_present=False) is True
    assert should_skip_undecodable_point_listen_when_absent(base, published_pl_present=False) is False
    assert should_skip_undecodable_point_listen_when_absent(bad, published_pl_present=True) is False
    assert should_skip_undecodable_point_listen_when_absent(None, published_pl_present=False) is False


def test_c47_revision_republish_skips_undecodable_point_listen_when_library_has_none(tmp_path):
    from studio_sidecars import point_listen_app_decodable

    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, job.name)
    assert not (cur0 / 'point-listen.json').exists()

    bad = json.loads(json.dumps(pl))
    bad['viewpoints'][-1]['index_include'] = 'false'
    assert point_listen_app_decodable(bad) is False

    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((cur0 / name).read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', bad)

    publisher.publish_job(job, library)

    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').is_file()
    after_pl = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert point_listen_app_decodable(after_pl) is True
    assert after_pl['viewpoints'][-1].get('index_include') != 'false'
    texts = [
        row.get('viewpoint_text')
        for row in after_pl.get('viewpoints') or []
        if isinstance(row, dict)
    ]
    assert any('\u4e00' <= ch <= '\u9fff' for text in texts for ch in (text or ''))

    # 随后不带点段的干净再发布：仍应保住/再生可读中文点段（不得再被坏侧车挡住）。
    for name in ('extract.json', 'extract.live.json', 'point-listen.json'):
        (job / name).unlink(missing_ok=True)
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((cur / name).read_text(encoding='utf-8')))
    publisher.publish_job(job, library)
    cur2 = _current_revision_dir(library, job.name)
    after2 = json.loads((cur2 / 'point-listen.json').read_text(encoding='utf-8'))
    assert point_listen_app_decodable(after2) is True


def test_c47_revision_republish_keeps_readable_library_point_listen_when_incoming_undecodable(tmp_path):
    """第四十四关回归：库里已有可读点段时，仍保留库份（不因四十七改写）。"""
    library, job, first_dir, pl = _published_revision_with_rich_point_listen(tmp_path)
    kept = (first_dir / 'point-listen.json').read_bytes()
    bad = json.loads(json.dumps(pl))
    bad['viewpoints'][-1]['index_include'] = 'false'
    for name in ('extract.json', 'extract.live.json'):
        _write_json(job / name, json.loads((first_dir / name).read_text(encoding='utf-8')))
    _write_json(job / 'point-listen.json', bad)
    publisher.publish_job(job, library)
    cur = _current_revision_dir(library, job.name)
    assert (cur / 'point-listen.json').read_bytes() == kept

