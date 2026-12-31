import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import shengjian_scroll_gate as gate


class ScrollGateTests(unittest.TestCase):
    sha = 'a' * 40
    results = [(name, 'Passed') for name in sorted(gate.REQUIRED_TEST_IDENTIFIERS)]

    def test_exact_identifiers_and_extra_unit_tests(self):
        self.assertEqual(len(self.results), 23)
        results = self.results + [('Extra/testAdditional', 'Passed')]
        tree = {'testNodes': [{'children': [
            {'nodeType': 'Test Case', 'nodeIdentifier': name + '()', 'result': status}
            for name, status in results]}]}
        with tempfile.TemporaryDirectory() as tmp, patch.object(gate, 'output', return_value=json.dumps(tree)):
            result = gate.evidence(gate.read_cases(Path(tmp)), self.sha)
        self.assertEqual(result['passed_count'], 24)
        self.assertEqual(result['required_missing'], [])
        self.assertEqual(result['source_full_sha'], self.sha)
        self.assertTrue(result['passed'])

    def test_rejects_zero_skipped_failed_missing_and_duplicate(self):
        for results in [[], self.results[:-1] + [('Other/testOther', 'Passed')],
                        self.results + [self.results[0]],
                        self.results + [('Extra/testOther', 'Skipped')],
                        self.results + [('Extra/testOther', 'Failed')]]:
            with self.subTest(last=results[-1:]), self.assertRaises(gate.ScrollGateError):
                gate.evidence(results, self.sha)

    def test_missing_or_broken_result_bundle(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(gate.ScrollGateError):
                gate.read_cases(Path(tmp) / 'missing.xcresult')
            with patch.object(gate, 'output', return_value='{'), self.assertRaises(gate.ScrollGateError):
                gate.read_cases(Path(tmp))

    def test_legacy_result(self):
        case = {'identifier': {'_value': 'Suite/testOne()'}, 'testStatus': {'_value': 'Success'}}
        self.assertEqual(list(gate.cases({'subtests': {'_values': [case]}})), [('Suite/testOne', 'Success')])

    def test_empty_xcresult_stops_official_signing_and_releases_owned_device(self):
        import shengjian_sign_iphoneos as signing

        udid = '12345678-1234-1234-1234-123456789012'
        with tempfile.TemporaryDirectory() as tmp, \
             patch.object(signing, 'require_build_ready', return_value={'head': self.sha}), \
             patch.object(gate.platform, 'system', return_value='Darwin'), \
             patch.object(gate.shutil, 'which', return_value='/usr/bin/xcodebuild'), \
             patch.dict(gate.os.environ, {}, clear=True), \
             patch.object(gate, 'create_simulator', return_value=udid), \
             patch.object(gate, 'output', return_value=self.sha), \
             patch.object(gate, 'read_cases', return_value=[]), \
             patch.object(gate.subprocess, 'run') as run, \
             patch.object(signing, 'run_xcodebuild') as builder:
            out = Path(tmp) / 'package'
            with self.assertRaisesRegex(signing.SignError, 'executed=0'):
                signing.sign_iphoneos(tmp, out, expected_sha=self.sha)
            builder.assert_not_called()
            self.assertFalse(out.exists())
            commands = [call.args[0] for call in run.call_args_list]
            self.assertEqual(commands[1][:2], ['xcodebuild', 'test'])
            self.assertEqual(commands[-2:], [['xcrun', 'simctl', action, udid] for action in ('shutdown', 'delete')])
