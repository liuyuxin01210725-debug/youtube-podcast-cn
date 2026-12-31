#!/usr/bin/env python3
"""Run the isolated 声间 scroll regressions and verify each XCTest identifier."""
import argparse
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

SCHEME = 'PrivateListenUnitTests'
SUITES = ('ScrollSmoothnessP1Tests', 'ScrollAntiRegressTests')
REQUIRED_TEST_IDENTIFIERS = frozenset("""
ScrollSmoothnessP1Tests/testT1BadgeCountsLegacyFallbackAndInvalidBindings
ScrollSmoothnessP1Tests/testT1KinMiniDuplicateDestinations
ScrollSmoothnessP1Tests/testT2ColdWarmTimerAndReplacementHashes
ScrollSmoothnessP1Tests/testT2LegacyCompanionStampAndNegativeCache
ScrollSmoothnessP1Tests/testT3IsolationRevocationAndConcurrentReload
ScrollSmoothnessP1Tests/testT4OrderedChannelsManualFailuresAndExitLatency
ScrollSmoothnessP1Tests/testT5ShortExitColdRecoveryPeriodicAndClip
ScrollSmoothnessP1Tests/testT5ReplayDismissAndSameAudioAlias
ScrollSmoothnessP1Tests/testT6PeriodicCostAndClock
ScrollSmoothnessP1Tests/testT6RouteAndVerificationState
ScrollSmoothnessP1Tests/testT7VisibilityAndMeasuredClearance
ScrollSmoothnessP1Tests/testT8HostedRowsWeakSignalsAndReadingContext
ScrollSmoothnessP1Tests/testT8RealCaptionsPaneSwitch
ScrollSmoothnessP1Tests/testT9ScrollIntentSeekTicketsAndAlignment
ScrollSmoothnessP1Tests/testT9BridgeSpeedAndTabReturn
ScrollSmoothnessP1Tests/testT10GuideRealWidthAndSnapshotIdentity
ScrollAntiRegressTests/testAR1IngestBackgroundStrictVerificationAndCorruptionRejection
ScrollAntiRegressTests/testAR2NewEpisodeImmediateBadgeWithoutRehashingWarmLibrary
ScrollAntiRegressTests/testAR3ColdBadgeBatchPersistenceSurvivesInterruption
ScrollAntiRegressTests/testAR4RemainingPathsZeroMainThreadHash
ScrollAntiRegressTests/testAR5LongTranscriptPointListenPruningEquivalenceAndCount
ScrollAntiRegressTests/testAR6AsyncReloadStaleDropAndFullFieldDiff
ScrollAntiRegressTests/testAR7LargeLibraryPeriodicProgressAndSanitizedCopyMerge
""".split())


class ScrollGateError(RuntimeError):
    pass


def output(*cmd, cwd=None):
    return subprocess.check_output(cmd, cwd=cwd, text=True).strip()


def cases(node, suite=None):
    """Read test leaves, never aggregate suite counts. Also accept legacy typed xcresult trees."""
    if isinstance(node, list):
        for child in node:
            yield from cases(child, suite)
    if not isinstance(node, dict):
        return

    def field(key):
        value = node.get(key)
        return value.get('_value') if isinstance(value, dict) else value

    if field('nodeType') == 'Test Suite':
        suite = field('name')
    if field('nodeType') == 'Test Case' or 'testStatus' in node:
        identifier = field('nodeIdentifier') or field('identifier') or field('name')
        if not isinstance(identifier, str):
            raise ScrollGateError('无法识别用例标识')
        parts = identifier.removesuffix('()').split('/')
        if len(parts) == 1 and suite:
            parts.insert(0, suite)
        yield '/'.join(parts[-2:]), field('result') or field('testStatus')
        return
    for child in node.values():
        yield from cases(child, suite)


