#!/usr/bin/env python3
"""Gera as chaves efemeras e os confs do perfil VPN mockado (servidor+peer).

Mesmo padrao de material do scripts/warp-register.py: par X25519 via
openssl (ultimos 32 bytes do DER), arquivo 0600, e so prefixo de chave
PUBLICA vai ao stdout — chave privada nunca e' impressa. O diretorio e'
criado 0700 e recusar-se a sobrescrever conf existente nomeia o erro:
cada run mockada nasce com material fresco e o destroi no teardown.
"""
import argparse
import base64
import os
import pathlib
import subprocess
import sys


def keypair(key_tmp):
    """X25519 keypair via openssl — os ultimos 32 bytes do DER, como o warp-register."""
    subprocess.run(["openssl", "genpkey", "-algorithm", "X25519", "-out", str(key_tmp)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        priv = subprocess.run(["openssl", "pkey", "-in", str(key_tmp), "-outform", "DER"],
                              capture_output=True, check=True).stdout[-32:]
        pub = subprocess.run(["openssl", "pkey", "-in", str(key_tmp), "-pubout", "-outform", "DER"],
                             capture_output=True, check=True).stdout[-32:]
    finally:
        key_tmp.unlink(missing_ok=True)
    return base64.b64encode(priv).decode(), base64.b64encode(pub).decode()


def write_conf(path, text):
    if path.exists():
        raise SystemExit(f"wg-mock-gen: {path} ja existe; recuso sobrescrever (chaves devem ser frescas por run)")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as fh:
        fh.write(text)


def main():
    ap = argparse.ArgumentParser(description="Gera chaves/conf efemeros do WireGuard mockado.")
    ap.add_argument("--dir", required=True, help="diretorio (virar 0700) dos confs server.conf/peer.conf")
    ap.add_argument("--endpoint", default="10.255.255.2:51820", help="endpoint interno do servidor (IP:porta)")
    ap.add_argument("--server-address", default="10.255.254.1/24", help="Address da iface do servidor no tunel")
    ap.add_argument("--peer-address", default="10.255.254.2/32", help="Address do peer (gluetun) no tunel")
    ap.add_argument("--dns", default="10.255.254.1", help="DNS do tunel (dnsmasq local do mock)")
    ap.add_argument("--mtu", default="1280", help="MTU do peer, espelhando o conf WARP real")
    args = ap.parse_args()

    out = pathlib.Path(args.dir)
    out.mkdir(parents=True, exist_ok=True)
    os.chmod(out, 0o700)
    key_tmp = out / ".wg-mock-key.pem"
    try:
        server_priv, server_pub = keypair(key_tmp)
        peer_priv, peer_pub = keypair(key_tmp)
    except Exception as exc:  # openssl ausente/falhou: nomeia e aborta sem conf parcial
        print(f"wg-mock-gen: openssl falhou ao gerar keypairs: {exc}", file=sys.stderr)
        return 1

    server_conf = (
        "[Interface]\n"
        f"PrivateKey = {server_priv}\n"
        f"Address = {args.server_address}\n"
        "ListenPort = 51820\n"
        "\n"
        "[Peer]\n"
        f"PublicKey = {peer_pub}\n"
        "AllowedIPs = 0.0.0.0/0\n"
    )
    peer_conf = (
        "[Interface]\n"
        f"PrivateKey = {peer_priv}\n"
        f"Address = {args.peer_address}\n"
        f"DNS = {args.dns}\n"
        f"MTU = {args.mtu}\n"
        "\n"
        "[Peer]\n"
        f"PublicKey = {server_pub}\n"
        "AllowedIPs = 0.0.0.0/0\n"
        f"Endpoint = {args.endpoint}\n"
    )
    write_conf(out / "server.conf", server_conf)
    write_conf(out / "peer.conf", peer_conf)
    # So prefixos de chave publica + endpoint: o segredo nunca vai ao log.
    print(f"wg-mock-gen: server={server_pub[:16]}... peer={peer_pub[:16]}... endpoint={args.endpoint} dir={out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
