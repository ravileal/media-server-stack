#!/usr/bin/env python3
# ============================================================
# fake-registry/server.py — fake OCI registry for pipeline-capture.test.sh
#
# Usage: server.py <port> <state-dir>
#
# Reads <state-dir>/config.json on EVERY request, so a test case flips a knob
# by rewriting the file:
#   {"user": "...", "token": "...", "bearer": "test-bearer",
#    "digest": "sha256:<64 hex>", "fail": 0, "allow_anonymous": 0}
#
# Appends one JSON line per request to <state-dir>/requests.jsonl, with the
# method, the path and the two headers the capture contract turns on:
#   {"method":"HEAD","path":"/v2/o/r/manifests/t","status":200,
#    "headers":{"accept":"...","authorization":"Bearer ..."}}
#
# Routes, just enough for the capture flow:
#   GET  /token?...   requires Authorization: Basic <user:token>, or no header
#                     at all when allow_anonymous=1; 401 otherwise, 200
#                     {"token": <bearer>} when accepted.
#   HEAD /v2/<owner>/<repo>/manifests/<tag>
#                     requires Authorization: Bearer <bearer>; 200 with
#                     Docker-Content-Digest: <digest>, or 401 when the state file
#                     asks for fail=1.
# Everything else is 404.
# ============================================================
import base64
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = sys.argv[2]
LOCK = threading.Lock()


def config():
    try:
        with open(os.path.join(STATE, "config.json")) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def record(method, path, status, headers):
    line = json.dumps(
        {"method": method, "path": path, "status": status, "headers": headers},
        sort_keys=True,
    )
    with LOCK:
        with open(os.path.join(STATE, "requests.jsonl"), "a") as fh:
            fh.write(line + "\n")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def relevant_headers(self):
        return {
            "accept": self.headers.get("Accept", ""),
            "authorization": self.headers.get("Authorization", ""),
        }

    def basic_ok(self, cfg):
        userinfo = "%s:%s" % (cfg.get("user", ""), cfg.get("token", ""))
        want = "Basic " + base64.b64encode(userinfo.encode()).decode()
        return self.headers.get("Authorization", "") == want

    def reply(self, status, headers, body=b""):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)
        record(self.command, self.path, status, self.relevant_headers())

    def do_GET(self):
        if self.path.split("?", 1)[0] != "/token":
            self.reply(404, {})
            return
        cfg = config()
        if not (cfg.get("allow_anonymous") or self.basic_ok(cfg)):
            self.reply(401, {"WWW-Authenticate": 'Basic realm="registry"'})
            return
        body = json.dumps({"token": cfg.get("bearer", "test-bearer")}).encode()
        self.reply(200, {"Content-Type": "application/json"}, body)

    def do_HEAD(self):
        path = self.path.split("?", 1)[0]
        cfg = config()
        if not path.startswith("/v2/") or "/manifests/" not in path:
            self.reply(404, {})
            return
        want = "Bearer " + cfg.get("bearer", "test-bearer")
        if cfg.get("fail") or self.headers.get("Authorization", "") != want:
            self.reply(401, {})
            return
        tag = path.rsplit("/", 1)[1]
        digests = cfg.get("digests") or {}
        digest = digests.get(tag, cfg.get("digest", "sha256:" + "0" * 64))
        self.reply(200, {
            "Docker-Content-Digest": digest,
            "Content-Type": "application/vnd.oci.image.index.v1+json",
        })


def main():
    port = int(sys.argv[1])
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    # The port is printed so a caller that passes 0 can discover the bound one.
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
