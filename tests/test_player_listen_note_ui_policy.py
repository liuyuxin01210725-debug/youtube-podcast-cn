#!/usr/bin/env python3
"""Mirror of iOS PlayerPlaybackPolicy + ListenNoteEditorPolicy probes.

Linux CI has no swiftc; these tables must stay aligned with:
  ios/PrivateListen/PrivateListen/PlayerPlaybackPolicy.swift
  ios/PrivateListen/PrivateListen/ListenNoteEditorPolicy.swift
"""

from __future__ import annotations

import math
from pathlib import Path
import re
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
PLAYER_MODEL_PATH = REPO_ROOT / "ios/PrivateListen/PrivateListen/PlayerModel.swift"


def should_restart_from_beginning(
    current: float,
    duration: float,
    live_clock: float | None = None,
    epsilon: float = 1.0 / 600,
) -> bool:
    if not (math.isfinite(duration) and duration > 0):
        return False
    playhead = live_clock if live_clock is not None and math.isfinite(live_clock) and live_clock >= 0 else current
    return math.isfinite(playhead) and playhead > 0 and playhead >= duration - max(0.0, epsilon)


def playhead_to_persist(observed: float, live_clock: float) -> float:
    fallback = observed if observed >= 0 else 0.0
    if live_clock != live_clock or live_clock < 0:  # NaN or invalid
        return fallback
    if live_clock == 0 and fallback > 0:
        return fallback
    if live_clock < 1 and fallback >= 1:
        return fallback
    return live_clock


def progress_after_seek(target: float, live_clock: float) -> float:
    if target < 0:
        return 0.0
    if target < 1:
        if live_clock >= 0 and live_clock < 1:
            return live_clock
        return target
    return playhead_to_persist(target, live_clock)


def sanitized_seek_landing(raw_clock: float) -> float:
    if math.isfinite(raw_clock) and -0.1 < raw_clock < 0:
        return 0.0
    return raw_clock


def playback_start_anchor(
    preferred: float | None = None,
    live_clock: float = float("nan"),
    fallback: float | None = None,
) -> float | None:
    if preferred is not None and math.isfinite(preferred) and preferred >= 0:
        return preferred
    cleaned = sanitized_seek_landing(live_clock)
    if math.isfinite(cleaned) and cleaned >= 0:
        return cleaned
    if fallback is not None and math.isfinite(fallback) and fallback >= 0:
        return fallback
    return None


def trimmed(text: str) -> str:
    return text.strip()


def should_reveal_end_on_load(text: str) -> bool:
    return bool(trimmed(text))


def should_move_caret_to_end_on_focus(text: str, is_first_focus_after_load: bool) -> bool:
    if not is_first_focus_after_load:
        return False
    return bool(trimmed(text))


class PlayerPlaybackPolicyTests(unittest.TestCase):
    def test_restart_at_exact_end(self):
        self.assertTrue(should_restart_from_beginning(8, 8))

    def test_restart_when_live_clock_at_end(self):
        self.assertTrue(should_restart_from_beginning(7.2, 8, live_clock=8))
        self.assertTrue(should_restart_from_beginning(0, 8, live_clock=8))

    def test_mid_track_does_not_restart(self):
        self.assertFalse(should_restart_from_beginning(3, 8))
        self.assertFalse(should_restart_from_beginning(6.5, 8, epsilon=1))
        self.assertFalse(should_restart_from_beginning(7.5, 8, live_clock=7.5))
        self.assertFalse(should_restart_from_beginning(8, 8, live_clock=0.5))

    def test_subsecond_audio_can_restart(self):
        self.assertTrue(should_restart_from_beginning(0.8, 0.8))

    def test_unknown_duration(self):
        self.assertFalse(should_restart_from_beginning(8, 0))

    def test_seek_to_start_ignores_stale_end_clock(self):
        self.assertEqual(progress_after_seek(0, 8), 0)
        self.assertEqual(progress_after_seek(0, 0.2), 0.2)

    def test_mid_seek_keeps_existing_persist_rules(self):
        self.assertEqual(progress_after_seek(40, 40.1), 40.1)
        self.assertEqual(progress_after_seek(40, 0), 40)

    def test_sanitized_seek_landing(self):
        self.assertEqual(sanitized_seek_landing(-0.05), 0.0)
        self.assertEqual(sanitized_seek_landing(-0.1), -0.1)
        self.assertEqual(sanitized_seek_landing(-0.5), -0.5)
        self.assertEqual(sanitized_seek_landing(12.3), 12.3)
        self.assertTrue(math.isnan(sanitized_seek_landing(float("nan"))))

    def test_playback_start_anchor_priority(self):
        self.assertEqual(playback_start_anchor(250.5, float("nan"), 251.0), 250.5)
        self.assertEqual(playback_start_anchor(None, -0.02, 5.0), 0.0)
        self.assertEqual(playback_start_anchor(None, float("nan"), 12.0), 12.0)
        self.assertIsNone(playback_start_anchor(float("nan"), -1.0, None))


