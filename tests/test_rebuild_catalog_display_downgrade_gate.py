"""第三十一关：重建资料库清单不得用更薄展示字段盖掉目录已有更好字段。"""
from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))

import studio_publish_icloud as publisher


JOB = 'job_c31_rebuild_display_0001'


def _write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def _legacy_library(
    tmp_path: Path,
    *,
    catalog_title: str,
    disk_title: str,
    catalog_art: str = 'provided',
    disk_art: str = 'placeholder',
    catalog_duration=321.0,
    disk_duration=None,
    starred: bool = True,
    with_media_revision: bool = False,
):
    library = tmp_path / 'library'
    episode = library / 'episodes' / JOB
    episode.mkdir(parents=True)
    disk = {
        'title': disk_title,
        'created_at': '2026-09-01T00:00:00+00:00',
        'duration_sec': disk_duration,
        'file': 'output.mp3',
        'artwork': 'cover.jpg',
        'artwork_kind': disk_art,
    }
    _write_json(episode / 'episode.json', disk)
    (episode / 'output.mp3').write_bytes(b'audio')
    (episode / 'cover.jpg').write_bytes(b'img')
    row = {
        'id': JOB,
        'title': catalog_title,
        'created_at': '2026-09-01T00:00:00+00:00',
        'duration_sec': catalog_duration,
        'source_job_id': JOB,
        'file': 'output.mp3',
        'artwork': 'cover.jpg',
        'artwork_kind': catalog_art,
    }
    if starred:
        row['starred'] = True
    if with_media_revision:
        row['media_revision'] = {
            'sha256': 'a' * 64,
            'path': f'episodes/{JOB}',
            'previous_path': '',
            'resume_policy': 'reset_unmapped',
            'files': {'output.mp3': {'sha256': 'b' * 64, 'size': 5}},
        }
    catalog = {
        'schema': publisher.LIBRARY_SCHEMA,
        'generation': 7,
        'updated_at': '2026-09-01T00:00:00+00:00',
        'episodes': [row],
        'transactions': {},
    }
    _write_json(library / 'library.json', catalog)
    return library


def test_should_retain_published_duration_helper():
    assert publisher.should_retain_published_duration(321.0, None) is True
    assert publisher.should_retain_published_duration(321, False) is True
    assert publisher.should_retain_published_duration(321.0, 100.0) is False
    assert publisher.should_retain_published_duration(None, None) is False
    assert publisher.should_retain_published_duration('x', None) is False


def test_c31_rebuild_keeps_chinese_title_artwork_and_duration(tmp_path):
    library = _legacy_library(
        tmp_path,
        catalog_title='中文深度标题：很长的一期内容说明',
        disk_title='Short EN',
        catalog_art='provided',
        disk_art='placeholder',
        catalog_duration=321.0,
        disk_duration=None,
    )
    before = json.loads((library / 'library.json').read_text(encoding='utf-8'))['episodes'][0]
    payload = publisher.rebuild_library(library)
    after = payload['episodes'][0]
    assert after['title'] == before['title']
    assert after['artwork_kind'] == 'provided'
    assert after['artwork'] == 'cover.jpg'
    assert after['duration_sec'] == 321.0
    assert after.get('starred') is True
    assert payload['generation'] == 8


def test_c31_rebuild_keeps_longer_chinese_when_disk_shorter(tmp_path):
    library = _legacy_library(
        tmp_path,
        catalog_title='肌酸科学完整深度对谈',
        disk_title='肌酸',
        catalog_art='thumbnail',
        disk_art='title',
        catalog_duration=200,
        disk_duration=200,
    )
    after = publisher.rebuild_library(library)['episodes'][0]
    assert after['title'] == '肌酸科学完整深度对谈'
    assert after['artwork_kind'] == 'thumbnail'


def test_c31_rebuild_writes_longer_chinese_and_better_artwork(tmp_path):
    library = _legacy_library(
        tmp_path,
        catalog_title='肌酸',
        disk_title='肌酸科学完整深度对谈',
        catalog_art='title',
        disk_art='provided',
        catalog_duration=None,
        disk_duration=180.5,
    )
    after = publisher.rebuild_library(library)['episodes'][0]
    assert after['title'] == '肌酸科学完整深度对谈'
    assert after['artwork_kind'] == 'provided'
    assert after['duration_sec'] == 180.5


def test_c31_rebuild_equal_chinese_refresh_allowed(tmp_path):
    title = '肌酸科学'
    library = _legacy_library(
        tmp_path,
        catalog_title=title,
        disk_title=title,
        catalog_art='provided',
        disk_art='provided',
        catalog_duration=100,
        disk_duration=110,
    )
    after = publisher.rebuild_library(library)['episodes'][0]
    assert after['title'] == title
    assert after['duration_sec'] == 110


def test_c31_rebuild_skips_media_revision_rows(tmp_path):
    library = _legacy_library(
        tmp_path,
        catalog_title='中文深度标题：很长的一期内容说明',
        disk_title='Short EN',
        with_media_revision=True,
    )
    after = publisher.rebuild_library(library)['episodes'][0]
    assert after['title'] == '中文深度标题：很长的一期内容说明'
    assert 'media_revision' in after


def test_c31_episode_record_helper_retains_without_writing_catalog(tmp_path):
    library = _legacy_library(
        tmp_path,
        catalog_title='中文标题保留',
        disk_title='EN only',
        catalog_art='provided',
        disk_art='title',
        catalog_duration=99,
        disk_duration=None,
    )
    previous = json.loads((library / 'library.json').read_text(encoding='utf-8'))['episodes'][0]
    record = publisher._episode_record(library / 'episodes' / JOB, previous)
    assert record is not None
    assert record['title'] == '中文标题保留'
    assert record['artwork_kind'] == 'provided'
    assert record['duration_sec'] == 99
