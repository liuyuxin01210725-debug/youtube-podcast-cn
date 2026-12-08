"""Targeted tests for incremental backfill, batch filtering, materialization, evidence checks, and restore."""
from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import shengjian_library_snapshot as lib_snap
import studio_backfill_sidecars as backfill
import studio_original_pending as original_pending
import studio_publish_icloud as publisher
from studio_recovery import fingerprint
from studio_sidecars import compute_transcript_hash


def _write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def _make_object_package(library: Path, ep_id: str, audio_bytes: bytes, *, doc: dict | None = None,
                         render_id: dict | None = None) -> tuple[str, dict]:
    stage = library / '.tmp-pkg'
    stage.mkdir(parents=True, exist_ok=True)
    (stage / 'output.mp3').write_bytes(audio_bytes)
    _write_json(stage / 'episode.json', {'id': ep_id, 'title': ep_id})
    _write_json(stage / 'document.json', doc if doc is not None else {})
    _write_json(stage / 'source-identity.json', {})
    _write_json(stage / 'render-identity.json', render_id if render_id is not None else {})
    files = {p.name: original_pending.file_digest(p) for p in sorted(stage.iterdir())}
    sha = original_pending.digest(original_pending.json_bytes(files))
    final = library / 'objects' / sha
    final.parent.mkdir(parents=True, exist_ok=True)
    stage.rename(final)
    return sha, {
        'sha256': sha,
        'path': f'objects/{sha}',
        'previous_path': '',
        'resume_policy': 'reset_unmapped',
        'files': files,
    }


