"""Regression tests for sidecar transcript_hash alignment honesty (inventory & incremental backfill)."""
from __future__ import annotations

import hashlib
import json
import re
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))

import studio_backfill_sidecars as backfill
import studio_extract
import studio_original_pending as original_pending
import studio_publish_icloud as publisher
import studio_sidecars

_LINE_1_OLD = '第一段旧中文译稿内容足够长'
_LINE_2_OLD = '第二段旧中文译稿内容足够长'
_LINE_1_NEW = '第一段修订后中文译稿内容足够长'
_LINE_2_NEW = '第二段修订后中文译稿内容足够长'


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


def _make_library_episode(
    library: Path,
    ep_id: str,
    *,
    audio_bytes: bytes = b'synthetic-mp3-audio-bytes',
    duration_sec: float = 10.0,
    extra_files: dict[str, bytes] | None = None,
) -> tuple[str, dict, str, str]:
    library.mkdir(parents=True, exist_ok=True)
    stage = library / '.tmp-seed'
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
    stage.rename(obj_dir)
    rev = {
        'sha256': sha,
        'path': f'objects/{sha}',
        'previous_path': '',
        'resume_policy': 'reset_unmapped',
        'files': files,
    }
    catalog = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 1,
        'episodes': [
            {
                'id': ep_id,
                'title': f'中文标题：{ep_id}',
                'created_at': '2026-12-01T00:00:00+00:00',
                'duration_sec': duration_sec,
                'source_job_id': ep_id,
                'file': 'output.mp3',
                'media_revision': rev,
            }
        ],
    }
    listing = library / 'library.json'
    _write_json(listing, catalog)
    catalog_sha = original_pending.digest(listing.read_bytes())
    audio_sha = files['output.mp3']
    return sha, rev, catalog_sha, audio_sha


def test_baseline_sidecar_validators_pass_on_mismatched_body_hash():
    """Baseline control: existing validators only cross-check extract <-> PL and miss body hash drift."""
    ep_id = 'ep-hash-blindspot'
    audio_sha = 'a' * 64
    _, _, h_old = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    _, tr_new_bytes, h_new = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    assert h_old != h_new

    old_pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-old')
    old_pl = _make_point_listen(ep_id, 'pkt-old', h_old, audio_sha)

    tr_summary = studio_sidecars.validate_transcript_zh(tr_new_bytes, expected_audio_sha256=audio_sha)
    assert tr_summary['transcript_hash'] == h_new
    ext_info = studio_sidecars.validate_extract_packet(_json_bytes(old_pkt), episode_id=ep_id)
    assert ext_info['is_deep_ready'] is True
    pl_info = studio_sidecars.validate_point_listen(
        _json_bytes(old_pl),
        episode_id=ep_id,
        audio_sha256=audio_sha,
        duration_sec=10.0,
        extract_packets=[old_pkt],
    )
    assert pl_info['qualified_count'] == 2


