"""First-publish display-title checks and explicit escape paths."""
import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import studio_publish_icloud as publisher
from studio_sidecars import build_point_listen_from_bound_segments, validate_transcript_zh
from test_studio_publish_sidecars import (
    _deep_packet,
    _make_render_job,
    _make_wav_and_mp3,
    _stub_hooks,
    _write_json,
)


_CHINESE_TITLE_ERROR = '新转首发展示标题缺少中文，禁止发布（一次做齐；无翻译额度时请显式允许英文标题）'
_URL_TITLE_ERROR = '新转首发展示标题不能是链接或空标题，禁止发布（一次做齐）'
_NOTICE = '已显式允许英文首发标题'
_ENGLISH = 'Creatine Expert: Creatine Is The Secret To Weight Loss'


def _add_first_publish_sidecars(job, audio_sha):
    transcript = {
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'segments': [
            {'id': 'seg-1', 'zh': '第一段中文译稿内容足够长', 't_start': 0.0, 't_end': 1.0},
            {'id': 'seg-2', 'zh': '第二段中文译稿内容足够长', 't_start': 1.0, 't_end': 2.0},
        ],
    }
    _write_json(job / 'transcript_zh.json', transcript)
    summary = validate_transcript_zh((job / 'transcript_zh.json').read_bytes())
    packet = _deep_packet(job.name, summary['transcript_hash'])
    _write_json(job / 'extract.json', packet)
    points = build_point_listen_from_bound_segments(
        episode_id=job.name, audio_sha256=audio_sha, duration_sec=2.0,
        transcript_summary=summary, packet=packet,
    )
    assert points is not None
    _write_json(job / 'point-listen.json', points)


@pytest.fixture
def ready_job(tmp_path):
    job = tmp_path / 'jobs' / 'ep-english-title'
    _, audio_sha = _make_render_job(job)
    _write_json(job / 'state.json', {'title': _ENGLISH, 'status': 'complete', 'action': 'render'})
    _add_first_publish_sidecars(job, audio_sha)
    return job, tmp_path / 'library'


def _assert_refused(job, library, message=_CHINESE_TITLE_ERROR, **kwargs):
    with pytest.raises(publisher.PublishError) as error:
        publisher.publish_job(job, library, **kwargs)
    assert str(error.value) == message
    assert not (library / 'library.json').exists()
    assert not (library / 'objects').exists()


@pytest.mark.parametrize('title', ['肌酸对谈', '肌酸对谈 · The Diary Of A CEO'])
def test_require_first_publish_chinese_title_accepts_chinese_and_mixed(title):
    publisher.require_first_publish_chinese_title(title)


def test_require_first_publish_chinese_title_blocks_english_unless_allowed():
    with pytest.raises(publisher.PublishError) as error:
        publisher.require_first_publish_chinese_title(_ENGLISH)
    assert str(error.value) == _CHINESE_TITLE_ERROR
    publisher.require_first_publish_chinese_title(_ENGLISH, allowed=True)


@pytest.mark.parametrize('title', [
    'https://www.youtube.com/watch?v=Jk7RAkFN4vk', 'https://youtu.be/Jk7RAkFN4vk',
    'https://example.com/肌酸', 'www.example.com/ep', '', '   ', None,
])
@pytest.mark.parametrize(('allowed', 'message'), [(False, _CHINESE_TITLE_ERROR), (True, _URL_TITLE_ERROR)])
def test_require_first_publish_chinese_title_always_rejects_url_or_empty(title, allowed, message):
    with pytest.raises(publisher.PublishError) as error:
        publisher.require_first_publish_chinese_title(title, allowed=allowed)
    assert str(error.value) == message


def test_first_publish_blocks_untranslated_english_without_escape(ready_job):
    job, library = ready_job
    title = publisher.remember_source_title(job, source_title=_ENGLISH, translator=lambda _: None)
    assert title == _ENGLISH
    _assert_refused(job, library)


def test_first_publish_blocks_direct_english_state_title(ready_job):
    job, library = ready_job
    assert not (job / 'metadata.json').exists()
    _assert_refused(job, library)