def test_d3_order_preservation_cas_double_check_and_rollback(tmp_path, monkeypatch):
    library = tmp_path / 'library'
    library.mkdir()
    sha1, rev1 = _make_object_package(library, 'ep-a', b'audio-a')
    sha2, rev2 = _make_object_package(library, 'ep-b', b'audio-b')
    # Intentionally non-chronological order (like mostprise in live catalog)
    catalog = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 4,
        'episodes': [
            {'id': 'ep-a', 'title': 'A', 'created_at': '2026-11-19T00:00:00+00:00',
             'show': 'Show A', 'media_revision': rev1},
            {'id': original_pending.EPISODE_ID, 'title': 'Pending', 'created_at': '2026-11-23T00:00:00+00:00'},
            {'id': 'ep-b', 'title': 'B', 'created_at': '2026-11-21T00:00:00+00:00',
             'lens_ids': ['health'], 'media_revision': rev2},
        ],
    }
    listing = library / 'library.json'
    _write_json(listing, catalog)
    orig_bytes = listing.read_bytes()
    orig_sha = original_pending.digest(orig_bytes)
    orig_copy = tmp_path / 'library.json.orig'
    orig_copy.write_bytes(orig_bytes)

    # 9d: refuse mostprise
    tr_bytes = json.dumps({'segments': [{'id': 's1', 'zh': '译稿正文'}]}).encode('utf-8')
    with pytest.raises(backfill.BackfillError, match='pending_review'):
        backfill.apply_incremental_backfill(
            library, expected_catalog_sha256=orig_sha,
            target_sidecars={original_pending.EPISODE_ID: {'transcript_zh.json': tr_bytes}},
        )

    # 6a: update only ep-a; order, ep-b, and mostprise untouched
    res = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=orig_sha,
        target_sidecars={'ep-a': {'transcript_zh.json': tr_bytes}},
        tx_id='tx-1',
        request_digest='r' * 64,
    )
    assert res['generation'] == 5
    assert res['parent'] == orig_sha
    after = json.loads(listing.read_bytes())
    assert [r['id'] for r in after['episodes']] == ['ep-a', original_pending.EPISODE_ID, 'ep-b']
    assert after['episodes'][1] == catalog['episodes'][1]
    assert after['episodes'][2] == catalog['episodes'][2]
    assert (library / 'objects' / sha1).is_dir()

    # 10a: logical rollback keeps generation monotonic
    rb = backfill.rollback_batch(
        library, expected_live_sha256=res['catalog_sha256'],
        old_revisions={'ep-a': rev1}, tx_id='tx-rb', request_digest='r' * 64,
    )
    assert rb['generation'] == 6
    assert json.loads(listing.read_bytes())['episodes'][0]['media_revision'] == rev1

    # 10b: emergency single-file restore-catalog preserves inbox/ and episodes/
    # Class 18: freeze must not shrink IDs / drop v2 / regress generation vs live.
    (library / 'inbox').mkdir()
    (library / 'inbox' / 'new-link.json').write_text('{"url":"https://example.com"}', encoding='utf-8')
    (library / 'episodes' / 'ep-a').mkdir(parents=True)
    (library / 'episodes' / 'ep-a' / 'extra.json').write_text('{}', encoding='utf-8')
    freeze_bytes = listing.read_bytes()
    freeze_sha = original_pending.digest(freeze_bytes)
    freeze_path = tmp_path / 'library.json.freeze-same-gen'
    freeze_path.write_bytes(freeze_bytes)
    live_obj = json.loads(freeze_bytes)
    live_obj['episodes'][0]['title'] = 'TAMPERED-TITLE'
    tampered = (json.dumps(live_obj, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    listing.write_bytes(tampered)
    tampered_sha = original_pending.digest(tampered)
    backfill.restore_catalog_from_orig(
        library,
        orig_path=freeze_path,
        expected_live_sha256=tampered_sha,
        expected_orig_sha256=freeze_sha,
    )
    assert listing.read_bytes() == freeze_bytes
    assert (library / 'inbox' / 'new-link.json').is_file()
    assert (library / 'episodes' / 'ep-a' / 'extra.json').is_file()

    # 6b: pre-write double-check aborts on external modification
    real_read = original_pending.read_bytes
    calls = {'n': 0}

    def tampered_read(path):
        data = real_read(path)
        if path == listing:
            calls['n'] += 1
            if calls['n'] == 2:
                return data + b' '
        return data

    monkeypatch.setattr(original_pending, 'read_bytes', tampered_read)
    with pytest.raises(backfill.BackfillError, match='已改变'):
        backfill.apply_incremental_backfill(
            library, expected_catalog_sha256=freeze_sha,
            target_sidecars={'ep-a': {'transcript_zh.json': tr_bytes}},
        )


def test_batch1_extract_filtering_and_batch2_materialization(tmp_path):
    # 8a: Batch 1 independent per-file extract validation
    ep_dir = tmp_path / 'episodes' / 'ep-2744'
    ep_dir.mkdir(parents=True)
    _write_json(ep_dir / 'extract.json', {
        'packet_id': 'p-light', 'work_id': 'ep-2744', 'mode': 'light', 'status': 'ready',
    })
    _write_json(ep_dir / 'extract.live.json', {
        'packet_id': 'p-deep', 'work_id': 'ep-2744', 'mode': 'deep', 'status': 'ready',
        'transcript_hash': 'a' * 16, 'claims': [{'id': 'c1', 'text': '真实有效深度观点正文'}],
    })
    accepted = backfill.filter_batch1_extract_files(ep_dir, episode_id='ep-2744')
    assert list(accepted) == ['extract.live.json']

    # 8b: Batch 2 5-point cross-check vs source.seconds fallback
    pkg = tmp_path / 'pkg'
    pkg.mkdir()
    audio_sha = 'c' * 64
    doc = {'segments': [
        {'id': 's1', 'start_ms': 0, 'end_ms': 1000, 'text': 'Hello', 'chinese': '你好世界'},
        {'id': 'ad', 'start_ms': 1000, 'end_ms': 1500, 'is_ad': True},
    ]}
    _write_json(pkg / 'document.json', doc)
    _write_json(pkg / 'render-identity.json', {
        'schema_version': 1, 'sample_rate': 24000, 'audio_sha256': audio_sha,
        'document_sha256': fingerprint(doc),
        'timeline': [{'id': 's1', 'start_frame': 0, 'end_frame': 24000}],
    })
    _, meta_ok = backfill.materialize_batch2_transcript(pkg, audio_sha256=audio_sha, duration_sec=1.0)
    assert meta_ok['timeline'] == 'output.mp3.seconds'

    # Mismatched duration (> 0.12s) -> fallback to source.seconds
    _, meta_dur = backfill.materialize_batch2_transcript(pkg, audio_sha256=audio_sha, duration_sec=2.0)
    assert meta_dur['timeline'] == 'source.seconds'

    # Tampered document -> document_sha256 mismatch -> fallback to source.seconds
    doc_tampered = {'segments': [{**doc['segments'][0], 'chinese': '被篡改'}, doc['segments'][1]]}
    _write_json(pkg / 'document.json', doc_tampered)
    _, meta_doc = backfill.materialize_batch2_transcript(pkg, audio_sha256=audio_sha, duration_sec=1.0)
    assert meta_doc['timeline'] == 'source.seconds'


def test_batch3_evidence_snapshot_without_mp3_and_source_axis_b_side(tmp_path):
    # 9a/9c: snapshot without .mp3 verified via manifest.json + library.json; source-axis long transcript allowed
    snap_lib = tmp_path / 'snap_src' / 'roots' / 'library'
    ep_id = 'ep-ev-1'
    (snap_lib / 'episodes' / ep_id).mkdir(parents=True)
    playing_sha = 'd' * 64
    tr_payload = {
        'segments': [{'id': 's1', 'zh': '英文源轴长于成片的正文', 't_start': 0.0, 't_end': 500.0}]
    }
    tr_path = snap_lib / 'episodes' / ep_id / 'transcript_zh.json'
    _write_json(tr_path, tr_payload)
    _write_json(snap_lib / 'library.json', {
        'episodes': [{'id': ep_id, 'media_revision': {'files': {'output.mp3': playing_sha}}}]
    })
    snap_dest = tmp_path / 'meta-snap'
    lib_snap.snapshot(snap_dest, library=snap_lib, label='test-ev')

    res = backfill.verify_evidence_transcript(
        snap_dest / 'roots' / 'library' / 'episodes' / ep_id / 'transcript_zh.json',
        playing_audio_sha=playing_sha,
        snapshot_manifest_path=snap_dest / 'manifest.json',
        snapshot_catalog_path=snap_dest / 'roots' / 'library' / 'library.json',
        episode_id=ep_id,
    )
    assert res['proof_path'] == 'path2_snapshot_manifest'
    assert res['is_output_axis'] is False

    # Tamper 1 byte -> manifest mismatch -> BackfillError
    snap_tr = snap_dest / 'roots' / 'library' / 'episodes' / ep_id / 'transcript_zh.json'
    snap_tr.write_bytes(snap_tr.read_bytes() + b' ')
    with pytest.raises(backfill.BackfillError):
        backfill.verify_evidence_transcript(
            snap_tr,
            playing_audio_sha=playing_sha,
            snapshot_manifest_path=snap_dest / 'manifest.json',
            snapshot_catalog_path=snap_dest / 'roots' / 'library' / 'library.json',
            episode_id=ep_id,
        )

    # 9b: Path 3 & condition (b) extract transcript_hash check
    th = compute_transcript_hash('英文源轴长于成片的正文')
    ok_p3 = backfill.verify_evidence_transcript(
        tr_path, playing_audio_sha=playing_sha, extract_packet={'transcript_hash': th + '0' * 48},
    )
    assert ok_p3['proof_path'] == 'path3_extract_hash'
    with pytest.raises(backfill.BackfillError, match='条件 b'):
        backfill.verify_evidence_transcript(
            tr_path, playing_audio_sha=playing_sha, extract_packet={'transcript_hash': 'f' * 16},
        )


def test_restore_catalog_refuses_shrink_v2_flat_and_gen_regress(tmp_path):
    """Class 18: emergency restore must not cover a fuller v2 catalog with a flat/shrunk/old-gen copy."""
    library = tmp_path / 'library'
    library.mkdir()
    live = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 75,
        'episodes': [
            {'id': f'ep-{i}', 'title': f'T{i}', 'created_at': f'2026-12-0{i}T00:00:00+00:00'}
            for i in range(1, 6)
        ],
    }
    listing = library / 'library.json'
    _write_json(listing, live)
    live_bytes = listing.read_bytes()
    live_sha = original_pending.digest(live_bytes)

    flat_shrink = {
        'updated_at': '2026-12-07T00:00:00+00:00',
        'episodes': [
            {'id': 'ep-1', 'title': 'T1', 'created_at': '2026-12-01T00:00:00+00:00'},
            {'id': 'ep-2', 'title': 'T2', 'created_at': '2026-12-02T00:00:00+00:00'},
        ],
    }
    bad = tmp_path / 'flat-shrink.json'
    _write_json(bad, flat_shrink)
    with pytest.raises(backfill.BackfillError, match='拒绝覆盖'):
        backfill.restore_catalog_from_orig(
            library,
            orig_path=bad,
            expected_live_sha256=live_sha,
            expected_orig_sha256=original_pending.digest(bad.read_bytes()),
        )
    assert listing.read_bytes() == live_bytes

    same_ids_flat = {
        'updated_at': '2026-12-07T00:00:00+00:00',
        'episodes': list(live['episodes']),
    }
    bad2 = tmp_path / 'same-ids-flat.json'
    _write_json(bad2, same_ids_flat)
    with pytest.raises(backfill.BackfillError, match='拒绝覆盖'):
        backfill.restore_catalog_from_orig(
            library,
            orig_path=bad2,
            expected_live_sha256=live_sha,
            expected_orig_sha256=original_pending.digest(bad2.read_bytes()),
        )
    assert listing.read_bytes() == live_bytes

    gen_regress = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 1,
        'episodes': list(live['episodes']),
    }
    bad3 = tmp_path / 'gen-regress.json'
    _write_json(bad3, gen_regress)
    with pytest.raises(backfill.BackfillError, match='拒绝覆盖'):
        backfill.restore_catalog_from_orig(
            library,
            orig_path=bad3,
            expected_live_sha256=live_sha,
            expected_orig_sha256=original_pending.digest(bad3.read_bytes()),
        )
    assert listing.read_bytes() == live_bytes

    # Superset + keep v2 + generation not lower → allowed
    good = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 75,
        'episodes': list(live['episodes']) + [
            {'id': 'ep-6', 'title': 'T6', 'created_at': '2026-12-06T00:00:00+00:00'},
        ],
    }
    good_path = tmp_path / 'superset.json'
    _write_json(good_path, good)
    good_bytes = good_path.read_bytes()
    backfill.restore_catalog_from_orig(
        library,
        orig_path=good_path,
        expected_live_sha256=live_sha,
        expected_orig_sha256=original_pending.digest(good_bytes),
    )
    assert listing.read_bytes() == good_bytes


