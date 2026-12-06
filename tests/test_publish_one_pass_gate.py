"""Regression tests for first-publish one-pass sidecar gate (draft section 4)."""
from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path

import pytest

TESTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(TESTS_DIR.parent / 'scripts'))
sys.path.insert(0, str(TESTS_DIR))

import studio_publish_icloud as publisher
from studio_sidecars import (
    build_point_listen_from_bound_segments,
    compute_transcript_hash,
    validate_point_listen,
    validate_transcript_zh,
)
from temporary_audio import sha256_file
from test_studio_publish_sidecars import (
    _deep_packet,
    _make_render_job,
    _make_wav_and_mp3,
    _write_json,
)

_DEFAULT_TR_TEXT = '第一段中文译稿内容足够长\n第二段中文译稿内容足够长'


@pytest.fixture(autouse=True)
def _stub_hooks(monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_snapshot_library_or_refuse', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_restore_library_snapshot', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_discard_library_snapshot', lambda *a, **k: None)
    monkeypatch.setattr('studio_artwork.attach_cover', lambda *a, **k: None)


def test_first_publish_blocks_transcript_only_without_extract_or_point_listen(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-gate-tr-only'
    _make_render_job(job)

    with pytest.raises(publisher.PublishError, match=r'导读.*一次做齐'):
        publisher.publish_job(job, library)
    assert not (library / 'library.json').exists()
    assert not (library / 'objects').exists()


def test_first_publish_blocks_light_only_extract(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-gate-light'
    _make_render_job(job)
    th64 = hashlib.sha256(_DEFAULT_TR_TEXT.encode('utf-8')).hexdigest()
    light_pkt = {**_deep_packet(job.name, th64, packet_id='pkt-light-1'), 'mode': 'light'}
    _write_json(job / 'extract.json', light_pkt)
    _write_json(job / 'extract.live.json', {**light_pkt, 'packet_id': 'pkt-light-live'})

    with pytest.raises(publisher.PublishError, match=r'导读.*一次做齐'):
        publisher.publish_job(job, library)
    assert not (library / 'library.json').exists()


def test_first_publish_blocks_wrong_transcript_hash_extract(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-gate-bad-hash'
    _, audio_sha = _make_render_job(job)
    wrong_pkt = _deep_packet(job.name, '1' * 16, packet_id='pkt-wrong-hash')
    _write_json(job / 'extract.json', wrong_pkt)

    with pytest.raises(publisher.PublishError, match=r'导读.*一次做齐'):
        publisher.publish_job(job, library)
    assert not (library / 'library.json').exists()
    assert not (library / 'objects').exists()

    # Even if job also ships a pre-built point-listen.json pointing to the wrong-hash packet, reject.
    tr_summary = validate_transcript_zh(
        json.dumps({
            'timeline': 'output.mp3.seconds',
            'audio_sha256': audio_sha,
            'segments': [
                {'id': 'seg-1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.0},
                {'id': 'seg-2', 'zh': '第二段中文译稿内容足够长', 't_start': 1.0, 't_end': 2.0},
            ],
        }).encode('utf-8'),
        expected_audio_sha256=audio_sha,
    )
    bad_pl = build_point_listen_from_bound_segments(
        episode_id=job.name,
        audio_sha256=audio_sha,
        duration_sec=2.0,
        transcript_summary=tr_summary,
        packet=wrong_pkt,
    )
    assert bad_pl is not None
    _write_json(job / 'point-listen.json', bad_pl)
    with pytest.raises(publisher.PublishError, match=r'提炼包|导读.*一次做齐'):
        publisher.publish_job(job, library)
    assert not (library / 'library.json').exists()


def test_first_publish_blocks_when_point_listen_unavailable(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-gate-no-pl'
    _make_render_job(job)
    th64 = hashlib.sha256(_DEFAULT_TR_TEXT.encode('utf-8')).hexdigest()
    pkt = _deep_packet(job.name, th64)
    pkt['claims'][0]['span'] = '译稿中不存在的第一段摘录文本'
    pkt['methods'][0]['span'] = '译稿中不存在的第二段摘录文本'
    _write_json(job / 'extract.json', pkt)

    with pytest.raises(publisher.PublishError, match=r'point-listen\.json.*一次做齐'):
        publisher.publish_job(job, library)
    assert not (library / 'library.json').exists()


def test_first_publish_does_not_mask_valid_live_extract_with_unaligned_slot(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-gate-no-mask'
    _make_render_job(job)
    th64 = hashlib.sha256(_DEFAULT_TR_TEXT.encode('utf-8')).hexdigest()
    _write_json(job / 'extract.json', _deep_packet(job.name, '1' * 16, packet_id='pkt-bad-hash'))
    _write_json(job / 'extract.live.json', _deep_packet(job.name, th64, packet_id='pkt-live-aligned'))

    res = publisher.publish_job(job, library)
    ep_dir = Path(res['episode_dir'])
    rev_files = res['media_revision']['files']
    assert 'extract.json' not in rev_files
    assert not (ep_dir / 'extract.json').exists()
    assert 'extract.live.json' in rev_files
    assert 'point-listen.json' in rev_files
    pl = json.loads((ep_dir / 'point-listen.json').read_text(encoding='utf-8'))
    assert pl['packet_id'] == 'pkt-live-aligned'

    # If neither slot is deep-ready & hash-aligned, reject without modifying library.json.
    before_bytes = (library / 'library.json').read_bytes()
    job_all_bad = tmp_path / 'jobs' / 'ep-gate-all-bad'
    _make_render_job(job_all_bad)
    stale_pkt = {**_deep_packet(job_all_bad.name, th64, packet_id='pkt-stale'), 'status': 'stale'}
    _write_json(job_all_bad / 'extract.json', _deep_packet(job_all_bad.name, '2' * 16, packet_id='pkt-bad-2'))
    _write_json(job_all_bad / 'extract.live.json', stale_pkt)
    with pytest.raises(publisher.PublishError, match=r'导读.*一次做齐'):
        publisher.publish_job(job_all_bad, library)
    assert (library / 'library.json').read_bytes() == before_bytes


def test_first_publish_blocks_orphan_dir_not_in_records_without_sidecars(tmp_path):
    library = tmp_path / 'library'
    library.mkdir(parents=True, exist_ok=True)
    other_row = {
        'id': 'other-ep',
        'title': '其他已入库节目',
        'created_at': '2026-11-20T00:00:00+00:00',
        'duration_sec': 2.0,
        'source_job_id': 'other-ep',
        'file': 'output.mp3',
    }
    _write_json(library / 'library.json', {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 1,
        'episodes': [other_row],
    })
    before_bytes = (library / 'library.json').read_bytes()

    ep_id = 'ep-orphan-dir'
    job = tmp_path / 'jobs' / ep_id
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job, freq=440, seconds=2)
    _write_json(job / 'state.json', {'title': '孤儿目录首发'})

    orphan_dir = library / 'episodes' / ep_id
    orphan_dir.mkdir(parents=True)
    (orphan_dir / 'output.mp3').write_bytes(mp3.read_bytes())
    _write_json(orphan_dir / 'transcript_zh.json', {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': sha256_file(mp3),
        'segments': [
            {'id': 's1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.0},
            {'id': 's2', 'zh': '第二段中文译稿内容足够长', 't_start': 1.0, 't_end': 2.0},
        ],
    })

    with pytest.raises(publisher.PublishError, match=r'导读.*一次做齐'):
        publisher.publish_job(job, library)
    assert (library / 'library.json').read_bytes() == before_bytes
    assert not (orphan_dir / 'extract.json').exists()
    assert not (orphan_dir / 'point-listen.json').exists()


def test_first_publish_succeeds_with_transcript_deep_extract_and_point_listen(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-gate-ok'
    _, audio_sha = _make_render_job(job)
    th64 = hashlib.sha256(_DEFAULT_TR_TEXT.encode('utf-8')).hexdigest()
    pkt = _deep_packet(job.name, th64)
    _write_json(job / 'extract.json', pkt)

    res = publisher.publish_job(job, library)
    ep_dir = Path(res['episode_dir'])
    rev_files = res['media_revision']['files']
    for name in ('transcript_zh.json', 'extract.json', 'point-listen.json'):
        assert name in rev_files
        assert (ep_dir / name).is_file()

    validate_point_listen(
        (ep_dir / 'point-listen.json').read_bytes(),
        episode_id=job.name,
        audio_sha256=audio_sha,
        duration_sec=res['duration_sec'],
        extract_packets=[pkt],
    )

    # Also allow deep ready extract delivered solely via extract.live.json.
    job_live = tmp_path / 'jobs' / 'ep-gate-live-ok'
    _make_render_job(job_live)
    _write_json(job_live / 'extract.live.json', _deep_packet(job_live.name, th64, packet_id='pkt-live-only'))
    res_live = publisher.publish_job(job_live, library)
    for name in ('transcript_zh.json', 'extract.live.json', 'point-listen.json'):
        assert name in res_live['media_revision']['files']


def test_existing_episode_republish_not_blocked_by_one_pass_gate(tmp_path):
    # Path A: legacy episode already in library/episodes/<id> with NO extract and NO point-listen.
    library = tmp_path / 'library'
    ep_id = 'ep-legacy-existing'
    job_legacy = tmp_path / 'jobs' / ep_id
    job_legacy.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job_legacy, freq=440, seconds=2)
    legacy_dir = library / 'episodes' / ep_id
    legacy_dir.mkdir(parents=True)
    (legacy_dir / 'output.mp3').write_bytes(mp3.read_bytes())
    _write_json(legacy_dir / 'transcript_zh.json', {'segments': [{'id': 's1', 'zh': '历史旧集已有中文译稿'}]})
    old_row = {
        'id': ep_id,
        'title': '旧集原标题',
        'created_at': '2026-11-20T00:00:00+00:00',
        'duration_sec': 2.0,
        'source_job_id': ep_id,
        'file': 'output.mp3',
    }
    _write_json(legacy_dir / 'episode.json', old_row)
    _write_json(library / 'library.json', {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 1,
        'episodes': [old_row],
    })

    _write_json(job_legacy / 'state.json', {'title': '旧集增量刷新标题'})
    refreshed = publisher.publish_job(job_legacy, library)
    assert refreshed['title'] == '旧集增量刷新标题'
    assert not (legacy_dir / 'extract.json').exists()
    assert not (legacy_dir / 'point-listen.json').exists()

    # Path B: already-published objects/<sha> episode republished with changed transcript (stale + strip).
    job_obj = tmp_path / 'jobs' / 'ep-obj-existing'
    _make_render_job(job_obj)
    th64 = compute_transcript_hash(_DEFAULT_TR_TEXT)
    _write_json(job_obj / 'extract.json', _deep_packet(job_obj.name, th64))
    publisher.publish_job(job_obj, library)

    (job_obj / 'extract.json').unlink()
    _make_render_job(job_obj, zh1='修改后的第一段中文译稿内容足够长')
    repub = publisher.publish_job(job_obj, library)
    repub_dir = Path(repub['episode_dir'])
    assert json.loads((repub_dir / 'extract.json').read_text(encoding='utf-8'))['status'] == 'stale'
    assert not (repub_dir / 'point-listen.json').exists()
