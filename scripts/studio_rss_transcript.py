"""Podcasting 2.0 transcript selection and WebVTT validation (clean-room)."""
from __future__ import annotations

from dataclasses import dataclass
import re
from urllib.parse import urlsplit

from podcast_captions import CaptionUnavailableError, parse_vtt_pieces

_EN_LANG_RE = re.compile(r'^en(?:-[a-z0-9]{2,8})*$', re.ASCII)
_ALLOWED_VTT_MIMES = {'text/vtt', 'application/vtt'}


@dataclass(frozen=True)
class SelectedTranscript:
    url: str
    language: str
    mime_type: str


@dataclass(frozen=True)
class TranscriptResolution:
    status: str  # 'locked' | 'none' | 'ambiguous'
    track: SelectedTranscript | None = None
    reason: str = ''


def normalize_vtt_mime(raw_mime: str | None) -> str:
    if not isinstance(raw_mime, str):
        return ''
    base = raw_mime.split(';', 1)[0].strip().casefold()
    return base if base in _ALLOWED_VTT_MIMES else ''


def normalize_english_tag(raw_lang: str | None) -> str:
    if not isinstance(raw_lang, str):
        return ''
    tag = raw_lang.strip().casefold()
    return tag if _EN_LANG_RE.fullmatch(tag) else ''


def _is_valid_https_track_url(url: str) -> bool:
    if not isinstance(url, str):
        return False
    text = url.strip()
    if not text or len(text) > 2000 or any(ch.isspace() for ch in text):
        return False
    try:
        parsed = urlsplit(text)
    except ValueError:
        return False
    return parsed.scheme.lower() == 'https' and bool(parsed.hostname) and not parsed.username and not parsed.password


def resolve_episode_vtt(transcripts) -> TranscriptResolution:
    """Select an unambiguous English WebVTT track from Podcasting 2.0 declarations."""
    deduped: dict[tuple[str, str, str], SelectedTranscript] = {}
    for decl in transcripts or ():
        if isinstance(decl, dict):
            url = (decl.get('url') or '').strip()
            raw_mime = decl.get('mime_type') or decl.get('type') or ''
            raw_lang = decl.get('language') or ''
        else:
            url = (getattr(decl, 'url', '') or '').strip()
            raw_mime = getattr(decl, 'mime_type', '') or ''
            raw_lang = getattr(decl, 'language', '') or ''
        if not _is_valid_https_track_url(url):
            continue
        mime = normalize_vtt_mime(raw_mime)
        if not mime:
            continue
        lang = normalize_english_tag(raw_lang)
        if not lang:
            continue
        key = (url, mime, lang)
        if key not in deduped:
            deduped[key] = SelectedTranscript(url=url, language=lang, mime_type=mime)

    unique = list(deduped.values())
    if not unique:
        return TranscriptResolution(status='none', track=None, reason='no_eligible_english_vtt')
    if len(unique) > 1:
        return TranscriptResolution(status='ambiguous', track=None, reason='multiple_english_vtt_tracks')
    return TranscriptResolution(status='locked', track=unique[0], reason='ok')


def validate_vtt_payload(content_type: str | None, body: bytes) -> str:
    """Validate response MIME type, WEBVTT signature, and parseable cues."""
    mime = normalize_vtt_mime(content_type)
    if not mime:
        raise CaptionUnavailableError(f'字幕响应 MIME 不符: {content_type or ""}')
    try:
        text = body.decode('utf-8')
    except UnicodeDecodeError as exc:
        raise CaptionUnavailableError('字幕响应不是有效 UTF-8') from exc
    if text.startswith('\ufeff'):
        text = text[1:]
    stripped = text.lstrip('\r\n ')
    if not re.match(r'^WEBVTT(?:$|[ \t\r\n])', stripped):
        raise CaptionUnavailableError('字幕缺少有效 WEBVTT 签名')
    # Reject HTML or XML payloads masquerading with a WEBVTT prefix.
    head = stripped[:256].casefold()
    if '<!doctype html' in head or '<html' in head:
        raise CaptionUnavailableError('字幕响应疑似 HTML 页面')
    parse_vtt_pieces(text)
    return text
