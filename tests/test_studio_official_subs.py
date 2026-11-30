"""Integration tests for R4 Studio.create gates, RSS transcript selection, alignment, and engine."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import wave

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / 'scripts') not in sys.path:
    sys.path.insert(0, str(ROOT / 'scripts'))

from studio_engine import StudioEngine, StudioError, StudioInputError, write_pcm_silence  # noqa: E402
from studio_recovery import studio_root_lock  # noqa: E402
from studio_rss_transcript import resolve_episode_vtt, validate_vtt_payload  # noqa: E402
from studio_server import Studio, read  # noqa: E402
from studio_subtitle_align import verify_dialogue_alignment  # noqa: E402


def _make_cert(tmp_dir: Path, cn: str = 'pod.example.test') -> tuple[Path, Path]:
    cert = tmp_dir / 'cert.pem'
    key = tmp_dir / 'key.pem'
    subprocess.run(
        [
            'openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
            '-keyout', str(key), '-out', str(cert), '-days', '1',
            '-subj', f'/CN={cn}',
            '-addext', f'subjectAltName=DNS:{cn}',
        ],
        check=True,
        capture_output=True,
    )
    return cert, key


class _TLSEndpoint:
    def __init__(self, routes: dict[str, tuple[int, str, bytes]], cert: Path, key: Path):
        self.routes = routes
        self.requests: list[str] = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                outer.requests.append(self.path)
                if self.path == '/redir-to-feed':
                    self.send_response(302)
                    self.send_header('Location', f'https://pod.example.test:{self.server.server_port}/feed.xml')
                    self.end_headers()
                    return
                entry = outer.routes.get(self.path)
                if entry is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                status, ctype, body = entry
                self.send_response(status)
                if ctype:
                    self.send_header('Content-Type', ctype)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        self.httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=str(cert), keyfile=str(key))
        self.httpd.socket = ctx.wrap_socket(self.httpd.socket, server_side=True)
        self.port = self.httpd.server_port
        self._thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_args):
        self.httpd.shutdown()
        self.httpd.server_close()


def _network_patch(ep_port: int, cert: Path, public_ip: str = '93.184.216.34'):
    real_getaddrinfo = socket.getaddrinfo
    real_socket_cls = socket.socket
    real_ctx = ssl.create_default_context

    class _MappedSocket(real_socket_cls):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self._mapped = None

        def connect(self, addr):
            if isinstance(addr, tuple) and addr[0] == public_ip:
                self._mapped = addr
                return super().connect(('127.0.0.1', addr[1]))
            return super().connect(addr)

        def getpeername(self):
            return self._mapped if self._mapped is not None else super().getpeername()

    def fake_dns(host, port, *args, **kwargs):
        if host == 'pod.example.test':
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', (public_ip, int(port)))]
        return real_getaddrinfo(host, port, *args, **kwargs)

    def test_ctx(*args, **kwargs):
        c = real_ctx(*args, **kwargs)
        c.load_verify_locations(cafile=str(cert))
        return c

    return (
        patch('socket.getaddrinfo', side_effect=fake_dns),
        patch('socket.socket', _MappedSocket),
        patch('ssl.create_default_context', side_effect=test_ctx),
    )


def _build_rss(count: int, *, transcript_xml: str = '', lang: str = 'en') -> bytes:
    items = []
    for i in range(1, count + 1):
        extra = transcript_xml if i == count else ''
        items.append(
            f'<item><title>Episode {i}</title><guid>guid-{i}</guid>'
            f'<link>https://pod.example.test/ep/{i}</link>'
            f'<enclosure url="https://pod.example.test/audio/{i}.mp3?sig={i}" type="audio/mpeg"/>'
            f'{extra}</item>'
        )
    return (
        f'<?xml version="1.0" encoding="UTF-8"?>'
        f'<rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">'
        f'<channel><title>Pod</title><language>{lang}</language>'
        + ''.join(items)
        + '</channel></rss>'
    ).encode('utf-8')


def _make_wav_bytes(duration_s: float = 2.0) -> bytes:
    with tempfile.NamedTemporaryFile(suffix='.wav') as f:
        with wave.open(f.name, 'wb') as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(b'\x00\x00' * int(16000 * duration_s))
        return Path(f.name).read_bytes()


class OfficialSubsTests(unittest.TestCase):
    def test_podcast20_transcript_resolution_and_vtt_validation(self):
        # Single English VTT + duplicate collapsed -> locked
        res = resolve_episode_vtt([
            {'url': 'https://pod.example.test/a.vtt?tok=1', 'type': 'Text/VTT; charset=utf-8', 'language': 'EN-US'},
            {'url': 'https://pod.example.test/a.vtt?tok=1', 'type': 'text/vtt', 'language': 'en-us'},
        ])
        self.assertEqual(res.status, 'locked')
        self.assertEqual(res.track.url, 'https://pod.example.test/a.vtt?tok=1')

        # Two distinct English tracks -> ambiguous (never pick first)
        amb = resolve_episode_vtt([
            {'url': 'https://pod.example.test/manual.vtt', 'type': 'text/vtt', 'language': 'en'},
            {'url': 'https://pod.example.test/auto.vtt', 'type': 'text/vtt', 'language': 'en-GB'},
        ])
        self.assertEqual(amb.status, 'ambiguous')
        self.assertIsNone(amb.track)

        # Missing language, SRT, JSON -> none
        none_res = resolve_episode_vtt([
            {'url': 'https://pod.example.test/nolang.vtt', 'type': 'text/vtt', 'language': ''},
            {'url': 'https://pod.example.test/sub.srt', 'type': 'application/x-subrip', 'language': 'en'},
            {'url': 'https://pod.example.test/sub.json', 'type': 'application/json', 'language': 'en'},
        ])
        self.assertEqual(none_res.status, 'none')

        # VTT payload validation
        with self.assertRaises(Exception):
            validate_vtt_payload('text/html', b'<html><body>not vtt</body></html>')
        with self.assertRaises(Exception):
            validate_vtt_payload('text/vtt', b'NOT_WEBVTT\n00:00.000 --> 00:01.000\nhi\n')
        text = validate_vtt_payload('text/vtt; charset=utf-8', b'WEBVTT\n\n00:00.000 --> 00:01.000\nHello world today.\n')
        self.assertIn('Hello world', text)

    def test_create_rss_21_300_301_lock_boundary_and_idempotency(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cert, key = _make_cert(root)
            rss_301 = _build_rss(
                301,
                transcript_xml='<podcast:transcript url="https://pod.example.test/301.vtt" type="text/vtt" language="en"/>',
            )
            rss_21 = _build_rss(
                21,
                transcript_xml='<podcast:transcript url="https://pod.example.test/21.vtt?k=9" type="text/vtt" language="en"/>',
            )
            rss_300 = _build_rss(300)

            routes = {
                '/feed-21.xml': (200, 'application/rss+xml', rss_21),
                '/feed-300.xml': (200, 'application/rss+xml', rss_300),
                '/feed-301.xml': (200, 'application/rss+xml', rss_301),
            }
            with _TLSEndpoint(routes, cert, key) as ep:
                allow_path = root / 'allowlist.json'
                allow_obj = {
                    'version': 1,
                    'status': 'verified',
                    'feeds': {
                        '1': {'verified': True, 'feed_url': f'https://pod.example.test:{ep.port}/feed-21.xml'},
                        '2': {'verified': True, 'feed_url': f'https://pod.example.test:{ep.port}/feed-300.xml'},
                        '3': {'verified': True, 'feed_url': f'https://pod.example.test:{ep.port}/feed-301.xml'},
                    },
                }
                allow_bytes = json.dumps(allow_obj).encode('utf-8')
                allow_path.write_bytes(allow_bytes)
                allow_sha = hashlib.sha256(allow_bytes).hexdigest()

                jobs_root = root / 'jobs'
                studio = Studio(jobs_root, recover=False, allowlist_path=allow_path)
                p1, p2, p3 = _network_patch(ep.port, cert)
                with p1, p2, p3:
                    # Item 21 succeeds and locks transcript + preserves enclosure query params.
                    src21 = {
                        'kind': 'web',
                        'value': 'https://pod.example.test/ep/21',
                        'show_id': 1,
                        'allowlist_sha256': allow_sha,
                        'feed_url': f'https://pod.example.test:{ep.port}/feed-21.xml',
                        'guid': 'guid-21',
                        'enclosure_url': 'https://pod.example.test/audio/21.mp3?sig=21',
                    }
                    # Verify lock boundary: no network requests happen inside studio_root_lock.
                    req_before = len(ep.requests)
                    ident21 = studio.create([src21], {'action': 'prepare'})[0]
                    self.assertEqual(len(ep.requests), req_before + 1)
                    cfg21 = read(studio.job(ident21) / 'config.json')
                    self.assertEqual(cfg21['source']['value'], 'https://pod.example.test/audio/21.mp3?sig=21')
                    self.assertEqual(cfg21['official_subtitles']['status'], 'locked')
                    self.assertEqual(cfg21['official_subtitles']['track']['url'], 'https://pod.example.test/21.vtt?k=9')

                    # Idempotency: repeat, concurrent double-click, re-instantiated Studio.
                    self.assertEqual(studio.create([src21], {'action': 'prepare'}), [ident21])
                    studio2 = Studio(jobs_root, recover=False, allowlist_path=allow_path)
                    self.assertEqual(studio2.create([src21], {'action': 'prepare'}), [ident21])
                    with ThreadPoolExecutor(max_workers=2) as pool:
                        r = list(pool.map(lambda _: studio.create([src21], {'action': 'prepare'}), range(2)))
                    self.assertEqual(r, [[ident21], [ident21]])

                    # Item 300 succeeds.
                    src300 = {
                        'kind': 'web',
                        'value': 'https://pod.example.test/ep/300',
                        'show_id': 2,
                        'allowlist_sha256': allow_sha,
                        'feed_url': f'https://pod.example.test:{ep.port}/feed-300.xml',
                        'guid': 'guid-300',
                        'enclosure_url': 'https://pod.example.test/audio/300.mp3?sig=300',
                    }
                    ident300 = studio.create([src300], {})[0]
                    self.assertEqual(read(studio.job(ident300) / 'config.json')['official_subtitles']['status'], 'none')

                    # Item 301 rejected before disk write.
                    before_dirs = set(jobs_root.iterdir())
                    src301 = {
                        'kind': 'web',
                        'value': 'https://pod.example.test/ep/301',
                        'show_id': 3,
                        'allowlist_sha256': allow_sha,
                        'feed_url': f'https://pod.example.test:{ep.port}/feed-301.xml',
                        'guid': 'guid-301',
                        'enclosure_url': 'https://pod.example.test/audio/301.mp3?sig=301',
                    }
                    with self.assertRaisesRegex(ValueError, '预算内未定位'):
                        studio.create([src301], {})
                    self.assertEqual(set(jobs_root.iterdir()), before_dirs)

    def test_create_rejections_web_limits_and_n1130_04(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cert, key = _make_cert(root)
            valid_html = (
                '<html><body><script type="application/ld+json">'
                '{"@type":"PodcastEpisode","name":"Valid Ep","inLanguage":"en",'
                '"url":"https://pod.example.test:%PORT%/ep-ok",'
                '"associatedMedia":{"contentUrl":"https://pod.example.test/ep-ok.mp3?s=1"}}'
                '</script></body></html>'
            )
            oversized_jsonld = (
                '<html><body><script type="application/ld+json">'
                + (' ' * (256 * 1024 + 1))
                + '{} </script></body></html>'
            ).encode('utf-8')
            deep_html = ('<div>' * 33 + 'hi' + '</div>' * 33).encode('utf-8')
            deep_json = (
                '<html><body><script type="application/ld+json">'
                + ('{"a":' * 33) + '1' + ('}' * 33)
                + '</script></body></html>'
            ).encode('utf-8')
            zh_rss = _build_rss(1, lang='zh-CN')

            routes = {
                '/feed.xml': (200, 'application/rss+xml', _build_rss(1)),
                '/zh-feed.xml': (200, 'application/rss+xml', zh_rss),
                '/oversized': (200, 'text/html', oversized_jsonld),
                '/deep-html': (200, 'text/html', deep_html),
                '/deep-json': (200, 'text/html', deep_json),
            }
            with _TLSEndpoint(routes, cert, key) as ep:
                routes['/ep-ok'] = (200, 'text/html', valid_html.replace('%PORT%', str(ep.port)).encode('utf-8'))
                allow_path = root / 'allowlist.json'
                allow_path.write_bytes(b'{"version":1,"status":"unverified","feeds":{}}')
                jobs_root = root / 'jobs'
                studio = Studio(jobs_root, recover=False, allowlist_path=allow_path)

                p1, p2, p3 = _network_patch(ep.port, cert)
                with p1, p2, p3, patch('podcast_cn.fetch_video_info') as yt_mock:
                    # Valid generic web episode succeeds without yt-dlp.
                    ident = studio.create([{'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/ep-ok'}], {})[0]
                    self.assertEqual(read(studio.job(ident) / 'config.json')['source']['value'], 'https://pod.example.test/ep-ok.mp3?s=1')
                    yt_mock.assert_not_called()

                    before = set(jobs_root.iterdir())
                    bad_cases = [
                        [{'kind': 'youtube', 'value': 'https://www.youtube.com/@SomeChannel'}],
                        [{'kind': 'youtube', 'value': 'https://www.youtube.com/playlist?list=PL123'}],
                        [{'kind': 'rss', 'value': f'https://pod.example.test:{ep.port}/feed.xml'}],
                        [{'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/redir-to-feed'}],
                        [{'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/oversized'}],
                        [{'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/deep-html'}],
                        [{'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/deep-json'}],
                        [{'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/zh-feed.xml', 'feed_url': f'https://pod.example.test:{ep.port}/zh-feed.xml', 'guid': 'guid-1'}],
                        [{'kind': 'web', 'value': 'https://www.lennysnewsletter.com/p/coding-is-solvednow-what-do-we-do?utm_source=x'}],
                        [{'kind': 'web', 'value': 'https://pod.example.test/x', 'guid': 'substack:post:225548309'}],
                        [{'kind': 'web', 'value': 'https://pod.example.test/x', 'show_id': 1, 'allowlist_sha256': '0' * 64, 'feed_url': 'https://pod.example.test/f', 'guid': 'g', 'enclosure_url': 'https://pod.example.test/a.mp3'}],
                    ]
                    for bad in bad_cases:
                        with self.assertRaises(ValueError):
                            studio.create(bad, {})
                    # Batch (>1) rejected.
                    with self.assertRaises(ValueError):
                        studio.create([
                            {'kind': 'youtube', 'value': 'https://youtu.be/11111111111'},
                            {'kind': 'youtube', 'value': 'https://youtu.be/22222222222'},
                        ], {})
                    self.assertEqual(set(jobs_root.iterdir()), before)
                    yt_mock.assert_not_called()

    def test_alignment_anchors_retries_deadline_and_fallback(self):
        vtt = (
            'WEBVTT\n\n'
            '00:00.000 --> 00:02.000\n[Music] Welcome back to our engineering podcast today.\n\n'
            '00:05.000 --> 00:07.000\nDistributed systems require careful consensus design.\n\n'
            '00:10.000 --> 00:12.000\nAlways measure tail latency under real load.\n\n'
            '00:12.500 --> 00:14.000\n[applause] ♪\n\n'
            '00:14.500 --> 00:16.000\nThanks for listening.\n'
        )

        # 1. Start/middle/end pass even with [Music], [applause], outro, and 30s tail.
        def ok_rec(ws, we, _dl):
            if we <= 11000:
                return [{'start': 0.2, 'end': 1.8, 'text': 'Welcome back to our engineering podcast today'}]
            if we <= 16000:
                return [{'start': 5.1, 'end': 6.9, 'text': 'Distributed systems require careful consensus design'}]
            return [{'start': 10.0, 'end': 11.9, 'text': 'Always measure tail latency under real load'}]

        res = verify_dialogue_alignment(vtt, 46000, ok_rec)
        self.assertTrue(res.ok)
        self.assertEqual(len(res.anchors), 3)

        # 2. Retry up to 3 attempts total per segment (1 initial + 2 retries), then succeed on 3rd.
        calls = 0

        def retry_rec(ws, we, _dl):
            nonlocal calls
            calls += 1
            if we <= 11000 and calls < 3:
                return [{'start': 0.0, 'end': 1.0, 'text': 'noisy audio'}]
            return ok_rec(ws, we, _dl)

        res2 = verify_dialogue_alignment(vtt, 46000, retry_rec)
        self.assertTrue(res2.ok)
        self.assertEqual(res2.anchors[0].attempts, 3)

        # 3. 3rd attempt still fails -> immediate failure (never 4th).
        fail_calls = 0

        def always_miss(_ws, _we, _dl):
            nonlocal fail_calls
            fail_calls += 1
            return [{'start': 0.0, 'end': 1.0, 'text': 'completely unrelated words'}]

        res3 = verify_dialogue_alignment(vtt, 46000, always_miss)
        self.assertFalse(res3.ok)
        self.assertEqual(fail_calls, 3)

        # 4. Pre-roll offset > 1000ms -> immediate misalignment.
        def shifted_rec(ws, we, dl):
            if we <= 11000:
                return [{'start': 3.5, 'end': 5.0, 'text': 'Welcome back to our engineering podcast today'}]
            return ok_rec(ws, we, dl)

        res4 = verify_dialogue_alignment(vtt, 46000, shifted_rec)
        self.assertFalse(res4.ok)
        self.assertIn('misaligned', res4.reason)

        # 5. Monotonic deadline abort.
        def slow_rec(_ws, _we, _dl):
            time.sleep(0.05)
            return []

        res5 = verify_dialogue_alignment(vtt, 46000, slow_rec, segment_deadline_s=0.02)
        self.assertFalse(res5.ok)
        self.assertIn('timeout', res5.reason)

    def test_engine_language_gate_no_feed_refetch_cache_and_e2e_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cert, key = _make_cert(root)
            wav_bytes = _make_wav_bytes(16.0)
            vtt_bytes = (
                b'WEBVTT\n\n'
                b'00:00.000 --> 00:02.000\nWelcome back to our engineering podcast today.\n\n'
                b'00:05.000 --> 00:07.000\nDistributed systems require careful consensus design.\n\n'
                b'00:10.000 --> 00:12.000\nAlways measure tail latency under real load.\n'
            )
            routes = {
                '/audio/ep.mp3': (200, 'audio/wav', wav_bytes),
                '/sub/ep.vtt': (200, 'text/vtt; charset=utf-8', vtt_bytes),
            }
            with _TLSEndpoint(routes, cert, key) as ep:
                job = root / 'job1'
                job.mkdir()
                config = {
                    'source': {'kind': 'web', 'value': f'https://pod.example.test:{ep.port}/audio/ep.mp3'},
                    'episode_binding': {
                        'kind': 'rss_episode',
                        'show_id': '1',
                        'feed_url': f'https://pod.example.test:{ep.port}/feed-removed.xml',
                        'guid': 'guid-1',
                        'enclosure_url': f'https://pod.example.test:{ep.port}/audio/ep.mp3',
                    },
                    'official_subtitles': {
                        'status': 'locked',
                        'track': {
                            'url': f'https://pod.example.test:{ep.port}/sub/ep.vtt',
                            'language': 'en',
                            'mime_type': 'text/vtt',
                        },
                    },
                    'provider': 'deepseek',
                    'tts': 'edge',
                    'style': 'conversation',
                    'content_type': 'monologue',
                    'expected_speakers': 1,
                    'prefer_official_subtitles': True,
                }

                # 1. Chinese audio language gate -> hard stop before diarization/translation.
                engine_zh = StudioEngine(job)
                p1, p2, p3 = _network_patch(ep.port, cert)
                with p1, p2, p3:
                    with (
                        patch.object(engine_zh, 'detect_audio_language', return_value='zh'),
                        patch.object(engine_zh, 'diarize_with_progress') as diar_mock,
                    ):
                        with self.assertRaises(StudioError) as ctx:
                            engine_zh.prepare(config)
                        self.assertEqual(ctx.exception.code, 'source_language_chinese')
                        diar_mock.assert_not_called()

                # 2. English audio + official VTT -> zero feed requests, caches VTT, runs full prepare/render.
                ep.requests.clear()
                job2 = root / 'job2'
                job2.mkdir()
                engine = StudioEngine(job2)

                def fake_recognize(wav, ws, we, _dl, _cfg):
                    if we <= 11000:
                        return [{'start': 0.1, 'end': 1.9, 'text': 'Welcome back to our engineering podcast today'}]
                    if we <= 15000:
                        return [{'start': 5.1, 'end': 6.9, 'text': 'Distributed systems require careful consensus design'}]
                    return [{'start': 10.1, 'end': 11.9, 'text': 'Always measure tail latency under real load'}]

                from diarization_core import DiarizationTurn

                class FakeClient:
                    translation_identity = {'provider': 'deepseek', 'model': 'test'}

                    def translate(self, batch):
                        return {seg.id: f'中文译文 {seg.id}' for seg in batch}

                class FakeEdgeBackend:
                    file_suffix = '.wav'

                    def fingerprint(self):
                        return 'fake-edge'

                    async def synthesize(self, _req, output):
                        write_pcm_silence(output, frames=2400)
                        return type('Usage', (), {'edge_input': {'text': '中文', 'voice_slot': 'male_1'}})()

                p1, p2, p3 = _network_patch(ep.port, cert)
                with (
                    p1, p2, p3,
                    patch.object(engine, 'detect_audio_language', return_value='en'),
                    patch.object(engine, 'recognize_window', side_effect=fake_recognize),
                    patch.object(engine, 'diarize_with_progress', return_value=[DiarizationTurn(0, 16000, 'SPEAKER_00')]),
                    patch('studio_engine.create_translation_client', return_value=FakeClient()),
                    patch('studio_engine.build_backend', return_value=FakeEdgeBackend()),
                ):
                    result = engine.run(config, 'run', publish=False)
                    self.assertTrue((job2 / 'output.mp3').is_file())
                    doc = read(job2 / 'document.json')
                    self.assertEqual(doc['transcript_source'], 'subtitles')
                    self.assertTrue((job2 / 'source-subtitles' / 'subtitles.en.vtt').is_file())
                    self.assertTrue((job2 / 'source-subtitles' / 'manifest.json').is_file())
                    self.assertFalse((job2 / 'transcript_zh.json').exists())
                    # Feed was never re-fetched!
                    self.assertFalse(any('feed' in r for r in ep.requests))
                    self.assertTrue(str(result).endswith('output.mp3'))


if __name__ == '__main__':
    unittest.main()
