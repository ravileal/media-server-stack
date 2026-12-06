#!/usr/bin/env python3
"""test-ffprobe-env.py — translator usa FFPROBE_BIN externo (stdlib, sem framework)."""
import contextlib
import os
import subprocess
import sys
import unittest
from unittest import mock

AQUI = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, AQUI)

import app as app_mod  # noqa: E402


@contextlib.contextmanager
def binary_env(**values):
    saved = {"FFPROBE_BIN": os.environ.get("FFPROBE_BIN")}
    os.environ.pop("FFPROBE_BIN", None)
    os.environ.update(values)
    try:
        yield
    finally:
        os.environ.pop("FFPROBE_BIN", None)
        if saved["FFPROBE_BIN"] is not None:
            os.environ["FFPROBE_BIN"] = saved["FFPROBE_BIN"]


class FfprobeEnvTest(unittest.TestCase):
    def setUp(self):
        self._log = app_mod.log
        app_mod.log = lambda msg: None

    def tearDown(self):
        app_mod.log = self._log

    def _probe_argv(self):
        fake_out = "eng\n"
        result = subprocess.CompletedProcess([], 0, fake_out, "")
        with mock.patch.object(app_mod.subprocess, "run", return_value=result) as run:
            langs = app_mod.langs_subtitle("/tmp/episode.mkv")
        self.assertEqual(langs, ["eng"], "o probe deve rodar de fato")
        return run.call_args[0][0]

    def test_ffprobe_uses_env_override(self):
        with binary_env(FFPROBE_BIN="/opt/ffmpeg/ffprobe"):
            argv = self._probe_argv()
        self.assertEqual(argv[0], "/opt/ffmpeg/ffprobe")

    def test_ffprobe_falls_back_to_path(self):
        with binary_env():
            argv = self._probe_argv()
        self.assertEqual(argv[0], "ffprobe")

    def test_empty_env_value_falls_back_to_path(self):
        with binary_env(FFPROBE_BIN=""):
            argv = self._probe_argv()
        self.assertEqual(argv[0], "ffprobe")

    def test_helper_reads_env_at_call_time(self):
        with binary_env():
            self.assertEqual(app_mod.ffprobe_bin(), "ffprobe")
        with binary_env(FFPROBE_BIN="/opt/ffmpeg/ffprobe"):
            self.assertEqual(app_mod.ffprobe_bin(), "/opt/ffmpeg/ffprobe")

    def test_no_literal_ffprobe_argv_outside_helper(self):
        with open(app_mod.__file__, "r", encoding="utf-8") as fh:
            lines = fh.readlines()
        literals = [
            "%d: %s" % (number, line.rstrip())
            for number, line in enumerate(lines, 1)
            if ('"ffprobe",' in line or '"ffprobe"]' in line or '["ffprobe"' in line)
        ]
        self.assertEqual(literals, [], "literal ffprobe argv left at: %s" % literals)


if __name__ == "__main__":
    unittest.main(verbosity=2)
