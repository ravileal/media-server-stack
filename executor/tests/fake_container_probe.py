#!/usr/bin/env python3
"""Fake `docker exec` handler for container-internal HTTP probes.

Used by the smoke/compat/runtime tests to model the REAL topology: the
executor cannot curl the target on 127.0.0.1, so the script must run its
probe through `docker exec <container> ...` (curl/node/python3/wget). This
helper emulates those tools inside the fake container, backed by the test's
HTTP table ($FAKE_STATE/http.json), and stores container temp files for the
fake `docker cp` to copy out.

Usage: fake_container_probe.py <state-dir> <container> <command...>
Env: FAKE_CONTAINER_TOOLS (space-separated available tools; default all),
     FAKE_HTTP_TABLE (default <state>/http.json).
"""
import base64
import json
import os
import sys

STATE = sys.argv[1]
CONTAINER = sys.argv[2]
CMD = sys.argv[3:]
TOOLS = os.environ.get("FAKE_CONTAINER_TOOLS", "curl python3 node wget").split()
TABLE_PATH = os.environ.get("FAKE_HTTP_TABLE") or os.path.join(STATE, "http.json")


def allowed(tool):
    if tool not in TOOLS:
        sys.stderr.write("fake-container: %s not available\n" % tool)
        sys.exit(127)


def container_file(tmp):
    safe = tmp.replace("/", "_")
    d = os.path.join(STATE, "cfiles")
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, "%s__%s" % (CONTAINER, safe))


def load_table():
    try:
        with open(TABLE_PATH) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def perform(method, url, out, timeout):
    from urllib.parse import urlsplit

    parts = urlsplit(url)
    path = parts.path or "/"
    if parts.query:
        path += "?" + parts.query
    table = load_table()
    entry = table.get(method + " " + path)
    if entry is None:
        entry = table.get(path)
    if entry is None:
        entry = {"status": "404", "body": {}}
    if str(entry.get("fail", False)).lower() == "true":
        sys.exit(7)
    status = str(entry.get("status", "200"))
    if "body_b64" in entry:
        data = base64.b64decode(entry["body_b64"])
    else:
        body = entry.get("body", "")
        if isinstance(body, str):
            data = body.encode()
        else:
            data = json.dumps(body, separators=(",", ":")).encode()
    with open(container_file(out), "wb") as fh:
        fh.write(data)
    effect = entry.get("effect", "")
    if effect == "throttled":
        open(os.path.join(STATE, "ffmpeg-counts"), "w").write("1 1\n")
    elif effect == "stopped":
        open(os.path.join(STATE, "ffmpeg-counts"), "w").write("0 0\n")
    elif effect == "started":
        open(os.path.join(STATE, "ffmpeg-counts"), "w").write("1 0\n")
    print(status)
    sys.exit(0)


def main():
    if not CMD:
        sys.exit(127)
    tool = CMD[0]

    if tool == "python" and "-c" in CMD and "/proc" in CMD[CMD.index("-c") + 1]:
        counts = os.path.join(STATE, "ffmpeg-counts")
        if os.path.exists(counts):
            sys.stdout.write(open(counts).read())
        else:
            sys.stdout.write("1 0\n")
        sys.exit(0)

    if tool in ("python", "python3") and "-c" in CMD:
        idx = CMD.index("-c")
        script = CMD[idx + 1]
        rest = CMD[idx + 2:]
        if "os.listdir" in script:
            counts = os.path.join(STATE, "ffmpeg-counts")
            sys.stdout.write(open(counts).read() if os.path.exists(counts) else "1 0\n")
            sys.exit(0)
        if "translate.tmp.mkv" in script:
            sys.exit(1 if os.path.exists(os.path.join(STATE, "leftover-tmp")) else 0)
        if "urllib.request" in script:
            allowed("python3")
            if len(rest) >= 4 and "open(out" in script:
                perform(rest[0], rest[1], rest[2], rest[3])
            if "urlopen" in script and os.path.exists(os.path.join(STATE, "sidecar-unready")):
                sys.exit(1)
            sys.exit(0)
    if tool == "chown":
        if os.path.exists(os.path.join(STATE, "fail-chown")):
            sys.stderr.write("fake-container: chown failed\n")
            sys.exit(1)
        if len(CMD) >= 3 and CMD[1] == "1000:1000" and CMD[2] == "/tmp/smoke-ep.mkv":
            with open(os.path.join(STATE, "chown.log"), "a") as fh:
                fh.write(" ".join(CMD) + "\n")
            sys.exit(0)
        sys.exit(1)
    if tool == "cat":
        cat_files = {
            "/tmp/hub-events.jsonl": "hub-events.jsonl",
            "/tmp/anideck-callbacks.jsonl": "anideck-callbacks.jsonl",
        }
        if len(CMD) > 1 and CMD[1] in cat_files:
            path = os.path.join(STATE, cat_files[CMD[1]])
            if os.path.exists(path):
                sys.stdout.write(open(path).read())
                sys.exit(0)
        sys.exit(1)
    if tool == "ffprobe":
        path = os.path.join(STATE, "container-ffprobe.json")
        if os.path.exists(path):
            sys.stdout.write(open(path).read())
        else:
            sys.stdout.write('{"streams":[]}')
        sys.exit(0)
    if tool == "node" and "-e" in CMD:
        idx = CMD.index("-e")
        script = CMD[idx + 1]
        rest = CMD[idx + 2:]
        if "process.exit(r.ok?0:1)" in script:
            sys.exit(1 if os.path.exists(os.path.join(STATE, "sidecar-unready")) else 0)
        if "typeof fetch" in script:
            allowed("node")
            sys.exit(0)
        if "node:fs" in script:
            allowed("node")
            if len(rest) >= 4:
                perform(rest[0], rest[1], rest[2], rest[3])
            sys.exit(1)
    if tool == "curl":
        if "--version" in CMD:
            allowed("curl")
            sys.exit(0)
        allowed("curl")
        method = "GET"
        out = None
        url = None
        i = 1
        while i < len(CMD):
            a = CMD[i]
            if a == "-X" and i + 1 < len(CMD):
                method = CMD[i + 1]
                i += 2
                continue
            if a == "-o" and i + 1 < len(CMD):
                out = CMD[i + 1]
                i += 2
                continue
            if a in ("--max-time", "-w", "--silent", "--show-error", "-sS") and i + 1 < len(CMD) and a in ("--max-time", "-w"):
                i += 2
                continue
            if a.startswith("-"):
                i += 1
                continue
            url = a
            i += 1
        if out and url:
            perform(method, url, out, "5")
        sys.exit(1)
    if tool == "wget":
        if "--version" in CMD or "--help" in CMD:
            allowed("wget")
            sys.exit(0)
        allowed("wget")
        sys.exit(0)
    if tool == "sh" and "-c" in CMD:
        idx = CMD.index("-c")
        script = CMD[idx + 1]
        rest = CMD[idx + 2:]
        if "command -v wget" in script:
            allowed("wget")
            sys.exit(0)
        if "wget -q -S" in script and len(rest) >= 5:
            allowed("wget")
            perform(rest[2], rest[4], rest[1], rest[3])
    sys.stderr.write("fake-container: unsupported exec: %s\n" % " ".join(CMD))
    sys.exit(127)


if __name__ == "__main__":
    main()
