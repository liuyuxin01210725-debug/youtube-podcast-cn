"""First-publish transcript regressions for draft section 4."""
from __future__ import annotations

import hashlib
import json
import re
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import studio_publish_icloud as publisher
from studio_sidecars import SidecarError, materialize_transcript_zh_from_document, validate_transcript_zh
from temporary_audio import sha256_file
from test_studio_publish_sidecars import (
    _deep_packet,
    _make_render_job,
    _make_wav_and_mp3,
    _stub_hooks,
    _write_json,
)

_OUTPUT_TIMELINE = 'output.mp3.seconds'
_AUDIO_SHA = 'a' * 64
_TIMELINE_ERROR = '新转首发译稿缺少成片轴（timeline 须为 output.mp3.seconds），禁止发布（一次做齐）'
_SHA_ERROR = '新转首发译稿 audio_sha256 缺失或与成片不一致，禁止发布（一次做齐）'
_TIMING_ERROR = '新转首发译稿句轴未落在成片时长内或缺起止时间，禁止发布（一次做齐）'
_SEGMENT_TEXTS = ('第一段中文译稿内容足够长', '第二段中文译稿内容足够长')
_TEXT = '\n'.join(_SEGMENT_TEXTS)
_TRANSCRIPT_HASH = hashlib.sha256(_TEXT.encode('utf-8')).hexdigest()


def _transcript(audio_sha=_AUDIO_SHA):
    return {
        'timeline': _OUTPUT_TIMELINE,
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 'seg-1', 'zh': _SEGMENT_TEXTS[0], 't_start': 0.0, 't_end': 1.0},
            {'id': 'seg-2', 'zh': _SEGMENT_TEXTS[1], 't_start': 1.0, 't_end': 2.0},
        ],
    }


def _add_deep_extract(job, audio_sha, *, supplied_pl):
    packet = _deep_packet(job.name, _TRANSCRIPT_HASH)
    _write_json(job / 'extract.json', packet)
    if supplied_pl:
        _write_json(job / 'point-listen.json', {
            'schema_version': 1,
            'work_id': job.name,
            'packet_id': packet['packet_id'],
            'transcript_hash': _TRANSCRIPT_HASH[:16],
            'audio_sha256': audio_sha,
            'timeline': _OUTPUT_TIMELINE,
            'viewpoints': [
                {
                    'id': 'claim-1',
                    'viewpoint_text': packet['claims'][0]['text'],
                    'span': _SEGMENT_TEXTS[0],
                    't_start': 0.0,
                    't_end': 1.0,
                    'index_include': True,
                    'source_kind': 'claim',
                    'source_point_id': '1',
                },
                {
                    'id': 'method-1',
                    'viewpoint_text': '实操方法一：按照第二段中文译稿执行步骤',
                    'span': _SEGMENT_TEXTS[1],
                    't_start': 1.0,
                    't_end': 2.0,
                    'index_include': True,
                    'source_kind': 'method',
                    'source_point_id': '1',
                },
            ],
        })


@pytest.fixture
def render_job(tmp_path):
    job = tmp_path / 'jobs' / 'ep-seekable'
    _, audio_sha = _make_render_job(job)
    return job, audio_sha


def _assert_publish_refused(job, library, message):
    with pytest.raises(publisher.PublishError, match=re.escape(message)):
        publisher.publish_job(job, library)
    assert not (library / 'library.json').exists()
    assert not (library / 'objects').exists()


@pytest.mark.parametrize('timeline', [
    pytest.param(None, id='missing-field'),
    pytest.param('source.seconds', id='source-seconds'),
    pytest.param('output.mp3.seconds ', id='trailing-space'),
    pytest.param('prefix.output.mp3.seconds', id='prefix'),
])
def test_first_publish_blocks_missing_or_source_timeline_even_with_handcrafted_pl(
    tmp_path, render_job, timeline,
):
    job, audio_sha = render_job
    payload = _transcript(audio_sha)
    if timeline is None:
        del payload['timeline']
    else:
        payload['timeline'] = timeline
    _write_json(job / 'transcript_zh.json', payload)
    _add_deep_extract(job, audio_sha, supplied_pl=True)

    _assert_publish_refused(job, tmp_path / 'library', _TIMELINE_ERROR)