class PlayerModelWiringTests(unittest.TestCase):
    @staticmethod
    def _slice_function(source: str, signature: str) -> str:
        start = source.index(signature)
        match = re.search(r"\n    (?:private |@discardableResult\n    )?func ", source[start + len(signature) :])
        if match:
            return source[start : start + len(signature) + match.start()]
        return source[start:]

    def test_seek_and_checkpoint_wiring(self):
        source = PLAYER_MODEL_PATH.read_text(encoding="utf-8")

        seek_resume = self._slice_function(source, "private func seekToResumePoint(")
        self.assertIn("self.current = landed", seek_resume)
        self.assertIn("self.startPlayback(anchor: landed)", seek_resume)
        self.assertIn("self.podcastProgress.noteTrustedOrigin(landed)", seek_resume)

        seek_to = self._slice_function(source, "func seek(to seconds: Double")
        self.assertIn("self.current = landed", seek_to)
        self.assertIn("self.startPlayback(anchor: landed)", seek_to)
        reset_idx = seek_to.index("self.podcastProgress.reset()")
        origin_idx = seek_to.index("self.podcastProgress.noteTrustedOrigin(landed, fromSeek: true)")
        self.assertLess(reset_idx, origin_idx)

        checkpoint_fn = self._slice_function(source, "func checkpoint(wasPlaying: Bool? = nil, allowNearEndFinish: Bool = false, periodic: Bool = false)")
        self.assertIn("podcastProgress.persistPlayhead(", checkpoint_fn)
        self.assertIn("podcastProgress.shouldFinishNearEnd(playhead: playhead, duration: duration)", checkpoint_fn)
        self.assertNotIn("podcastProgress.observe(", checkpoint_fn)

        ended_fn = self._slice_function(source, "private func handleEnded()")
        self.assertIn("podcastProgress.persistPlayhead(", ended_fn)
        self.assertIn("wasPlaying: true", ended_fn)
        self.assertNotIn("podcastProgress.observe(", ended_fn)
        self.assertIn("onProgress(currentID, current, duration, finishedNearEnd)", checkpoint_fn)
        self.assertIn("onProgress?(currentID, current, duration, true)", ended_fn)

        time_update_fn = self._slice_function(source, "private func handleTimeUpdate()")
        self.assertIn("observeTimeUpdate(seconds: seconds, isPlaying: isPlaying || player.rate > 0)", time_update_fn)


class ListenNoteEditorPolicyTests(unittest.TestCase):
    long_note = (
        "TEST-P0 1 syntheticisolatedlisten-note body\n"
        "appendreproduction\n"
        "TEST-R4-END\n"
        "TEST-PM-1\n"
    )

    def test_reveal_end_on_load(self):
        self.assertTrue(should_reveal_end_on_load(self.long_note))
        self.assertFalse(should_reveal_end_on_load("  \n"))

    def test_first_focus_moves_caret_to_end(self):
        self.assertTrue(
            should_move_caret_to_end_on_focus(self.long_note, is_first_focus_after_load=True)
        )
        self.assertFalse(
            should_move_caret_to_end_on_focus(self.long_note, is_first_focus_after_load=False)
        )
        self.assertFalse(
            should_move_caret_to_end_on_focus("", is_first_focus_after_load=True)
        )


if __name__ == "__main__":
    unittest.main()
