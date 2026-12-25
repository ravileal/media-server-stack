#!/usr/bin/env python3
"""test-executor.py — translator como executor sem fila própria (stdlib unittest).

O translator recebe um job batch pelo `POST /jobs`, executa um único job por vez em uma
thread, devolve o desfecho por callback autenticado (`X-Translation-Token`) e mantém o
`POST /cues` e o `GET /health` (`{"status":"ok","busy":bool}`).

Uso: python3 translator/test-executor.py
"""
import contextlib
import io
import json
import os
import pathlib
import signal
import socketserver
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

AQUI = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(AQUI))

import app as app_mod  # noqa: E402
import subtitle_source as ss  # noqa: E402

TOKEN = "token-secreto-de-teste-nao-pode-vazar"


class QuietServer(ThreadingHTTPServer):
    """Evita getfqdn() no bind (DNS lento deixa cada teste em ~5 s)."""

    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


def post_json(url: str, payload, headers=None):
    data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    req = urllib.request.Request(
        url, data=data, method="POST",
        headers={"Content-Type": "application/json", **(headers or {})})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read() or b"{}")
        finally:
            exc.close()


def get_json(url: str):
    try:
        with urllib.request.urlopen(url, timeout=10) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read() or b"{}")
        finally:
            exc.close()


class FakeAniDeck:
    """Servidor fake do callback do AniDeck: grava requests e responde conforme o plano."""

    def __init__(self):
        self.lock = threading.Lock()
        self.requests = []
        self.plan = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n) if n else b"{}"
                try:
                    body = json.loads(raw or b"{}")
                except ValueError:
                    body = {}
                with outer.lock:
                    outer.requests.append({
                        "path": self.path,
                        "headers": {k.lower(): v for k, v in self.headers.items()},
                        "body": body,
                    })
                    status = outer.plan.pop(0) if outer.plan else 200
                out = json.dumps({"ok": True, "accepted": status == 200}).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *args):
                pass

        self.srv = QuietServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.05},
                         daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}/api/v1/events/translation-job"

    def count(self) -> int:
        with self.lock:
            return len(self.requests)

    def snapshot(self) -> list:
        with self.lock:
            return list(self.requests)

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class ExecutorBase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.media = self.root / "animes"
        self.scratch = self.root / "work"
        self.media.mkdir()
        self.scratch.mkdir()
        self.log_file = self.root / "translator.log"
        self.script = self.root / "fake-translate.sh"
        self._env = os.environ.copy()

        self.callback = FakeAniDeck()
        self.callback_url = self.callback.url
        self.token = TOKEN
        os.environ.update({
            "TRANSLATOR_MEDIA_ROOT": str(self.media),
            "TRANSLATOR_SCRATCH_DIR": str(self.scratch),
            "TRANSLATE_SCRIPT": str(self.script),
            "ANIDECK_CALLBACK_URL": self.callback_url,
            "TRANSLATION_JOB_TOKEN": self.token,
            "TRADUZ_LOG": str(self.log_file),
        })
        os.environ.pop("TRANSLATOR_TIMEOUT", None)
        os.environ.pop("TRADUZ_EP", None)

        app_mod.ESTADO = app_mod.ExecutorState()
        app_mod.PARAR = False
        app_mod.LOG = str(self.log_file)
        self._log = app_mod.log
        self._real_log = app_mod.log
        app_mod.log = lambda msg: None
        self._delays = app_mod.CALLBACK_DELAYS
        app_mod.CALLBACK_DELAYS = (0.01, 0.01, 0.01, 0.01, 0.01)

        self._real_precheca = app_mod.precheca_arquivo
        self.patches = [
            mock.patch.object(app_mod, "preflight_espaco", return_value=(True, "")),
            mock.patch.object(app_mod, "precheca_arquivo", return_value=None),
            mock.patch.object(app_mod, "tvdb_do_caminho", return_value=12345),
        ]
        for p in self.patches:
            p.start()

        self.srv = QuietServer(("127.0.0.1", 0), app_mod.Handler)
        threading.Thread(target=self.srv.serve_forever, kwargs={"poll_interval": 0.05},
                         daemon=True).start()
        self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def tearDown(self):
        try:
            self.srv.shutdown()
            self.srv.server_close()
        finally:
            for p in reversed(self.patches):
                p.stop()
            app_mod.CALLBACK_DELAYS = self._delays
            app_mod.log = self._log
            self.callback.close()
            os.environ.clear()
            os.environ.update(self._env)
            self.tmp.cleanup()

    # ---- helpers ---------------------------------------------------------
    def write_script(self, body: str) -> None:
        self.script.write_text("#!/usr/bin/env bash\n" + body + "\n", encoding="utf-8")
        self.script.chmod(0o755)

    def make_file(self, name="ep.mkv", content=b"x" * 100) -> str:
        p = self.media / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(content)
        return str(p)

    def job(self, path: str, job_id="job-1", lease="lease-1", fingerprint="100:1"):
        return {"job_id": job_id, "lease_token": lease,
                "path": path, "fingerprint": fingerprint}

    def wait_until(self, predicate, timeout=8.0, interval=0.02):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if predicate():
                return True
            time.sleep(interval)
        return predicate()

    def wait_idle(self, timeout=8.0):
        def idle():
            st, body = get_json(self.base + "/health")
            return st == 200 and body.get("busy") is False
        return self.wait_until(idle, timeout=timeout)

    def wait_callback(self, job_id=None, timeout=8.0):
        def arrived():
            reqs = self.callback.snapshot()
            if job_id is None:
                return bool(reqs)
            return any(r["body"].get("job_id") == job_id for r in reqs)
        return self.wait_until(arrived, timeout=timeout)

    def callback_for(self, job_id):
        return [r for r in self.callback.snapshot()
                if r["body"].get("job_id") == job_id][-1]

    def run_job(self, job, timeout=8.0):
        st, body = post_json(self.base + "/jobs", job)
        self.assertEqual(st, 202, body)
        self.assertTrue(self.wait_callback(job["job_id"], timeout=timeout),
                        "callback nao chegou")
        self.assertTrue(self.wait_idle(timeout=timeout), "executor continuou busy")
        return self.callback_for(job["job_id"])


