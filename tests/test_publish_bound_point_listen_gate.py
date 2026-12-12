"""First-publish regression tests for binding supplied point-listen to the audio transcript."""
from __future__ import annotations

import json
import sys
from pathlib import Path
from unittest.mock import Mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import studio_publish_icloud as publisher
from studio_sidecars import _find_bound_span_timing, _unique_slot_match, compute_transcript_hash
from test_studio_publish_sidecars import _deep_packet, _make_render_job, _stub_hooks, _write_json

_BOUND_ERROR = '新转首发点段未绑定成片译稿句子，禁止发布（一次做齐）'
_FIRST = '第一段中文译稿内容足够长'
_SECOND = '第二段中文译稿内容足够长'
_THIRD = '第三段中文译稿内容足够长'
_UNBOUND = '这段摘录并没有出现在成片译稿'
_PL = 'point-listen.json'
_TR = 'transcript_zh.json'


def _line(ident, text, start, end):
    return {'id': ident, 'zh': text, 't_start': start, 't_end': end}


def _prepare_job(job, lines):
    _, audio_sha = _make_render_job(job)
    transcript_hash = compute_transcript_hash('\n'.join(line['zh'] for line in lines))
    packet = _deep_packet(job.name, transcript_hash)
    _write_json(job / _TR, {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': lines,
    })
    _write_json(job / 'extract.json', packet)
    return packet, {
        'schema_version': 1,
        'work_id': job.name,
        'packet_id': packet['packet_id'],
        'transcript_hash': transcript_hash,
        'audio_sha256': audio_sha,
        'timeline': 'output.mp3.seconds',
        'viewpoints': [
            {'id': 'claim-1', 'source_kind': 'claim', 'source_point_id': '1',
             'viewpoint_text': packet['claims'][0]['text'], 'span': _FIRST,
             't_start': 0.0, 't_end': 1.0},
            {'id': 'method-1', 'source_kind': 'method', 'source_point_id': '1',
             'viewpoint_text': '实操方法一：按照第二段中文译稿执行步骤', 'span': _SECOND,
             't_start': 1.0, 't_end': 2.0},
        ],
    }


@pytest.fixture
def episode(tmp_path):
    job = tmp_path / 'jobs' / 'ep-bound-pl'
    library = tmp_path / 'library'
    packet, index = _prepare_job(job, [_line('s1', _FIRST, 0, 1), _line('s2', _SECOND, 1, 2)])
    return job, library, packet, index


def _records(library):
    listing = library / 'library.json'
    return {row['id']: row for row in json.loads(listing.read_bytes())['episodes']} if listing.exists() else {}


def _published_files(library):
    return {
        path.relative_to(library): path.read_bytes()
        for directory in ('episodes', 'objects')
        for path in (library / directory).rglob('*')
        if path.is_file()
    }


def _assert_rejected(job, library, generator, *, source=None, message=_BOUND_ERROR):
    listing = library / 'library.json'
    before_index = listing.read_bytes() if listing.exists() else None
    before_files = _published_files(library)
    original_pl = source.read_bytes() if source is not None else None
    with pytest.raises(publisher.PublishError) as exc:
        publisher.publish_job(job, library)
        assert job.name in _records(library)
        print(f'Baseline publish wrote {job.name} to library.json')
    assert str(exc.value) == message
    if message == _BOUND_ERROR:
        assert 'hand=[' in str(exc.value.__cause__.__cause__)
    assert job.name not in _records(library)
    assert (listing.read_bytes() if listing.exists() else None) == before_index
    assert _published_files(library) == before_files
    if source is not None:
        assert source.read_bytes() == original_pl
        generator.assert_not_called()


def _assert_published(job, library):
    result = publisher.publish_job(job, library)
    assert job.name in _records(library)
    return Path(result['episode_dir']) / _PL


@pytest.fixture
def generator(monkeypatch):
    spy = Mock(wraps=publisher.build_point_listen_from_bound_segments)
    monkeypatch.setattr(publisher, 'build_point_listen_from_bound_segments', spy)
    return spy


def test_path_a_rejects_unbound_span_with_no_slot_match(episode, generator):
    job, library, packet, index = episode
    prior_job = job.with_name('ep-already-published')
    _prepare_job(prior_job, [_line('s1', _FIRST, 0, 1), _line('s2', _SECOND, 1, 2)])
    _assert_published(prior_job, library)
    generator.reset_mock()

    row = index['viewpoints'][0]
    row.update(span=_UNBOUND, source_point_id='no-such-slot')
    assert _unique_slot_match(row, packet)[0] == 'none'
    _write_json(job / _PL, index)
    _assert_rejected(job, library, generator, source=job / _PL)