def test_aligned_hashes_without_sentence_validation_cannot_mark_complete():
    ep_id = 'ep-aligned'
    audio_sha = 'b' * 64
    h1 = studio_sidecars.compute_transcript_hash(f'{_LINE_1_NEW}\n{_LINE_2_NEW}')
    pkt = _make_deep_packet(ep_id, h1.upper() + '0' * 48, packet_id='pkt-aligned', line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    pl = _make_point_listen(ep_id, 'pkt-aligned', h1, audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)

    res = studio_sidecars.classify_sidecar_transcript_alignment(h1, [pkt], pl)
    assert res['state'] == 'aligned'
    assert res['can_mark_complete'] is False
    assert res['aligned_packet_id'] == 'pkt-aligned'
    assert res['message'] is None

    asserted = studio_sidecars.assert_sidecar_transcript_alignment(h1, [pkt], pl)
    assert asserted['can_mark_complete'] is False


def test_alignment_classifier_rejects_mismatched_ready_extract_and_pl():
    ep_id = 'ep-mismatch-cls'
    audio_sha = 'a' * 64
    h_old = studio_sidecars.compute_transcript_hash(f'{_LINE_1_OLD}\n{_LINE_2_OLD}')
    h_new = studio_sidecars.compute_transcript_hash(f'{_LINE_1_NEW}\n{_LINE_2_NEW}')
    old_pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-old')
    old_pl = _make_point_listen(ep_id, 'pkt-old', h_old, audio_sha)

    res = studio_sidecars.classify_sidecar_transcript_alignment(h_new, [old_pkt], old_pl)
    assert res['state'] == 'extract_stale_or_mismatch'
    assert res['can_mark_complete'] is False
    assert res['message'] == studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR

    with pytest.raises(
        studio_sidecars.SidecarError,
        match=re.escape(studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR),
    ):
        studio_sidecars.assert_sidecar_transcript_alignment(h_new, [old_pkt], old_pl)


def test_preserve_on_hash_change_and_missing_hash_marks_stale(tmp_path):
    ep_id = 'ep-preserve-stale'
    h_old = studio_sidecars.compute_transcript_hash(f'{_LINE_1_OLD}\n{_LINE_2_OLD}')
    h_new = studio_sidecars.compute_transcript_hash(f'{_LINE_1_NEW}\n{_LINE_2_NEW}')

    ep_dir = tmp_path / ep_id
    ep_dir.mkdir()
    _write_json(ep_dir / 'extract.json', _make_deep_packet(ep_id, h_old, packet_id='pkt-1'))
    updated = studio_extract.preserve_extract_files_on_republish(ep_dir, new_transcript_hash=h_new)
    assert updated['extract.json']['status'] == 'stale'
    assert updated['extract.json']['stale_reason'] == 'transcript_hash_changed'

    cls = studio_sidecars.classify_sidecar_transcript_alignment(h_new, [updated['extract.json']], None)
    assert cls['state'] == 'extract_stale_or_mismatch'
    assert cls['can_mark_complete'] is False

    # S1: missing or malformed transcript_hash on ready deep packet
    for bad_hash in (None, '', 'not-valid-hex'):
        sub_dir = tmp_path / f'bad-{bad_hash}'
        sub_dir.mkdir()
        _write_json(sub_dir / 'extract.json', _make_deep_packet(ep_id, bad_hash, packet_id='pkt-bad'))
        _write_json(
            sub_dir / 'extract.live.json',
            _make_deep_packet(ep_id, bad_hash, packet_id='pkt-light', mode='light'),
        )
        # Default mark_missing_hash_stale=False preserves legacy behavior (falsy hash stays ready).
        unchanged = studio_extract.preserve_extract_on_republish(
            sub_dir, new_transcript_hash=h_new, filename='extract.json'
        )
        if not bad_hash:
            assert unchanged['status'] == 'ready'
        else:
            assert unchanged['status'] == 'stale'

        # mark_missing_hash_stale=True marks ready deep stale, ignores light packet.
        marked = studio_extract.preserve_extract_files_on_republish(
            sub_dir, new_transcript_hash=h_new, mark_missing_hash_stale=True
        )
        assert marked['extract.json']['status'] == 'stale'
        assert marked['extract.json']['stale_reason'] == 'transcript_hash_changed'
        assert marked['extract.live.json']['status'] == 'ready'


def test_missing_states_and_require_point_listen_completion_flag():
    ep_id = 'ep-missing-states'
    h1 = studio_sidecars.compute_transcript_hash(f'{_LINE_1_OLD}\n{_LINE_2_OLD}')
    light_pkt = _make_deep_packet(ep_id, h1, packet_id='pkt-light', mode='light')
    ready_pkt = _make_deep_packet(ep_id, h1, packet_id='pkt-ready')
    orphan_pl = _make_point_listen(ep_id, 'pkt-ready', h1, 'c' * 64)

    empty = studio_sidecars.classify_sidecar_transcript_alignment(h1, [], None)
    assert empty['state'] == 'missing'
    assert empty['can_mark_complete'] is False
    with pytest.raises(studio_sidecars.SidecarError, match='missing_deep_extract'):
        studio_sidecars.assert_sidecar_transcript_alignment(h1, [], None)

    light_only = studio_sidecars.classify_sidecar_transcript_alignment(h1, [light_pkt], None)
    assert light_only['state'] == 'missing'
    assert light_only['can_mark_complete'] is False

    # M2: default require_point_listen=True refuses marking complete when PL is absent.
    no_pl_default = studio_sidecars.classify_sidecar_transcript_alignment(h1, [ready_pkt], None)
    assert no_pl_default['state'] == 'missing'
    assert no_pl_default['reason'] == 'missing_point_listen'
    assert no_pl_default['can_mark_complete'] is False
    with pytest.raises(studio_sidecars.SidecarError, match='missing_point_listen'):
        studio_sidecars.assert_sidecar_transcript_alignment(h1, [ready_pkt], None)

    # Astra M2: require_point_listen=False verifies extract alignment only, never can_mark_complete=True without PL.
    extract_only = studio_sidecars.classify_sidecar_transcript_alignment(
        h1, [ready_pkt], None, require_point_listen=False
    )
    assert extract_only['state'] == 'aligned'
    assert extract_only['can_mark_complete'] is False

    orphan = studio_sidecars.classify_sidecar_transcript_alignment(h1, [light_pkt], orphan_pl)
    assert orphan['state'] == 'extract_stale_or_mismatch'
    assert orphan['can_mark_complete'] is False


@pytest.mark.parametrize('swap_order', [False, True], ids=['normal-order', 'swapped-order'])
def test_dual_extract_packet_mixed_states_order_independent(swap_order):
    ep_id = 'ep-dual'
    audio_sha = 'd' * 64
    h_old = studio_sidecars.compute_transcript_hash(f'{_LINE_1_OLD}\n{_LINE_2_OLD}')
    h_new = studio_sidecars.compute_transcript_hash(f'{_LINE_1_NEW}\n{_LINE_2_NEW}')

    ready_new = _make_deep_packet(ep_id, h_new, packet_id='pkt-new', line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    stale_old = _make_deep_packet(
        ep_id, h_old, packet_id='pkt-old', status='stale', stale_reason='transcript_hash_changed'
    )
    ready_old = _make_deep_packet(ep_id, h_old, packet_id='pkt-old-ready', status='ready')
    pl_new = _make_point_listen(ep_id, 'pkt-new', h_new, audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    pl_stale = _make_point_listen(ep_id, 'pkt-old', h_old, audio_sha)

    def _pair(a: dict, b: dict) -> list[dict]:
        return [b, a] if swap_order else [a, b]

    # 1) ready(H_new) + stale(H_old) + PL bound to ready(H_new) -> aligned
    ok = studio_sidecars.classify_sidecar_transcript_alignment(h_new, _pair(ready_new, stale_old), pl_new)
    assert ok['state'] == 'aligned'
    assert ok['can_mark_complete'] is False
    assert ok['aligned_packet_id'] == 'pkt-new'

    # 2) ready(H_new) + unmarked ready(H_old) -> blocked
    bad_ready = studio_sidecars.classify_sidecar_transcript_alignment(h_new, _pair(ready_new, ready_old), pl_new)
    assert bad_ready['state'] == 'extract_stale_or_mismatch'
    assert bad_ready['can_mark_complete'] is False

    # 3) ready(H_new) + stale(H_old) + PL bound to stale(H_old) -> blocked
    bad_pl = studio_sidecars.classify_sidecar_transcript_alignment(h_new, _pair(ready_new, stale_old), pl_stale)
    assert bad_pl['state'] == 'extract_stale_or_mismatch'
    assert bad_pl['can_mark_complete'] is False

    # 4) stale only -> extract_stale_or_mismatch
    stale_only = studio_sidecars.classify_sidecar_transcript_alignment(h_new, [stale_old], None)
    assert stale_only['state'] == 'extract_stale_or_mismatch'
    assert stale_only['reason'] == 'extract_stale'
    assert stale_only['can_mark_complete'] is False


@pytest.fixture
def axis_retiming(tmp_path):
    ep_id = 'ep-axis-retime'
    library = tmp_path / 'library'
    audio_bytes = b'audio-axis-retime'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_bytes, h_body = _make_transcript(audio_sha256=audio_sha, t1=(0.0, 1.5), t2=(2.0, 3.5))
    pkt = _make_deep_packet(ep_id, h_body, packet_id='pkt-axis')
    pl = _make_point_listen(ep_id, 'pkt-axis', h_body, audio_sha)
    pl_bytes = _json_bytes(pl)

    _, _, cat_sha, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_bytes,
            'extract.json': _json_bytes(pkt),
            'point-listen.json': pl_bytes,
        },
    )

    # Retime t_start/t_end only; Chinese text & body hash remain identical.
    retimed, retimed_bytes, h_retimed = _make_transcript(audio_sha256=audio_sha, t1=(0.2, 1.7), t2=(2.1, 3.8))
    assert h_retimed == h_body
    return library, ep_id, cat_sha, retimed, retimed_bytes, pl


def test_axis_only_retiming_same_body_hash_rejects_inherited_point_listen(axis_retiming):
    library, ep_id, cat_sha, _, retimed_bytes, _ = axis_retiming
    before = _snapshot_tree(library)
    with pytest.raises(studio_sidecars.SidecarError, match='^点段未绑定成片译稿句子$'):
        backfill.apply_incremental_backfill(
            library,
            expected_catalog_sha256=cat_sha,
            target_sidecars={ep_id: {'transcript_zh.json': retimed_bytes}},
        )
    assert _snapshot_tree(library) == before


def test_axis_only_retiming_with_explicit_bound_point_listen_preserves_ready_extract(axis_retiming):
    library, ep_id, cat_sha, retimed, retimed_bytes, pl = axis_retiming
    for row, segment in zip(pl['viewpoints'], retimed['segments'], strict=True):
        row.update(t_start=segment['t_start'], t_end=segment['t_end'])
    pl_bytes = _json_bytes(pl)

    res = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=cat_sha,
        target_sidecars={ep_id: {'transcript_zh.json': retimed_bytes, 'point-listen.json': pl_bytes}},
    )
    assert res['changed'] is True

    listing = json.loads((library / 'library.json').read_bytes())
    new_dir = library / listing['episodes'][0]['media_revision']['path']
    updated_ext = json.loads((new_dir / 'extract.json').read_text(encoding='utf-8'))
    assert updated_ext['status'] == 'ready'
    assert updated_ext.get('stale_reason') is None
    assert updated_ext['transcript_hash'] == pl['transcript_hash']
    assert (new_dir / 'point-listen.json').read_bytes() == pl_bytes
    cls = studio_sidecars.classify_episode_dir_alignment(new_dir, require_point_listen=True)
    assert cls['state'] == 'aligned'
    assert cls['can_mark_complete'] is True


