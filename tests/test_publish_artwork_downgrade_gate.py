"""第二十八关：再发布不得用更低阶封面顶掉库里更好封面。"""
from __future__ import annotations

import json
import sys
from pathlib import Path
from unittest.mock import patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import studio_publish_icloud as publisher
from studio_sidecars import build_point_listen_from_bound_segments, validate_transcript_zh
from test_studio_publish_sidecars import _deep_packet, _make_render_job, _write_json


def _jpeg(tag: bytes = b'ART') -> bytes:
    return (
        b'\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00'
        b'\xff\xdb\x00C\x00' + bytes(64)
        + b'\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00'
        + b'\xff\xc4\x00\x14\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00'
        + b'\xff\xda\x00\x08\x01\x01\x00\x00?\x00\x7f\xff\xd9' + tag
    )


@pytest.fixture(autouse=True)
def _stub_publish_hooks(monkeypatch):
    monkeypatch.setattr(publisher, '_require_audio_preflight', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_snapshot_library_or_refuse', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_restore_library_snapshot', lambda *a, **k: None)
    monkeypatch.setattr(publisher, '_discard_library_snapshot', lambda *a, **k: None)
    # 本文件测真封面闸，不 stub attach_cover。


def _add_sidecars(job: Path, audio_sha: str) -> None:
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
    _write_json(job / 'extract.live.json', _deep_packet(job.name, summary['transcript_hash'], packet_id='pkt-live'))
    points = build_point_listen_from_bound_segments(
        episode_id=job.name,
        audio_sha256=audio_sha,
        duration_sec=2.0,
        transcript_summary=summary,
        packet=packet,
    )
    assert points is not None
    _write_json(job / 'point-listen.json', points)


def _current(library: Path):
    catalog = json.loads((library / 'library.json').read_text(encoding='utf-8'))
    row = catalog['episodes'][0]
    return library / row['media_revision']['path'], row, catalog


def _drop_job_cover(job: Path) -> None:
    for name in ('cover.jpg', 'cover.png', 'cover.webp'):
        (job / name).unlink(missing_ok=True)
    meta = job / 'metadata.json'
    if meta.exists():
        data = json.loads(meta.read_text(encoding='utf-8'))
        data.pop('thumbnail_url', None)
        _write_json(meta, data)


def test_should_retain_published_artwork_helper():
    assert publisher.should_retain_published_artwork('provided', 'title') is True
    assert publisher.should_retain_published_artwork('provided', 'placeholder') is True
    assert publisher.should_retain_published_artwork('thumbnail', 'title') is True
    assert publisher.should_retain_published_artwork('title', 'placeholder') is True
    assert publisher.should_retain_published_artwork('provided', 'provided') is False
    assert publisher.should_retain_published_artwork('thumbnail', 'provided') is False
    assert publisher.should_retain_published_artwork('title', 'title') is False
    assert publisher.should_retain_published_artwork(None, 'title') is False
    assert publisher.should_retain_published_artwork('provided', None) is False
    assert publisher.artwork_kind_rank('provided') == 3
    assert publisher.artwork_kind_rank('bogus') is None


def test_should_retain_published_artwork_ranks_thumbnail_below_provided():
    # provided > thumbnail：任务只剩缩略图也算降级，保留库里原图。
    assert publisher.should_retain_published_artwork('provided', 'thumbnail') is True


def test_republish_keeps_provided_cover_when_job_drops_cover(tmp_path):
    job = tmp_path / 'jobs' / 'ep-provided'
    library = tmp_path / 'library'
    _, audio_sha = _make_render_job(job)
    _add_sidecars(job, audio_sha)
    jpeg = _jpeg(b'PROVIDED-KEEP')
    (job / 'cover.jpg').write_bytes(jpeg)
    with patch('studio_artwork.download_image', side_effect=AssertionError('no download')):
        publisher.publish_job(job, library)
    cur, row, _ = _current(library)
    assert row['artwork_kind'] == 'provided'
    assert (cur / 'cover.jpg').read_bytes() == jpeg

    _drop_job_cover(job)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)
    cur2, row2, catalog = _current(library)
    assert row2['artwork_kind'] == 'provided'
    assert row2['artwork'] == 'cover.jpg'
    assert (cur2 / 'cover.jpg').read_bytes() == jpeg
    assert catalog['generation'] == 2


def test_republish_keeps_thumbnail_when_job_drops_cover_and_thumb(tmp_path):
    job = tmp_path / 'jobs' / 'ep-thumb'
    library = tmp_path / 'library'
    _, audio_sha = _make_render_job(job)
    _add_sidecars(job, audio_sha)
    thumb = _jpeg(b'THUMB-KEEP')
    _write_json(job / 'metadata.json', {'thumbnail_url': 'https://example.com/t.jpg', 'title': '侧车测试节目'})
    with patch('studio_artwork.download_image', return_value=thumb):
        publisher.publish_job(job, library)
    cur, row, _ = _current(library)
    assert row['artwork_kind'] == 'thumbnail'
    assert (cur / row['artwork']).read_bytes() == thumb

    _drop_job_cover(job)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)
    cur2, row2, _ = _current(library)
    assert row2['artwork_kind'] == 'thumbnail'
    assert (cur2 / row2['artwork']).read_bytes() == thumb


def test_republish_allows_provided_cover_refresh(tmp_path):
    job = tmp_path / 'jobs' / 'ep-refresh'
    library = tmp_path / 'library'
    _, audio_sha = _make_render_job(job)
    _add_sidecars(job, audio_sha)
    first = _jpeg(b'FIRST')
    (job / 'cover.jpg').write_bytes(first)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)
    second = _jpeg(b'SECOND')
    (job / 'cover.jpg').write_bytes(second)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)
    cur, row, _ = _current(library)
    assert row['artwork_kind'] == 'provided'
    assert (cur / 'cover.jpg').read_bytes() == second


def test_republish_allows_title_to_title_refresh(tmp_path):
    job = tmp_path / 'jobs' / 'ep-title'
    library = tmp_path / 'library'
    _, audio_sha = _make_render_job(job)
    _add_sidecars(job, audio_sha)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)
    cur, row, _ = _current(library)
    assert row['artwork_kind'] in ('title', 'placeholder')
    before = (cur / row['artwork']).read_bytes()
    _drop_job_cover(job)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)
    cur2, row2, _ = _current(library)
    assert row2['artwork_kind'] in ('title', 'placeholder')
    # 等阶允许照写；字节可变可不变，但不允许降到缺封面。
    assert row2.get('artwork') in ('cover.jpg', 'cover.png', 'cover.webp')
    assert (cur2 / row2['artwork']).is_file()
    assert before  # 首发有封面


def test_republish_keeps_provided_when_incoming_is_only_thumbnail(tmp_path):
    job = tmp_path / 'jobs' / 'ep-prov-vs-thumb'
    library = tmp_path / 'library'
    _, audio_sha = _make_render_job(job)
    _add_sidecars(job, audio_sha)
    provided = _jpeg(b'PROVIDED-VS-THUMB')
    (job / 'cover.jpg').write_bytes(provided)
    with patch('studio_artwork.download_image', return_value=None):
        publisher.publish_job(job, library)

    _drop_job_cover(job)
    _write_json(job / 'metadata.json', {'thumbnail_url': 'https://example.com/t.jpg'})
    with patch('studio_artwork.download_image', return_value=_jpeg(b'ONLY-THUMB')):
        publisher.publish_job(job, library)
    cur2, row2, _ = _current(library)
    assert row2['artwork_kind'] == 'provided'
    assert (cur2 / 'cover.jpg').read_bytes() == provided
