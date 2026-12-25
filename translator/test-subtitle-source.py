#!/usr/bin/env python3
"""test-subtitle-source.py — regras de selecao/validacao da legenda fonte (stdlib unittest).

Uso: python3 translator/test-subtitle-source.py
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

AQUI = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(AQUI))

import subtitle_source as ss  # noqa: E402


def stream(index, codec="subrip", lang="eng", title="", default=False, forced=False, **extra):
    tags = {}
    if lang is not None:
        tags["language"] = lang
    if title:
        tags["title"] = title
    disposition = {"default": int(bool(default)), "forced": int(bool(forced))}
    out = {"index": index, "codec_type": "subtitle", "codec_name": codec,
           "tags": tags, "disposition": disposition}
    out.update(extra)
    return out


def video_streams():
    return [
        {"index": 0, "codec_type": "video", "codec_name": "h264"},
        {"index": 1, "codec_type": "audio", "codec_name": "aac", "tags": {"language": "jpn"}},
    ]


class DbzCaseTest(unittest.TestCase):
    def test_dbz_basic_subtitles_wins(self):
        streams = video_streams() + [
            stream(2, lang="eng", title="Dubtitles"),
            stream(3, lang="eng", title="Stylized Subtitles"),
            stream(4, lang="eng", title="Songs/Signs/NEPs"),
            stream(5, lang="eng", title="Basic Subtitles"),
        ]
        res = ss.candidates(streams, "/animes/dbz/s02e01.mkv")
        self.assertEqual(res["status"], "candidates")
        cands = res["candidates"]
        self.assertTrue(cands)
        self.assertEqual(cands[0]["title"], "Basic Subtitles")
        self.assertEqual(cands[0]["stream_index"], 5)
        self.assertEqual(cands[0]["kind"], "embedded")
        # Songs/Signs/NEPs fica por ultimo (ou nem aparece)
        idx = [c["title"] for c in cands].index("Songs/Signs/NEPs") if \
            "Songs/Signs/NEPs" in [c["title"] for c in cands] else len(cands) - 1
        self.assertEqual(idx, len(cands) - 1)

    def test_score_basic_beats_dubtitles_and_stylized(self):
        basic = stream(5, lang="eng", title="Basic Subtitles")
        dub = stream(2, lang="eng", title="Dubtitles")
        styled = stream(3, lang="eng", title="Stylized Subtitles")
        signs = stream(4, lang="eng", title="Songs/Signs/NEPs")
        self.assertGreater(ss.score_track(basic), ss.score_track(dub))
        self.assertGreater(ss.score_track(basic), ss.score_track(styled))
        self.assertGreater(ss.score_track(basic), ss.score_track(signs))

    def test_title_word_matching_not_substring(self):
        # "english" contem "eng" mas o match e' por palavra; nao pode pontuar
        # como se "stylized" contivesse "styled" ou "op" dentro de "opening".
        a = ss.score_track(stream(2, lang="und", title="Opening"))
        b = ss.score_track(stream(3, lang="und", title="Op"))
        self.assertEqual(a, b)


class IsPortugueseTest(unittest.TestCase):
    def test_accepts_portuguese_variants(self):
        for lang in ("por", "pt", "pt-br", "ptbr", "pob", "pb", "bra",
                     "portuguese", "brazil", "Portuguese", "PT-BR"):
            self.assertTrue(ss.is_portuguese(lang), lang)

    def test_accepts_portuguese_in_title(self):
        self.assertTrue(ss.is_portuguese(None, "Português (BR)"))
        self.assertTrue(ss.is_portuguese("eng", "Brasil"))
        self.assertTrue(ss.is_portuguese("und", "portugues"))

    def test_rejects_english(self):
        self.assertFalse(ss.is_portuguese("eng"))
        self.assertFalse(ss.is_portuguese("en"))
        self.assertFalse(ss.is_portuguese("eng", "English"))
        self.assertFalse(ss.is_portuguese(None, None))


class IsTextCodecTest(unittest.TestCase):
    def test_accepts_text_codecs(self):
        for codec in ("subrip", "ass", "ssa", "mov_text", "webvtt", "text"):
            self.assertTrue(ss.is_text_codec(codec), codec)

    def test_rejects_image_codecs(self):
        for codec in ("hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "bin_data"):
            self.assertFalse(ss.is_text_codec(codec), codec)
        self.assertFalse(ss.is_text_codec(None))


class ScoreTrackTest(unittest.TestCase):
    def test_forced_is_discarded(self):
        streams = video_streams() + [
            stream(2, lang="eng", title="Basic Subtitles", forced=True),
        ]
        res = ss.candidates(streams, "/animes/x/e01.mkv")
        self.assertEqual(res["status"], "none")
        self.assertIn("detail", res)

    def test_default_disposition_sums_two(self):
        plain = stream(2, lang="eng", title="Subtitles")
        default = stream(2, lang="eng", title="Subtitles", default=True)
        self.assertEqual(ss.score_track(default) - ss.score_track(plain), 2)

    def test_tie_breaks_by_nb_cues_then_index(self):
        streams = video_streams() + [
            stream(2, lang="eng", title="Subtitles", nb_cues=10),
            stream(3, lang="eng", title="Subtitles", nb_cues=30),
            stream(4, lang="eng", title="Subtitles", nb_cues=30),
        ]
        res = ss.candidates(streams, "/animes/x/e01.mkv")
        self.assertEqual([c["stream_index"] for c in res["candidates"]], [3, 4, 2])


class ValidateContentTest(unittest.TestCase):
    PROSE = [
        "I can't believe you did that to me.",
        "What are you talking about right now?",
        "We have to leave before they find us.",
        "You don't understand how dangerous this is.",
        "The door is locked and nobody has the key.",
        "She said that she would come back tomorrow.",
        "Are you sure this is the right place?",
        "They told me not to trust anyone here.",
        "This is not what I expected at all.",
        "Do you want me to call him for you?",
    ]
    SIGNS = ["RYUUKI", "TENKAICHI", "SAIYAN", "CAPSULE CORP", "KAME HOUSE",
             "TOURNAMENT", "SAGA", "EPISODE 1", "DRAGON BALL", "NEXT TIME"]

    def test_english_prose_passes(self):
        self.assertTrue(ss.validate_content(self.PROSE))

    def test_romaji_signs_fail(self):
        self.assertFalse(ss.validate_content(self.SIGNS))

    def test_three_prose_cues_fail(self):
        self.assertFalse(ss.validate_content(self.PROSE[:3]))

    def test_mixed_signs_and_dialogue_passes(self):
        texts = self.SIGNS[:12] + self.PROSE[:8]  # 20 cues, 8 prosa (40%)
        self.assertTrue(ss.validate_content(texts))

    def test_thirty_prose_cues_pass_even_below_ratio(self):
        texts = self.PROSE[:10] + self.PROSE[:10] + self.PROSE[:10] + self.SIGNS[:10] * 10
        # 30 prosa em 130 cues = 23% (<25%), mas >=20 cues de prosa passa
        self.assertTrue(ss.validate_content(texts))

    def test_is_prose_rules(self):
        self.assertTrue(ss.is_prose("What are you doing here?"))
        self.assertFalse(ss.is_prose("RYUUKI"))
        self.assertFalse(ss.is_prose("Hello there"))       # <12 chars
        self.assertFalse(ss.is_prose("I am"))              # <3 palavras
        self.assertFalse(ss.is_prose("ALL CAPS SENTENCE HERE"))  # >80% maiusculas
        self.assertFalse(ss.is_prose(""))                   # vazio


class CandidatesTest(unittest.TestCase):
    def test_has_pt_text_track(self):
        streams = video_streams() + [
            stream(2, lang="por", title="Legenda PT-BR"),
            stream(3, lang="eng", title="Basic Subtitles"),
        ]
        res = ss.candidates(streams, "/animes/x/e01.mkv")
        self.assertEqual(res["status"], "has_pt")

    def test_image_only_is_none_with_detail(self):
        streams = video_streams() + [
            stream(2, codec="hdmv_pgs_subtitle", lang="eng", title="Basic Subtitles"),
        ]
        res = ss.candidates(streams, "/animes/x/e01.mkv")
        self.assertEqual(res["status"], "none")
        self.assertTrue(res.get("detail"))

    def test_pt_image_track_is_not_has_pt(self):
        # imagem PT nao e' legenda traduzivel de texto -> nao e' has_pt
        streams = video_streams() + [
            stream(2, codec="hdmv_pgs_subtitle", lang="por", title="PT-BR PGS"),
            stream(3, lang="eng", title="Basic Subtitles"),
        ]
        res = ss.candidates(streams, "/animes/x/e01.mkv")
        self.assertEqual(res["status"], "candidates")

    def test_external_english_after_embedded_and_pt_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            video = os.path.join(tmp, "Show.S01E01.1080p.mkv")
            pathlib.Path(video).write_bytes(b"")
            pathlib.Path(tmp, "Show.S01E01.1080p.pt-br.srt").write_text("x", encoding="utf-8")
            pathlib.Path(tmp, "Show.S01E01.1080p.pt.srt").write_text("x", encoding="utf-8")
            pathlib.Path(tmp, "Show.S01E01.1080p.en.srt").write_text("x", encoding="utf-8")
            streams = video_streams() + [
                stream(2, lang="eng", title="Basic Subtitles"),
            ]
            res = ss.candidates(streams, video)
        self.assertEqual(res["status"], "candidates")
        cands = res["candidates"]
        self.assertEqual(cands[0]["kind"], "embedded")
        ext = [c for c in cands if c["kind"] == "external"]
        self.assertEqual(len(ext), 1)
        self.assertTrue(ext[0]["path"].endswith(".en.srt"))
        self.assertGreater(cands.index(ext[0]), 0)

    def test_external_only_when_no_embedded(self):
        with tempfile.TemporaryDirectory() as tmp:
            video = os.path.join(tmp, "Show.S01E01.mkv")
            pathlib.Path(video).write_bytes(b"")
            pathlib.Path(tmp, "Show.S01E01.en.srt").write_text("x", encoding="utf-8")
            res = ss.candidates(video_streams(), video)
        self.assertEqual(res["status"], "candidates")
        self.assertEqual(len(res["candidates"]), 1)
        self.assertEqual(res["candidates"][0]["kind"], "external")


class CliTest(unittest.TestCase):
    def test_select_cli_emits_single_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake_ffprobe = pathlib.Path(tmp, "ffprobe")
            payload = {"streams": video_streams() + [
                stream(2, lang="eng", title="Basic Subtitles"),
            ]}
            fake_ffprobe.write_text(
                "#!/usr/bin/env python3\nimport json\nprint(json.dumps(%r))\n" % payload,
                encoding="utf-8")
            fake_ffprobe.chmod(0o755)
            out = subprocess.run(
                [sys.executable, str(AQUI / "subtitle_source.py"), "select",
                 "--video", os.path.join(tmp, "e.mkv"), "--ffprobe", str(fake_ffprobe)],
                capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)
        data = json.loads(out.stdout)
        self.assertEqual(data["status"], "candidates")

    def test_validate_cli_srt(self):
        with tempfile.TemporaryDirectory() as tmp:
            good = pathlib.Path(tmp, "good.srt")
            cues = []
            for i, text in enumerate(ValidateContentTest.PROSE, 1):
                cues.append(f"{i}\n00:00:{i:02d},000 --> 00:00:{i:02d},900\n{text}\n")
            good.write_text("\n".join(cues), encoding="utf-8")
            bad = pathlib.Path(tmp, "bad.srt")
            cues = []
            for i, text in enumerate(ValidateContentTest.SIGNS, 1):
                cues.append(f"{i}\n00:00:{i:02d},000 --> 00:00:{i:02d},900\n{text}\n")
            bad.write_text("\n".join(cues), encoding="utf-8")
            ok = subprocess.run(
                [sys.executable, str(AQUI / "subtitle_source.py"), "validate", "--file", str(good)],
                capture_output=True, text=True)
            rej = subprocess.run(
                [sys.executable, str(AQUI / "subtitle_source.py"), "validate", "--file", str(bad)],
                capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertEqual(ok.stdout.strip(), "ok")
        self.assertEqual(rej.returncode, 1, rej.stderr)
        self.assertEqual(rej.stdout.strip(), "reject")


if __name__ == "__main__":
    unittest.main(verbosity=2)
