#!/usr/bin/env python3
"""声间离线切点校对建议（默认可关）。

独立重写，不是 SubCast highlights.rs 的副本（两仓均为 AGPL-3.0，禁止整段搬迁）。
只读输入：某集已有的 point-listen + 中文译稿副本。
只写建议文件：现有切点 vs 建议切点、半句开切/收尾/重叠变化、未修干净条目。
绝不写回正式库、iCloud 库、手机或 published 包。

默认关闭：不加 --enable 只打印说明并以退出码 2 结束，不写任何文件。
「提问作尾」在 N-AF-02 无样本、未验证：默认关闭，须显式
--enable-unverified-question-tail 才会启用，输出里会标明未验证。
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

TOOL_ID = "shengjian-clip-suggest-offline"
SCHEMA_VERSION = "2026-11-30.1"
DEFAULT_OFF_EXIT = 2

# Official 声间 library. Reading a copy is fine; writing under this tree is forbidden.
OFFICIAL_LIBRARY_MARKERS = (
    "中文播客私人库",
    "Mobile Documents/com~apple~CloudDocs/中文播客私人库",
)

TERMINAL = re.compile(r"[。？！…」』\"”]\s*$|[.?!]\s*$")
QUESTION = re.compile(r"(?:\?|？|吗|呢)[\"”」』]?\s*$")
LEAD_ZH = re.compile(r"^(然后|所以|但是|但|而且|因为|那么|那个|就是|嗯|呃)")
LEAD_EN = re.compile(r"(?i)^(and|so|but|because|yeah|yes|um|uh|right|well|or|then|like)\b")

# Default-on knobs (sentence-edge snap + overlap clamp). Chosen for Chinese cues.
MAX_SHIFT_STEPS = 2
JOIN_GAP_SEC = 0.6
OVERLAP_DROP = 0.5  # flag / repair if overlap / shorter > this
MIN_KEEP_AFTER_CLAMP_SEC = 8.0
INSIDE_CUE_SEC = 0.35
CUE_EDGE_EPS = 0.05

# Unverified knobs. Used only with --enable-unverified-question-tail.
# N-AF-02 had 0 question-tail samples; do not treat these as validated.
MIN_KEEP_AFTER_TRIM_SEC = 15.0
MAX_QUESTION_TAIL_SEC = 15.0
MAX_QUESTION_TAIL_CHARS = 140

# N-AF-02 regression gates from the 2026-11-30 isolated trial (read-only copy).
REGRESSION_GATES = {
    "episode_id": "42786039aaf346a1bf851613199e260a",
    "viewpoints": 33,
    "before_half_open": 27,
    "after_half_open": 1,
    "before_half_close": 9,
    "after_half_close": 2,
    "overlap_pairs_before": 0,
    "overlap_pairs_after_snap_only": 3,
    "overlap_pairs_after_repair": 0,
    "listen_picks_ids": ["trunk-M01", "trunk-M02-A03", "trunk-M03-A06"],
    "listen_picks_ids_changed": False,
}

HERE = Path(__file__).resolve().parent
DEFAULT_FIXTURE_DIR = HERE / "fixtures" / "naf02"
DEFAULT_OUT_DIR = HERE / "out"


def cue_text(seg: dict) -> str:
    for key in ("zh", "text"):
        val = (seg.get(key) or "").strip()
        if val:
            return val
    return ""


def starts_like_continuation(text: str) -> bool:
    t = text.strip()
    if not t:
        return False
    ch = t[0]
    if ch.islower() or ch in ",;:，、；：":
        return True
    if LEAD_ZH.match(t) or LEAD_EN.match(t):
        return True
    return False


@dataclass
class Seg:
    i: int
    start: float
    end: float
    text: str


def load_segments(path: Path) -> list[Seg]:
    raw = json.loads(path.read_text())
    out: list[Seg] = []
    for i, s in enumerate(raw.get("segments") or []):
        start = s.get("t_start")
        end = s.get("t_end")
        text = cue_text(s)
        if start is None or end is None or not text:
            continue
        if not (isinstance(start, (int, float)) and isinstance(end, (int, float))):
            continue
        if end < start:
            continue
        out.append(Seg(i=i, start=float(start), end=float(end), text=text))
    out.sort(key=lambda x: (x.start, x.i))
    return out


def index_covering(segments: list[Seg], t: float, prefer: str) -> int:
    """prefer='start' → first cue that already covers t or starts at/after t.
    prefer='end' → last cue that already covers t or ends at/before t."""
    if not segments:
        return 0
    if prefer == "start":
        for i, s in enumerate(segments):
            if s.end > t or abs(s.start - t) <= CUE_EDGE_EPS:
                return i
        return len(segments) - 1
    chosen = 0
    for i, s in enumerate(segments):
        if s.start < t or abs(s.end - t) <= CUE_EDGE_EPS:
            chosen = i
        else:
            break
    return chosen


def diagnose_cut(segments: list[Seg], start: float, end: float) -> dict:
    si = index_covering(segments, start, "start")
    ei = index_covering(segments, end, "end")
    if ei < si:
        ei = si
    s, e = segments[si], segments[ei]
    mid_open = False
    reasons = []
    if start - s.start > INSIDE_CUE_SEC:
        mid_open = True
        reasons.append("start_inside_cue")
    if si > 0:
        prev = segments[si - 1]
        gap = s.start - prev.end
        if not TERMINAL.search(prev.text) and (gap < JOIN_GAP_SEC or starts_like_continuation(s.text)):
            mid_open = True
            reasons.append("continues_previous_unfinished")
    mid_close = False
    if not TERMINAL.search(e.text):
        mid_close = True
        reasons.append("end_without_sentence_punct")
        if ei + 1 < len(segments) and (segments[ei + 1].start - e.end) < JOIN_GAP_SEC:
            reasons.append("end_glued_to_next")
    ends_q = bool(QUESTION.search(e.text))
    if ends_q:
        reasons.append("ends_with_question")
    return {
        "start_idx": si,
        "end_idx": ei,
        "start_cue": s.text,
        "end_cue": e.text,
        "half_open": mid_open,
        "half_close": mid_close,
        "question_tail": ends_q,
        "reasons": reasons,
    }


def snap_bounds(
    segments: list[Seg],
    raw_start: float,
    raw_end: float,
    duration: float,
    trim_question_tail: bool = False,
) -> tuple[float, float, list[str]]:
    """Move start/end onto nearby cue edges so a clip does not open mid-thought
    or close mid-sentence. Does not invent new highlights.

    trim_question_tail is OFF by default. It was not validated on N-AF-02
    (0 samples). Only enable via --enable-unverified-question-tail.
    """
    actions: list[str] = []
    if not segments:
        return raw_start, raw_end, ["no_segments"]
    si = index_covering(segments, raw_start, "start")
    ei = index_covering(segments, raw_end, "end")
    if ei < si:
        ei = si

    if raw_start - segments[si].start > INSIDE_CUE_SEC:
        actions.append(f"pull_start_to_cue_{si}")

    for _ in range(MAX_SHIFT_STEPS):
        if si == 0:
            break
        prev, cur = segments[si - 1], segments[si]
        gap = cur.start - prev.end
        if not TERMINAL.search(prev.text) and (gap < JOIN_GAP_SEC or starts_like_continuation(cur.text)):
            si -= 1
            actions.append(f"extend_start_back_to_{si}")
        else:
            break

    last = len(segments) - 1
    for _ in range(MAX_SHIFT_STEPS):
        if ei >= last:
            break
        cur, nxt = segments[ei], segments[ei + 1]
        if not TERMINAL.search(cur.text) and (nxt.start - cur.end) < JOIN_GAP_SEC:
            ei += 1
            actions.append(f"extend_end_forward_to_{ei}")
        else:
            break

    # OPTIONAL / UNVERIFIED: short trailing question trim. Default off.
    if trim_question_tail:
        for _ in range(MAX_SHIFT_STEPS):
            if ei <= si:
                break
            tail = segments[ei]
            remain = segments[ei - 1].end - segments[si].start
            if (
                remain >= MIN_KEEP_AFTER_TRIM_SEC
                and (tail.end - tail.start) <= MAX_QUESTION_TAIL_SEC
                and len(tail.text) <= MAX_QUESTION_TAIL_CHARS
                and QUESTION.search(tail.text)
            ):
                ei -= 1
                actions.append(f"trim_question_tail_from_{ei + 1}")
                actions.append("UNVERIFIED_question_tail")
            else:
                break

    new_start = segments[si].start
    new_end = segments[ei].end
    if new_end > duration:
        new_end = duration
        actions.append("clamp_end_to_duration")
    if new_start < 0:
        new_start = 0.0
        actions.append("clamp_start_to_zero")
    return new_start, new_end, actions


def overlap_ratio(a0: float, a1: float, b0: float, b1: float) -> float:
    lo, hi = max(a0, b0), min(a1, b1)
    if hi <= lo:
        return 0.0
    shorter = min(a1 - a0, b1 - b0)
    return (hi - lo) / shorter if shorter > 0 else 0.0


def overlapping_pairs(clips: list[dict], key0: str = "t_start", key1: str = "t_end") -> list[dict]:
    pairs = []
    for i, a in enumerate(clips):
        for j, b in enumerate(clips):
            if j <= i:
                continue
            r = overlap_ratio(a[key0], a[key1], b[key0], b[key1])
            if r > OVERLAP_DROP:
                pairs.append(
                    {
                        "i": i,
                        "j": j,
                        "id_a": a.get("id"),
                        "id_b": b.get("id"),
                        "ratio": round(r, 3),
                    }
                )
    return pairs


def repair_overlaps(clips: list[dict]) -> tuple[list[dict], list[dict], list[dict]]:
    """Clamp a later-starting clip's start to the earlier clip's end.

    Independent overlap repair. Does not drop clips. If a clamp would leave
    too little of the later clip, the pair is left unfixed and recorded.
    """
    out = [dict(c) for c in clips]
    for c in out:
        c.setdefault("repair", [])
    log: list[dict] = []
    unfixed: list[dict] = []
    # Iterate until stable; N-AF-02 resolved in one pass (3 disjoint pairs).
    for _ in range(len(out) + 2):
        pairs = overlapping_pairs(out)
        if not pairs:
            break
        progressed = False
        for pair in pairs:
            a, b = out[pair["i"]], out[pair["j"]]
            if a["t_start"] <= b["t_start"]:
                earlier, later = a, b
            else:
                earlier, later = b, a
            remain = later["t_end"] - earlier["t_end"]
            entry = {
                "later": later.get("id"),
                "earlier": earlier.get("id"),
                "ratio_before_repair": pair["ratio"],
            }
            if remain < MIN_KEEP_AFTER_CLAMP_SEC or earlier["t_end"] >= later["t_end"]:
                entry["action"] = "skipped_insufficient_remain"
                entry["later_remain"] = round(remain, 2)
                unfixed.append(entry)
                continue
            later["t_start"] = earlier["t_end"]
            later.setdefault("repair", []).append("clamp_later_start_to_earlier_end")
            entry["action"] = "clamp_later_start_to_earlier_end"
            entry["later_remain"] = round(later["t_end"] - later["t_start"], 2)
            log.append(entry)
            progressed = True
        if not progressed:
            # Remaining pairs cannot be clamped safely.
            for pair in overlapping_pairs(out):
                unfixed.append({**pair, "action": "left_unfixed"})
            break
    return out, log, unfixed


def select_listen_picks(nodes: list[dict], packet: dict, duration: float) -> list[dict]:
    """Local recreation of 声间 ListenPicks.select counting rules (not SubCast).
    Uses official packet statuses and 2–3 pick cap with gap preference.
    """
    min_count, max_count, min_dur = 2, 3, 1.0
    cands = []
    by_id: dict[tuple[str, Any], Any] = {}
    for bucket, kind in (
        ("claims", "claim"),
        ("methods", "method"),
        ("quotes", "quote"),
        ("open_questions", "open"),
    ):
        for item in packet.get(bucket) or []:
            by_id[(kind, item.get("id"))] = item
            by_id[("", item.get("id"))] = item

    def match_for(node):
        kind = (node.get("source_kind") or "").strip().lower()
        pid = (node.get("source_point_id") or node.get("id") or "").strip()
        item = by_id.get((kind, pid)) or (by_id.get(("", pid)) if not kind else None)
        if not item:
            return None, False, False, 0.0
        if item.get("status") == "discarded":
            return "invalid", False, False, 0.0
        status = item.get("status")
        confirmed = status == "confirmed"
        ptype = item.get("point_type") or ""
        stance = item.get("stance") or ""
        high = False
        label = "核心观点"
        if kind == "claim" or item in (packet.get("claims") or []) and kind != "method":
            if confirmed:
                label = "已确认观点"
            elif ptype == "claim_controversy" or stance == "争议":
                label = "争议观点"
            high = ptype in {"claim_controversy", "claim_debate", "claim_outlook"} or stance == "争议"
        if kind == "method":
            label = "已确认观点" if confirmed else "实操方法"
            high = True
        if kind in {"open", "open_question", "question"}:
            label = "已确认观点" if confirmed else "关键问题"
            high = True
        if kind == "quote":
            label = "已确认观点" if confirmed else "核心原话"
        return label, confirmed, high, float(item.get("confidence") or 0.0)

    for node in nodes:
        if node.get("index_include") is False:
            continue
        ts, te = node.get("t_start"), node.get("t_end")
        if ts is None or te is None or te <= ts or te > duration or ts < 0:
            continue
        if te - ts < min_dur:
            continue
        text = (node.get("viewpoint_text") or "").replace(" ", "").replace("\n", "")
        if len(text) < 8:
            continue
        span = (node.get("span") or "").replace(" ", "").replace("\n", "")
        has_span = len(span) >= 8
        label, confirmed, high, conf = match_for(node)
        if label == "invalid":
            continue
        if label is None and (not has_span or len(text) < 12):
            continue
        reason = (label or "核心观点") + (" · 有译稿依据" if has_span else " · 已校验成片段")
        cands.append(
            {
                "id": node["id"],
                "t_start": ts,
                "t_end": te,
                "duration": te - ts,
                "reason": reason,
                "text": node.get("viewpoint_text"),
                "confirmed": confirmed,
                "high": high,
                "has_span": has_span,
                "confidence": conf,
            }
        )
    if len(cands) < min_count:
        return []
    if len(cands) <= max_count:
        return sorted(cands, key=lambda x: (x["t_start"], x["id"]))

    def rank(c):
        return (not c["confirmed"], not c["high"], not c["has_span"], -c["confidence"], c["t_start"], c["id"])

    prioritized = sorted(cands, key=rank)
    min_gap = max(15.0, min(90.0, duration * 0.12))
    chosen = [prioritized[0]]

    def take(pred):
        for c in prioritized:
            if c["id"] in {x["id"] for x in chosen} or not pred(c):
                continue
            chosen.append(c)
            return True
        return False

    def non_overlap(c):
        return all(c["t_end"] <= p["t_start"] or c["t_start"] >= p["t_end"] for p in chosen)

    def gap_ok(c):
        return all(abs(c["t_start"] - p["t_start"]) >= min_gap for p in chosen)

    while len(chosen) < max_count:
        if not take(lambda c: non_overlap(c) and gap_ok(c)):
            if not take(non_overlap):
                if not take(lambda c: True):
                    break
    return sorted(chosen, key=lambda x: (x["t_start"], x["id"]))


def clock(t: float) -> str:
    t = max(0, int(round(t)))
    h, m, s = t // 3600, (t % 3600) // 60, t % 60
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def compact_pick(p: dict) -> dict:
    return {
        "id": p["id"],
        "clock": f"{clock(p['t_start'])}–{clock(p['t_end'])}",
        "dur": round(p["duration"], 1),
        "reason": p["reason"],
        "text": p["text"],
    }


def infer_duration(point_listen: dict, segments: list[Seg], explicit: float | None) -> float:
    if explicit is not None:
        return float(explicit)
    prov = point_listen.get("provenance") or {}
    for key in ("duration_gate_seconds", "duration_sec", "duration"):
        val = prov.get(key)
        if isinstance(val, (int, float)) and val > 0:
            return float(val)
    for key in ("duration_sec", "duration", "episode_duration"):
        val = point_listen.get(key)
        if isinstance(val, (int, float)) and val > 0:
            return float(val)
    if segments:
        return max(s.end for s in segments)
    raise SystemExit("cannot infer episode duration; pass --duration")


def is_official_library_path(path: Path) -> bool:
    try:
        resolved = str(path.resolve())
    except OSError:
        resolved = str(path)
    text = resolved + " " + str(path)
    return any(marker in text for marker in OFFICIAL_LIBRARY_MARKERS)


def assert_safe_output(out_path: Path, inputs: list[Path]) -> None:
    out_path = out_path if out_path.is_absolute() else out_path
    # Resolve parent even if the file does not exist yet.
    parent = out_path.parent
    try:
        parent_resolved = parent.resolve()
        out_resolved = parent_resolved / out_path.name
    except OSError:
        out_resolved = out_path
    if is_official_library_path(out_resolved) or is_official_library_path(out_path):
        raise SystemExit(
            f"refusing to write under the official library: {out_path}\n"
            "This tool only emits suggestion files outside 中文播客私人库."
        )
    for inp in inputs:
        try:
            if inp.exists() and out_resolved.resolve() == inp.resolve():
                raise SystemExit(f"refusing to overwrite an input file: {out_path}")
        except OSError:
            continue
    # Extra guard: do not write a file named like a published library artifact
    # into a known library-shaped folder.
    forbidden_names = {"library.json", "point-listen.json", "transcript_zh.json", "extract.live.json"}
    if out_resolved.name in forbidden_names and is_official_library_path(out_resolved):
        raise SystemExit(f"refusing to overwrite a library artifact name: {out_path}")


def build_suggestion(
    *,
    transcript_path: Path,
    point_listen_path: Path,
    extract_path: Path | None,
    duration_arg: float | None,
    trim_question_tail: bool,
) -> dict:
    segments = load_segments(transcript_path)
    pl = json.loads(point_listen_path.read_text())
    packet = json.loads(extract_path.read_text()) if extract_path else None
    duration = infer_duration(pl, segments, duration_arg)
    vps = list(pl.get("viewpoints") or [])
    rows = []
    snapped = []
    for vp in vps:
        before = {
            "id": vp["id"],
            "t_start": vp["t_start"],
            "t_end": vp["t_end"],
            "text": vp.get("viewpoint_text"),
        }
        diag_b = diagnose_cut(segments, before["t_start"], before["t_end"])
        ns, ne, actions = snap_bounds(
            segments,
            before["t_start"],
            before["t_end"],
            duration,
            trim_question_tail=trim_question_tail,
        )
        snapped.append({**dict(vp), "t_start": ns, "t_end": ne, "snap_actions": actions, "id": vp["id"]})
        rows.append(
            {
                "id": vp["id"],
                "source_kind": vp.get("source_kind"),
                "source_point_id": vp.get("source_point_id"),
                "viewpoint_text": vp.get("viewpoint_text"),
                "before": {
                    "t_start": before["t_start"],
                    "t_end": before["t_end"],
                    "clock": f"{clock(before['t_start'])}–{clock(before['t_end'])}",
                    "dur": round(before["t_end"] - before["t_start"], 2),
                    **diag_b,
                },
                "after_snap_only": {
                    "clock": f"{clock(ns)}–{clock(ne)}",
                    "t_start": ns,
                    "t_end": ne,
                    "actions": actions,
                },
                "_snap": (ns, ne, actions, diag_b),
            }
        )

    ov_before = overlapping_pairs([{**vp, "id": vp["id"]} for vp in vps])
    ov_snap = overlapping_pairs(snapped)
    repaired, repair_log, unfixed_overlaps = repair_overlaps(snapped)

    # Finalize rows against the repaired bounds (the actual suggestion).
    final_rows = []
    for row, rep in zip(rows, repaired):
        ns, ne, actions, diag_b = row.pop("_snap")
        rs, re_ = rep["t_start"], rep["t_end"]
        diag_a = diagnose_cut(segments, rs, re_)
        dt_s = rs - row["before"]["t_start"]
        dt_e = re_ - row["before"]["t_end"]
        changed = abs(dt_s) > CUE_EDGE_EPS or abs(dt_e) > CUE_EDGE_EPS
        improved_flags = []
        worsened_flags = []
        if diag_b["half_open"] and not diag_a["half_open"]:
            improved_flags.append("fixed_half_open")
        if diag_b["half_close"] and not diag_a["half_close"]:
            improved_flags.append("fixed_half_close")
        if diag_b["question_tail"] and not diag_a["question_tail"]:
            improved_flags.append("trimmed_question_tail")
        if (not diag_b["half_open"]) and diag_a["half_open"]:
            worsened_flags.append("introduced_half_open")
        if (not diag_b["half_close"]) and diag_a["half_close"]:
            worsened_flags.append("introduced_half_close")
        if changed and not improved_flags and not worsened_flags:
            if abs(dt_s) + abs(dt_e) >= 0.2:
                improved_flags.append("boundary_moved_to_cue_edge")
        if worsened_flags and not improved_flags:
            verdict = "worse"
        elif improved_flags and not worsened_flags:
            verdict = "improved"
        elif improved_flags and worsened_flags:
            verdict = "mixed"
        elif changed:
            verdict = "changed_neutral"
        else:
            verdict = "unchanged"
        final_rows.append(
            {
                "id": row["id"],
                "source_kind": row.get("source_kind"),
                "source_point_id": row.get("source_point_id"),
                "viewpoint_text": row.get("viewpoint_text"),
                "before": row["before"],
                "after_snap_only": row["after_snap_only"],
                "after": {
                    "clock": f"{clock(rs)}–{clock(re_)}",
                    "t_start": rs,
                    "t_end": re_,
                    "dur": round(re_ - rs, 2),
                    "repair": list(rep.get("repair") or []),
                    **diag_a,
                },
                "delta_start_sec": round(dt_s, 2),
                "delta_end_sec": round(dt_e, 2),
                "verdict": verdict,
                "improved": improved_flags,
                "worsened": worsened_flags,
            }
        )

    ov_repaired = overlapping_pairs(repaired)

    picks_before = select_listen_picks(vps, packet, duration) if packet is not None else None
    picks_after = select_listen_picks(repaired, packet, duration) if packet is not None else None
    ids_before = [p["id"] for p in picks_before] if picks_before is not None else None
    ids_after = [p["id"] for p in picks_after] if picks_after is not None else None

    leftover = []
    for r in final_rows:
        issues = []
        if r["after"]["half_open"]:
            issues.append("half_open")
        if r["after"]["half_close"]:
            issues.append("half_close")
        if r["worsened"]:
            issues.append("worsened:" + ",".join(r["worsened"]))
        if issues:
            leftover.append(
                {
                    "id": r["id"],
                    "issues": issues,
                    "before_clock": r["before"]["clock"],
                    "after_clock": r["after"]["clock"],
                    "after_reasons": r["after"]["reasons"],
                    "verdict": r["verdict"],
                }
            )

    counts = {
        "viewpoints": len(final_rows),
        "before_half_open": sum(1 for r in final_rows if r["before"]["half_open"]),
        "after_half_open": sum(1 for r in final_rows if r["after"]["half_open"]),
        "before_half_close": sum(1 for r in final_rows if r["before"]["half_close"]),
        "after_half_close": sum(1 for r in final_rows if r["after"]["half_close"]),
        "before_question_tail": sum(1 for r in final_rows if r["before"]["question_tail"]),
        "after_question_tail": sum(1 for r in final_rows if r["after"]["question_tail"]),
        "improved": sum(1 for r in final_rows if r["verdict"] == "improved"),
        "worse": sum(1 for r in final_rows if r["verdict"] == "worse"),
        "mixed": sum(1 for r in final_rows if r["verdict"] == "mixed"),
        "unchanged": sum(1 for r in final_rows if r["verdict"] == "unchanged"),
        "changed_neutral": sum(1 for r in final_rows if r["verdict"] == "changed_neutral"),
        "overlap_pairs_before": len(ov_before),
        "overlap_pairs_after_snap_only": len(ov_snap),
        "overlap_pairs_after_repair": len(ov_repaired),
    }
    if picks_before is not None:
        counts["listen_picks_before"] = [compact_pick(p) for p in picks_before]
        counts["listen_picks_after"] = [compact_pick(p) for p in picks_after or []]
        counts["listen_picks_ids_changed"] = ids_before != ids_after

    episode_id = (
        pl.get("episode_id")
        or pl.get("work_id")
        or pl.get("id")
        or (pl.get("provenance") or {}).get("episode_id")
        or (pl.get("provenance") or {}).get("work_id")
    )
    title = pl.get("title") or (pl.get("provenance") or {}).get("title")
    fixture_meta = transcript_path.parent / "FIXTURE.json"
    if (not title or not episode_id) and fixture_meta.exists():
        meta = json.loads(fixture_meta.read_text())
        episode_id = episode_id or meta.get("episode_id")
        title = title or meta.get("title")

    return {
        "schema": SCHEMA_VERSION,
        "tool": TOOL_ID,
        "episode_id": episode_id,
        "title": title,
        "duration_sec": duration,
        "segment_count": len(segments),
        "rules_enabled": {
            "sentence_boundary_snap": True,
            "overlap_clamp": True,
            "question_tail_trim": trim_question_tail,
            "question_tail_trim_verified": False,
        },
        "inputs": {
            "transcript": str(transcript_path),
            "point_listen": str(point_listen_path),
            "extract": str(extract_path) if extract_path else None,
            "wrote_back_to_official_library": False,
        },
        "counts": counts,
        "repair_log": repair_log,
        "overlap_before": ov_before,
        "overlap_snap_only": ov_snap,
        "overlap_after_repair": ov_repaired,
        "unfixed_overlaps": unfixed_overlaps,
        "leftover": leftover,
        "listen_picks_ids_before": ids_before,
        "listen_picks_ids_after": ids_after,
        "rows": final_rows,
        "notes": {
            "implementation": (
                "independently rewritten sentence-boundary snap + overlap clamp; "
                "not copied from SubCast highlights.rs (AGPL-3.0)"
            ),
            "default_off": True,
            "question_tail_unverified": (
                "N-AF-02 had 0 question-tail samples; the trim rule is off by default "
                "and must be opted in with --enable-unverified-question-tail"
            ),
            "wrote_back_to_official_library": False,
            "wrote_back_to_device_or_published_pack": False,
            "used_paid_api": False,
        },
    }


def check_regression(report: dict) -> list[str]:
    g = REGRESSION_GATES
    c = report["counts"]
    failures = []
    if report.get("episode_id") != g["episode_id"]:
        failures.append(f"episode_id {report.get('episode_id')} != {g['episode_id']}")
    for key in (
        "viewpoints",
        "before_half_open",
        "after_half_open",
        "before_half_close",
        "after_half_close",
        "overlap_pairs_before",
        "overlap_pairs_after_snap_only",
        "overlap_pairs_after_repair",
    ):
        if c.get(key) != g[key]:
            failures.append(f"{key} {c.get(key)} != expected {g[key]}")
    ids_before = report.get("listen_picks_ids_before") or []
    ids_after = report.get("listen_picks_ids_after") or []
    if ids_before != g["listen_picks_ids"]:
        failures.append(f"listen_picks_ids_before {ids_before} != {g['listen_picks_ids']}")
    if ids_after != g["listen_picks_ids"]:
        failures.append(f"listen_picks_ids_after {ids_after} != {g['listen_picks_ids']}")
    if c.get("listen_picks_ids_changed") != g["listen_picks_ids_changed"]:
        failures.append("listen_picks_ids_changed is true")
    if report["rules_enabled"].get("question_tail_trim"):
        failures.append("regression must run with question-tail trim OFF")
    return failures


def default_off_message() -> str:
    return (
        "clip_suggest 默认关闭，不会写任何建议文件。\n"
        "开启（仅输出建议，不写回正式库）：\n"
        "  python3 clip_suggest.py --enable --transcript TRANSLATE.json "
        "--point-listen POINT.json --out suggestion.json\n"
        "可选：--extract EXTRACT.json  --duration SEC\n"
        "N-AF-02 回归：\n"
        "  python3 clip_suggest.py --enable --regress\n"
        "「提问作尾」未在 N-AF-02 验证，默认关闭。若要试（仍只出建议）：\n"
        "  --enable-unverified-question-tail\n"
        "关闭：不要传 --enable。本工具从不挂上架/发布主路径。\n"
    )


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="离线切点校对建议（默认关闭；只输出建议文件，不写回正式库）",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=default_off_message(),
    )
    p.add_argument("--enable", action="store_true", help="显式开启。不加则退出码 2，不写文件。")
    p.add_argument("--transcript", type=Path, help="中文译稿 JSON（只读）")
    p.add_argument("--point-listen", type=Path, help="point-listen JSON（只读）")
    p.add_argument("--extract", type=Path, help="可选：提炼包 JSON，用于对照「先听这几段」")
    p.add_argument("--duration", type=float, help="成片时长（秒）。省略则从 point-listen provenance 推断")
    p.add_argument("--out", type=Path, help="建议 JSON 输出路径（不得位于正式库内）")
    p.add_argument(
        "--enable-unverified-question-tail",
        action="store_true",
        help="启用未验证的「提问作尾」修剪。N-AF-02 无样本，不要作为默认规则。",
    )
    p.add_argument(
        "--regress",
        action="store_true",
        help="用捆绑的 N-AF-02 只读夹具跑回归，并核对半句开切/收尾/重叠/先听三条 id",
    )
    p.add_argument("--fixture-dir", type=Path, default=DEFAULT_FIXTURE_DIR, help="回归夹具目录")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not args.enable:
        sys.stderr.write(default_off_message())
        return DEFAULT_OFF_EXIT

    trim = bool(args.enable_unverified_question_tail)
    if args.regress:
        fixture = args.fixture_dir
        transcript = fixture / "transcript_zh.json"
        point_listen = fixture / "point-listen.json"
        extract = fixture / "extract.live.json"
        meta_path = fixture / "FIXTURE.json"
        duration = args.duration
        if duration is None and meta_path.exists():
            duration = json.loads(meta_path.read_text()).get("duration_sec")
        if not extract.exists():
            extract = None
        out = args.out or (DEFAULT_OUT_DIR / "naf02-suggestion.json")
        title_hint = "N-AF-02 regression"
        if is_official_library_path(transcript) or is_official_library_path(point_listen):
            sys.stderr.write("refusing to treat the live official library as a regression fixture\n")
            return 1
    else:
        if not args.transcript or not args.point_listen or not args.out:
            sys.stderr.write("需要 --transcript、--point-listen 和 --out（或改用 --regress）。\n")
            sys.stderr.write(default_off_message())
            return 2
        transcript, point_listen, extract = args.transcript, args.point_listen, args.extract
        duration = args.duration
        out = args.out
        title_hint = "suggestion"

    for path, label in ((transcript, "transcript"), (point_listen, "point-listen")):
        if not path.exists():
            sys.stderr.write(f"missing {label}: {path}\n")
            return 1
    if extract is not None and not Path(extract).exists():
        sys.stderr.write(f"missing extract: {extract}\n")
        return 1

    inputs = [transcript, point_listen] + ([extract] if extract else [])
    # Allow *reading* a live official path (the tool never writes there), but
    # say so clearly. Regression must use the bundled fixture, already checked.
    official_reads = [p for p in inputs if is_official_library_path(p)]
    assert_safe_output(out, inputs)

    report = build_suggestion(
        transcript_path=transcript,
        point_listen_path=point_listen,
        extract_path=extract,
        duration_arg=duration,
        trim_question_tail=trim,
    )
    if official_reads:
        report["notes"]["read_official_library_paths"] = [str(p) for p in official_reads]
        report["notes"]["read_only_warning"] = (
            "Inputs resolved under the official library path. Nothing was written back."
        )

    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")

    # Compact companion table next to the JSON, same stem.
    table_path = out.with_suffix(".tsv")
    lines = ["id\tverdict\tbefore\tafter\tdStart\tdEnd\timproved\tworsened\tleftover"]
    leftover_ids = {item["id"] for item in report["leftover"]}
    for r in report["rows"]:
        lines.append(
            f"{r['id']}\t{r['verdict']}\t{r['before']['clock']}\t{r['after']['clock']}\t"
            f"{r['delta_start_sec']}\t{r['delta_end_sec']}\t"
            f"{','.join(r['improved']) or '-'}\t{','.join(r['worsened']) or '-'}\t"
            f"{'yes' if r['id'] in leftover_ids else '-'}"
        )
    table_path.write_text("\n".join(lines) + "\n")

    print(json.dumps(report["counts"], ensure_ascii=False, indent=2))
    print(f"wrote {out}")
    print(f"wrote {table_path}")
    if official_reads:
        print("note: inputs were under the official library path; nothing was written back.")
    if trim:
        print("note: --enable-unverified-question-tail is ON (unverified; N-AF-02 had 0 samples).")

    if args.regress:
        failures = check_regression(report)
        regress_path = out.with_name(out.stem + "-regression.json")
        regress_doc = {
            "tool": TOOL_ID,
            "schema": SCHEMA_VERSION,
            "fixture": str(args.fixture_dir),
            "gates": REGRESSION_GATES,
            "observed": {
                k: report["counts"].get(k)
                for k in (
                    "viewpoints",
                    "before_half_open",
                    "after_half_open",
                    "before_half_close",
                    "after_half_close",
                    "overlap_pairs_before",
                    "overlap_pairs_after_snap_only",
                    "overlap_pairs_after_repair",
                    "listen_picks_ids_changed",
                )
            },
            "listen_picks_ids_before": report.get("listen_picks_ids_before"),
            "listen_picks_ids_after": report.get("listen_picks_ids_after"),
            "leftover": report.get("leftover"),
            "passed": not failures,
            "failures": failures,
        }
        assert_safe_output(regress_path, inputs)
        regress_path.write_text(json.dumps(regress_doc, ensure_ascii=False, indent=2) + "\n")
        print(f"wrote {regress_path}")
        if failures:
            sys.stderr.write("REGRESSION FAILED:\n")
            for f in failures:
                sys.stderr.write(f"  - {f}\n")
            return 1
        print("REGRESSION PASSED")
        return 0

    _ = title_hint
    return 0


if __name__ == "__main__":
    sys.exit(main())