# ---------------------------------------------------------------------------
# 第二十二关：旧集补绑不得用排队 / 轻摘 / 占位导读顶替库里已就绪的深度导读；点段跟随保留。
# ---------------------------------------------------------------------------

def _c22_published_library(tmp_path: Path) -> tuple[Path, str, dict[str, bytes]]:
    from array import array
    import math
    import subprocess
    import wave
    from studio_recovery import fingerprint
    from temporary_audio import sha256_file

    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c22-backfill'
    job.mkdir(parents=True)
    rate = 24000
    wav = job / 'src.wav'
    frames = array('h', (int(3000 * math.sin(2 * math.pi * 440 * n / rate)) for n in range(rate * 2)))
    with wave.open(str(wav), 'wb') as handle:
        handle.setparams((1, 2, rate, 0, 'NONE', 'not compressed'))
        handle.writeframes(frames.tobytes())
    mp3 = job / 'output.mp3'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', str(wav), str(mp3)], check=True)
    source = {'kind': 'youtube', 'value': 'https://www.youtube.com/watch?v=MM-C3JqCXBk'}
    lock = job / 'source-identity.json'
    _write_json(lock, {**source, 'sha256': sha256_file(wav), 'bytes': wav.stat().st_size, 'duration_ms': 2000})
    _write_json(job / 'config.json', {'source': source, 'expected_speakers': 1})
    _write_json(job / 'state.json', {'title': '侧车测试节目'})
    document = {'speakers': {'host': {'voice_slot': 'male_1'}}, 'references': {}, 'segments': [
        {'id': 'seg-1', 'speaker_id': 'host', 'start_ms': 0, 'end_ms': 1000,
         'text': 'First', 'chinese': '第一段中文译稿内容足够长', 'ambiguous': False},
        {'id': 'seg-2', 'speaker_id': 'host', 'start_ms': 1000, 'end_ms': 2000,
         'text': 'Second', 'chinese': '第二段中文译稿内容足够长', 'ambiguous': False},
    ]}
    _write_json(job / 'document.json', document)
    _write_json(job / 'render-identity.json', {
        'schema_version': 1, 'sample_rate': 24000, 'audio_sha256': sha256_file(mp3),
        'document_sha256': fingerprint(document), 'source_identity_sha256': sha256_file(lock),
        'timeline': [{'id': 'seg-1', 'start_frame': 0, 'end_frame': 24000},
                     {'id': 'seg-2', 'start_frame': 24000, 'end_frame': 48000}],
    })
    th = compute_transcript_hash('第一段中文译稿内容足够长\n第二段中文译稿内容足够长')
    deep = {
        'packet_id': 'pkt-deep-1', 'work_id': job.name, 'schema_id': 'general', 'mode': 'deep',
        'status': 'ready', 'created_at': '2026-11-26T00:00:00+00:00', 'transcript_hash': th,
        'claims': [{'id': '1', 'text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
                    'status': 'confirmed', 'point_type': 'claim_core'}],
        'methods': [{'id': '1', 'title': '实操方法一', 'steps': ['按照第二段中文译稿执行步骤'],
                     'span': '第二段中文译稿内容足够长', 'status': 'candidate', 'point_type': 'method_craft'}],
        'entities': [], 'quotes': [], 'open_questions': [], 'actions': [],
    }
    _write_json(job / 'extract.json', deep)
    _write_json(job / 'extract.live.json', {**deep, 'packet_id': 'pkt-live'})
    publisher.publish_job(job, library)
    cur = _c22_current(library, job.name)
    published = {name: (cur / name).read_bytes() for name in ('extract.json', 'extract.live.json', 'point-listen.json')}
    return library, job.name, published


