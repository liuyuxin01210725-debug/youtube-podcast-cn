#!/usr/bin/env python3
"""Regression tests for text_snapshot + macos-say-local preflight & publish acceptance."""
import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1] / 'scripts'
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from shengjian_audio_preflight import (
    probe,
    refuse_if_blocked_or_review,
    run_preflight,
    sha256_file,
    which_ffmpeg,
)
from studio_publish_icloud import (
    PublishError,
    _compute_text_script_sha256,
    _validate_render,
    publish_job,
    segment_integrity,
)


def _require_ffmpeg():
    try:
        return which_ffmpeg()
    except Exception as exc:
        raise unittest.SkipTest(f'ffmpeg/ffprobe required: {exc}')


def _write_json(path: Path, obj: dict) -> bytes:
    raw = (json.dumps(obj, ensure_ascii=False, indent=2) + '\n').encode('utf-8')
    path.write_bytes(raw)
    return raw


def _make_sine_mp3(path: Path, duration: float, ffmpeg: str, *, sample_rate: int = 22050) -> Path:
    result = subprocess.run(
        [
            ffmpeg, '-y', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100',
            '-t', str(duration), '-ac', '1', '-ar', str(sample_rate),
            '-c:a', 'libmp3lame', '-q:a', '4', str(path),
        ],
        capture_output=True, text=True,
    )
    if result.returncode != 0 or not path.is_file():
        raise AssertionError(result.stderr[-500:])
    return path


def _make_silence_mp3(path: Path, duration: float, ffmpeg: str, *, sample_rate: int = 22050) -> Path:
    result = subprocess.run(
        [
            ffmpeg, '-y', '-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=mono',
            '-t', str(duration), '-ac', '1', '-ar', str(sample_rate),
            '-c:a', 'libmp3lame', '-q:a', '4', str(path),
        ],
        capture_output=True, text=True,
    )
    if result.returncode != 0 or not path.is_file():
        raise AssertionError(result.stderr[-500:])
    return path