@pytest.mark.parametrize(('timeline', 'hash_case', 'message'), [
    pytest.param(_OUTPUT_TIMELINE, 'missing', _SHA_ERROR, id='missing'),
    pytest.param(_OUTPUT_TIMELINE, 'wrong', _SHA_ERROR, id='mismatch'),
    pytest.param(_OUTPUT_TIMELINE, 'prefixed', _SHA_ERROR, id='invalid-format'),
    pytest.param('source.seconds', 'prefixed', _TIMELINE_ERROR, id='source-axis-before-format'),
    pytest.param(None, 'prefixed', _TIMELINE_ERROR, id='missing-axis-before-format'),
    pytest.param('output.mp3.seconds ', 'prefixed', _TIMELINE_ERROR, id='space-axis-before-format'),
    pytest.param('source.seconds', 'wrong', _TIMELINE_ERROR, id='source-axis-before-mismatch'),
])
def test_first_publish_reports_transcript_axis_before_hash(tmp_path, render_job, timeline, hash_case, message):
    job, audio_sha = render_job
    payload = _transcript(audio_sha)
    if timeline is None:
        del payload['timeline']
    else:
        payload['timeline'] = timeline
    if hash_case == 'missing':
        del payload['audio_sha256']
    elif hash_case == 'wrong':
        payload['audio_sha256'] = 'b' * 64 if audio_sha == _AUDIO_SHA else _AUDIO_SHA
    else:
        payload['audio_sha256'] = f'sha256:{audio_sha}'
    _write_json(job / 'transcript_zh.json', payload)
    _add_deep_extract(job, audio_sha, supplied_pl=True)

    _assert_publish_refused(job, tmp_path / 'library', message)


@pytest.mark.parametrize('body_patch', [
    pytest.param({'t_end': 5.0}, id='over-duration'),
    pytest.param({'t_start': None}, id='missing-start'),
    pytest.param({'t_end': None}, id='missing-end'),
    pytest.param({'t_end': 1.0}, id='zero-length'),
    pytest.param(None, id='text-only'),
])
def test_first_publish_blocks_invalid_segment_timing(tmp_path, render_job, body_patch):
    job, audio_sha = render_job
    payload = _transcript(audio_sha)
    if body_patch is None:
        del payload['segments']
        payload['text'] = _TEXT
    else:
        segment = payload['segments'][-1]
        for field, value in body_patch.items():
            if value is None:
                del segment[field]
            else:
                segment[field] = value
    _write_json(job / 'transcript_zh.json', payload)
    _add_deep_extract(job, audio_sha, supplied_pl=True)

    _assert_publish_refused(job, tmp_path / 'library', _TIMING_ERROR)


@pytest.mark.parametrize(('literal', 'visible'), [
    pytest.param('1e400', True, id='json-float-overflow'),
    pytest.param(str(10**309), True, id='visible-integer-overflow'),
    pytest.param(str(10**309), False, id='skipped-integer-overflow'),
])
def test_first_publish_uses_timing_template_for_numeric_overflow(tmp_path, render_job, literal, visible):
    job, audio_sha = render_job
    payload = _transcript(audio_sha)
    if visible:
        payload['segments'][-1]['t_end'] = 'overflow-placeholder'
    else:
        payload['segments'].append({'zh': '', 't_start': 0, 't_end': 'overflow-placeholder'})
    raw = json.dumps(payload).replace('"overflow-placeholder"', literal)
    (job / 'transcript_zh.json').write_text(raw, encoding='utf-8')
    _add_deep_extract(job, audio_sha, supplied_pl=True)

    _assert_publish_refused(job, tmp_path / 'library', _TIMING_ERROR)


