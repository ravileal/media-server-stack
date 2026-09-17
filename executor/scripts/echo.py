#!/usr/bin/env python3
"""echo.py — command de example/test: ecoa o event received e sai 0.

Usado pelo E2E do webhook-bus para provar que o container receives o event e que o
exit code 0 conta como success. Le o contexto das variaveis WEBHOOK_BUS_*.
"""
import os

event_id = os.environ.get("WEBHOOK_BUS_EVENT_ID", "")
tentativa = os.environ.get("WEBHOOK_BUS_ATTEMPT", "")
event = os.environ.get("WEBHOOK_BUS_EVENT", "")

print(f"echo: event_id={event_id} tentativa={tentativa}")
print(f"echo: event={event}")
