#!/usr/bin/env python3
"""Incremental sidecar backfill, batch rollback, and CAS catalog restore (D3-compliant)."""
from __future__ import annotations

import argparse
import copy
import json
import os
import tempfile
from datetime import datetime, timezone
from pathlib import Path

import studio_original_pending as original_pending
from library_write_guard import (
    CatalogBaseline,
    CatalogWriteGuardError,
    decode_catalog_bytes,
    verify_catalog_transition,
)
from studio_publish_icloud import (
    AUDIO_NAME,
    LIBRARY_SCHEMA,
    _JOB_ID,
    _record_identity,
    _revision_files,
    atomic_write_json,
    decode_library_index,
    probe_duration_sec,
)
from studio_recovery import _sync_dir
from studio_sidecars import (
    EXTRACT_FILES,
    INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR,
    POINT_LISTEN_FILE,
    POINT_LISTEN_MISSING_TRANSCRIPT_LINES_ERROR,
    SIDECAR_FILES,
    TRANSCRIPT_FILE,
    SidecarError,
    _HEX64,
    _is_finite_number,
    classify_sidecar_transcript_alignment,
    decode_json_strict,
    extract_packet_downgrades_showable_deep,
    point_listen_thins_published,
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
    normalize_transcript_hash,
    validate_extract_packet,
    validate_point_listen,
    validate_transcript_zh,
    materialize_transcript_zh_from_document,
)


class BackfillError(ValueError):
    """Raised when an incremental backfill, rollback, or restore check fails."""


def _canonical_result_digest(payload_without_tx: dict) -> str:
    return original_pending.digest(
        json.dumps(
            payload_without_tx,
            sort_keys=True,
            separators=(',', ':'),
            ensure_ascii=False,
            allow_nan=False,
        ).encode('utf-8')
    )


def _copy_old_object_files(old_dir: Path, stage: Path, expected_files: dict[str, str]) -> None:
    if not old_dir.is_dir() or old_dir.is_symlink():
        raise BackfillError(f'旧对象目录无效：{old_dir}')
    for name, expected_sha in expected_files.items():
        src = old_dir / name
        raw = original_pending.read_bytes(src)
        if original_pending.digest(raw) != expected_sha:
            raise BackfillError(f'旧对象文件哈希不匹配：{old_dir.name}/{name}')
        original_pending.write_bytes(stage / name, raw)


def filter_batch1_extract_files(episode_dir: Path, *, episode_id: str) -> dict[str, bytes]:
    """Independently validate extract.json and extract.live.json; keep only deep-ready packets."""
    accepted: dict[str, bytes] = {}
    for name in EXTRACT_FILES:
        path = episode_dir / name
        if not (path.exists() or path.is_symlink()):
            continue
        try:
            raw = original_pending.read_bytes(path)
            info = validate_extract_packet(raw, episode_id=episode_id)
        except (OSError, original_pending.IntakeError, SidecarError):
            continue
        if info['is_deep_ready']:
            accepted[name] = raw
    return accepted


def materialize_batch2_transcript(
    package_dir: Path, *, audio_sha256: str, duration_sec: float | None
) -> tuple[bytes, dict]:
    """Materialize transcript_zh.json from published document.json and optional render-identity.json."""
    doc_raw = original_pending.read_bytes(package_dir / 'document.json')
    document = decode_json_strict(doc_raw)
    id_path = package_dir / 'render-identity.json'
    render_identity: dict | None = None
    if id_path.exists() or id_path.is_symlink():
        id_raw = original_pending.read_bytes(id_path)
        render_identity = decode_json_strict(id_raw)
    return materialize_transcript_zh_from_document(
        document,
        render_identity,
        audio_sha256=audio_sha256,
        duration_sec=duration_sec,
        strict_all_non_ad=True,
    )