def _build_valid_text_task(
    job_dir: Path, ffmpeg: str, ffprobe: str, *, sample_rate: int = 22050, duration: float = 2.0,
) -> dict:
    job_dir.mkdir(parents=True, exist_ok=True)
    mp3_path = _make_sine_mp3(job_dir / 'output.mp3', duration, ffmpeg, sample_rate=sample_rate)
    probed = probe(mp3_path, ffprobe)
    actual_dur = round(float(probed['duration_sec']), 3)
    mid = round(actual_dur / 2.0, 3)
    audio_sha = sha256_file(mp3_path)
    audio_bytes = mp3_path.stat().st_size

    snapshot_bytes_raw = b'synthetic readonly text snapshot payload for unit test\n'
    snapshot_sha = hashlib.sha256(snapshot_bytes_raw).hexdigest()

    segments = [
        {
            'id': 'seg-0001-01-opening',
            'order': 0,
            'chapter_id': '01-opening',
            'chapter_title': '开场',
            'text': '测试开场白。',
            'chinese': '测试开场白。',
            'is_ad': False,
            'rendered_start_sec': 0.0,
            'rendered_end_sec': mid,
        },
        {
            'id': 'seg-0002-02-body',
            'order': 1,
            'chapter_id': '02-body',
            'chapter_title': '正文',
            'text': '测试正文段。',
            'chinese': '测试正文段。',
            'is_ad': False,
            'rendered_start_sec': mid,
            'rendered_end_sec': actual_dur,
        },
    ]
    script_sha = _compute_text_script_sha256(segments)

    source_identity = {
        'schema_version': 1,
        'kind': 'text_snapshot',
        'source_kind': 'xingtu',
        'value': 'wiki/test-page.md',
        'rev': 'r1',
        'title': '星图·测试页',
        'sha256': snapshot_sha,
        'bytes': len(snapshot_bytes_raw),
        'encoding': 'utf-8',
        'snapshot_provenance': 'receipt:package-meta.json#snapshot_sha256+PROBE-RECEIPT#bytes',
    }
    document = {
        'schema_version': 1,
        'content_type': 'article_listen',
        'source_kind': 'text_snapshot',
        'timeline_basis': 'rendered_audio_measured',
        'script_sha256': script_sha,
        'segments': segments,
    }
    source_bytes = _write_json(job_dir / 'source-identity.json', source_identity)
    doc_bytes = _write_json(job_dir / 'document.json', document)

    render_identity = {
        'schema_version': 1,
        'render_mode': 'text_local_tts',
        'backend': 'macos-say-local',
        'voice': 'Tingting',
        'document_sha256': hashlib.sha256(doc_bytes).hexdigest(),
        'source_identity_sha256': hashlib.sha256(source_bytes).hexdigest(),
        'script_sha256': script_sha,
        'audio_sha256': audio_sha,
        'audio_bytes': audio_bytes,
        'audio_duration_sec': actual_dur,
        'sample_rate': sample_rate,
        'channels': 1,
        'measured_segments': [
            {'id': 'seg-0001-01-opening', 't_start': 0.0, 't_end': mid},
            {'id': 'seg-0002-02-body', 't_start': mid, 't_end': actual_dur},
        ],
    }
    _write_json(job_dir / 'render-identity.json', render_identity)

    metadata = {
        'title': '星图·测试页',
        'display_title': '星图·测试页',
        'source_kind': 'xingtu',
        'source_key': 'wiki/test-page.md',
        'rev': 'r1',
        'work_id': job_dir.name,
        'backend': 'macos-say-local',
        'voice': 'Tingting',
        'content_type': 'article_listen',
    }
    _write_json(job_dir / 'metadata.json', metadata)

    transcript = {
        'schema_version': 1,
        'generated_at': '2026-12-11T00:00:00+00:00',
        'source': 'article-listen-measured-chapters',
        'timeline': 'output.mp3.seconds',
        'audio_sha256': audio_sha,
        'content_type': 'article_listen',
        'text': '测试开场白。\n测试正文段。',
        'segments': [
            {
                'id': 'seg-0001-01-opening',
                'zh': '测试开场白。',
                'text': '测试开场白。',
                't_start': 0.0,
                't_end': mid,
                'chapter_id': '01-opening',
                'chapter_title': '开场',
            },
            {
                'id': 'seg-0002-02-body',
                'zh': '测试正文段。',
                'text': '测试正文段。',
                't_start': mid,
                't_end': actual_dur,
                'chapter_id': '02-body',
                'chapter_title': '正文',
            },
        ],
    }
    _write_json(job_dir / 'transcript_zh.json', transcript)
    return {
        'source_identity': source_identity,
        'document': document,
        'render_identity': render_identity,
        'metadata': metadata,
        'transcript': transcript,
        'probed': probed,
    }


def _resign_render_identity(job_dir: Path, render_identity: dict | None = None) -> dict:
    doc_bytes = (job_dir / 'document.json').read_bytes()
    src_bytes = (job_dir / 'source-identity.json').read_bytes()
    mp3_path = job_dir / 'output.mp3'
    ri = render_identity or json.loads((job_dir / 'render-identity.json').read_bytes())
    ri['document_sha256'] = hashlib.sha256(doc_bytes).hexdigest()
    ri['source_identity_sha256'] = hashlib.sha256(src_bytes).hexdigest()
    ri['audio_sha256'] = sha256_file(mp3_path)
    ri['audio_bytes'] = mp3_path.stat().st_size
    _write_json(job_dir / 'render-identity.json', ri)
    return ri


