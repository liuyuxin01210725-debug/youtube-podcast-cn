import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from studio_engine import StudioEngine
from temporary_audio import sha256_file
from studio_artwork import solid_placeholder_png
from studio_publish_icloud import (
    PublishError,
    compose_display_title,
    contains_cjk,
    episode_title,
    fetch_youtube_metadata,
    looks_like_url_title,
    main,
    probe_duration_sec,
    publish_job,
    remember_source_title,
    translate_episode_topic,
    youtube_id_from_url,
)
from studio_server import Studio, write
from test_publish_chinese_title_gate import _add_first_publish_sidecars
from test_studio_publish_sidecars import _make_render_job, _make_wav_and_mp3



_PUBLISH_HOOK_PATCHES = []


def setUpModule():
    targets = (
        'studio_publish_icloud._require_audio_preflight',
        'studio_publish_icloud._snapshot_library_or_refuse',
        'studio_publish_icloud._restore_library_snapshot',
        'studio_publish_icloud._discard_library_snapshot',
    )
    try:
        for target in targets:
            p = patch(target, return_value=None)
            p.start()
            _PUBLISH_HOOK_PATCHES.append(p)
    except Exception:
        while _PUBLISH_HOOK_PATCHES:
            try:
                _PUBLISH_HOOK_PATCHES.pop().stop()
            except Exception:
                pass
        raise


def tearDownModule():
    while _PUBLISH_HOOK_PATCHES:
        p = _PUBLISH_HOOK_PATCHES.pop()
        try:
            p.stop()
        except Exception:
            pass


