"""Regression tests for the in-repo read-only sidecar inventory exit (#40 closure)."""
from __future__ import annotations

import json
import sys
import subprocess
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))

import shengjian_sidecar_inventory as inventory
import studio_original_pending as original_pending
import studio_publish_icloud as publisher
import studio_sidecars

_LINE_1_OLD = '第一段旧中文译稿内容足够长'
_LINE_2_OLD = '第二段旧中文译稿内容足够长'
_LINE_1_NEW = '第一段修订后中文译稿内容足够长'
_LINE_2_NEW = '第二段修订后中文译稿内容足够长'
_REPO_ROOT = Path(__file__).resolve().parents[1]


def _write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def _json_bytes(data: dict) -> bytes:
    return (json.dumps(data, ensure_ascii=False, indent=2) + '\n').encode('utf-8')


def _snapshot_tree(root: Path) -> dict[str, bytes]:
    if not root.exists():
        return {}
    return {
        str(p.relative_to(root)): p.read_bytes()
        for p in sorted(root.rglob('*'))
        if p.is_file() and not p.is_symlink()
    }


def _make_transcript(
    *,
    audio_sha256: str,
    line1: str = _LINE_1_OLD,
    line2: str = _LINE_2_OLD,
    t1: tuple[float, float] = (0.0, 1.5),
    t2: tuple[float, float] = (2.0, 3.5),
) -> tuple[dict, bytes, str]:
    payload = {
        'schema_version': 1,
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha256,
        'segments': [
            {'id': 's1', 'zh': line1, 't_start': t1[0], 't_end': t1[1]},
            {'id': 's2', 'zh': line2, 't_start': t2[0], 't_end': t2[1]},
        ],
    }
    raw = _json_bytes(payload)
    tr_hash = studio_sidecars.compute_transcript_hash(f'{line1}\n{line2}')
    return payload, raw, tr_hash


def _make_deep_packet(
    work_id: str,
    th_hash: str | None,
    *,
    packet_id: str = 'pkt-deep-1',
    status: str = 'ready',
    mode: str = 'deep',
    stale_reason: str | None = None,
    line1: str = _LINE_1_OLD,
    line2: str = _LINE_2_OLD,
) -> dict:
    pkt: dict = {
        'packet_id': packet_id,
        'work_id': work_id,
        'schema_id': 'general',
        'mode': mode,
        'status': status,
        'created_at': '2026-12-01T00:00:00+00:00',
        'claims': [
            {
                'id': '1',
                'text': '第一条深度提炼观点文本足够长',
                'span': line1,
                'status': 'confirmed',
                'point_type': 'claim_core',
            }
        ],
        'methods': [
            {
                'id': '1',
                'title': '实操方法一',
                'steps': ['按照第二段中文译稿执行步骤'],
                'span': line2,
                'status': 'candidate',
                'point_type': 'method_craft',
            }
        ],
        'entities': [],
        'quotes': [],
        'open_questions': [],
        'actions': [],
    }
    if th_hash is not None:
        pkt['transcript_hash'] = th_hash
    if stale_reason is not None:
        pkt['stale_reason'] = stale_reason
    return pkt


def _make_point_listen(
    work_id: str,
    packet_id: str,
    th_hash: str,
    audio_sha256: str,
    *,
    line1: str = _LINE_1_OLD,
    line2: str = _LINE_2_OLD,
) -> dict:
    return {
        'schema_version': 1,
        'work_id': work_id,
        'packet_id': packet_id,
        'transcript_hash': th_hash,
        'audio_sha256': audio_sha256,
        'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {
                'id': 'claim-1',
                'viewpoint_text': '第一条深度提炼观点文本足够长',
                'span': line1,
                't_start': 0.0,
                't_end': 1.5,
                'index_include': True,
                'source_kind': 'claim',
                'source_point_id': '1',
            },
            {
                'id': 'method-1',
                'viewpoint_text': '实操方法一：按照第二段中文译稿执行步骤',
                'span': line2,
                't_start': 2.0,
                't_end': 3.5,
                'index_include': True,
                'source_kind': 'method',
                'source_point_id': '1',
            },
        ],
    }