def _build_valid_podcast_task(job_dir: Path, ffmpeg: str, ffprobe: str, *, sample_rate: int = 24000) -> dict:
    job_dir.mkdir(parents=True, exist_ok=True)
    mp3_path = _make_sine_mp3(job_dir / 'output.mp3', 1.5, ffmpeg, sample_rate=sample_rate)
    probed = probe(mp3_path, ffprobe)
    audio_sha = sha256_file(mp3_path)

    doc = {
        'schema_version': 1,
        'speakers': {'spk_0': {'voice_slot': 'male_1'}},
        'segments': [
            {
                'id': 'seg-1',
                'speaker_id': 'spk_0',
                'start_ms': 0,
                'end_ms': 1500,
                'text': 'Hello.',
                'chinese': '你好。',
                'is_ad': False,
            }
        ],
    }
    identity = {'duration_ms': 2000, 'sha256': 'a' * 64}
    doc_bytes = _write_json(job_dir / 'document.json', doc)
    id_bytes = _write_json(job_dir / 'source-identity.json', identity)
    doc_sha = hashlib.sha256(
        json.dumps(doc, sort_keys=True, ensure_ascii=False, allow_nan=False).encode()
    ).hexdigest()
    receipt = {
        'schema_version': 1,
        'sample_rate': sample_rate,
        'document_sha256': doc_sha,
        'source_identity_sha256': hashlib.sha256(id_bytes).hexdigest(),
        'audio_sha256': audio_sha,
        'timeline': [{'id': 'seg-1', 'start_frame': 0, 'end_frame': 24000}],
    }
    _write_json(job_dir / 'render-identity.json', receipt)
    return {'document': doc, 'identity': identity, 'receipt': receipt, 'probed': probed}


def _check_segment_integrity(job_dir: Path, ffprobe: str) -> dict:
    mp3_path = job_dir / 'output.mp3'
    probed = probe(mp3_path, ffprobe)
    return segment_integrity(
        mp3_path, job_dir, ffprobe=ffprobe, stream=probed['stream'], source_hash=sha256_file(mp3_path)
    )