def _c22_current(library: Path, ep_id: str) -> Path:
    listing = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    row = next(ep for ep in listing['episodes'] if ep['id'] == ep_id)
    return library / row['media_revision']['path']


def _c22_downgraded(raw: bytes, kind: str) -> bytes:
    packet = json.loads(raw)
    if kind == 'light':
        packet['mode'] = 'light'
    elif kind == 'placeholder':
        packet['packet_id'] = packet['packet_id'] + '-deep-mock'
    else:
        packet['status'] = kind
        packet['claims'] = []
        packet['methods'] = []
    return (json.dumps(packet, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


@pytest.mark.parametrize('kind', ['queued', 'failed', 'light', 'placeholder'])
def test_c22_backfill_does_not_replace_published_deep_extract(tmp_path, monkeypatch, kind):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c22_published_library(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    incoming = _c22_downgraded(published['extract.json'], kind)

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'extract.json': incoming}},
    )
    assert result['changed'] is False
    assert result['skipped_ids'] == [ep_id]
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw


def test_c22_backfill_new_ready_deep_extract_still_written(tmp_path, monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c22_published_library(tmp_path)
    packet = json.loads(published['extract.json'])
    packet['claims'][0]['text'] = '补绑更新后的第一条深度提炼观点文本足够长'
    incoming = (json.dumps(packet, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: {'extract.json': incoming}},
    )
    assert result['changed'] is True
    cur = _c22_current(library, ep_id)
    assert (cur / 'extract.json').read_bytes() == incoming
    assert (cur / 'extract.live.json').read_bytes() == published['extract.live.json']
    assert (cur / 'point-listen.json').read_bytes() == published['point-listen.json']


@pytest.mark.parametrize('status', ['ready', 'stale'])
def test_c23_backfill_does_not_replace_published_deep_with_empty_extract(tmp_path, monkeypatch, status):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c22_published_library(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    packet = json.loads(published['extract.json'])
    packet['status'] = status
    packet['claims'] = []
    packet['methods'] = []
    packet['entities'] = []
    packet['quotes'] = []
    packet['open_questions'] = []
    incoming = (json.dumps(packet, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'extract.json': incoming}},
    )
    assert result['changed'] is False
    assert result['skipped_ids'] == [ep_id]
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw


def test_c24_backfill_does_not_replace_ready_deep_with_stale_extract(tmp_path, monkeypatch):
    """第二十四关：补绑 stale（仍有观点）不得顶替库里 ready 可展示深度。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c22_published_library(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    packet = json.loads(published['extract.json'])
    packet['status'] = 'stale'
    packet['stale_reason'] = 'transcript_hash_changed'
    incoming = (json.dumps(packet, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'extract.json': incoming}},
    )
    assert result['changed'] is False
    assert result['skipped_ids'] == [ep_id]
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    for name, raw in published.items():
        assert (cur / name).read_bytes() == raw


def _c25_published_library_with_rich_pl(tmp_path: Path) -> tuple[Path, str, dict[str, bytes]]:
    """Like _c22_published_library but extract/methods richer so auto PL has >2 viewpoints."""
    from array import array
    import math
    import subprocess
    import wave
    from studio_recovery import fingerprint
    from temporary_audio import sha256_file

    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-c25-backfill'
    job.mkdir(parents=True)
    rate = 24000
    wav = job / 'src.wav'
    frames = array('h', (int(3000 * math.sin(2 * math.pi * 440 * n / rate)) for n in range(rate * 2)))
    with wave.open(str(wav), 'wb') as handle:
        handle.setparams((1, 2, rate, 0, 'NONE', 'not compressed'))
        handle.writeframes(frames.tobytes())
    mp3 = job / 'output.mp3'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', str(wav), str(mp3)], check=True)
    source = {'kind': 'youtube', 'value': 'https://www.youtube.com/watch?v=MM-C3JqCXBk'}
    lock = job / 'source-identity.json'
    _write_json(lock, {**source, 'sha256': sha256_file(wav), 'bytes': wav.stat().st_size, 'duration_ms': 2000})
    _write_json(job / 'config.json', {'source': source, 'expected_speakers': 1})
    _write_json(job / 'state.json', {'title': '侧车测试节目'})
    document = {'speakers': {'host': {'voice_slot': 'male_1'}}, 'references': {}, 'segments': [
        {'id': 'seg-1', 'speaker_id': 'host', 'start_ms': 0, 'end_ms': 1000,
         'text': 'First', 'chinese': '第一段中文译稿内容足够长', 'ambiguous': False},
        {'id': 'seg-2', 'speaker_id': 'host', 'start_ms': 1000, 'end_ms': 2000,
         'text': 'Second', 'chinese': '第二段中文译稿内容足够长', 'ambiguous': False},
    ]}
    _write_json(job / 'document.json', document)
    _write_json(job / 'render-identity.json', {
        'schema_version': 1, 'sample_rate': 24000, 'audio_sha256': sha256_file(mp3),
        'document_sha256': fingerprint(document), 'source_identity_sha256': sha256_file(lock),
        'timeline': [{'id': 'seg-1', 'start_frame': 0, 'end_frame': 24000},
                     {'id': 'seg-2', 'start_frame': 24000, 'end_frame': 48000}],
    })
    th = compute_transcript_hash('第一段中文译稿内容足够长\n第二段中文译稿内容足够长')
    deep = {
        'packet_id': 'pkt-deep-1', 'work_id': job.name, 'schema_id': 'general', 'mode': 'deep',
        'status': 'ready', 'created_at': '2026-11-26T00:00:00+00:00', 'transcript_hash': th,
        'claims': [{'id': '1', 'text': '第一条深度提炼观点文本足够长', 'span': '第一段中文译稿内容足够长',
                    'status': 'confirmed', 'point_type': 'claim_core'}],
        'methods': [
            {'id': str(i), 'title': f'实操方法{i}', 'steps': [f'按照第二段中文译稿执行步骤{i}'],
             'span': '第二段中文译稿内容足够长', 'status': 'candidate', 'point_type': 'method_craft'}
            for i in range(1, 5)
        ],
        'entities': [], 'quotes': [], 'open_questions': [], 'actions': [],
    }
    _write_json(job / 'extract.json', deep)
    _write_json(job / 'extract.live.json', {**deep, 'packet_id': 'pkt-live'})
    publisher.publish_job(job, library)
    cur = _c22_current(library, job.name)
    published = {name: (cur / name).read_bytes() for name in ('extract.json', 'extract.live.json', 'point-listen.json')}
    assert len(json.loads(published['point-listen.json'])['viewpoints']) >= 4
    return library, job.name, published


def test_c25_backfill_does_not_replace_richer_point_listen_with_thinner(tmp_path, monkeypatch):
    """第二十五关：补绑更薄但仍合格的点段不得顶替库里更全点段。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    pl = json.loads(published['point-listen.json'])
    thin = dict(pl)
    thin['viewpoints'] = pl['viewpoints'][:2]
    incoming = (json.dumps(thin, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'point-listen.json': incoming}},
    )
    assert result['changed'] is False
    assert result['skipped_ids'] == [ep_id]
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').read_bytes() == published['point-listen.json']


