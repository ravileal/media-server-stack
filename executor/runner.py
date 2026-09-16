#!/usr/bin/env python3
"""runner.py — resolve o comando do assinante e o executa dentro do container.

O webhook-bus cria um container descartavel desta imagem por execucao e passa:

  argv[1]                    nome do comando (sem extensao)
  WEBHOOK_BUS_EVENTO         evento em JSON
  WEBHOOK_BUS_EVENTO_ID      id do evento
  WEBHOOK_BUS_TENTATIVA      numero da tentativa

O comando e resolvido em /scripts/<nome>.py (python3) ou /scripts/<nome>.sh (bash).
A allowlist e o proprio diretorio: nada fora de /scripts roda. stdout/stderr sao
herdados e o exit code do script e propagado (0 = sucesso, != 0 = falha -> o hub
retenta pelo backoff do assinante). Nome inexistente -> 64.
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
    nomes = []
    for arq in os.listdir(DIR):
        raiz, ext = os.path.splitext(arq)
        if ext in INTERPRETADOR and os.path.isfile(os.path.join(DIR, arq)):
            nomes.append(raiz)
    return sorted(nomes)


def resolver(nome):
    """Devolve (caminho, interpretador) ou None se o nome nao existir em /scripts."""
    for ext, interp in INTERPRETADOR.items():
        caminho = os.path.join(DIR, nome + ext)
        real = os.path.realpath(caminho)
        if os.path.dirname(real) == os.path.realpath(DIR) and os.path.isfile(caminho):
            return caminho, interp
    return None


def main(argv):
    if len(argv) < 2 or not argv[1]:
        print("uso: <comando> (o nome do arquivo em /scripts, sem extensao)")
        return 64

    nome = argv[1]
    alvo = resolver(nome)
    if alvo is None:
        print(f"comando desconhecido: {nome}")
        disp = disponiveis()
        if disp:
            print("disponiveis: " + ", ".join(disp))
        else:
            print("disponiveis: (nenhum)")
        return 64

    caminho, interp = alvo
    try:
        proc = subprocess.run(interp + [caminho])
    except OSError as exc:
        print(f"falha ao executar {caminho}: {exc}", file=sys.stderr)
        return 126
    return proc.returncode


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