def verify_evidence_transcript(
    transcript_path: Path,
    *,
    playing_audio_sha: str,
    extract_packet: dict | None = None,
    snapshot_manifest_path: Path | None = None,
    snapshot_catalog_path: Path | None = None,
    snapshot_audio_path: Path | None = None,
    episode_id: str | None = None,
) -> dict:
    """Verify an off-library evidence transcript_zh.json (Batch 3 rules)."""
    raw_tr = original_pending.read_bytes(transcript_path)
    summary = validate_transcript_zh(raw_tr)
    data = summary['data']
    tr_sha = original_pending.digest(raw_tr)
    proof_path: str | None = None

    # Condition (a) Path 1: transcript_zh.json itself carries matching audio_sha256.
    if summary['audio_sha256'] == playing_audio_sha:
        proof_path = 'path1_audio_sha256'

    # Condition (a) Path 2: snapshot audio or snapshot catalog+manifest matches playing_audio_sha.
    if proof_path is None and snapshot_audio_path is not None and snapshot_audio_path.is_file():
        if original_pending.file_digest(snapshot_audio_path) == playing_audio_sha:
            proof_path = 'path2_snapshot_audio'

    if (
        proof_path is None
        and snapshot_manifest_path is not None
        and snapshot_catalog_path is not None
        and episode_id is not None
    ):
        manifest = decode_json_strict(original_pending.read_bytes(snapshot_manifest_path))
        catalog_bytes = original_pending.read_bytes(snapshot_catalog_path)
        catalog_sha = original_pending.digest(catalog_bytes)
        raw_files = manifest.get('files')
        cat_entry = None
        tr_entry = None
        tr_rel = f'episodes/{episode_id}/transcript_zh.json'
        if isinstance(raw_files, list):
            for entry in raw_files:
                if not isinstance(entry, dict) or entry.get('root') != 'library':
                    continue
                if entry.get('rel') == 'library.json':
                    cat_entry = entry
                elif entry.get('rel') == tr_rel:
                    tr_entry = entry
        elif isinstance(raw_files, dict):
            cat_entry = raw_files.get('library.json')
            tr_entry = raw_files.get(tr_rel)
        if (
            isinstance(cat_entry, dict)
            and cat_entry.get('sha256') == catalog_sha
            and isinstance(tr_entry, dict)
            and tr_entry.get('sha256') == tr_sha
        ):
            _, snap_by_id = decode_library_index(catalog_bytes.decode('utf-8'))
            snap_row = snap_by_id.get(episode_id) or {}
            snap_rev = snap_row.get('media_revision') if isinstance(snap_row.get('media_revision'), dict) else {}
            snap_files = snap_rev.get('files') if isinstance(snap_rev.get('files'), dict) else {}
            if snap_files.get(AUDIO_NAME) == playing_audio_sha:
                proof_path = 'path2_snapshot_manifest'

    # Condition (a) Path 3 & Condition (b): matching ready extract.transcript_hash.
    tr_norm = normalize_transcript_hash(summary['transcript_hash'])
    if extract_packet is not None:
        ext_norm = normalize_transcript_hash(extract_packet.get('transcript_hash'))
        if ext_norm is None or tr_norm != ext_norm:
            raise BackfillError('evidence 译稿指纹与现网 extract.transcript_hash 不一致（条件 b 失败）')
        if proof_path is None:
            proof_path = 'path3_extract_hash'

    if proof_path is None:
        raise BackfillError('evidence 译稿无法证明与当前在播 output.mp3 同成片（条件 a 失败）')

    is_output_axis = data.get('timeline') == 'output.mp3.seconds' and summary['audio_sha256'] == playing_audio_sha
    return {
        'raw_bytes': raw_tr,
        'proof_path': proof_path,
        'transcript_hash': tr_norm,
        'is_output_axis': is_output_axis,
        'line_count': summary['line_count'],
    }