class JobsEndpointTest(ExecutorBase):
    def test_relative_path_and_invalid_json_are_400(self):
        st, body = post_json(self.base + "/jobs",
                             self.job("relative/ep.mkv"))
        self.assertEqual(st, 400, body)
        st, body = post_json(self.base + "/jobs", b"{nao e json")
        self.assertEqual(st, 400, body)
        st, body = post_json(self.base + "/jobs", json.dumps({"path": "/animes/x.mkv"}).encode())
        self.assertEqual(st, 400, body)
        self.assertFalse(app_mod.ESTADO.is_busy())

    def test_events_and_translate_are_gone(self):
        for method, path, data in (
            ("POST", "/events", json.dumps({"path": "/animes/x.mkv"}).encode()),
            ("POST", "/translate?path=/animes/x.mkv", None),
            ("GET", "/translate?path=/animes/x.mkv", None),
        ):
            req = urllib.request.Request(self.base + path, data=data, method=method,
                                         headers={"Content-Type": "application/json"})
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(req, timeout=10)
            try:
                self.assertEqual(ctx.exception.code, 404, f"{method} {path}")
            finally:
                ctx.exception.close()

    def test_health_has_status_and_busy_without_queue(self):
        st, body = get_json(self.base + "/health")
        self.assertEqual(st, 200)
        self.assertEqual(body, {"status": "ok", "busy": False})

    def test_signal_forwards_to_script_and_rejects_new_jobs(self):
        sent = []

        class FakeProc:
            def poll(self):
                return None

            def send_signal(self, signum):
                sent.append(signum)

        arq = self.make_file("signal.mkv")
        app_mod._set_proc(FakeProc())
        try:
            app_mod._encaminha_sinal(signal.SIGTERM)
        finally:
            app_mod._set_proc(None)
        self.assertEqual(sent, [signal.SIGTERM])
        st, body = post_json(self.base + "/jobs", self.job(arq, "job-stop", "lease-stop"))
        self.assertEqual(st, 503, body)
        self.assertFalse(app_mod.ESTADO.is_busy())


