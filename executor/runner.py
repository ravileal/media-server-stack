#!/usr/bin/env python3
"""runner.py — run ONE script from the allowlist directory.

The event-hub creates a disposable container of this image per delivery and passes:

  argv[1]             command name: a file under $EVENT_HUB_SCRIPTS_DIR (default
                      /scripts) without its extension
  argv[2:]            optional extra arguments, forwarded to the script as-is
  EVENT_HUB_EVENT     event JSON
  EVENT_HUB_EVENT_ID  event id
  EVENT_HUB_ATTEMPT   attempt number (1-based)

The interpreter follows the extension (INTERPRETERS, in priority order). A file with any
other extension is executed directly, so the kernel honours its shebang — that is how a
new language enters without touching this file. The allowlist is the directory itself:
nothing outside it runs, and a symlink pointing outside is refused.

stdout/stderr are inherited (the hub keeps them in `attempts.output`) and the script's
exit code is propagated: 0 = success, anything else = failure and the hub retries on the
subscriber backoff. An unknown command prints `unknown command: <name>` plus the names
that do exist and exits 64.

  runner.py --list    print the names this image dispatches, one per line, exit 0

Environment: EVENT_HUB_SCRIPTS_DIR (default /scripts).
"""

import os
import subprocess
import sys

SCRIPTS_DIR = os.environ.get("EVENT_HUB_SCRIPTS_DIR", "/scripts")

# Extension -> interpreter prefix, in resolution order: a name with two files (`foo.sh`
# and `foo.py`) resolves to the first extension of this tuple. The order is part of the
# contract, not an accident.
INTERPRETERS = (
    (".sh", ("bash",)),
    (".bash", ("bash",)),
    (".py", ("python3",)),
    (".js", ("node",)),
    (".cjs", ("node",)),
    (".mjs", ("node",)),
)

EXIT_UNKNOWN_COMMAND = 64
EXIT_CANNOT_EXECUTE = 126


class Allowlist:
    """The directory that defines what this image can run."""

    def __init__(self, directory):
        self.directory = os.path.realpath(directory)

    def holds(self, path):
        """True when `path` (following symlinks) stays inside the directory."""
        return os.path.dirname(os.path.realpath(path)) == self.directory

    def names(self):
        """Names dispatchable right now: known extension, or an executable file."""
        if not os.path.isdir(self.directory):
            return []
        found = set()
        for entry in os.listdir(self.directory):
            path = os.path.join(self.directory, entry)
            if not os.path.isfile(path) or not self.holds(path):
                continue
            root, extension = os.path.splitext(entry)
            if extension in dict(INTERPRETERS):
                found.add(root)
            elif os.access(path, os.X_OK):
                found.add(entry)
        return sorted(found)

    def resolve(self, name):
        """(argv prefix, path) for `name`, or None when it is not in the allowlist."""
        for extension, prefix in INTERPRETERS:
            path = os.path.join(self.directory, name + extension)
            if os.path.isfile(path) and self.holds(path):
                return list(prefix), path
        path = os.path.join(self.directory, name)
        if os.path.isfile(path) and self.holds(path) and os.access(path, os.X_OK):
            return [], path
        return None


def main(argv):
    allowlist = Allowlist(SCRIPTS_DIR)

    if len(argv) > 1 and argv[1] in ("--list", "-l"):
        for name in allowlist.names():
            print(name)
        return 0

    if len(argv) < 2 or not argv[1]:
        print(f"usage: <command> (a file name in {SCRIPTS_DIR}, without the extension)")
        return EXIT_UNKNOWN_COMMAND

    name = argv[1]
    target = allowlist.resolve(name)
    if target is None:
        print(f"unknown command: {name}")
        available = allowlist.names()
        if available:
            print("available: " + ", ".join(available))
        else:
            print(f"available: (none in {SCRIPTS_DIR})")
        return EXIT_UNKNOWN_COMMAND

    prefix, path = target
    try:
        return subprocess.run(prefix + [path] + argv[2:]).returncode
    except OSError as exc:
        print(f"cannot run {path}: {exc}", file=sys.stderr)
        return EXIT_CANNOT_EXECUTE


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
