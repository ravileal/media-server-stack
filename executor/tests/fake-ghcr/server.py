#!/usr/bin/env python3
# ============================================================
# fake-ghcr/server.py — fake GitHub packages API for prune tests
#
# Usage: server.py <port> <state-dir>
#
# Reads <state-dir>/config.json on EVERY request:
#   {"token": "...", "versions": [...], "fail_list": 0,
#    "fail_delete_ids": [123]}
#
# Routes:
#   GET /users/<owner>/packages/container/<package>/versions[?page=...]
#       200 JSON array (or 500 when fail_list=1), requires auth.
#   DELETE /users/<owner>/packages/container/<package>/versions/<id>
#       204 no body (or 500 when id in fail_delete_ids), requires auth.
# Records every request as one JSON line in <state-dir>/requests.jsonl.
# ============================================================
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


def record(method, path, status, authorization):
    line = json.dumps(
        {
            "method": method,
            "path": path,
            "status": status,
            "authorization": authorization,
        },
        sort_keys=True,
    )
    with LOCK:
        with open(os.path.join(STATE, "requests.jsonl"), "a") as fh:
            fh.write(line + "\n")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def auth_ok(self, cfg):
        token = cfg.get("token", "")
        provided = self.headers.get("Authorization", "")
        return provided in ("Bearer " + token, "token " + token)

    def reply(self, status, body=b"", content_type="application/json"):
        self.send_response(status)
        if body:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)
        record(
            self.command,
            self.path,
            status,
            self.headers.get("Authorization", ""),
        )

    def do_GET(self):
        cfg = config()
        path = self.path.split("?", 1)[0]
        if not (
            path.startswith("/users/")
            and "/packages/container/" in path
            and path.endswith("/versions")
        ):
            self.reply(404, b'{"message":"not found"}')
            return
        if not self.auth_ok(cfg):
            self.reply(401, b'{"message":"bad credentials"}')
            return
        if cfg.get("fail_list"):
            self.reply(500, b'{"message":"list failed"}')
            return
        body = json.dumps(cfg.get("versions", [])).encode()
        self.reply(200, body)

    def do_DELETE(self):
        cfg = config()
        path = self.path.split("?", 1)[0]
        parts = path.strip("/").split("/")
        # users/<owner>/packages/container/<package>/versions/<id>
        if not (
            len(parts) == 7
            and parts[0] == "users"
            and parts[2] == "packages"
            and parts[3] == "container"
            and parts[5] == "versions"
        ):
            self.reply(404, b'{"message":"not found"}')
            return
        if not self.auth_ok(cfg):
            self.reply(401, b'{"message":"bad credentials"}')
            return
        try:
            version_id = int(parts[6])
        except ValueError:
            version_id = parts[6]
        fail_ids = cfg.get("fail_delete_ids", [])
        if version_id in fail_ids or str(version_id) in [str(v) for v in fail_ids]:
            self.reply(500, b'{"message":"delete failed"}')
            return
        self.reply(204)


def main():
    port = int(sys.argv[1])
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