def _seed_object_dir(
    library: Path,
    ep_id: str,
    *,
    audio_bytes: bytes = b'synthetic-mp3-audio-bytes',
    duration_sec: float = 10.0,
    extra_files: dict[str, bytes] | None = None,
) -> tuple[str, dict, dict, Path]:
    library.mkdir(parents=True, exist_ok=True)
    stage = library / f'.tmp-seed-{ep_id}'
    if stage.exists():
        for child in stage.iterdir():
            child.unlink()
    stage.mkdir(parents=True, exist_ok=True)
    (stage / 'output.mp3').write_bytes(audio_bytes)
    _write_json(stage / 'episode.json', {'id': ep_id, 'title': f'中文标题：{ep_id}', 'duration_sec': duration_sec})
    _write_json(stage / 'document.json', {})
    _write_json(stage / 'source-identity.json', {})
    _write_json(stage / 'render-identity.json', {})
    for name, raw in (extra_files or {}).items():
        (stage / name).write_bytes(raw)
    files = {p.name: original_pending.file_digest(p) for p in sorted(stage.iterdir())}
    sha = original_pending.digest(original_pending.json_bytes(files))
    obj_dir = library / 'objects' / sha
    obj_dir.parent.mkdir(parents=True, exist_ok=True)
    if obj_dir.exists():
        for child in stage.iterdir():
            child.unlink()
        stage.rmdir()
    else:
        stage.rename(obj_dir)
    rev = {
        'sha256': sha,
        'path': f'objects/{sha}',
        'previous_path': '',
        'resume_policy': 'reset_unmapped',
        'files': files,
    }
    ep_row = {
        'id': ep_id,
        'title': f'中文标题：{ep_id}',
        'created_at': '2026-12-01T00:00:00+00:00',
        'duration_sec': duration_sec,
        'source_job_id': ep_id,
        'file': 'output.mp3',
        'media_revision': rev,
    }
    return sha, rev, ep_row, obj_dir


def _make_library_episode(
    library: Path,
    ep_id: str,
    *,
    audio_bytes: bytes = b'synthetic-mp3-audio-bytes',
    duration_sec: float = 10.0,
    extra_files: dict[str, bytes] | None = None,
) -> tuple[str, dict, str, str]:
    sha, rev, ep_row, _ = _seed_object_dir(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        duration_sec=duration_sec,
        extra_files=extra_files,
    )
    catalog = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 1,
        'episodes': [ep_row],
    }
    listing = library / 'library.json'
    _write_json(listing, catalog)
    catalog_sha = original_pending.digest(listing.read_bytes())
    audio_sha = rev['files']['output.mp3']
    return sha, rev, catalog_sha, audio_sha


def _build_aligned_episode(
    library: Path,
    ep_id: str = 'ep-aligned-1',
    *,
    packet_id: str = 'pkt-aligned',
    audio_bytes: bytes = b'audio-aligned-1',
) -> tuple[Path, str, str]:
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_bytes, tr_hash = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    pkt = _make_deep_packet(ep_id, tr_hash, packet_id=packet_id, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    pl = _make_point_listen(ep_id, packet_id, tr_hash, audio_sha, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    obj_sha, _, _, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_bytes,
            'extract.json': _json_bytes(pkt),
            'point-listen.json': _json_bytes(pl),
        },
    )
    return library / 'objects' / obj_sha, audio_sha, tr_hash


