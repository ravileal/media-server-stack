#!/usr/bin/env python3
"""test-queue.py — fila SQLite persistente do translator (stdlib unittest).

Uso: python3 translator/test-queue.py
"""
import json
import os
import pathlib
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import urllib.request
from unittest import mock

AQUI = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(AQUI))

import app as app_mod  # noqa: E402

Outcome = app_mod.Outcome


def fake_statvfs(free_by_path):
    class St:
        def __init__(self, free):
            self.f_bavail = int(free)
            self.f_frsize = 1
    return lambda path: St(free_by_path(path))


class QueueBase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.db_path = self.root / "state" / "translator.db"
        self.media = self.root / "animes"
        self.scratch = self.root / "work"
        self.media.mkdir()
        self.scratch.mkdir()
        self._env = os.environ.copy()
        os.environ["TRANSLATOR_STATE_DB"] = str(self.db_path)
        os.environ["TRANSLATOR_MEDIA_ROOT"] = str(self.media)
        os.environ["TRANSLATOR_SCRATCH_DIR"] = str(self.scratch)
        app_mod.close_db()
        self.conn = app_mod.open_db(str(self.db_path))
        self._log = app_mod.log
        app_mod.log = lambda msg: None
        self._pub = app_mod.publica_status
        app_mod.publica_status = lambda *a, **kw: None

    def tearDown(self):
        app_mod.publica_status = self._pub
        app_mod.log = self._log
        try:
            self.conn.close()
        except Exception:
            pass
        app_mod.close_db()
        os.environ.clear()
        os.environ.update(self._env)
        self.tmp.cleanup()

    def make_file(self, name="ep.mkv", content=b"x" * 100):
        p = self.media / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content)
        return str(p)

    def row(self, arq):
        return dict(self.conn.execute("SELECT * FROM jobs WHERE path=?", (arq,)).fetchone())


