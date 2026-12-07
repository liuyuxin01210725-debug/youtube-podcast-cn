"""Run the App's shared sentence-binding vectors through the production finder."""

import json
from pathlib import Path
import unittest

from scripts.studio_sidecars import (
    _collect_qualified_point_listen_rows,
    find_unbound_first_publish_point_listen_rows,
)


class PointListenSentenceVectorTests(unittest.TestCase):
    def test_shared_vectors(self):
        path = Path(__file__).resolve().parents[1] / 'fixtures/point-listen/point-listen-sentence-vectors.json'
        vectors = json.loads(path.read_text(encoding='utf-8'))
        self.assertTrue(vectors)
        packet = {
            'packet_id': 'sentence-packet',
            'work_id': 'sentence-episode',
            'mode': 'manual',
            'status': 'ready',
            'claims': [{'id': 'claim', 'status': 'confirmed', 'text': '句轴核对测试观点标题'}],
        }
        for vector in vectors:
            with self.subTest(vector=vector['id']):
                row = {
                    'id': vector['id'],
                    'viewpoint_text': '句轴核对测试观点标题',
                    'span': vector['span'],
                    't_start': vector['start'],
                    't_end': vector['end'],
                    'source_kind': 'claim',
                    'source_point_id': 'claim',
                }
                index = {'packet_id': packet['packet_id'], 'viewpoints': [row]}
                self.assertEqual(_collect_qualified_point_listen_rows(index, packet, 90), [row])
                unbound = find_unbound_first_publish_point_listen_rows(
                    index, episode_id=packet['work_id'], duration_sec=90, extract_packets=[packet],
                    transcript_summary={'lines': [
                        {'display_text': line['text'], 't_start': line['start'], 't_end': line['end']}
                        for line in vector['lines']
                    ]},
                )
                if vector['bound']:
                    self.assertEqual(unbound, [])
                else:
                    self.assertEqual(len(unbound), 1)
                    self.assertTrue(unbound[0].startswith(f"{row['id']}:"))