def test_c32_backfill_does_not_replace_longer_pl_text_with_shorter_equal_count(tmp_path, monkeypatch):
    """第三十二关：补绑等量但 viewpoint_text 更短的点段不得顶替库里更长文案。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    pl = json.loads(published['point-listen.json'])
    shorter = json.loads(json.dumps(pl))
    for row in shorter['viewpoints']:
        vt = row.get('viewpoint_text') or ''
        if len(vt.strip()) > 12:
            row['viewpoint_text'] = vt.strip()[:10] + '够长'
    assert len(shorter['viewpoints']) == len(pl['viewpoints'])
    incoming = (json.dumps(shorter, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'point-listen.json': incoming}},
    )
    assert result['changed'] is False
    assert result['skipped_ids'] == [ep_id]
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').read_bytes() == published['point-listen.json']


def test_c27_backfill_does_not_replace_richer_extract_with_thinner(tmp_path, monkeypatch):
    """第二十七关：补绑更薄但仍可展示的深度导读不得顶替库里更全导读。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    packet = json.loads(published['extract.json'])
    packet['methods'] = packet['methods'][:1]
    incoming = (json.dumps(packet, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'extract.json': incoming}},
    )
    assert result['changed'] is False
    assert result['skipped_ids'] == [ep_id]
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    assert (cur / 'extract.json').read_bytes() == published['extract.json']
    assert (cur / 'point-listen.json').read_bytes() == published['point-listen.json']