def test_first_publish_allows_english_with_explicit_param_escape(ready_job, capsys):
    job, library = ready_job
    metadata = job / 'metadata.json'
    _write_json(metadata, {'allow_untranslated_title': False, 'source_title': _ENGLISH})
    published = publisher.publish_job(job, library, allow_untranslated_title=True)
    episode = json.loads((Path(published['episode_dir']) / 'episode.json').read_bytes())
    assert episode['title'] == _ENGLISH
    assert episode['title_status'] == 'untranslated'
    assert json.loads(metadata.read_bytes()) == {
        'allow_untranslated_title': False, 'source_title': _ENGLISH, 'title_status': 'untranslated',
    }
    assert _NOTICE in capsys.readouterr().err


def test_first_publish_metadata_escape(ready_job):
    job, library = ready_job
    _write_json(job / 'metadata.json', {'allow_untranslated_title': True})
    assert publisher.publish_job(job, library)['title'] == _ENGLISH


@pytest.mark.parametrize('raw', [b'{', b'[]', b'{}', b'{"allow_untranslated_title":"true"}',
                                 b'{"allow_untranslated_title":1}', b'{"allow_untranslated_title":false}'])
def test_first_publish_metadata_escape_requires_boolean_true(ready_job, raw):
    job, library = ready_job
    (job / 'metadata.json').write_bytes(raw)
    _assert_refused(job, library)


@pytest.mark.parametrize(('explicit', 'message'), [(False, _CHINESE_TITLE_ERROR), ('true', 'allow_untranslated_title 参数必须是布尔值')])
def test_first_publish_explicit_argument_overrides_metadata(ready_job, explicit, message):
    job, library = ready_job
    _write_json(job / 'metadata.json', {'allow_untranslated_title': True})
    _assert_refused(job, library, message, allow_untranslated_title=explicit)


@pytest.mark.parametrize(('metadata_escape', 'flags', 'expected'), [
    (False, [], 1), (False, ['--allow-untranslated-title'], 0), (True, [], 0),
])
def test_first_publish_cli_escape_flag(ready_job, capsys, metadata_escape, flags, expected):
    job, library = ready_job
    if metadata_escape:
        _write_json(job / 'metadata.json', {'allow_untranslated_title': True})
    assert publisher.main(['--job-dir', str(job), '--library', str(library), '--no-device', *flags]) == expected
    stderr = capsys.readouterr().err
    if expected == 0:
        assert (library / 'library.json').exists()
        assert json.loads((job / 'metadata.json').read_bytes())['title_status'] == 'untranslated'
        assert _NOTICE in stderr
    else:
        assert not (library / 'library.json').exists()
        assert _CHINESE_TITLE_ERROR in stderr
        assert _NOTICE not in stderr


def test_first_publish_cli_rejects_abbreviated_escape_flag(ready_job):
    job, library = ready_job
    with pytest.raises(SystemExit) as error:
        publisher.main(['--job-dir', str(job), '--library', str(library), '--no-device', '--allow-untranslated'])
    assert error.value.code == 2
    assert not (library / 'library.json').exists()


@pytest.mark.parametrize('refresh', [False, True])
def test_first_publish_rejects_linked_metadata_escape(ready_job, tmp_path, monkeypatch, capsys, refresh):
    job, library = ready_job
    target = tmp_path / 'external-metadata.json'
    _write_json(target, {'allow_untranslated_title': True, 'source_title': 'Untrusted title'})
    before = target.read_bytes()
    metadata = job / 'metadata.json'
    metadata.symlink_to(target)
    assert publisher.episode_title(job, job.name) == _ENGLISH
    monkeypatch.setattr(publisher, 'fetch_youtube_metadata', lambda *a, **k: {'source_title': _ENGLISH})
    monkeypatch.setattr(publisher, 'translate_episode_topic', lambda *a, **k: None)
    flags = ['--refresh-title'] if refresh else []
    assert publisher.main(['--job-dir', str(job), '--library', str(library), '--no-device', *flags]) == 1
    stderr = capsys.readouterr().err
    assert _CHINESE_TITLE_ERROR in stderr
    assert _NOTICE not in stderr
    assert not (library / 'library.json').exists()
    assert target.read_bytes() == before
    if refresh:
        assert not metadata.is_symlink()
        assert 'allow_untranslated_title' not in json.loads(metadata.read_bytes())