def test_incremental_backfill_new_transcript_auto_stales_extract_and_strips_point_listen(tmp_path):
    ep_id = 'ep-auto-stale'
    library = tmp_path / 'library'
    audio_bytes = b'audio-auto-stale'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_old_bytes, h_old = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-old')
    live_pkt = _make_deep_packet(ep_id, None, packet_id='pkt-live-no-hash')
    pl_bytes = _json_bytes(_make_point_listen(ep_id, 'pkt-old', h_old, audio_sha))

    _, _, cat_sha, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_old_bytes,
            'extract.json': _json_bytes(pkt),
            'extract.live.json': _json_bytes(live_pkt),
            'point-listen.json': pl_bytes,
        },
    )

    _, tr_new_bytes, _ = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    res = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=cat_sha,
        target_sidecars={ep_id: {'transcript_zh.json': tr_new_bytes}},
    )
    assert res['changed'] is True

    listing = json.loads((library / 'library.json').read_bytes())
    new_dir = library / listing['episodes'][0]['media_revision']['path']
    for ext_name in ('extract.json', 'extract.live.json'):
        ext_obj = json.loads((new_dir / ext_name).read_text(encoding='utf-8'))
        assert ext_obj['status'] == 'stale'
        assert ext_obj['stale_reason'] == 'transcript_hash_changed'
    assert not (new_dir / 'point-listen.json').exists()

    cls = studio_sidecars.classify_episode_dir_alignment(new_dir, require_point_listen=True)
    assert cls['state'] == 'extract_stale_or_mismatch'
    assert cls['can_mark_complete'] is False


