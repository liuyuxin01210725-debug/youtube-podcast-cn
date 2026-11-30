"""Official WebVTT dialogue alignment, anchor selection, and cache manifest verification."""
from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import time
from typing import Callable

from podcast_captions import CaptionPiece, parse_vtt_pieces
from studio_recovery import _read_regular_bytes, _save_bytes, decode_json_object

ALIGNMENT_VERSION = 1
ANCHOR_WINDOW_PAD_MS = 8000
MAX_ANCHOR_OFFSET_MS = 1000
MIN_MATCH_WORDS = 4
MAX_RETRIES_PER_SEGMENT = 2  # 1 initial + 2 retries = 3 attempts max
SEGMENT_DEADLINE_S = 30.0

_SFX_TAG_RE = re.compile(
    r'\[[^\]]*(?:music|applause|laughter|cheering|noise|sfx|sound|silence|intro|outro)[^\]]*\]'
    r'|\([^\)]*(?:music|applause|laughter|cheering|noise|sfx|sound|silence)[^\)]*\)'
    r'|[♪♫]+',
    re.IGNORECASE,
)
_OUTRO_BOILERPLATE_RE = re.compile(
    r'^(?:thanks?\s+(?:you\s+)?for\s+listening|thank\s+you\s+for\s+watching|'
    r'please\s+subscribe|subscribe\s+(?:and|to)|follow\s+us|rate\s+and\s+review|'
    r'see\s+you\s+next\s+(?:time|week)|bye\s*(?:bye)?)[.!?\s]*$',
    re.IGNORECASE,
)
_WORD_RE = re.compile(r"[a-z0-9]+(?:'[a-z0-9]+)?", re.ASCII)


@dataclass(frozen=True)
class FilteredCue:
    start_ms: int
    end_ms: int
    text: str
    words: tuple[str, ...]
    source_index: int


@dataclass(frozen=True)
class AnchorResult:
    position: str  # 'start' | 'middle' | 'end'
    cue_start_ms: int
    matched_start_ms: int
    offset_ms: int
    attempts: int
    phrase: str


@dataclass(frozen=True)
class AlignmentOutcome:
    ok: bool
    reason: str
    anchors: tuple[AnchorResult, ...] = ()
    dialogue_coverage_ratio: float = 0.0


def normalize_words(text: str) -> tuple[str, ...]:
    return tuple(_WORD_RE.findall(text.casefold()))


def clean_dialogue_text(text: str) -> str:
    cleaned = _SFX_TAG_RE.sub(' ', text)
    cleaned = ' '.join(cleaned.split()).strip()
    if not cleaned:
        return ''
    if _OUTRO_BOILERPLATE_RE.match(cleaned):
        return ''
    return cleaned


def filter_dialogue_cues(pieces: list[CaptionPiece], duration_ms: int) -> tuple[list[FilteredCue], float]:
    """Strip sound-effect tags and outro boilerplate; validate cue bounds."""
    if duration_ms <= 0:
        raise ValueError('音频时长无效')
    kept: list[FilteredCue] = []
    dialogue_ms = 0
    for piece in pieces:
        if piece.start_ms < 0 or piece.end_ms < piece.start_ms:
            raise ValueError('字幕时间轴存在逆序或负值')
        if piece.end_ms > duration_ms + 5000:
            raise ValueError('字幕末段超出音频时长')
        dialogue = clean_dialogue_text(piece.text)
        if not dialogue:
            continue
        words = normalize_words(dialogue)
        if len(words) < MIN_MATCH_WORDS:
            continue
        kept.append(
            FilteredCue(
                start_ms=piece.start_ms,
                end_ms=piece.end_ms,
                text=dialogue,
                words=words,
                source_index=piece.source_index,
            )
        )
        dialogue_ms += max(0, piece.end_ms - piece.start_ms)
    ratio = min(1.0, dialogue_ms / duration_ms) if duration_ms > 0 else 0.0
    return kept, ratio


def _select_anchor_cues(cues: list[FilteredCue]) -> list[tuple[str, FilteredCue]]:
    if not cues:
        return []
    if len(cues) == 1:
        return [('start', cues[0]), ('middle', cues[0]), ('end', cues[0])]
    if len(cues) == 2:
        return [('start', cues[0]), ('middle', cues[0]), ('end', cues[1])]
    mid_idx = len(cues) // 2
    return [('start', cues[0]), ('middle', cues[mid_idx]), ('end', cues[-1])]


