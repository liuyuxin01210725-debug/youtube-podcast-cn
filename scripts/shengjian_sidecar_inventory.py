#!/usr/bin/env python3
"""Read-only sidecar inventory exit backed by studio_sidecars.classify_episode_dir_alignment.

Single source of truth for whether an episode directory (or library) may be
marked complete: strictly ``alignment.get('can_mark_complete') is True``.
Never writes or modifies any catalog, audio, or sidecar files.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Sequence

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

import studio_sidecars


class SidecarInventoryError(RuntimeError):
    """Raised when library discovery or CLI arguments fail closed."""


def normalize_inventory_message(alignment: dict) -> str | None:
    """Return None when strictly complete, otherwise a normalized failure message."""
    if alignment.get('can_mark_complete') is True:
        return None
    state = alignment.get('state')
    if state == 'extract_stale_or_mismatch':
        return alignment.get('message') or studio_sidecars.SIDECAR_ALIGNMENT_MISMATCH_ERROR
    if state == 'aligned':
        reason = alignment.get('reason') or 'missing_point_listen'
        return alignment.get('message') or f'侧车尚未就绪，不得记为已齐（{reason}）'
    reason = alignment.get('reason') or 'missing'
    return alignment.get('message') or f'侧车尚未就绪，不得记为已齐（{reason}）'


def inventory_episode_dir(
    episode_dir: str | Path,
    *,
    episode_id: str | None = None,
    audio_sha256: str | None = None,
    duration_sec: float | None = None,
    require_point_listen: bool = True,
) -> dict:
    """Classify one episode or objects/<sha> directory without resolving symlinks."""
    ep_path = Path(episode_dir)
    alignment = studio_sidecars.classify_episode_dir_alignment(
        ep_path,
        episode_id=episode_id,
        audio_sha256=audio_sha256,
        duration_sec=duration_sec,
        require_point_listen=require_point_listen,
    )
    can_complete = alignment.get('can_mark_complete') is True
    return {
        'episode_dir': str(ep_path),
        'complete': can_complete,
        'can_mark_complete': can_complete,
        'state': alignment.get('state'),
        'transcript_hash': alignment.get('transcript_hash'),
        'aligned_packet_id': alignment.get('aligned_packet_id'),
        'reason': alignment.get('reason'),
        'message': normalize_inventory_message(alignment),
    }


def _validate_lexical_relative_path(raw_path: object) -> Path:
    """Validate a catalog media_revision.path lexically without calling .resolve()."""
    if not isinstance(raw_path, str) or not raw_path.strip():
        raise SidecarInventoryError('library.json 中 media_revision.path 必须为非空字符串')
    if raw_path.startswith('/') or '\\' in raw_path:
        raise SidecarInventoryError(f'media_revision.path 不得为绝对路径或包含反斜杠: {raw_path!r}')
    raw_segments = raw_path.split('/')
    if any(seg in ('.', '..') for seg in raw_segments):
        raise SidecarInventoryError(f'media_revision.path 不得包含 . 或 .. 路径段: {raw_path!r}')
    rel = Path(raw_path)
    if rel.is_absolute() or len(rel.parts) == 0 or any(part in ('.', '..') for part in rel.parts):
        raise SidecarInventoryError(f'media_revision.path 非法或越界: {raw_path!r}')
    return rel


def _validate_fallback_episode_id(ep_id: object) -> Path:
    """Validate episode.id before building lexical fallback episodes/<id>."""
    if (
        not isinstance(ep_id, str)
        or not ep_id.strip()
        or '/' in ep_id
        or '\\' in ep_id
        or '..' in ep_id
        or ep_id == '.'
    ):
        raise SidecarInventoryError(f'library.json 中 episode.id 非法，无法回退 episodes/<id>: {ep_id!r}')
    return Path('episodes') / ep_id


def _dedupe_lexical_paths(paths: Sequence[str | Path]) -> list[Path]:
    """Deduplicate paths preserving order via lexical Path normalization (no .resolve())."""
    seen: set[str] = set()
    unique: list[Path] = []
    for raw in paths:
        p = Path(raw)
        key = str(p)
        if key in seen:
            continue
        seen.add(key)
        unique.append(p)
    return unique


def discover_library_episode_dirs(library_root: str | Path) -> list[Path]:
    """Discover episode directories under library_root with lexical anti-escape and symlink guards."""
    root = Path(library_root)
    if root.is_symlink() or not root.is_dir():
        raise SidecarInventoryError(f'library_root 不存在、非目录或为符号链接: {root}')

    catalog_path = root / 'library.json'
    if catalog_path.is_symlink():
        raise SidecarInventoryError(f'library.json 不得为符号链接: {catalog_path}')

    if catalog_path.exists():
        if not catalog_path.is_file():
            raise SidecarInventoryError(f'library.json 不是普通文件: {catalog_path}')
        try:
            raw_bytes = catalog_path.read_bytes()
        except OSError as exc:
            raise SidecarInventoryError(f'读取 library.json 失败: {exc}') from exc
        try:
            catalog = studio_sidecars.decode_json_strict(raw_bytes)
        except studio_sidecars.SidecarError as exc:
            raise SidecarInventoryError(f'解析 library.json 失败: {exc}') from exc

        episodes = catalog.get('episodes')
        if not isinstance(episodes, list):
            raise SidecarInventoryError('library.json 缺少有效的 episodes 列表')

        discovered: list[Path] = []
        for idx, row in enumerate(episodes):
            if not isinstance(row, dict):
                raise SidecarInventoryError(f'library.json episodes[{idx}] 必须为对象')
            rev = row.get('media_revision')
            if rev is not None and not isinstance(rev, dict):
                raise SidecarInventoryError(f'library.json episodes[{idx}].media_revision 必须为对象')
            if isinstance(rev, dict) and 'path' in rev and rev['path'] is not None:
                rel = _validate_lexical_relative_path(rev['path'])
            else:
                rel = _validate_fallback_episode_id(row.get('id'))

            cur = root
            for part in rel.parts[:-1]:
                cur = cur / part
                if cur.is_symlink():
                    raise SidecarInventoryError(f'library_root 中间目录不得为符号链接: {cur}')
            discovered.append(root / rel)

        return _dedupe_lexical_paths(discovered)

    episodes_dir = root / 'episodes'
    if episodes_dir.is_symlink():
        raise SidecarInventoryError(f'episodes 目录不得为符号链接: {episodes_dir}')
    if episodes_dir.exists():
        if not episodes_dir.is_dir():
            raise SidecarInventoryError(f'episodes 路径不是目录: {episodes_dir}')
        try:
            children = sorted(episodes_dir.iterdir(), key=lambda p: p.name)
        except OSError as exc:
            raise SidecarInventoryError(f'枚举 episodes 目录失败: {exc}') from exc
        return _dedupe_lexical_paths([p for p in children if p.is_symlink() or p.is_dir()])

    return []


def inventory_batch(episode_dirs: Sequence[str | Path], *, require_point_listen: bool = True) -> dict:
    """Inventory a batch of episode directories and return complete/bucketed summary JSON."""
    unique_dirs = _dedupe_lexical_paths(episode_dirs)
    items = [
        inventory_episode_dir(ep_dir, require_point_listen=require_point_listen)
        for ep_dir in unique_dirs
    ]
    complete: list[str] = []
    incomplete: list[str] = []
    buckets: dict[str, list[str]] = {
        'complete': [],
        'extract_stale_or_mismatch': [],
        'missing': [],
        'aligned_without_point_listen': [],
    }
    for item in items:
        ep_str = item['episode_dir']
        if item['can_mark_complete'] is True:
            complete.append(ep_str)
            buckets['complete'].append(ep_str)
        else:
            incomplete.append(ep_str)
            state = item.get('state')
            if state == 'extract_stale_or_mismatch':
                buckets['extract_stale_or_mismatch'].append(ep_str)
            elif state == 'aligned':
                buckets['aligned_without_point_listen'].append(ep_str)
            else:
                buckets['missing'].append(ep_str)

    total = len(items)
    complete_count = len(complete)
    incomplete_count = len(incomplete)
    return {
        'mode': 'batch',
        'total': total,
        'complete_count': complete_count,
        'incomplete_count': incomplete_count,
        'all_complete': total > 0 and incomplete_count == 0,
        'complete': complete,
        'incomplete': incomplete,
        'buckets': buckets,
        'items': items,
    }


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description='Read-only sidecar inventory exit backed by studio_sidecars.classify_episode_dir_alignment.'
    )
    parser.add_argument('episode_dirs', nargs='*', help='Episode or objects/<sha> directories to inspect.')
    parser.add_argument('--batch', action='store_true', help='Force batch summary JSON mode.')
    parser.add_argument('--library-root', default=None, help='Discover episode directories from library root.')
    parser.add_argument(
        '--require-complete',
        action='store_true',
        help='In batch mode, exit 2 when total == 0 or any episode is not complete.',
    )
    parser.add_argument('--json', action='store_true', help='Output JSON in single-episode mode.')
    parser.add_argument('--episode-id', default=None, help='Override episode_id (single-episode mode only).')
    parser.add_argument('--audio-sha256', default=None, help='Override audio_sha256 (single-episode mode only).')
    parser.add_argument('--duration-sec', type=float, default=None, help='Override duration_sec (single-episode mode only).')
    parser.add_argument(
        '--no-require-point-listen',
        action='store_true',
        help='Pass require_point_listen=False to observe aligned state (still never marks complete without PL).',
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_arg_parser()
    try:
        args = parser.parse_args(list(argv) if argv is not None else None)
    except SystemExit as exc:
        return exc.code if isinstance(exc.code, int) else 2

    if not args.episode_dirs and args.library_root is None:
        print('ERROR: 请提供 episode_dir 位置参数或 --library-root', file=sys.stderr)
        return 2

    is_batch = bool(args.batch or args.library_root is not None or len(args.episode_dirs) > 1)
    if is_batch and (
        args.episode_id is not None or args.audio_sha256 is not None or args.duration_sec is not None
    ):
        print('ERROR: --episode-id / --audio-sha256 / --duration-sec 仅允许在单集模式使用', file=sys.stderr)
        return 2

    require_point_listen = not args.no_require_point_listen

    if not is_batch:
        rec = inventory_episode_dir(
            Path(args.episode_dirs[0]),
            episode_id=args.episode_id,
            audio_sha256=args.audio_sha256,
            duration_sec=args.duration_sec,
            require_point_listen=require_point_listen,
        )
        if args.json:
            print(json.dumps(rec, ensure_ascii=False, indent=2))
        if rec['can_mark_complete'] is True:
            if not args.json:
                print(f"COMPLETE {rec['episode_dir']} (packet={rec.get('aligned_packet_id') or '-'})")
            return 0
        msg = rec.get('message') or '侧车尚未就绪，不得记为已齐'
        print(f"{rec['episode_dir']}: {msg}", file=sys.stderr)
        return 2

    discovered: list[Path] = []
    if args.library_root is not None:
        try:
            discovered = discover_library_episode_dirs(args.library_root)
        except SidecarInventoryError as exc:
            print(f'ERROR: {exc}', file=sys.stderr)
            return 2

    targets = _dedupe_lexical_paths([*discovered, *(Path(p) for p in args.episode_dirs)])
    report = inventory_batch(targets, require_point_listen=require_point_listen)
    print(json.dumps(report, ensure_ascii=False, indent=2))

    if args.require_complete and report['all_complete'] is not True:
        if report['total'] == 0:
            print('未发现可盘点节目目录（fail-closed）', file=sys.stderr)
        else:
            for item in report['items']:
                if item['can_mark_complete'] is not True:
                    msg = item.get('message') or '侧车尚未就绪，不得记为已齐'
                    print(f"{item['episode_dir']}: {msg}", file=sys.stderr)
        return 2

    return 0


if __name__ == '__main__':
    raise SystemExit(main())
