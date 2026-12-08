#!/usr/bin/env python3
"""Transactional metadata snapshot / restore for 声间 write-set.

Covers the real metadata write set (catalog/manifest/pointers, listen_notes,
listen_along_notes / 听中笔记, book_notes, book_state, progress/Continue
user-state, insights, staging, and other mutable indexes). Reuses audio objects;
never copies audio; never hard-links metadata back onto the live tree. Backup
failure refuses the caller. Restore is a whole-snapshot swap so a later
generation is not partially overwritten by an older one. Does not promise full
recovery if recovery would require uninstalling the app (which deletes Documents).
"""
from __future__ import annotations

import json
import os
import re
import shutil
import stat
import tempfile
import time
from pathlib import Path

from library_write_guard import (
    CatalogBaseline,
    CatalogWriteGuardError,
    decode_catalog_bytes,
    verify_catalog_transition,
)

_LIBRARY_ID_PATTERN = re.compile(r'^[A-Za-z0-9_-]{1,80}$')

AUDIO_SUFFIXES = {'.mp3', '.m4a', '.wav', '.aac', '.caf', '.flac', '.ogg', '.aiff', '.aif'}
SKIP_DIR_NAMES = {'objects', '.git', 'DerivedData'}
DOCUMENTS_KNOWN = (
    'listen_notes.json',
    'listen_along_notes.json',
    'listen_note_insights.json',
    'book_notes.json',
    'book_notes.v1.json',
    'book_state.json',
    'book_state.v1.json',
    'user-state.json',
    'insights.json',
)
LIBRARY_KNOWN = (
    'library.json',
    'library.json.bak',
    'user-state.json',
    'bookmarks.json',
    'insights.json',
    'catalog.json',
    'manifest.json',
)


class SnapshotError(RuntimeError):
    pass


def _is_audio(path: Path) -> bool:
    return path.suffix.lower() in AUDIO_SUFFIXES


def _should_skip_dir(name: str) -> bool:
    return name in SKIP_DIR_NAMES or name.startswith('.shengjian-snap')


def iter_metadata_files(root: Path):
    if not root.is_dir():
        return
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = sorted(
            name for name in dirnames
            if not _should_skip_dir(name) and not os.path.islink(os.path.join(dirpath, name))
        )
        for name in sorted(filenames):
            path = Path(dirpath) / name
            if path.is_symlink():
                # Record the symlink itself as metadata only if it does not point at audio objects we skip.
                yield path
                continue
            if not path.is_file():
                continue
            if _is_audio(path):
                continue
            yield path


def _copy_file(src: Path, dest: Path):
    dest.parent.mkdir(parents=True, exist_ok=True)
    if src.is_symlink():
        dest.symlink_to(os.readlink(src))
        return
    # Regular copy, never a hard link (a hard link would pollute the original).
    shutil.copy2(src, dest, follow_symlinks=False)
    info = dest.stat()
    if info.st_nlink > 1 and not dest.is_symlink():
        # Copy2 should have produced a new inode; refuse if it did not.
        raise SnapshotError(f'快照产生了硬链接，拒绝: {dest}')


def collect_roots(*, library=None, documents=None, preferences=None, extras=None):
    roots = {}
    if library is not None:
        roots['library'] = Path(library)
    if documents is not None:
        roots['documents'] = Path(documents)
    if preferences is not None:
        roots['preferences'] = Path(preferences)
    for index, extra in enumerate(extras or []):
        roots[f'extra-{index}'] = Path(extra)
    return roots