def test_incremental_backfill_rejects_explicit_mismatched_ready_extract(tmp_path):
    ep_id = 'ep-reject-explicit-ready'
    library = tmp_path / 'library'
    audio_bytes = b'audio-reject-ready'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_old_bytes, h_old = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    old_pkt_bytes = _json_bytes(_make_deep_packet(ep_id, h_old, packet_id='pkt-old'))

    old_sha, _, cat_sha, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={'transcript_zh.json': tr_old_bytes},
    )
    before_listing = (library / 'library.json').read_bytes()
    before_old_obj = _snapshot_tree(library / 'objects' / old_sha)
    before_obj_names = {p.name for p in (library / 'objects').iterdir()}

    _, tr_new_bytes, _ = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    with pytest.raises(backfill.BackfillError) as exc_info:
        backfill.apply_incremental_backfill(
            library,
            expected_catalog_sha256=cat_sha,
            target_sidecars={
                ep_id: {
                    'transcript_zh.json': tr_new_bytes,
                    'extract.json': old_pkt_bytes,
                }
            },
        )
    assert str(exc_info.value) == studio_sidecars.INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR
    assert (library / 'library.json').read_bytes() == before_listing
    assert _snapshot_tree(library / 'objects' / old_sha) == before_old_obj
    assert {p.name for p in (library / 'objects').iterdir()} == before_obj_names


