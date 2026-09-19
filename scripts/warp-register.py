#!/usr/bin/env python3
"""Generate a WireGuard config for Cloudflare WARP, for gluetun to consume.

Why this exists: gluetun's custom WireGuard mode needs a WireGuard config, but the official
Cloudflare client (the one the `caomingjun/warp` image runs) never exposes one. This registers
a free WARP identity through the same API endpoint the community tool `wgcf` uses, and writes
a regular WireGuard config.

Idempotent: an existing config is kept as is — pass --force to register a new identity. The
output holds a private key, so it must stay out of git (vpn/ is gitignored). Nothing secret is
printed: only the peer key prefix and the endpoint.
"""
import argparse
import base64
import json
import pathlib
import subprocess
import sys
import urllib.request

API = "https://api.cloudflareclient.com/v0a2158/reg"
HEADERS = {
    "User-Agent": "okhttp/3.12.1",
    "CF-Client-Version": "a-6.10-2158",
    "Content-Type": "application/json",
}
# engage.cloudflareclient.com, IPv4. The peer public key below is the same for every WARP
# config; it comes back in the registration response and is used from there.
FALLBACK_ENDPOINT = "162.159.192.1"
FALLBACK_PORT = "2408"
KEY_TMP = pathlib.Path("/tmp/.warp-key.pem")


def keypair():
    """X25519 keypair via openssl — the raw key is the last 32 bytes of the DER."""
    subprocess.run(["openssl", "genpkey", "-algorithm", "X25519", "-out", str(KEY_TMP)], check=True)
    try:
        priv = subprocess.run(["openssl", "pkey", "-in", str(KEY_TMP), "-outform", "DER"],
                              capture_output=True, check=True).stdout[-32:]
        pub = subprocess.run(["openssl", "pkey", "-in", str(KEY_TMP), "-pubout", "-outform", "DER"],
                             capture_output=True, check=True).stdout[-32:]
    finally:
        KEY_TMP.unlink(missing_ok=True)
    return base64.b64encode(priv).decode(), base64.b64encode(pub).decode()


def register(public_key):
    body = json.dumps({
        "key": public_key,
        "install_id": "",
        "fcm_token": "",
        "tos": subprocess.run(["date", "-u", "+%Y-%m-%dT%H:%M:%S.000Z"],
                              capture_output=True, text=True).stdout.strip(),
        "model": "PC",
        "serial_number": "",
        "locale": "en_US",
    }).encode()
    request = urllib.request.Request(API, data=body, method="POST", headers=HEADERS)
    return json.load(urllib.request.urlopen(request, timeout=25))


def main():
    ap = argparse.ArgumentParser(description="Generate a WARP WireGuard config for gluetun.")
    ap.add_argument("--out", default="vpn/warp.conf", help="output config path")
    ap.add_argument("--force", action="store_true", help="register a new identity even if one exists")
    args = ap.parse_args()

    out = pathlib.Path(args.out)
    if out.exists() and "PrivateKey" in out.read_text() and not args.force:
        print(f"   {out} already exists — kept (use --force to register a new identity)")
        return 0

    print("   registering a WARP identity (WireGuard path)...")
    try:
        private_key, public_key = keypair()
    except Exception as exc:  # openssl missing or failed
        print(f"!! openssl failed to generate the keypair: {exc}", file=sys.stderr)
        return 1

    try:
        response = register(public_key)
    except Exception as exc:  # offline, API changed, rate limited
        print(f"!! WARP registration failed: {exc}", file=sys.stderr)
        print("   use VPN=warp to fall back to the WARP container image", file=sys.stderr)
        return 1

    config = response.get("config", {})
    peer = (config.get("peers") or [{}])[0]
    address = (config.get("interface", {}).get("addresses") or {}).get("v4", "172.16.0.2")
    endpoint = (peer.get("endpoint") or {}).get("host") or f"{FALLBACK_ENDPOINT}:{FALLBACK_PORT}"
    host, _, port = endpoint.partition(":")
    ip = subprocess.run(["getent", "ahostsv4", host], capture_output=True, text=True).stdout.split()
    endpoint_ip = ip[0] if ip else FALLBACK_ENDPOINT

    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(
        "[Interface]\n"
        f"PrivateKey = {private_key}\n"
        f"Address = {address}/32\n"
        "DNS = 1.1.1.1\n"
        "MTU = 1280\n"
        "\n"
        "[Peer]\n"
        f"PublicKey = {peer.get('public_key', '')}\n"
        "AllowedIPs = 0.0.0.0/0, ::/0\n"
        f"Endpoint = {endpoint_ip}:{port or FALLBACK_PORT}\n"
    )
    out.chmod(0o600)
    print(f"   {out} written (mode 600) | peer {peer.get('public_key', '')[:16]}... | {endpoint_ip}:{port or FALLBACK_PORT}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