class PublishTests(unittest.TestCase):
    def make_job(self, root, name='6d898d4192de495fafcec86b9c938430', title='肌酸对谈', youtube='https://www.youtube.com/watch?v=MM-C3JqCXBk', audio=b'full-audio'):
        job = Path(root) / name
        job.mkdir()
        write(job / 'state.json', {'title': title, 'status': 'complete', 'action': 'render'})
        write(job / 'config.json', {'source': {'kind': 'youtube', 'value': youtube}})
        (job / 'output.mp3').write_bytes(audio)
        write(job / 'transcript_zh.json', {'segments': [{'id': 'seg-1', 'zh': f'{title}测试译稿'}]})
        return job

    def _make_first_publish_job(self, root, *, title='https://www.youtube.com/watch?v=Jk7RAkFN4vk'):
        job = Path(root) / '6d898d4192de495fafcec86b9c938430'
        _, audio_sha = _make_render_job(job)
        write(job / 'state.json', {'title': title, 'status': 'complete', 'action': 'render'})
        _add_first_publish_sidecars(job, audio_sha)
        return job

    def _make_legacy_first_publish_job(self, root, name='6d898d4192de495fafcec86b9c938430', *,
                                       title='肌酸对谈', youtube='https://www.youtube.com/watch?v=MM-C3JqCXBk',
                                       freq=440):
        job = self.make_job(root, name, title=title, youtube=youtube)
        _, audio = _make_wav_and_mp3(job, freq=freq)
        _add_first_publish_sidecars(job, sha256_file(audio))
        return job

    def test_youtube_id_parser(self):
        self.assertEqual(youtube_id_from_url('https://www.youtube.com/watch?v=MM-C3JqCXBk&t=12'), 'MM-C3JqCXBk')
        self.assertEqual(youtube_id_from_url('https://youtu.be/MM-C3JqCXBk'), 'MM-C3JqCXBk')
        self.assertEqual(youtube_id_from_url('https://m.youtube.com/shorts/abcdefghijk'), 'abcdefghijk')
        self.assertEqual(youtube_id_from_url('https://www.youtube.com/embed/abcdefghijk'), 'abcdefghijk')
        self.assertIsNone(youtube_id_from_url('https://example.com/watch?v=abcdefghijk'))
        self.assertIsNone(youtube_id_from_url('not a url'))

    def test_publish_copies_orders_and_rejects_unbound_replacement(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            older = self._make_legacy_first_publish_job(root, 'job-older', title='较早的一期')
            newer = self._make_legacy_first_publish_job(root, 'job-newer', title='最新的一期', freq=660)
            newer_audio = (newer / 'output.mp3').read_bytes()
            os.utime(older / 'output.mp3', (1_000, 1_000))
            os.utime(newer / 'output.mp3', (2_000, 2_000))
            first = publish_job(older, library)
            second = publish_job(newer, library)
            self.assertEqual(first['youtube_id'], 'MM-C3JqCXBk')
            self.assertGreaterEqual(first['duration_sec'], 2.0)
            self.assertEqual((Path(library) / 'episodes' / 'job-newer' / 'output.mp3').read_bytes(), newer_audio)
            self.assertNotEqual((newer / 'output.mp3').stat().st_ino, (Path(library) / 'episodes' / 'job-newer' / 'output.mp3').stat().st_ino)
            self.assertFalse(list(Path(library).rglob('*.partial')))
            self.assertFalse(list(Path(library).rglob('*.tmp')))
            listing = json.loads((Path(library) / 'library.json').read_text(encoding='utf-8'))
            self.assertEqual([item['id'] for item in listing['episodes']], ['job-newer', 'job-older'])
            episode = json.loads((Path(second['episode_dir']) / 'episode.json').read_text(encoding='utf-8'))
            for key in ('id', 'title', 'created_at', 'duration_sec', 'source_job_id', 'youtube_id', 'file'):
                self.assertIn(key, episode)
            self.assertEqual(episode['file'], 'output.mp3')
            self.assertEqual(episode['source_job_id'], 'job-newer')
            (newer / 'output.mp3').write_bytes(b'newer-still')
            os.utime(newer / 'output.mp3', (3_000, 3_000))
            before = (Path(library) / 'library.json').read_bytes()
            with self.assertRaisesRegex(PublishError, '同编号新版需要可核验'):
                publish_job(newer, library)
            self.assertEqual((Path(library) / 'library.json').read_bytes(), before)
            self.assertEqual((Path(library) / 'episodes' / 'job-newer' / 'output.mp3').read_bytes(), newer_audio)
            status = json.loads((newer / 'private-listen.json').read_text(encoding='utf-8'))
            self.assertTrue(status['ok'])
            self.assertEqual(status['episode_id'], 'job-newer')

    def test_publish_with_invalid_index_preserves_index_and_existing_episode(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self.make_job(root, 'job-synthetic', audio=b'before')
            live_episode = Path(library) / 'episodes' / job.name
            live_episode.mkdir(parents=True)
            (live_episode / 'output.mp3').write_bytes(b'existing published audio')
            listing = Path(library) / 'library.json'
            prior = b'{"episodes": false, "custom": "preserve me"}\n'
            listing.write_bytes(prior)
            with self.assertRaisesRegex(PublishError, '现有资料库索引格式无效'):
                publish_job(job, library)
            self.assertEqual(listing.read_bytes(), prior)
            self.assertEqual((live_episode / 'output.mp3').read_bytes(), b'existing published audio')
            self.assertFalse((job / 'private-listen.json').exists())

    def test_metadata_title_and_video_id_win(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_first_publish_job(root, title='https://youtu.be/zzzzzzzzzzz')
            write(job / 'metadata.json', {'source_title': '肌酸：该怎么吃', 'video_id': 'dQw4w9WgXcQ'})
            published = publish_job(job, library)
            episode = json.loads((Path(published['episode_dir']) / 'episode.json').read_bytes())
            self.assertEqual(episode['title'], '肌酸：该怎么吃')
            self.assertEqual(episode['youtube_id'], 'dQw4w9WgXcQ')
            self.assertFalse(looks_like_url_title(episode['title']))

    def test_url_only_candidates_never_publish_as_title(self):
        url = 'https://www.youtube.com/watch?v=Jk7RAkFN4vk'
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_first_publish_job(root, title=url)
            write(job / 'metadata.json', {
                'source_title': url,
                'title': 'https://youtu.be/Jk7RAkFN4vk',
                'channel': 'The Diary Of A CEO',
                'video_id': 'Jk7RAkFN4vk',
                'webpage_url': url,
            })
            with self.assertRaisesRegex(PublishError, '新转首发展示标题缺少中文'):
                publish_job(job, library)
            self.assertFalse((Path(library) / 'library.json').exists())
            published = publish_job(job, library, allow_untranslated_title=True)
            episode = json.loads((Path(published['episode_dir']) / 'episode.json').read_bytes())
            listing = json.loads((Path(library) / 'library.json').read_text(encoding='utf-8'))
            for title in (episode['title'], listing['episodes'][0]['title']):
                self.assertFalse(looks_like_url_title(title))
                self.assertNotIn('http', title.casefold())
                self.assertNotIn('youtube.com', title.casefold())
                self.assertNotIn('youtu.be', title.casefold())
                self.assertEqual(title, 'The Diary Of A CEO · Jk7RAkFN4vk')

    def test_english_source_title_becomes_chinese_display_title(self):
        url = 'https://www.youtube.com/watch?v=Jk7RAkFN4vk'
        english = 'Creatine Expert: Creatine Is The Secret To Weight Loss'
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_first_publish_job(root, title=url)
            seen = []

            def translator(topic):
                seen.append(topic)
                return '肌酸专家：肌酸是减肥的秘密'

            remember_source_title(
                job,
                source_title=english,
                video_id='Jk7RAkFN4vk',
                channel='The Diary Of A CEO',
                webpage_url=url,
                translator=translator,
            )
            published = publish_job(job, library)
            episode = json.loads((Path(published['episode_dir']) / 'episode.json').read_bytes())
            metadata = json.loads((job / 'metadata.json').read_text(encoding='utf-8'))
            self.assertEqual(seen, [english])
            self.assertNotIn('Diary', seen[0])
            self.assertEqual(metadata['source_title'], english)
            self.assertEqual(metadata['title_zh'], '肌酸专家：肌酸是减肥的秘密')
            self.assertEqual(metadata['title_status'], 'translated')
            self.assertEqual(episode['title'], '肌酸专家：肌酸是减肥的秘密 · The Diary Of A CEO')
            self.assertIn('The Diary Of A CEO', episode['title'])
            self.assertFalse(looks_like_url_title(episode['title']))
            self.assertTrue(any('\u4e00' <= char <= '\u9fff' for char in episode['title']))

    def _make_missing_translator_job(self, root):
        job = self._make_first_publish_job(root)
        remember_source_title(
            job,
            source_title='Creatine Expert: Creatine Is The Secret To Weight Loss | The Diary Of A CEO',
            channel='The Diary Of A CEO',
            video_id='Jk7RAkFN4vk',
            translator=lambda topic: None,
        )
        self.assertFalse(contains_cjk(episode_title(job, job.name)))
        metadata = json.loads((job / 'metadata.json').read_bytes())
        self.assertEqual(metadata['title_status'], 'untranslated')
        self.assertNotIn('display_title', metadata)
        return job

    def test_missing_translator_first_publish_blocked_without_escape(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_missing_translator_job(root)
            with self.assertRaises(PublishError) as error:
                publish_job(job, library)
            self.assertEqual(
                str(error.exception),
                '新转首发展示标题缺少中文，禁止发布（一次做齐；无翻译额度时请显式允许英文标题）',
            )
            self.assertFalse((Path(library) / 'library.json').exists())

    def test_missing_translator_first_publish_allowed_with_escape(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_missing_translator_job(root)
            stderr = io.StringIO()
            with redirect_stderr(stderr):
                published = publish_job(job, library, allow_untranslated_title=True)
            episode = json.loads((Path(published['episode_dir']) / 'episode.json').read_bytes())
            self.assertEqual(episode['title_status'], 'untranslated')
            self.assertIn('已显式允许英文首发标题', stderr.getvalue())
            self.assertEqual(episode['title'], 'Creatine Expert: Creatine Is The Secret To Weight Loss · The Diary Of A CEO')
            self.assertFalse(looks_like_url_title(episode['title']))
            self.assertNotIn('http', episode['title'].casefold())

    def test_refresh_title_rewrites_title_without_changing_audio(self):
        url = 'https://www.youtube.com/watch?v=Jk7RAkFN4vk'
        english = 'Creatine Expert: Creatine Is The Secret To Weight Loss'
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_first_publish_job(root, title=url)
            before = (job / 'output.mp3').read_bytes()
            fetched = {
                'source_title': english,
                'channel': 'The Diary Of A CEO',
                'video_id': 'Jk7RAkFN4vk',
                'webpage_url': url,
            }
            with patch('studio_publish_icloud.fetch_youtube_metadata', return_value=fetched), patch('studio_publish_icloud.translate_episode_topic', return_value='肌酸专家：肌酸是减肥的秘密'):
                self.assertEqual(main(['--job-dir', str(job), '--library', library, '--refresh-title', '--no-device']), 0)
            self.assertEqual((job / 'output.mp3').read_bytes(), before)
            [row] = json.loads((Path(library) / 'library.json').read_bytes())['episodes']
            episode_dir = Path(library) / row['media_revision']['path']
            episode = json.loads((episode_dir / 'episode.json').read_bytes())
            self.assertEqual(episode['title'], '肌酸专家：肌酸是减肥的秘密 · The Diary Of A CEO')
            self.assertEqual((episode_dir / 'output.mp3').read_bytes(), before)

    def test_oembed_stores_human_title_and_ignores_a_url_title(self):
        class FakeResponse:
            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc, tb):
                return False

            def read(self):
                return json.dumps({
                    'title': 'Creatine Expert: Creatine Is The Secret To Weight Loss',
                    'author_name': 'The Diary Of A CEO',
                    'thumbnail_url': 'https://i.ytimg.com/vi/Jk7RAkFN4vk/hqdefault.jpg',
                }).encode()

        with patch('studio_publish_icloud.urllib.request.urlopen', return_value=FakeResponse()):
            meta = fetch_youtube_metadata('https://youtu.be/Jk7RAkFN4vk', allow_ytdlp=False)
        self.assertEqual(meta['source_title'], 'Creatine Expert: Creatine Is The Secret To Weight Loss')
        self.assertEqual(meta['channel'], 'The Diary Of A CEO')
        self.assertEqual(meta['video_id'], 'Jk7RAkFN4vk')
        self.assertEqual(meta['thumbnail_url'], 'https://i.ytimg.com/vi/Jk7RAkFN4vk/hqdefault.jpg')
        self.assertFalse(looks_like_url_title(meta['source_title']))

        class UrlTitle:
            def __enter__(self):
                return self

            def __exit__(self, exc_type, exc, tb):
                return False

            def read(self):
                return json.dumps({'title': 'https://www.youtube.com/watch?v=Jk7RAkFN4vk', 'author_name': 'The Diary Of A CEO'}).encode()

        with patch('studio_publish_icloud.urllib.request.urlopen', return_value=UrlTitle()):
            rejected = fetch_youtube_metadata('https://www.youtube.com/watch?v=Jk7RAkFN4vk')
        self.assertNotIn('source_title', rejected)
        self.assertEqual(rejected['channel'], 'The Diary Of A CEO')

    def test_translate_hook_without_scope_does_not_lookup_credentials(self):
        with (
            patch.dict(os.environ, {'DEEPSEEK_API_KEY': 'synthetic-key'}, clear=True),
            patch('podcast_cn.create_translation_client') as create,
            patch('studio_publish_icloud.subprocess.run') as command,
        ):
            self.assertIsNone(translate_episode_topic('Creatine is the secret to weight loss', provider='deepseek'))
        create.assert_not_called()
        command.assert_not_called()
        self.assertEqual(
            compose_display_title('肌酸专家：肌酸是减肥的秘密', 'Huberman'),
            '肌酸专家：肌酸是减肥的秘密 · Huberman',
        )

    def test_bare_http_url_without_video_id_falls_back_to_job_id(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            url = 'https://example.com/episode'
            job = self._make_legacy_first_publish_job(root, 'job-plain-url', title=url, youtube=url)
            publish_job(job, library, allow_untranslated_title=True)
            episode = json.loads((Path(library) / 'episodes' / job.name / 'episode.json').read_text(encoding='utf-8'))
            self.assertEqual(episode['title'], 'job-plain-url')
            self.assertEqual(episode['title_status'], 'untranslated')
            self.assertFalse(looks_like_url_title(episode['title']))

    def test_rejects_missing_symlink_and_bad_id(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            empty = Path(root) / 'job-empty'
            empty.mkdir()
            with self.assertRaises(PublishError):
                publish_job(empty, library)
            job = self.make_job(root, 'job-link')
            target = job / 'real.mp3'
            target.write_bytes(b'x')
            (job / 'output.mp3').unlink()
            (job / 'output.mp3').symlink_to(target)
            with self.assertRaises(PublishError):
                publish_job(job, library)
            spaced = Path(root) / 'bad id'
            spaced.mkdir()
            (spaced / 'output.mp3').write_bytes(b'x')
            with self.assertRaises(PublishError):
                publish_job(spaced, library)
            self.assertEqual(main(['--job-dir', str(empty), '--library', library]), 1)
            self.assertFalse(json.loads((empty / 'private-listen.json').read_text(encoding='utf-8'))['ok'])

    def test_duration_probe_skips_without_ffprobe(self):
        with tempfile.TemporaryDirectory() as root:
            audio = Path(root) / 'output.mp3'
            audio.write_bytes(b'not-audio')
            with patch('studio_publish_icloud.shutil.which', return_value=None):
                self.assertIsNone(probe_duration_sec(audio))

    def test_cli_backfill(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_legacy_first_publish_job(root)
            stdout = io.StringIO()
            with patch('sys.stdout', stdout):
                self.assertEqual(main(['--job-dir', str(job), '--library', library, '--no-device']), 0)
            self.assertIn(job.name, stdout.getvalue())
            self.assertTrue((Path(library) / 'library.json').is_file())

    def test_publish_copies_provided_cover_and_falls_back_to_a_card(self):
        png = solid_placeholder_png('肌酸专家 · Huberman')
        self.assertTrue(png.startswith(b'\x89PNG'))
        self.assertIn('肌酸专家 · Huberman'.encode(), png)
        self.assertNotEqual(png, solid_placeholder_png('另一期'))
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            provided = self._make_legacy_first_publish_job(root, 'job-cover', title='肌酸对谈')
            jpeg = b'\xff\xd8\xff' + b'\x00' * 64
            (provided / 'cover.jpg').write_bytes(jpeg)
            with patch('studio_artwork.download_image', side_effect=AssertionError('should not download')):
                publish_job(provided, library)
            episode_dir = Path(library) / 'episodes' / 'job-cover'
            self.assertEqual((episode_dir / 'cover.jpg').read_bytes(), jpeg)
            episode = json.loads((episode_dir / 'episode.json').read_text(encoding='utf-8'))
            self.assertEqual(episode['artwork'], 'cover.jpg')
            self.assertEqual(episode['artwork_kind'], 'provided')

            thumb = self._make_legacy_first_publish_job(root, 'job-thumb', title='封面来自视频')
            write(thumb / 'metadata.json', {'thumbnail_url': 'https://i.ytimg.com/vi/MM-C3JqCXBk/hqdefault.jpg', 'display_title': '封面来自视频'})
            downloaded = b'\xff\xd8\xff' + b'\x11' * 80
            with patch('studio_artwork.download_image', return_value=downloaded):
                publish_job(thumb, library)
            thumb_dir = Path(library) / 'episodes' / 'job-thumb'
            self.assertEqual((thumb_dir / 'cover.jpg').read_bytes(), downloaded)
            thumb_episode = json.loads((thumb_dir / 'episode.json').read_text(encoding='utf-8'))
            self.assertEqual(thumb_episode['artwork_kind'], 'thumbnail')

            plain = self._make_legacy_first_publish_job(root, 'job-plain-cover', title='只有标题')
            with patch('studio_artwork.download_image', return_value=None):
                publish_job(plain, library)
            plain_episode = json.loads((Path(library) / 'episodes' / 'job-plain-cover' / 'episode.json').read_text(encoding='utf-8'))
            self.assertIn(plain_episode['artwork_kind'], ('title', 'placeholder'))
            cover = Path(library) / 'episodes' / 'job-plain-cover' / plain_episode['artwork']
            self.assertTrue(cover.read_bytes().startswith(b'\x89PNG'))
            listing = json.loads((Path(library) / 'library.json').read_text(encoding='utf-8'))
            listed = {item['id']: item for item in listing['episodes']}
            self.assertEqual(listed['job-cover']['artwork'], 'cover.jpg')


    def test_publish_preserves_extract_json(self):
        """§13.2：再发布不得整文件清掉 extract.json。"""
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            job = self._make_legacy_first_publish_job(root)
            publish_job(job, library)
            episode_dir = Path(library) / 'episodes' / job.name
            extract = {
                'packet_id': 'p1', 'work_id': job.name, 'schema_id': 'ferment',
                'mode': 'deep', 'status': 'ready', 'created_at': '2026-10-29T00:00:00+00:00',
                'claims': [], 'methods': [{'id': 'm1', 'title': '盐曲', 'status': 'confirmed',
                                           'span': '盐曲按两斤盐一斤曲密封', 't_start': 1, 't_end': 2,
                                           'point_type': 'method_craft'}],
                'entities': [], 'quotes': [], 'open_questions': [],
                'actions': [{'id': 'a1', 'kind': 'try_later', 'item_id': 'm1'}],
                'transcript_hash': 'abc',
            }
            (episode_dir / 'extract.json').write_text(json.dumps(extract), encoding='utf-8')
            (job / 'output.mp3').write_bytes(b'republish')
            with self.assertRaisesRegex(PublishError, '同编号新版需要可核验'):
                publish_job(job, library)
            kept = json.loads((episode_dir / 'extract.json').read_text(encoding='utf-8'))
            self.assertEqual(kept['methods'][0]['status'], 'confirmed')
            self.assertEqual(kept['actions'][0]['id'], 'a1')


class EngineHookTests(unittest.TestCase):
    def ready_engine(self, root):
        engine = StudioEngine(Path(root) / '6d898d4192de495fafcec86b9c938430')
        _, audio_sha = _make_render_job(engine.job)
        _add_first_publish_sidecars(engine.job, audio_sha)
        config = json.loads((engine.job / 'config.json').read_bytes())
        return engine, config

    def test_full_render_publishes_preview_and_prepare_do_not(self):
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as library:
            engine, config = self.ready_engine(root)
            mp3 = engine.job / 'output.mp3'
            audio = mp3.read_bytes()
            with patch.dict(os.environ, {'PRIVATE_LISTEN_LIBRARY': library}), patch.object(engine, 'push_private_device') as push:
                with patch.object(engine, 'render', return_value=mp3):
                    self.assertEqual(engine.run(config, 'render'), mp3)
                push.assert_called_once()
                catalog = json.loads((Path(library) / 'library.json').read_text(encoding='utf-8'))
                [row] = catalog['episodes']
                rev = row['media_revision']
                self.assertEqual(rev['path'], f"objects/{rev['sha256']}")
                self.assertEqual(rev['previous_path'], '')
                self.assertIn('transcript_zh.json', rev['files'])
                published = Path(library) / rev['path'] / 'output.mp3'
                self.assertEqual(published.read_bytes(), audio)
                progress = json.loads((engine.job / 'progress.json').read_text(encoding='utf-8'))
                self.assertEqual(progress['stage'], 'complete')
                self.assertTrue(json.loads((engine.job / 'private-listen.json').read_text(encoding='utf-8'))['ok'])
                self.assertFalse(engine.temp.exists())
                preview = engine.job / 'preview.mp3'
                preview.write_bytes(b'preview-only')
                with patch.object(engine, 'render', return_value=preview) as render:
                    engine.run(config, 'render', preview=2)
                    render.assert_called_once()
                self.assertEqual(published.read_bytes(), audio)
                push.assert_called_once()
                with patch.object(engine, 'acquire', return_value=engine.job / 'missing.wav'), patch.object(engine, 'prepare', return_value={'segments': []}), patch('studio_publish_icloud.publish_job') as publish:
                    self.assertIsNone(engine.run(config, 'prepare'))
                    publish.assert_not_called()

    def test_publish_failure_keeps_job_successful(self):
        with tempfile.TemporaryDirectory() as root:
            engine, config = self.ready_engine(root)
            mp3 = engine.job / 'output.mp3'
            with patch.object(engine, 'render', return_value=mp3), patch('studio_publish_icloud.publish_job', side_effect=OSError('disk full')):
                self.assertEqual(engine.run(config, 'render'), mp3)
            progress = json.loads((engine.job / 'progress.json').read_text(encoding='utf-8'))
            self.assertEqual(progress['stage'], 'complete')
            self.assertNotIn('disk full', json.dumps(progress))
            status = json.loads((engine.job / 'private-listen.json').read_text(encoding='utf-8'))
            self.assertFalse(status['ok'])
            self.assertIn('disk full', status['error'])


class ServerHookTests(unittest.TestCase):
    def test_only_explicit_managed_full_actions_get_a_publish_target(self):
        with tempfile.TemporaryDirectory() as jobs, tempfile.TemporaryDirectory() as library:
            studio = Studio(jobs)
            job = Path(jobs) / 'abc123'
            job.mkdir()
            with patch.dict(os.environ, {'PRIVATE_LISTEN_LIBRARY': library}):
                full = studio.engine_args(job, {'action': 'render', 'preview': False})
                self.assertEqual(full[full.index('--publish-library') + 1], str(Path(library).resolve()))
                for state in ({'action': 'render', 'preview': True}, {'action': 'prepare'}):
                    self.assertNotIn('--publish-library', studio.engine_args(job, state))
            self.assertFalse((Path(library) / 'library.json').exists())

if __name__ == '__main__':
    unittest.main()