def test_incremental_backfill_explicit_stale_reextracted_and_same_id_pl_strip(tmp_path):
    ep_id = 'ep-choices'
    library = tmp_path / 'library'
    audio_bytes = b'audio-choices'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_old_bytes, h_old = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_OLD, line2=_LINE_2_OLD)
    _, tr_new_bytes, h_new = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)

    old_ready_pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-shared')
    old_stale_pkt = _make_deep_packet(
        ep_id, h_old, packet_id='pkt-shared', status='stale', stale_reason='transcript_hash_changed'
    )
    old_pl = _make_point_listen(ep_id, 'pkt-shared', h_old, audio_sha)

    _, _, cat_sha, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_old_bytes,
            'extract.json': _json_bytes(old_ready_pkt),
            'point-listen.json': _json_bytes(old_pl),
        },
    )

    # Choice B1: new_tr + explicit stale extract -> succeeds, strips inherited PL, not complete.
    res_b1 = backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=cat_sha,
        target_sidecars={
            ep_id: {
                'transcript_zh.json': tr_new_bytes,
                'extract.json': _json_bytes(old_stale_pkt),
            }
        },
    )
    listing_b1 = json.loads((library / 'library.json').read_bytes())
    dir_b1 = library / listing_b1['episodes'][0]['media_revision']['path']
    assert not (dir_b1 / 'point-listen.json').exists()
    assert studio_sidecars.classify_episode_dir_alignment(dir_b1)['state'] == 'extract_stale_or_mismatch'

    # Choice B2: only passing stale extract on directory with preexisting new_tr + old_ready + old_pl.
    library_b2 = tmp_path / 'library-b2'
    _, _, cat_b2, _ = _make_library_episode(
        library_b2,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_new_bytes,
            'extract.json': _json_bytes(old_ready_pkt),
            'point-listen.json': _json_bytes(old_pl),
        },
    )
    backfill.apply_incremental_backfill(
        library_b2,
        expected_catalog_sha256=cat_b2,
        target_sidecars={ep_id: {'extract.json': _json_bytes(old_stale_pkt)}},
    )
    dir_b2 = library_b2 / json.loads((library_b2 / 'library.json').read_bytes())['episodes'][0]['media_revision']['path']
    assert not (dir_b2 / 'point-listen.json').exists()
    assert studio_sidecars.classify_episode_dir_alignment(dir_b2)['state'] == 'extract_stale_or_mismatch'

    # Inherited PL with SAME packet_id as newly submitted extract but stale transcript_hash -> must strip PL.
    library_same_id = tmp_path / 'library-same-id'
    new_ready_same_id = _make_deep_packet(
        ep_id, h_new, packet_id='pkt-shared', line1=_LINE_1_NEW, line2=_LINE_2_NEW
    )
    _, _, cat_same_id, _ = _make_library_episode(
        library_same_id,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_old_bytes,
            'extract.json': _json_bytes(old_ready_pkt),
            'point-listen.json': _json_bytes(old_pl),
        },
    )
    backfill.apply_incremental_backfill(
        library_same_id,
        expected_catalog_sha256=cat_same_id,
        target_sidecars={
            ep_id: {
                'transcript_zh.json': tr_new_bytes,
                'extract.json': _json_bytes(new_ready_same_id),
            }
        },
    )
    dir_same_id = (
        library_same_id
        / json.loads((library_same_id / 'library.json').read_bytes())['episodes'][0]['media_revision']['path']
    )
    assert not (dir_same_id / 'point-listen.json').exists()
    cls_same_id = studio_sidecars.classify_episode_dir_alignment(dir_same_id, require_point_listen=True)
    assert cls_same_id['state'] == 'missing'
    assert cls_same_id['reason'] == 'missing_point_listen'
    assert cls_same_id['can_mark_complete'] is False

    # Choice A: re-extracted extract + aligned PL -> aligned & complete.
    new_pl = _make_point_listen(ep_id, 'pkt-shared', h_new, audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    backfill.apply_incremental_backfill(
        library,
        expected_catalog_sha256=res_b1['catalog_sha256'],
        target_sidecars={
            ep_id: {
                'extract.json': _json_bytes(new_ready_same_id),
                'point-listen.json': _json_bytes(new_pl),
            }
        },
    )
    dir_a = library / json.loads((library / 'library.json').read_bytes())['episodes'][0]['media_revision']['path']
    cls_a = studio_sidecars.classify_episode_dir_alignment(dir_a, require_point_listen=True)
    assert cls_a['state'] == 'aligned'
    assert cls_a['can_mark_complete'] is True


def test_incremental_backfill_blocks_attaching_pl_to_preexisting_mismatched_ready_extract(tmp_path):
    ep_id = 'ep-attach-old-pl'
    library = tmp_path / 'library'
    audio_bytes = b'audio-attach-pl'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_new_bytes, h_new = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    h_old = studio_sidecars.compute_transcript_hash(f'{_LINE_1_OLD}\n{_LINE_2_OLD}')
    assert h_old != h_new
    old_pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-old')
    old_pl_bytes = _json_bytes(_make_point_listen(ep_id, 'pkt-old', h_old, audio_sha))

    old_sha, _, cat_sha, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_new_bytes,
            'extract.json': _json_bytes(old_pkt),
        },
    )
    before_listing = (library / 'library.json').read_bytes()
    before_old_obj = _snapshot_tree(library / 'objects' / old_sha)
    before_obj_names = {p.name for p in (library / 'objects').iterdir()}

    with pytest.raises(backfill.BackfillError) as exc_info:
        backfill.apply_incremental_backfill(
            library,
            expected_catalog_sha256=cat_sha,
            target_sidecars={ep_id: {'point-listen.json': old_pl_bytes}},
        )
    assert str(exc_info.value) == studio_sidecars.INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR
    assert (library / 'library.json').read_bytes() == before_listing
    assert _snapshot_tree(library / 'objects' / old_sha) == before_old_obj
    assert {p.name for p in (library / 'objects').iterdir()} == before_obj_names

    # Astra Blocker 3: explicit orphan/stale-bound PL with valid transcript -> BackfillError; bad audio_sha256 -> SidecarError.
    lib_stale = tmp_path / 'library-stale-pl'
    old_stale_pkt = _make_deep_packet(
        ep_id, h_old, packet_id='pkt-old', status='stale', stale_reason='transcript_hash_changed'
    )
    _, _, cat_stale, _ = _make_library_episode(
        lib_stale,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': tr_new_bytes,
            'extract.json': _json_bytes(old_stale_pkt),
        },
    )
    with pytest.raises(backfill.BackfillError) as exc_stale:
        backfill.apply_incremental_backfill(
            lib_stale,
            expected_catalog_sha256=cat_stale,
            target_sidecars={ep_id: {'point-listen.json': old_pl_bytes}},
        )
    assert str(exc_stale.value) == studio_sidecars.INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR

    bad_audio_pl = _make_point_listen(ep_id, 'pkt-old', h_old, '0' * 64)
    with pytest.raises(studio_sidecars.SidecarError, match='audio_sha256'):
        backfill.apply_incremental_backfill(
            lib_stale,
            expected_catalog_sha256=cat_stale,
            target_sidecars={ep_id: {'point-listen.json': _json_bytes(bad_audio_pl)}},
        )