def read_cases(bundle):
    if not bundle.is_dir():
        raise ScrollGateError('缺少 xcresult')
    try:
        try:
            raw = output('xcrun', 'xcresulttool', 'get', 'test-results', 'tests',
                         '--path', str(bundle), '--format', 'json')
        except subprocess.CalledProcessError:
            cmd = ['xcrun', 'xcresulttool', 'get', '--path', str(bundle), '--format', 'json']
            root = json.loads(output(*cmd))
            actions = root['actions']['_values']
            return [item for action in actions
                    for item in cases(json.loads(output(*cmd, '--id', action['actionResult']['testsRef']['id']['_value'])))]
        return list(cases(json.loads(raw)))
    except (ValueError, TypeError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        raise ScrollGateError(f'xcresult 不可读: {exc}') from exc


def evidence(results, sha):
    passed = {name for name, status in results if status in ('Passed', 'Success')}
    skipped = sum(status == 'Skipped' for _, status in results)
    failed = sum(status not in ('Skipped', 'Passed', 'Success') for _, status in results)
    missing = sorted(REQUIRED_TEST_IDENTIFIERS - passed)
    if not results or failed or skipped or missing or len(passed) != len(results):
        raise ScrollGateError(f'executed={len(results)}, unique_passed={len(passed)}, failed={failed}, '
                              f'skipped={skipped}, required_missing={missing}')
    return dict(passed=True, source_full_sha=sha, scheme=SCHEME, executed=len(results),
                passed_count=len(passed), failed=0, skipped=0,
                required_count=len(REQUIRED_TEST_IDENTIFIERS), required_missing=[],
                measured_at=datetime.now(ZoneInfo('Asia/Shanghai')).isoformat())


def create_simulator():
    runtimes = json.loads(output('xcrun', 'simctl', 'list', 'runtimes', 'available', '-j'))['runtimes']
    ios = [r for r in runtimes if '.SimRuntime.iOS-' in r['identifier'] and r['isAvailable']]
    if not ios:
        raise ScrollGateError('没有可用的 iOS 模拟器运行时')
    runtime = max(ios, key=lambda r: tuple(map(int, r['version'].split('.'))))
    types = json.loads(output('xcrun', 'simctl', 'list', 'devicetypes', '-j'))['devicetypes']
    version = sum(int(n) << shift for n, shift in zip(runtime['version'].split('.'), (16, 8, 0)))
    device = next((d for d in types if d['name'].startswith('iPhone ')
                   and d['minRuntimeVersion'] <= version <= d['maxRuntimeVersion']), None)
    if not device:
        raise ScrollGateError('没有兼容的 iPhone 模拟器')
    return output('xcrun', 'simctl', 'create', f'Shengjian-ScrollGate-{os.getpid()}',
                  device['identifier'], runtime['identifier'])


def require_scroll_gate(*, repo, expected_sha=None, simulator_udid=None, all_unit_tests=False):
    if platform.system() != 'Darwin' or not shutil.which('xcodebuild'):
        raise ScrollGateError('需要 macOS 和 Xcode')
    try:
        sha = output('git', 'rev-parse', 'HEAD', cwd=repo)
        if expected_sha is not None and sha != expected_sha:
            raise ScrollGateError('源码 SHA 与签包目标不匹配')
        supplied = simulator_udid or os.environ.get('SHENGJIAN_SIM_UDID')
        udid = supplied or create_simulator()
        if not re.fullmatch(r'[\da-fA-F]{8}-(?:[\da-fA-F]{4}-){3}[\da-fA-F]{12}', udid):
            raise ScrollGateError('模拟器 UDID 无效')
        try:
            print(f'模拟器 {udid}（待真机冒烟）', flush=True)
            if not supplied:
                subprocess.run(['xcrun', 'simctl', 'bootstatus', udid, '-b'], check=True)
            with tempfile.TemporaryDirectory(prefix='shengjian-scroll-') as directory:
                bundle = Path(directory) / 'scroll-gate.xcresult'
                cmd = ['xcodebuild', 'test', '-project', 'ios/PrivateListen/PrivateListen.xcodeproj',
                       '-scheme', SCHEME, '-destination', f'platform=iOS Simulator,id={udid}',
                       '-parallel-testing-enabled', 'NO', '-derivedDataPath', str(Path(directory) / 'DerivedData'),
                       '-resultBundlePath', str(bundle)]
                if not all_unit_tests:
                    cmd.extend(f'-only-testing:{SCHEME}/{suite}' for suite in SUITES)
                env = os.environ.copy()
                key = 'SHENGJIAN_SANITIZED_LIBRARY_DIR'
                if key in env:
                    path = Path(env[key]).resolve()
                    if not env[key] or not (path / 'library.json').is_file():
                        raise ScrollGateError('脱敏库目录缺失或不可读')
                    env['TEST_RUNNER_' + key] = str(path)
                if key in env:
                    # A runner that loses the environment must never pass on synthetic data.
                    completed = subprocess.run(cmd, cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                    sys.stdout.buffer.write(completed.stdout)
                    completed.check_returncode()
                    if b'AR7 sanitized merge ' not in completed.stdout:
                        raise ScrollGateError('未收到 AR7 脱敏并集执行证据')
                else:
                    subprocess.run(cmd, cwd=repo, check=True, env=env)
                result = evidence(read_cases(bundle), sha)
                if output('git', 'rev-parse', 'HEAD', cwd=repo) != sha:
                    raise ScrollGateError('测试期间源码 SHA 发生变化')
                return result
        finally:
            if not supplied:
                subprocess.run(['xcrun', 'simctl', 'shutdown', udid], check=False)
                subprocess.run(['xcrun', 'simctl', 'delete', udid], check=True)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        raise ScrollGateError(str(exc)) from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cwd', default='.')
    parser.add_argument('--simulator-udid', '--reuse-simulator')
    parser.add_argument('--all-unit-tests', action='store_true')
    args = parser.parse_args()
    try:
        print(json.dumps(require_scroll_gate(repo=args.cwd, simulator_udid=args.simulator_udid,
                                             all_unit_tests=args.all_unit_tests)))
    except ScrollGateError as exc:
        print(f'FAIL 滑动回归门禁: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