def test_single_aligned_episode_marks_complete_and_exits_zero(tmp_path, capsys):
    library = tmp_path / 'library-aligned'
    ep_dir, _, tr_hash = _build_aligned_episode(library)

    rec = inventory.inventory_episode_dir(ep_dir)
    assert rec['complete'] is True
    assert rec['can_mark_complete'] is True
    assert rec['state'] == 'aligned'
    assert rec['transcript_hash'] == tr_hash
    assert rec['aligned_packet_id'] == 'pkt-aligned'
    assert rec['message'] is None

    rc = inventory.main([str(ep_dir), '--json'])
    captured = capsys.readouterr()
    assert rc == 0
    assert captured.err == ''
    parsed = json.loads(captured.out)
    assert parsed['complete'] is True
    assert parsed['can_mark_complete'] is True
    assert parsed['state'] == 'aligned'

    proc = subprocess.run(
        [sys.executable, str(_REPO_ROOT / 'scripts' / 'shengjian_sidecar_inventory.py'), str(ep_dir), '--json'],
        cwd=str(_REPO_ROOT),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0
    sub_json = json.loads(proc.stdout)
    assert sub_json['complete'] is True
    assert sub_json['can_mark_complete'] is True


def test_extract_and_pl_matching_each_other_but_mismatched_to_transcript_body_cannot_mark_complete(tmp_path, capsys):
    library = tmp_path / 'library-fake-complete'
    ep_dir, audio_sha, h_old = _build_aligned_episode(library, ep_id='ep-fake-complete', packet_id='pkt-old')

    # First confirm this exact fixture exits 0 before mutating transcript body.
    assert inventory.main([str(ep_dir)]) == 0
    capsys.readouterr()

    # Now swap ONLY transcript_zh.json body, keeping extract.json & point-listen.json byte-identical.
    _, tr_new_bytes, h_new = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    assert h_new != h_old
    (ep_dir / 'transcript_zh.json').write_bytes(tr_new_bytes)

    rec = inventory.inventory_episode_dir(ep_dir)
    assert rec['can_mark_complete'] is False
    assert rec['complete'] is False
    assert rec['state'] == 'extract_stale_or_mismatch'
    assert rec['transcript_hash'] == h_new
    assert rec['reason'] == 'extract_hash_mismatch'
    assert rec['message'] == studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR

    rc = inventory.main([str(ep_dir), '--json'])
    captured = capsys.readouterr()
    assert rc == 2
    assert studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR in captured.err
    payload = json.loads(captured.out)
    assert payload['complete'] is False
    assert payload['can_mark_complete'] is False
    assert payload['transcript_hash'] == h_new
    assert payload['reason'] == 'extract_hash_mismatch'
    assert studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR in payload['message']

    batch = inventory.inventory_batch([ep_dir])
    assert batch['complete'] == []
    assert batch['buckets']['complete'] == []
    assert batch['buckets']['extract_stale_or_mismatch'] == [str(ep_dir)]


def test_ready_deep_without_point_listen_never_marks_complete_even_when_pl_not_required(tmp_path, capsys):
    library = tmp_path / 'library-no-pl'
    ep_id = 'ep-no-pl'
    audio_bytes = b'audio-no-pl'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_bytes, tr_hash = _make_transcript(audio_sha256=audio_sha)
    pkt = _make_deep_packet(ep_id, tr_hash, packet_id='pkt-ready-no-pl')
    obj_sha, _, _, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_bytes,
            'extract.json': _json_bytes(pkt),
        },
    )
    ep_dir = library / 'objects' / obj_sha

    rec_default = inventory.inventory_episode_dir(ep_dir)
    assert rec_default['state'] == 'missing'
    assert rec_default['can_mark_complete'] is False
    assert rec_default['complete'] is False
    assert rec_default['reason'] == 'missing_point_listen'
    assert rec_default['message'] == '侧车尚未就绪，不得记为已齐（missing_point_listen）'

    rc_default = inventory.main([str(ep_dir)])
    err_default = capsys.readouterr().err
    assert rc_default == 2
    assert '侧车尚未就绪，不得记为已齐（missing_point_listen）' in err_default

    # Even with --no-require-point-listen (classifier returns state == 'aligned'), exit must refuse completion.
    rec_relaxed = inventory.inventory_episode_dir(ep_dir, require_point_listen=False)
    assert rec_relaxed['state'] == 'aligned'
    assert rec_relaxed['can_mark_complete'] is False
    assert rec_relaxed['complete'] is False
    assert 'missing_point_listen' in rec_relaxed['message']

    rc_relaxed = inventory.main([str(ep_dir), '--no-require-point-listen'])
    err_relaxed = capsys.readouterr().err
    assert rc_relaxed == 2
    assert 'missing_point_listen' in err_relaxed

    rc_batch = inventory.main(['--batch', '--no-require-point-listen', '--require-complete', str(ep_dir)])
    captured_batch = capsys.readouterr()
    assert rc_batch == 2
    batch_json = json.loads(captured_batch.out)
    assert batch_json['all_complete'] is False
    assert batch_json['buckets']['complete'] == []
    assert batch_json['buckets']['aligned_without_point_listen'] == [str(ep_dir)]