def test_batch_backfill_without_transcript_rejects_inherited_pl_and_preserves_filter_batch1(tmp_path):
    ep_id = 'ep-no-tr-batch'
    library = tmp_path / 'library'
    audio_bytes = b'audio-no-tr'
    audio_sha = original_pending.digest(audio_bytes)
    h_old = studio_sidecars.compute_transcript_hash(f'{_LINE_1_OLD}\n{_LINE_2_OLD}')
    old_pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-old')
    old_pl_bytes = _json_bytes(_make_point_listen(ep_id, 'pkt-old', h_old, audio_sha))

    old_sha, _, cat_sha, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'extract.json': _json_bytes(old_pkt),
            'point-listen.json': old_pl_bytes,
        },
    )
    old_dir = library / 'objects' / old_sha
    assert list(backfill.filter_batch1_extract_files(old_dir, episode_id=ep_id)) == ['extract.json']
    assert studio_sidecars.classify_episode_dir_alignment(old_dir)['state'] == 'missing'

    before = _snapshot_tree(library)
    live_pkt = _make_deep_packet(ep_id, h_old, packet_id='pkt-live')
    with pytest.raises(backfill.BackfillError, match='^缺少可核对的成片译稿句轴，无法验证点段绑句$'):
        backfill.apply_incremental_backfill(
            library,
            expected_catalog_sha256=cat_sha,
            target_sidecars={ep_id: {'extract.live.json': _json_bytes(live_pkt)}},
        )
    assert _snapshot_tree(library) == before
    assert (old_dir / 'point-listen.json').read_bytes() == old_pl_bytes
    assert list(backfill.filter_batch1_extract_files(old_dir, episode_id=ep_id)) == ['extract.json']
    cls = studio_sidecars.classify_episode_dir_alignment(old_dir)
    assert cls['state'] == 'missing'
    assert cls['can_mark_complete'] is False


