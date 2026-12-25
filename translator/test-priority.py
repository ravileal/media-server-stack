#!/usr/bin/env python3
"""test-priority.py — prioridade de `/cues` ao vivo sobre o batch no lock do modelo.

O player chama `POST /cues` durante a reproducao; o worker batch traduz um episodio inteiro.
Os dois usam o mesmo modelo Argos. O lock `PrioridadeModelo` precisa garantir:

  - o live espera no maximo o cue batch em andamento, nunca o job inteiro;
  - o batch adquire/release POR CUE e cede a vez quando ha' live esperando ou ativo;
  - dois lives simultaneos nao sao atravessados por um cue batch;
  - sem batch, o live adquire direto;
  - erro/timeout do live libera o lock e o batch continua;
  - `/cues` continua respondendo enquanto um job batch esta' em andamento.

O modelo real e' trocado por um duble com Events/Barriers; o Handler real roda em porta
efemera. Uso: python3 translator/test-priority.py
"""
import importlib.util
import json
import os
import pathlib
import socketserver
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from unittest import mock

AQUI = pathlib.Path(__file__).resolve().parent


def carrega_app():
    spec = importlib.util.spec_from_file_location("translator_app_priority", AQUI / "app.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["translator_app_priority"] = mod
    spec.loader.exec_module(mod)
    mod.log = lambda msg: None
    return mod


app = carrega_app()


class QuietServer(app.ThreadingHTTPServer):
    """Evita getfqdn() no bind (DNS lento deixa cada teste em ~5 s)."""

    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port


def _post(url: str, payload, timeout=15):
    data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    req = urllib.request.Request(url, data=data, method="POST",
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read() or b"{}")
        finally:
            exc.close()


def post_cues(base: str, cues: list):
    return _post(base + "/cues", {"cues": cues})


def post_job(base: str, job: dict):
    return _post(base + "/jobs", job)


def start_live(base: str, texto: str):
    """Dispara um POST /cues numa thread e devolve (thread, resultado mutavel)."""
    resultado = {}

    def target():
        try:
            resultado["status"], resultado["body"] = post_cues(base, [
                {"id": "0", "start": "00:00:01.000", "end": "00:00:02.000", "text": texto},
            ])
        except Exception as exc:  # pragma: no cover - diagnostico
            resultado["error"] = repr(exc)

    t = threading.Thread(target=target, daemon=True)
    t.start()
    return t, resultado


def can_acquire(lock, modo: str, timeout=1.0) -> bool:
    done = threading.Event()

    def run():
        if modo == "batch":
            lock.acquire_batch()
        else:
            lock.acquire_live()
        lock.release()
        done.set()

    threading.Thread(target=run, daemon=True).start()
    return done.wait(timeout)


class PriorityBase(unittest.TestCase):
    def setUp(self):
        self._prioridade = app.PRIORIDADE
        self._traduz = app.TRADUZ
        self._estado = app.ESTADO
        app.PRIORIDADE = app.PrioridadeModelo()
        self.lock = app.PRIORIDADE
        self.srv = QuietServer(("127.0.0.1", 0), app.Handler)
        threading.Thread(target=self.srv.serve_forever,
                         kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def tearDown(self):
        try:
            self.srv.shutdown()
            self.srv.server_close()
        finally:
            app.PRIORIDADE = self._prioridade
            app.TRADUZ = self._traduz
            app.ESTADO = self._estado

    def wait_until(self, predicate, timeout=5.0, interval=0.01):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if predicate():
                return True
            time.sleep(interval)
        return predicate()


class LivePreemptsBatchTest(PriorityBase):
    def test_live_preempts_batch_between_cues(self):
        order = []
        order_lock = threading.Lock()
        b1_started = threading.Event()
        release_b1 = threading.Event()
        batch_done = threading.Event()

        def record(item):
            with order_lock:
                order.append(item)

        def fake(texto):
            if texto == "batch-one":
                record("batch-cue1")
                b1_started.set()
                if not release_b1.wait(5):
                    raise RuntimeError("cue1 travou")
                return "um"
            if texto == "live":
                record("live")
                return "ao-vivo"
            record(texto)
            return texto

        app.TRADUZ = fake
        cues = [
            {"id": "1", "start": "00:00:01.000", "end": "00:00:02.000", "text": "batch-one"},
            {"id": "2", "start": "00:00:03.000", "end": "00:00:04.000", "text": "batch-two"},
            {"id": "3", "start": "00:00:05.000", "end": "00:00:06.000", "text": "batch-three"},
        ]

        def run_batch():
            try:
                app.traduz_cues(cues, fake, lock=self.lock, modo="batch")
            finally:
                batch_done.set()

        t_batch = threading.Thread(target=run_batch, daemon=True)
        t_batch.start()
        self.assertTrue(b1_started.wait(5), "batch nao chegou na primeira cue")

        # DURANTE: o batch segura o lock no cue1; o live precisa esperar o cue terminar.
        t_live, live_result = start_live(self.base, "live")
        self.assertTrue(self.wait_until(lambda: getattr(self.lock, "_live_waiting", 0) >= 1, 2),
                        "live nao ficou esperando o cue batch")
        time.sleep(0.1)
        self.assertNotIn("live", order, "live atravessou o cue batch em andamento")
        self.assertEqual(live_result, {}, "live respondeu antes do batch soltar o cue")

        # DEPOIS: solta o cue1; o live entra antes do cue2 do batch.
        release_b1.set()
        t_live.join(timeout=5)
        t_batch.join(timeout=5)
        self.assertFalse(t_live.is_alive(), "live nao terminou")
        self.assertFalse(t_batch.is_alive(), "batch nao terminou")
        self.assertTrue(batch_done.is_set())
        self.assertEqual(live_result.get("status"), 200, live_result)
        self.assertEqual(live_result["body"]["cues"][0]["text"], "ao-vivo")
        self.assertEqual(order, ["batch-cue1", "live", "batch-two", "batch-three"])

    def test_two_live_requests_block_batch_until_both_finish(self):
        order = []
        order_lock = threading.Lock()
        b1_started = threading.Event()
        release_b1 = threading.Event()
        barrier = threading.Barrier(2)

        def record(item):
            with order_lock:
                order.append(item)

        def fake(texto):
            if texto == "batch-one":
                record("batch-cue1")
                b1_started.set()
                if not release_b1.wait(5):
                    raise RuntimeError("cue1 travou")
                return "um"
            if texto.startswith("live-"):
                record("live-start:" + texto)
                barrier.wait(timeout=5)
                record("live-end:" + texto)
                return texto
            record(texto)
            return texto

        app.TRADUZ = fake
        cues = [
            {"id": "1", "start": "00:00:01.000", "end": "00:00:02.000", "text": "batch-one"},
            {"id": "2", "start": "00:00:03.000", "end": "00:00:04.000", "text": "batch-two"},
            {"id": "3", "start": "00:00:05.000", "end": "00:00:06.000", "text": "batch-three"},
        ]
        batch_thread = threading.Thread(
            target=lambda: app.traduz_cues(cues, fake, lock=self.lock, modo="batch"),
            daemon=True)
        batch_thread.start()
        self.assertTrue(b1_started.wait(5), "batch nao chegou na primeira cue")

        t_a, res_a = start_live(self.base, "live-A")
        t_b, res_b = start_live(self.base, "live-B")
        self.assertTrue(self.wait_until(lambda: getattr(self.lock, "_live_waiting", 0) >= 2, 2),
                        f"esperados 2 lives aguardando, waiting={getattr(self.lock, '_live_waiting', None)}")
        release_b1.set()

        for t in (t_a, t_b, batch_thread):
            t.join(timeout=5)
            self.assertFalse(t.is_alive(), "thread travou")
        self.assertEqual(res_a.get("status"), 200, res_a)
        self.assertEqual(res_b.get("status"), 200, res_b)
        self.assertIn("batch-two", order)
        idx_b2 = order.index("batch-two")
        for end in ("live-end:live-A", "live-end:live-B"):
            self.assertIn(end, order, order)
            self.assertLess(order.index(end), idx_b2,
                            f"batch adquiriu antes de {end}: {order}")
        idx_b3 = order.index("batch-three")
        self.assertLess(idx_b2, idx_b3, order)

    def test_live_without_batch_does_not_wait_and_batch_yields_while_live_active(self):
        order = []
        entered = threading.Event()
        release = threading.Event()

        def fake(texto):
            if texto == "live":
                order.append("live-start")
                entered.set()
                if not release.wait(5):
                    raise RuntimeError("live travou")
                order.append("live-end")
                return "live"
            order.append(texto)
            return texto

        app.TRADUZ = fake
        t_live, live_result = start_live(self.base, "live")
        self.assertTrue(entered.wait(2), "live nao adquiriu o lock sem batch")
        self.assertEqual(order, ["live-start"])

        batch_acquired = threading.Event()

        def run_batch():
            self.lock.acquire_batch()
            order.append("batch-acquired")
            batch_acquired.set()
            self.lock.release()

        t_batch = threading.Thread(target=run_batch, daemon=True)
        t_batch.start()
        self.assertFalse(batch_acquired.wait(0.2),
                         "batch adquiriu enquanto o live estava ativo")

        release.set()
        t_live.join(timeout=5)
        t_batch.join(timeout=5)
        self.assertFalse(t_live.is_alive(), "live nao terminou")
        self.assertFalse(t_batch.is_alive(), "batch nao terminou")
        self.assertEqual(live_result.get("status"), 200, live_result)
        self.assertTrue(batch_acquired.is_set(), "batch nao adquiriu depois do live")
        self.assertEqual(order, ["live-start", "live-end", "batch-acquired"])

    def test_live_error_releases_lock_and_batch_continues(self):
        order = []
        entered = threading.Event()
        release = threading.Event()

        def fake_live(texto):
            order.append("live")
            entered.set()
            if not release.wait(5):
                raise RuntimeError("live travou")
            raise RuntimeError("modelo explodiu")

        app.TRADUZ = fake_live
        t_live, live_result = start_live(self.base, "live")
        self.assertTrue(entered.wait(2), "live nao entrou no modelo")
        self.assertEqual(getattr(self.lock, "_live_active", 0), 1)

        batch_done = threading.Event()

        def fake_batch(texto):
            order.append(texto)
            return texto

        cues = [
            {"id": "1", "start": "00:00:01.000", "end": "00:00:02.000", "text": "batch-one"},
            {"id": "2", "start": "00:00:03.000", "end": "00:00:04.000", "text": "batch-two"},
        ]

        def run_batch():
            app.traduz_cues(cues, fake_batch, lock=self.lock, modo="batch")
            batch_done.set()

        t_batch = threading.Thread(target=run_batch, daemon=True)
        t_batch.start()
        self.assertFalse(batch_done.wait(0.2),
                         "batch rodou enquanto o live ainda estava ativo")

        release.set()
        t_live.join(timeout=5)
        t_batch.join(timeout=5)
        self.assertFalse(t_live.is_alive(), "live nao terminou")
        self.assertFalse(t_batch.is_alive(), "batch travou apos erro do live")
        self.assertEqual(live_result.get("status"), 502, live_result)
        self.assertEqual(live_result["body"].get("error"), "translate_failed")
        self.assertTrue(batch_done.is_set(), "batch nao continuou depois do erro do live")
        self.assertEqual(order, ["live", "batch-one", "batch-two"])
        self.assertTrue(can_acquire(self.lock, "batch"), "lock ficou preso apos erro do live")

    def test_direct_translation_helpers_release_lock_on_error(self):
        lock = app.PrioridadeModelo()

        def boom(texto):
            raise RuntimeError("falha")

        def boom_timeout(texto):
            raise TimeoutError("timeout")

        for fn in (boom, boom_timeout):
            with self.subTest(fn=fn.__name__):
                with self.assertRaises((RuntimeError, TimeoutError)):
                    app.traduz_texto("Hello", fn, lock=lock, modo="live")
                self.assertTrue(can_acquire(lock, "batch"),
                                "erro no traduz_texto live nao soltou o lock")
                with self.assertRaises((RuntimeError, TimeoutError)):
                    app.traduz_texto("Hello", fn, lock=lock, modo="batch")
                self.assertTrue(can_acquire(lock, "live"),
                                "erro no traduz_texto batch nao soltou o lock")
                with self.assertRaises((RuntimeError, TimeoutError)):
                    app.traduz_cues(
                        [{"id": "1", "start": "s", "end": "e", "text": "Hello"},
                         {"id": "2", "start": "s", "end": "e", "text": "World"}],
                        fn, lock=lock, modo="batch")
                self.assertTrue(can_acquire(lock, "live"),
                                "erro no traduz_cues batch nao soltou o lock")

    def test_cues_responds_while_batch_job_running(self):
        app.TRADUZ = lambda texto: "t-" + texto
        started = threading.Event()
        release = threading.Event()

        def slow_traduzir(arq):
            started.set()
            release.wait(5)
            return app.Outcome("ok")

        with tempfile.TemporaryDirectory() as tmp:
            arq = os.path.join(tmp, "ep.mkv")
            pathlib.Path(arq).write_bytes(b"x" * 16)
            with mock.patch.object(app, "limpa_orfaos", return_value=0), \
                 mock.patch.object(app, "preflight_espaco", return_value=(True, "")), \
                 mock.patch.object(app, "precheca_arquivo", return_value=None), \
                 mock.patch.object(app, "traduzir", side_effect=slow_traduzir), \
                 mock.patch.object(app, "envia_callback", return_value=True):
                app.ESTADO = app.ExecutorState()
                st, body = post_job(self.base, {
                    "job_id": "job-p", "lease_token": "lease-p",
                    "path": arq, "fingerprint": "16:1",
                })
                self.assertEqual(st, 202, body)
                self.assertTrue(started.wait(2), "job batch nao iniciou")
                self.assertTrue(app.ESTADO.is_busy())

                t0 = time.time()
                st, body = post_cues(self.base, [
                    {"id": "0", "start": "00:00:01.000", "end": "00:00:02.000",
                     "text": "Hello"},
                ])
                elapsed = time.time() - t0
                self.assertEqual(st, 200, body)
                self.assertEqual(body["cues"][0]["text"], "t-Hello")
                self.assertLess(elapsed, 1.5, f"/cues demorou {elapsed:.2f}s atras do job")
                self.assertTrue(app.ESTADO.is_busy(), "job batch terminou cedo demais")

                release.set()
                self.assertTrue(self.wait_until(lambda: not app.ESTADO.is_busy(), 3),
                                "executor continuou busy")


if __name__ == "__main__":
    unittest.main(verbosity=2)