class ExecutorFlowTest(ExecutorBase):
    def test_valid_job_runs_script_and_sends_authenticated_callback(self):
        arq = self.make_file()
        marker = self.root / "ran.txt"
        self.write_script(f'echo ran > "{marker}"\necho "QA fallback_lines=0/1"\nexit 0')
        req = self.run_job(self.job(arq))
        self.assertTrue(marker.exists(), "script fake nao rodou")
        self.assertEqual(req["path"], "/api/v1/events/translation-job")
        self.assertEqual(req["headers"].get("x-translation-token"), TOKEN)
        body = req["body"]
        self.assertEqual(body["job_id"], "job-1")
        self.assertEqual(body["lease_token"], "lease-1")
        self.assertEqual(body["status"], "ok")
        self.assertEqual(body["reason"], "")
        self.assertEqual(body["tvdb_id"], 12345)
        self.assertIn("seconds", body)
        self.assertIsInstance(body["seconds"], (int, float))
        st, health = get_json(self.base + "/health")
        self.assertEqual(st, 200)
        self.assertEqual(health, {"status": "ok", "busy": False})

    def test_busy_rejects_second_job_until_first_finishes(self):
        arq1 = self.make_file("a.mkv")
        arq2 = self.make_file("b.mkv")
        started = self.root / "started"
        release = self.root / "release"
        self.write_script(
            f'touch "{started}"\n'
            f'for _ in $(seq 1 200); do [ -f "{release}" ] && break; sleep 0.05; done\n'
            'exit 0')
        st, body = post_json(self.base + "/jobs", self.job(arq1, "job-a", "lease-a"))
        self.assertEqual(st, 202, body)
        self.assertTrue(self.wait_until(started.exists, timeout=5), "script nao iniciou")
        st, health = get_json(self.base + "/health")
        self.assertEqual(st, 200)
        self.assertTrue(health["busy"])
        st, body = post_json(self.base + "/jobs", self.job(arq2, "job-b", "lease-b"))
        self.assertEqual(st, 409, body)
        self.assertEqual(body.get("error"), "busy")
        self.assertEqual(self.callback.count(), 0)
        release.write_text("go")
        self.assertTrue(self.wait_callback("job-a", timeout=5), "callback do 1o job")
        self.assertTrue(self.wait_idle(timeout=5), "executor continuou busy")
        st, body = post_json(self.base + "/jobs", self.job(arq2, "job-b", "lease-b"))
        self.assertEqual(st, 202, body)
        self.assertTrue(self.wait_callback("job-b", timeout=5), "callback do 2o job")
        self.assertTrue(self.wait_idle(timeout=5))
        statuses = [r["body"]["status"] for r in self.callback.snapshot()]
        self.assertEqual(statuses, ["ok", "ok"])

    def test_outcome_mapping_from_script_exit_codes(self):
        cases = [
            (5, "deferred", "no_space", "NO_SPACE: sem espaco"),
            (6, "failure", "qa_systemic", "QA fallback_lines=9/10\nqa_systemic"),
            (7, "failure", "mux_failed", "MUX_FAILED: falhou"),
        ]
        for idx, (rc, status, reason, output) in enumerate(cases):
            with self.subTest(rc=rc):
                arq = self.make_file(f"ep{idx}.mkv")
                self.write_script(f'printf "%s\\n" "{output}"\nexit {rc}')
                req = self.run_job(self.job(arq, f"job-{rc}", f"lease-{rc}"))
                self.assertEqual(req["body"]["status"], status)
                self.assertEqual(req["body"]["reason"], reason)

    def test_timeout_maps_to_failure_timeout(self):
        arq = self.make_file("slow.mkv")
        os.environ["TRANSLATOR_TIMEOUT"] = "0.3"
        self.write_script("sleep 5\nexit 0")
        req = self.run_job(self.job(arq, "job-timeout", "lease-timeout"), timeout=5)
        self.assertEqual(req["body"]["status"], "failure")
        self.assertEqual(req["body"]["reason"], "timeout")
        self.assertEqual(req["body"]["job_id"], "job-timeout")

    def test_missing_file_is_skipped_no_translatable_subtitle(self):
        missing = str(self.media / "missing.mkv")
        with mock.patch.object(app_mod, "traduzir") as trad:
            req = self.run_job(self.job(missing, "job-missing", "lease-missing"))
        trad.assert_not_called()
        self.assertEqual(req["body"]["status"], "skipped")
        self.assertEqual(req["body"]["reason"], "no_translatable_subtitle")

    def test_existing_pt_track_is_skipped_has_pt(self):
        arq = self.make_file("pt.mkv")
        self.write_script("exit 0")
        streams = [
            {"index": 0, "codec_type": "video", "codec_name": "h264"},
            {"index": 1, "codec_type": "subtitle", "codec_name": "subrip",
             "tags": {"language": "por", "title": "Portuguese"}},
        ]
        with mock.patch.object(app_mod, "precheca_arquivo",
                               wraps=self._real_precheca), \
             mock.patch.object(ss, "probe_streams", return_value=streams), \
             mock.patch.object(app_mod, "traduzir") as trad:
            req = self.run_job(self.job(arq, "job-pt", "lease-pt"))
        trad.assert_not_called()
        self.assertEqual(req["body"]["status"], "skipped")
        self.assertEqual(req["body"]["reason"], "has_pt")

    def test_preflight_no_space_defers_without_calling_script(self):
        arq = self.make_file("full.mkv")
        self.write_script("exit 0")
        with mock.patch.object(app_mod, "preflight_espaco",
                               return_value=(False, "no_space media livre=1")), \
             mock.patch.object(app_mod, "traduzir") as trad:
            req = self.run_job(self.job(arq, "job-space", "lease-space"))
        trad.assert_not_called()
        self.assertEqual(req["body"]["status"], "deferred")
        self.assertEqual(req["body"]["reason"], "no_space")

    def test_callback_retries_500_and_does_not_repeat_translation(self):
        arq = self.make_file("retry.mkv")
        count = self.root / "count.txt"
        self.write_script(
            f'if [ -f "{count}" ]; then echo x >> "{count}"; else echo x > "{count}"; fi\n'
            'exit 0')
        self.callback.plan = [500, 500, 200]
        req = self.run_job(self.job(arq, "job-retry", "lease-retry"))
        self.assertTrue(self.wait_until(lambda: self.callback.count() == 3, timeout=5),
                        f"tentativas={self.callback.count()}")
        self.assertEqual(req["body"]["status"], "ok")
        self.assertEqual(len(count.read_text().splitlines()), 1)
        self.assertTrue(self.wait_idle(timeout=5))


