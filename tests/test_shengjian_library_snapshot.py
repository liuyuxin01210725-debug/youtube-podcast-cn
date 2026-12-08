#!/usr/bin/env python3
import hashlib
import json
import os
import shutil
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from shengjian_library_snapshot import SnapshotError, restore, snapshot


def sha256(path):
    digest = hashlib.sha256()
    digest.update(Path(path).read_bytes())
    return digest.hexdigest()


def build_library(root):
    library = root / 'library'
    documents = root / 'documents'
    (library / 'objects').mkdir(parents=True)
    (library / 'episodes' / 'ep-keep').mkdir(parents=True)
    documents.mkdir()
    catalog = {
        'schema': 'private-listen.library.v2',
        'generation': 2,
        'unknown_future_field': {'keep': True},
        'episodes': [{'id': 'ep-keep', 'pending': {'state': 'ready'}, 'revision': 'abc'}],
    }
    (library / 'library.json').write_text(json.dumps(catalog, ensure_ascii=False), encoding='utf-8')
    (library / 'user-state.json').write_text(json.dumps({
        'progress': {'ep-keep': {'seconds': 12.5, 'finished': False}},
        'continueDismissed': [],
        'continueTouched': {'ep-keep': 1},
        'starred': ['ep-keep'],
        'extra_unknown': 7,
    }), encoding='utf-8')
    (library / 'episodes' / 'ep-keep' / 'manifest.json').write_text('{"pointer": "objects/x"}\n', encoding='utf-8')
    (library / 'episodes' / 'ep-keep' / 'output.mp3').write_bytes(b'AUDIO-ORIGINAL')
    (library / 'objects' / 'x.mp3').write_bytes(b'OBJECT-ORIGINAL')
    (documents / 'listen_notes.json').write_text(json.dumps({'ep-keep': {'body': '听后感', 'rev': 3}}, ensure_ascii=False), encoding='utf-8')
    (documents / 'listen_along_notes.json').write_text(json.dumps({
        'schema': 'shengjian.listen_along_notes.v1',
        'schema_version': 1,
        'updated_at': '2026-11-24T00:00:00.000Z',
        'future_doc_ext': {'keep': True},
        'notes': [{
            'id': 'n1',
            'media_key': 'ep-keep',
            'episode_id': 'ep-keep',
            'position_sec': 18.0,
            'text': '听中笔记',
            'created_at': '2026-11-24T00:00:00.000Z',
            'future_note_ext': {'tag': 'keep'},
        }],
    }, ensure_ascii=False), encoding='utf-8')
    (documents / 'book_notes.json').write_text(json.dumps({'b1': 'note'}, ensure_ascii=False), encoding='utf-8')
    (documents / 'book_state.json').write_text(json.dumps({'b1': {'page': 4}}, ensure_ascii=False), encoding='utf-8')
    return library, documents