def apply_incremental_backfill(
    library: Path,
    *,
    expected_catalog_sha256: str,
    target_sidecars: dict[str, dict[str, bytes]],
    tx_id: str | None = None,
    request_digest: str | None = None,
) -> dict:
    """Incrementally bind validated sidecars into new objects/<new_sha>/ rows (D3)."""
    if original_pending.EPISODE_ID in target_sidecars:
        raise BackfillError('禁止对 pending_review 原音待核条目执行补绑')
    listing = library / 'library.json'
    with original_pending.library_lock(library):
        before = original_pending.read_bytes(listing)
        before_sha = original_pending.digest(before)
        if before_sha != expected_catalog_sha256:
            raise BackfillError('library.json 基线 SHA-256 不匹配，拒绝写入')
        prior, prior_by_id = decode_library_index(before.decode('utf-8'))
        prior_episodes = prior.get('episodes') or []
        prior_ids = [_record_identity(row) for row in prior_episodes]

        updated_rows: dict[str, dict] = {}
        skipped_ids: list[str] = []
        for ep_id, sidecar_map in target_sidecars.items():
            if ep_id not in prior_by_id:
                raise BackfillError(f'目标节目不在目录中：{ep_id}')
            old_row = prior_by_id[ep_id]
            old_rev = old_row.get('media_revision')
            if not isinstance(old_rev, dict):
                raise BackfillError(f'目标节目缺少 media_revision：{ep_id}')
            old_sha = old_rev.get('sha256')
            old_path = old_rev.get('path')
            old_files = old_rev.get('files')
            if not isinstance(old_sha, str) or old_path != f'objects/{old_sha}' or not isinstance(old_files, dict):
                raise BackfillError(f'目标节目修订指针无效：{ep_id}')

            old_dir = library / 'objects' / old_sha
            with tempfile.TemporaryDirectory(prefix=f'.backfill-{ep_id}-', dir=library) as tmp:
                stage = Path(tmp)
                _copy_old_object_files(old_dir, stage, old_files)
                kept_published_extracts: set[str] = set()
                recheck_stale_requests: set[str] = set()
                pending_point_listen_raw: bytes | None = None
                for fname, raw_bytes in sidecar_map.items():
                    if fname not in SIDECAR_FILES:
                        raise BackfillError(f'不允许回填非侧车文件：{fname}')
                    # 第二十五关：点段写入推迟到导读落盘之后，才能按合格条数与库里比较。
                    if fname == POINT_LISTEN_FILE:
                        pending_point_listen_raw = raw_bytes
                        continue
                    target_path = stage / fname
                    if fname in EXTRACT_FILES and target_path.is_file() and not target_path.is_symlink():
                        # 第二十二–二十四 / 二十七 / 三十关：补绑非可展示、预标 stale、观点更薄或正文更短的导读，不得顶替库里可展示深度。
                        try:
                            existing_info = validate_extract_packet(
                                original_pending.read_bytes(target_path), episode_id=ep_id,
                            )
                            incoming_info = validate_extract_packet(raw_bytes, episode_id=ep_id)
                        except SidecarError:
                            existing_info = incoming_info = None
                        if existing_info is not None and extract_packet_downgrades_showable_deep(
                            existing_info['packet'], incoming_info['packet'],
                        ):
                            kept_published_extracts.add(fname)
                            # Keep the published body. If this exact packet was flagged stale,
                            # recheck it against the staged transcript even when only the
                            # extract was supplied. A matching ready packet stays ready.
                            if (incoming_info['packet'].get('status') == 'stale'
                                    and incoming_info['packet_id'] == existing_info['packet_id']):
                                recheck_stale_requests.add(fname)
                            continue
                    if target_path.exists() or target_path.is_symlink():
                        target_path.unlink()
                    original_pending.write_bytes(target_path, raw_bytes)

                if pending_point_listen_raw is not None:
                    pl_target = stage / POINT_LISTEN_FILE
                    keep_published_pl = False
                    if pl_target.is_file() and not pl_target.is_symlink():
                        stage_packets: list[dict] = []
                        for ext_name in EXTRACT_FILES:
                            ext_path = stage / ext_name
                            if not ext_path.is_file() or ext_path.is_symlink():
                                continue
                            try:
                                stage_packets.append(
                                    validate_extract_packet(
                                        original_pending.read_bytes(ext_path), episode_id=ep_id,
                                    )['packet']
                                )
                            except SidecarError:
                                continue
                        try:
                            published_pl_obj = decode_json_strict(
                                original_pending.read_bytes(pl_target),
                            )
                            incoming_pl_obj = decode_json_strict(pending_point_listen_raw)
                        except SidecarError:
                            published_pl_obj = incoming_pl_obj = None
                        pl_dur = old_row.get('duration_sec')
                        if pl_dur is None and (stage / AUDIO_NAME).is_file():
                            pl_dur = probe_duration_sec(stage / AUDIO_NAME)
                        keep_published_pl = (
                            isinstance(published_pl_obj, dict)
                            and isinstance(incoming_pl_obj, dict)
                            and point_listen_drops_published_rows(published_pl_obj, incoming_pl_obj)
                        ) or (
                            isinstance(published_pl_obj, dict)
                            and isinstance(incoming_pl_obj, dict)
                            and point_listen_thins_published(
                                published_pl_obj,
                                incoming_pl_obj,
                                episode_id=ep_id,
                                extract_packets=stage_packets,
                                duration_sec=pl_dur,
                            )
                        ) or (
                            # 第四十四关：补绑点段会被 App 严格 Codable 解码失败（index_include 非布尔等），
                            # 而库里点段 App 能读 → 保留库里点段。
                            isinstance(published_pl_obj, dict)
                            and isinstance(incoming_pl_obj, dict)
                            and point_listen_incoming_undecodable_by_app(published_pl_obj, incoming_pl_obj)
                        )
                    restored_pl = None
                    if not keep_published_pl and pl_target.is_file() and not pl_target.is_symlink():
                        try:
                            # 第三十五关：补绑点段可见 viewpoint_text 整份纯英文、库里点段含中文 → 留住库里中文点段文案。
                            restored_pl = restore_published_point_listen_chinese(
                                pending_point_listen_raw, original_pending.read_bytes(pl_target),
                            )
                        except OSError:
                            restored_pl = None
                    skip_english_pl = False
                    if (
                        not keep_published_pl
                        and restored_pl is None
                        and not (pl_target.is_file() and not pl_target.is_symlink())
                    ):
                        # 第三十九关：库里无点段，补绑点段整份无中文，库里 extract 仍有中文正文 → 不写入。
                        try:
                            incoming_pl_for_skip = decode_json_strict(pending_point_listen_raw)
                        except SidecarError:
                            incoming_pl_for_skip = None
                        published_extracts_for_skip: list[dict] = []
                        for ext_name in EXTRACT_FILES:
                            # 查库里旧对象正文（stage 可能已被本轮英文化，不能拿来当「仍有中文」依据）。
                            ext_path = old_dir / ext_name
                            if not (ext_path.is_file() and not ext_path.is_symlink()):
                                continue
                            try:
                                published_extracts_for_skip.append(
                                    validate_extract_packet(
                                        original_pending.read_bytes(ext_path), episode_id=ep_id,
                                    )['packet']
                                )
                            except (SidecarError, OSError):
                                continue
                        skip_english_pl = should_skip_english_point_listen_when_absent(
                            incoming_pl_for_skip if isinstance(incoming_pl_for_skip, dict) else None,
                            published_pl_present=False,
                            published_extract_packets=published_extracts_for_skip,
                        )
                        # 第四十七关：库里无点段，补绑点段 App 读不出 → 跳过写入，避免侧车中毒。
                        skip_undecodable_pl = should_skip_undecodable_point_listen_when_absent(
                            incoming_pl_for_skip if isinstance(incoming_pl_for_skip, dict) else None,
                            published_pl_present=False,
                        )
                        skip_english_pl = skip_english_pl or skip_undecodable_pl
                    if not keep_published_pl:
                        if skip_english_pl:
                            # 第三十九 / 四十七关：保持无点段（或留给后续再发布自动生成可读点段）。
                            if pl_target.exists() or pl_target.is_symlink():
                                pl_target.unlink()
                        else:
                            if pl_target.exists() or pl_target.is_symlink():
                                pl_target.unlink()
                            original_pending.write_bytes(
                                pl_target, restored_pl if restored_pl is not None else pending_point_listen_raw,
                            )
                    elif keep_published_pl and pl_target.is_file() and not pl_target.is_symlink():
                        # 第四十二关：保留的库里点段若绑定旧导读编号，而本轮补绑点段已绑到新编号的 ready 导读
                        # → 只把库里点段的 packet_id 改成补绑点段的编号。
                        stage_packets_for_rebind: list[dict] = []
                        for ext_name in EXTRACT_FILES:
                            ext_path = stage / ext_name
                            if not ext_path.is_file() or ext_path.is_symlink():
                                continue
                            try:
                                stage_packets_for_rebind.append(
                                    validate_extract_packet(
                                        original_pending.read_bytes(ext_path), episode_id=ep_id,
                                    )['packet']
                                )
                            except SidecarError:
                                continue
                        kept_tr_hash = None
                        if (stage / TRANSCRIPT_FILE).is_file():
                            try:
                                kept_tr_hash = validate_transcript_zh(
                                    original_pending.read_bytes(stage / TRANSCRIPT_FILE),
                                ).get('transcript_hash')
                            except (SidecarError, OverflowError):
                                kept_tr_hash = None
                        try:
                            kept_pl_obj = decode_json_strict(original_pending.read_bytes(pl_target))
                        except SidecarError:
                            kept_pl_obj = None
                        try:
                            incoming_pl_for_rebind = decode_json_strict(pending_point_listen_raw)
                        except SidecarError:
                            incoming_pl_for_rebind = None
                        rebound_kept = _rebind_kept_point_listen_to_incoming(
                            kept_pl_obj, incoming_pl_for_rebind, stage_packets_for_rebind, kept_tr_hash,
                        )
                        if rebound_kept is not None:
                            pl_target.unlink()
                            original_pending.write_bytes(
                                pl_target,
                                (json.dumps(rebound_kept, ensure_ascii=False, indent=2) + '\n').encode('utf-8'),
                            )

                audio_sha = original_pending.file_digest(stage / AUDIO_NAME)
                if audio_sha != old_files.get(AUDIO_NAME):
                    raise BackfillError(f'补绑过程音频 SHA 发生变化：{ep_id}')

                # Validate staged sidecars and enforce transcript-hash honesty before committing.
                wrote_transcript = TRANSCRIPT_FILE in sidecar_map
                tr_summary: dict | None = None
                if (stage / TRANSCRIPT_FILE).exists():
                    tr_summary = validate_transcript_zh(
                        original_pending.read_bytes(stage / TRANSCRIPT_FILE),
                        expected_audio_sha256=audio_sha,
                    )
                staged_transcript_hash = (
                    normalize_transcript_hash(tr_summary.get('transcript_hash'))
                    if isinstance(tr_summary, dict)
                    else None
                )
                # 第三十三关：补绑的译稿显示行完全没有中文、而库里译稿含中文 → 保留库里那份译稿字节。
                # 补绑不改音频（上方已核对音频 SHA），所以库里译稿仍绑定当前成片。
                if wrote_transcript and isinstance(tr_summary, dict):
                    old_tr_path = old_dir / TRANSCRIPT_FILE
                    if old_tr_path.is_file() and not old_tr_path.is_symlink():
                        try:
                            old_tr_raw = original_pending.read_bytes(old_tr_path)
                            old_tr_summary = validate_transcript_zh(old_tr_raw)
                        except (SidecarError, OSError, OverflowError):
                            old_tr_raw = old_tr_summary = None
                        if old_tr_raw is not None and (
                            transcript_loses_published_chinese(old_tr_summary, tr_summary)
                            # 第四十一关：补绑译稿显示行全部来自库里已有显示行，却少了库里某条显示行 → 保留库里译稿。
                            or transcript_drops_published_lines(old_tr_summary, tr_summary)
                            # 第四十四关：补绑译稿会被 App 严格 Codable 解码失败（顶层 text 非字符串等），
                            # 库里译稿 App 能读 → 保留库里译稿字节。
                            or transcript_incoming_undecodable_by_app(old_tr_summary, tr_summary)
                        ):
                            (stage / TRANSCRIPT_FILE).unlink(missing_ok=True)
                            original_pending.write_bytes(stage / TRANSCRIPT_FILE, old_tr_raw)
                            tr_summary = old_tr_summary
                            staged_transcript_hash = normalize_transcript_hash(tr_summary.get('transcript_hash'))

                from studio_extract import preserve_extract_on_republish

                extract_infos: list[dict] = []
                extract_packets: list[dict] = []
                for ext_name in EXTRACT_FILES:
                    if not (stage / ext_name).exists():
                        continue
                    ext_info = validate_extract_packet(
                        original_pending.read_bytes(stage / ext_name),
                        episode_id=ep_id,
                    )
                    if staged_transcript_hash is not None:
                        inherited = ext_name not in sidecar_map or ext_name in kept_published_extracts
                        if ext_name in recheck_stale_requests or (wrote_transcript and inherited):
                            preserve_extract_on_republish(
                                stage,
                                new_transcript_hash=staged_transcript_hash,
                                audio_changed=False,
                                filename=ext_name,
                                mark_missing_hash_stale=True,
                            )
                            ext_info = validate_extract_packet(
                                original_pending.read_bytes(stage / ext_name),
                                episode_id=ep_id,
                            )
                        elif (
                            ext_name in sidecar_map
                            and ext_name not in kept_published_extracts
                            and ext_info['is_deep_ready']
                            and ext_info['normalized_transcript_hash'] != staged_transcript_hash
                        ):
                            raise BackfillError(INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR)
                    extract_infos.append(ext_info)
                    extract_packets.append(ext_info['packet'])

                # Strip inherited point-listen.json unless it matches an aligned ready deep packet.
                if (
                    staged_transcript_hash is not None
                    and POINT_LISTEN_FILE not in sidecar_map
                    and (stage / POINT_LISTEN_FILE).exists()
                ):
                    inherited_pl_valid = False
                    try:
                        inherited_pl_obj = decode_json_strict(
                            original_pending.read_bytes(stage / POINT_LISTEN_FILE)
                        )
                    except SidecarError:
                        inherited_pl_obj = None
                    if isinstance(inherited_pl_obj, dict):
                        pl_pid = inherited_pl_obj.get('packet_id')
                        pl_hash = normalize_transcript_hash(inherited_pl_obj.get('transcript_hash'))
                        inherited_pl_valid = (
                            isinstance(pl_pid, str)
                            and bool(pl_pid.strip())
                            and pl_hash == staged_transcript_hash
                            and any(
                                info['is_deep_ready']
                                and info['packet_id'] == pl_pid
                                and info['normalized_transcript_hash'] == staged_transcript_hash
                                for info in extract_infos
                            )
                        )
                    if not inherited_pl_valid:
                        # 第三十七关：换导读编号且未带点段 → 改绑到新 ready deep，而不是剥掉。
                        rebound = None
                        if isinstance(inherited_pl_obj, dict) and staged_transcript_hash:
                            ready_packets = [
                                info['packet']
                                for info in extract_infos
                                if info.get('is_deep_ready')
                            ]
                            rebound = rebind_point_listen_to_ready_deep(
                                inherited_pl_obj,
                                ready_deep_packets=ready_packets,
                                staged_transcript_hash=staged_transcript_hash,
                            )
                        if rebound is not None:
                            (stage / POINT_LISTEN_FILE).unlink(missing_ok=True)
                            original_pending.write_bytes(
                                stage / POINT_LISTEN_FILE,
                                (json.dumps(rebound, ensure_ascii=False, indent=2) + '\n').encode('utf-8'),
                            )
                        else:
                            (stage / POINT_LISTEN_FILE).unlink(missing_ok=True)

                pl_info: dict | None = None
                if (stage / POINT_LISTEN_FILE).exists():
                    if tr_summary is None:
                        raise BackfillError(POINT_LISTEN_MISSING_TRANSCRIPT_LINES_ERROR)
                    dur = old_row.get('duration_sec')
                    if dur is None:
                        dur = probe_duration_sec(stage / AUDIO_NAME)
                    pl_raw = original_pending.read_bytes(stage / POINT_LISTEN_FILE)
                    if staged_transcript_hash is not None and POINT_LISTEN_FILE in sidecar_map:
                        pl_obj = decode_json_strict(pl_raw)
                        if not _is_finite_number(dur) or float(dur) <= 0:
                            raise SidecarError('成片时长未核实，拒绝校验或入包精选')
                        if not _HEX64.fullmatch(audio_sha):
                            raise SidecarError('成片 audio_sha256 格式无效')
                        if pl_obj.get('work_id') != ep_id:
                            raise SidecarError('精选索引 work_id 与节目编号不匹配')
                        if pl_obj.get('timeline') != 'output.mp3.seconds':
                            raise SidecarError('精选索引 timeline 必须是 output.mp3.seconds')
                        if pl_obj.get('audio_sha256') != audio_sha:
                            raise SidecarError('精选索引 audio_sha256 与当前成片不匹配')
                        pre_align = classify_sidecar_transcript_alignment(
                            staged_transcript_hash,
                            extract_packets,
                            pl_obj,
                            require_point_listen=True,
                        )
                        if pre_align['state'] != 'aligned':
                            raise BackfillError(INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR)
                    pl_info = validate_point_listen(
                        pl_raw,
                        episode_id=ep_id,
                        audio_sha256=audio_sha,
                        duration_sec=dur,
                        extract_packets=extract_packets,
                        transcript_summary=tr_summary,
                    )

                if staged_transcript_hash is not None:
                    if pl_info is not None:
                        alignment = classify_sidecar_transcript_alignment(
                            staged_transcript_hash,
                            extract_packets,
                            pl_info['index'],
                            require_point_listen=True,
                        )
                        if alignment['state'] != 'aligned':
                            raise BackfillError(INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR)
                    elif any(
                        info['is_deep_ready']
                        and info['normalized_transcript_hash'] != staged_transcript_hash
                        for info in extract_infos
                    ):
                        raise BackfillError(INCREMENTAL_EXTRACT_HASH_MISMATCH_ERROR)

                # 第三十四关：补绑带来的导读丢掉库里的一句话导读（summary_line 缺失 / 空白），
                # 或库里中文 summary_line 被纯英文顶掉 → 只把库里的 summary_line 补回，其余字段照写。
                # 补绑不改音频（上方已核对音频 SHA）。
                for ext_name in EXTRACT_FILES:
                    staged_ext = stage / ext_name
                    old_ext = old_dir / ext_name
                    if not (staged_ext.is_file() and not staged_ext.is_symlink()):
                        continue
                    if not (old_ext.is_file() and not old_ext.is_symlink()):
                        continue
                    try:
                        restored = restore_published_summary_line(
                            original_pending.read_bytes(staged_ext),
                            original_pending.read_bytes(old_ext),
                        )
                    except OSError:
                        restored = None
                    if restored is not None:
                        staged_ext.unlink(missing_ok=True)
                        original_pending.write_bytes(staged_ext, restored)

                # 第四十关：无中文点段主路径时，补绑不得把 extract 正文整份换成纯英文。
                # 第四十五关：stage 上的 point-listen（库里原有或本轮补绑带来）含中文但 App 严格 Codable
                # 读不出时，App 导读页退回读 extract → 不算中文点段主路径，仍恢复库里中文导读正文。
                published_pl_for_body = None
                old_pl_path = old_dir / POINT_LISTEN_FILE
                # 以「写入后 stage 上的点段」为准：若本轮补绑写入了中文点段，则已有主路径，不触发。
                stage_pl_path = stage / POINT_LISTEN_FILE
                pl_path_for_body = (
                    stage_pl_path
                    if stage_pl_path.is_file() and not stage_pl_path.is_symlink()
                    else old_pl_path
                )
                if pl_path_for_body.is_file() and not pl_path_for_body.is_symlink():
                    try:
                        published_pl_for_body = decode_json_strict(
                            original_pending.read_bytes(pl_path_for_body),
                        )
                    except (SidecarError, OSError):
                        published_pl_for_body = None
                if not _point_listen_is_app_readable_chinese_main_path(
                    published_pl_for_body if isinstance(published_pl_for_body, dict) else None,
                ):
                    for ext_name in EXTRACT_FILES:
                        staged_ext = stage / ext_name
                        old_ext = old_dir / ext_name
                        if not (staged_ext.is_file() and not staged_ext.is_symlink()):
                            continue
                        if not (old_ext.is_file() and not old_ext.is_symlink()):
                            continue
                        try:
                            restored_body = restore_published_extract_body_chinese(
                                original_pending.read_bytes(staged_ext),
                                original_pending.read_bytes(old_ext),
                            )
                        except OSError:
                            restored_body = None
                        if restored_body is not None:
                            staged_ext.unlink(missing_ok=True)
                            original_pending.write_bytes(staged_ext, restored_body)

                new_files = _revision_files(stage)
                new_sha = original_pending.digest(original_pending.json_bytes(new_files))
                if new_sha == old_sha:
                    skipped_ids.append(ep_id)
                    continue

                objects_dir = library / 'objects'
                objects_dir.mkdir(parents=True, exist_ok=True)
                final = objects_dir / new_sha
                if final.is_symlink() or (final.exists() and (not final.is_dir() or _revision_files(final) != new_files)):
                    raise BackfillError(f'目标对象目录冲突：{new_sha}')
                if not final.exists():
                    for name in new_files:
                        with original_pending.open_regular(stage / name) as asset:
                            os.fsync(asset.fileno())
                    _sync_dir(stage)
                    stage.rename(final)
                _sync_dir(objects_dir)

                new_row = copy.deepcopy(old_row)
                new_row['media_revision'] = {
                    'sha256': new_sha,
                    'path': f'objects/{new_sha}',
                    'previous_path': old_path,
                    'resume_policy': 'reset_unmapped',
                    'files': new_files,
                }
                updated_rows[ep_id] = new_row

        if not updated_rows:
            return {
                'changed': False,
                'skipped_ids': skipped_ids,
                'catalog_sha256': before_sha,
                'generation': prior.get('generation'),
            }

        new_episodes = []
        for row in prior_episodes:
            ident = _record_identity(row)
            if ident in updated_rows:
                new_episodes.append(updated_rows[ident])
            else:
                new_episodes.append(copy.deepcopy(row))

        prior_gen = prior['generation'] if type(prior.get('generation')) is int else 0
        new_gen = prior_gen + 1
        payload = {
            **prior,
            'schema': LIBRARY_SCHEMA,
            'generation': new_gen,
            'parent': before_sha,
            'updated_at': datetime.now(timezone.utc).isoformat(timespec='seconds'),
            'episodes': new_episodes,
        }
        if tx_id and request_digest:
            body_for_digest = {k: v for k, v in payload.items() if k != 'transactions'}
            txs = dict(prior.get('transactions') or {}) if isinstance(prior.get('transactions'), dict) else {}
            txs[tx_id] = {
                'request_digest': request_digest,
                'generation': new_gen,
                'result_digest': _canonical_result_digest(body_for_digest),
            }
            payload['transactions'] = txs

        if original_pending.read_bytes(listing) != before:
            raise BackfillError('提交前目录已改变，中止写入')
        atomic_write_json(listing, payload)
        _sync_dir(library)

        after_bytes = original_pending.read_bytes(listing)
        after_prior, _ = decode_library_index(after_bytes.decode('utf-8'))
        after_ids = [_record_identity(r) for r in (after_prior.get('episodes') or [])]
        if after_ids != prior_ids:
            raise BackfillError('回读校验失败：目录行顺序发生改变')
        return {
            'changed': True,
            'updated_ids': list(updated_rows),
            'skipped_ids': skipped_ids,
            'catalog_sha256': original_pending.digest(after_bytes),
            'generation': new_gen,
            'parent': before_sha,
        }