class OrphanCleanupTest(ExecutorBase):
    def test_orphan_cleanup_respects_ages_and_keeps_normal_files(self):
        now = 1_000_000.0
        sub = self.media / "Show"
        sub.mkdir()
        old_tmp = sub / ".translate.tmp.mkv"
        new_tmp = sub / ".translate.tmp.mkv.new"
        old_tmp2 = sub / "ep.mkv.translate.tmp.mkv"
        new_tmp2 = sub / ".translate.tmp2.mkv"
        old_src = sub / ".translate.src.srt"
        new_src = sub / "ep.mkv.translate.src.srt"
        normal_mkv = sub / "ep.mkv"
        normal_srt = sub / "ep.srt"
        for p in (old_tmp, new_tmp, old_tmp2, new_tmp2, old_src, new_src,
                  normal_mkv, normal_srt):
            p.write_text("x")
        for p in (old_tmp, old_tmp2, old_src):
            os.utime(p, (now - 7 * 3600, now - 7 * 3600))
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


class TokenLogTest(ExecutorBase):
    def test_token_never_appears_in_logs(self):
        arq = self.make_file("token.mkv")
        self.write_script('echo "QA fallback_lines=0/1"\nexit 0')
        app_mod.log = self._real_log
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            self.run_job(self.job(arq, "job-token", "lease-token"))
        logged = out.getvalue() + err.getvalue() + self.log_file.read_text()
        self.assertIn("JOB aceito", logged)
        self.assertNotIn(TOKEN, logged)


if __name__ == "__main__":
    unittest.main(verbosity=2)