class SnapshotTests(unittest.TestCase):
    def test_snapshot_skips_audio_and_restore_is_transactional(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            audio_hash = sha256(library / 'objects' / 'x.mp3')
            snap = root / 'snap'
            snapshot(snap, library=library, documents=documents, label='test')
            manifest = json.loads((snap / 'manifest.json').read_text(encoding='utf-8'))
            rels = {item['rel'] for item in manifest['files']}
            self.assertIn('library.json', rels)
            self.assertIn('user-state.json', rels)
            doc_rels = {item['rel'] for item in manifest['files'] if item['root'] == 'documents'}
            self.assertIn('listen_notes.json', doc_rels)
            self.assertIn('listen_along_notes.json', doc_rels)
            self.assertIn('book_notes.json', doc_rels)
            self.assertIn('book_state.json', doc_rels)
            self.assertTrue(any(item['rel'].endswith('manifest.json') for item in manifest['files']))
            self.assertFalse(any(item['rel'].endswith('.mp3') for item in manifest['files']))
            # No hard links back to the live tree.
            live_catalog = library / 'library.json'
            snap_catalog = snap / 'roots' / 'library' / 'library.json'
            self.assertNotEqual(live_catalog.stat().st_ino, snap_catalog.stat().st_ino)

            # Fault: overwrite gen2 with gen1, drop notes, leave audio.
            (library / 'library.json').write_text(json.dumps({
                'schema': 'private-listen.library.v1',
                'generation': 1,
                'episodes': [],
            }), encoding='utf-8')
            (documents / 'listen_notes.json').unlink()
            (documents / 'listen_notes.json').write_text('{}', encoding='utf-8')
            (documents / 'listen_along_notes.json').write_text('{}', encoding='utf-8')
            (library / 'user-state.json').write_text('{"progress": {}}', encoding='utf-8')
            (library / 'objects' / 'x.mp3').write_bytes(b'OBJECT-ORIGINAL')  # still intact

            started = time.perf_counter()
            report = restore(snap, library=library, documents=documents)
            elapsed = report['elapsed_sec']
            wall = time.perf_counter() - started
            restored = json.loads((library / 'library.json').read_text(encoding='utf-8'))
            self.assertEqual(restored['generation'], 2)
            self.assertEqual(restored['unknown_future_field'], {'keep': True})
            notes = json.loads((documents / 'listen_notes.json').read_text(encoding='utf-8'))
            self.assertEqual(notes['ep-keep']['body'], '听后感')
            along = json.loads((documents / 'listen_along_notes.json').read_text(encoding='utf-8'))
            self.assertEqual(along['future_doc_ext'], {'keep': True})
            self.assertEqual(along['notes'][0]['text'], '听中笔记')
            self.assertEqual(along['notes'][0]['future_note_ext'], {'tag': 'keep'})
            state = json.loads((library / 'user-state.json').read_text(encoding='utf-8'))
            self.assertEqual(state['progress']['ep-keep']['seconds'], 12.5)
            self.assertEqual(state['extra_unknown'], 7)
            self.assertEqual((library / 'objects' / 'x.mp3').read_bytes(), b'OBJECT-ORIGINAL')
            self.assertEqual((library / 'episodes' / 'ep-keep' / 'output.mp3').read_bytes(), b'AUDIO-ORIGINAL')
            self.assertEqual(sha256(library / 'objects' / 'x.mp3'), audio_hash)
            self.assertGreaterEqual(elapsed, 0)
            self.assertLess(wall, 30)  # measured, not a 1s promise
            print(f'MEASURED_RESTORE_SEC={elapsed:.6f}')

    def test_snapshot_failure_refuses_and_backup_required(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            dest = root / 'already'
            dest.mkdir()
            with self.assertRaises(SnapshotError):
                snapshot(dest, library=root / 'missing-lib')
            with self.assertRaises(SnapshotError):
                snapshot(root / 'snap')  # no roots

    def test_absent_listen_along_notes_recorded_and_kept_absent_on_restore(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            (documents / 'listen_along_notes.json').unlink()
            snap = root / 'snap'
            snapshot(snap, library=library, documents=documents, label='absent-check')
            manifest = json.loads((snap / 'manifest.json').read_text(encoding='utf-8'))
            self.assertIn('documents:listen_along_notes.json', manifest['absent'])
            self.assertNotIn(
                'listen_along_notes.json',
                {item['rel'] for item in manifest['files'] if item['root'] == 'documents'},
            )

            # Later listen_along_notes.json must not linger after restoring the older snapshot.
            (documents / 'listen_along_notes.json').write_text('{"notes": [{"id": "later"}]}', encoding='utf-8')
            restore(snap, library=library, documents=documents)
            self.assertFalse((documents / 'listen_along_notes.json').exists())

    def test_restore_read_failure_does_not_empty_overwrite_live_files(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            live_along = documents / 'listen_along_notes.json'
            live_notes = documents / 'listen_notes.json'
            original_along = live_along.read_bytes()
            original_notes = live_notes.read_bytes()

            corrupt_snap = root / 'corrupt-snap'
            corrupt_snap.mkdir()
            (corrupt_snap / 'manifest.json').write_text('{broken-json', encoding='utf-8')
            with self.assertRaises(SnapshotError):
                restore(corrupt_snap, library=library, documents=documents)
            self.assertEqual(live_along.read_bytes(), original_along)
            self.assertEqual(live_notes.read_bytes(), original_notes)

            missing_doc_snap = root / 'lib-only-snap'
            snapshot(missing_doc_snap, library=library, label='lib-only')
            with self.assertRaises(SnapshotError):
                restore(missing_doc_snap, library=library, documents=documents)
            self.assertEqual(live_along.read_bytes(), original_along)
            self.assertEqual(live_notes.read_bytes(), original_notes)

    def test_copy_of_real_sanitized_metadata_roundtrip(self):
        env = os.environ.get('SHENGJIAN_SANITIZED_LIBRARY_COPY', '')
        source = Path(env) if env else Path()
        if not env or not source.is_dir():
            self.skipTest('set SHENGJIAN_SANITIZED_LIBRARY_COPY to a local isolated copy')
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            lib_src = source / 'Documents' / '中文播客私人库'
            doc_src = source / 'Documents'
            pref_src = source / 'Library' / 'Preferences'
            if not (lib_src / 'library.json').is_file():
                self.skipTest('sanitized copy has no library.json at the expected Documents path')
            library = root / 'library'
            documents = root / 'documents'
            preferences = root / 'preferences'
            library.mkdir()
            documents.mkdir()
            preferences.mkdir()
            # Metadata only; do not copy objects/audio, do not touch the source tree.
            shutil.copy2(lib_src / 'library.json', library / 'library.json')
            for name in ('user-state.json', 'bookmarks.json', 'insights.json'):
                if (lib_src / name).is_file():
                    shutil.copy2(lib_src / name, library / name)
            for rel_root in ('episodes', 'revisions'):
                if not (lib_src / rel_root).is_dir():
                    continue
                for dirpath, dirnames, filenames in os.walk(lib_src / rel_root, followlinks=False):
                    dirnames[:] = [d for d in dirnames if d != 'objects']
                    rel = Path(dirpath).relative_to(lib_src)
                    (library / rel).mkdir(parents=True, exist_ok=True)
                    for filename in filenames:
                        if Path(filename).suffix.lower() in {'.mp3', '.m4a', '.wav', '.aac', '.caf'}:
                            continue
                        shutil.copy2(Path(dirpath) / filename, library / rel / filename)
            for name in ('listen_notes.json', 'listen_along_notes.json', 'listen_note_insights.json',
                         'book_notes.json', 'book_notes.v1.json',
                         'book_state.json', 'book_state.v1.json'):
                if (doc_src / name).is_file():
                    shutil.copy2(doc_src / name, documents / name)
            if pref_src.is_dir():
                for plist in pref_src.glob('*.plist'):
                    shutil.copy2(plist, preferences / plist.name)
            # Marker audio that must survive restore.
            (library / 'objects').mkdir()
            (library / 'objects' / 'keep.mp3').write_bytes(b'REAL-COPY-AUDIO')
            before = (library / 'library.json').read_text(encoding='utf-8')
            snap = root / 'snap'
            t0 = time.perf_counter()
            snapshot(snap, library=library, documents=documents, preferences=preferences)
            (library / 'library.json').write_text('{"generation": 1}', encoding='utf-8')
            report = restore(snap, library=library, documents=documents, preferences=preferences)
            t1 = time.perf_counter()
            after = json.loads((library / 'library.json').read_text(encoding='utf-8'))
            self.assertNotEqual(after.get('generation'), 1)
            self.assertEqual((library / 'library.json').read_text(encoding='utf-8'), before)
            self.assertEqual((library / 'objects' / 'keep.mp3').read_bytes(), b'REAL-COPY-AUDIO')
            print(f'MEASURED_SANITIZED_METADATA_RESTORE_SEC={report["elapsed_sec"]:.6f}')
            print(f'MEASURED_SANITIZED_METADATA_WALL_SEC={t1 - t0:.6f}')


if __name__ == '__main__':
    unittest.main()


class RestoreDowngradeGateTests(unittest.TestCase):
    """Class 18: snapshot restore must not cover a fuller v2 catalog or delete live library.json."""

    def test_restore_refuses_flat_shrink_snapshot(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            live_before = (library / 'library.json').read_bytes()
            # Build a weaker flat snapshot by hand (2 ids, no v2 fields).
            bad_snap = root / 'bad-snap'
            (bad_snap / 'roots' / 'library').mkdir(parents=True)
            flat = {
                'updated_at': '2026-12-01T00:00:00+00:00',
                'episodes': [{'id': 'ep-keep', 'title': 'only'}],
            }
            # Actually shrink: empty episodes relative to live which has ep-keep —
            # use a different smaller set by removing the only id.
            flat = {'updated_at': '2026-12-01T00:00:00+00:00', 'episodes': []}
            catalog_bytes = (json.dumps(flat, ensure_ascii=False) + '\n').encode('utf-8')
            (bad_snap / 'roots' / 'library' / 'library.json').write_bytes(catalog_bytes)
            digest = hashlib.sha256(catalog_bytes).hexdigest()
            manifest = {
                'roots': {'library': str(library)},
                'files': [{
                    'root': 'library',
                    'rel': 'library.json',
                    'sha256': digest,
                    'symlink': False,
                }],
                'absent': [],
            }
            (bad_snap / 'manifest.json').write_text(json.dumps(manifest), encoding='utf-8')
            with self.assertRaises(SnapshotError):
                restore(bad_snap, library=library)
            self.assertEqual((library / 'library.json').read_bytes(), live_before)

    def test_restore_refuses_missing_snapshot_library_when_live_has_catalog(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            live_before = (library / 'library.json').read_bytes()
            # Snapshot with only iCloud placeholder, no library.json.
            bad_snap = root / 'icloud-snap'
            (bad_snap / 'roots' / 'library').mkdir(parents=True)
            (bad_snap / 'roots' / 'library' / '.library.json.icloud').write_text('placeholder', encoding='utf-8')
            (bad_snap / 'roots' / 'library' / 'user-state.json').write_text('{}', encoding='utf-8')
            user_bytes = (bad_snap / 'roots' / 'library' / 'user-state.json').read_bytes()
            manifest = {
                'roots': {'library': str(library)},
                'files': [{
                    'root': 'library',
                    'rel': 'user-state.json',
                    'sha256': hashlib.sha256(user_bytes).hexdigest(),
                    'symlink': False,
                }],
                'absent': [],
            }
            (bad_snap / 'manifest.json').write_text(json.dumps(manifest), encoding='utf-8')
            with self.assertRaises(SnapshotError):
                restore(bad_snap, library=library)
            self.assertTrue((library / 'library.json').is_file())
            self.assertEqual((library / 'library.json').read_bytes(), live_before)

    def test_in_transaction_rollback_allows_restore_to_start_snapshot(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            snap = root / 'start-snap'
            snapshot(snap, library=library, label='publish_job')
            start_bytes = (library / 'library.json').read_bytes()
            # Simulate mid-publish: richer catalog (extra episode) with higher generation.
            richer = {
                'schema': 'private-listen.library.v2',
                'generation': 99,
                'episodes': [
                    {'id': 'ep-keep', 'pending': {'state': 'ready'}, 'revision': 'abc'},
                    {'id': 'ep-new', 'pending': {'state': 'ready'}, 'revision': 'def'},
                ],
            }
            (library / 'library.json').write_text(json.dumps(richer, ensure_ascii=False), encoding='utf-8')
            # Default restore must refuse (would shrink / gen-regress).
            with self.assertRaises(SnapshotError):
                restore(snap, library=library)
            self.assertEqual(
                json.loads((library / 'library.json').read_text(encoding='utf-8'))['generation'],
                99,
            )
            # Same-lock publish rollback escape hatch restores start snapshot.
            restore(snap, library=library, allow_in_transaction_rollback=True)
            self.assertEqual((library / 'library.json').read_bytes(), start_bytes)


class RestoreSidecarPlaceholderGateTests(unittest.TestCase):
    """Class 19: snapshot restore must not replace live regular sidecars with iCloud placeholders."""

    def _v2_catalog(self, ids, generation=75):
        return {
            'schema': 'private-listen.library.v2',
            'generation': generation,
            'updated_at': '2026-12-01T00:00:00+00:00',
            'episodes': [
                {'id': eid, 'title': eid, 'created_at': '2026-01-01T00:00:00Z', 'pending': {'state': 'ready'}}
                for eid in ids
            ],
        }

    def _write_catalog(self, library, ids, generation=75):
        payload = (json.dumps(self._v2_catalog(ids, generation), ensure_ascii=False) + '\n').encode('utf-8')
        (library / 'library.json').write_bytes(payload)
        return payload

    def test_restore_refuses_transcript_placeholder_over_live_real(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            catalog_bytes = self._write_catalog(library, ['a', 'b'], 75)
            (library / 'episodes' / 'a' / '.transcript_zh.json.icloud').write_bytes(b'placeholder')
            snap = root / 'snap'
            snapshot(snap, library=library, label='during-eviction')
            (library / 'episodes' / 'a' / '.transcript_zh.json.icloud').unlink()
            live_tr = library / 'episodes' / 'a' / 'transcript_zh.json'
            live_tr.write_text('{"timeline":"output.mp3.seconds","text":"成片轴"}', encoding='utf-8')
            live_before = live_tr.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('占位', str(ctx.exception))
            self.assertTrue(live_tr.is_file())
            self.assertEqual(live_tr.read_bytes(), live_before)
            self.assertFalse((library / 'episodes' / 'a' / '.transcript_zh.json.icloud').exists())
            self.assertEqual((library / 'library.json').read_bytes(), catalog_bytes)

    def test_restore_refuses_point_listen_placeholder_over_live_real(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            (library / 'episodes' / 'a' / '.point-listen.json.icloud').write_bytes(b'placeholder')
            snap = root / 'snap'
            snapshot(snap, library=library, label='during-eviction')
            (library / 'episodes' / 'a' / '.point-listen.json.icloud').unlink()
            live_pl = library / 'episodes' / 'a' / 'point-listen.json'
            live_pl.write_text('{"segments":[1,2]}', encoding='utf-8')
            live_before = live_pl.read_bytes()
            with self.assertRaises(SnapshotError):
                restore(snap, library=library)
            self.assertEqual(live_pl.read_bytes(), live_before)

    def test_restore_refuses_extract_placeholder_over_live_real(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            (library / 'episodes' / 'a' / '.extract.json.icloud').write_bytes(b'placeholder')
            snap = root / 'snap'
            snapshot(snap, library=library, label='during-eviction')
            (library / 'episodes' / 'a' / '.extract.json.icloud').unlink()
            live_ex = library / 'episodes' / 'a' / 'extract.json'
            live_ex.write_text('{"status":"ready","summary":"导读"}', encoding='utf-8')
            live_before = live_ex.read_bytes()
            with self.assertRaises(SnapshotError):
                restore(snap, library=library)
            self.assertEqual(live_ex.read_bytes(), live_before)

    def test_publish_rollback_also_refuses_sidecar_placeholder(self):
        """Publish-failure rollback uses allow_in_transaction_rollback; sidecar gate still applies."""
        import studio_publish_icloud as publisher

        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'old-ep').mkdir(parents=True)
            (library / 'episodes' / 'old-ep' / 'output.mp3').write_bytes(b'OLD-AUDIO')
            self._write_catalog(library, ['old-ep'], 75)
            (library / 'episodes' / 'old-ep' / '.transcript_zh.json.icloud').write_bytes(b'ph')
            (library / 'episodes' / 'old-ep' / '.point-listen.json.icloud').write_bytes(b'ph')
            snap = publisher._snapshot_library_or_refuse(library)
            for name in ('.transcript_zh.json.icloud', '.point-listen.json.icloud'):
                (library / 'episodes' / 'old-ep' / name).unlink()
            live_tr = library / 'episodes' / 'old-ep' / 'transcript_zh.json'
            live_pl = library / 'episodes' / 'old-ep' / 'point-listen.json'
            live_tr.write_text('{"timeline":"output.mp3.seconds"}', encoding='utf-8')
            live_pl.write_text('{"segments":[1]}', encoding='utf-8')
            tr_before = live_tr.read_bytes()
            pl_before = live_pl.read_bytes()
            with self.assertRaises(SnapshotError):
                publisher._restore_library_snapshot(snap, library)
            self.assertEqual(live_tr.read_bytes(), tr_before)
            self.assertEqual(live_pl.read_bytes(), pl_before)
            self.assertEqual((library / 'episodes' / 'old-ep' / 'output.mp3').read_bytes(), b'OLD-AUDIO')
            self.assertFalse((library / 'episodes' / 'old-ep' / '.transcript_zh.json.icloud').exists())

    def test_restore_allows_real_sidecar_time_travel(self):
        """Snapshot and live both have real sidecars with different bytes — restore (time travel) is allowed."""
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            old_tr = b'{"timeline":"output.mp3.seconds","rev":"old"}'
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_bytes(old_tr)
            (library / 'episodes' / 'a' / 'point-listen.json').write_text('{"segments":[0]}', encoding='utf-8')
            snap = root / 'snap'
            snapshot(snap, library=library, label='older-real')
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_text(
                '{"timeline":"output.mp3.seconds","rev":"newer"}', encoding='utf-8'
            )
            (library / 'episodes' / 'a' / 'point-listen.json').write_text('{"segments":[9]}', encoding='utf-8')
            report = restore(snap, library=library)
            self.assertTrue(report.get('ok'))
            self.assertEqual((library / 'episodes' / 'a' / 'transcript_zh.json').read_bytes(), old_tr)
            self.assertEqual(
                (library / 'episodes' / 'a' / 'point-listen.json').read_text(encoding='utf-8'),
                '{"segments":[0]}',
            )

    def test_absent_listen_along_notes_still_kept_absent_on_restore(self):
        """Class 19 must not change design-intent time travel for Documents listen_along_notes."""
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library, documents = build_library(root)
            (documents / 'listen_along_notes.json').unlink()
            snap = root / 'snap'
            snapshot(snap, library=library, documents=documents, label='no-along')
            (documents / 'listen_along_notes.json').write_text(
                '{"notes": [{"id": "later"}]}', encoding='utf-8'
            )
            restore(snap, library=library, documents=documents)
            self.assertFalse((documents / 'listen_along_notes.json').exists())


class RestoreEmptySidecarGateTests(unittest.TestCase):
    """Class 20: snapshot restore must not replace non-empty live sidecars with empty files."""

    def _v2_catalog(self, ids, generation=75):
        return {
            'schema': 'private-listen.library.v2',
            'generation': generation,
            'updated_at': '2026-12-01T00:00:00+00:00',
            'episodes': [
                {'id': eid, 'title': eid, 'created_at': '2026-01-01T00:00:00Z', 'pending': {'state': 'ready'}}
                for eid in ids
            ],
        }

    def _write_catalog(self, library, ids, generation=75):
        payload = (json.dumps(self._v2_catalog(ids, generation), ensure_ascii=False) + '\n').encode('utf-8')
        (library / 'library.json').write_bytes(payload)
        return payload

    def test_restore_refuses_empty_transcript_over_live_nonempty(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            catalog_bytes = self._write_catalog(library, ['a', 'b'], 75)
            live_tr = library / 'episodes' / 'a' / 'transcript_zh.json'
            live_tr.write_text(
                '{"timeline":"output.mp3.seconds","segments":[{"id":"s1","zh":"第一段中文译稿内容足够长","t_start":0,"t_end":1}]}',
                encoding='utf-8',
            )
            snap = root / 'snap'
            snapshot(snap, library=library, label='with-transcript')
            for path in (snap / 'roots').rglob('transcript_zh.json'):
                path.write_bytes(b'')
            live_before = live_tr.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('空文件', str(ctx.exception))
            self.assertEqual(live_tr.read_bytes(), live_before)
            self.assertEqual((library / 'library.json').read_bytes(), catalog_bytes)

    def test_restore_refuses_empty_point_listen_over_live_nonempty(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            live_pl = library / 'episodes' / 'a' / 'point-listen.json'
            live_pl.write_text('{"schema_version":1,"viewpoints":[{"id":"v1"}]}', encoding='utf-8')
            snap = root / 'snap'
            snapshot(snap, library=library, label='with-pl')
            for path in (snap / 'roots').rglob('point-listen.json'):
                path.write_bytes(b'')
            live_before = live_pl.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('空文件', str(ctx.exception))
            self.assertEqual(live_pl.read_bytes(), live_before)

    def test_restore_refuses_empty_extract_over_live_nonempty(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            live_ex = library / 'episodes' / 'a' / 'extract.json'
            live_ex.write_text('{"status":"ready","mode":"deep","summary":"导读"}', encoding='utf-8')
            snap = root / 'snap'
            snapshot(snap, library=library, label='with-extract')
            for path in (snap / 'roots').rglob('extract.json'):
                path.write_bytes(b'')
            live_before = live_ex.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('空文件', str(ctx.exception))
            self.assertEqual(live_ex.read_bytes(), live_before)

    def test_publish_rollback_also_refuses_empty_sidecar(self):
        import studio_publish_icloud as publisher

        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'old-ep').mkdir(parents=True)
            (library / 'episodes' / 'old-ep' / 'output.mp3').write_bytes(b'OLD-AUDIO')
            self._write_catalog(library, ['old-ep'], 75)
            live_tr = library / 'episodes' / 'old-ep' / 'transcript_zh.json'
            live_pl = library / 'episodes' / 'old-ep' / 'point-listen.json'
            live_tr.write_text('{"timeline":"output.mp3.seconds","text":"成片轴"}', encoding='utf-8')
            live_pl.write_text('{"segments":[1]}', encoding='utf-8')
            snap = publisher._snapshot_library_or_refuse(library)
            for name in ('transcript_zh.json', 'point-listen.json'):
                for path in Path(snap).rglob(name):
                    if 'roots' in path.parts:
                        path.write_bytes(b'')
            tr_before = live_tr.read_bytes()
            pl_before = live_pl.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                publisher._restore_library_snapshot(snap, library)
            self.assertIn('空文件', str(ctx.exception))
            self.assertEqual(live_tr.read_bytes(), tr_before)
            self.assertEqual(live_pl.read_bytes(), pl_before)
            self.assertEqual((library / 'episodes' / 'old-ep' / 'output.mp3').read_bytes(), b'OLD-AUDIO')

    def test_restore_allows_nonempty_to_nonempty_time_travel(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            old_tr = b'{"timeline":"output.mp3.seconds","rev":"old"}'
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_bytes(old_tr)
            snap = root / 'snap'
            snapshot(snap, library=library, label='older-nonempty')
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_text(
                '{"timeline":"output.mp3.seconds","rev":"newer-longer"}', encoding='utf-8'
            )
            report = restore(snap, library=library)
            self.assertTrue(report.get('ok'))
            self.assertEqual((library / 'episodes' / 'a' / 'transcript_zh.json').read_bytes(), old_tr)


class RestoreManifestIntegrityGateTests(unittest.TestCase):
    """Class 21: snapshot restore must match its own manifest fingerprints."""

    def _v2_catalog(self, ids, generation=75):
        return {
            'schema': 'private-listen.library.v2',
            'generation': generation,
            'updated_at': '2026-12-01T00:00:00+00:00',
            'episodes': [
                {'id': eid, 'title': eid, 'created_at': '2026-01-01T00:00:00Z', 'pending': {'state': 'ready'}}
                for eid in ids
            ],
        }

    def _write_catalog(self, library, ids, generation=75):
        payload = (json.dumps(self._v2_catalog(ids, generation), ensure_ascii=False) + '\n').encode('utf-8')
        (library / 'library.json').write_bytes(payload)
        return payload

    def test_restore_refuses_truncated_transcript_mismatch(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            catalog_bytes = self._write_catalog(library, ['a', 'b'], 75)
            live_tr = library / 'episodes' / 'a' / 'transcript_zh.json'
            live_tr.write_text(
                '{"timeline":"output.mp3.seconds","segments":[{"id":"s1","zh":"第一段中文译稿内容足够长","t_start":0,"t_end":1}]}',
                encoding='utf-8',
            )
            snap = root / 'snap'
            snapshot(snap, library=library, label='with-transcript')
            for path in (snap / 'roots').rglob('transcript_zh.json'):
                data = path.read_bytes()
                path.write_bytes(data[: max(1, len(data) // 2)])
            live_before = live_tr.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            msg = str(ctx.exception)
            self.assertTrue('manifest' in msg or '不符' in msg)
            self.assertEqual(live_tr.read_bytes(), live_before)
            self.assertEqual((library / 'library.json').read_bytes(), catalog_bytes)

    def test_restore_refuses_deleted_point_listen_still_in_manifest(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            live_pl = library / 'episodes' / 'a' / 'point-listen.json'
            live_ex = library / 'episodes' / 'a' / 'extract.json'
            live_pl.write_text('{"schema_version":1,"viewpoints":[{"id":"v1"}]}', encoding='utf-8')
            live_ex.write_text('{"status":"ready","mode":"deep","summary":"导读"}', encoding='utf-8')
            snap = root / 'snap'
            snapshot(snap, library=library, label='with-pl-ex')
            for name in ('point-listen.json', 'extract.json'):
                for path in (snap / 'roots').rglob(name):
                    path.unlink()
            pl_before = live_pl.read_bytes()
            ex_before = live_ex.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('拒绝恢复', str(ctx.exception))
            self.assertEqual(live_pl.read_bytes(), pl_before)
            self.assertEqual(live_ex.read_bytes(), ex_before)

    def test_restore_refuses_sidecar_swapped_for_symlink(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            live_tr = library / 'episodes' / 'a' / 'transcript_zh.json'
            live_tr.write_text('{"timeline":"output.mp3.seconds","text":"成片轴"}', encoding='utf-8')
            snap = root / 'snap'
            snapshot(snap, library=library, label='with-tr')
            for path in (snap / 'roots').rglob('transcript_zh.json'):
                path.unlink()
                path.symlink_to('missing-target-does-not-exist')
            live_before = live_tr.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('拒绝恢复', str(ctx.exception))
            self.assertEqual(live_tr.read_bytes(), live_before)
            self.assertTrue(live_tr.is_file() and not live_tr.is_symlink())

    def test_restore_refuses_documents_root_lost_while_manifest_records(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            documents = root / 'documents'
            (library / 'episodes' / 'a').mkdir(parents=True)
            documents.mkdir()
            self._write_catalog(library, ['a'], 75)
            (documents / 'listen_notes.json').write_text(
                json.dumps({'a': {'body': '听后感'}}, ensure_ascii=False), encoding='utf-8'
            )
            (documents / 'user-state.json').write_text(
                json.dumps({'progress': {'a': {'seconds': 1}}}, ensure_ascii=False), encoding='utf-8'
            )
            snap = root / 'snap'
            snapshot(snap, library=library, documents=documents, label='with-docs')
            shutil.rmtree(snap / 'roots' / 'documents')
            notes_before = (documents / 'listen_notes.json').read_bytes()
            state_before = (documents / 'user-state.json').read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library, documents=documents)
            self.assertIn('拒绝恢复', str(ctx.exception))
            self.assertEqual((documents / 'listen_notes.json').read_bytes(), notes_before)
            self.assertEqual((documents / 'user-state.json').read_bytes(), state_before)

    def test_restore_refuses_extra_file_not_in_manifest(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'a').mkdir(parents=True)
            self._write_catalog(library, ['a'], 75)
            # Snapshot without extract; later live has real extract, snap sprouts unrecorded {}.
            snap = root / 'snap'
            snapshot(snap, library=library, label='no-extra')
            live_ex = library / 'episodes' / 'a' / 'extract.json'
            live_ex.write_text('{"status":"ready","mode":"deep","summary":"真导读"}', encoding='utf-8')
            extra = snap / 'roots' / 'library' / 'episodes' / 'a' / 'extract.json'
            extra.parent.mkdir(parents=True, exist_ok=True)
            extra.write_text('{}', encoding='utf-8')
            live_before = live_ex.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                restore(snap, library=library)
            self.assertIn('未记录', str(ctx.exception))
            self.assertEqual(live_ex.read_bytes(), live_before)

    def test_publish_rollback_also_refuses_manifest_mismatch(self):
        import studio_publish_icloud as publisher

        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            (library / 'episodes' / 'old-ep').mkdir(parents=True)
            (library / 'episodes' / 'old-ep' / 'output.mp3').write_bytes(b'OLD-AUDIO')
            self._write_catalog(library, ['old-ep'], 75)
            live_tr = library / 'episodes' / 'old-ep' / 'transcript_zh.json'
            live_pl = library / 'episodes' / 'old-ep' / 'point-listen.json'
            live_tr.write_text('{"timeline":"output.mp3.seconds","text":"成片轴"}', encoding='utf-8')
            live_pl.write_text('{"segments":[1]}', encoding='utf-8')
            snap = publisher._snapshot_library_or_refuse(library)
            for path in Path(snap).rglob('point-listen.json'):
                if 'roots' in path.parts:
                    path.unlink()
            for path in Path(snap).rglob('transcript_zh.json'):
                if 'roots' in path.parts:
                    data = path.read_bytes()
                    path.write_bytes(data[:10])
            tr_before = live_tr.read_bytes()
            pl_before = live_pl.read_bytes()
            with self.assertRaises(SnapshotError) as ctx:
                publisher._restore_library_snapshot(snap, library)
            self.assertIn('拒绝恢复', str(ctx.exception))
            self.assertEqual(live_tr.read_bytes(), tr_before)
            self.assertEqual(live_pl.read_bytes(), pl_before)
            self.assertEqual((library / 'episodes' / 'old-ep' / 'output.mp3').read_bytes(), b'OLD-AUDIO')

    def test_restore_allows_intact_snapshot(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            documents = root / 'documents'
            (library / 'episodes' / 'a').mkdir(parents=True)
            documents.mkdir()
            self._write_catalog(library, ['a'], 75)
            tr = b'{"timeline":"output.mp3.seconds","rev":"ok"}'
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_bytes(tr)
            (documents / 'listen_notes.json').write_text('{"a":{"body":"听后感"}}', encoding='utf-8')
            snap = root / 'snap'
            snapshot(snap, library=library, documents=documents, label='intact')
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_bytes(b'{"rev":"newer"}')
            report = restore(snap, library=library, documents=documents)
            self.assertTrue(report.get('ok'))
            self.assertEqual((library / 'episodes' / 'a' / 'transcript_zh.json').read_bytes(), tr)

    def test_restore_allows_designed_absent_time_travel(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            library = root / 'library'
            documents = root / 'documents'
            (library / 'episodes' / 'a').mkdir(parents=True)
            documents.mkdir()
            self._write_catalog(library, ['a'], 75)
            snap = root / 'snap'
            # No transcript / no listen_notes at snapshot time.
            snapshot(snap, library=library, documents=documents, label='absent')
            (library / 'episodes' / 'a' / 'transcript_zh.json').write_text(
                '{"timeline":"output.mp3.seconds","rev":"later"}', encoding='utf-8'
            )
            (documents / 'listen_notes.json').write_text('{"a":{"body":"后来写的"}}', encoding='utf-8')
            report = restore(snap, library=library, documents=documents)
            self.assertTrue(report.get('ok'))
            self.assertFalse((library / 'episodes' / 'a' / 'transcript_zh.json').exists())
            self.assertFalse((documents / 'listen_notes.json').exists())