def test_c33_backfill_does_not_replace_chinese_transcript_with_all_english(tmp_path, monkeypatch):
    """第三十三关：补绑显示行完全没有中文的译稿不得顶替库里中文译稿。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    before_dir = _c22_current(library, ep_id)
    tr_before = (before_dir / 'transcript_zh.json').read_bytes()
    pl_before = (before_dir / 'point-listen.json').read_bytes()
    tr = json.loads(tr_before)
    for seg in tr['segments']:
        seg['zh'] = 'English only sentence here long'
    incoming = (json.dumps(tr, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'transcript_zh.json': incoming}},
    )
    assert result['changed'] is False
    assert (library / 'library.json').read_bytes() == listing_before
    cur = _c22_current(library, ep_id)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_before
    assert (cur / 'point-listen.json').read_bytes() == pl_before


def test_c34_backfill_restores_dropped_or_english_summary_line(tmp_path, monkeypatch):
    """第三十四关：补绑导读丢掉 / 英文化库里一句话导读 → 只补回库里的 summary_line。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    summary = '一句话导读：肌酸对认知和力量的作用'
    # 通过一次补绑把 summary_line 写进库（补绑不改音频）。
    seed = {}
    for name in ('extract.json', 'extract.live.json'):
        if (before_dir / name).is_file():
            pkt = json.loads((before_dir / name).read_text(encoding='utf-8'))
            pkt['summary_line'] = summary
            seed[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: seed},
    )
    seeded_dir = _c22_current(library, ep_id)
    seeded = {name: (seeded_dir / name).read_bytes() for name in seed}
    for name in seed:
        assert json.loads(seeded[name])['summary_line'] == summary
    pl_before = (seeded_dir / 'point-listen.json').read_bytes()

    for incoming_summary in (None, '   ', 'One-line guide about creatine'):
        listing_before = (library / 'library.json').read_bytes()
        targets = {}
        for name in seed:
            pkt = json.loads(seeded[name])
            if incoming_summary is None:
                pkt.pop('summary_line', None)
            else:
                pkt['summary_line'] = incoming_summary
            targets[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
        result = backfill.apply_incremental_backfill(
            library,
            expected_catalog_sha256=original_pending.digest(listing_before),
            target_sidecars={ep_id: targets},
        )
        cur = _c22_current(library, ep_id)
        for name in seed:
            assert json.loads((cur / name).read_text(encoding='utf-8'))['summary_line'] == summary, incoming_summary
        assert (cur / 'point-listen.json').read_bytes() == pl_before


def test_c35_backfill_keeps_chinese_point_listen_when_incoming_all_english(tmp_path, monkeypatch):
    """第三十五关：补绑 point-listen.json 可见点段整份纯英文 → 留住库里中文点段文案。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    pl_before = (before_dir / 'point-listen.json').read_bytes()
    zh_texts = [row.get('viewpoint_text') for row in json.loads(pl_before)['viewpoints']]
    assert any('\u4e00' <= ch <= '\u9fff' for text in zh_texts for ch in text)

    incoming = json.loads(pl_before)
    for row in incoming['viewpoints']:
        row['viewpoint_text'] = 'English viewpoint text long enough to keep length comparable'
    result = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: {'point-listen.json': (json.dumps(incoming, ensure_ascii=False, indent=2) + '\n').encode('utf-8')}},
    )
    assert result['changed'] is False
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').read_bytes() == pl_before

    # 换导读编号：绑定字段跟补绑，只把对应条目 viewpoint_text 换回库里中文。
    targets = {}
    for name in ('extract.json', 'extract.live.json'):
        if (before_dir / name).is_file():
            pkt = json.loads((before_dir / name).read_text(encoding='utf-8'))
            pkt['packet_id'] = pkt['packet_id'] + '-new'
            targets[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    incoming_pid = json.loads(json.dumps(incoming))
    incoming_pid['packet_id'] = incoming_pid['packet_id'] + '-new'
    targets['point-listen.json'] = (json.dumps(incoming_pid, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: targets},
    )
    cur = _c22_current(library, ep_id)
    staged = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert staged['packet_id'] == incoming_pid['packet_id']
    assert [row.get('viewpoint_text') for row in staged['viewpoints']] == zh_texts


def test_c37_backfill_rebinds_point_listen_when_extract_packet_id_changes_without_pl(tmp_path, monkeypatch):
    """第三十七关：补绑换导读编号且不带点段 → 保留点段并改绑到新 extract id，不剥掉。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    pl_before = json.loads((before_dir / 'point-listen.json').read_text(encoding='utf-8'))
    zh_texts = [row.get('viewpoint_text') for row in pl_before['viewpoints']]
    old_pid = pl_before['packet_id']
    assert any('\u4e00' <= ch <= '\u9fff' for text in zh_texts for ch in text)

    targets = {}
    new_pids = {}
    for name in ('extract.json', 'extract.live.json'):
        if (before_dir / name).is_file():
            pkt = json.loads((before_dir / name).read_text(encoding='utf-8'))
            pkt['packet_id'] = pkt['packet_id'] + '-new'
            new_pids[name] = pkt['packet_id']
            targets[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    assert 'point-listen.json' not in targets

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: targets},
    )
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').is_file()
    staged = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert staged['packet_id'] != old_pid
    assert staged['packet_id'] in set(new_pids.values())
    assert [row.get('viewpoint_text') for row in staged['viewpoints']] == zh_texts


def _c39_remove_library_point_listen(library: Path, ep_id: str) -> Path:
    """Move the episode to a new CAS object that truly has no point-listen.json."""
    import shutil
    import tempfile

    cur = _c22_current(library, ep_id)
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