def rollback_batch(
    library: Path,
    *,
    expected_live_sha256: str,
    old_revisions: dict[str, dict],
    tx_id: str | None = None,
    request_digest: str | None = None,
) -> dict:
    """Logically roll back target rows' media_revision while keeping generation monotonic."""
    listing = library / 'library.json'
    with original_pending.library_lock(library):
        before = original_pending.read_bytes(listing)
        before_sha = original_pending.digest(before)
        if before_sha != expected_live_sha256:
            raise BackfillError('回滚前 library.json 基线 SHA-256 不匹配')
        prior, prior_by_id = decode_library_index(before.decode('utf-8'))
        prior_episodes = prior.get('episodes') or []
        for ep_id in old_revisions:
            if ep_id not in prior_by_id:
                raise BackfillError(f'回滚目标不在目录中：{ep_id}')

        new_episodes = []
        for row in prior_episodes:
            ident = _record_identity(row)
            copied = copy.deepcopy(row)
            if ident in old_revisions:
                copied['media_revision'] = copy.deepcopy(old_revisions[ident])
            new_episodes.append(copied)

        prior_gen = prior['generation'] if type(prior.get('generation')) is int else 0
        new_gen = prior_gen + 1
        payload = {
            **prior,
            'schema': LIBRARY_SCHEMA,
            'generation': new_gen,
            'parent': before_sha,
            'updated_at': datetime.now(timezone.utc).isoformat(timespec='seconds'),
            'episodes': new_episodes,
        }
        if tx_id and request_digest:
            body_for_digest = {k: v for k, v in payload.items() if k != 'transactions'}
            txs = dict(prior.get('transactions') or {}) if isinstance(prior.get('transactions'), dict) else {}
            txs[tx_id] = {
                'request_digest': request_digest,
                'generation': new_gen,
                'result_digest': _canonical_result_digest(body_for_digest),
            }
            payload['transactions'] = txs

        if original_pending.read_bytes(listing) != before:
            raise BackfillError('回滚提交前目录已改变，中止写入')
        atomic_write_json(listing, payload)
        _sync_dir(library)
        after_bytes = original_pending.read_bytes(listing)
        return {
            'catalog_sha256': original_pending.digest(after_bytes),
            'generation': new_gen,
            'parent': before_sha,
        }