class TextLocalTTSAcceptTests(unittest.TestCase):
    def setUp(self):
        self.ffmpeg, self.ffprobe = _require_ffmpeg()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    # --- Group 1: Podcast path remains strict ---
    def test_1a_podcast_missing_receipt_is_review_and_refused(self):
        job = self.root / ('a' * 32)
        _build_valid_podcast_task(job, self.ffmpeg, self.ffprobe)
        (job / 'render-identity.json').unlink()
        res = _check_segment_integrity(job, self.ffprobe)
        self.assertEqual(res['severity'], 'REVIEW')
        report = run_preflight(job / 'output.mp3', output_dir=job / 'preflight', studio_job=job)
        self.assertEqual(report['verdict'], 'REVIEW')
        with self.assertRaises(Exception):
            refuse_if_blocked_or_review(report)

    def test_1b_podcast_missing_edge_evidence_is_review_and_refused(self):
        job = self.root / ('b' * 32)
        _build_valid_podcast_task(job, self.ffmpeg, self.ffprobe)
        res = _check_segment_integrity(job, self.ffprobe)
        self.assertEqual(res['severity'], 'REVIEW')
        self.assertIn('缺少逐段 SDK 请求收据', res['reason'])

    def test_1c_podcast_frame_mismatch_or_non_24k_is_block(self):
        job = self.root / ('c' * 32)
        _build_valid_podcast_task(job, self.ffmpeg, self.ffprobe, sample_rate=22050)
        ri = json.loads((job / 'render-identity.json').read_bytes())
        from studio_edge_input import EDGE_INPUT_VERSION, clean_tts_text
        spoken = clean_tts_text('你好。')
        ri['edge_input_version'] = EDGE_INPUT_VERSION
        ri['timeline'][0]['edge_input'] = {
            'voice': 'zh-CN-YunyangNeural',
            'rate': '+0%',
            'text_sha256': hashlib.sha256(spoken.encode('utf-8')).hexdigest(),
            'request_id': 'req-1',
        }
        _write_json(job / 'render-identity.json', ri)
        res = _check_segment_integrity(job, self.ffprobe)
        self.assertEqual(res['severity'], 'BLOCK')

    # --- Group 2: Honest text_local_tts passes (non-24000Hz sine) ---
    def test_2_honest_text_local_tts_22050hz_sine_is_clear(self):
        job = self.root / ('d' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe, sample_rate=22050, duration=2.5)
        res = _check_segment_integrity(job, self.ffprobe)
        self.assertEqual(res['severity'], 'CLEAR', res)
        self.assertEqual(res['mode'], 'text_local_tts')
        self.assertEqual(res['backend'], 'macos-say-local')

    def test_2b_sandbox_publish_job_succeeds_for_text_local_tts(self):
        job = self.root / ('e' * 32)
        built = _build_valid_text_task(job, self.ffmpeg, self.ffprobe, sample_rate=24000, duration=2.5)
        audio_sha = built['render_identity']['audio_sha256']
        from studio_sidecars import validate_transcript_zh
        tr_raw = (job / 'transcript_zh.json').read_bytes()
        tr_summary = validate_transcript_zh(tr_raw)
        tr_hash = tr_summary['transcript_hash']
        tr_obj = json.loads(tr_raw)
        segs = tr_obj['segments']
        assert len(segs) >= 2
        viewpoints = []
        methods = []
        for i, seg in enumerate(segs[:2]):
            mid_id = f'm-{i+1}'
            viewpoints.append({
                'id': f'method-{mid_id}',
                'viewpoint_text': f"章节要点：{seg['chapter_title']}请听本段全文",
                't_start': float(seg['t_start']),
                't_end': float(seg['t_end']),
                'index_include': True,
                'source_kind': 'method',
                'source_point_id': mid_id,
                'span': seg['text'],
            })
            methods.append({
                'id': mid_id,
                'kind': 'method',
                'status': 'candidate',
                'confidence': 0.8,
                'span': seg['text'],
                't_start': float(seg['t_start']),
                't_end': float(seg['t_end']),
                'point_type': 'article_chapter',
                'title': seg['chapter_title'],
                'default_action': 'listen_seek',
            })
        _write_json(job / 'point-listen.json', {
            'schema_version': 1,
            'work_id': job.name,
            'packet_id': f'{job.name}-ext',
            'transcript_hash': tr_hash,
            'audio_sha256': audio_sha,
            'timeline': 'output.mp3.seconds',
            'viewpoints': viewpoints,
        })
        extract_obj = {
            'schema_version': 1,
            'work_id': job.name,
            'packet_id': f'{job.name}-ext',
            'schema_id': 'article_listen',
            'mode': 'deep',
            'status': 'ready',
            'created_at': '2026-12-11T00:00:00+00:00',
            'model_meta': {'provider': 'test', 'version': '1'},
            'cost_units': 0,
            'summary_line': '测试导读摘要。',
            'transcript_hash': tr_hash,
            'claims': [],
            'methods': methods,
            'entities': [],
            'quotes': [],
            'open_questions': [],
            'actions': [],
            'guide_bullets': [seg['chapter_title'] for seg in segs[:2]],
            'content_type': 'article_listen',
        }
        _write_json(job / 'extract.json', extract_obj)
        _write_json(job / 'extract.live.json', extract_obj)
        sandbox_lib = self.root / 'sandbox-lib'
        result = publish_job(job, library_root=sandbox_lib)
        ep_dir = Path(result['episode_dir'])
        self.assertTrue(ep_dir.is_dir())
        for fname in ('output.mp3', 'document.json', 'source-identity.json', 'render-identity.json', 'episode.json'):
            self.assertTrue((ep_dir / fname).is_file(), f'missing {fname}')
        self.assertTrue((sandbox_lib / 'library.json').is_file())

    # --- Group 3: Reject forged edge / audio impersonation / missing anchors ---
    def test_3a_source_identity_with_duration_ms_is_blocked(self):
        job = self.root / ('f' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        si = json.loads((job / 'source-identity.json').read_bytes())
        si['duration_ms'] = 2000
        _write_json(job / 'source-identity.json', si)
        _resign_render_identity(job)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3b_source_identity_sha256_equals_audio_sha256_is_blocked(self):
        job = self.root / ('0' * 32)
        built = _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        si = json.loads((job / 'source-identity.json').read_bytes())
        si['sha256'] = built['render_identity']['audio_sha256']
        _write_json(job / 'source-identity.json', si)
        _resign_render_identity(job)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3c_render_identity_with_edge_input_version_or_timeline_is_blocked(self):
        job = self.root / ('1' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        ri = json.loads((job / 'render-identity.json').read_bytes())
        ri['edge_input_version'] = 1
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

        ri.pop('edge_input_version')
        ri['timeline'] = []
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3d_podcast_source_with_text_render_mode_is_blocked(self):
        job = self.root / ('2' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        si = json.loads((job / 'source-identity.json').read_bytes())
        si['kind'] = 'podcast_audio'
        _write_json(job / 'source-identity.json', si)
        _resign_render_identity(job)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3e_document_segment_with_start_ms_is_blocked(self):
        job = self.root / ('3' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        doc = json.loads((job / 'document.json').read_bytes())
        doc['segments'][0]['start_ms'] = 0
        _write_json(job / 'document.json', doc)
        _resign_render_identity(job)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3f_measured_segment_with_extra_or_edge_field_is_blocked(self):
        job = self.root / ('4' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        ri = json.loads((job / 'render-identity.json').read_bytes())
        ri['measured_segments'][0]['request_id'] = 'fake-req'
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3g_source_identity_sha256_impersonating_json_or_script_is_blocked(self):
        job = self.root / ('5' * 32)
        built = _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        si = json.loads((job / 'source-identity.json').read_bytes())
        si['sha256'] = built['document']['script_sha256']
        _write_json(job / 'source-identity.json', si)
        _resign_render_identity(job)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

        si['sha256'] = hashlib.sha256((job / 'transcript_zh.json').read_bytes()).hexdigest()
        _write_json(job / 'source-identity.json', si)
        _resign_render_identity(job)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_3h_bare_three_files_without_anchors_or_wrong_episode_type_is_blocked(self):
        job = self.root / ('6' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        (job / 'metadata.json').unlink()
        (job / 'transcript_zh.json').unlink()
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')
        with self.assertRaises(PublishError):
            _validate_render(job, {}, None)

        _write_json(job / 'episode.json', {'id': job.name, 'content_type': 'podcast'})
        with self.assertRaises(PublishError):
            _validate_render(job, {}, None)

    # --- Group 4: Missing evidence, unknown backend/kind, C2 hard checks ---
    def test_4_missing_files_and_unknown_backend_or_kind(self):
        job = self.root / ('7' * 32)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe)
        ri = json.loads((job / 'render-identity.json').read_bytes())
        ri['backend'] = 'edge-tts'
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

        (job / 'render-identity.json').unlink()
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'REVIEW')

        _write_json(job / 'render-identity.json', ri)
        (job / 'document.json').unlink()
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

    def test_4e_silence_gap_and_high_speech_rate_are_blocked(self):
        # 4e-1: Full silence track -> BLOCK
        job_sil = self.root / ('8' * 32)
        _build_valid_text_task(job_sil, self.ffmpeg, self.ffprobe, duration=2.0)
        _make_silence_mp3(job_sil / 'output.mp3', 2.0, self.ffmpeg, sample_rate=22050)
        ri = json.loads((job_sil / 'render-identity.json').read_bytes())
        ri['audio_sha256'] = sha256_file(job_sil / 'output.mp3')
        ri['audio_bytes'] = (job_sil / 'output.mp3').stat().st_size
        _write_json(job_sil / 'render-identity.json', ri)
        tr = json.loads((job_sil / 'transcript_zh.json').read_bytes())
        tr['audio_sha256'] = ri['audio_sha256']
        _write_json(job_sil / 'transcript_zh.json', tr)
        self.assertEqual(_check_segment_integrity(job_sil, self.ffprobe)['severity'], 'BLOCK')

        # 4e-2: Gap > 2.5s between segments -> BLOCK
        job_gap = self.root / ('9' * 32)
        _build_valid_text_task(job_gap, self.ffmpeg, self.ffprobe, duration=4.0)
        doc = json.loads((job_gap / 'document.json').read_bytes())
        doc['segments'][0]['rendered_end_sec'] = 0.5
        doc['segments'][1]['rendered_start_sec'] = 3.2
        _write_json(job_gap / 'document.json', doc)
        ri2 = _resign_render_identity(job_gap)
        ri2['measured_segments'][0]['t_end'] = 0.5
        ri2['measured_segments'][1]['t_start'] = 3.2
        _write_json(job_gap / 'render-identity.json', ri2)
        tr2 = json.loads((job_gap / 'transcript_zh.json').read_bytes())
        tr2['segments'][0]['t_end'] = 0.5
        tr2['segments'][1]['t_start'] = 3.2
        _write_json(job_gap / 'transcript_zh.json', tr2)
        self.assertEqual(_check_segment_integrity(job_gap, self.ffprobe)['severity'], 'BLOCK')

        # 4e-3: > 25 chars/sec fake duration -> BLOCK
        job_fast = self.root / ('a0' * 16)
        _build_valid_text_task(job_fast, self.ffmpeg, self.ffprobe, duration=2.0)
        doc3 = json.loads((job_fast / 'document.json').read_bytes())
        doc3['segments'][0]['text'] = '字' * 100
        doc3['segments'][0]['chinese'] = '字' * 100
        doc3['script_sha256'] = _compute_text_script_sha256(doc3['segments'])
        _write_json(job_fast / 'document.json', doc3)
        ri3 = json.loads((job_fast / 'render-identity.json').read_bytes())
        ri3['script_sha256'] = doc3['script_sha256']
        _resign_render_identity(job_fast, ri3)
        tr3 = json.loads((job_fast / 'transcript_zh.json').read_bytes())
        tr3['segments'][0]['text'] = '字' * 100
        tr3['segments'][0]['zh'] = '字' * 100
        _write_json(job_fast / 'transcript_zh.json', tr3)
        self.assertEqual(_check_segment_integrity(job_fast, self.ffprobe)['severity'], 'BLOCK')

    # --- Group 5: Hash and probed metric mismatches are blocked ---
    def test_5_hash_and_probed_metric_mismatches_are_blocked(self):
        job = self.root / ('b0' * 16)
        _build_valid_text_task(job, self.ffmpeg, self.ffprobe, sample_rate=22050, duration=2.0)

        # 5d: wrong sample_rate
        ri = json.loads((job / 'render-identity.json').read_bytes())
        ri['sample_rate'] = 24000
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

        # 5d: audio_duration_sec off by > 0.2s
        ri['sample_rate'] = 22050
        ri['audio_duration_sec'] = ri['audio_duration_sec'] + 0.35
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')

        # Restore valid render-identity, then 5e: transcript mismatch
        ri['audio_duration_sec'] = ri['audio_duration_sec'] - 0.35
        _write_json(job / 'render-identity.json', ri)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'CLEAR')

        tr = json.loads((job / 'transcript_zh.json').read_bytes())
        tr['segments'][0]['t_end'] = tr['segments'][0]['t_end'] + 0.1
        _write_json(job / 'transcript_zh.json', tr)
        self.assertEqual(_check_segment_integrity(job, self.ffprobe)['severity'], 'BLOCK')


if __name__ == '__main__':
    unittest.main()