def test_path_b_rejects_matched_slot_drifting_one_second_from_both_ends(episode, generator):
    job, library, packet, index = episode
    row = index['viewpoints'][0]
    row.update(t_start=1.0, t_end=2.0)
    assert _unique_slot_match(row, packet)[0] == 'matched'
    _write_json(job / _PL, index)
    _assert_rejected(job, library, generator, source=job / _PL)


@pytest.mark.parametrize('span', [pytest.param(None, id='missing'), pytest.param('  ', id='empty')])
def test_matched_slot_still_needs_its_own_span(episode, generator, span):
    job, library, packet, index = episode
    row = index['viewpoints'][0]
    if span is None:
        del row['span']
    else:
        row['span'] = span
    assert _unique_slot_match(row, packet)[0] == 'matched'
    _write_json(job / _PL, index)
    _assert_rejected(job, library, generator, source=job / _PL)


@pytest.mark.parametrize('include', [True, False], ids=['qualifying', 'excluded'])
def test_third_unbound_row_is_checked_only_if_qualified(episode, generator, include):
    job, library, packet, index = episode
    extra = {
        **index['viewpoints'][0], 'id': 'extra', 'source_point_id': 'extra',
        'span': _UNBOUND, 'index_include': include,
    }
    assert _unique_slot_match(extra, packet)[0] == 'none'
    index['viewpoints'].append(extra)
    source = job / _PL
    _write_json(source, index)
    if include:
        _assert_rejected(job, library, generator, source=source)
    else:
        assert _assert_published(job, library).read_bytes() == source.read_bytes()
        generator.assert_not_called()


def test_aligned_supplied_point_listen_is_published_byte_for_byte(episode, generator):
    job, library, packet, index = episode
    row = index['viewpoints'][0]
    row.update(span='第一段 中文译稿内容', source_point_id='no-such-slot')
    assert _unique_slot_match(row, packet)[0] == 'none'
    source = job / _PL
    _write_json(source, index)
    assert _assert_published(job, library).read_bytes() == source.read_bytes()
    generator.assert_not_called()


@pytest.mark.parametrize('indexed', [True, False], ids=['indexed-republish', 'orphan-first-publish'])
def test_inherited_unbound_pl_is_rejected_with_mode_specific_message(episode, generator, indexed):
    job, library, _, index = episode
    legacy = library / 'episodes' / job.name
    legacy.mkdir(parents=True)
    (legacy / 'output.mp3').write_bytes((job / 'output.mp3').read_bytes())
    for name in (_TR, 'extract.json'):
        (legacy / name).write_bytes((job / name).read_bytes())
    index['viewpoints'][0].update(span=_UNBOUND, source_point_id='no-such-slot')
    source = legacy / _PL
    _write_json(source, index)
    old_row = {
        'id': job.name, 'title': '旧集标题', 'created_at': '2026-11-20T00:00:00+00:00',
        'duration_sec': 2.0, 'source_job_id': job.name, 'file': 'output.mp3',
    }
    _write_json(legacy / 'episode.json', old_row)
    _write_json(library / 'library.json', {
        'schema': publisher.LIBRARY_SCHEMA, 'generation': 1,
        'episodes': [old_row] if indexed else [],
    })

    if indexed:
        before_index = (library / 'library.json').read_bytes()
        before_files = _published_files(library)
        with pytest.raises(publisher.PublishError, match='^点段未绑定成片译稿句子，禁止发布$'):
            publisher.publish_job(job, library)
        assert (library / 'library.json').read_bytes() == before_index
        assert _records(library)[job.name] == old_row
        assert _published_files(library) == before_files
        generator.assert_not_called()
    else:
        _assert_rejected(job, library, generator, source=source)


@pytest.mark.parametrize(('line_start', 'hand_window', 'accepted'), [
    pytest.param(0.25, (0.30, 1.5), True, id='start-exactly-eps'),
    pytest.param(0.25, (0.3000004, 1.5), False, id='start-just-over-eps'),
    pytest.param(0.25, (0.25, 1.55), True, id='end-exactly-eps'),
    pytest.param(0.25, (0.25, 1.5500004), False, id='end-just-over-eps'),
    pytest.param(0.2499996, (0.30, 1.5), False, id='line-start-must-not-be-rounded'),
])
def test_timing_tolerance_uses_each_original_endpoint(tmp_path, generator, line_start, hand_window, accepted):
    job = tmp_path / 'jobs' / 'ep-timing-edge'
    library = tmp_path / 'library'
    _, index = _prepare_job(job, [_line('s1', _FIRST, line_start, 1.5), _line('s2', _SECOND, 1, 2)])
    index['viewpoints'][0]['t_start'], index['viewpoints'][0]['t_end'] = hand_window
    source = job / _PL
    _write_json(source, index)
    if accepted:
        assert _assert_published(job, library).read_bytes() == source.read_bytes()
        generator.assert_not_called()
    else:
        _assert_rejected(job, library, generator, source=source)


