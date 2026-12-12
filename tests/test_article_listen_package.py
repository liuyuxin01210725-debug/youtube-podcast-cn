"""Tests for scripts/article_listen_pipeline.py and fixtures/article-listen/kin-mini."""
from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = ROOT / 'scripts'
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import article_listen_pipeline as pipeline  # noqa: E402
import studio_sidecars as sidecars  # noqa: E402

KIN_MINI_FIXTURE = ROOT / 'fixtures' / 'article-listen' / 'kin-mini'


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class ArticleListenPipelineTests(unittest.TestCase):
    def test_init_requires_authorization_and_skips_baocut_for_zh(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            # CLI without --authorization must fail
            proc_missing = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / 'article_listen_pipeline.py'),
                    'init',
                    '--job',
                    str(tmp_path / 'no-auth'),
                    '--title',
                    '标题',
                    '--author',
                    '作者',
                    '--source-url',
                    'https://example.com/post',
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(proc_missing.returncode, 0)

            # Empty / too short authorization must fail
            proc_short = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / 'article_listen_pipeline.py'),
                    'init',
                    '--job',
                    str(tmp_path / 'short-auth'),
                    '--authorization',
                    'ab',
                    '--title',
                    '标题',
                    '--author',
                    '作者',
                    '--source-url',
                    'https://example.com/post',
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(proc_short.returncode, 0)
            self.assertIn('authorization', proc_short.stderr)

            # Valid authorization succeeds and records zh baocut skip
            job_dir = tmp_path / 'valid-job'
            res = pipeline.init_job(
                job_dir=job_dir,
                authorization='t1961u-single-article',
                title='测试长文',
                author='测试作者',
                source_url='https://example.com/article-1',
                language='zh',
            )
            self.assertEqual(res['content_type'], 'article_listen')
            self.assertEqual(res['baocut'], 'not_applicable_for_zh_article_listen')
            meta = json.loads((job_dir / 'package-meta.json').read_text(encoding='utf-8'))
            self.assertEqual(meta['authorization'], 't1961u-single-article')
            self.assertEqual(meta['tts_backend'], 'edge')
            self.assertEqual(meta['baocut'], 'not_applicable_for_zh_article_listen')

    def test_synthesize_rejects_paid_qwen_backend(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            job_dir = Path(tmp) / 'job'
            pipeline.init_job(
                job_dir=job_dir,
                authorization='t1961u-single-article',
                title='测试长文',
                author='测试作者',
                source_url='https://example.com/article-2',
            )
            with self.assertRaises(pipeline.ArticleListenError):
                pipeline.synthesize_job(job_dir=job_dir, backend_name='qwen3-api')

    def test_package_kin_mini_passes_all_studio_sidecar_validations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            job_dir = Path(tmp) / 'kin-mini'
            shutil.copytree(KIN_MINI_FIXTURE, job_dir)
            out_dir = job_dir / 'sidecars'

            receipt = pipeline.package_job(job_dir, out_dir=out_dir)

            self.assertEqual(receipt['content_type'], 'article_listen')
            self.assertEqual(receipt['baocut'], 'not_applicable_for_zh_article_listen')
            self.assertEqual(receipt['authorization'], 't1959u+t1961u-fixture')
            self.assertEqual(receipt['claim_count'], 2)
            self.assertEqual(receipt['method_count'], 2)
            self.assertEqual(receipt['point_listen_count'], 2)

            expected_audio_sha = _sha256(job_dir / 'audio' / 'output.mp3')
            self.assertEqual(receipt['audio_sha256'], expected_audio_sha)
            duration = receipt['duration_seconds']
            self.assertAlmostEqual(duration, 3.0, delta=0.1)

            work_id = receipt['work_id']
            tr_bytes = (out_dir / 'transcript_zh.json').read_bytes()
            ex_live_bytes = (out_dir / 'extract.live.json').read_bytes()
            ex_bytes = (out_dir / 'extract.json').read_bytes()
            pl_bytes = (out_dir / 'point-listen.json').read_bytes()

            self.assertEqual(ex_live_bytes, ex_bytes)

            tr_summary = sidecars.validate_transcript_zh(
                tr_bytes, expected_audio_sha256=expected_audio_sha
            )
            self.assertEqual(tr_summary['audio_sha256'], expected_audio_sha)
            sidecars.require_first_publish_seekable_transcript(
                tr_summary, expected_audio_sha256=expected_audio_sha, duration_sec=duration
            )

            ex_summary = sidecars.validate_extract_packet(ex_bytes, episode_id=work_id)
            self.assertTrue(ex_summary['is_deep_ready'])

            pl_summary = sidecars.validate_point_listen(
                pl_bytes,
                episode_id=work_id,
                audio_sha256=expected_audio_sha,
                duration_sec=duration,
                extract_packets=[ex_summary['packet']],
                transcript_summary=tr_summary,
            )
            self.assertEqual(pl_summary['qualified_count'], 2)
            rows = pl_summary['index']['viewpoints']
            self.assertEqual([(r['source_kind'], r['t_start']) for r in rows], [('claim', 1), ('claim', 2)])

            # An old index can contain a heading and takeaway at the same start.
            duplicate = dict(rows[0], id='method-m-chapter-1', source_kind='method',
                             source_point_id='m-chapter-1', viewpoint_text='Orca 是什么：Orca 是什么')

            def validate(candidates: list[dict]) -> int:
                index = dict(pl_summary['index'], viewpoints=candidates)
                return sidecars.validate_point_listen(
                    json.dumps(index).encode(), episode_id=work_id, audio_sha256=expected_audio_sha,
                    duration_sec=duration, extract_packets=[ex_summary['packet']], transcript_summary=tr_summary,
                )['qualified_count']

            self.assertEqual(validate([*rows, duplicate]), 2)
            with self.assertRaisesRegex(sidecars.SidecarError, '1 个不同落点'):
                validate([rows[0], duplicate])
            with self.assertRaisesRegex(sidecars.SidecarError, '未绑定'):
                validate([*rows, dict(duplicate, span='不存在于正文的文本')])

            pl_data = json.loads(pl_bytes.decode('utf-8'))
            self.assertEqual(pl_data['audio_sha256'], expected_audio_sha)
            self.assertTrue((out_dir / 'PACKAGE-RECEIPT.json').exists())
            self.assertTrue((out_dir / 'CHECKSUMS.json').exists())

    def test_package_fails_without_authorization_or_on_duration_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            job_dir = Path(tmp) / 'kin-mini'
            shutil.copytree(KIN_MINI_FIXTURE, job_dir)
            meta_path = job_dir / 'package-meta.json'
            meta = json.loads(meta_path.read_text(encoding='utf-8'))
            meta['authorization'] = ''
            meta_path.write_text(json.dumps(meta, ensure_ascii=False), encoding='utf-8')

            with self.assertRaises(pipeline.ArticleListenError):
                pipeline.package_job(job_dir)

            # Restore authorization and test timeline drift rejection
            meta['authorization'] = 't1961u-valid'
            meta_path.write_text(json.dumps(meta, ensure_ascii=False), encoding='utf-8')
            with self.assertRaises(pipeline.ArticleListenError):
                pipeline.package_job(job_dir, duration_probe=lambda _p: 9.5)


if __name__ == '__main__':
    unittest.main()