class BootAndDedupeTest(QueueBase):
    def test_boot_recovery_running_to_queued(self):
        a = "/animes/a.mkv"
        b = "/animes/b.mkv"
        self.assertTrue(app_mod.enfileira(a, now=100, conn=self.conn))
        self.assertTrue(app_mod.enfileira(b, now=100, conn=self.conn))
        self.conn.execute("UPDATE jobs SET status='running', updated_at=150 WHERE path=?", (a,))
        app_mod.recupera_boot(self.conn, now=500)
        self.assertEqual(self.row(a)["status"], "queued")
        self.assertEqual(self.row(a)["updated_at"], 500)
        self.assertEqual(self.row(b)["status"], "queued")
        self.assertEqual(self.row(b)["updated_at"], 100)

    def test_dedupe_terminal_same_fingerprint(self):
        arq = self.make_file()
        self.assertTrue(app_mod.enfileira(arq, now=100, conn=self.conn))
        app_mod.finaliza(self.conn, arq, Outcome("ok"), now=100)
        self.assertFalse(app_mod.enfileira(arq, now=200, conn=self.conn))
        self.assertEqual(self.row(arq)["status"], "done")

    def test_dedupe_terminal_skipped_has_pt_and_no_subtitle(self):
        for reason in ("has_pt", "no_translatable_subtitle"):
            arq = self.make_file(f"{reason}.mkv")
            self.assertTrue(app_mod.enfileira(arq, now=100, conn=self.conn))
            app_mod.finaliza(self.conn, arq, Outcome("skipped", reason), now=100)
            self.assertFalse(app_mod.enfileira(arq, now=200, conn=self.conn))
            self.assertEqual(self.row(arq)["status"], "skipped")
            self.assertEqual(self.row(arq)["reason"], reason)

    def test_fingerprint_change_resets_terminal_job(self):
        arq = self.make_file()
        self.assertTrue(app_mod.enfileira(arq, now=100, conn=self.conn))
        app_mod.finaliza(self.conn, arq, Outcome("ok"), now=100)
        self.conn.execute("UPDATE jobs SET attempts=2, priority=3, defer_count=1 WHERE path=?", (arq,))
        self.make_file(content=b"y" * 200)  # size diferente -> fingerprint diferente
        self.assertTrue(app_mod.enfileira(arq, now=200, conn=self.conn))
        row = self.row(arq)
        self.assertEqual(row["status"], "queued")
        self.assertEqual(row["attempts"], 0)
        self.assertEqual(row["priority"], 0)
        self.assertEqual(row["defer_count"], 0)
        self.assertEqual(row["next_attempt_at"], 200)

    def test_requeue_deferred_and_failed_bumps_priority(self):
        arq = self.make_file()
        self.assertTrue(app_mod.enfileira(arq, now=100, conn=self.conn))
        app_mod.finaliza(self.conn, arq, Outcome("deferred", "no_space"), now=100)
        self.assertTrue(app_mod.enfileira(arq, now=200, conn=self.conn))
        row = self.row(arq)
        self.assertEqual(row["status"], "queued")
        self.assertEqual(row["priority"], 1)
        self.assertEqual(row["next_attempt_at"], 200)
        self.assertEqual(row["defer_count"], 1)
        self.assertEqual(row["attempts"], 0)

        arq2 = self.make_file("ep2.mkv")
        self.assertTrue(app_mod.enfileira(arq2, now=100, conn=self.conn))
        for i, now in enumerate((100, 200, 300), 1):
            app_mod.finaliza(self.conn, arq2, Outcome("failure", "qa_systemic"), now=now)
        self.assertEqual(self.row(arq2)["status"], "failed")
        self.assertEqual(self.row(arq2)["attempts"], 3)
        self.assertTrue(app_mod.enfileira(arq2, now=400, conn=self.conn))
        row = self.row(arq2)
        self.assertEqual(row["status"], "queued")
        self.assertEqual(row["priority"], 1)
        self.assertEqual(row["next_attempt_at"], 400)
        self.assertEqual(row["attempts"], 3)

    def test_duplicate_pending_does_not_create_row(self):
        arq = "/animes/running.mkv"
        self.assertTrue(app_mod.enfileira(arq, now=100, conn=self.conn))
        job = app_mod.reivindica(self.conn, now=100)
        self.assertEqual(job["path"], arq)
        self.assertFalse(app_mod.enfileira(arq, dedup=False, now=200, conn=self.conn))
        self.assertFalse(app_mod.enfileira(arq, dedup=True, now=200, conn=self.conn))
        count = self.conn.execute("SELECT COUNT(*) FROM jobs WHERE path=?", (arq,)).fetchone()[0]
        self.assertEqual(count, 1)
        row = self.row(arq)
        self.assertEqual(row["status"], "running")
        self.assertEqual(row["priority"], 2)

    def test_duplicate_queued_bumps_priority(self):
        arq = "/animes/queued.mkv"
        self.assertTrue(app_mod.enfileira(arq, now=100, conn=self.conn))
        self.assertFalse(app_mod.enfileira(arq, dedup=True, now=150, conn=self.conn))
        row = self.row(arq)
        self.assertEqual(row["status"], "queued")
        self.assertEqual(row["priority"], 1)
        self.assertEqual(row["next_attempt_at"], 100)
        self.assertFalse(app_mod.enfileira(arq, dedup=False, now=160, conn=self.conn))
        row = self.row(arq)
        self.assertEqual(row["priority"], 2)
        count = self.conn.execute("SELECT COUNT(*) FROM jobs WHERE path=?", (arq,)).fetchone()[0]
        self.assertEqual(count, 1)