@pytest.mark.parametrize(('hand_window', 'accepted'), [
    pytest.param((1.0, 2.0), True, id='aligned-with-second-occurrence'),
    pytest.param((0.5, 1.5), False, id='offset-from-both-occurrences'),
    pytest.param((0.0, 2.0), False, id='endpoints-from-different-occurrences'),
])
def test_repeated_text_requires_both_endpoints_from_the_same_occurrence(tmp_path, generator, hand_window, accepted):
    job = tmp_path / 'jobs' / 'ep-repeated'
    library = tmp_path / 'library'
    _, index = _prepare_job(job, [
        _line('s1', _FIRST, 0, 1), _line('s2', _FIRST, 1, 2), _line('s3', _SECOND, 0, 1),
    ])
    # Keep the second pick distinct from the accepted second occurrence of _FIRST.
    index['viewpoints'][1].update(t_start=0.0, t_end=1.0)
    index['viewpoints'][0]['t_start'], index['viewpoints'][0]['t_end'] = hand_window
    source = job / _PL
    _write_json(source, index)
    if accepted:
        assert _assert_published(job, library).read_bytes() == source.read_bytes()
        generator.assert_not_called()
    else:
        _assert_rejected(job, library, generator, source=source)


def test_different_sentences_with_same_start_do_not_make_two_picks(tmp_path, generator):
    job = tmp_path / 'jobs' / 'ep-one-landing'
    _, index = _prepare_job(job, [_line('s1', _FIRST, 0, 1), _line('s2', _SECOND, 0, 2)])
    index['viewpoints'][1].update(t_start=0.0)
    source = job / _PL
    _write_json(source, index)
    _assert_rejected(job, tmp_path / 'library', generator, source=source,
                     message='精选合格候选不足 2 条（当前 1 个不同落点）')


def test_unique_short_line_cannot_be_stretched_to_make_a_pick(tmp_path, generator):
    job = tmp_path / 'jobs' / 'ep-short-line'
    library = tmp_path / 'library'
    _, index = _prepare_job(job, [_line('s1', _FIRST, 0, 0.4), _line('s2', _SECOND, 1, 2)])
    index['viewpoints'][0]['t_end'] = 1.5
    _write_json(job / _PL, index)
    _assert_rejected(job, library, generator, source=job / _PL)


def _bound_line(text, start, end):
    return {'display_text': text, 't_start': start, 't_end': end}


@pytest.mark.parametrize('item_window', [
    pytest.param((0.5, 1.5), id='near-offset'),
    pytest.param((1.0, 2.0), id='matches-second-occurrence'),
])
def test_point_listen_built_this_publish_rejects_non_unique_span_fallback(tmp_path, generator, item_window):
    job = tmp_path / 'jobs' / 'ep-auto-pl'
    library = tmp_path / 'library'
    packet, _ = _prepare_job(job, [
        _line('s1', _FIRST, 0, 1), _line('s2', _FIRST, 1, 2), _line('s3', _SECOND, 1, 2),
    ])
    packet['claims'][0].update(t_start=item_window[0], t_end=item_window[1])
    _write_json(job / 'extract.json', packet)

    _assert_rejected(
        job,
        library,
        generator,
        message='新转首发缺少可用 point-listen.json（先听这几段/点段），禁止发布（一次做齐）',
    )
    generator.assert_called_once()
    assert not (job / _PL).exists()


def test_point_listen_built_this_publish_drops_non_unique_slot_when_enough_unique_remain(tmp_path, generator):
    job = tmp_path / 'jobs' / 'ep-auto-pl-unique-remain'
    packet, _ = _prepare_job(job, [
        _line('s1', _FIRST, 0.0, 1.0),
        _line('s2', _FIRST, 1.0, 2.0),
        _line('s3', _SECOND, 0.125, 1.25),
        _line('s4', _THIRD, 0.75, 2.0),
    ])
    packet['methods'] = []
    packet['claims'] = [
        {
            'id': '1',
            'text': '第一条深度提炼观点文本足够长',
            'span': _FIRST,
            'status': 'confirmed',
            'point_type': 'claim_core',
            't_start': 0.5,
            't_end': 1.5,
        },
        {
            'id': '2',
            'text': '第二条深度提炼观点文本足够长',
            'span': _SECOND,
            'status': 'confirmed',
            'point_type': 'claim_core',
            't_start': 0.2,
            't_end': 1.8,
        },
        {
            'id': '3',
            'text': '第三条深度提炼观点文本足够长',
            'span': _THIRD,
            'status': 'confirmed',
            'point_type': 'claim_core',
            't_start': 0.0,
            't_end': 1.4,
        },
    ]
    _write_json(job / 'extract.json', packet)

    published = _assert_published(job, tmp_path / 'library')
    generator.assert_called_once()
    assert not (job / _PL).exists()
    viewpoints = json.loads(published.read_bytes())['viewpoints']
    assert [(vp['id'], vp['t_start'], vp['t_end']) for vp in viewpoints] == [
        ('claim-2', 0.125, 1.25),
        ('claim-3', 0.75, 2.0),
    ]