def _candidate_phrases(cue: FilteredCue) -> list[tuple[str, tuple[str, ...]]]:
    """Generate up to 3 distinct >=4-word phrases from a cue for 1 initial + 2 retries."""
    words = cue.words
    if len(words) < MIN_MATCH_WORDS:
        return []
    candidates: list[tuple[str, tuple[str, ...]]] = []
    # 1. Leading phrase (up to 6 words)
    w0 = words[: min(6, len(words))]
    candidates.append((' '.join(w0), w0))
    # 2. Trailing phrase if cue is longer
    if len(words) > MIN_MATCH_WORDS:
        start = max(1, len(words) - min(6, len(words)))
        w1 = words[start:]
        if w1 != w0 and len(w1) >= MIN_MATCH_WORDS:
            candidates.append((' '.join(w1), w1))
    # 3. Middle slice if cue is even longer
    if len(words) >= 7:
        mid = (len(words) - MIN_MATCH_WORDS) // 2
        w2 = words[mid : mid + MIN_MATCH_WORDS]
        if w2 not in (w0, candidates[-1][1]):
            candidates.append((' '.join(w2), w2))
    return candidates[: 1 + MAX_RETRIES_PER_SEGMENT]


def _find_unique_phrase_match(
    asr_records: list[dict],
    target_words: tuple[str, ...],
) -> int | None:
    """Return matched start_ms iff target_words appears uniquely as >=4 consecutive words."""
    flat_words: list[tuple[str, int]] = []
    for rec in asr_records:
        text = str(rec.get('text') or '')
        rec_start = int(round(float(rec.get('start', 0)) * 1000))
        rec_end = int(round(float(rec.get('end', 0)) * 1000))
        words = normalize_words(text)
        if not words:
            continue
        span = max(0, rec_end - rec_start)
        for idx, w in enumerate(words):
            word_ms = rec_start + (span * idx // len(words)) if len(words) > 1 else rec_start
            flat_words.append((w, word_ms))

    n = len(target_words)
    if n < MIN_MATCH_WORDS or len(flat_words) < n:
        return None

    matches: list[int] = []
    for i in range(len(flat_words) - n + 1):
        if tuple(w for w, _ in flat_words[i : i + n]) == target_words:
            matches.append(flat_words[i][1])
    if len(matches) != 1:
        return None
    return matches[0]


def verify_dialogue_alignment(
    vtt_text: str,
    duration_ms: int,
    recognize_window: Callable[[int, int, float], list[dict]],
    *,
    segment_deadline_s: float = SEGMENT_DEADLINE_S,
) -> AlignmentOutcome:
    """Verify start/middle/end dialogue anchors against short-window local ASR.

    recognize_window(window_start_ms, window_end_ms, deadline_monotonic) -> list[{start, end, text}]
    """
    try:
        pieces = parse_vtt_pieces(vtt_text)
        cues, coverage = filter_dialogue_cues(pieces, duration_ms)
    except Exception as exc:
        return AlignmentOutcome(ok=False, reason=f'invalid_vtt_or_bounds: {exc}')

    if not cues:
        return AlignmentOutcome(ok=False, reason='no_substantive_dialogue_cues')

    anchors_to_check = _select_anchor_cues(cues)
    verified: list[AnchorResult] = []

    for pos, cue in anchors_to_check:
        deadline = time.monotonic() + segment_deadline_s
        phrases = _candidate_phrases(cue)
        if not phrases:
            return AlignmentOutcome(ok=False, reason=f'no_anchor_phrase_{pos}', dialogue_coverage_ratio=coverage)

        win_start = max(0, cue.start_ms - ANCHOR_WINDOW_PAD_MS)
        win_end = min(duration_ms, cue.end_ms + ANCHOR_WINDOW_PAD_MS)
        matched_result: AnchorResult | None = None

        for attempt_idx, (phrase_str, phrase_words) in enumerate(phrases, start=1):
            if time.monotonic() >= deadline:
                return AlignmentOutcome(ok=False, reason=f'anchor_timeout_{pos}', dialogue_coverage_ratio=coverage)
            try:
                records = recognize_window(win_start, win_end, deadline)
            except TimeoutError:
                return AlignmentOutcome(ok=False, reason=f'anchor_timeout_{pos}', dialogue_coverage_ratio=coverage)
            except Exception as exc:
                return AlignmentOutcome(ok=False, reason=f'anchor_asr_error_{pos}: {exc}', dialogue_coverage_ratio=coverage)

            if time.monotonic() > deadline:
                return AlignmentOutcome(ok=False, reason=f'anchor_timeout_{pos}', dialogue_coverage_ratio=coverage)

            matched_ms = _find_unique_phrase_match(records, phrase_words)
            if matched_ms is None:
                continue
            offset = abs(matched_ms - cue.start_ms)
            if offset <= MAX_ANCHOR_OFFSET_MS:
                matched_result = AnchorResult(
                    position=pos,
                    cue_start_ms=cue.start_ms,
                    matched_start_ms=matched_ms,
                    offset_ms=offset,
                    attempts=attempt_idx,
                    phrase=phrase_str,
                )
                break
            # Explicit timing offset on a unique phrase match -> immediate misalignment.
            return AlignmentOutcome(
                ok=False,
                reason=f'anchor_misaligned_{pos}_offset_{offset}ms',
                dialogue_coverage_ratio=coverage,
            )

        if matched_result is None:
            return AlignmentOutcome(
                ok=False,
                reason=f'anchor_unmatched_after_retries_{pos}',
                dialogue_coverage_ratio=coverage,
            )
        verified.append(matched_result)

    return AlignmentOutcome(
        ok=True,
        reason='aligned',
        anchors=tuple(verified),
        dialogue_coverage_ratio=coverage,
    )


def build_subtitle_manifest(
    *,
    config: dict,
    source_identity: dict,
    final_media_url: str,
    track: dict,
    response_content_type: str,
    vtt_sha256: str,
    alignment: AlignmentOutcome,
) -> dict:
    binding = config.get('episode_binding') or {}
    return {
        'schema_version': 1,
        'validation_version': ALIGNMENT_VERSION,
        'show_id': binding.get('show_id', ''),
        'feed_url': binding.get('feed_url', ''),
        'guid': binding.get('guid', ''),
        'enclosure_url': binding.get('enclosure_url', ''),
        'source_url': (config.get('source') or {}).get('value', ''),
        'final_media_url': final_media_url,
        'wav_sha256': source_identity.get('sha256', ''),
        'wav_bytes': source_identity.get('bytes', 0),
        'wav_duration_ms': source_identity.get('duration_ms', 0),
        'track_url': track.get('url', ''),
        'track_language': track.get('language', ''),
        'declared_mime': track.get('mime_type', ''),
        'response_content_type': response_content_type,
        'vtt_sha256': vtt_sha256,
        'alignment_ok': bool(alignment.ok),
        'dialogue_coverage_ratio': alignment.dialogue_coverage_ratio,
        'anchors': [
            {
                'position': a.position,
                'cue_start_ms': a.cue_start_ms,
                'matched_start_ms': a.matched_start_ms,
                'offset_ms': a.offset_ms,
                'attempts': a.attempts,
            }
            for a in alignment.anchors
        ],
    }


def load_valid_cached_vtt(
    job_dir: Path,
    *,
    config: dict,
    source_identity: dict,
    track: dict,
) -> str | None:
    """Return cached VTT text iff manifest + VTT SHA-256 + identity + media lock all match."""
    sub_dir = job_dir / 'source-subtitles'
    vtt_path = sub_dir / 'subtitles.en.vtt'
    manifest_path = sub_dir / 'manifest.json'
    if vtt_path.is_symlink() or manifest_path.is_symlink():
        return None
    if not vtt_path.is_file() or not manifest_path.is_file():
        return None
    try:
        manifest = decode_json_object(_read_regular_bytes(manifest_path))
        vtt_bytes = _read_regular_bytes(vtt_path)
    except (OSError, ValueError, RecursionError):
        return None

    actual_vtt_sha = hashlib.sha256(vtt_bytes).hexdigest()
    binding = config.get('episode_binding') or {}
    if (
        manifest.get('validation_version') != ALIGNMENT_VERSION
        or manifest.get('alignment_ok') is not True
        or manifest.get('vtt_sha256') != actual_vtt_sha
        or manifest.get('wav_sha256') != source_identity.get('sha256')
        or manifest.get('wav_bytes') != source_identity.get('bytes')
        or manifest.get('wav_duration_ms') != source_identity.get('duration_ms')
        or manifest.get('show_id') != binding.get('show_id', '')
        or manifest.get('feed_url') != binding.get('feed_url', '')
        or manifest.get('guid') != binding.get('guid', '')
        or manifest.get('enclosure_url') != binding.get('enclosure_url', '')
        or manifest.get('source_url') != (config.get('source') or {}).get('value', '')
        or manifest.get('track_url') != track.get('url', '')
        or manifest.get('track_language') != track.get('language', '')
        or manifest.get('declared_mime') != track.get('mime_type', '')
    ):
        return None
    try:
        text = vtt_bytes.decode('utf-8')
        parse_vtt_pieces(text)
    except Exception:
        return None
    return text


def save_cached_vtt(job_dir: Path, vtt_bytes: bytes, manifest: dict) -> None:
    sub_dir = job_dir / 'source-subtitles'
    sub_dir.mkdir(exist_ok=True)
    vtt_path = sub_dir / 'subtitles.en.vtt'
    manifest_path = sub_dir / 'manifest.json'
    _save_bytes(vtt_path, vtt_bytes)
    _save_bytes(manifest_path, json.dumps(manifest, ensure_ascii=False, indent=2).encode('utf-8'))
