"""Sentence binding through the inventory, publish, and backfill entry points."""
from __future__ import annotations

import json
import sys
from pathlib import Path
from unittest.mock import Mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import shengjian_sidecar_inventory as inventory
import studio_backfill_sidecars as backfill
import studio_original_pending as original_pending
import studio_publish_icloud as publisher
import studio_sidecars as sidecars
from test_publish_bound_point_listen_gate import _FIRST, _SECOND, _line, _prepare_job
from test_sidecar_transcript_alignment import (
    _json_bytes,
    _make_deep_packet,
    _make_library_episode,
    _snapshot_tree,
)
from test_studio_publish_sidecars import _stub_hooks, _write_json

_PL = 'point-listen.json'
_TR = 'transcript_zh.json'
_UNBOUND = '点段未绑定成片译稿句子'
_MISSING_AXIS = '缺少可核对的成片译稿句轴，无法验证点段绑句'
_PUBLISH_UNBOUND = '点段未绑定成片译稿句子，禁止发布'
_DETAIL = 'claim-c1: hand=[0.5, 1.5], lines=[0.0, 2.0]'


@pytest.fixture
def golden():
    episode_id = 'ep-golden'
    audio = b'golden-audio'
    audio_sha = original_pending.digest(audio)
    texts = ['第一句内容足够长一点', '第二句内容足够长一点', '第三句内容足够长一点']
    body_hash = sidecars.compute_transcript_hash('\n'.join(texts))
    transcript = {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [_line(f's{i}', sentence, 2.0 * i, 2.0 * (i + 1)) for i, sentence in enumerate(texts)],
    }
    packet = _make_deep_packet(episode_id, body_hash, packet_id='pkt-1')
    packet['claims'] = [
        {'id': f'c{i}', 'text': f'{sentence}可跳', 'span': sentence, 'status': 'confirmed'}
        for i, sentence in enumerate(texts, 1)
    ]
    index = {
        'schema_version': 1,
        'work_id': episode_id,
        'packet_id': packet['packet_id'],
        'transcript_hash': body_hash,
        'audio_sha256': audio_sha,
        'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': f'claim-{claim["id"]}', 'viewpoint_text': claim['text'], 'span': claim['span'],
             't_start': line['t_start'], 't_end': line['t_end'], 'index_include': True}
            for claim, line in zip(packet['claims'], transcript['segments'], strict=True)
        ],
    }
    return audio, transcript, packet, index


def _media_args(packet, index):
    return {'episode_id': packet['work_id'], 'audio_sha256': index['audio_sha256'],
            'duration_sec': 10.0, 'extract_packets': [packet]}


@pytest.mark.parametrize('drifted', [True, False], ids=['R1-drifted', 'G1-bound'])
def test_inventory_checks_sentence_windows(tmp_path, capsys, golden, drifted):
    audio, transcript, packet, index = golden
    if drifted:
        index['viewpoints'][0].update(t_start=0.5, t_end=1.5)
    raw_pl = _json_bytes(index)
    summary = sidecars.validate_transcript_zh(_json_bytes(transcript))
    args = _media_args(packet, index)
    body_hash = summary['transcript_hash']
    assert body_hash == packet['transcript_hash'] == index['transcript_hash']
    library = tmp_path / 'library'
    sha, _, _, _ = _make_library_episode(
        library, packet['work_id'], audio_bytes=audio,
        extra_files={_TR: _json_bytes(transcript), 'extract.json': _json_bytes(packet), _PL: raw_pl},
    )
    ep_dir = library / 'objects' / sha
    before = _snapshot_tree(library)
    alignment = sidecars.classify_episode_dir_alignment(ep_dir)
    cli_status = inventory.main([str(ep_dir), '--json'])
    captured = capsys.readouterr()
    report = json.loads(captured.out)
    assert _snapshot_tree(library) == before
    if drifted:
        assert alignment['can_mark_complete'] is False
        assert alignment['reason'] == report['reason'] == 'point_listen_unbound_sentences'
        assert alignment['state'] == report['state'] == 'extract_stale_or_mismatch'
        assert report['can_mark_complete'] is False
        assert cli_status == 2
        assert _UNBOUND in captured.err
        with pytest.raises(sidecars.SidecarError, match=f'^{_UNBOUND}$') as exc:
            sidecars.validate_point_listen(raw_pl, transcript_summary=summary, **args)
        assert str(exc.value.__cause__) == _DETAIL
    else:
        assert alignment['can_mark_complete'] is report['can_mark_complete'] is True
        assert alignment['state'] == report['state'] == 'aligned'
        assert alignment['reason'] is report['reason'] is None
        assert cli_status == 0
        assert captured.err == ''
        assert inventory.main([str(ep_dir)]) == 0
        assert capsys.readouterr().out.startswith('COMPLETE ')
        assert sidecars.validate_point_listen(raw_pl, transcript_summary=summary, **args)['qualified_count'] == 3
    assert sidecars.find_unbound_first_publish_point_listen_rows(
        index, episode_id=args['episode_id'], duration_sec=args['duration_sec'],
        extract_packets=[packet], transcript_summary=summary,
    ) == ([_DETAIL] if drifted else [])
    assert sidecars.classify_sidecar_transcript_alignment(body_hash, [packet], index)['can_mark_complete'] is False