def test_stale_and_missing_episodes_report_normalized_message_and_nonzero(tmp_path, capsys):
    # Scenario A: stale extract
    lib_stale = tmp_path / 'lib-stale'
    ep_stale = 'ep-stale'
    audio_bytes = b'audio-stale'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_bytes, tr_hash = _make_transcript(audio_sha256=audio_sha)
    stale_pkt = _make_deep_packet(
        ep_stale, tr_hash, packet_id='pkt-stale', status='stale', stale_reason='transcript_hash_changed'
    )
    stale_sha, _, _, _ = _make_library_episode(
        lib_stale,
        ep_stale,
        audio_bytes=audio_bytes,
        extra_files={'transcript_zh.json': tr_bytes, 'extract.json': _json_bytes(stale_pkt)},
    )
    stale_dir = lib_stale / 'objects' / stale_sha
    rec_stale = inventory.inventory_episode_dir(stale_dir)
    assert rec_stale['can_mark_complete'] is False
    assert rec_stale['state'] == 'extract_stale_or_mismatch'
    assert studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR in rec_stale['message']
    assert inventory.main([str(stale_dir)]) == 2
    assert studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR in capsys.readouterr().err

    # Scenario B1: missing transcript_zh.json
    lib_missing_tr = tmp_path / 'lib-missing-tr'
    missing_sha, _, _, _ = _make_library_episode(lib_missing_tr, 'ep-missing-tr', audio_bytes=b'audio-m1')
    missing_dir = lib_missing_tr / 'objects' / missing_sha
    rec_missing_tr = inventory.inventory_episode_dir(missing_dir)
    assert rec_missing_tr['can_mark_complete'] is False
    assert rec_missing_tr['state'] == 'missing'
    assert '侧车尚未就绪，不得记为已齐（missing_transcript）' in rec_missing_tr['message']
    assert inventory.main([str(missing_dir)]) == 2
    assert 'missing_transcript' in capsys.readouterr().err

    # Scenario B2: transcript only, missing extract
    lib_missing_ext = tmp_path / 'lib-missing-ext'
    audio_m2 = b'audio-m2'
    sha_m2 = original_pending.digest(audio_m2)
    _, tr_m2, _ = _make_transcript(audio_sha256=sha_m2)
    ext_sha, _, _, _ = _make_library_episode(
        lib_missing_ext,
        'ep-missing-ext',
        audio_bytes=audio_m2,
        extra_files={'transcript_zh.json': tr_m2},
    )
    missing_ext_dir = lib_missing_ext / 'objects' / ext_sha
    rec_missing_ext = inventory.inventory_episode_dir(missing_ext_dir)
    assert rec_missing_ext['can_mark_complete'] is False
    assert rec_missing_ext['state'] == 'missing'
    assert '侧车尚未就绪，不得记为已齐（missing_deep_extract）' in rec_missing_ext['message']
    assert inventory.main([str(missing_ext_dir)]) == 2
    assert 'missing_deep_extract' in capsys.readouterr().err