def test_c39_backfill_skips_english_point_listen_when_library_has_none(tmp_path, monkeypatch):
    """第三十九关：库里无点段时，补绑纯英文点段不得写入。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, ep_id)
    assert not (cur0 / 'point-listen.json').exists()
    zh_claim = json.loads((cur0 / 'extract.json').read_text(encoding='utf-8'))['claims'][0]['text']
    assert any('\u4e00' <= ch <= '\u9fff' for ch in zh_claim)

    incoming = json.loads(published['point-listen.json'])
    for row in incoming['viewpoints']:
        row['viewpoint_text'] = 'English viewpoint text long enough for the point listen row'
    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={
            ep_id: {
                'point-listen.json': (json.dumps(incoming, ensure_ascii=False, indent=2) + '\n').encode('utf-8'),
            }
        },
    )
    cur = _c22_current(library, ep_id)
    assert not (cur / 'point-listen.json').exists()
    assert json.loads((cur / 'extract.json').read_text(encoding='utf-8'))['claims'][0]['text'] == zh_claim


def test_c40_backfill_restores_chinese_extract_body_when_no_point_listen(tmp_path, monkeypatch):
    """第四十关：无中文点段主路径时，补绑不得把 extract 正文整份换成纯英文。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, ep_id)
    zh_claim = json.loads(published['extract.json'])['claims'][0]['text']
    zh_method = json.loads(published['extract.json'])['methods'][0]['title']
    assert any('\u4e00' <= ch <= '\u9fff' for ch in zh_claim)

    targets = {}
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads(published[name])
        for claim in pkt.get('claims') or []:
            claim['text'] = 'English claim text about the topic that is long enough to be comparable'
        for method in pkt.get('methods') or []:
            method['title'] = 'English method title long enough to compare'
            method['steps'] = ['English step content that is long enough to compare here']
        targets[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: targets},
    )
    cur = _c22_current(library, ep_id)
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert after['claims'][0]['text'] == zh_claim
    assert after['methods'][0]['title'] == zh_method
    assert not (cur / 'point-listen.json').exists()