@pytest.mark.parametrize('axis', ['no-lines', 'plain-text', 'untimed', 'source', 'no-audio-sha', 'wrong-audio-sha',
                                  'bad-segment', 'past-duration'])
def test_f1_requires_seekable_output_axis_when_summary_is_provided(tmp_path, golden, axis):
    audio, transcript, packet, index = golden
    if axis == 'plain-text':
        transcript['text'] = '\n'.join(line['zh'] for line in transcript.pop('segments'))
    elif axis == 'untimed':
        for line in transcript['segments']:
            del line['t_end']
    elif axis == 'source':
        transcript['timeline'] = 'source.seconds'
    elif axis == 'no-audio-sha':
        del transcript['audio_sha256']
    elif axis == 'wrong-audio-sha':
        transcript['audio_sha256'] = '0' * 64
    elif axis == 'bad-segment':
        transcript['segments'][-1]['t_start'] = -1.0
    elif axis == 'past-duration':
        transcript['segments'][-1]['t_end'] = 20.0

    raw_tr = _json_bytes(transcript)
    summary = sidecars.validate_transcript_zh(raw_tr)
    if axis == 'no-lines':
        del summary['lines']
    if axis in ('plain-text', 'untimed'):
        assert summary['lines'] and summary['timed_line_count'] == 0
    if axis == 'bad-segment':
        assert summary['timed_line_count'] == 2
    raw_pl = _json_bytes(index)
    args = _media_args(packet, index)
    assert sidecars.validate_point_listen(raw_pl, transcript_summary=None, **args)['qualified_count'] == 3
    with pytest.raises(sidecars.SidecarError, match=f'^{_MISSING_AXIS}$'):
        sidecars.validate_point_listen(raw_pl, transcript_summary=summary, **args)

    # The directory supplies its own summary and diagnoses a declared wrong hash at transcript validation.
    if axis not in ('no-lines', 'wrong-audio-sha'):
        library = tmp_path / 'library'
        sha, _, _, _ = _make_library_episode(
            library, packet['work_id'], audio_bytes=audio,
            extra_files={_TR: raw_tr, 'extract.json': _json_bytes(packet), _PL: raw_pl},
        )
        alignment = sidecars.classify_episode_dir_alignment(library / 'objects' / sha)
        assert alignment['state'] == 'extract_stale_or_mismatch'
        # Class-13 inventory seekable gate runs before PL bind remap in classify.
        assert alignment['reason'] == 'transcript_not_seekable_output_axis'
        assert alignment['can_mark_complete'] is False
        assert alignment['message'] == '译稿不是可点句的成片轴（output.mp3.seconds），不得记为已齐'