@pytest.mark.parametrize('source', ['materialized', 'auto-pl', 'supplied-pl'])
def test_first_publish_succeeds_with_seekable_transcript(tmp_path, source):
    job = tmp_path / 'jobs' / 'ep-valid'
    if source == 'supplied-pl':
        job.mkdir(parents=True)
        _, mp3 = _make_wav_and_mp3(job)
        audio_sha = sha256_file(mp3)
        _write_json(job / 'state.json', {'title': '自带可跳译稿的首发'})
    else:
        _, audio_sha = _make_render_job(job)
    if source != 'materialized':
        _write_json(job / 'transcript_zh.json', _transcript(audio_sha))
    _add_deep_extract(job, audio_sha, supplied_pl=source == 'supplied-pl')

    published = publisher.publish_job(job, tmp_path / 'library')
    episode = Path(published['episode_dir'])
    transcript = json.loads((episode / 'transcript_zh.json').read_bytes())
    assert transcript['timeline'] == _OUTPUT_TIMELINE
    assert transcript['audio_sha256'] == audio_sha
    assert (episode / 'point-listen.json').is_file()


def test_materialization_still_refuses_source_timeline(tmp_path, render_job, monkeypatch):
    job, audio_sha = render_job
    _add_deep_extract(job, audio_sha, supplied_pl=True)

    def materialize_source_timeline(document, _identity, **kwargs):
        return materialize_transcript_zh_from_document(document, None, **kwargs)

    monkeypatch.setattr(publisher, 'materialize_transcript_zh_from_document', materialize_source_timeline)
    _assert_publish_refused(job, tmp_path / 'library', '成片合成时轴无法与译稿对齐，禁止发布（D4）')


def _prepare_legacy_episode(tmp_path):
    library = tmp_path / 'library'
    job = tmp_path / 'jobs' / 'ep-legacy'
    job.mkdir(parents=True)
    _, mp3 = _make_wav_and_mp3(job)
    episode = library / 'episodes' / job.name
    episode.mkdir(parents=True)
    (episode / 'output.mp3').write_bytes(mp3.read_bytes())
    payload = _transcript(sha256_file(mp3))
    del payload['timeline']
    _write_json(episode / 'transcript_zh.json', payload)
    row = {
        'id': job.name,
        'title': '旧集原标题',
        'created_at': '2026-11-20T00:00:00+00:00',
        'duration_sec': 2.0,
        'source_job_id': job.name,
        'file': 'output.mp3',
    }
    _write_json(episode / 'episode.json', row)
    _write_json(job / 'state.json', {'title': '刷新旧集标题'})
    return job, library, row, payload


@pytest.mark.parametrize('republish', ['preserve', 'supplied-no-axis', 'supplied-source-axis', 'wrong-hash'])
def test_existing_episode_republish_keeps_transcript_compatibility(tmp_path, republish):
    job, library, row, payload = _prepare_legacy_episode(tmp_path)
    _write_json(library / 'library.json', {'schema': publisher.LIBRARY_SCHEMA, 'generation': 1, 'episodes': [row]})
    if republish == 'supplied-source-axis':
        payload['timeline'] = 'source.seconds'
    if republish == 'wrong-hash':
        payload['audio_sha256'] = 'b' * 64 if payload['audio_sha256'] == _AUDIO_SHA else _AUDIO_SHA
        _write_json(job / 'transcript_zh.json', payload)
        with pytest.raises(publisher.PublishError, match='中文译稿 audio_sha256 与当前成片不匹配'):
            publisher.publish_job(job, library)
        return
    if republish != 'preserve':
        payload['segments'][0]['zh'] = '旧集增量补绑后的译稿'
        _write_json(job / 'transcript_zh.json', payload)

    published = publisher.publish_job(job, library)
    assert published['title'] == '刷新旧集标题'
    assert json.loads((Path(published['episode_dir']) / 'transcript_zh.json').read_bytes()) == payload


