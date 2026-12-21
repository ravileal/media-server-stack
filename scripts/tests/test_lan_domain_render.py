#!/usr/bin/env python3
"""test_lan_domain_render.py — Frente K: nomes compostos LAN+VPN no render.

O operador acessa o stack de teste pelo nome composto
anideck.test.ravipc-cachy.local (servico + LAN_DOMAIN do stack + dominio
VPN do host). Antes: o render so gerava sufixos simples (anime.test,
anime.ravipc-cachy.local) — o composto nao existia em nenhum server_name e
o pedido na porta do teste caia no default_server por acidente, nao por nome.
"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
RENDER = REPO / "scripts" / "lan-domain-render.py"

CONF = """\
server {
    listen 80 default_server;
    server_name anime.localhost anideck.localhost;
    location / { proxy_pass http://anideck:8481; }
}
server {
    listen 80;
    server_name plex.localhost;
    location / { proxy_pass http://plex:32400; }
}
"""


def render(text, *dominios, suffix=""):
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "in.conf"
        dst = Path(td) / "out.conf"
        src.write_text(text)
        env = {"LAN_DOMAIN_SUFFIX": suffix, "PATH": "/usr/bin:/bin"}
        r = subprocess.run(
            [sys.executable, str(RENDER), str(src), str(dst), *dominios],
            capture_output=True, text=True, env=env,
        )
        assert r.returncode == 0, r.stderr
        return dst.read_text()


class TestLanDomainRender(unittest.TestCase):
    def test_composto_lan_vpn_gerado(self):
        out = render(CONF, "test", "ravipc-cachy.local")
        self.assertIn("anideck.test.ravipc-cachy.local", out)
        self.assertIn("anime.test.ravipc-cachy.local", out)
        self.assertIn("plex.test.ravipc-cachy.local", out)

    def test_simples_seguem_gerados(self):
        out = render(CONF, "test", "ravipc-cachy.local")
        for nome in ("anime.test", "anideck.test", "anime.ravipc-cachy.local",
                     "anideck.ravipc-cachy.local", "plex.test"):
            self.assertIn(nome, out)

    def test_idempotente_sem_duplicar(self):
        once = render(CONF, "test", "ravipc-cachy.local")
        twice = render(once, "test", "ravipc-cachy.local")
        self.assertEqual(once, twice)
        self.assertEqual(twice.count("anideck.test.ravipc-cachy.local"), 1)

    def test_um_dominio_so_nao_inventa_composto(self):
        out = render(CONF, "test")
        self.assertIn("anideck.test", out)
        self.assertNotIn("anideck.test.", out.split("anideck.test;", 1)[0].rsplit("anideck.test", 1)[-1])

    def test_explicito_vence_sem_duplicar(self):
        conf = CONF.replace(
            "server_name anime.localhost anideck.localhost;",
            "server_name anime.localhost anideck.test.ravipc-cachy.local anideck.localhost;",
        )
        out = render(conf, "test", "ravipc-cachy.local")
        self.assertEqual(out.count("anideck.test.ravipc-cachy.local"), 1)


if __name__ == "__main__":
    unittest.main()