def test_first_publish_chinese_display_title_does_not_use_escape(ready_job, capsys):
    job, library = ready_job
    publisher.remember_source_title(job, source_title=_ENGLISH, translator=lambda _: '肌酸对谈')
    published = publisher.publish_job(job, library, allow_untranslated_title=True)
    episode = json.loads((Path(published['episode_dir']) / 'episode.json').read_bytes())
    assert episode['title'] == '肌酸对谈'
    assert episode.get('title_status') != 'untranslated'
    assert json.loads((job / 'metadata.json').read_bytes())['title_status'] == 'translated'
    assert _NOTICE not in capsys.readouterr().err


@pytest.mark.parametrize('title', ['https://youtu.be/Jk7RAkFN4vk', 'https://example.com/肌酸', ''])
@pytest.mark.parametrize(('allowed', 'message'), [(False, _CHINESE_TITLE_ERROR), (True, _URL_TITLE_ERROR)])
def test_first_publish_rejects_final_url_or_empty_title(ready_job, monkeypatch, title, allowed, message):
    job, library = ready_job
    monkeypatch.setattr(publisher, 'episode_title', lambda *_: title)
    _assert_refused(job, library, message, allow_untranslated_title=allowed)


def test_one_pass_gate_precedes_title_gate(ready_job, capsys):
    job, library = ready_job
    for sidecar in ('extract.json', 'point-listen.json'):
        (job / sidecar).unlink()
    with pytest.raises(publisher.PublishError, match='导读.*一次做齐'):
        publisher.publish_job(job, library)
    assert not (job / 'metadata.json').exists()
    assert _NOTICE not in capsys.readouterr().err


def test_seekable_gate_precedes_title_gate(ready_job):
    job, library = ready_job
    transcript = job / 'transcript_zh.json'
    data = json.loads(transcript.read_bytes())
    del data['timeline']
    _write_json(transcript, data)
    with pytest.raises(publisher.PublishError, match='译稿缺少成片轴'):
        publisher.publish_job(job, library)


def test_first_publish_failed_catalog_write_leaves_no_escape_metadata_or_notice(ready_job, monkeypatch, capsys):
    job, library = ready_job
    metadata = job / 'metadata.json'
    _write_json(metadata, {'source_title': _ENGLISH, 'other': 'keep me'})
    before = metadata.read_bytes()

    def fail_write(*args, **kwargs):
        raise OSError('simulated catalog error')

    monkeypatch.setattr(publisher, '_write_snapshot', fail_write)
    with pytest.raises(publisher.PublishError, match='simulated catalog error'):
        publisher.publish_job(job, library, allow_untranslated_title=True)
    assert metadata.read_bytes() == before
    assert not (library / 'library.json').exists()
    assert _NOTICE not in capsys.readouterr().err


def test_existing_episode_english_republish_without_escape(tmp_path, capsys):
    job = tmp_path / 'jobs' / 'ep-shelf-help'
    job.mkdir(parents=True)
    _, audio = _make_wav_and_mp3(job)
    library = tmp_path / 'library'
    episode = library / 'episodes' / job.name
    episode.mkdir(parents=True)
    (episode / 'output.mp3').write_bytes(audio.read_bytes())
    _write_json(episode / 'transcript_zh.json', {'segments': [{'id': 's1', 'zh': '历史旧集已有中文译稿'}]})
    row = {
        'id': job.name, 'title': 'Shelf Help', 'created_at': '2026-12-01T00:00:00+00:00',
        'duration_sec': 2, 'source_job_id': job.name, 'file': 'output.mp3',
    }
    _write_json(episode / 'episode.json', row)
    _write_json(library / 'library.json', {'schema': publisher.LIBRARY_SCHEMA, 'episodes': [row]})
    _write_json(job / 'state.json', {'title': 'Shelf Help English Title Refresh'})

    assert publisher.publish_job(job, library)['title'] == 'Shelf Help English Title Refresh'
    assert not (job / 'metadata.json').exists()
    assert _NOTICE not in capsys.readouterr().err


