#!/usr/bin/env python3
"""Copy a finished studio episode into the personal iCloud Drive library.

The iPhone app reads the same folder. Preview renders are not published.
Failures are the caller's problem to swallow: this module raises PublishError
and does not know about studio exit codes.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlsplit

import studio_original_pending as original_pending
import studio_original_zh as zh
from library_write_guard import (
    CatalogBaseline,
    CatalogWriteGuardError,
    atomic_write_guarded_catalog,
    decode_catalog_bytes,
    ensure_no_evicted_library_placeholder,
    load_local_catalog_baseline,
)
from studio_document import check_source_coverage
from studio_edge_input import (EDGE_INPUT_VERSION, SILENCE_FRAMES, SILENCE_RATE, clean_tts_text,
                               speakable_tts, valid_edge_input)
from studio_recovery import _sync_dir, decode_json_object
from studio_sidecars import (
    EXTRACT_FILES,
    FIRST_PUBLISH_AUDIO_SHA_ERROR,
    FIRST_PUBLISH_TIMELINE_ERROR,
    FIRST_PUBLISH_TIMING_ERROR,
    OUTPUT_TIMELINE,
    POINT_LISTEN_FILE,
    POINT_LISTEN_UNBOUND_REASON,
    REPUBLISH_TRANSCRIPT_DOWNGRADE_ERROR,
    SIDECAR_FILES,
    SidecarError,
    TRANSCRIPT_FILE,
    build_point_listen_from_bound_segments,
    decode_json_strict,
    materialize_transcript_zh_from_document,
    require_first_publish_seekable_transcript,
    extract_packet_downgrades_showable_deep,
    point_listen_thins_published,
    validate_extract_packet,
    validate_point_listen,
    validate_transcript_zh,
    transcript_loses_published_chinese,
    transcript_drops_published_lines,
    transcript_incoming_undecodable_by_app,
    point_listen_drops_published_rows,
    point_listen_incoming_undecodable_by_app,
    _rebind_kept_point_listen_to_incoming,
    restore_published_summary_line,
    restore_published_point_listen_chinese,
    restore_published_extract_body_chinese,
    _point_listen_is_app_readable_chinese_main_path,
    should_skip_english_point_listen_when_absent,
    should_skip_undecodable_point_listen_when_absent,
    rebind_point_listen_to_ready_deep,
)
from studio_speakers import validate_speaker_voices
from temporary_audio import sha256_file
from studio_urls import is_public_https

LIBRARY_NAME = '中文播客私人库'
LIBRARY_SCHEMA = 'private-listen.library.v2'
AUDIO_NAME = 'output.mp3'
RENDER_FILES = ('document.json', 'source-identity.json', 'render-identity.json')
_JOB_ID = re.compile(r'^[A-Za-z0-9_-]{1,80}$')
_YOUTUBE_ID = re.compile(r'^[A-Za-z0-9_-]{6,32}$')
_YOUTUBE_HOSTS = {
    'youtube.com',
    'www.youtube.com',
    'm.youtube.com',
    'music.youtube.com',
}
# Phone title: Chinese topic, then the original show name. Brands are not translated.
DISPLAY_SEPARATOR = ' · '
_PROVIDERS = ('deepseek', 'qwen')
FIRST_PUBLISH_CHINESE_TITLE_ERROR = (
    '新转首发展示标题缺少中文，禁止发布（一次做齐；无翻译额度时请显式允许英文标题）'
)
FIRST_PUBLISH_URL_TITLE_ERROR = '新转首发展示标题不能是链接或空标题，禁止发布（一次做齐）'


class PublishError(Exception):
    """Message is safe to print. It is not a studio job failure."""


def default_library_root() -> Path:
    override = os.environ.get('PRIVATE_LISTEN_LIBRARY', '').strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / 'Library' / 'Mobile Documents' / 'com~apple~CloudDocs' / LIBRARY_NAME


def read_json(path: Path):
    try:
        return json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError, RecursionError):
        return None


def atomic_write_json(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f'.{path.name}.{os.getpid()}.tmp')
    try:
        with temporary.open('w', encoding='utf-8') as handle:
            handle.write(json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False) + '\n')
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def record_status(job_dir: Path, *, ok: bool, error: str | None = None, episode_dir: str | None = None, episode_id: str | None = None) -> None:
    atomic_write_json(Path(job_dir) / 'private-listen.json', {
        'ok': bool(ok),
        'error': error,
        'episode_dir': episode_dir,
        'episode_id': episode_id,
        'published_at': datetime.now(timezone.utc).isoformat(timespec='seconds'),
    })


def youtube_id_from_url(value: str) -> str | None:
    try:
        parsed = urlsplit(str(value).strip())
    except ValueError:
        return None
    host = (parsed.hostname or '').casefold()
    ident = ''
    if host == 'youtu.be':
        ident = parsed.path.strip('/').split('/')[0]
    elif host in _YOUTUBE_HOSTS:
        if parsed.path == '/watch':
            ident = parse_qs(parsed.query).get('v', [''])[0]
        else:
            for prefix in ('/embed/', '/shorts/', '/live/', '/v/'):
                if parsed.path.startswith(prefix):
                    ident = parsed.path[len(prefix):].split('/')[0]
                    break
    return ident if _YOUTUBE_ID.fullmatch(ident or '') else None


def _valid_youtube_id(value) -> str | None:
    if isinstance(value, str) and _YOUTUBE_ID.fullmatch(value):
        return value
    return None


def _source_dict(job: Path, name: str):
    data = read_json(job / name)
    if not isinstance(data, dict):
        return None
    if name == 'config.json':
        source = data.get('source')
        return source if isinstance(source, dict) else None
    return data


def looks_like_url_title(value: str) -> bool:
    """True when the whole string is a link, not a sentence that mentions one."""
    text = value.strip()
    if not text:
        return False
    if youtube_id_from_url(text):
        return True
    lowered = text.casefold()
    if lowered.startswith(('http://', 'https://', '//')):
        return True
    if '://' in lowered and ' ' not in text:
        return True
    if re.match(r'^(?:www\.|m\.|music\.)?youtube\.com/\S', lowered):
        return True
    if lowered.startswith('youtu.be/'):
        return True
    if lowered.startswith('www.') and ' ' not in text:
        return True
    return False


def human_title(value, limit: int = 500) -> str | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or looks_like_url_title(text):
        return None
    return text[:limit]


def contains_cjk(text: str) -> bool:
    return any('\u4e00' <= char <= '\u9fff' for char in text)




_ARTWORK_KIND_RANK = {
    'provided': 3,
    'thumbnail': 2,
    'title': 1,
    'placeholder': 0,
}


def artwork_kind_rank(kind: object) -> int | None:
    if not isinstance(kind, str):
        return None
    return _ARTWORK_KIND_RANK.get(kind)


def should_retain_published_artwork(published_kind: object, incoming_kind: object) -> bool:
    """True when republish would replace library artwork with a strictly worse kind.

    第二十八关：库里已是 provided / thumbnail（或 title）时，任务落到更低阶的
    title / placeholder 不得顶掉；等阶或升级照写。首发不走此闸。
    """
    published_rank = artwork_kind_rank(published_kind)
    incoming_rank = artwork_kind_rank(incoming_kind)
    if published_rank is None or incoming_rank is None:
        return False
    return incoming_rank < published_rank


def should_retain_published_chinese_title(
    published_title: object,
    incoming_title: object,
    *,
    allowed: bool = False,
) -> bool:
    """True when republish would drop or thin a library CJK title without an explicit allow.

    第二十六关：库里已有中文展示标题时，任务纯英文（或非中文）且未显式允许 → 保留库里标题。
    第二十九关：双方都是中文时，incoming strip 后长度严格小于 published → 保留库里更长标题。
    等长或更长中文照写；首发仍走 require_first_publish_chinese_title；旧集本就英文的刷新返回 False。
    """
    if allowed:
        return False
    if not isinstance(published_title, str) or not contains_cjk(published_title):
        return False
    if isinstance(incoming_title, str) and contains_cjk(incoming_title):
        # 第二十九关：中文→更短中文不得顶掉。
        return len(incoming_title.strip()) < len(published_title.strip())
    return True


def should_retain_published_duration(published_duration: object, incoming_duration: object) -> bool:
    """True when rebuild would clear a known duration with a missing disk duration.

    第三十一关：重建资料库清单时，磁盘 episode.json 缺时长不得把目录里已有有效时长盖成空。
    双方都有数值时照写磁盘（允许刷新）；目录本无有效时长则不保留。
    """
    if isinstance(published_duration, bool) or not isinstance(published_duration, (int, float)):
        return False
    if isinstance(incoming_duration, bool) or not isinstance(incoming_duration, (int, float)):
        return True
    return False


def require_first_publish_chinese_title(title: object, *, allowed: bool = False) -> None:
    if not isinstance(title, str) or not title.strip() or looks_like_url_title(title):
        raise PublishError(FIRST_PUBLISH_URL_TITLE_ERROR if allowed else FIRST_PUBLISH_CHINESE_TITLE_ERROR)
    if not allowed and not contains_cjk(title):
        raise PublishError(FIRST_PUBLISH_CHINESE_TITLE_ERROR)


def _clean_show(value) -> str | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or looks_like_url_title(text):
        return None
    return text[:200]


def topic_without_show(title: str, channel: str | None) -> str:
    """Drop a trailing or leading show name so it can be appended unchanged."""
    topic = title.strip()
    show = (channel or '').strip()
    if not show:
        return topic
    escaped = re.escape(show)
    patterns = (
        rf'\s*(?:[\|\-–—:：]|·)\s*{escaped}\s*$',
        rf'^{escaped}\s*(?:[\|\-–—:：]|·)\s*',
        rf'\s*[（(]\s*{escaped}\s*[）)]\s*$',
    )
    for pattern in patterns:
        updated = re.sub(pattern, '', topic, flags=re.IGNORECASE).strip()
        if updated and updated != topic:
            return updated
    return topic


def compose_display_title(topic: str, channel: str | None) -> str:
    """`中文主题 · Huberman`. The show name stays in its original spelling."""
    text = topic.strip()
    show = _clean_show(channel)
    if not show or show.casefold() in text.casefold():
        return text[:500]
    suffix = f'{DISPLAY_SEPARATOR}{show}'
    if len(text) + len(suffix) <= 500:
        return text + suffix
    room = 500 - len(suffix)
    if room <= 0:
        return show[:500]
    return text[:room].rstrip() + suffix


def _metadata_dict(job: Path) -> dict:
    try:
        data = json.loads(original_pending.read_bytes(job / 'metadata.json').decode('utf-8'))
    except (OSError, ValueError, RecursionError, original_pending.IntakeError):
        return {}
    return data if isinstance(data, dict) else {}


def _state_dict(job: Path) -> dict:
    data = read_json(job / 'state.json')
    return dict(data) if isinstance(data, dict) else {}


def episode_title(job: Path, job_id: str) -> str:
    """Title written into the phone library. Never a URL.

    Preference: Chinese display_title, then any Chinese candidate, then the
    English source topic with the original show name, then channel plus
    video id, then the job id. A stored https link is not a candidate.
    """
    metadata = _metadata_dict(job)
    state = _state_dict(job)
    show = _clean_show(metadata.get('channel') or metadata.get('uploader'))
    video_id = episode_youtube_id(job)
    display = human_title(metadata.get('display_title'))
    if display and contains_cjk(display):
        return display
    chinese: list[str] = []
    other: list[str] = []
    for candidate in (metadata.get('source_title'), metadata.get('title'), state.get('title')):
        text = human_title(candidate)
        if not text:
            continue
        if contains_cjk(text):
            chinese.append(text)
        else:
            other.append(text)
    if chinese:
        return compose_display_title(topic_without_show(chinese[0], show), show)
    if other:
        return compose_display_title(topic_without_show(other[0], show), show)
    if show and video_id:
        return compose_display_title(show, video_id)
    if video_id:
        return video_id
    if display:
        return display
    return job_id


def _should_replace_state_title(current, new_title: str, *, video_id: str | None, job_id: str) -> bool:
    if not new_title:
        return False
    if not isinstance(current, str) or not current.strip():
        return True
    text = current.strip()
    if looks_like_url_title(text) or text == job_id or (video_id and text == video_id):
        return True
    return contains_cjk(new_title) and not contains_cjk(text)


def translate_episode_topic(topic: str, *, provider: str = 'deepseek', client=None) -> str | None:
    """Translate a title only when the caller supplies a scoped client.

    Metadata lookup and publication have a local title fallback. They do
    not acquire translation credentials or a paid allowance on their own.
    """
    text = (topic or '').strip()
    if not text or looks_like_url_title(text) or client is None:
        return None
    try:
        translated = client.translate_title(text)
    except Exception:
        return None
    cleaned = human_title(translated)
    if not cleaned or not contains_cjk(cleaned):
        return None
    return cleaned


def _accept_translator_result(result) -> str | None:
    if not isinstance(result, str):
        return None
    cleaned = human_title(result)
    if not cleaned or not contains_cjk(cleaned):
        return None
    return cleaned


def remember_source_title(
    job: Path,
    *,
    source_title: str | None = None,
    video_id: str | None = None,
    channel: str | None = None,
    webpage_url: str | None = None,
    thumbnail_url: str | None = None,
    provider: str = 'deepseek',
    translator=None,
    force_translate: bool = False,
) -> str:
    """Store the English source title and a Chinese display title when we can.

    `title_status` is `translated` or `source_zh` when the phone title is
    Chinese, and `untranslated` when no translation API was available. The
    untranslated fallback is still the English topic plus the original show
    name, never the watch URL.
    """
    job = Path(job)
    metadata = _metadata_dict(job)
    if provider not in _PROVIDERS:
        provider = 'deepseek'
    incoming = human_title(source_title)
    if incoming:
        metadata['source_title'] = incoming
    elif not human_title(metadata.get('source_title')):
        metadata.pop('source_title', None)
    found_id = _valid_youtube_id(video_id) or youtube_id_from_url(str(webpage_url or ''))
    if not found_id:
        found_id = _valid_youtube_id(metadata.get('video_id')) or episode_youtube_id(job)
    if found_id:
        metadata['video_id'] = found_id
    show = _clean_show(channel)
    if show:
        metadata['channel'] = show
    elif not _clean_show(metadata.get('channel')):
        metadata.pop('channel', None)
    show = _clean_show(metadata.get('channel'))
    if isinstance(webpage_url, str) and webpage_url.strip():
        metadata['webpage_url'] = webpage_url.strip()[:500]
    if isinstance(thumbnail_url, str):
        cleaned_thumb = thumbnail_url.strip()
        if is_public_https(cleaned_thumb) and len(cleaned_thumb) <= 800:
            metadata['thumbnail_url'] = cleaned_thumb
    if isinstance(metadata.get('title'), str) and looks_like_url_title(metadata['title']):
        metadata.pop('title', None)

    source = human_title(metadata.get('source_title'))
    existing_display = human_title(metadata.get('display_title'))
    if existing_display and not contains_cjk(existing_display):
        existing_display = None
        metadata.pop('display_title', None)
    display = None
    if source:
        topic = topic_without_show(source, show)
        translated = None
        status = 'untranslated'
        if topic and contains_cjk(topic):
            translated = human_title(topic)
            status = 'source_zh'
        elif topic and not looks_like_url_title(topic) and (force_translate or not existing_display):
            try:
                raw = translator(topic) if translator is not None else translate_episode_topic(topic, provider=provider)
            except Exception:
                raw = None
            translated = _accept_translator_result(raw)
            status = 'translated' if translated else 'untranslated'
        elif existing_display:
            translated = None
            status = 'translated'
        if translated:
            display = compose_display_title(translated, show)
            metadata['display_title'] = display
            metadata['title_zh'] = translated
            metadata['title_status'] = status
            metadata['title'] = display
        elif existing_display and contains_cjk(existing_display):
            display = existing_display
            metadata['display_title'] = existing_display
            metadata['title_status'] = metadata.get('title_status') or 'translated'
            metadata['title'] = existing_display
        else:
            metadata.pop('display_title', None)
            metadata.pop('title_zh', None)
            metadata['title_status'] = 'untranslated'
            fallback = compose_display_title(topic_without_show(source, show), show)
            if fallback and not looks_like_url_title(fallback):
                metadata['title'] = fallback
    elif existing_display:
        display = existing_display
    if metadata or (job / 'metadata.json').is_file():
        atomic_write_json(job / 'metadata.json', metadata)

    state = _state_dict(job)
    published = display or episode_title(job, job.name)
    # A brand-new folder with no label yet should not gain a state file that only repeats the job id.
    has_label = bool(state) or published != job.name
    if published and not looks_like_url_title(published) and has_label and _should_replace_state_title(state.get('title'), published, video_id=found_id, job_id=job.name):
        state['title'] = published
        atomic_write_json(job / 'state.json', state)
    return episode_title(job, job.name)


def _oembed_metadata(video_id: str, timeout: float) -> dict | None:
    watch = f'https://www.youtube.com/watch?v={video_id}'
    query = urlencode({'url': watch, 'format': 'json'})
    request = urllib.request.Request(
        f'https://www.youtube.com/oembed?{query}',
        headers={'Accept': 'application/json', 'User-Agent': 'podcast-studio-private-listen'},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            payload = json.loads(response.read().decode('utf-8', errors='replace'))
    except (OSError, ValueError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    result = {'video_id': video_id, 'webpage_url': watch}
    title = human_title(payload.get('title'))
    if title:
        result['source_title'] = title
    channel = _clean_show(payload.get('author_name'))
    if channel:
        result['channel'] = channel
    thumbnail = payload.get('thumbnail_url')
    if isinstance(thumbnail, str) and is_public_https(thumbnail.strip()) and len(thumbnail.strip()) <= 800:
        result['thumbnail_url'] = thumbnail.strip()
    return result


def _ytdlp_metadata(url: str, timeout: float) -> dict | None:
    command = [sys.executable, '-m', 'yt_dlp', '--dump-single-json', '--skip-download', '--no-playlist', '--no-warnings', url]
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0 or not result.stdout.strip():
        return None
    try:
        info = json.loads(result.stdout)
        from podcast_cn import video_metadata_from_info
        metadata = video_metadata_from_info(info)
    except (ValueError, json.JSONDecodeError, TypeError):
        return None
    except Exception:
        return None
    title = human_title(metadata.source_title)
    if not title:
        return None
    found = {
        'source_title': title,
        'video_id': _valid_youtube_id(metadata.video_id),
        'webpage_url': metadata.webpage_url or url,
    }
    channel = _clean_show(metadata.channel)
    if channel:
        found['channel'] = channel
    return {key: value for key, value in found.items() if value}


def fetch_youtube_metadata(url: str, *, allow_ytdlp: bool = False, timeout: float = 8) -> dict | None:
    """English title, channel, and video id. Never returns the URL as a title."""
    video_id = youtube_id_from_url(url)
    if not video_id:
        return None
    oembed = _oembed_metadata(video_id, timeout) or {'video_id': video_id}
    if human_title(oembed.get('source_title')) or not allow_ytdlp:
        return oembed
    dumped = _ytdlp_metadata(url, max(timeout, 25))
    if not dumped:
        return oembed
    merged = dict(oembed)
    for key, value in dumped.items():
        if value:
            merged[key] = value
    return merged


def _job_source_url(job: Path) -> str:
    for name in ('config.json', 'source-identity.json'):
        source = _source_dict(job, name)
        if not source:
            continue
        value = source.get('value')
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ''


def _job_provider(job: Path) -> str:
    data = read_json(job / 'config.json')
    if isinstance(data, dict) and data.get('provider') in _PROVIDERS:
        return data['provider']
    return 'deepseek'


def ensure_publishable_title(job: Path, *, translator=None, fetch: bool = True, allow_ytdlp: bool = False, force_translate: bool = False) -> str:
    """Fill source_title / display_title before a publish. Does not render audio."""
    job = Path(job)
    job_id = job.name
    if not force_translate:
        current = episode_title(job, job_id)
        if contains_cjk(current) and not looks_like_url_title(current):
            return current
    fetched: dict = {}
    if fetch and (force_translate or not human_title(_metadata_dict(job).get('source_title'))):
        url = _job_source_url(job)
        if youtube_id_from_url(url):
            try:
                fetched = fetch_youtube_metadata(url, allow_ytdlp=allow_ytdlp, timeout=8 if allow_ytdlp else 5) or {}
            except Exception:
                fetched = {}
    remember_source_title(
        job,
        source_title=fetched.get('source_title'),
        video_id=fetched.get('video_id'),
        channel=fetched.get('channel'),
        webpage_url=fetched.get('webpage_url') or (_job_source_url(job) or None),
        thumbnail_url=fetched.get('thumbnail_url'),
        provider=_job_provider(job),
        translator=translator,
        force_translate=force_translate,
    )
    title = episode_title(job, job_id)
    if looks_like_url_title(title):
        return job_id
    return title


def episode_youtube_id(job: Path) -> str | None:
    found = _valid_youtube_id(_metadata_dict(job).get('video_id'))
    if found:
        return found
    for name in ('config.json', 'source-identity.json'):
        source = _source_dict(job, name)
        if not source:
            continue
        found = youtube_id_from_url(str(source.get('value') or ''))
        if found:
            return found
    state = read_json(job / 'state.json')
    if isinstance(state, dict):
        return youtube_id_from_url(str(state.get('title') or ''))
    return None


def probe_duration_sec(path: Path) -> float | None:
    ffprobe = shutil.which('ffprobe')
    if not ffprobe:
        return None
    try:
        result = subprocess.run(
            [ffprobe, '-v', 'error', '-show_entries', 'format=duration', '-of', 'default=noprint_wrappers=1:nokey=1', str(path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    raw = result.stdout.strip()
    try:
        value = float(raw)
    except ValueError:
        return None
    if value < 0 or not math.isfinite(value):
        return None
    return round(value, 3)


def _pending_episode_record(episode_dir: Path) -> dict | None:
    """Check the pending projection and its sidecars without reading media bodies."""
    names = ('episode.json', original_pending.MANIFEST, AUDIO_NAME, original_pending.TRANSCRIPT,
             original_pending.AUDIO, original_pending.RAW)
    try:
        for name in names:
            info = (episode_dir / name).lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not info.st_size:
                return None
        episode_bytes = original_pending.read_bytes(episode_dir / 'episode.json')
        data = decode_json_object(episode_bytes.decode('utf-8'))
        manifest = decode_json_object(original_pending.read_bytes(
            episode_dir / original_pending.MANIFEST).decode('utf-8'))
        if (
            data['id'] == manifest['episode_id'] == original_pending.EPISODE_ID
            and data['status'] == manifest['status'] == 'pending_review'
            and data['audio_kind'] == 'original_audio'
            and data['transcript_status'] == 'asr_unreviewed'
            and data['language'] == 'zh'
            and data['source_url'] == original_pending.EPISODE_URL
            and isinstance(data['title'], str) and data['title'].strip()
            and isinstance(data['created_at'], str)
            and (data['file'], data['manifest'], data['transcript'])
                == (AUDIO_NAME, original_pending.MANIFEST, original_pending.TRANSCRIPT)
            and manifest['sha256']['episode.json'] == hashlib.sha256(episode_bytes).hexdigest()
            and not original_pending.PENDING_JOB_FIELDS.intersection(data)
        ):
            json.dumps(data, allow_nan=False, ensure_ascii=False).encode('utf-8')
            return data
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        return None
    return None


def _episode_record(episode_dir: Path, previous: dict) -> dict | None:
    ident = episode_dir.name
    if not _JOB_ID.fullmatch(ident):
        return None
    if ident == original_pending.EPISODE_ID:
        record = _pending_episode_record(episode_dir)
        if record is None:
            return None
        extensions = {key: value for key, value in previous.items()
                      if key not in original_pending.PENDING_JOB_FIELDS}
        return {**extensions, **record}
    data = read_json(episode_dir / 'episode.json')
    if not isinstance(data, dict) or data.get('status') == 'pending_review':
        return None
    try:
        json.dumps(data, allow_nan=False, ensure_ascii=False).encode('utf-8')
    except (ValueError, RecursionError):
        return None
    if data.get('file') not in (None, AUDIO_NAME):
        return None
    title = data.get('title')
    created = data.get('created_at')
    if not isinstance(title, str) or not title.strip() or not isinstance(created, str):
        return None
    duration = data.get('duration_sec')
    if isinstance(duration, bool) or not isinstance(duration, (int, float)):
        duration = None
    record = {
        'id': ident,
        'title': title.strip()[:500],
        'created_at': created,
        'duration_sec': duration,
        'source_job_id': ident,
        'file': AUDIO_NAME,
    }
    youtube_id = _valid_youtube_id(data.get('youtube_id'))
    if youtube_id:
        record['youtube_id'] = youtube_id
    artwork = data.get('artwork')
    kind = data.get('artwork_kind')
    if isinstance(artwork, str) and artwork in ('cover.jpg', 'cover.png', 'cover.webp') and kind in ('provided', 'thumbnail', 'title', 'placeholder'):
        record['artwork'] = artwork
        record['artwork_kind'] = kind
    # 第三十一关：重建清单合并磁盘 episode.json 时，不得用更薄展示字段盖掉目录已有更好字段。
    # （有 media_revision 的集在 _rebuild_library_locked 里跳过本函数，不受影响。）
    if should_retain_published_chinese_title(previous.get('title'), record.get('title')):
        record['title'] = previous['title']
    if should_retain_published_artwork(previous.get('artwork_kind'), record.get('artwork_kind')):
        old_art = previous.get('artwork')
        old_kind = previous.get('artwork_kind')
        if (
            isinstance(old_art, str)
            and old_art in ('cover.jpg', 'cover.png', 'cover.webp')
            and isinstance(old_kind, str)
            and old_kind in ('provided', 'thumbnail', 'title', 'placeholder')
        ):
            record['artwork'] = old_art
            record['artwork_kind'] = old_kind
    if should_retain_published_duration(previous.get('duration_sec'), record.get('duration_sec')):
        record['duration_sec'] = previous['duration_sec']
    # Keep catalog annotations when the episode file also supplies an extension.
    disk_fields = {'id', 'title', 'created_at', 'duration_sec', 'source_job_id', 'file',
                   'youtube_id', 'artwork', 'artwork_kind'}
    extensions = {key: value for key, value in data.items() if key not in disk_fields}
    return {**extensions, **previous, **record}


def decode_library_index(text: str) -> tuple[dict, dict[str, dict]]:
    prior = decode_json_object(text)
    # Check all values, including extension fields, before preserving them.
    json.dumps(prior, allow_nan=False, ensure_ascii=False).encode('utf-8')
    if not isinstance(prior.get('episodes'), list):
        raise ValueError
    prior_by_id = {}
    for item in prior['episodes']:
        if not isinstance(item, dict):
            raise ValueError
        # An explicit episode ID takes precedence over the source job alias.
        ident = next((item[key] for key in ('id', 'episode_id', 'source_job_id')
                      if item.get(key) is not None), None)
        if not isinstance(ident, str) or not _JOB_ID.fullmatch(ident) or ident in prior_by_id:
            raise ValueError
        prior_by_id[ident] = item
    return prior, prior_by_id


def _read_library_bytes(listing: Path) -> bytes:
    return original_pending.read_bytes(listing)


def _read_library_baseline(listing: Path) -> CatalogBaseline:
    try:
        return load_local_catalog_baseline(
            listing.parent,
            id_pattern=_JOB_ID,
            reader=_read_library_bytes,
            listing=listing,
        )
    except CatalogWriteGuardError as error:
        raise PublishError(str(error)) from None


def _read_library_index(listing: Path) -> tuple[dict, dict[str, dict], bytes | None]:
    baseline = _read_library_baseline(listing)
    if baseline.old_index is None:
        return {}, {}, None
    _, prior_by_id = decode_catalog_bytes(baseline.old_index, id_pattern=_JOB_ID)
    return baseline.prior, prior_by_id, baseline.old_index


def rebuild_library(library: Path) -> dict:
    """Refresh catalog rows from episodes/ without destructive flat replace.

    Merges into the existing library.json (preserving v2 schema/generation/
    transactions and all prior episode ids). Partial episodes/ never authorizes
    shrinking or writing flat-only. Rebuild mode is merge-preserve-prior — not
    a destructive scan rewrite (L-1130-01 / t94).
    """
    try:
        ensure_no_evicted_library_placeholder(library)
    except CatalogWriteGuardError as error:
        raise PublishError(str(error)) from None
    library.mkdir(parents=True, exist_ok=True)
    with original_pending.library_lock(library):
        return _rebuild_library_locked(library)


def _rebuild_library_locked(library: Path) -> dict:
    """Merge disk episode metadata into the authoritative catalog.

    Never replace library.json with a scan-only flat list. A partial
    episodes/ tree (iCloud not fully present) must not drop existing rows
    or demote a v2 catalog — L-1130-01 / t94 flat-episodes-only.
    """
    listing = library / 'library.json'
    baseline = _read_library_baseline(listing)
    if baseline.old_index is None:
        prior, prior_by_id, old_index = {}, {}, None
    else:
        prior = baseline.prior
        _, prior_by_id = decode_catalog_bytes(baseline.old_index, id_pattern=_JOB_ID)
        old_index = baseline.old_index
    root = library / 'episodes'
    # Always start from the authoritative catalog. The old keep_neighbors=False
    # path kept only media_revision rows and rebuilt the rest from disk; when
    # episodes/ was incomplete that shrank N→M and (on older Desktop code)
    # wrote flat-only before push.
    records = prior_by_id.copy()
    if root.is_dir():
        for episode_dir in root.iterdir():
            if not episode_dir.is_dir() or episode_dir.is_symlink():
                continue
            ident = episode_dir.name
            if 'media_revision' in prior_by_id.get(ident, {}):
                continue
            record = _episode_record(episode_dir, prior_by_id.get(ident, {}))
            if record is not None:
                records[ident] = record
    if prior_by_id and len(records) < len(prior_by_id):
        raise PublishError(
            f'拒绝重建资料库清单：候选集数（{len(records)}）少于现有目录（{len(prior_by_id)}）；'
            'episodes/ 可能未同步完整，禁止用目录扫描覆盖权威 library.json'
        )
    prior_is_v2 = prior.get('schema') == LIBRARY_SCHEMA or type(prior.get('generation')) is int
    if prior_is_v2 and prior_by_id and not records:
        raise PublishError(
            '拒绝重建资料库清单：现有 v2 目录非空，但候选为空；禁止写成 flat 空清单'
        )
    return _write_snapshot(listing, prior, records, old_index=old_index, baseline=baseline)


def _record_identity(item: dict) -> str | None:
    return next((item[key] for key in ('id', 'episode_id', 'source_job_id') if item.get(key) is not None), None)


class OriginalRollbackError(PublishError):
    """Keep the recovery snapshot when the new catalog cannot be rolled back."""


def _write_snapshot(
    listing: Path,
    prior: dict,
    records: dict[str, dict],
    *,
    old_index: bytes | None = None,
    baseline: CatalogBaseline | None = None,
    allowed_temp_names: frozenset[str] = frozenset(),
    v2_write: bool = False,
    original_commit: bool = False,
    tx_id: str | None = None,
    request_digest: str | None = None,
):
    resolved_baseline = baseline
    if resolved_baseline is None:
        if old_index is not None:
            try:
                resolved_prior, resolved_by_id = decode_catalog_bytes(old_index, id_pattern=_JOB_ID)
            except CatalogWriteGuardError as error:
                raise PublishError(str(error)) from None
            resolved_baseline = CatalogBaseline(
                old_index=old_index,
                prior=resolved_prior,
                old_ids=frozenset(resolved_by_id),
                verified_empty=False,
            )
        else:
            is_v2_missing = (
                v2_write
                or prior.get('schema') == LIBRARY_SCHEMA
                or type(prior.get('generation')) is int
            )
            if is_v2_missing and bool(prior):
                raise PublishError('缺少现有资料库索引基线字节，禁止写入 v2 目录快照')
            raise PublishError('缺少现有资料库索引基线，拒绝写入')

    is_v2 = v2_write or prior.get('schema') == LIBRARY_SCHEMA or type(prior.get('generation')) is int
    if is_v2 and bool(prior) and old_index is None:
        raise PublishError('缺少现有资料库索引基线字节，禁止写入 v2 目录快照')

    prior_order: list[str] = []
    seen_prior: set[str] = set()
    for item in prior.get('episodes') or []:
        if isinstance(item, dict):
            ident = _record_identity(item)
            if isinstance(ident, str) and ident in records and ident not in seen_prior:
                prior_order.append(ident)
                seen_prior.add(ident)

    new_ids = sorted(
        (ident for ident in records if ident not in seen_prior),
        key=lambda ident: (
            records[ident]['created_at'] if isinstance(records[ident].get('created_at'), str) else '',
            ident,
        ),
        reverse=True,
    )
    ordered_ids = new_ids + prior_order
    payload: dict = {
        **prior,
        'updated_at': datetime.now(timezone.utc).isoformat(timespec='seconds'),
        'episodes': [records[ident] for ident in ordered_ids],
    }
    if is_v2:
        new_gen = (prior['generation'] if type(prior.get('generation')) is int else 0) + 1
        payload['schema'] = LIBRARY_SCHEMA
        payload['generation'] = new_gen
        if old_index is not None:
            payload['parent'] = original_pending.digest(old_index)
        if tx_id and request_digest:
            body_for_digest = {k: v for k, v in payload.items() if k != 'transactions'}
            result_digest = original_pending.digest(
                json.dumps(body_for_digest, sort_keys=True, separators=(',', ':'),
                           ensure_ascii=False, allow_nan=False).encode('utf-8')
            )
            txs = dict(prior.get('transactions') or {}) if isinstance(prior.get('transactions'), dict) else {}
            txs[tx_id] = {
                'request_digest': request_digest,
                'generation': new_gen,
                'result_digest': result_digest,
            }
            payload['transactions'] = txs

    payload_bytes = (json.dumps(payload, ensure_ascii=False, indent=2, allow_nan=False) + '\n').encode('utf-8')
    try:
        atomic_write_guarded_catalog(
            listing,
            payload_bytes,
            baseline=resolved_baseline,
            id_pattern=_JOB_ID,
            reader=_read_library_bytes,
            allowed_temp_names=allowed_temp_names,
            sync_dir=_sync_dir,
        )
    except BaseException as error:
        if original_commit:
            try:
                if listing.is_file() and _read_library_bytes(listing) == payload_bytes:
                    if old_index is None:
                        listing.unlink()
                        _sync_dir(listing.parent)
                    else:
                        zh.write(listing, old_index)
                        zh.check(_read_library_bytes(listing) == old_index, '索引回滚失败')
            except Exception as rollback:
                raise OriginalRollbackError('索引回滚失败，已保留快照') from rollback
        if isinstance(error, CatalogWriteGuardError):
            raise PublishError(str(error)) from None
        raise
    return payload


def _copy_audio(src: Path, dest_dir: Path) -> None:
    dest_dir.mkdir(parents=True, exist_ok=True)
    target = dest_dir / AUDIO_NAME
    temporary = dest_dir / f'.{AUDIO_NAME}.{os.getpid()}.partial'
    try:
        with src.open('rb') as incoming, temporary.open('wb') as outgoing:
            shutil.copyfileobj(incoming, outgoing, 1024 * 1024)
            outgoing.flush()
            os.fsync(outgoing.fileno())
        os.replace(temporary, target)
    except OSError as error:
        temporary.unlink(missing_ok=True)
        raise PublishError(f'复制音频失败：{error}') from error


class MissingSegmentEvidence(PublishError):
    pass


_TEXT_SHA256_RE = re.compile(r'^[0-9a-f]{64}$')
_TEXT_SOURCE_IDENTITY_KEYS = frozenset({
    'schema_version', 'kind', 'source_kind', 'value', 'rev', 'title',
    'sha256', 'bytes', 'encoding', 'snapshot_provenance',
})
_TEXT_DOCUMENT_KEYS = frozenset({
    'schema_version', 'content_type', 'source_kind', 'timeline_basis',
    'script_sha256', 'segments',
})
_TEXT_DOCUMENT_SEGMENT_KEYS = frozenset({
    'id', 'order', 'chapter_id', 'chapter_title', 'text', 'chinese',
    'is_ad', 'rendered_start_sec', 'rendered_end_sec',
})
_TEXT_RENDER_IDENTITY_KEYS = frozenset({
    'schema_version', 'render_mode', 'backend', 'voice',
    'document_sha256', 'source_identity_sha256', 'script_sha256',
    'audio_sha256', 'audio_bytes', 'audio_duration_sec',
    'sample_rate', 'channels', 'measured_segments',
})
_TEXT_MEASURED_SEGMENT_KEYS = frozenset({'id', 't_start', 't_end'})
_TEXT_FORBIDDEN_METADATA_KEYS = ('audio_url', 'enclosure_url', 'feed_url')


def _is_finite_number(value) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _is_hex64(value) -> bool:
    return isinstance(value, str) and bool(_TEXT_SHA256_RE.fullmatch(value))


def _is_nonempty_str(value) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _compute_text_script_sha256(segments: list[dict]) -> str:
    payload = ''.join(f"{seg['id']}\n{seg['text']}\n" for seg in segments).encode('utf-8')
    return hashlib.sha256(payload).hexdigest()



def _original_signal(row):
    return (row.get('kind') == 'original_zh_audio' or row.get('content_type') == 'podcast_original_zh'
            or row.get('audio_kind') == 'original_zh' or row.get('render_mode') == 'original_zh'
            or 'asr_fingerprint' in row or row.get('transcript_status') == 'machine_transcribed')


def _pending_signal(row):
    return (row.get('audio_kind') == 'original_audio' or row.get('transcript_status') == 'asr_unreviewed'
            or row.get('status') == 'pending_review' or row.get('transcript') == 'transcript.pending.json')


def _original_job(job):
    if (job.parent.name == 'ready' or (job.parent.name == 'jobs'
            and (job.parent.parent / '.p0-lite-isolated').exists()) or any((job / n).exists() or (job / n).is_symlink()
            for n in (zh.PREP, zh.PACKAGE, 'prepared.json', 'asr-manifest.json', 'package-preflight.json'))):
        return True
    for name in (*RENDER_FILES, 'metadata.json', 'episode.json'):
        path = job / name
        # Legacy refresh treats a linked metadata file as absent. Never follow it.
        if name == 'metadata.json' and path.is_symlink():
            continue
        if path.exists() or path.is_symlink():
            try:
                if _original_signal(zh.load(path)):
                    return True
            except (ValueError, OSError, TypeError):
                if path.is_symlink() or not path.is_file() or re.search(
                        b'original_zh|asr_fingerprint|machine_transcribed', path.read_bytes()):
                    return True
    return False


def _validate_original_zh_render(folder, anchor, job, duration):
    try:
        return zh.validate_render(folder, anchor, job, duration)
    except Exception as exc:
        raise PublishError(f'原声凭证校验失败：{exc}') from exc


def _classify_render_mode(document: dict, source_identity: dict, receipt: dict, task_dir: Path) -> str:
    has_text_source = source_identity.get('kind') == 'text_snapshot'
    has_text_doc = (
        document.get('source_kind') == 'text_snapshot'
        or document.get('timeline_basis') == 'rendered_audio_measured'
        or document.get('content_type') == 'article_listen'
    )
    has_text_receipt = (
        receipt.get('render_mode') == 'text_local_tts'
        or receipt.get('backend') == 'macos-say-local'
    )
    any_text_signal = has_text_source or has_text_doc or has_text_receipt
    if _original_job(task_dir) or any(map(_original_signal, (document, source_identity, receipt))):
        if (any_text_signal or source_identity.get('kind') != 'original_zh_audio'
                or document.get('content_type') != 'podcast_original_zh'
                or document.get('audio_kind') != 'original_zh' or document.get('language') != 'zh'
                or document.get('timeline_basis') != zh.TIMELINE
                or document.get('transcript_status') != 'machine_transcribed'
                or receipt.get('render_mode') != 'original_zh' or receipt.get('audio_kind') != 'original_zh'
                or receipt.get('asr_model') != zh.WHISPER_ZH_MODEL or receipt.get('asr_revision') != zh.WHISPER_ZH_REVISION
                or receipt.get('asr_language') != 'zh' or not _is_hex64(receipt.get('asr_fingerprint'))
                or any(k in receipt for k in ('edge_input_version','edge_input','request_id','sdk_receipts',
                                              'timeline','voice','backend','measured_segments'))
                or (task_dir / 'transcript.pending.json').exists() or (task_dir / 'episode.json').exists()):
            raise PublishError('原声凭证缺失或混用')
        return 'original_zh'
    if not any_text_signal:
        return 'podcast'

    full_text_match = (
        source_identity.get('kind') == 'text_snapshot'
        and document.get('source_kind') == 'text_snapshot'
        and document.get('timeline_basis') == 'rendered_audio_measured'
        and document.get('content_type') == 'article_listen'
        and receipt.get('render_mode') == 'text_local_tts'
        and receipt.get('backend') == 'macos-say-local'
    )
    if not full_text_match:
        raise PublishError('文本合成与播客渲染凭证字段冲突或混用，禁止发布')

    if any(k in receipt for k in ('edge_input_version', 'edge_input', 'request_id', 'sdk_receipts', 'timeline')):
        raise PublishError('文本合成凭证严禁包含 edge 收据或 timeline 字段，禁止发布')

    meta_path = task_dir / 'metadata.json'
    if meta_path.exists() or meta_path.is_symlink():
        meta = decode_json_object(original_pending.read_bytes(meta_path))
        if 'content_type' in meta and meta.get('content_type') != 'article_listen':
            raise PublishError('文本合成任务 metadata.json content_type 必须为 article_listen')
    return 'text_local_tts'


def _probe_audio_metrics(mp3_path: Path) -> dict:
    ffprobe = shutil.which('ffprobe')
    if not ffprobe:
        raise PublishError('本机缺少 ffprobe，无法核验文本合成成片')
    result = subprocess.run(
        [ffprobe, '-v', 'error', '-print_format', 'json', '-show_format', '-show_streams', str(mp3_path)],
        capture_output=True, text=True, timeout=60, check=False,
    )
    if result.returncode != 0:
        raise PublishError('ffprobe 无法读取成片，禁止发布')
    try:
        data = json.loads(result.stdout or '{}')
    except json.JSONDecodeError as exc:
        raise PublishError('ffprobe 输出无法解析，禁止发布') from exc
    streams = [s for s in (data.get('streams') or []) if s.get('codec_type') == 'audio']
    if not streams:
        raise PublishError('成片缺少音频流，禁止发布')
    stream = streams[0]
    fmt = data.get('format') or {}
    try:
        duration_sec = float(fmt.get('duration') or stream.get('duration') or 0)
        sample_rate = int(stream.get('sample_rate'))
        channels = int(stream.get('channels'))
    except (TypeError, ValueError) as exc:
        raise PublishError('成片实测音频指标无法解析，禁止发布') from exc
    if not math.isfinite(duration_sec) or duration_sec <= 0 or sample_rate <= 0 or channels < 1:
        raise PublishError('成片实测音频指标无效，禁止发布')
    return {'duration_sec': duration_sec, 'sample_rate': sample_rate, 'channels': channels}


def _detect_audio_max_volume_db(mp3_path: Path, *, timeout=120) -> float:
    ffmpeg = shutil.which('ffmpeg')
    if not ffmpeg:
        raise PublishError('本机缺少 ffmpeg，无法核验成片非静音')
    result = subprocess.run(
        [ffmpeg, '-v', 'info', '-i', str(mp3_path), '-af', 'volumedetect', '-f', 'null', '-'],
        capture_output=True, text=True, timeout=timeout, check=False,
    )
    if result.returncode != 0:
        raise PublishError('ffmpeg 音量检测失败，禁止发布')
    match = re.search(r'max_volume:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*dB', result.stderr or '')
    if not match:
        raise PublishError('无法解析成片最大音量（疑似纯静音或无效轨），禁止发布')
    return float(match.group(1))


def _validate_text_anchors(
    anchor_dir: Path, document: dict, identity: dict, receipt: dict, probed_duration: float,
) -> None:
    tr_path = anchor_dir / TRANSCRIPT_FILE
    meta_path = anchor_dir / 'metadata.json'
    ep_path = anchor_dir / 'episode.json'
    has_tr = tr_path.exists() or tr_path.is_symlink()
    has_meta = meta_path.exists() or meta_path.is_symlink()
    has_ep = ep_path.exists() or ep_path.is_symlink()

    if has_meta or not has_ep:
        if not has_tr or not has_meta:
            raise PublishError('文本合成预检态缺少 transcript_zh.json 或 metadata.json 业务载体锚点')
        meta = decode_json_object(original_pending.read_bytes(meta_path))
        if any(key in meta for key in _TEXT_FORBIDDEN_METADATA_KEYS):
            raise PublishError('文本合成 metadata.json 不得包含播客 URL 字段')
        if (
            meta.get('source_kind') != identity['source_kind']
            or meta.get('source_key') != identity['value']
            or meta.get('rev') != identity['rev']
            or meta.get('backend') != receipt['backend']
            or meta.get('voice') != receipt['voice']
        ):
            raise PublishError('文本合成 metadata.json 与来源/合成凭证不一致')
        if 'content_type' in meta and meta.get('content_type') != 'article_listen':
            raise PublishError('文本合成 metadata.json content_type 必须为 article_listen')
    else:
        episode = decode_json_object(original_pending.read_bytes(ep_path))
        if episode.get('content_type') != 'article_listen':
            raise PublishError('文本合成发布态 episode.json content_type 必须为 article_listen')
        if not has_tr:
            raise PublishError('文本合成发布态缺少 transcript_zh.json')

    tr_obj = decode_json_object(original_pending.read_bytes(tr_path))
    if tr_obj.get('content_type') != 'article_listen':
        raise PublishError('transcript_zh.json content_type 必须为 article_listen')
    if tr_obj.get('audio_sha256') != receipt['audio_sha256']:
        raise PublishError('transcript_zh.json audio_sha256 与成片不一致')
    tr_segs = tr_obj.get('segments')
    doc_segs = document['segments']
    if not isinstance(tr_segs, list) or len(tr_segs) != len(doc_segs):
        raise PublishError('transcript_zh.json 分段数量与 document.json 不一致')
    for tr_seg, doc_seg in zip(tr_segs, doc_segs, strict=True):
        if not isinstance(tr_seg, dict):
            raise PublishError('transcript_zh.json 分段结构无效')
        if (
            tr_seg.get('id') != doc_seg['id']
            or tr_seg.get('chapter_id') != doc_seg['chapter_id']
            or tr_seg.get('chapter_title') != doc_seg['chapter_title']
            or tr_seg.get('text') != doc_seg['text']
            or tr_seg.get('zh') != doc_seg['chinese']
            or not _is_finite_number(tr_seg.get('t_start'))
            or not _is_finite_number(tr_seg.get('t_end'))
            or abs(float(tr_seg['t_start']) - float(doc_seg['rendered_start_sec'])) > 0.001
            or abs(float(tr_seg['t_end']) - float(doc_seg['rendered_end_sec'])) > 0.001
        ):
            raise PublishError('transcript_zh.json 分段边界或文本与 document.json 不一致')

    pl_path = anchor_dir / POINT_LISTEN_FILE
    if pl_path.exists() or pl_path.is_symlink():
        pl_obj = decode_json_object(original_pending.read_bytes(pl_path))
        if 'audio_sha256' in pl_obj and pl_obj.get('audio_sha256') != receipt['audio_sha256']:
            raise PublishError('point-listen.json audio_sha256 与成片不一致')
        valid_seg_ids = {seg['id'] for seg in doc_segs}
        valid_chapter_ids = {seg['chapter_id'] for seg in doc_segs}
        for vp in (pl_obj.get('viewpoints') or []):
            if not isinstance(vp, dict):
                raise PublishError('point-listen.json 条目结构无效')
            if 'segment_id' in vp and vp['segment_id'] not in valid_seg_ids:
                raise PublishError('point-listen.json 引用了不存在的段 ID')
            if 'chapter_id' in vp and vp['chapter_id'] not in valid_chapter_ids:
                raise PublishError('point-listen.json 引用了不存在的章 ID')
            if _is_finite_number(vp.get('t_start')) and _is_finite_number(vp.get('t_end')):
                if vp['t_start'] < 0 or vp['t_end'] > probed_duration + 0.2 or vp['t_end'] <= vp['t_start']:
                    raise PublishError('point-listen.json 时间范围超出实测成片时长')


def _validate_text_local_tts_render(
    folder: Path,
    document: dict,
    document_bytes: bytes,
    identity: dict,
    identity_bytes: bytes,
    receipt: dict,
    receipt_bytes: bytes,
    mp3_path: Path,
    duration_sec: float | None,
    *,
    anchor_dir: Path | None = None,
) -> dict:
    if set(identity.keys()) != _TEXT_SOURCE_IDENTITY_KEYS:
        raise PublishError('source-identity.json 字段集合不符合文本快照规范')
    if (
        type(identity['schema_version']) is not int or identity['schema_version'] != 1
        or identity['kind'] != 'text_snapshot'
        or not _is_nonempty_str(identity['source_kind'])
        or not _is_nonempty_str(identity['value'])
        or not _is_nonempty_str(identity['rev'])
        or not _is_nonempty_str(identity['title'])
        or not _is_hex64(identity['sha256'])
        or type(identity['bytes']) is not int or identity['bytes'] <= 0
        or identity['encoding'] != 'utf-8'
        or not _is_nonempty_str(identity['snapshot_provenance'])
    ):
        raise PublishError('source-identity.json 字段值不符合文本快照规范')

    if set(document.keys()) != _TEXT_DOCUMENT_KEYS:
        raise PublishError('document.json 字段集合不符合文本朗读规范')
    segments = document.get('segments')
    if (
        type(document['schema_version']) is not int or document['schema_version'] != 1
        or document['content_type'] != 'article_listen'
        or document['source_kind'] != 'text_snapshot'
        or document['timeline_basis'] != 'rendered_audio_measured'
        or not _is_hex64(document['script_sha256'])
        or not isinstance(segments, list) or not segments
    ):
        raise PublishError('document.json 顶层字段不符合文本朗读规范')

    seen_ids = set()
    for idx, seg in enumerate(segments):
        if not isinstance(seg, dict) or set(seg.keys()) != _TEXT_DOCUMENT_SEGMENT_KEYS:
            raise PublishError('document.json 分段字段集合不符合规范')
        if (
            not _is_nonempty_str(seg['id'])
            or seg['id'] in seen_ids
            or type(seg['order']) is not int or seg['order'] != idx
            or not _is_nonempty_str(seg['chapter_id'])
            or not _is_nonempty_str(seg['chapter_title'])
            or not _is_nonempty_str(seg['text'])
            or not _is_nonempty_str(seg['chinese'])
            or seg['is_ad'] is not False
            or not _is_finite_number(seg['rendered_start_sec'])
            or not _is_finite_number(seg['rendered_end_sec'])
            or seg['rendered_start_sec'] < 0
            or seg['rendered_end_sec'] <= seg['rendered_start_sec']
        ):
            raise PublishError('document.json 分段内容不符合文本朗读规范')
        seen_ids.add(seg['id'])

    expected_script_sha = _compute_text_script_sha256(segments)
    if document['script_sha256'] != expected_script_sha:
        raise PublishError('document.json script_sha256 与分段朗读文本不匹配')

    if set(receipt.keys()) != _TEXT_RENDER_IDENTITY_KEYS:
        raise PublishError('render-identity.json 字段集合不符合本机文本合成规范')
    measured = receipt.get('measured_segments')
    if (
        type(receipt['schema_version']) is not int or receipt['schema_version'] != 1
        or receipt['render_mode'] != 'text_local_tts'
        or receipt['backend'] != 'macos-say-local'
        or not _is_nonempty_str(receipt['voice'])
        or not _is_hex64(receipt['document_sha256'])
        or not _is_hex64(receipt['source_identity_sha256'])
        or not _is_hex64(receipt['script_sha256'])
        or not _is_hex64(receipt['audio_sha256'])
        or type(receipt['audio_bytes']) is not int or receipt['audio_bytes'] <= 0
        or not _is_finite_number(receipt['audio_duration_sec']) or receipt['audio_duration_sec'] <= 0
        or type(receipt['sample_rate']) is not int or receipt['sample_rate'] <= 0
        or type(receipt['channels']) is not int or receipt['channels'] < 1
        or not isinstance(measured, list) or len(measured) != len(segments)
    ):
        raise PublishError('render-identity.json 顶层字段不符合本机文本合成规范')

    actual_doc_sha = original_pending.digest(document_bytes)
    actual_identity_sha = original_pending.digest(identity_bytes)
    actual_audio_sha = sha256_file(mp3_path)
    actual_audio_bytes = mp3_path.stat().st_size
    if (
        receipt['document_sha256'] != actual_doc_sha
        or receipt['source_identity_sha256'] != actual_identity_sha
        or receipt['script_sha256'] != expected_script_sha
        or receipt['audio_sha256'] != actual_audio_sha
        or receipt['audio_bytes'] != actual_audio_bytes
    ):
        raise PublishError('render-identity.json 哈希或字节数与磁盘产物不匹配')

    anchor = anchor_dir if anchor_dir is not None else folder
    forbidden_hashes = {
        actual_audio_sha,
        actual_doc_sha,
        actual_identity_sha,
        expected_script_sha,
        original_pending.digest(receipt_bytes),
    }
    for search_dir in {folder, anchor}:
        if search_dir.is_dir():
            for entry in search_dir.iterdir():
                if entry.suffix == '.json' and entry.is_file() and not entry.is_symlink():
                    forbidden_hashes.add(original_pending.digest(original_pending.read_bytes(entry)))
    if identity['sha256'] in forbidden_hashes:
        raise PublishError('source-identity.json sha256 不得冒用音频或任何 JSON 产物哈希')

    probed = _probe_audio_metrics(mp3_path)
    probed_duration = probed['duration_sec']
    if (
        receipt['sample_rate'] != probed['sample_rate']
        or receipt['channels'] != probed['channels']
        or abs(float(receipt['audio_duration_sec']) - probed_duration) > 0.2
    ):
        raise PublishError('render-identity.json 实测采样率、声道或时长与 ffprobe 结果不符')
    if duration_sec is not None and (
        not _is_finite_number(duration_sec) or abs(float(receipt['audio_duration_sec']) - float(duration_sec)) > 0.2
    ):
        raise PublishError('render-identity.json 时长与发布记录不一致')

    max_volume_db = _detect_audio_max_volume_db(mp3_path)
    if max_volume_db <= -55.0:
        raise PublishError('成片为静音或音量过低（max_volume <= -55.0 dB），禁止发布')

    for idx, (m_seg, d_seg) in enumerate(zip(measured, segments, strict=True)):
        if not isinstance(m_seg, dict) or set(m_seg.keys()) != _TEXT_MEASURED_SEGMENT_KEYS:
            raise PublishError('measured_segments 分段字段集合不符合规范')
        if (
            m_seg['id'] != d_seg['id']
            or not _is_finite_number(m_seg['t_start'])
            or not _is_finite_number(m_seg['t_end'])
        ):
            raise PublishError('measured_segments 与 document.segments ID 或时间类型不匹配')
        t_start = float(m_seg['t_start'])
        t_end = float(m_seg['t_end'])
        if (
            abs(t_start - float(d_seg['rendered_start_sec'])) > 0.001
            or abs(t_end - float(d_seg['rendered_end_sec'])) > 0.001
        ):
            raise PublishError('measured_segments 与 document.segments 时间轴不一致')
        seg_dur = t_end - t_start
        if seg_dur < 0.2:
            raise PublishError('measured_segments 存在时长小于 0.2 秒的异常分段')
        if len(d_seg['text'].strip()) / seg_dur > 25.0:
            raise PublishError('measured_segments 存在语速超过 25 字/秒的异常分段')
        if idx == 0 and not (0.0 <= t_start <= 1.0):
            raise PublishError('measured_segments 首段起始时间超出 [0, 1.0] 秒范围')
        if idx > 0:
            gap = t_start - float(measured[idx - 1]['t_end'])
            if not (-0.05 <= gap <= 2.5):
                raise PublishError('measured_segments 相邻段间隙超出 [-0.05, 2.5] 秒范围')

    last_t_end = float(measured[-1]['t_end'])
    min_tail = probed_duration - min(2.0, max(0.3, probed_duration * 0.15))
    if not (min_tail <= last_t_end <= probed_duration + 0.2):
        raise PublishError('measured_segments 末段未完整覆盖实测成片时长')

    _validate_text_anchors(anchor, document, identity, receipt, probed_duration)
    return {
        'mode': 'text_local_tts',
        'backend': receipt['backend'],
        'voice': receipt['voice'],
        'segments': len(segments),
        'duration_sec': probed_duration,
        'audio_sha256': actual_audio_sha,
        'receipt_sha256': original_pending.digest(receipt_bytes),
    }


def _validate_render(folder: Path, config: dict, duration_sec: float | None, *, require_segments=False, anchor_dir: Path | None = None):
    try:
        document_bytes, identity_bytes, receipt_bytes = [
            original_pending.read_bytes(folder / name) for name in RENDER_FILES]
        document, identity, receipt = map(decode_json_object, (document_bytes, identity_bytes, receipt_bytes))
    except (ValueError, OSError, TypeError, KeyError, AttributeError, RecursionError):
        raise PublishError('新版音频、译稿或合成时轴无法核验') from None
    mode = _classify_render_mode(document, identity, receipt, anchor_dir if anchor_dir is not None else folder)
    if mode == 'original_zh':
        return _validate_original_zh_render(folder, anchor_dir or folder, anchor_dir or folder, duration_sec)
    if mode == 'text_local_tts':
        return _validate_text_local_tts_render(
            folder,
            document,
            document_bytes,
            identity,
            identity_bytes,
            receipt,
            receipt_bytes,
            folder / AUDIO_NAME,
            duration_sec,
            anchor_dir=anchor_dir,
        )
    try:
        edge_evidence = 'edge_input_version' in receipt or (
            isinstance(receipt.get('timeline'), list)
            and any(isinstance(row, dict) and 'edge_input' in row for row in receipt['timeline']))
        if require_segments and not edge_evidence:
            raise MissingSegmentEvidence('旧成片缺少逐段 SDK 请求收据，待核')
        overflow = check_source_coverage(document, identity)
        if overflow:
            raise PublishError('译稿有段落超出锁定音源时长，禁止发布')
        validate_speaker_voices(config, document)
        if any(row.get('ambiguous') for row in document['segments']):
            raise PublishError('说话人仍待逐段核对，禁止发布')
        document_sha = original_pending.digest(json.dumps(
            document, sort_keys=True, ensure_ascii=False, allow_nan=False).encode())
        if (type(receipt['schema_version']) is not int or receipt['schema_version'] != 1
                or type(receipt['sample_rate']) is not int or receipt['sample_rate'] != SILENCE_RATE
                or receipt['document_sha256'] != document_sha
                or receipt['source_identity_sha256'] != original_pending.digest(identity_bytes)
                or receipt['audio_sha256'] != sha256_file(folder / AUDIO_NAME)):
            raise ValueError
        timeline = receipt['timeline']
        segments = [row for row in document['segments'] if not row.get('is_ad')]
        ids = [row['id'] for row in segments]
        if not ids or len(set(ids)) != len(ids) or [row['id'] for row in timeline] != ids:
            raise ValueError
        frames = 0
        seen_requests = set()
        inputs_with_request_ids = {}
        if edge_evidence and (type(receipt.get('edge_input_version')) is not int
                              or receipt['edge_input_version'] != EDGE_INPUT_VERSION
                              or config.get('tts', 'edge') != 'edge'):
            raise ValueError
        for row, segment in zip(timeline, segments, strict=True):
            if (type(row['start_frame']) is not int or type(row['end_frame']) is not int
                    or row['start_frame'] != frames or row['end_frame'] <= frames):
                raise ValueError
            count = row['end_frame'] - frames
            frames = row['end_frame']
            raw_text = segment.get('chinese')
            if not isinstance(raw_text, str) or not raw_text.strip():
                raise PublishError('非广告段缺少可核验的译文')
            if edge_evidence:
                text = raw_text.strip()
                slot = document['speakers'][segment['speaker_id']].get('voice_slot', 'male_1')
                spoken = clean_tts_text(text)
                evidence = row.get('edge_input')
                if not valid_edge_input(evidence, spoken, slot):
                    raise ValueError
                if require_segments:
                    if not speakable_tts(spoken):
                        if count != SILENCE_FRAMES or any(
                                not (ch.isspace() or unicodedata.category(ch).startswith('P')) for ch in spoken):
                            raise PublishError('标点段缺少 2,880 帧静音证据')
                    else:
                        input_key = (slot, evidence['text_sha256'])
                        request_id = evidence.get('request_id')
                        if (request_id in seen_requests or input_key in inputs_with_request_ids
                                and not (request_id and inputs_with_request_ids[input_key])):
                            raise PublishError('逐段 SDK 请求身份重复，无法证明每段各自成功')
                        inputs_with_request_ids[input_key] = bool(request_id)
                        if request_id:
                            seen_requests.add(request_id)
        if require_segments:
            return frames, len(ids), receipt['audio_sha256'], original_pending.digest(receipt_bytes)
        # MP3 encoding adds frame padding to the PCM timeline.
        if duration_sec is None or not math.isfinite(duration_sec) or duration_sec <= 0 \
                or abs(duration_sec - frames / SILENCE_RATE) > 0.12:
            raise ValueError
        return document_sha
    except (ValueError, OSError, TypeError, KeyError, AttributeError, RecursionError):
        raise PublishError('新版音频、译稿或合成时轴无法核验') from None


def segment_integrity(src, job, *, ffprobe, stream, source_hash):
    """Publication policy. A rounded container duration cannot prove frame conservation."""
    from shengjian_audio_preflight import run_cmd

    item = {'code': 'segment_integrity'}
    receipt_path = job / 'render-identity.json'
    if not receipt_path.exists() and not receipt_path.is_symlink():
        if _original_job(job):
            return {**item, 'severity': 'BLOCK', 'reason': '缺少原声凭证'}
        return {**item, 'severity': 'REVIEW', 'reason': '缺少逐段 SDK 请求收据，待核'}
    try:
        config_path = job / 'config.json'
        config = (decode_json_object(original_pending.read_bytes(config_path))
                  if config_path.exists() or config_path.is_symlink() else {})
        render_result = _validate_render(job, config, None, require_segments=True)
        if isinstance(render_result, dict) and render_result.get('mode') == 'original_zh':
            if src != job / AUDIO_NAME or source_hash != render_result['audio_sha256']:
                raise PublishError('原声成片未绑定')
            return {**item, **render_result, 'severity': 'CLEAR', 'reason': '成片与机转句轴一致，仍需人耳'}
        if isinstance(render_result, dict) and render_result.get('mode') == 'text_local_tts':
            if src != job / AUDIO_NAME or render_result['audio_sha256'] != source_hash:
                raise PublishError('文本合成凭证未绑定本次所检成片')
            return {
                **item,
                'severity': 'CLEAR',
                'mode': 'text_local_tts',
                'backend': render_result['backend'],
                'voice': render_result['voice'],
                'segments': render_result['segments'],
                'duration_sec': render_result['duration_sec'],
                'receipt_sha256': render_result['receipt_sha256'],
                'reason': '文本只读快照与本机合成实测指标一致（mode=text_local_tts, backend=macos-say-local），仍需人耳',
            }
        frames, sections, audio_sha, receipt_sha = render_result
        if src != job / AUDIO_NAME or audio_sha != source_hash:
            raise PublishError('逐段收据未绑定本次所检成片')
        if stream.get('sample_rate') != str(SILENCE_RATE) or stream.get('channels') != 1:
            raise PublishError('成片采样率或声道数与合成时轴不符')
        result = run_cmd([ffprobe, '-v', 'error', '-select_streams', 'a:0', '-show_frames',
                          '-show_entries', 'frame=nb_samples', '-of', 'csv=p=0', str(src)], timeout=180)
        samples = [int(value) for value in result.stdout.splitlines()]
        if result.returncode or result.stderr.strip() or not samples or any(value <= 0 for value in samples):
            raise PublishError('成片解码帧数无法核验')
        decoded = sum(samples)
        counts = {'segments': sections, 'segment_frames': frames, 'decoded_frames': decoded}
        if frames != decoded:
            return {**item, **counts, 'severity': 'BLOCK', 'reason': '逐段帧和与实际解码帧数不符'}
        return {**item, **counts, 'severity': 'CLEAR', 'receipt_sha256': receipt_sha,
                'reason': '逐段请求、输入摘要与解码帧数守恒，仍需人耳'}
    except MissingSegmentEvidence as error:
        return {**item, 'severity': 'REVIEW', 'reason': str(error)}
    except (PublishError, OSError, ValueError, subprocess.TimeoutExpired) as error:
        reason = str(error) if isinstance(error, PublishError) else '逐段收据或成片解码帧数无法核验'
        return {**item, 'severity': 'BLOCK', 'reason': reason}


def _validate_revision_audio(path, *, timeout=120):
    try:
        result = subprocess.run(
            ['ffmpeg', '-v', 'error', '-xerror', '-f', 'mp3', '-i', str(path),
             '-map', '0:a:0', '-f', 'null', '-'],
            capture_output=True, timeout=timeout, check=False,
        )
        if result.returncode == 0:
            return
    except (OSError, subprocess.TimeoutExpired):
        pass
    raise PublishError('新版 MP3 无法完整解码')


def _published_extract_source(current: Path, same_audio_legacy: Path | None, ext_name: str) -> Path | None:
    """库里当前已发布的同名导读：优先当前修订目录，其次同音频的旧式 episodes/<id>。"""
    if (current / ext_name).is_file() and not (current / ext_name).is_symlink():
        return current / ext_name
    if same_audio_legacy and (same_audio_legacy / ext_name).is_file() \
            and not (same_audio_legacy / ext_name).is_symlink():
        return same_audio_legacy / ext_name
    return None


def _current_episode_dir(library, job_id, old_record):
    revision = old_record.get('media_revision')
    if 'media_revision' not in old_record:
        path = library / 'episodes' / job_id
    else:
        digest = revision.get('sha256') if isinstance(revision, dict) else None
        if not isinstance(digest, str) or not re.fullmatch(r'[0-9a-f]{64}', digest):
            raise PublishError('现有节目修订指针无效')
        raw_path = revision.get('path')
        if raw_path == f'objects/{digest}':
            path = library / 'objects' / digest
        elif raw_path == f'revisions/{job_id}/{digest}':
            path = library / 'revisions' / job_id / digest
        else:
            raise PublishError('现有节目修订指针无效')
    if path.resolve() != path:
        raise PublishError('节目目录不能使用符号链接')
    return path


def _revision_files(folder):
    return {entry.name: original_pending.file_digest(entry) for entry in sorted(folder.iterdir())}


def _publish_revision(
    library,
    current,
    prior,
    records,
    record,
    stage,
    *,
    old_index,
    checked=None,
    baseline: CatalogBaseline | None = None,
    allowed_temp_names: frozenset[str] = frozenset(),
):
    ident = record['id']
    files = _revision_files(stage)
    if checked is not None and checked != files:
        raise PublishError('最终文件已被替换')
    revision = original_pending.digest(original_pending.json_bytes(files))
    parent = library / 'objects'
    if parent.resolve() != parent:
        raise PublishError('修订目录不能使用符号链接')
    parent.mkdir(parents=True, exist_ok=True)
    final = parent / revision
    if final.is_symlink() or (final.exists() and (not final.is_dir() or _revision_files(final) != files)):
        raise PublishError('已有修订对象与发布内容不一致')
    created = not final.exists()
    try:
        if not final.exists():
            for name in files:
                with original_pending.open_regular(stage / name) as asset:
                    os.fsync(asset.fileno())
            _sync_dir(stage)
            stage.rename(final)
        for folder in (parent, library):
            _sync_dir(folder)
        listing = library / 'library.json'
        if not (listing.exists() or listing.is_symlink()):
            actual = None
        else:
            try:
                actual = _read_library_bytes(listing)
            except (OSError, original_pending.IntakeError):
                raise PublishError('无法读取现有资料库索引') from None
        if actual != old_index:
            raise PublishError('资料库索引已变化，请重新核对再发布')
        old_record = records.get(ident, {})
        # Keep unrelated extensions. Listening marks are bound to the old media.
        inherited = {key: value for key, value in old_record.items()
                     if key not in ('resume_seconds', 'resume_sec', 'position_seconds', 'playback_progress',
                                    'artwork', 'artwork_kind')}
        if checked:
            for key in ('content_type','title_status','youtube_id','source_url','status','transcript',
                        'media_revision','progress','finished','replaySeconds','resume_policy','source_kind',
                        'source_title','thumbnail_url','transcript_segments','asr_status','media_key'):
                inherited.pop(key, None)
        if current is None or ident not in records:
            previous_path = ''
        elif final == current:
            previous_path = old_record['media_revision']['previous_path']
        else:
            previous_path = current.relative_to(library).as_posix()
        row = {**inherited, **record, 'media_revision': {
            'sha256': revision, 'path': final.relative_to(library).as_posix(), 'files': files,
            'previous_path': previous_path,
            'resume_policy': 'reset_unmapped',
        }}
        if checked is not None:
            forbidden = {'content_type', 'youtube_id', 'status', 'transcript', 'title_status'}
            zh.check(not forbidden.intersection(row) and _original_signal(row) and not _pending_signal(row)
                     and _revision_files(final) == checked, '提交前原声身份或文件变化')
        _write_snapshot(
            listing,
            prior,
            {**records, ident: row},
            old_index=old_index,
            baseline=baseline,
            allowed_temp_names=allowed_temp_names,
            v2_write=True,
            original_commit=checked is not None,
        )
        return final, row

    except BaseException:
        if checked and created and final.is_dir() and not stage.exists():
            listing = library / 'library.json'
            actual = _read_library_bytes(listing) if listing.exists() else None
            unreferenced = actual == old_index
            if not unreferenced and actual:
                try:
                    _, concurrent = decode_catalog_bytes(actual, id_pattern=_JOB_ID)
                    relative = final.relative_to(library).as_posix()
                    unreferenced = all(relative not in (rev.get('path'), rev.get('previous_path'))
                                       for item in concurrent.values() for rev in [item.get('media_revision', {})])
                except (CatalogWriteGuardError, ValueError, AttributeError):
                    # A malformed concurrent index cannot prove this object is unused.
                    unreferenced = False
            if unreferenced and _revision_files(final) == checked:
                shutil.rmtree(final)
        raise


def _require_audio_preflight(src, job):
    """Apply the default audio checks and refuse BLOCK or REVIEW before merging."""
    from shengjian_audio_preflight import refuse_if_blocked_or_review, run_preflight, PreflightError
    report = run_preflight(src, output_dir=Path(job) / 'preflight', studio_job=Path(job))
    try:
        refuse_if_blocked_or_review(report)
    except PreflightError as error:
        raise PublishError(str(error)) from error
    return report


def _snapshot_library_or_refuse(library):
    from shengjian_library_snapshot import SnapshotError, snapshot
    dest = Path(tempfile.mkdtemp(prefix='.shengjian-pub-snap-', dir=str(Path(library).parent)))
    dest.rmdir()
    try:
        return snapshot(dest, library=library, label='publish_job')
    except SnapshotError as error:
        if dest.exists():
            shutil.rmtree(dest, ignore_errors=True)
        raise PublishError(f'备份失败，拒绝合并: {error}') from error


def _restore_library_snapshot(snap, library):
    """Same-lock publish-failure rollback to the start-of-publish snapshot.

    Passes allow_in_transaction_rollback so member-discipline checks do not block
    reverting this transaction's own writes. CLI snapshot restore must not use this.
    """
    if not snap:
        return
    from shengjian_library_snapshot import restore
    restore(snap, library=library, measure=True, allow_in_transaction_rollback=True)


def _discard_library_snapshot(snap):
    if snap and Path(snap).exists():
        shutil.rmtree(snap, ignore_errors=True)


def _resolve_allow_untranslated_title(job: Path, explicit: bool | None) -> bool:
    if explicit is None:
        return _metadata_dict(job).get('allow_untranslated_title') is True
    if not isinstance(explicit, bool):
        raise PublishError('allow_untranslated_title 参数必须是布尔值')
    return explicit


def _record_untranslated_first_publish(job: Path) -> None:
    metadata_path = job / 'metadata.json'
    if not metadata_path.is_symlink():
        metadata = _metadata_dict(job)
        if metadata.get('title_status') != 'untranslated':
            try:
                atomic_write_json(metadata_path, {**metadata, 'title_status': 'untranslated'})
            except (OSError, ValueError, RecursionError):
                pass
    print('私人听：已显式允许英文首发标题。', file=sys.stderr)



def publish_job(job_dir, library_root=None, *, allow_untranslated_title: bool | None = None, no_device=False) -> dict:
    job = Path(job_dir).expanduser()
    if not (_original_job(job.absolute()) or _original_job(job.resolve())):
        return _publish(job_dir, library_root, allow_untranslated_title=allow_untranslated_title)
    try:
        zh.check(no_device is True and library_root and not allow_untranslated_title and job.is_absolute(),
                 '原声仅允许 --library-root R/library --no-device')
        library = Path(library_root)
        zh.check(job == zh.canonical(job) and job.parent.name == 'ready'
                 and library == job.parents[1] / 'library' and library == zh.canonical(library), '隔离路径')
        with zh.locked(job.parents[1] / 'jobs' / job.name):
            permit = zh.permit(job, library)
            return _publish(job, library, allow_untranslated_title=False, permit=permit)
    except PublishError:
        raise
    except Exception as error:
        raise PublishError(f'原声发布失败：{error}') from error


def _publish(job_dir, library_root, *, allow_untranslated_title, permit=None):
    """Publish a staged render. A same-ID revision only switches the catalog."""
    job = Path(job_dir).expanduser().resolve()
    if not job.is_dir() or job.is_symlink():
        raise PublishError('任务目录不存在')
    job_id = job.name
    if not _JOB_ID.fullmatch(job_id):
        raise PublishError('任务编号无效')
    if job_id == original_pending.EPISODE_ID:
        raise PublishError('已选中文原音节目编号不能作为工作室任务发布')
    src = job / AUDIO_NAME
    if not src.is_file() or src.is_symlink():
        raise PublishError('任务目录里没有完整的 output.mp3')
    library = (Path(library_root).expanduser() if library_root else default_library_root()).resolve()
    try:
        ensure_no_evicted_library_placeholder(library)
        library.mkdir(parents=True, exist_ok=True)
    except CatalogWriteGuardError as error:
        raise PublishError(str(error)) from None
    except OSError as error:
        raise PublishError(f'无法创建 iCloud 资料库：{error}') from error
    preflight = _require_audio_preflight(src, job)
    if permit:
        zh.clear(preflight, job)
        zh.check(permit == zh.permit(job, library), '预检后代次已变化')
    receipt_sha = next((row.get('receipt_sha256') for row in (preflight or {}).get('findings', ())
                        if row.get('code') == 'segment_integrity'), None)
    try:
        with original_pending.library_lock(library):
            snap = _snapshot_library_or_refuse(library)
            try:
                episode_dir, record, used_untranslated_escape = _publish_job_locked(
                    job, src, library, snap=snap, receipt_sha=receipt_sha,
                    allow_untranslated_title=allow_untranslated_title, permit=permit,
                )
            except OriginalRollbackError:
                raise
            except BaseException:
                _discard_library_snapshot(snap)
                raise
            _discard_library_snapshot(snap)
    except (OSError, original_pending.IntakeError) as error:
        raise PublishError(f'写入节目清单失败：{error}') from error
    if used_untranslated_escape:
        _record_untranslated_first_publish(job)
    try:
        record_status(job, ok=True, episode_dir=str(episode_dir), episode_id=job_id)
    except OSError:
        pass
    return {**record, 'episode_dir': str(episode_dir), 'library': str(library)}


def _copy_verified_revision_files(current: Path, stage: Path, expected_files: dict) -> None:
    if not isinstance(expected_files, dict) or not expected_files:
        raise PublishError('现有节目修订文件清单无效')
    for name, expected_sha in expected_files.items():
        if not isinstance(name, str) or not isinstance(expected_sha, str):
            raise PublishError('现有节目修订文件清单无效')
        src_file = current / name
        raw = original_pending.read_bytes(src_file)
        if original_pending.digest(raw) != expected_sha:
            raise PublishError(f'现有节目修订文件摘要不匹配：{name}')
        original_pending.write_bytes(stage / name, raw)


def _has_seekable_published_transcript(
    path: Path, *, audio_sha256: str, duration_sec: float | None,
) -> bool:
    try:
        summary = validate_transcript_zh(original_pending.read_bytes(path))
        require_first_publish_seekable_transcript(
            summary, expected_audio_sha256=audio_sha256, duration_sec=duration_sec,
        )
    except (SidecarError, OverflowError):
        return False
    return True



def _verify_original_baseline(library, records, job):
    for ident, row in records.items():
        folder = _current_episode_dir(library, ident, row)
        episode = zh.load(folder / 'episode.json')
        zh.check(episode.get('id') == ident, '旧集编号')
        for name in (AUDIO_NAME, row.get('file'), row.get('artwork'), row.get('transcript'),
                     episode.get('artwork'), episode.get('transcript')):
            if name:
                zh.check(Path(name).name == name, '旧集附件路径')
                zh.regular(folder / name)
        if row.get('manifest'):
            name = row['manifest']
            zh.check(Path(name).name == name and episode.get('manifest') == name, '旧清单路径')
            manifest = zh.load(folder / name)
            hashes = manifest['sha256']
            zh.check(manifest['episode_id'] == ident and {AUDIO_NAME, 'episode.json'} <= hashes.keys()
                     and all(Path(n).name == n and zh.sha(folder / n) == h for n, h in hashes.items()),
                     '旧清单损坏')
        rev = row.get('media_revision')
        if rev:
            files = _revision_files(folder)
            zh.check(files == rev['files'] and original_pending.digest(original_pending.json_bytes(files)) == rev['sha256'],
                     '旧修订损坏')
        if ident != job.name:
            continue
        src, doc, render = [zh.load(folder / n) for n in (zh.SRC, zh.DOC, zh.RENDER)]
        zh.check(rev and zh.ASSETS <= files.keys() and all(map(_original_signal, (row, episode, src, doc, render)))
                 and not any(map(_pending_signal, (row, episode, src, doc, render)))
                 and not (folder / 'transcript.pending.json').exists()
                 and all(obj.get('audio_kind') == 'original_zh' and obj.get('language') == 'zh'
                         and obj.get('transcript_status') == 'machine_transcribed' and 'content_type' not in obj
                         for obj in (row,episode)), '同编号原声身份不一致')
        incoming = zh.load(job / zh.SRC)
        zh.check(all(src[k] == incoming[k] for k in ('source_sha256','source_url','show'))
                 and row['show'] == episode['show'] == src['show'], '来源变化请换编号')
        tr = zh.validate_anchors(folder, ident, files[AUDIO_NAME], zh.probe(folder/AUDIO_NAME)[0])
        zh.check(doc == zh.document(tr) and render['document_sha256'] == files[zh.DOC]
                 and render['source_identity_sha256'] == files[zh.SRC] and render['audio_sha256'] == files[AUDIO_NAME]
                 and render['sidecar_sha256'] == {n:files[n] for n in zh.SIDES}, '旧原声凭证不符')


def _publish_job_locked(job, src, library, *, snap, receipt_sha=None, allow_untranslated_title=None, permit=None):
    job_id = job.name
    listing = library / 'library.json'
    baseline = _read_library_baseline(listing)
    if baseline.old_index is None:
        prior, records, old_index = {}, {}, None
    else:
        prior = baseline.prior
        _, records = decode_catalog_bytes(baseline.old_index, id_pattern=_JOB_ID)
        old_index = baseline.old_index
    legacy = library / 'episodes' / job_id
    old_record = records.get(job_id, {})
    has_revision = 'media_revision' in old_record
    current = _current_episode_dir(library, job_id, old_record)
    if permit:
        if job_id not in records and (current.exists() or current.is_symlink()):
            raise PublishError('同编号孤立目录')
        _verify_original_baseline(library, records, job)
    elif _original_signal(old_record) or _original_job(current):
        raise PublishError('原声同编号禁止跨类型覆盖')
    current_transcript = current / TRANSCRIPT_FILE
    current_has_transcript = current_transcript.is_file() and not current_transcript.is_symlink()
    if has_revision:
        revision_files = old_record['media_revision'].get('files')
        if (isinstance(revision_files, dict) and TRANSCRIPT_FILE in revision_files
                and not current_has_transcript):
            raise PublishError('无法核验现有节目修订声明的中文译稿 transcript_zh.json，禁止发布')
    existing = job_id in records or current.exists()
    first_publish = job_id not in records
    has_render = any((job / name).exists() or (job / name).is_symlink() for name in RENDER_FILES)
    if receipt_sha and not has_render:
        raise PublishError('预检后逐段收据已变化，拒绝提交')
    if existing and not has_render:
        if not (current / AUDIO_NAME).is_file() or (current / AUDIO_NAME).is_symlink() \
                or original_pending.file_digest(src) != original_pending.file_digest(current / AUDIO_NAME):
            raise PublishError('同编号新版需要可核验的音频、译稿与合成时轴')
    created_at = datetime.fromtimestamp(src.stat().st_mtime, timezone.utc).isoformat(timespec='seconds')
    title = episode_title(job, job_id)
    if not first_publish and looks_like_url_title(title):
        title = job_id
    if not first_publish:
        # 第二十六 / 二十九关：库里中文标题不得被无 allow 的纯英文或更短中文顶掉。
        allow_english_title = _resolve_allow_untranslated_title(job, allow_untranslated_title)
        published_title = old_record.get('title')
        if should_retain_published_chinese_title(
            published_title,
            title,
            allowed=allow_english_title,
        ):
            title = published_title.strip()
    record = {
        'id': job_id,
        'title': title,
        'created_at': created_at,
        'duration_sec': None,
        'source_job_id': job_id,
        'file': AUDIO_NAME,
    }
    youtube_id = episode_youtube_id(job)
    if youtube_id:
        record['youtube_id'] = youtube_id
    with tempfile.TemporaryDirectory(prefix='.render-', dir=library) as staging:
        stage = Path(staging)
        if existing and not has_render and has_revision:
            _copy_verified_revision_files(current, stage, old_record.get('media_revision', {}).get('files'))
        else:
            _copy_audio(src, stage)
        record['duration_sec'] = probe_duration_sec(stage / AUDIO_NAME)
        if has_render:
            for name in RENDER_FILES:
                original_pending.write_bytes(stage / name, original_pending.read_bytes(job / name))
            if receipt_sha and sha256_file(stage / 'render-identity.json') != receipt_sha:
                raise PublishError('预检后逐段收据已变化，拒绝提交')
            config = read_json(job / 'config.json')
            if (job / 'config.json').exists() and not isinstance(config, dict):
                raise PublishError('任务配置无效')
            _validate_render(stage, config or {}, record['duration_sec'], anchor_dir=job)
            if permit:
                _validate_revision_audio(stage / AUDIO_NAME, timeout=max(120, math.ceil(record['duration_sec']/20)))
            else:
                _validate_revision_audio(stage / AUDIO_NAME)

        new_audio_sha = original_pending.file_digest(stage / AUDIO_NAME)
        current_audio_sha = None
        if existing and (current / AUDIO_NAME).is_file() and not (current / AUDIO_NAME).is_symlink():
            current_audio_sha = original_pending.file_digest(current / AUDIO_NAME)
        audio_changed = current_audio_sha is not None and current_audio_sha != new_audio_sha

        legacy_audio = legacy / AUDIO_NAME
        legacy_audio_sha = None
        if existing and legacy != current and legacy_audio.is_file() and not legacy_audio.is_symlink():
            legacy_audio_sha = original_pending.file_digest(legacy_audio)
        same_audio_legacy = legacy if legacy_audio_sha == new_audio_sha else None

        # The prior transcript can still be bound to the legacy audio after an audio change.
        prior_transcript = current_transcript if current_has_transcript else None
        if prior_transcript is None and legacy_audio_sha is not None:
            candidate = legacy / TRANSCRIPT_FILE
            if candidate.is_file() and not candidate.is_symlink():
                prior_transcript = candidate

        retain_seekable_transcript = False
        if not first_publish and prior_transcript is not None:
            prior_is_current = prior_transcript.parent == current
            prior_audio_sha = current_audio_sha if prior_is_current else legacy_audio_sha
            if prior_audio_sha is not None:
                prior_duration = probe_duration_sec(prior_transcript.parent / AUDIO_NAME)
                if prior_duration is None and prior_is_current:
                    prior_duration = old_record.get('duration_sec')
                retain_seekable_transcript = _has_seekable_published_transcript(
                    prior_transcript, audio_sha256=prior_audio_sha, duration_sec=prior_duration,
                )

        # D4 gate: require or deterministically materialize transcript_zh.json.
        job_transcript = job / TRANSCRIPT_FILE
        staged_transcript = stage / TRANSCRIPT_FILE
        if job_transcript.exists() or job_transcript.is_symlink():
            if not job_transcript.is_file() or job_transcript.is_symlink():
                raise PublishError('缺少中文译稿 transcript_zh.json，禁止发布（D4）')
            raw_tr = original_pending.read_bytes(job_transcript)
            if not raw_tr:
                raise PublishError('缺少中文译稿 transcript_zh.json，禁止发布（D4）')
            # A same-audio refresh may already have copied the previous revision into staging.
            staged_transcript.unlink(missing_ok=True)
            original_pending.write_bytes(staged_transcript, raw_tr)
        elif has_render:
            try:
                doc_obj = decode_json_object(original_pending.read_bytes(stage / 'document.json'))
                id_obj = decode_json_object(original_pending.read_bytes(stage / 'render-identity.json'))
                tr_bytes, tr_meta = materialize_transcript_zh_from_document(
                    doc_obj,
                    id_obj,
                    audio_sha256=new_audio_sha,
                    duration_sec=record['duration_sec'],
                    strict_all_non_ad=True,
                    generated_at=created_at,
                )
            except (SidecarError, ValueError) as error:
                raise PublishError(str(error)) from error
            if tr_meta.get('timeline') != 'output.mp3.seconds':
                raise PublishError('成片合成时轴无法与译稿对齐，禁止发布（D4）')
            original_pending.write_bytes(staged_transcript, tr_bytes)
        elif existing and not audio_changed:
            if not staged_transcript.exists():
                if prior_transcript is None or prior_transcript.parent not in (current, same_audio_legacy):
                    raise PublishError('缺少中文译稿 transcript_zh.json，禁止发布（D4）')
                original_pending.write_bytes(staged_transcript, original_pending.read_bytes(prior_transcript))
        else:
            raise PublishError('缺少中文译稿 transcript_zh.json，禁止发布（D4）')

        raw_tr = original_pending.read_bytes(staged_transcript)
        try:
            tr_summary = validate_transcript_zh(
                raw_tr,
                expected_audio_sha256=None if first_publish else new_audio_sha,
            )
            if first_publish or retain_seekable_transcript:
                require_first_publish_seekable_transcript(
                    tr_summary,
                    expected_audio_sha256=new_audio_sha,
                    duration_sec=record['duration_sec'],
                )
        except SidecarError as error:
            if retain_seekable_transcript:
                raise PublishError(REPUBLISH_TRANSCRIPT_DOWNGRADE_ERROR) from error
            if first_publish and str(error) == '中文译稿 audio_sha256 格式无效':
                # The validator decoded these same bytes before rejecting the hash format.
                if decode_json_strict(raw_tr).get('timeline') != OUTPUT_TIMELINE:
                    raise PublishError(FIRST_PUBLISH_TIMELINE_ERROR) from error
                raise PublishError(FIRST_PUBLISH_AUDIO_SHA_ERROR) from error
            raise PublishError(str(error)) from error
        except OverflowError as error:
            if retain_seekable_transcript:
                raise PublishError(REPUBLISH_TRANSCRIPT_DOWNGRADE_ERROR) from error
            if first_publish:
                raise PublishError(FIRST_PUBLISH_TIMING_ERROR) from error
            raise
        # 第三十三关：同音频再发布时，库里译稿显示行含中文、任务译稿显示行完全没有中文
        # → 保留库里那份译稿字节；其后的导读 preserve / 点段保留都按库里译稿哈希判断。
        if (
            not first_publish
            and not audio_changed
            and prior_transcript is not None
            and prior_transcript.parent in (current, same_audio_legacy)
        ):
            try:
                prior_tr_raw = original_pending.read_bytes(prior_transcript)
                prior_tr_summary = validate_transcript_zh(prior_tr_raw)
            except (SidecarError, OSError, OverflowError):
                prior_tr_summary = None
                prior_tr_raw = None
            if prior_tr_raw is not None and (
                transcript_loses_published_chinese(prior_tr_summary, tr_summary)
                # 第四十一关：任务译稿显示行全部来自库里已有显示行，却少了库里某条显示行
                # （整句被删 / 被复制句顶替）→ 保留库里译稿字节，点段也不再因此被剥。
                or transcript_drops_published_lines(prior_tr_summary, tr_summary)
                # 第四十四关：任务译稿会被 App 严格 Codable 解码失败（顶层 text 非字符串等），
                # 库里译稿 App 能读 → 保留库里译稿字节。
                or transcript_incoming_undecodable_by_app(prior_tr_summary, tr_summary)
            ):
                staged_transcript.unlink(missing_ok=True)
                original_pending.write_bytes(staged_transcript, prior_tr_raw)
                tr_summary = prior_tr_summary
        new_transcript_hash = tr_summary['transcript_hash']

        # Stage extract.json / extract.live.json and apply preserve/stale rules.
        from studio_extract import preserve_extract_on_republish

        job_deep_packets: list[dict] = []
        stage_extract_packets: list[dict] = []
        for ext_name in EXTRACT_FILES:
            job_ext = job / ext_name
            if job_ext.exists() or job_ext.is_symlink():
                try:
                    raw_ext = original_pending.read_bytes(job_ext)
                    ext_info = validate_extract_packet(raw_ext, episode_id=job_id)
                except SidecarError as error:
                    raise PublishError(str(error)) from error
                keep_published_extract = False
                if existing and not first_publish:
                    published_ext = _published_extract_source(current, same_audio_legacy, ext_name)
                    if published_ext is not None:
                        try:
                            published_info = validate_extract_packet(
                                original_pending.read_bytes(published_ext), episode_id=job_id,
                            )
                        except SidecarError:
                            published_info = None
                        keep_published_extract = published_info is not None and (
                            extract_packet_downgrades_showable_deep(
                                published_info['packet'], ext_info['packet'],
                            )
                        )
                if keep_published_extract:
                    # 第二十二–二十四 / 二十七 / 三十关：任务导读非可展示、预标 stale、观点更薄或正文更短 → 保留库里那份。
                    if not (stage / ext_name).exists():
                        original_pending.write_bytes(
                            stage / ext_name, original_pending.read_bytes(published_ext),
                        )
                    updated = preserve_extract_on_republish(
                        stage,
                        new_transcript_hash=new_transcript_hash,
                        audio_changed=audio_changed,
                        filename=ext_name,
                    )
                    if isinstance(updated, dict):
                        stage_extract_packets.append(updated)
                    continue
                is_aligned_deep = ext_info['is_deep_ready'] and (
                    (not first_publish) or ext_info['normalized_transcript_hash'] == new_transcript_hash
                )
                if is_aligned_deep:
                    job_deep_packets.append(ext_info['packet'])
                if (not first_publish) or is_aligned_deep:
                    original_pending.write_bytes(stage / ext_name, raw_ext)
                    stage_extract_packets.append(ext_info['packet'])
            elif existing:
                if not (stage / ext_name).exists():
                    src_ext = _published_extract_source(current, same_audio_legacy, ext_name)
                    if src_ext is not None:
                        original_pending.write_bytes(stage / ext_name, original_pending.read_bytes(src_ext))
                if (stage / ext_name).exists():
                    updated = preserve_extract_on_republish(
                        stage,
                        new_transcript_hash=new_transcript_hash,
                        audio_changed=audio_changed,
                        filename=ext_name,
                    )
                    if isinstance(updated, dict):
                        stage_extract_packets.append(updated)

        # 第三十四关：同音频再发布时，库里导读的一句话导读（summary_line）非空，而任务同名导读
        # 缺失 / 空白，或库里为中文而任务为纯英文 → 只把库里的 summary_line 补回任务导读，其余字段照写。
        if existing and not first_publish and not audio_changed:
            for ext_name in EXTRACT_FILES:
                staged_ext = stage / ext_name
                if not (staged_ext.is_file() and not staged_ext.is_symlink()):
                    continue
                published_ext = _published_extract_source(current, same_audio_legacy, ext_name)
                if published_ext is None:
                    continue
                try:
                    restored = restore_published_summary_line(
                        original_pending.read_bytes(staged_ext),
                        original_pending.read_bytes(published_ext),
                    )
                except OSError:
                    restored = None
                if restored is not None:
                    staged_ext.unlink(missing_ok=True)
                    original_pending.write_bytes(staged_ext, restored)

        # 第四十关：无中文点段主路径时，同音频再发布不得把 extract 正文整份换成纯英文。
        # 有中文 point-listen 时不触发（用户仍看点段中文，见第三十六关结论）。
        # 第四十五关：库里 point-listen 含中文但 App 严格 Codable 读不出（index_include "false" 等）时，
        # App 导读页退回读 extract，这份点段不算中文点段主路径 → 仍恢复库里中文导读正文。
        if existing and not first_publish and not audio_changed:
            published_pl_for_body = None
            if (current / POINT_LISTEN_FILE).is_file() and not (current / POINT_LISTEN_FILE).is_symlink():
                try:
                    published_pl_for_body = decode_json_strict(
                        original_pending.read_bytes(current / POINT_LISTEN_FILE),
                    )
                except SidecarError:
                    published_pl_for_body = None
            elif same_audio_legacy and (same_audio_legacy / POINT_LISTEN_FILE).is_file() \
                    and not (same_audio_legacy / POINT_LISTEN_FILE).is_symlink():
                try:
                    published_pl_for_body = decode_json_strict(
                        original_pending.read_bytes(same_audio_legacy / POINT_LISTEN_FILE),
                    )
                except SidecarError:
                    published_pl_for_body = None
            if not _point_listen_is_app_readable_chinese_main_path(
                published_pl_for_body if isinstance(published_pl_for_body, dict) else None,
            ):
                for ext_name in EXTRACT_FILES:
                    staged_ext = stage / ext_name
                    if not (staged_ext.is_file() and not staged_ext.is_symlink()):
                        continue
                    published_ext = _published_extract_source(current, same_audio_legacy, ext_name)
                    if published_ext is None:
                        continue
                    try:
                        restored_body = restore_published_extract_body_chinese(
                            original_pending.read_bytes(staged_ext),
                            original_pending.read_bytes(published_ext),
                        )
                    except OSError:
                        restored_body = None
                    if restored_body is not None:
                        staged_ext.unlink(missing_ok=True)
                        original_pending.write_bytes(staged_ext, restored_body)
                # 正文恢复后刷新 stage 包列表，供后续自动生成点段使用中文正文。
                refreshed_packets: list[dict] = []
                for ext_name in EXTRACT_FILES:
                    staged_ext = stage / ext_name
                    if not (staged_ext.is_file() and not staged_ext.is_symlink()):
                        continue
                    try:
                        refreshed_packets.append(
                            validate_extract_packet(
                                original_pending.read_bytes(staged_ext), episode_id=job_id,
                            )['packet']
                        )
                    except SidecarError:
                        continue
                if refreshed_packets:
                    stage_extract_packets = refreshed_packets

        # Stage / validate / strip point-listen.json.
        pl_built_this_publish = False
        job_pl = job / POINT_LISTEN_FILE
        if job_pl.exists() or job_pl.is_symlink():
            job_pl_raw = original_pending.read_bytes(job_pl)
            keep_published_pl = False
            published_pl_src = None
            incoming_pl_obj = None
            if existing and not first_publish and not audio_changed:
                if (current / POINT_LISTEN_FILE).is_file() and not (current / POINT_LISTEN_FILE).is_symlink():
                    published_pl_src = current / POINT_LISTEN_FILE
                elif same_audio_legacy and (same_audio_legacy / POINT_LISTEN_FILE).is_file()                         and not (same_audio_legacy / POINT_LISTEN_FILE).is_symlink():
                    published_pl_src = same_audio_legacy / POINT_LISTEN_FILE
                if published_pl_src is not None:
                    try:
                        published_pl_obj = decode_json_strict(
                            original_pending.read_bytes(published_pl_src),
                        )
                        incoming_pl_obj = decode_json_strict(job_pl_raw)
                    except SidecarError:
                        published_pl_obj = incoming_pl_obj = None
                    keep_published_pl = (
                        isinstance(published_pl_obj, dict)
                        and isinstance(incoming_pl_obj, dict)
                        and point_listen_drops_published_rows(published_pl_obj, incoming_pl_obj)
                    ) or (
                        bool(stage_extract_packets)
                        and isinstance(published_pl_obj, dict)
                        and isinstance(incoming_pl_obj, dict)
                        and point_listen_thins_published(
                            published_pl_obj,
                            incoming_pl_obj,
                            episode_id=job_id,
                            extract_packets=stage_extract_packets,
                            duration_sec=record.get('duration_sec'),
                        )
                    ) or (
                        # 第四十四关：任务点段会被 App 严格 Codable 解码失败（index_include 非布尔等），
                        # 而库里点段 App 能读 → 保留库里点段。
                        isinstance(published_pl_obj, dict)
                        and isinstance(incoming_pl_obj, dict)
                        and point_listen_incoming_undecodable_by_app(published_pl_obj, incoming_pl_obj)
                    )
            restored_pl = None
            if (
                not keep_published_pl
                and published_pl_src is not None
                and existing and not first_publish and not audio_changed
            ):
                try:
                    # 第三十五关：任务点段可见 viewpoint_text 整份纯英文、库里点段含中文 → 留住库里中文点段文案。
                    restored_pl = restore_published_point_listen_chinese(
                        job_pl_raw, original_pending.read_bytes(published_pl_src),
                    )
                except OSError:
                    restored_pl = None
            skip_english_pl = False
            if (
                not keep_published_pl
                and restored_pl is None
                and published_pl_src is None
                and existing and not first_publish and not audio_changed
            ):
                # 第三十九关：库里无点段，任务点段整份无中文，库里 extract 仍有中文正文 → 不写入纯英文点段。
                try:
                    incoming_pl_for_skip = decode_json_strict(job_pl_raw)
                except SidecarError:
                    incoming_pl_for_skip = None
                published_extracts_for_skip: list[dict] = []
                for ext_name in EXTRACT_FILES:
                    published_ext = _published_extract_source(current, same_audio_legacy, ext_name)
                    if published_ext is None:
                        continue
                    try:
                        published_extracts_for_skip.append(
                            validate_extract_packet(
                                original_pending.read_bytes(published_ext), episode_id=job_id,
                            )['packet']
                        )
                    except (SidecarError, OSError):
                        continue
                skip_english_pl = should_skip_english_point_listen_when_absent(
                    incoming_pl_for_skip if isinstance(incoming_pl_for_skip, dict) else None,
                    published_pl_present=False,
                    published_extract_packets=published_extracts_for_skip,
                )
                # 第四十七关：库里无点段，任务点段 App 读不出 → 跳过写入，避免侧车中毒挡自动生成。
                skip_undecodable_pl = should_skip_undecodable_point_listen_when_absent(
                    incoming_pl_for_skip if isinstance(incoming_pl_for_skip, dict) else None,
                    published_pl_present=False,
                )
                skip_english_pl = skip_english_pl or skip_undecodable_pl
            if keep_published_pl:
                # 第二十五 / 三十二关：任务点段条数更少或等量但文案更短 → 保留库里那份。
                # 第四十二关：保留的库里点段若绑定旧导读编号，而本轮任务点段已绑到新编号的 ready 导读
                # → 只把库里点段的 packet_id 改成任务点段的编号，文案等其余字段保留。
                kept_pl_raw = original_pending.read_bytes(published_pl_src)
                try:
                    kept_pl_obj = decode_json_strict(kept_pl_raw)
                except SidecarError:
                    kept_pl_obj = None
                rebound_kept = _rebind_kept_point_listen_to_incoming(
                    kept_pl_obj, incoming_pl_obj, stage_extract_packets, new_transcript_hash,
                )
                if rebound_kept is not None:
                    kept_pl_raw = (json.dumps(rebound_kept, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
                original_pending.write_bytes(stage / POINT_LISTEN_FILE, kept_pl_raw)
            elif restored_pl is not None:
                original_pending.write_bytes(stage / POINT_LISTEN_FILE, restored_pl)
            elif skip_english_pl:
                # 第三十九 / 四十七关：跳过写入；若 stage 仍无点段，下方可用中文 extract 自动生成。
                pass
            else:
                original_pending.write_bytes(stage / POINT_LISTEN_FILE, job_pl_raw)
        elif existing:
            if not (stage / POINT_LISTEN_FILE).exists() and not audio_changed:
                src_pl = None
                if (current / POINT_LISTEN_FILE).is_file() and not (current / POINT_LISTEN_FILE).is_symlink():
                    src_pl = current / POINT_LISTEN_FILE
                elif same_audio_legacy and (same_audio_legacy / POINT_LISTEN_FILE).is_file() \
                        and not (same_audio_legacy / POINT_LISTEN_FILE).is_symlink():
                    src_pl = same_audio_legacy / POINT_LISTEN_FILE
                if src_pl is not None:
                    original_pending.write_bytes(stage / POINT_LISTEN_FILE, original_pending.read_bytes(src_pl))
            if (stage / POINT_LISTEN_FILE).exists():
                has_ready_deep = any(
                    pkt.get('status') == 'ready' and pkt.get('mode') != 'light'
                    for pkt in stage_extract_packets
                )
                if audio_changed or not has_ready_deep:
                    (stage / POINT_LISTEN_FILE).unlink(missing_ok=True)
                elif not audio_changed:
                    # 第三十七关：任务未带点段、继承库里点段，但导读已换编号 → 改绑而非校验失败。
                    try:
                        inherited_pl = decode_json_strict(
                            original_pending.read_bytes(stage / POINT_LISTEN_FILE),
                        )
                    except SidecarError:
                        inherited_pl = None
                    rebound = rebind_point_listen_to_ready_deep(
                        inherited_pl if isinstance(inherited_pl, dict) else None,
                        ready_deep_packets=stage_extract_packets,
                        staged_transcript_hash=new_transcript_hash,
                    )
                    if rebound is not None:
                        (stage / POINT_LISTEN_FILE).unlink(missing_ok=True)
                        original_pending.write_bytes(
                            stage / POINT_LISTEN_FILE,
                            (json.dumps(rebound, ensure_ascii=False, indent=2) + '\n').encode('utf-8'),
                        )
        packets_for_generated_pl = (
            stage_extract_packets if (existing and stage_extract_packets) else job_deep_packets
        )
        if not (stage / POINT_LISTEN_FILE).exists() and packets_for_generated_pl and tr_summary.get('timeline') == 'output.mp3.seconds':
            for pkt in packets_for_generated_pl:
                generated_pl = build_point_listen_from_bound_segments(
                    episode_id=job_id,
                    audio_sha256=new_audio_sha,
                    duration_sec=record['duration_sec'],
                    transcript_summary=tr_summary,
                    packet=pkt,
                )
                if generated_pl is not None:
                    atomic_write_json(stage / POINT_LISTEN_FILE, generated_pl)
                    pl_built_this_publish = True
                    break

        if (stage / POINT_LISTEN_FILE).exists():
            try:
                validate_point_listen(
                    original_pending.read_bytes(stage / POINT_LISTEN_FILE),
                    episode_id=job_id,
                    audio_sha256=new_audio_sha,
                    duration_sec=record['duration_sec'],
                    extract_packets=job_deep_packets if first_publish else stage_extract_packets,
                    transcript_summary=tr_summary,
                )
            except SidecarError as error:
                if error.reason == POINT_LISTEN_UNBOUND_REASON:
                    if first_publish and not pl_built_this_publish:
                        raise PublishError('新转首发点段未绑定成片译稿句子，禁止发布（一次做齐）') from error
                    raise PublishError('点段未绑定成片译稿句子，禁止发布') from error
                raise PublishError(str(error)) from error

        used_untranslated_escape = False
        # First-publish one-pass gate: require deep ready extract + validated point-listen.json.
        if first_publish:
            if not job_deep_packets:
                raise PublishError(
                    '新转首发缺少就绪导读（extract.json / extract.live.json 非 light ready），禁止发布（一次做齐）'
                )
            if not (stage / POINT_LISTEN_FILE).exists():
                raise PublishError(
                    '新转首发缺少可用 point-listen.json（先听这几段/点段），禁止发布（一次做齐）'
                )
            allow_english = _resolve_allow_untranslated_title(job, allow_untranslated_title)
            require_first_publish_chinese_title(record['title'], allowed=allow_english)
            used_untranslated_escape = not contains_cjk(record['title'])
            if used_untranslated_escape:
                record['title_status'] = 'untranslated'

        _stage_cover(
            job,
            stage,
            record,
            first_publish=first_publish,
            published_record=old_record if existing else None,
            published_dir=current if existing else None,
        )
        if has_render:
            try:
                staged_receipt = decode_json_object(original_pending.read_bytes(stage / 'render-identity.json'))
            except (PublishError, OSError, ValueError, TypeError, KeyError):
                staged_receipt = {}
            if (
                isinstance(staged_receipt, dict)
                and staged_receipt.get('render_mode') == 'text_local_tts'
                and staged_receipt.get('backend') == 'macos-say-local'
            ):
                record = {**record, 'content_type': 'article_listen'}
        if permit:
            meta = zh.load(job / zh.META)
            zh.check(record['title'] == meta['title'], '标题变化')
            record.pop('youtube_id', None)
            record.update({k: meta[k] for k in ('show','guests','audio_kind','language','transcript_status')})
        atomic_write_json(stage / 'episode.json', record)
        checked = None
        if permit:
            zh.check(permit == zh.permit(job, library) and zh.load(stage / 'episode.json') == record, '提交代次/节目不符')
            result = _validate_original_zh_render(stage, stage, job, record['duration_sec'])
            checked = _revision_files(stage)
            expected = zh.ASSETS | ({record['artwork']} if 'artwork' in record else set())
            zh.check(checked.keys() == expected and result['receipt_sha256'] == receipt_sha and
                     all(checked[n] == zh.sha(job/n) for n in zh.ASSETS - {'episode.json'}), '最终文件不一致')
        if has_render or (existing and has_revision):
            episode_dir, row = _publish_revision(
                library,
                current if existing else None,
                prior,
                records,
                record,
                stage,
                checked=checked,
                old_index=old_index,
                baseline=baseline,
                allowed_temp_names=frozenset({stage.name}),
            )
            return episode_dir, row, used_untranslated_escape
        legacy.parent.mkdir(parents=True, exist_ok=True)
        if not existing:
            stage.rename(legacy)
        try:
            if existing:
                # Same audio; metadata and cover refresh keep the existing media.
                keep_point_listen = (stage / POINT_LISTEN_FILE).exists()
                for entry in stage.iterdir():
                    if entry.name != AUDIO_NAME:
                        entry.replace(legacy / entry.name)
                if not keep_point_listen:
                    (legacy / POINT_LISTEN_FILE).unlink(missing_ok=True)
            row = _episode_record(legacy, records.get(job_id, {}))
            if row is None:
                raise PublishError('发布的节目清单格式无效')
            _write_snapshot(
                listing,
                prior,
                {**records, job_id: row},
                old_index=old_index,
                baseline=baseline,
                allowed_temp_names=frozenset({stage.name}),
            )
        except Exception:
            if existing:
                _restore_library_snapshot(snap, library)
            else:
                # The old catalog has not been replaced. Remove only this append's files.
                shutil.rmtree(legacy)
            raise
    return legacy, record, used_untranslated_escape


def _stage_cover(
    job,
    episode_dir,
    record,
    *,
    first_publish: bool = True,
    published_record: dict | None = None,
    published_dir: Path | None = None,
):
    try:
        from studio_artwork import attach_cover
        thumbnail = _metadata_dict(job).get('thumbnail_url')
        cover = attach_cover(job, episode_dir, record['title'],
                             thumbnail_url=thumbnail if isinstance(thumbnail, str) else None)
    except Exception:
        cover = None
    if not (
        isinstance(cover, dict)
        and cover.get('file') in ('cover.jpg', 'cover.png', 'cover.webp')
        and cover.get('kind') in ('provided', 'thumbnail', 'title', 'placeholder')
    ):
        return
    # 第二十八关：再发布不得用更低阶封面顶掉库里更好封面。
    if (
        not first_publish
        and isinstance(published_record, dict)
        and published_dir is not None
        and should_retain_published_artwork(published_record.get('artwork_kind'), cover.get('kind'))
    ):
        old_file = published_record.get('artwork')
        old_kind = published_record.get('artwork_kind')
        if (
            isinstance(old_file, str)
            and old_file in ('cover.jpg', 'cover.png', 'cover.webp')
            and isinstance(old_kind, str)
            and old_kind in ('provided', 'thumbnail', 'title', 'placeholder')
        ):
            src = published_dir / old_file
            if src.is_file() and not src.is_symlink():
                new_file = cover['file']
                if new_file != old_file:
                    (episode_dir / new_file).unlink(missing_ok=True)
                raw = original_pending.read_bytes(src)
                dst = episode_dir / old_file
                if dst.exists() or dst.is_symlink():
                    if not (dst.is_file() and not dst.is_symlink() and dst.read_bytes() == raw):
                        dst.unlink(missing_ok=True)
                        original_pending.write_bytes(dst, raw)
                else:
                    original_pending.write_bytes(dst, raw)
                record['artwork'] = old_file
                record['artwork_kind'] = old_kind
                return
    record['artwork'] = cover['file']
    record['artwork_kind'] = cover['kind']


def publish_original_pending(package_dir, *, library_root, expected_catalog_sha256, confirm_episode):
    from studio_original_delivery import receive

    return receive(package_dir, library_root=library_root,
                   expected_catalog_sha256=expected_catalog_sha256, confirm_episode=confirm_episode)


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv and argv[0] == 'original-pending':
        from studio_original_delivery import receive_cli

        return receive_cli(argv[1:], publish_original_pending)
    parser = argparse.ArgumentParser(
        description='把已完成的工作室任务发布到 iCloud 私人听资料库', allow_abbrev=False,
    )
    parser.add_argument('--job-dir', required=True, type=Path)
    parser.add_argument('--library-root', type=Path)
    parser.add_argument('--library', type=Path, default=None, help='覆盖资料库根目录，默认 iCloud Drive 里的「中文播客私人库」')
    parser.add_argument('--refresh-title', action='store_true', help='发布前刷新视频标题和节目名，不重新合成音频')
    parser.add_argument('--allow-untranslated-title', action='store_true', default=None,
                        help='显式允许新转首发使用英文展示标题，仍禁止链接和空标题')
    parser.add_argument('--no-device', action='store_true', help='不往连着 Mac 的 iPhone 直接拷贝，只发布到 iCloud')
    args = parser.parse_args(argv)
    job = args.job_dir.expanduser()
    if job.resolve().name == original_pending.EPISODE_ID:
        print('私人听：发布失败：已选中文原音节目编号不能作为工作室任务发布', file=sys.stderr)
        return 1
    original = _original_job(job.absolute()) or _original_job(job.resolve())
    if args.library_root and not original:
        print('--library-root 仅适用于隔离原声发布', file=sys.stderr)
        return 1
    if original and (not args.library_root or args.library or not args.no_device or args.refresh_title
                     or args.allow_untranslated_title):
        print('原声仅允许 --library-root R/library --no-device', file=sys.stderr)
        return 1
    try:
        if args.refresh_title and job.is_dir():
            ensure_publishable_title(job, fetch=True, allow_ytdlp=True, force_translate=True)
            status = _metadata_dict(job).get('title_status')
            if status == 'untranslated':
                print('私人听：此操作没有标题翻译额度，标题暂用英文主题和原节目名。', file=sys.stderr)
        result = publish_job(job, library_root=args.library_root or args.library,
                             allow_untranslated_title=args.allow_untranslated_title,
                             **({'no_device': True} if original else {}))
    except Exception as error:
        message = str(error) or type(error).__name__
        print(f'私人听：发布失败：{message}', file=sys.stderr)
        if not original and job.is_dir():
            try:
                record_status(job, ok=False, error=message[:500])
            except OSError:
                pass
        return 1
    print(f"私人听：已发布「{result['title']}」→ {result['episode_dir']}")
    if not args.no_device:
        try:
            from studio_push_iphone import push_after_publish
            push_after_publish(result, job)
        except Exception:
            pass
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