def _assert_restore_catalog_transition(live_bytes: bytes, candidate_bytes: bytes) -> None:
    """Fail closed: refuse shrink / v2→flat / generation regress before any restore overwrite."""
    try:
        prior, by_id = decode_catalog_bytes(live_bytes, id_pattern=_JOB_ID)
    except CatalogWriteGuardError as error:
        raise BackfillError(f'应急恢复：无法解析活库清单（{error}）') from None
    baseline = CatalogBaseline(
        old_index=live_bytes,
        prior=prior,
        old_ids=frozenset(by_id),
        verified_empty=False,
    )
    try:
        verify_catalog_transition(baseline, candidate_bytes, id_pattern=_JOB_ID)
    except CatalogWriteGuardError as error:
        raise BackfillError(f'应急恢复拒绝覆盖：{error}') from None


def restore_catalog_from_orig(
    library: Path,
    *,
    orig_path: Path,
    expected_live_sha256: str,
    expected_orig_sha256: str,
) -> dict:
    """Emergency in-lock single-file CAS restore of library.json without touching episodes/objects/inbox."""
    listing = library / 'library.json'
    with original_pending.library_lock(library):
        live_before = original_pending.read_bytes(listing)
        if original_pending.digest(live_before) != expected_live_sha256:
            raise BackfillError('应急恢复前活库 SHA-256 不匹配，中止覆盖')
        orig_bytes = original_pending.read_bytes(orig_path)
        orig_sha = original_pending.digest(orig_bytes)
        if orig_sha != expected_orig_sha256:
            raise BackfillError('冻结副本 SHA-256 与基线不匹配')
        decode_library_index(orig_bytes.decode('utf-8'))
        _assert_restore_catalog_transition(live_before, orig_bytes)

        tmp = library / f'.library.json.restore.{os.getpid()}.tmp'
        try:
            with tmp.open('xb') as handle:
                handle.write(orig_bytes)
                handle.flush()
                os.fsync(handle.fileno())
            if original_pending.read_bytes(listing) != live_before:
                raise BackfillError('应急恢复提交前活库已改变，中止写入')
            os.replace(tmp, listing)
            _sync_dir(library)
        finally:
            tmp.unlink(missing_ok=True)

        after = original_pending.read_bytes(listing)
        if original_pending.digest(after) != expected_orig_sha256:
            raise BackfillError('应急恢复后回读 SHA-256 校验失败')
        return {'restored_sha256': expected_orig_sha256}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description='旧集增量补绑与应急单文件恢复工具')
    sub = parser.add_subparsers(dest='command', required=True)
    rc = sub.add_parser('restore-catalog', help='锁内单文件 CAS 恢复 library.json')
    rc.add_argument('--library', type=Path, required=True)
    rc.add_argument('--orig', type=Path, required=True)
    rc.add_argument('--expected-live-sha256', required=True)
    rc.add_argument('--expected-orig-sha256', required=True)
    args = parser.parse_args(argv)
    if args.command == 'restore-catalog':
        result = restore_catalog_from_orig(
            args.library,
            orig_path=args.orig,
            expected_live_sha256=args.expected_live_sha256,
            expected_orig_sha256=args.expected_orig_sha256,
        )
        print(json.dumps(result, ensure_ascii=False))
        return 0
    return 1


if __name__ == '__main__':
    raise SystemExit(main())