@pytest.mark.parametrize(('span', 'bound_lines', 'item_window', 'duration_sec', 'expected'), [
    pytest.param(
        _FIRST,
        [_bound_line(_FIRST, 0.0, 1.0), _bound_line(_FIRST, 1.0, 2.0)],
        (0.5, 1.5),
        2.0,
        None,
        id='non-unique-near',
    ),
    pytest.param(
        _FIRST,
        [_bound_line(_FIRST, 0.0, 1.0), _bound_line(_FIRST, 1.0, 2.0)],
        (1.0, 2.0),
        2.0,
        None,
        id='non-unique-matches-second-line',
    ),
    pytest.param(
        _FIRST,
        [_bound_line(_FIRST, 0.0, 1.0), _bound_line(_FIRST, 1.0, 2.0)],
        (10.0, 12.0),
        20.0,
        None,
        id='non-unique-far',
    ),
    pytest.param(
        _FIRST,
        [_bound_line(_FIRST, 0.0, 1.0)],
        (0.4, 1.4),
        2.0,
        (0.0, 1.0),
        id='unique-with-drifted-item-window',
    ),
    pytest.param(
        _FIRST,
        [_bound_line(_FIRST, 0.0, 0.8)],
        (0.0, 1.5),
        2.0,
        None,
        id='unique-short-with-near-item-window',
    ),
    pytest.param(
        _FIRST,
        [_bound_line(_FIRST, 0.0, 0.8), _bound_line(_FIRST, 1.0, 2.2)],
        (1.0, 2.2),
        3.0,
        None,
        id='one-short-one-long-non-unique',
    ),
    pytest.param(
        _FIRST,
        [_bound_line(_SECOND, 0.0, 1.5)],
        (0.0, 1.5),
        2.0,
        None,
        id='zero-match-with-valid-item-window',
    ),
])
def test_find_bound_span_timing_unique_sentence_only(span, bound_lines, item_window, duration_sec, expected):
    assert _find_bound_span_timing(span, bound_lines, item_window[0], item_window[1], duration_sec) == expected


@pytest.mark.parametrize(('failure', 'message'), [
    ('missing-transcript', '缺少中文译稿 transcript_zh.json，禁止发布（D4）'),
    ('source-axis', '新转首发译稿缺少成片轴（timeline 须为 output.mp3.seconds），禁止发布（一次做齐）'),
    ('missing-guide', '新转首发缺少就绪导读（extract.json / extract.live.json 非 light ready），禁止发布（一次做齐）'),
    ('no-generated-pl', '新转首发缺少可用 point-listen.json（先听这几段/点段），禁止发布（一次做齐）'),
    ('invalid-pl-id', '精选条目 id 无效或重复'),
    ('invalid-pl-hash', '精选索引 audio_sha256 与当前成片不匹配'),
])
def test_existing_publish_errors_keep_their_messages(episode, generator, failure, message):
    job, library, packet, index = episode
    source = job / _PL
    index['viewpoints'][0]['span'] = _UNBOUND
    if failure == 'missing-transcript':
        for name in (*publisher.RENDER_FILES, _TR):
            (job / name).unlink()
    elif failure == 'source-axis':
        transcript = json.loads((job / _TR).read_bytes())
        transcript['timeline'] = 'source.seconds'
        _write_json(job / _TR, transcript)
    elif failure == 'missing-guide':
        (job / 'extract.json').unlink()
    elif failure == 'no-generated-pl':
        packet['claims'][0]['span'] = _UNBOUND
        _write_json(job / 'extract.json', packet)
    elif failure == 'invalid-pl-id':
        index['viewpoints'].append({**index['viewpoints'][0], 'index_include': False})
    elif failure == 'invalid-pl-hash':
        index['audio_sha256'] = '0' * 64
    if failure in ('missing-guide', 'no-generated-pl'):
        source = None
    else:
        _write_json(source, index)

    _assert_rejected(job, library, generator, source=source, message=message)
    if failure == 'no-generated-pl':
        generator.assert_called_once()