def test_batch_inventory_summary_and_require_complete_exit_codes(tmp_path, capsys, monkeypatch):
    lib_mixed = tmp_path / 'library-mixed'

    # 1) aligned
    a_sha = original_pending.digest(b'audio-1')
    _, tr_1, h_1 = _make_transcript(audio_sha256=a_sha)
    _, _, row_1, dir_1 = _seed_object_dir(
        lib_mixed,
        'ep-1',
        audio_bytes=b'audio-1',
        extra_files={
            'transcript_zh.json': tr_1,
            'extract.json': _json_bytes(_make_deep_packet('ep-1', h_1, packet_id='pkt-1')),
            'point-listen.json': _json_bytes(_make_point_listen('ep-1', 'pkt-1', h_1, a_sha)),
        },
    )

    # 2) fake complete (extract & PL match h_old, transcript body is h_new)
    a_sha2 = original_pending.digest(b'audio-2')
    _, _, h_old2 = _make_transcript(audio_sha256=a_sha2, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    _, tr_new2, _ = _make_transcript(audio_sha256=a_sha2, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    _, _, row_2, dir_2 = _seed_object_dir(
        lib_mixed,
        'ep-2',
        audio_bytes=b'audio-2',
        extra_files={
            'transcript_zh.json': tr_new2,
            'extract.json': _json_bytes(_make_deep_packet('ep-2', h_old2, packet_id='pkt-2')),
            'point-listen.json': _json_bytes(_make_point_listen('ep-2', 'pkt-2', h_old2, a_sha2)),
        },
    )

    # 3) missing PL
    a_sha3 = original_pending.digest(b'audio-3')
    _, tr_3, h_3 = _make_transcript(audio_sha256=a_sha3)
    _, _, row_3, dir_3 = _seed_object_dir(
        lib_mixed,
        'ep-3',
        audio_bytes=b'audio-3',
        extra_files={
            'transcript_zh.json': tr_3,
            'extract.json': _json_bytes(_make_deep_packet('ep-3', h_3, packet_id='pkt-3')),
        },
    )

    _write_json(
        lib_mixed / 'library.json',
        {'schema': publisher.LIBRARY_SCHEMA, 'generation': 1, 'episodes': [row_1, row_2, row_3]},
    )

    # Non-strict batch via --batch
    assert inventory.main(['--batch', str(dir_1), str(dir_2), str(dir_3)]) == 0
    out_batch = json.loads(capsys.readouterr().out)
    assert out_batch['mode'] == 'batch'
    assert out_batch['total'] == 3
    assert out_batch['complete_count'] == 1
    assert out_batch['incomplete_count'] == 2
    assert out_batch['all_complete'] is False
    assert out_batch['complete'] == [str(dir_1)]
    assert out_batch['incomplete'] == [str(dir_2), str(dir_3)]
    assert out_batch['buckets'] == {
        'complete': [str(dir_1)],
        'extract_stale_or_mismatch': [str(dir_2)],
        'missing': [str(dir_3)],
        'aligned_without_point_listen': [],
    }

    # Non-strict & strict via --library-root
    assert inventory.main(['--library-root', str(lib_mixed)]) == 0
    out_lib = json.loads(capsys.readouterr().out)
    assert out_lib == out_batch

    assert inventory.main(['--library-root', str(lib_mixed), '--require-complete']) == 2
    cap_req = capsys.readouterr()
    assert studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR in cap_req.err
    assert 'missing_point_listen' in cap_req.err

    # All-complete batch with --require-complete -> exit 0
    lib_ok = tmp_path / 'library-all-ok'
    ep_ok, _, _ = _build_aligned_episode(lib_ok, ep_id='ep-ok')
    assert inventory.main(['--library-root', str(lib_ok), '--require-complete']) == 0
    out_ok = json.loads(capsys.readouterr().out)
    assert out_ok['all_complete'] is True
    assert out_ok['complete'] == [str(ep_ok)]

    # Legal empty library (episodes/ empty + .DS_Store ignored): exit 0 non-strict, exit 2 strict
    lib_empty = tmp_path / 'library-empty'
    (lib_empty / 'episodes').mkdir(parents=True)
    (lib_empty / 'episodes' / '.DS_Store').write_bytes(b'mac-junk')
    assert inventory.main(['--library-root', str(lib_empty)]) == 0
    out_empty = json.loads(capsys.readouterr().out)
    assert out_empty['total'] == 0
    assert out_empty['all_complete'] is False
    assert inventory.main(['--library-root', str(lib_empty), '--require-complete']) == 2
    capsys.readouterr()

    # MF-4: unexpected non-complete state falls back to missing bucket so sum(buckets) == total
    monkeypatch.setattr(
        studio_sidecars,
        'classify_episode_dir_alignment',
        lambda *a, **kw: {
            'state': 'unexpected_future_state',
            'can_mark_complete': False,
            'transcript_hash': None,
            'aligned_packet_id': None,
            'reason': 'future_reason',
            'message': None,
        },
    )
    fallback_batch = inventory.inventory_batch([dir_1])
    assert fallback_batch['total'] == 1
    assert sum(len(v) for v in fallback_batch['buckets'].values()) == fallback_batch['total']
    assert fallback_batch['buckets']['missing'] == [str(dir_1)]


def test_inventory_exit_delegates_to_classify_episode_dir_alignment_and_strict_bool(tmp_path, monkeypatch, capsys):
    lib = tmp_path / 'library-spy'
    ep_dir, _, _ = _build_aligned_episode(lib, ep_id='ep-spy')

    # Use relative path + duplicate trailing slash to prove no early .resolve() and lexical dedup.
    rel_dir = ep_dir.relative_to(tmp_path)
    monkeypatch.chdir(tmp_path)

    real_classify = studio_sidecars.classify_episode_dir_alignment
    calls: list[dict] = []

    def spy_classify(episode_dir, **kwargs):
        calls.append({'episode_dir': episode_dir, 'kwargs': kwargs})
        return real_classify(episode_dir, **kwargs)

    monkeypatch.setattr(studio_sidecars, 'classify_episode_dir_alignment', spy_classify)

    # Single episode with relative path
    rc_single = inventory.main(
        [
            str(rel_dir),
            '--episode-id',
            'ep-spy',
            '--duration-sec',
            '10.0',
            '--no-require-point-listen',
        ]
    )
    capsys.readouterr()
    assert rc_single == 0
    assert len(calls) == 1
    assert isinstance(calls[0]['episode_dir'], Path)
    assert str(calls[0]['episode_dir']) == str(rel_dir)
    assert not calls[0]['episode_dir'].is_absolute()
    assert calls[0]['kwargs']['episode_id'] == 'ep-spy'
    assert calls[0]['kwargs']['duration_sec'] == 10.0
    assert calls[0]['kwargs']['require_point_listen'] is False

    # Batch with duplicate trailing slash -> deduplicated to 1 call
    calls.clear()
    rc_batch = inventory.main(['--batch', f'{rel_dir}/', str(rel_dir)])
    capsys.readouterr()
    assert rc_batch == 0
    assert len(calls) == 1
    assert str(calls[0]['episode_dir']) == str(rel_dir)

    # Real aligned fixture turns incomplete if spy overrides can_mark_complete=False
    monkeypatch.setattr(
        studio_sidecars,
        'classify_episode_dir_alignment',
        lambda *a, **kw: {**real_classify(*a, **kw), 'can_mark_complete': False},
    )
    assert inventory.main([str(rel_dir)]) == 2
    capsys.readouterr()

    # MF-1 / MF-A1: non-bool truthy/falsy strings, ints, None must NEVER count as complete even if state=='aligned'
    for bad_flag in ('false', 'true', 1, None):
        monkeypatch.setattr(
            studio_sidecars,
            'classify_episode_dir_alignment',
            lambda *a, bf=bad_flag, **kw: {
                'state': 'aligned',
                'can_mark_complete': bf,
                'transcript_hash': 'a' * 16,
                'aligned_packet_id': 'pkt-1',
                'reason': 'strict_bool_test',
                'message': None,
            },
        )
        rec = inventory.inventory_episode_dir(rel_dir)
        assert rec['complete'] is False
        assert rec['can_mark_complete'] is False
        assert rec['reason'] == 'strict_bool_test'
        assert rec['message'] is not None

        assert inventory.main([str(rel_dir)]) == 2
        assert 'strict_bool_test' in capsys.readouterr().err

        assert inventory.main(['--batch', '--require-complete', str(rel_dir)]) == 2
        strict_out = capsys.readouterr()
        assert 'strict_bool_test' in strict_out.err
        strict_json = json.loads(strict_out.out)
        assert strict_json['all_complete'] is False
        assert strict_json['buckets']['aligned_without_point_listen'] == [str(rel_dir)]


def test_symlink_and_library_root_security_fail_closed_and_read_only(tmp_path, capsys):
    lib = tmp_path / 'library-ro'
    ep_dir, _, _ = _build_aligned_episode(lib, ep_id='ep-ro')
    before = _snapshot_tree(lib)

    # Valid run stays read-only
    assert inventory.main([str(ep_dir)]) == 0
    capsys.readouterr()
    assert _snapshot_tree(lib) == before

    # Symlink episode_dir fail-closed
    sym_ep = tmp_path / 'sym-ep'
    sym_ep.symlink_to(ep_dir)
    rec_sym = inventory.inventory_episode_dir(sym_ep)
    assert rec_sym['can_mark_complete'] is False
    assert rec_sym['state'] == 'extract_stale_or_mismatch'
    assert rec_sym['reason'] == 'invalid_episode_dir'
    assert inventory.main([str(sym_ep)]) == 2
    capsys.readouterr()
    assert _snapshot_tree(lib) == before

    # MF-3: corrupted library.json -> exit 2 in BOTH strict and non-strict modes, even with valid positional arg
    lib_corrupt = tmp_path / 'lib-corrupt'
    lib_corrupt.mkdir()
    (lib_corrupt / 'library.json').write_bytes(b'{bad json')
    for extra_flags in ([], ['--require-complete'], [str(ep_dir)]):
        assert inventory.main(['--library-root', str(lib_corrupt), *extra_flags]) == 2
        cap = capsys.readouterr()
        assert cap.out == ''
        assert cap.err != ''

    # MF-3: symlink library.json -> exit 2 in BOTH modes
    lib_sym_cat = tmp_path / 'lib-sym-cat'
    lib_sym_cat.mkdir()
    (lib_sym_cat / 'library.json').symlink_to(lib / 'library.json')
    for extra_flags in ([], ['--require-complete']):
        assert inventory.main(['--library-root', str(lib_sym_cat), *extra_flags]) == 2
        cap = capsys.readouterr()
        assert cap.out == ''
        assert cap.err != ''

    # MF-2 / MF-A2: '..' path traversal in media_revision.path -> exit 2 in BOTH modes
    lib_escape = tmp_path / 'lib-escape'
    lib_escape.mkdir()
    _write_json(
        lib_escape / 'library.json',
        {
            'schema': publisher.LIBRARY_SCHEMA,
            'generation': 1,
            'episodes': [{'id': 'ep-x', 'media_revision': {'path': '../library-ro/objects/' + ep_dir.name}}],
        },
    )
    for extra_flags in ([], ['--require-complete']):
        assert inventory.main(['--library-root', str(lib_escape), *extra_flags]) == 2
        cap = capsys.readouterr()
        assert cap.out == ''
        assert cap.err != ''

    # MF-2 / MF-A2: intermediate parent symlink (`objects` is symlink to lib/objects) -> exit 2 in BOTH modes
    lib_mid_sym = tmp_path / 'lib-mid-sym'
    lib_mid_sym.mkdir()
    (lib_mid_sym / 'objects').symlink_to(lib / 'objects')
    _write_json(
        lib_mid_sym / 'library.json',
        {
            'schema': publisher.LIBRARY_SCHEMA,
            'generation': 1,
            'episodes': [{'id': 'ep-ro', 'media_revision': {'path': f'objects/{ep_dir.name}'}}],
        },
    )
    for extra_flags in ([], ['--require-complete']):
        assert inventory.main(['--library-root', str(lib_mid_sym), *extra_flags]) == 2
        cap = capsys.readouterr()
        assert cap.out == ''
        assert cap.err != ''

    # MF-A2: invalid row alongside valid row must not be silently skipped
    lib_bad_row = tmp_path / 'lib-bad-row'
    ep_ok_dir, _, _ = _build_aligned_episode(lib_bad_row, ep_id='ep-ok')
    cat_ok = json.loads((lib_bad_row / 'library.json').read_text(encoding='utf-8'))
    cat_ok['episodes'].append('not-a-dict')
    _write_json(lib_bad_row / 'library.json', cat_ok)
    assert inventory.main(['--library-root', str(lib_bad_row)]) == 2
    assert capsys.readouterr().out == ''

    # MF-2: fallback id with unsafe '..' -> exit 2
    lib_bad_id = tmp_path / 'lib-bad-id'
    lib_bad_id.mkdir()
    _write_json(
        lib_bad_id / 'library.json',
        {'schema': publisher.LIBRARY_SCHEMA, 'generation': 1, 'episodes': [{'id': '../outside'}]},
    )
    assert inventory.main(['--library-root', str(lib_bad_id)]) == 2
    capsys.readouterr()

    # MF-2: no library.json and episodes/ itself is a symlink -> exit 2 (not return [])
    lib_ep_sym = tmp_path / 'lib-ep-sym'
    lib_ep_sym.mkdir()
    (lib_ep_sym / 'episodes').symlink_to(tmp_path)
    for extra_flags in ([], ['--require-complete']):
        assert inventory.main(['--library-root', str(lib_ep_sym), *extra_flags]) == 2
        assert capsys.readouterr().out == ''

    # SF-1: no library.json, episodes/ has a broken symlink -> discovered and fail-closed
    lib_broken = tmp_path / 'lib-broken-child'
    (lib_broken / 'episodes').mkdir(parents=True)
    (lib_broken / 'episodes' / 'ep-broken').symlink_to(tmp_path / 'does-not-exist')
    assert inventory.main(['--library-root', str(lib_broken), '--require-complete']) == 2
    out_broken = json.loads(capsys.readouterr().out)
    assert out_broken['total'] == 1
    assert out_broken['incomplete_count'] == 1


def test_cli_argument_validation_and_conflict_rejection(tmp_path, capsys):
    ep = tmp_path / 'ep1'
    ep.mkdir()

    # No targets
    assert inventory.main([]) == 2
    assert capsys.readouterr().err != ''

    # Batch + single-episode override flags
    assert inventory.main(['--batch', str(ep), '--episode-id', 'ep1']) == 2
    assert capsys.readouterr().err != ''

    assert inventory.main(['--library-root', str(tmp_path), '--audio-sha256', 'a' * 64]) == 2
    assert capsys.readouterr().err != ''

    assert inventory.main(['--batch', str(ep), '--duration-sec', '12.0']) == 2
    assert capsys.readouterr().err != ''

    # SF-4: argparse error returns int 2
    assert inventory.main(['--nonexistent-flag']) == 2
    capsys.readouterr()
