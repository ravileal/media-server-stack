#!/usr/bin/env python3
"""Notifica o operador: bot dedicado de alertas, depois o bot principal.

Ordem: bot de promos (se configurado em ~/.config/telegram-monitor/alerta.env),
bot do OpenCode (~/.config/opencode-telegram-bot/.env) e, por ultimo, o bridge
local do WhatsApp. Nada fica hardcoded no projeto.
"""
from __future__ import annotations

import json
import os
import urllib.parse
import urllib.request
import sys
from pathlib import Path

ENV = Path.home() / ".config" / "opencode-telegram-bot" / ".env"
ALERTA_ENV = Path.home() / ".config" / "telegram-monitor" / "alerta.env"


def _read(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    try:
        linhas = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return values
    for line in linhas:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip().strip("'\"")
    return values


def _config() -> tuple[str, str]:
    values = _read(ENV)
    # No executor do hub os .env do host nao existem: os valores vem do ambiente
    # (stage env), repassados pelo hub a partir do .env do stack.
    return (
        values.get("TELEGRAM_BOT_TOKEN") or os.environ.get("TELEGRAM_BOT_TOKEN", ""),
        values.get("TELEGRAM_ALLOWED_USER_ID") or os.environ.get("TELEGRAM_ALLOWED_USER_ID", ""),
    )


def _alerta() -> tuple[str, str]:
    values = _read(ALERTA_ENV)
    return (
        values.get("TELEGRAM_ALERT_TOKEN") or os.environ.get("TELEGRAM_ALERT_TOKEN", ""),
        values.get("TELEGRAM_ALERT_CHAT") or os.environ.get("TELEGRAM_ALERT_CHAT", ""),
    )


def send_telegram(text: str, token: str = "", chat: str = "") -> bool:
    if not token or not chat:
        return False
    data = urllib.parse.urlencode({
        "chat_id": chat,
        "text": text[:3900],
        "disable_web_page_preview": "true",
    }).encode()
    request = urllib.request.Request(f"https://api.telegram.org/bot{token}/sendMessage", data=data)
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            return response.status == 200
    except Exception:
        return False


def send_zap(text: str) -> bool:
    """Bridge local do WhatsApp (zap-notify.service) em 127.0.0.1:8787."""
    data = json.dumps({"text": text}).encode()
    request = urllib.request.Request(
        "http://127.0.0.1:8787/send", data=data,
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return response.status == 200
    except Exception:
        return False


def send(text: str) -> bool:
    for token, chat in (_alerta(), _config()):
        if send_telegram(text, token, chat):
            return True
    return send_zap(text)


if __name__ == "__main__":
    texto = " ".join(sys.argv[1:]).strip() or "Monitor DDR5: canal de notificacao ativo."
    raise SystemExit(0 if send(texto) else 1)