def test_orphan_dir_english_first_publish_preserves_catalog(ready_job):
    job, library = ready_job
    orphan = library / 'episodes' / job.name
    orphan.mkdir(parents=True)
    (orphan / 'output.mp3').write_bytes(b'orphan audio')
    catalog = library / 'library.json'
    _write_json(catalog, {'schema': publisher.LIBRARY_SCHEMA, 'generation': 1, 'episodes': []})
    before = catalog.read_bytes()

    with pytest.raises(publisher.PublishError) as error:
        publisher.publish_job(job, library)
    assert str(error.value) == _CHINESE_TITLE_ERROR
    assert catalog.read_bytes() == before
    assert (orphan / 'output.mp3').read_bytes() == b'orphan audio'
    assert not (library / 'objects').exists()


def test_should_retain_published_chinese_title_helper():
    assert publisher.should_retain_published_chinese_title('侧车测试节目', _ENGLISH) is True
    assert publisher.should_retain_published_chinese_title('侧车测试节目', _ENGLISH, allowed=True) is False
    assert publisher.should_retain_published_chinese_title('侧车测试节目', '更新后的中文标题') is False
    assert publisher.should_retain_published_chinese_title(_ENGLISH, 'Other English') is False
    assert publisher.should_retain_published_chinese_title(None, _ENGLISH) is False
    assert publisher.should_retain_published_chinese_title('侧车测试节目', None) is True
    # 第二十九关：双方中文时，更短 incoming 须保留库里。
    assert publisher.should_retain_published_chinese_title('肌酸科学完整深度对谈', '肌酸') is True
    assert publisher.should_retain_published_chinese_title('肌酸科学 · Huberman Lab', '肌酸科学') is True
    assert publisher.should_retain_published_chinese_title('肌酸', '肌酸科学完整深度对谈') is False
    assert publisher.should_retain_published_chinese_title('肌酸科学', '肌酸科学') is False


def _publish_chinese_episode(tmp_path, job_name='ep-cn-title'):
    job = tmp_path / 'jobs' / job_name
    _, audio_sha = _make_render_job(job)
    _write_json(job / 'state.json', {'title': '侧车测试节目', 'status': 'complete', 'action': 'render'})
    _write_json(job / 'metadata.json', {
        'display_title': '侧车测试节目',
        'title': '侧车测试节目',
        'title_status': 'translated',
        'source_title': _ENGLISH,
    })
    _add_first_publish_sidecars(job, audio_sha)
    library = tmp_path / 'library'
    published = publisher.publish_job(job, library)
    assert published['title'] == '侧车测试节目'
    return job, library, published


def _rewrite_job_english_title(job, title=_ENGLISH):
    _write_json(job / 'state.json', {'title': title, 'status': 'complete', 'action': 'render'})
    meta = {
        'source_title': title,
        'title': title,
        'title_status': 'untranslated',
    }
    _write_json(job / 'metadata.json', meta)


def test_republish_keeps_library_chinese_title_without_allow(tmp_path):
    job, library, _ = _publish_chinese_episode(tmp_path)
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    generation = catalog.get('generation')
    _rewrite_job_english_title(job)
    published = publisher.publish_job(job, library)
    assert published['title'] == '侧车测试节目'
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    assert catalog['episodes'][0]['title'] == '侧车测试节目'
    assert catalog.get('generation') == generation + 1


def test_republish_allows_english_title_with_explicit_escape(tmp_path):
    job, library, _ = _publish_chinese_episode(tmp_path, job_name='ep-cn-allow')
    _rewrite_job_english_title(job, 'Allowed English Republish Title')
    published = publisher.publish_job(job, library, allow_untranslated_title=True)
    assert published['title'] == 'Allowed English Republish Title'