def test_orphan_episode_with_missing_axis_counts_as_first_publish(tmp_path):
    job, library, _, payload = _prepare_legacy_episode(tmp_path)
    _add_deep_extract(job, payload['audio_sha256'], supplied_pl=True)
    listing = library / 'library.json'
    _write_json(listing, {'schema': publisher.LIBRARY_SCHEMA, 'generation': 1, 'episodes': []})
    before = listing.read_bytes()

    with pytest.raises(publisher.PublishError, match=re.escape(_TIMELINE_ERROR)):
        publisher.publish_job(job, library)
    assert listing.read_bytes() == before
    assert not (library / 'objects').exists()


def _summary():
    return validate_transcript_zh(json.dumps(_transcript()).encode('utf-8'))


def _require(summary, *, duration=2.0):
    from studio_sidecars import require_first_publish_seekable_transcript

    require_first_publish_seekable_transcript(summary, expected_audio_sha256=_AUDIO_SHA, duration_sec=duration)


@pytest.mark.parametrize('timeline', [
    None, '', 'source.seconds', 'output.mp3.seconds ', ' output.mp3.seconds',
    'output.mp3.seconds.v2', 'prefix.output.mp3.seconds', 'OUTPUT.MP3.SECONDS', 123,
])
def test_require_exact_output_timeline(timeline):
    summary = _summary()
    summary['timeline'] = timeline
    with pytest.raises(SidecarError, match=re.escape(_TIMELINE_ERROR)):
        _require(summary)


@pytest.mark.parametrize('audio_sha', [
    None, '', 'a' * 63, 'A' * 64, 'b' * 64, f'sha256:{_AUDIO_SHA}', f'{_AUDIO_SHA}\n',
])
def test_require_exact_lowercase_audio_sha(audio_sha):
    summary = _summary()
    summary['audio_sha256'] = audio_sha
    with pytest.raises(SidecarError, match=re.escape(_SHA_ERROR)):
        _require(summary)


@pytest.mark.parametrize('duration', [None, 0, -1, True, float('nan'), float('inf'), float('-inf'), 10**309])
def test_require_positive_finite_duration(duration):
    with pytest.raises(SidecarError, match=re.escape(_TIMING_ERROR)):
        _require(_summary(), duration=duration)


@pytest.mark.parametrize('field', ['t_start', 't_end'])
@pytest.mark.parametrize('value', [float('nan'), float('inf'), float('-inf'), True, 10**309])
def test_require_finite_real_timestamps(field, value):
    summary = _summary()
    summary['data']['segments'][0][field] = value
    with pytest.raises(SidecarError, match=re.escape(_TIMING_ERROR)):
        _require(summary)


@pytest.mark.parametrize('bad_segment', [None, {'t_start': -0.01, 't_end': 1}, {'t_start': 1.5, 't_end': 1}])
def test_require_valid_timing_even_for_segments_skipped_by_extractor(bad_segment):
    payload = _transcript()
    payload['segments'].append(bad_segment)
    summary = validate_transcript_zh(json.dumps(payload).encode('utf-8'))
    with pytest.raises(SidecarError, match=re.escape(_TIMING_ERROR)):
        _require(summary)


@pytest.mark.parametrize('segments', [[], [{'zh': ' ', 't_start': 0.0, 't_end': 1.0}]])
def test_require_structured_timed_lines_instead_of_text_fallback(segments):
    payload = {**_transcript(), 'segments': segments, 'text': _TEXT}
    summary = validate_transcript_zh(json.dumps(payload).encode('utf-8'))
    with pytest.raises(SidecarError, match=re.escape(_TIMING_ERROR)):
        _require(summary)


@pytest.mark.parametrize('start', [1.0, 2.0])
def test_require_accepts_draft_tolerance_boundary(start):
    payload = _transcript()
    payload['segments'][-1].update(t_start=start, t_end=2.12)
    _require(validate_transcript_zh(json.dumps(payload).encode('utf-8')))