def snapshot(dest, *, library=None, documents=None, preferences=None, extras=None, label='snapshot'):
    dest = Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists():
        raise SnapshotError(f'快照目标已存在，拒绝覆盖: {dest}')
    roots = collect_roots(library=library, documents=documents, preferences=preferences, extras=extras)
    if not roots:
        raise SnapshotError('没有可快照的写路径，拒绝合并')
    tmp = Path(tempfile.mkdtemp(prefix='shengjian-snap-wip-', dir=str(dest.parent if dest.parent.is_dir() else None)))
    manifest = {
        'label': label,
        'roots': {},
        'files': [],
        'absent': [],
        'skipped_audio': 0,
        'skipped_objects_dirs': True,
    }
    try:
        for name, root in roots.items():
            entry = {'path': str(root), 'existed': root.exists(), 'is_dir': root.is_dir() if root.exists() else False}
            manifest['roots'][name] = entry
            if not root.exists():
                manifest['absent'].append(name)
                continue
            if not root.is_dir():
                raise SnapshotError(f'写路径不是目录: {root}')
            staged = tmp / 'roots' / name
            staged.mkdir(parents=True, exist_ok=True)
            # Known names are recorded even when absent, so restore can keep them absent.
            known = DOCUMENTS_KNOWN if name == 'documents' else LIBRARY_KNOWN if name == 'library' else ()
            present = {p.relative_to(root).as_posix() for p in iter_metadata_files(root)}
            for known_name in known:
                if known_name not in present and not (root / known_name).exists():
                    manifest['absent'].append(f'{name}:{known_name}')
            for path in iter_metadata_files(root):
                rel = path.relative_to(root)
                target = staged / rel
                _copy_file(path, target)
                st = path.lstat()
                manifest['files'].append({
                    'root': name,
                    'rel': rel.as_posix(),
                    'size': st.st_size,
                    'mode': stat.S_IMODE(st.st_mode),
                    'symlink': path.is_symlink(),
                    'sha256': None if path.is_symlink() else _sha256(path),
                })
        if not manifest['files'] and all(not info['existed'] for info in manifest['roots'].values()):
            raise SnapshotError('写路径都不存在，备份失败，拒绝合并')
        (tmp / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
        dest.parent.mkdir(parents=True, exist_ok=True)
        os.replace(tmp, dest)
    except Exception as exc:
        if tmp.exists():
            shutil.rmtree(tmp, ignore_errors=True)
        if isinstance(exc, SnapshotError):
            raise
        raise SnapshotError(f'备份失败，拒绝合并: {exc}') from exc
    return dest


def _sha256(path: Path):
    import hashlib
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def load_manifest(snap: Path):
    manifest_path = Path(snap) / 'manifest.json'
    if not manifest_path.is_file():
        raise SnapshotError(f'快照缺 manifest，拒绝恢复: {snap}')
    try:
        return json.loads(manifest_path.read_text(encoding='utf-8'))
    except (OSError, json.JSONDecodeError) as exc:
        raise SnapshotError(f'快照 manifest 不可读，拒绝恢复: {exc}') from exc


def _snapshot_has_usable_library_catalog(snap: Path, manifest: dict) -> bool:
    """True only when snapshot carries a regular, decodable library.json (not iCloud placeholder)."""
    snap_catalog = snap / 'roots' / 'library' / 'library.json'
    snap_lib_root = snap / 'roots' / 'library'
    if snap_lib_root.is_dir():
        try:
            names = os.listdir(snap_lib_root)
        except OSError:
            names = []
        if any(name.casefold() == '.library.json.icloud' for name in names) and not (
            snap_catalog.is_file() and not snap_catalog.is_symlink()
        ):
            return False
    expected_entry = next(
        (
            item for item in (manifest.get('files') or [])
            if isinstance(item, dict) and item.get('root') == 'library' and item.get('rel') == 'library.json'
        ),
        None,
    )
    if expected_entry is None and not (snap_catalog.exists() or snap_catalog.is_symlink()):
        return False
    if expected_entry is not None:
        if expected_entry.get('symlink') or not snap_catalog.is_file() or snap_catalog.is_symlink():
            return False
        expected_sha = expected_entry.get('sha256')
        if not isinstance(expected_sha, str):
            return False
        try:
            if _sha256(snap_catalog) != expected_sha:
                return False
        except OSError:
            return False
    if snap_catalog.is_symlink() or not snap_catalog.is_file():
        return False
    try:
        decode_catalog_bytes(snap_catalog.read_bytes(), id_pattern=_LIBRARY_ID_PATTERN)
    except (OSError, CatalogWriteGuardError):
        return False
    return True


def _verify_snapshot_library_catalog(snap: Path, manifest: dict) -> None:
    snap_catalog = snap / 'roots' / 'library' / 'library.json'
    expected_entry = next(
        (
            item for item in (manifest.get('files') or [])
            if isinstance(item, dict) and item.get('root') == 'library' and item.get('rel') == 'library.json'
        ),
        None,
    )
    if expected_entry is not None:
        if expected_entry.get('symlink') or not snap_catalog.is_file() or snap_catalog.is_symlink():
            raise SnapshotError(f'快照内 library.json 缺失或无效，拒绝恢复: {snap}')
        expected_sha = expected_entry.get('sha256')
        if not isinstance(expected_sha, str) or _sha256(snap_catalog) != expected_sha:
            raise SnapshotError(f'快照内 library.json 校验和不匹配，拒绝恢复: {snap}')
    if snap_catalog.exists() or snap_catalog.is_symlink():
        if snap_catalog.is_symlink() or not snap_catalog.is_file():
            raise SnapshotError(f'快照内 library.json 格式无效，拒绝恢复: {snap}')
        try:
            decode_catalog_bytes(snap_catalog.read_bytes(), id_pattern=_LIBRARY_ID_PATTERN)
        except (OSError, CatalogWriteGuardError) as exc:
            raise SnapshotError(f'快照内 library.json 格式无效，拒绝恢复: {exc}') from exc


def _assert_live_catalog_restore_allowed(
    live_library: Path,
    snap: Path,
    manifest: dict,
    *,
    allow_in_transaction_rollback: bool,
) -> None:
    """Before moving live metadata aside: refuse missing snapshot catalog / shrink / v2↓ / gen regress.

    allow_in_transaction_rollback is only for same-lock publish-failure rollback to the
    start-of-publish snapshot; CLI restore must not pass True.
    """
    live_catalog = Path(live_library) / 'library.json'
    live_has = False
    try:
        live_has = live_catalog.is_file() and not live_catalog.is_symlink()
    except OSError:
        live_has = False
    snap_usable = _snapshot_has_usable_library_catalog(snap, manifest)
    if live_has and not snap_usable:
        raise SnapshotError(
            f'快照缺少可用的 library.json（缺失或仅有 iCloud 占位），拒绝恢复以免删掉活库清单: {snap}'
        )
    if allow_in_transaction_rollback:
        return
    if not live_has:
        # No live catalog to protect via member discipline; still require usable snap when
        # restoring a library root that already existed as empty verified elsewhere.
        return
    if not snap_usable:
        raise SnapshotError(f'快照内 library.json 不可用，拒绝恢复: {snap}')
    try:
        live_bytes = live_catalog.read_bytes()
        snap_bytes = (snap / 'roots' / 'library' / 'library.json').read_bytes()
        prior, by_id = decode_catalog_bytes(live_bytes, id_pattern=_LIBRARY_ID_PATTERN)
    except (OSError, CatalogWriteGuardError) as exc:
        raise SnapshotError(f'无法核对活库清单与快照，拒绝恢复: {exc}') from exc
    baseline = CatalogBaseline(
        old_index=live_bytes,
        prior=prior,
        old_ids=frozenset(by_id),
        verified_empty=False,
    )
    try:
        verify_catalog_transition(baseline, snap_bytes, id_pattern=_LIBRARY_ID_PATTERN)
    except CatalogWriteGuardError as exc:
        raise SnapshotError(f'快照清单相对活库降级（缩集/v2→flat/代数倒退），拒绝恢复: {exc}') from exc



_ICLOUD_PLACEHOLDER_NAME = re.compile(r'^\.(?P<logical>.+)\.icloud$', re.IGNORECASE)


def _logical_name_for_icloud_placeholder(filename: str):
    """Return the logical filename for an iCloud placeholder, or None."""
    match = _ICLOUD_PLACEHOLDER_NAME.match(filename)
    if not match:
        return None
    logical = match.group('logical')
    if not logical or '/' in logical or logical in ('.', '..'):
        return None
    return logical


def _assert_snapshot_does_not_placeholder_live_sidecars(snap: Path, roots: dict) -> None:
    """Refuse whole restore when a snapshot iCloud placeholder would replace a live regular sidecar.

    Covers CLI restore and publish-failure rollback alike — there is no
    allow_in_transaction_rollback escape. Class 18 still protects library.json
    member discipline separately; this gate covers every metadata path under the
    restore roots (episode transcript / point-listen / extract, and any other
    non-audio metadata file).
    """
    snap = Path(snap)
    for root_name, dest_root in roots.items():
        snap_root = snap / 'roots' / root_name
        dest_root = Path(dest_root)
        try:
            snap_is_dir = snap_root.is_dir()
        except OSError as exc:
            raise SnapshotError(
                f'无法读取快照根 {root_name}，拒绝恢复以免用占位冲掉活库侧车: {exc}'
            ) from exc
        if not snap_is_dir:
            continue
        try:
            dest_exists = dest_root.exists()
        except OSError as exc:
            raise SnapshotError(
                f'无法读取活库根 {root_name}，拒绝恢复以免用占位冲掉活库侧车: {exc}'
            ) from exc
        if not dest_exists:
            continue
        try:
            for dirpath, dirnames, filenames in os.walk(snap_root, followlinks=False):
                dirnames[:] = sorted(
                    name for name in dirnames
                    if not _should_skip_dir(name) and not os.path.islink(os.path.join(dirpath, name))
                )
                rel_dir = Path(dirpath).relative_to(snap_root)
                name_set = set(filenames)
                for filename in sorted(filenames):
                    logical = _logical_name_for_icloud_placeholder(filename)
                    if logical is None:
                        continue
                    if logical in name_set:
                        snap_real = Path(dirpath) / logical
                        try:
                            real_ok = snap_real.is_file() and not snap_real.is_symlink()
                        except OSError as exc:
                            rel_disp = (rel_dir / logical).as_posix() if str(rel_dir) != '.' else logical
                            raise SnapshotError(
                                f'快照内占位与疑似真实文件关系不明，拒绝恢复: '
                                f'{root_name}:{rel_disp} ({exc})'
                            ) from exc
                        if real_ok:
                            # Snapshot still carries the real file; restore will bring it back.
                            continue
                        # Listed but not a usable regular file → treat as unclear / only-placeholder.
                    live_path = dest_root / rel_dir / logical
                    try:
                        live_regular = live_path.is_file() and not live_path.is_symlink()
                    except OSError as exc:
                        raise SnapshotError(
                            f'无法判断活库侧车是否为真实文件，拒绝恢复: {live_path} ({exc})'
                        ) from exc
                    if live_regular:
                        rel_disp = (rel_dir / logical).as_posix() if str(rel_dir) != '.' else logical
                        raise SnapshotError(
                            f'快照仅有 iCloud 占位 .{logical}.icloud，活库已有真实文件 {rel_disp}，'
                            f'拒绝恢复以免冲掉侧车: {snap}'
                        )
        except SnapshotError:
            raise
        except OSError as exc:
            raise SnapshotError(
                f'无法遍历快照元数据以核对占位，拒绝恢复: {exc}'
            ) from exc


def _assert_snapshot_does_not_empty_live_sidecars(snap: Path, roots: dict) -> None:
    """Refuse whole restore when a snapshot empty file would replace a non-empty live sidecar.

    Zero-byte regular files are not usable content. Replacing a live non-empty
    regular file with an empty snapshot file is the same family of injury as
    iCloud placeholders (class 19): non-content over content. Publish-failure
    rollback is NOT exempt.
    """
    snap = Path(snap)
    for root_name, dest_root in roots.items():
        snap_root = snap / 'roots' / root_name
        dest_root = Path(dest_root)
        try:
            snap_is_dir = snap_root.is_dir()
        except OSError as exc:
            raise SnapshotError(
                f'无法读取快照根 {root_name}，拒绝恢复以免用空文件冲掉活库侧车: {exc}'
            ) from exc
        if not snap_is_dir:
            continue
        try:
            dest_exists = dest_root.exists()
        except OSError as exc:
            raise SnapshotError(
                f'无法读取活库根 {root_name}，拒绝恢复以免用空文件冲掉活库侧车: {exc}'
            ) from exc
        if not dest_exists:
            continue
        try:
            for dirpath, dirnames, filenames in os.walk(snap_root, followlinks=False):
                dirnames[:] = sorted(
                    name for name in dirnames
                    if not _should_skip_dir(name) and not os.path.islink(os.path.join(dirpath, name))
                )
                rel_dir = Path(dirpath).relative_to(snap_root)
                for filename in sorted(filenames):
                    if _logical_name_for_icloud_placeholder(filename) is not None:
                        # Placeholder names are handled by the class-19 gate.
                        continue
                    snap_path = Path(dirpath) / filename
                    try:
                        if snap_path.is_symlink() or not snap_path.is_file():
                            continue
                        snap_size = snap_path.stat().st_size
                    except OSError as exc:
                        rel_disp = (rel_dir / filename).as_posix() if str(rel_dir) != '.' else filename
                        raise SnapshotError(
                            f'无法读取快照侧车大小，拒绝恢复: {root_name}:{rel_disp} ({exc})'
                        ) from exc
                    if snap_size != 0:
                        continue
                    live_path = dest_root / rel_dir / filename
                    try:
                        live_regular = live_path.is_file() and not live_path.is_symlink()
                        live_size = live_path.stat().st_size if live_regular else 0
                    except OSError as exc:
                        raise SnapshotError(
                            f'无法判断活库侧车是否非空，拒绝恢复: {live_path} ({exc})'
                        ) from exc
                    if live_regular and live_size > 0:
                        rel_disp = (rel_dir / filename).as_posix() if str(rel_dir) != '.' else filename
                        raise SnapshotError(
                            f'快照侧车为空文件，活库已有非空真实文件 {rel_disp}，'
                            f'拒绝恢复以免冲掉侧车: {snap}'
                        )
        except SnapshotError:
            raise
        except OSError as exc:
            raise SnapshotError(
                f'无法遍历快照元数据以核对空文件，拒绝恢复: {exc}'
            ) from exc



def _assert_snapshot_matches_manifest(snap: Path, manifest: dict, roots: dict) -> None:
    """Refuse whole restore when snapshot bytes no longer match their own manifest.

    At snapshot time every metadata file records size / symlink / sha256. Restore
    previously only checked library.json against that record. If a sidecar is later
    truncated, swapped for a broken symlink, deleted, or an unrecorded file appears
    under snap/roots, restore must refuse the whole swap so the live library stays
    intact. Publish-failure rollback is NOT exempt. Designed time-travel (file
    absent at snapshot / listed in manifest['absent']) is unchanged.
    """
    snap = Path(snap)
    files = manifest.get('files')
    if not isinstance(files, list):
        raise SnapshotError(
            f'快照 manifest 缺 files 或格式不对，拒绝恢复: {snap}'
        )
    expected: set[tuple[str, str]] = set()
    for index, item in enumerate(files):
        if not isinstance(item, dict):
            raise SnapshotError(
                f'快照 manifest files[{index}] 格式不对，拒绝恢复: {snap}'
            )
        root_name = item.get('root')
        rel = item.get('rel')
        if not isinstance(root_name, str) or not root_name:
            raise SnapshotError(
                f'快照 manifest files[{index}] 缺 root，拒绝恢复: {snap}'
            )
        if not isinstance(rel, str) or not rel or rel.startswith('/') or '..' in Path(rel).parts:
            raise SnapshotError(
                f'快照 manifest files[{index}] rel 非法，拒绝恢复: {snap}'
            )
        if root_name not in roots:
            continue
        expected.add((root_name, rel))
        snap_path = snap / 'roots' / root_name / rel
        expected_symlink = bool(item.get('symlink'))
        try:
            is_symlink = snap_path.is_symlink()
            is_file = snap_path.is_file()
        except OSError as exc:
            raise SnapshotError(
                f'无法读取快照文件 {root_name}:{rel}，拒绝恢复: {exc}'
            ) from exc
        if expected_symlink:
            if not is_symlink:
                raise SnapshotError(
                    f'快照文件 {root_name}:{rel} 应为符号链接但已损坏或缺失，'
                    f'与自身 manifest 不符，拒绝恢复: {snap}'
                )
            continue
        if is_symlink or not is_file:
            raise SnapshotError(
                f'快照文件 {root_name}:{rel} 缺失或类型不符（manifest 记普通文件），'
                f'拒绝恢复: {snap}'
            )
        expected_size = item.get('size')
        expected_sha = item.get('sha256')
        if not isinstance(expected_size, int) or expected_size < 0:
            raise SnapshotError(
                f'快照 manifest 未记有效 size（{root_name}:{rel}），拒绝恢复: {snap}'
            )
        if not isinstance(expected_sha, str) or not expected_sha:
            raise SnapshotError(
                f'快照 manifest 未记有效 sha256（{root_name}:{rel}），拒绝恢复: {snap}'
            )
        try:
            actual_size = snap_path.stat().st_size
            actual_sha = _sha256(snap_path)
        except OSError as exc:
            raise SnapshotError(
                f'无法核对快照文件 {root_name}:{rel}，拒绝恢复: {exc}'
            ) from exc
        if actual_size != expected_size or actual_sha != expected_sha:
            raise SnapshotError(
                f'快照文件 {root_name}:{rel} 已与自身 manifest 不符'
                f'（size/sha256），拒绝恢复: {snap}'
            )

    for root_name in roots:
        snap_root = snap / 'roots' / root_name
        try:
            snap_is_dir = snap_root.is_dir()
        except OSError as exc:
            raise SnapshotError(
                f'无法读取快照根 {root_name} 以核对照 manifest，拒绝恢复: {exc}'
            ) from exc
        if not snap_is_dir:
            continue
        try:
            for path in iter_metadata_files(snap_root):
                rel = path.relative_to(snap_root).as_posix()
                if (root_name, rel) not in expected:
                    raise SnapshotError(
                        f'快照多出 manifest 未记录的文件 {root_name}:{rel}，'
                        f'拒绝恢复: {snap}'
                    )
        except SnapshotError:
            raise
        except OSError as exc:
            raise SnapshotError(
                f'无法遍历快照元数据以核对照 manifest，拒绝恢复: {exc}'
            ) from exc


def restore(
    snap,
    *,
    library=None,
    documents=None,
    preferences=None,
    extras=None,
    measure=True,
    allow_in_transaction_rollback: bool = False,
):
    snap = Path(snap)
    manifest = load_manifest(snap)
    roots = collect_roots(library=library, documents=documents, preferences=preferences, extras=extras)
    if 'library' in roots:
        _verify_snapshot_library_catalog(snap, manifest)
        _assert_live_catalog_restore_allowed(
            Path(library),
            snap,
            manifest,
            allow_in_transaction_rollback=bool(allow_in_transaction_rollback),
        )
    # Class 19: refuse replacing live regular sidecars with iCloud placeholders
    # (publish-failure rollback is NOT exempt).
    _assert_snapshot_does_not_placeholder_live_sidecars(snap, roots)
    # Class 20: refuse replacing non-empty live sidecars with empty snapshot files
    # (publish-failure rollback is NOT exempt).
    _assert_snapshot_does_not_empty_live_sidecars(snap, roots)
    # Class 21: refuse when snapshot files no longer match their own manifest
    # fingerprints (truncated / lost / type-changed / unrecorded extras).
    # Publish-failure rollback is NOT exempt.
    _assert_snapshot_matches_manifest(snap, manifest, roots)
    # Bind restore targets to the same role names used at snapshot time.
    started = time.perf_counter()
    # Stage a complete replacement tree per root, then swap, so gen2 is not
    # partially overwritten by a gen1 catalog mid-restore.
    work = Path(tempfile.mkdtemp(prefix='shengjian-restore-wip-', dir=str(snap.parent)))
    try:
        for name, dest_root in roots.items():
            if name not in manifest['roots']:
                raise SnapshotError(f'快照不含写路径 {name}，拒绝恢复以免新旧代混写')
            staged = work / name
            staged.mkdir(parents=True, exist_ok=True)
            snap_root = snap / 'roots' / name
            if snap_root.is_dir():
                for dirpath, dirnames, filenames in os.walk(snap_root, followlinks=False):
                    rel_dir = Path(dirpath).relative_to(snap_root)
                    (staged / rel_dir).mkdir(parents=True, exist_ok=True)
                    dirnames[:] = sorted(dirnames)
                    for filename in sorted(filenames):
                        src = Path(dirpath) / filename
                        _copy_file(src, staged / rel_dir / filename)
            # Swap: move current metadata aside, move staged in, then delete aside.
            dest_root = Path(dest_root)
            dest_root.mkdir(parents=True, exist_ok=True)
            aside = Path(tempfile.mkdtemp(prefix='shengjian-restore-aside-', dir=str(dest_root.parent)))
            # Move only metadata files we manage; leave objects/ and audio in place.
            moved = []
            try:
                live_files = list(iter_metadata_files(dest_root))
                for path in live_files:
                    rel = path.relative_to(dest_root)
                    target = aside / rel
                    target.parent.mkdir(parents=True, exist_ok=True)
                    os.replace(path, target)
                    moved.append((path, target))
                for dirpath, dirnames, filenames in os.walk(staged, followlinks=False):
                    rel_dir = Path(dirpath).relative_to(staged)
                    (dest_root / rel_dir).mkdir(parents=True, exist_ok=True)
                    for filename in filenames:
                        src = Path(dirpath) / filename
                        os.replace(src, dest_root / rel_dir / filename)
            except Exception as exc:
                # Roll the aside back before failing.
                for original, parked in moved:
                    original.parent.mkdir(parents=True, exist_ok=True)
                    if not original.exists():
                        os.replace(parked, original)
                raise SnapshotError(f'恢复失败，已尝试回退现场: {exc}') from exc
            shutil.rmtree(aside, ignore_errors=True)
        elapsed = time.perf_counter() - started
        report = {
            'ok': True,
            'elapsed_sec': elapsed,
            'files': len(manifest.get('files') or []),
        }
        if measure:
            report['elapsed_sec'] = elapsed
        return report
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    import argparse
    import sys
    p = argparse.ArgumentParser(description='声间元数据事务快照 / 恢复（不复制音频，不碰生产库除非显式路径）')
    sub = p.add_subparsers(dest='cmd', required=True)
    s = sub.add_parser('snapshot')
    s.add_argument('--dest', required=True)
    s.add_argument('--library', default=None)
    s.add_argument('--documents', default=None)
    s.add_argument('--preferences', default=None)
    r = sub.add_parser('restore')
    r.add_argument('--snap', required=True)
    r.add_argument('--library', default=None)
    r.add_argument('--documents', default=None)
    r.add_argument('--preferences', default=None)
    args = p.parse_args()
    try:
        if args.cmd == 'snapshot':
            dest = snapshot(args.dest, library=args.library, documents=args.documents, preferences=args.preferences)
            print(dest)
        else:
            report = restore(args.snap, library=args.library, documents=args.documents, preferences=args.preferences)
            print(json.dumps(report, ensure_ascii=False, indent=2))
    except SnapshotError as exc:
        print(f'ERROR: {exc}', file=sys.stderr)
        sys.exit(2)