@pytest.mark.parametrize('failure', ['drifted-window', 'source-axis'])
def test_p1_indexed_republish_rejects_unverifiable_pl(tmp_path, failure):
    job = tmp_path / 'jobs' / 'ep-republish'
    library = tmp_path / 'library'
    _, index = _prepare_job(job, [_line('s1', _FIRST, 0, 1), _line('s2', _SECOND, 1, 2)])
    publisher.publish_job(job, library)
    before = _snapshot_tree(library)
    if failure == 'drifted-window':
        index['viewpoints'][0].update(t_start=0.25, t_end=1.25)
        message = _PUBLISH_UNBOUND
    else:
        transcript = json.loads((job / _TR).read_bytes())
        transcript['timeline'] = 'source.seconds'
        _write_json(job / _TR, transcript)
        # Prior publish left a seekable axis; class-13 republish retain fires before PL bind remap.
        message = '已成片轴译稿不得降级为非成片轴（timeline 须保持 output.mp3.seconds），禁止发布'
    _write_json(job / _PL, index)
    with pytest.raises(publisher.PublishError, match=f'^{message}$') as exc:
        publisher.publish_job(job, library)
    if failure == 'drifted-window':
        assert str(exc.value.__cause__.__cause__) == 'claim-1: hand=[0.25, 1.25], lines=[0.0, 1.0]'
    assert _snapshot_tree(library) == before


@pytest.mark.parametrize('staged_pl', [
    'explicit', 'inherited', 'explicit-without-transcript', 'inherited-without-transcript',
])
def test_b1_backfill_rejects_unverifiable_final_pl(tmp_path, golden, staged_pl):
    audio, transcript, packet, index = golden
    ep_id = packet['work_id']
    valid_pl = _json_bytes(index)
    index['viewpoints'][0].update(t_start=0.5, t_end=1.5)
    drifted_pl = _json_bytes(index)
    library = tmp_path / 'library'
    extra = {'extract.json': _json_bytes(packet)}
    if staged_pl.startswith('inherited'):
        extra[_PL] = drifted_pl if staged_pl == 'inherited' else valid_pl
    has_transcript = not staged_pl.endswith('without-transcript')
    if has_transcript:
        extra[_TR] = _json_bytes(transcript)
    _, _, catalog_sha, _ = _make_library_episode(library, ep_id, audio_bytes=audio, extra_files=extra)
    if staged_pl.startswith('explicit'):
        update = {_PL: drifted_pl}
    else:
        update = {'extract.live.json': _json_bytes({**packet, 'packet_id': 'pkt-live'})}
    before = _snapshot_tree(library)
    error_type, message = (
        (sidecars.SidecarError, _UNBOUND) if has_transcript else (backfill.BackfillError, _MISSING_AXIS)
    )
    with pytest.raises(error_type, match=f'^{message}$'):
        backfill.apply_incremental_backfill(library, expected_catalog_sha256=catalog_sha,
                                           target_sidecars={ep_id: update})
    assert _snapshot_tree(library) == before


@pytest.mark.parametrize('drifted', [True, False], ids=['G2-drifted-generator', 'G2-real-generator'])
def test_g2_final_publish_validates_generated_pl(tmp_path, monkeypatch, drifted):
    job = tmp_path / 'jobs' / 'ep-generated'
    library = tmp_path / 'library'
    _, candidate = _prepare_job(job, [_line('s1', _FIRST, 0, 1), _line('s2', _SECOND, 1, 2)])
    if drifted:
        candidate['viewpoints'][0].update(t_start=0.25, t_end=1.25)
        generator = Mock(return_value=candidate)
    else:
        generator = Mock(wraps=publisher.build_point_listen_from_bound_segments)
    monkeypatch.setattr(publisher, 'build_point_listen_from_bound_segments', generator)

    if drifted:
        with pytest.raises(publisher.PublishError, match=f'^{_PUBLISH_UNBOUND}$'):
            publisher.publish_job(job, library)
        assert not (library / 'library.json').exists()
        assert not (library / 'objects').exists()
    else:
        publisher.publish_job(job, library)
        row, = json.loads((library / 'library.json').read_bytes())['episodes']
        ep_dir = library / row['media_revision']['path']
        assert (ep_dir / _PL).is_file()
        assert sidecars.classify_episode_dir_alignment(ep_dir)['can_mark_complete'] is True
    generator.assert_called_once()
    assert not (job / _PL).exists()