def test_republish_updates_to_better_chinese_title(tmp_path):
    job, library, _ = _publish_chinese_episode(tmp_path, job_name='ep-cn-better')
    better = '更新后的中文标题更贴切'
    _write_json(job / 'state.json', {'title': better, 'status': 'complete', 'action': 'render'})
    _write_json(job / 'metadata.json', {
        'display_title': better,
        'title': better,
        'title_status': 'translated',
        'source_title': _ENGLISH,
    })
    published = publisher.publish_job(job, library)
    assert published['title'] == better


def test_republish_legacy_flat_keeps_chinese_title_without_allow(tmp_path):
    job, library, _ = _publish_chinese_episode(tmp_path, job_name='ep-cn-legacy')
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    row = catalog['episodes'][0]
    rev_path = library / row['media_revision']['path']
    legacy = library / 'episodes' / job.name
    if legacy.exists():
        import shutil
        shutil.rmtree(legacy)
    import shutil
    shutil.copytree(rev_path, legacy)
    flat = {
        'id': job.name,
        'title': '侧车测试节目',
        'created_at': row['created_at'],
        'duration_sec': row['duration_sec'],
        'source_job_id': job.name,
        'file': 'output.mp3',
    }
    _write_json(legacy / 'episode.json', flat)
    _write_json(library / 'library.json', {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': catalog.get('generation', 1),
        'episodes': [flat],
    })
    _rewrite_job_english_title(job)
    published = publisher.publish_job(job, library)
    assert published['title'] == '侧车测试节目'
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    assert catalog['episodes'][0]['title'] == '侧车测试节目'


def _rewrite_job_chinese_title(job, title: str, *, channel: str | None = None):
    _write_json(job / 'state.json', {'title': title, 'status': 'complete', 'action': 'render'})
    meta = {
        'display_title': title,
        'title': title,
        'title_status': 'translated',
        'source_title': _ENGLISH,
    }
    if channel:
        meta['channel'] = channel
    _write_json(job / 'metadata.json', meta)


def _publish_rich_chinese_episode(tmp_path, title: str, job_name='ep-cn-rich', *, channel: str | None = None):
    job = tmp_path / 'jobs' / job_name
    _, audio_sha = _make_render_job(job)
    _rewrite_job_chinese_title(job, title, channel=channel)
    _add_first_publish_sidecars(job, audio_sha)
    library = tmp_path / 'library'
    published = publisher.publish_job(job, library)
    assert published['title'] == title
    return job, library, published


def test_c29_republish_keeps_longer_chinese_title_when_job_shorter(tmp_path):
    long_title = '肌酸科学完整深度对谈'
    job, library, _ = _publish_rich_chinese_episode(tmp_path, long_title, job_name='ep-c29-short')
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    generation = catalog.get('generation')
    _rewrite_job_chinese_title(job, '肌酸')
    published = publisher.publish_job(job, library)
    assert published['title'] == long_title
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    assert catalog['episodes'][0]['title'] == long_title
    assert catalog.get('generation') == generation + 1


def test_c29_republish_keeps_title_when_channel_suffix_dropped(tmp_path):
    long_title = '肌酸科学 · Huberman Lab'
    job, library, _ = _publish_rich_chinese_episode(
        tmp_path, long_title, job_name='ep-c29-channel', channel='Huberman Lab',
    )
    _rewrite_job_chinese_title(job, '肌酸科学')
    published = publisher.publish_job(job, library)
    assert published['title'] == long_title
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    assert catalog['episodes'][0]['title'] == long_title


def test_c29_republish_updates_when_chinese_title_longer(tmp_path):
    job, library, _ = _publish_rich_chinese_episode(tmp_path, '肌酸', job_name='ep-c29-longer')
    better = '肌酸科学完整深度对谈'
    _rewrite_job_chinese_title(job, better)
    published = publisher.publish_job(job, library)
    assert published['title'] == better


def test_c29_republish_allows_equal_length_chinese_refresh(tmp_path):
    title = '侧车测试节目'
    job, library, _ = _publish_rich_chinese_episode(tmp_path, title, job_name='ep-c29-equal')
    # Same length, different characters — editorial rename of equal width should still write.
    other = '节目标题六字'
    assert len(other) == len(title)
    _rewrite_job_chinese_title(job, other)
    published = publisher.publish_job(job, library)
    assert published['title'] == other
