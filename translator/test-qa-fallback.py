#!/usr/bin/env python3
"""test-qa-fallback.py — QA por fala extraido do translate-episode.sh (stdlib unittest).

Extrai o bloco Python entre `# QA_BLOCK_BEGIN` e `# QA_BLOCK_END` do script real e executa
com fixtures SRT (en.srt/ptbr.srt) em diretorio temporario, sem Argos/ctranslate2.

Uso: python3 translator/test-qa-fallback.py
"""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "translate-episode.sh"

EN = [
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
PT = [
    "Eu nao acredito que voce fez isso comigo.",
    "Sobre o que voce esta falando agora?",
    "Nos temos que sair antes que nos encontrem.",
    "Voce nao entende como isso e perigoso.",
    "A porta esta trancada e ninguem tem a chave.",
    "Ela disse que voltaria amanha.",
    "Voce tem certeza que este e o lugar certo?",
    "Eles me disseram para nao confiar em ninguem aqui.",
    "Isso nao e nada do que eu esperava.",
    "Voce quer que eu ligue para ele por voce?",
]


def srt(cues):
    out = []
    for i, text in enumerate(cues, 1):
        out.append(f"{i}\n00:00:{i:02d},000 --> 00:00:{i:02d},900\n{text}\n")
    return "\n".join(out)


def extract_qa_block():
    lines = SCRIPT.read_text(encoding="utf-8").splitlines()
    try:
        start = lines.index("# QA_BLOCK_BEGIN")
    except ValueError:
        raise AssertionError("QA_BLOCK_BEGIN marker missing in translate-episode.sh")
    code = []
    in_py = False
    for line in lines[start + 1:]:
        if line.strip() == "# QA_BLOCK_END":
            break
        if not in_py:
            if "<<'PY'" in line:
                in_py = True
            continue
        if line.strip() == "PY":
            break
        code.append(line)
    if not code:
        raise AssertionError("could not extract QA python block")
    return "\n".join(code) + "\n"


class QaFallbackTest(unittest.TestCase):
    def run_qa(self, en_cues, pt_cues, **env_extra):
        with tempfile.TemporaryDirectory() as tmp:
            d = pathlib.Path(tmp)
            (d / "en.srt").write_text(srt(en_cues), encoding="utf-8")
            (d / "ptbr.srt").write_text(srt(pt_cues), encoding="utf-8")
            env = os.environ.copy()
            for k in ("QA_FORCE", "QA_ABORT_PCT", "QA_LIMITE_PCT"):
                env.pop(k, None)
            env["TRADUZ_TMP"] = str(d)
            env.update(env_extra)
            proc = subprocess.run(
                [sys.executable, "-"], input=extract_qa_block(),
                capture_output=True, text=True, env=env)
            final = (d / "ptbr.srt").read_text(encoding="utf-8") if \
                (d / "ptbr.srt").exists() else ""
            return proc, final

    def test_isolated_failure_falls_back_to_english(self):
        pt = list(PT)
        pt[3] = ""  # falha isolada: vazia
        proc, final = self.run_qa(EN, pt)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("fallback_lines=1/10", proc.stdout + proc.stderr)
        # a fala falha vira o ingles original; as outras continuam traduzidas
        self.assertIn(EN[3], final)
        self.assertIn(PT[0], final)
        self.assertIn(PT[9], final)
        self.assertNotIn("PT " + EN[3], final)

    def test_isolated_failure_equal_to_english(self):
        pt = list(PT)
        pt[0] = EN[0]
        proc, final = self.run_qa(EN, pt)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("fallback_lines=1/10", proc.stdout + proc.stderr)
        self.assertIn(EN[0], final)

    def test_systemic_six_of_ten_aborts_without_replacing(self):
        pt = list(PT)
        for i in range(6):
            pt[i] = ""
        proc, final = self.run_qa(EN, pt)
        self.assertEqual(proc.returncode, 6, proc.stderr)
        self.assertIn("fallback_lines=6/10", proc.stdout + proc.stderr)
        self.assertIn("qa_systemic", proc.stdout + proc.stderr)
        # ptbr.srt original intacto (nao foi sobrescrito pelo fallback)
        self.assertNotIn(EN[0], final)
        self.assertIn(PT[6], final)

    def test_qa_force_escapes_systemic(self):
        pt = list(PT)
        for i in range(6):
            pt[i] = ""
        proc, final = self.run_qa(EN, pt, QA_FORCE="1")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("fallback_lines=6/10", proc.stdout + proc.stderr)
        self.assertIn(EN[0], final)

    def test_zero_translated_aborts_even_with_pct_100(self):
        proc, final = self.run_qa(EN, [""] * 10, QA_ABORT_PCT="100")
        self.assertEqual(proc.returncode, 6, proc.stderr)
        self.assertIn("fallback_lines=10/10", proc.stdout + proc.stderr)

    def test_abort_pct_70_allows_six_of_ten(self):
        pt = list(PT)
        for i in range(6):
            pt[i] = ""
        proc, final = self.run_qa(EN, pt, QA_ABORT_PCT="70")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("fallback_lines=6/10", proc.stdout + proc.stderr)

    def test_signs_outside_qa_do_not_count(self):
        en = EN + ["RYUUKI", "TENKAICHI", "KAME HOUSE"]
        pt = list(PT) + ["", "", ""]
        proc, final = self.run_qa(en, pt)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("fallback_lines=0/10", proc.stdout + proc.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
