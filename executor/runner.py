#!/usr/bin/env python3
"""runner.py — resolve o command do subscriber e o runs dentro do container.

O webhook-bus creates um container disposable desta image por run e passa:

  argv[1]                    name do command (sem extensao)
  WEBHOOK_BUS_EVENT         event em JSON
  WEBHOOK_BUS_EVENT_ID      id do event
  WEBHOOK_BUS_ATTEMPT      numero da tentativa

O command e resolvido em /scripts/<name>.py (python3) ou /scripts/<name>.sh (bash).
A allowlist e o proprio directory: nada fora de /scripts roda. stdout/stderr sao
herdados e o exit code do script e propagado (0 = success, != 0 = failure -> o hub
retenta pelo backoff do subscriber). Name missing -> 64.
"""
import os
import subprocess
import sys

DIR = os.environ.get("WEBHOOK_BUS_SCRIPTS_DIR", "/scripts")

INTERPRETADOR = {
    ".py": ["python3"],
    ".sh": ["bash"],
}


def disponiveis():
    if not os.path.isdir(DIR):
        return []
    names = []
    for arq in os.listdir(DIR):
        raiz, ext = os.path.splitext(arq)
        if ext in INTERPRETADOR and os.path.isfile(os.path.join(DIR, arq)):
            names.append(raiz)
    return sorted(names)


def resolve(name):
    """Devolve (path, interpretador) ou None se o name nao existir em /scripts."""
    for ext, interp in INTERPRETADOR.items():
        path = os.path.join(DIR, name + ext)
        real = os.path.realpath(path)
        if os.path.dirname(real) == os.path.realpath(DIR) and os.path.isfile(path):
            return path, interp
    return None


def main(argv):
    if len(argv) < 2 or not argv[1]:
        print("uso: <command> (o name do file em /scripts, sem extensao)")
        return 64

    name = argv[1]
    target = resolve(name)
    if target is None:
        print(f"command unknown: {name}")
        disp = disponiveis()
        if disp:
            print("disponiveis: " + ", ".join(disp))
        else:
            print("disponiveis: (nenhum)")
        return 64

    path, interp = target
    try:
        proc = subprocess.run(interp + [path])
    except OSError as exc:
        print(f"failure ao run {path}: {exc}", file=sys.stderr)
        return 126
    return proc.returncode


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