class PriorityAndBackoffTest(QueueBase):
    def test_priority_then_next_attempt_then_created(self):
        a, b, c = "/animes/a.mkv", "/animes/b.mkv", "/animes/c.mkv"
        for p, now in ((a, 100), (b, 100), (c, 100)):
            app_mod.enfileira(p, now=now, conn=self.conn)
        self.conn.execute("UPDATE jobs SET priority=1, next_attempt_at=100, created_at=100 WHERE path=?", (a,))
        self.conn.execute("UPDATE jobs SET priority=2, next_attempt_at=200, created_at=100 WHERE path=?", (b,))
        self.conn.execute("UPDATE jobs SET priority=2, next_attempt_at=100, created_at=100 WHERE path=?", (c,))
        job = app_mod.reivindica(self.conn, now=150)
        self.assertEqual(job["path"], c)
        self.conn.execute("UPDATE jobs SET status='done' WHERE path=?", (c,))
        job = app_mod.reivindica(self.conn, now=150)
        self.assertEqual(job["path"], a)
        self.conn.execute("UPDATE jobs SET status='done' WHERE path=?", (a,))
        self.assertIsNone(app_mod.reivindica(self.conn, now=150))
        job = app_mod.reivindica(self.conn, now=250)
        self.assertEqual(job["path"], b)

    def test_no_space_backoff_sequence(self):
        arq = self.make_file()
        app_mod.enfileira(arq, now=100, conn=self.conn)
        now = 1000.0
        for i, delay in enumerate((900, 3600, 21600, 43200, 43200), 1):
            app_mod.finaliza(self.conn, arq, Outcome("deferred", "no_space"), now=now)
            row = self.row(arq)
            self.assertEqual(row["status"], "deferred")
            self.assertEqual(row["reason"], "no_space")
            self.assertEqual(row["defer_count"], i)
            self.assertEqual(row["attempts"], 0)
            self.assertEqual(row["next_attempt_at"], now + delay)
            now += delay + 1

    def test_transient_backoff_then_failure(self):
        for idx, reason in enumerate(("qa_systemic", "timeout", "mux_failed", "unexpected")):
            arq = self.make_file(f"t{idx}.mkv")
            app_mod.enfileira(arq, now=100, conn=self.conn)
            p1 = app_mod.finaliza(self.conn, arq, Outcome("failure", reason), now=1000)
            row = self.row(arq)
            self.assertEqual((row["status"], row["reason"], row["attempts"]),
                             ("deferred", "retry_wait", 1))
            self.assertEqual(row["next_attempt_at"], 1060)
            self.assertEqual(p1["status"], "deferred")
            self.assertEqual(p1["reason"], "retry_wait")
            p2 = app_mod.finaliza(self.conn, arq, Outcome("failure", reason), now=2000)
            row = self.row(arq)
            self.assertEqual((row["status"], row["reason"], row["attempts"]),
                             ("deferred", "retry_wait", 2))
            self.assertEqual(row["next_attempt_at"], 2600)
            self.assertEqual(p2["reason"], "retry_wait")
            p3 = app_mod.finaliza(self.conn, arq, Outcome("failure", reason), now=3000)
            row = self.row(arq)
            self.assertEqual((row["status"], row["reason"], row["attempts"]),
                             ("failed", reason, 3))
            self.assertEqual(row["next_attempt_at"], 0)
            self.assertEqual(p3["status"], "failure")
            self.assertEqual(p3["reason"], reason)


