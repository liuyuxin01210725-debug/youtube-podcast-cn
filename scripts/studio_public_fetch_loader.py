"""Single-read SHA-256 verified loader for studio_public_fetch.py (anti-TOCTOU)."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import re
import stat
import sys
import types

_ROOT = Path(__file__).resolve().parents[1]
APPROVED_FETCH_PATH = (_ROOT / 'scripts' / 'studio_public_fetch.py').resolve()
APPROVED_SHA_PATH = (_ROOT / 'scripts' / 'studio_public_fetch.py.sha256').resolve()

_CACHED_MODULE: types.ModuleType | None = None
_CACHED_DIGEST: str | None = None


class PublicFetchLoadError(RuntimeError):
    """Raised when studio_public_fetch.py is missing, symlinked, or fails SHA-256."""


def _read_regular_bytes(path: Path) -> bytes:
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError as exc:
        raise PublicFetchLoadError(f'受限获取模块或摘要文件不存在: {path.name}') from exc
    except OSError as exc:
        raise PublicFetchLoadError(f'无法安全打开受限获取模块: {path.name}') from exc
    with os.fdopen(fd, 'rb') as handle:
        st = os.fstat(handle.fileno())
        if not stat.S_ISREG(st.st_mode):
            raise PublicFetchLoadError(f'受限获取模块必须是普通文件: {path.name}')
        return handle.read()


def load_studio_public_fetch(*, force_reload: bool = False) -> types.ModuleType:
    """Read studio_public_fetch.py once, verify SHA-256 against .sha256, and exec in-memory."""
    global _CACHED_MODULE, _CACHED_DIGEST
    if not force_reload and _CACHED_MODULE is not None and _CACHED_DIGEST is not None:
        return _CACHED_MODULE

    if APPROVED_FETCH_PATH.is_symlink() or APPROVED_SHA_PATH.is_symlink():
        raise PublicFetchLoadError('受限获取模块及其摘要禁止使用符号链接')

    expected_raw = _read_regular_bytes(APPROVED_SHA_PATH).decode('utf-8', errors='strict').strip()
    if not re.fullmatch(r'[0-9a-f]{64}', expected_raw):
        raise PublicFetchLoadError('受限获取模块摘要格式无效')

    module_bytes = _read_regular_bytes(APPROVED_FETCH_PATH)
    actual_digest = hashlib.sha256(module_bytes).hexdigest()
    if actual_digest != expected_raw:
        raise PublicFetchLoadError('受限获取模块 SHA-256 校验不匹配，已阻断网络加载')

    module = types.ModuleType('studio_public_fetch')
    module.__file__ = str(APPROVED_FETCH_PATH)
    module.__package__ = ''
    code = compile(module_bytes.decode('utf-8'), str(APPROVED_FETCH_PATH), 'exec')
    sys.modules['studio_public_fetch'] = module
    try:
        exec(code, module.__dict__)
    except BaseException:
        sys.modules.pop('studio_public_fetch', None)
        raise
    _CACHED_MODULE = module
    _CACHED_DIGEST = actual_digest
    return module