@pytest.mark.parametrize('invalid_axis', ['source-seconds', 'missing-audio-sha', 'over-duration'])
def test_classify_episode_dir_alignment_requires_seekable_output_axis(tmp_path, invalid_axis):
    library = tmp_path / 'library'
    ep_id = 'ep-axis-required'
    audio_bytes = b'audio-for-both-axes'
    audio_sha = original_pending.digest(audio_bytes)
    transcript, _, body_hash = _make_transcript(audio_sha256=audio_sha)
    packet = _make_deep_packet(ep_id, body_hash)
    point_listen = _make_point_listen(ep_id, packet['packet_id'], body_hash, audio_sha)
    if invalid_axis == 'source-seconds':
        transcript['timeline'] = 'source.seconds'
    elif invalid_axis == 'missing-audio-sha':
        del transcript['audio_sha256']
    elif invalid_axis == 'over-duration':
        transcript['segments'][1]['t_end'] = 15.0
    obj_sha, _, _, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        extra_files={
            'transcript_zh.json': _json_bytes(transcript),
            'extract.json': _json_bytes(packet),
            'point-listen.json': _json_bytes(point_listen),
        },
    )

    result = studio_sidecars.classify_episode_dir_alignment(library / 'objects' / obj_sha)

    assert result['can_mark_complete'] is False
    assert result['reason'] == 'transcript_not_seekable_output_axis'
    assert result['message'] == '译稿不是可点句的成片轴（output.mp3.seconds），不得记为已齐'