class PreflightAndOutcomeTest(QueueBase):
    def test_preflight_space_rules(self):
        arq = self.media / "big.mkv"
        with open(arq, "wb") as fh:
            fh.truncate(1 << 30)  # 1 GiB esparso
        scratch = str(self.scratch)
        media = str(self.media)
        gib = 1 << 30
        mib = 1 << 20

        ok, detail = app_mod.preflight_espaco(
            str(arq), scratch,
            statvfs_fn=fake_statvfs(lambda p: 500 * mib if p == media else 2 * gib))
        self.assertFalse(ok)
        self.assertIn("no_space", detail)

        ok, detail = app_mod.preflight_espaco(
            str(arq), scratch,
            statvfs_fn=fake_statvfs(lambda p: 2 * gib if p == media else 100 * mib))
        self.assertFalse(ok)
        self.assertIn("no_space", detail)

        ok, detail = app_mod.preflight_espaco(
            str(arq), scratch,
            statvfs_fn=fake_statvfs(lambda p: 2 * gib if p == media else 300 * mib))
        self.assertTrue(ok, detail)
        self.assertEqual(detail, "")

    def _popen_fake(self, lines, rc=0, timeout=False):
        class FakePopen:
            def __init__(self, *args, **kwargs):
                self.args = args
                self.kwargs = kwargs
                self.stdout = iter(lines)
                self.killed = False
            def wait(self, timeout=None):
                if timeout_flag:
                    raise app_mod.subprocess.TimeoutExpired(cmd="x", timeout=timeout)
                return rc
            def kill(self):
                self.killed = True
        timeout_flag = timeout
        return FakePopen

    def _run_traduzir(self, lines, rc=0, timeout=False, popen_error=None):
        calls = []
        def factory(*args, **kwargs):
            calls.append((args, kwargs))
            if popen_error:
                raise popen_error
            return self._popen_fake(lines, rc, timeout)(*args, **kwargs)
        with mock.patch.object(app_mod.subprocess, "Popen", side_effect=factory), \
             mock.patch.object(app_mod, "publica_status") as pub:
            res = app_mod.traduzir("/animes/x.mkv")
        return res, calls, pub

    def test_traduzir_maps_exit_codes(self):
        cases = [
            (0, ["PROGRESSO 1/2", "QA fallback_lines=2/10"], False, "ok", "fallback_lines=2/10"),
            (0, ["QA fallback_lines=0/10"], False, "ok", ""),
            (2, ["PULADO:has_pt: ja existe"], False, "skipped", "has_pt"),
            (2, ["PULADO:no_translatable_subtitle: so letreiro"], False, "skipped", "no_translatable_subtitle"),
            (2, ["PULADO:original_replaced: sumiu"], False, "skipped", "original_replaced"),
            (5, ["NO_SPACE: sem espaco"], False, "deferred", "no_space"),
            (6, ["QA fallback_lines=9/10", "qa_systemic"], False, "failure", "qa_systemic"),
            (7, ["MUX_FAILED: falhou"], False, "failure", "mux_failed"),
            (1, ["erro inesperado"], False, "failure", "unexpected"),
            (0, ["iniciando"], True, "failure", "timeout"),
        ]
        for rc, lines, timeout, kind, reason in cases:
            with self.subTest(rc=rc, timeout=timeout, reason=reason):
                res, calls, pub = self._run_traduzir(lines, rc=rc, timeout=timeout)
                self.assertEqual(res.kind, kind)
                self.assertEqual(res.reason, reason)
                self.assertTrue(calls)
                self.assertIn("env", calls[0][1])
                self.assertIn("TRANSLATOR_SCRATCH_DIR", calls[0][1]["env"])
        res, _, _ = self._run_traduzir([], popen_error=OSError("sem bash"))
        self.assertEqual((res.kind, res.reason), ("failure", "unexpected"))

    def test_worker_preflight_deferred_without_calling_traduzir(self):
        arq = self.make_file()
        app_mod.enfileira(arq, now=100, conn=self.conn)
        with mock.patch.object(app_mod, "preflight_espaco", return_value=(False, "no_space")), \
             mock.patch.object(app_mod, "traduzir") as trad, \
             mock.patch.object(app_mod, "publica_status") as pub:
            res = app_mod.executa_proximo_job(self.conn, now=100)
        self.assertIsNotNone(res)
        trad.assert_not_called()
        row = self.row(arq)
        self.assertEqual(row["status"], "deferred")
        self.assertEqual(row["reason"], "no_space")
        self.assertEqual(row["next_attempt_at"], 1000)
        self.assertTrue(pub.called)
        args = pub.call_args[0]
        self.assertEqual(args[1], "deferred")
        self.assertEqual(args[2], "no_space")

    def test_worker_runs_traduzir_when_preflight_ok(self):
        arq = self.make_file()
        app_mod.enfileira(arq, now=100, conn=self.conn)
        with mock.patch.object(app_mod, "preflight_espaco", return_value=(True, "")), \
             mock.patch.object(app_mod, "precheca_arquivo", return_value=None), \
             mock.patch.object(app_mod, "limpa_orfaos", return_value=0), \
             mock.patch.object(app_mod, "traduzir",
                               return_value=Outcome("ok", reason="fallback_lines=1/10",
                                                    fallback="fallback_lines=1/10")) as trad, \
             mock.patch.object(app_mod, "publica_status") as pub:
            res = app_mod.executa_proximo_job(self.conn, now=100)
        trad.assert_called_once_with(arq)
        row = self.row(arq)
        self.assertEqual(row["status"], "done")
        self.assertEqual(row["reason"], "fallback_lines=1/10")
        self.assertEqual(res["published"]["status"], "ok")
        self.assertEqual(pub.call_args[0][1], "ok")
        self.assertEqual(pub.call_args[0][2], "fallback_lines=1/10")


