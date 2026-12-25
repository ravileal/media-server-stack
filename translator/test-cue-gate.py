#!/usr/bin/env python3
"""test-cue-gate.py — helper cooperativo da flag live (app.py <-> translate-episode.sh).

A flag `.live-active` no scratch dir sinaliza que ha' um request `/cues` ativo. O script
batch chama `wait_live_flag()` antes de cada cue e pausa enquanto a flag existe e esta'
fresca; mtime antigo (> max_age) e' flag obsoleta de processo morto e nao pode pausar o
batch para sempre. Uso: python3 translator/test-cue-gate.py
"""
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

AQUI = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(AQUI))

import cue_gate  # noqa: E402


class FlagPathTest(unittest.TestCase):
    def test_flag_path_prefers_explicit_env_and_falls_back_to_scratch(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("TRANSLATOR_LIVE_FLAG", None)
            os.environ.pop("TRANSLATOR_SCRATCH_DIR", None)
            self.assertEqual(cue_gate.flag_path(), "/work/.live-active")
            os.environ["TRANSLATOR_SCRATCH_DIR"] = "/scratch"
            self.assertEqual(cue_gate.flag_path(), "/scratch/.live-active")
            self.assertEqual(cue_gate.flag_path("/other"), "/other/.live-active")
            os.environ["TRANSLATOR_LIVE_FLAG"] = "/explicit/.live-active"
            self.assertEqual(cue_gate.flag_path(), "/explicit/.live-active")
            self.assertEqual(cue_gate.flag_path("/other"), "/explicit/.live-active")


class FlagFreshnessTest(unittest.TestCase):
    def test_live_flag_active_requires_fresh_mtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, ".live-active")
            self.assertFalse(cue_gate.live_flag_active(path, now=1000.0))
            pathlib.Path(path).write_text("", encoding="utf-8")
            os.utime(path, (1000.0, 1000.0))
            self.assertTrue(cue_gate.live_flag_active(path, now=1000.0))
            self.assertTrue(cue_gate.live_flag_active(path, now=1004.9))
            self.assertTrue(cue_gate.live_flag_active(path, now=1005.0))
            self.assertFalse(cue_gate.live_flag_active(path, now=1005.1))
            self.assertFalse(cue_gate.live_flag_active(path, now=1010.0, max_age=2.0))

    def test_max_age_env_override_and_invalid_fallback(self):
        with mock.patch.dict(os.environ, {"TRANSLATOR_LIVE_FLAG_MAX_AGE": "1.5"}):
            self.assertEqual(cue_gate.max_age_secs(), 1.5)
        with mock.patch.dict(os.environ, {"TRANSLATOR_LIVE_FLAG_MAX_AGE": "nope"}):
            self.assertEqual(cue_gate.max_age_secs(), cue_gate.DEFAULT_MAX_AGE)
        with mock.patch.dict(os.environ, {"TRANSLATOR_LIVE_FLAG_MAX_AGE": "-3"}):
            self.assertEqual(cue_gate.max_age_secs(), cue_gate.DEFAULT_MAX_AGE)


class WaitLiveFlagTest(unittest.TestCase):
    def test_wait_live_flag_pauses_until_flag_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, ".live-active")
            pathlib.Path(path).write_text("", encoding="utf-8")
            os.utime(path, (1000.0, 1000.0))
            sleeps = []

            def sleep_fn(secs):
                sleeps.append(secs)
                if len(sleeps) >= 2:
                    os.remove(path)

            cue_gate.wait_live_flag(path, max_age=5.0, poll_secs=0.01,
                                    now_fn=lambda: 1001.0, sleep_fn=sleep_fn)
            self.assertEqual(len(sleeps), 2)
            self.assertEqual(sleeps, [0.01, 0.01])

    def test_wait_live_flag_ignores_stale_and_missing_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, ".live-active")
            pathlib.Path(path).write_text("", encoding="utf-8")
            os.utime(path, (1000.0, 1000.0))

            def never_sleep(_secs):
                raise AssertionError("nao deveria dormir para flag obsoleta/ausente")

            cue_gate.wait_live_flag(path, max_age=5.0, now_fn=lambda: 1010.0,
                                    sleep_fn=never_sleep)
            cue_gate.wait_live_flag(os.path.join(tmp, "missing"), max_age=5.0,
                                    now_fn=lambda: 1000.0, sleep_fn=never_sleep)

    def test_wait_live_flag_uses_env_path_when_path_omitted(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, ".live-active")
            pathlib.Path(path).write_text("", encoding="utf-8")
            os.utime(path, (1000.0, 1000.0))
            sleeps = []

            def sleep_fn(secs):
                sleeps.append(secs)
                os.remove(path)

            with mock.patch.dict(os.environ, {"TRANSLATOR_LIVE_FLAG": path}):
                cue_gate.wait_live_flag(max_age=5.0, poll_secs=0.02,
                                        now_fn=lambda: 1001.0, sleep_fn=sleep_fn)
            self.assertEqual(sleeps, [0.02])


if __name__ == "__main__":
    unittest.main(verbosity=2)