def test_classify_episode_dir_alignment_real_objects_context_and_fail_closed(tmp_path):
    """Astra Blocker 2: objects/<sha> uses trusted context, rejects symlinks, corruption, and self-reported PL."""
    ep_id = 'ep-real-obj'
    library = tmp_path / 'library'
    audio_bytes = b'audio-real-obj'
    audio_sha = original_pending.digest(audio_bytes)
    _, tr_bytes, h_body = _make_transcript(audio_sha256=audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    pkt = _make_deep_packet(ep_id, h_body, packet_id='pkt-1', line1=_LINE_1_NEW, line2=_LINE_2_NEW)
    pl = _make_point_listen(ep_id, 'pkt-1', h_body, audio_sha, line1=_LINE_1_NEW, line2=_LINE_2_NEW)

    obj_sha, _, _, _ = _make_library_episode(
        library,
        ep_id,
        audio_bytes=audio_bytes,
        duration_sec=10.0,
        extra_files={
            'transcript_zh.json': tr_bytes,
            'extract.json': _json_bytes(pkt),
            'point-listen.json': _json_bytes(pl),
        },
    )
    obj_dir = library / 'objects' / obj_sha
    ok = studio_sidecars.classify_episode_dir_alignment(obj_dir)
    assert ok['state'] == 'aligned'
    assert ok['can_mark_complete'] is True

    # Healthy extract.json cannot mask corrupted extract.live.json.
    (obj_dir / 'extract.live.json').write_bytes(b'{bad json')
    corrupt_live = studio_sidecars.classify_episode_dir_alignment(obj_dir)
    assert corrupt_live['state'] == 'extract_stale_or_mismatch'
    assert corrupt_live['can_mark_complete'] is False
    (obj_dir / 'extract.live.json').unlink()

    # Symlinked point-listen.json must fail-closed.
    real_pl = obj_dir / 'point-listen.json'
    backup_pl = tmp_path / 'backup-pl.json'
    backup_pl.write_bytes(real_pl.read_bytes())
    real_pl.unlink()
    real_pl.symlink_to(backup_pl)
    sym_res = studio_sidecars.classify_episode_dir_alignment(obj_dir)
    assert sym_res['state'] == 'extract_stale_or_mismatch'
    assert sym_res['can_mark_complete'] is False
    real_pl.unlink()
    real_pl.write_bytes(backup_pl.read_bytes())

    # Unverifiable episode_id / duration_sec in standalone objects/<sha> cannot trust PL self-report.
    orphan_obj = tmp_path / 'standalone' / 'objects' / ('f' * 64)
    orphan_obj.mkdir(parents=True)
    (orphan_obj / 'output.mp3').write_bytes(audio_bytes)
    (orphan_obj / 'transcript_zh.json').write_bytes(tr_bytes)
    (orphan_obj / 'extract.json').write_bytes(_json_bytes(pkt))
    self_reported_pl = {**pl, 'provenance': {'duration_gate_seconds': 10.0}}
    (orphan_obj / 'point-listen.json').write_bytes(_json_bytes(self_reported_pl))
    no_ctx = studio_sidecars.classify_episode_dir_alignment(orphan_obj)
    assert no_ctx['state'] == 'extract_stale_or_mismatch'
    assert no_ctx['can_mark_complete'] is False
    assert no_ctx['reason'] in ('missing_episode_context', 'missing_media_context')