class OrphanCleanupTest(QueueBase):
    def test_orphan_cleanup_respects_ages_and_keeps_normal_files(self):
        now = 1_000_000.0
        sub = self.media / "Show"
        sub.mkdir()
        old_tmp = sub / ".translate.tmp.mkv"
        new_tmp = sub / ".translate.tmp.mkv.new"  # nome diferente: nao e' orfao alvo
        old_tmp2 = sub / "ep.mkv.translate.tmp.mkv"
        new_tmp2 = sub / ".translate.tmp2.mkv"
        old_src = sub / ".translate.src.srt"
        new_src = sub / "ep.mkv.translate.src.srt"
        normal_mkv = sub / "ep.mkv"
        normal_srt = sub / "ep.srt"
        for p in (old_tmp, new_tmp, old_tmp2, new_tmp2, old_src, new_src,
                  normal_mkv, normal_srt):
            p.write_text("x")
        # alvos antigos (mais de 6h)
        for p in (old_tmp, old_tmp2, old_src):
            os.utime(p, (now - 7 * 3600, now - 7 * 3600))
        # recentes e normais
        for p in (new_tmp, new_tmp2, new_src, normal_mkv, normal_srt):
            os.utime(p, (now - 3600, now - 3600))

        old_scratch = self.scratch / "translate.OLD"
        new_scratch = self.scratch / "translate.NEW"
        keep = self.scratch / "keep"
        for d in (old_scratch, new_scratch, keep):
            d.mkdir()
            (d / "en.srt").write_text("x")
        os.utime(old_scratch, (now - 25 * 3600, now - 25 * 3600))
        os.utime(new_scratch, (now - 3600, now - 3600))
        os.utime(keep, (now - 48 * 3600, now - 48 * 3600))

        removed = app_mod.limpa_orfaos(
            str(self.media), str(self.scratch), now=now,
            orphan_age=6 * 3600, scratch_age=24 * 3600)

        self.assertFalse(old_tmp.exists())
        self.assertFalse(old_tmp2.exists())
        self.assertFalse(old_src.exists())
        self.assertFalse(old_scratch.exists())
        for p in (new_tmp, new_tmp2, new_src, normal_mkv, normal_srt,
                  new_scratch, keep):
            self.assertTrue(p.exists(), str(p))
        self.assertEqual(removed, 4)


class HttpQueueTest(QueueBase):
    def test_health_and_translate_read_db_queue(self):
        srv = app_mod.ThreadingHTTPServer(("127.0.0.1", 0), app_mod.Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{srv.server_address[1]}"
        try:
            arq = "/animes/http.mkv"
            req = urllib.request.Request(base + "/translate?path=" + urllib.parse.quote(arq),
                                         method="POST")
            with urllib.request.urlopen(req, timeout=10) as r:
                body = json.loads(r.read())
                self.assertEqual(r.status, 202)
                self.assertEqual(body["queue"], 1)
            with urllib.request.urlopen(base + "/health", timeout=10) as r:
                health = json.loads(r.read())
                self.assertEqual(health["status"], "ok")
                self.assertEqual(health["queue"], 1)
            # /events com mesmo path (dedup) nao duplica
            req = urllib.request.Request(
                base + "/events", method="POST",
                data=json.dumps({"path": arq}).encode(),
                headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=10) as r:
                self.assertEqual(r.status, 202)
            with urllib.request.urlopen(base + "/health", timeout=10) as r:
                self.assertEqual(json.loads(r.read())["queue"], 1)
            self.conn.execute("UPDATE jobs SET status='done' WHERE path=?", (arq,))
            with urllib.request.urlopen(base + "/health", timeout=10) as r:
                self.assertEqual(json.loads(r.read())["queue"], 0)
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main(verbosity=2)