def test_c41_backfill_keeps_transcript_when_incoming_drops_a_line(tmp_path, monkeypatch):
    """第四十一关：补绑译稿显示行全部来自库里已有显示行、却少了库里某条显示行 → 保留库里译稿与点段。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    listing_before = (library / 'library.json').read_bytes()
    before_dir = _c22_current(library, ep_id)
    tr_before = (before_dir / 'transcript_zh.json').read_bytes()
    pl_before = (before_dir / 'point-listen.json').read_bytes()
    tr = json.loads(tr_before)
    assert len(tr['segments']) >= 2
    tr['segments'] = tr['segments'][:-1]
    incoming = (json.dumps(tr, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest(listing_before),
        target_sidecars={ep_id: {'transcript_zh.json': incoming}},
    )
    cur = _c22_current(library, ep_id)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_before
    assert (cur / 'point-listen.json').read_bytes() == pl_before


# ---------------------------------------------------------------------------
# 第四十二关：补绑点段可见文案全部来自库里已有可见点段文案、却少了库里某条（复制顶替 /
# 整条被删，含导读换编号）→ 保留库里点段；必要时只改绑 packet_id。
# ---------------------------------------------------------------------------


def test_c42_backfill_keeps_point_listen_when_row_replaced_by_duplicate(tmp_path, monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    pl_before = (before_dir / 'point-listen.json').read_bytes()
    pl = json.loads(pl_before)
    assert len(pl['viewpoints']) >= 3
    pl['viewpoints'][-1]['viewpoint_text'] = pl['viewpoints'][0]['viewpoint_text']
    incoming = (json.dumps(pl, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: {'point-listen.json': incoming}},
    )
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').read_bytes() == pl_before


def test_c42_backfill_keeps_and_rebinds_point_listen_when_extract_renumbered(tmp_path, monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    pl = json.loads((before_dir / 'point-listen.json').read_text(encoding='utf-8'))
    before_texts = [row['viewpoint_text'] for row in pl['viewpoints']]
    pl['viewpoints'] = pl['viewpoints'][:-1]
    sidecars = {}
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads((before_dir / name).read_text(encoding='utf-8'))
        pkt['packet_id'] = 'pkt-c42-new' if name == 'extract.json' else 'pkt-c42-new-live'
        sidecars[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    pl['packet_id'] = 'pkt-c42-new'
    sidecars['point-listen.json'] = (json.dumps(pl, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: sidecars},
    )
    cur = _c22_current(library, ep_id)
    after = json.loads((cur / 'point-listen.json').read_text(encoding='utf-8'))
    assert [row['viewpoint_text'] for row in after['viewpoints']] == before_texts
    assert after['packet_id'] == 'pkt-c42-new'


# ---------------------------------------------------------------------------
# 第四十四关：补绑带来的 point-listen.json / transcript_zh.json 会被 App 严格 Codable 解码失败
# （点段 index_include 为字符串 "false" / 0、output_version 为数字、隐藏条目字段类型不符、
# 译稿顶层 text 非字符串），而库里那份 App 能读 → 保留库里那份。补绑仍成功。
# ---------------------------------------------------------------------------


def _c44_bf_pl(before_dir: Path, mutate) -> bytes:
    pl = json.loads((before_dir / 'point-listen.json').read_text(encoding='utf-8'))
    mutate(pl)
    return (json.dumps(pl, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


def _c44_bf_ii_str_false(pl: dict) -> None:
    pl['viewpoints'][-1]['index_include'] = 'false'


def _c44_bf_ii_zero(pl: dict) -> None:
    pl['viewpoints'][-1]['index_include'] = 0


def _c44_bf_output_version_num(pl: dict) -> None:
    pl['output_version'] = 1


def _c44_bf_hidden_row_bad_span(pl: dict) -> None:
    extra = json.loads(json.dumps(pl['viewpoints'][-1]))
    extra['id'] = 'hidden-c44'
    extra['index_include'] = False
    extra['span'] = 3
    pl['viewpoints'].append(extra)


@pytest.mark.parametrize('mutate', [
    _c44_bf_ii_str_false, _c44_bf_ii_zero, _c44_bf_output_version_num, _c44_bf_hidden_row_bad_span,
])
def test_c44_backfill_keeps_point_listen_when_incoming_undecodable_by_app(tmp_path, monkeypatch, mutate):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    pl_before = (before_dir / 'point-listen.json').read_bytes()

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: {'point-listen.json': _c44_bf_pl(before_dir, mutate)}},
    )
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').read_bytes() == pl_before


def test_c44_backfill_keeps_transcript_when_incoming_undecodable_by_app(tmp_path, monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, _published = _c25_published_library_with_rich_pl(tmp_path)
    before_dir = _c22_current(library, ep_id)
    tr_before = (before_dir / 'transcript_zh.json').read_bytes()
    tr = json.loads(tr_before)
    tr['text'] = 5
    incoming = (json.dumps(tr, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: {'transcript_zh.json': incoming}},
    )
    cur = _c22_current(library, ep_id)
    assert (cur / 'transcript_zh.json').read_bytes() == tr_before


# ---------------------------------------------------------------------------
# 第四十五关：补绑后 stage 上的 point-listen（库里原有，或库里无点段时本轮补绑带来）含中文但
# App 严格 Codable 读不出，同时补绑带来整份纯英文的 extract 正文 → 第四十关不得把这份读不出的
# 点段当作「中文点段主路径」；恢复库里中文导读正文。补绑仍成功。
# ---------------------------------------------------------------------------


def _c45_bf_rewrite_library_point_listen(library: Path, ep_id: str, mutate) -> Path:
    import shutil
    import tempfile

    cur = _c22_current(library, ep_id)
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
    _write_json(listing, data)
    return final


def _c45_bf_ii_str_false(pl: dict) -> None:
    pl['viewpoints'][-1]['index_include'] = 'false'


def _c45_bf_english_extracts(published: dict[str, bytes]) -> dict[str, bytes]:
    targets = {}
    for name in ('extract.json', 'extract.live.json'):
        pkt = json.loads(published[name])
        for claim in pkt.get('claims') or []:
            claim['text'] = 'English claim text about the topic that is long enough to be comparable'
        for method in pkt.get('methods') or []:
            method['title'] = 'English method title long enough to compare'
            method['steps'] = ['English step content that is long enough to compare here']
        for question in pkt.get('open_questions') or []:
            question['text'] = 'English open question text long enough to compare'
        targets[name] = (json.dumps(pkt, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    return targets


@pytest.mark.parametrize('library_pl', ['absent', 'undecodable'])
def test_c45_backfill_restores_chinese_extract_when_stage_point_listen_undecodable(tmp_path, monkeypatch, library_pl):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    rich_pl = published['point-listen.json']
    if library_pl == 'absent':
        _c39_remove_library_point_listen(library, ep_id)
    else:
        _c45_bf_rewrite_library_point_listen(library, ep_id, _c45_bf_ii_str_false)
    zh_claim = json.loads(published['extract.json'])['claims'][0]['text']
    zh_method = json.loads(published['extract.json'])['methods'][0]['title']

    targets = _c45_bf_english_extracts(published)
    bad_pl = json.loads(rich_pl)
    _c45_bf_ii_str_false(bad_pl)
    targets['point-listen.json'] = (json.dumps(bad_pl, ensure_ascii=False, indent=2) + '\n').encode('utf-8')

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: targets},
    )
    cur = _c22_current(library, ep_id)
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert after['claims'][0]['text'] == zh_claim
    assert after['methods'][0]['title'] == zh_method


def test_c45_backfill_restores_chinese_extract_when_library_point_listen_undecodable_and_none_incoming(tmp_path, monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    _c45_bf_rewrite_library_point_listen(library, ep_id, _c45_bf_ii_str_false)
    zh_claim = json.loads(published['extract.json'])['claims'][0]['text']

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={ep_id: _c45_bf_english_extracts(published)},
    )
    cur = _c22_current(library, ep_id)
    after = json.loads((cur / 'extract.json').read_text(encoding='utf-8'))
    assert after['claims'][0]['text'] == zh_claim


# ---------------------------------------------------------------------------
# 第四十七关：库里无点段时，补绑带来 App 读不出的点段不得写入（侧车中毒）。
# 补绑仍成功；保持无点段，便于后续干净再发布自动生成可读中文点段。
# ---------------------------------------------------------------------------


def test_c47_backfill_skips_undecodable_point_listen_when_library_has_none(tmp_path, monkeypatch):
    from studio_sidecars import point_listen_app_decodable

    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    cur0 = _c39_remove_library_point_listen(library, ep_id)
    assert not (cur0 / 'point-listen.json').exists()

    bad = json.loads(published['point-listen.json'])
    bad['viewpoints'][-1]['index_include'] = 'false'
    assert point_listen_app_decodable(bad) is False

    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={
            ep_id: {
                'point-listen.json': (json.dumps(bad, ensure_ascii=False, indent=2) + '\n').encode('utf-8'),
            }
        },
    )
    cur = _c22_current(library, ep_id)
    assert not (cur / 'point-listen.json').exists()


def test_c47_backfill_keeps_readable_library_point_listen_when_incoming_undecodable(tmp_path, monkeypatch):
    """第四十四关回归：库里已有可读点段时，补绑坏点段仍保留库份。"""
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    library, ep_id, published = _c25_published_library_with_rich_pl(tmp_path)
    kept = published['point-listen.json']
    bad = json.loads(kept)
    bad['viewpoints'][-1]['index_include'] = 'false'
    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=original_pending.digest((library / 'library.json').read_bytes()),
        target_sidecars={
            ep_id: {
                'point-listen.json': (json.dumps(bad, ensure_ascii=False, indent=2) + '\n').encode('utf-8'),
            }
        },
    )
    cur = _c22_current(library, ep_id)
    assert (cur / 'point-listen.json').read_bytes() == kept

