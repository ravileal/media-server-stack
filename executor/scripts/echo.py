#!/usr/bin/env python3
"""echo.py — command de example/test: ecoa o event received e sai 0.

Usado pelo E2E do event-hub para provar que o container receives o event e que o
exit code 0 conta como success. Le o contexto das variaveis EVENT_HUB_*.
"""
import os

event_id = os.environ.get("EVENT_HUB_EVENT_ID", "")
tentativa = os.environ.get("EVENT_HUB_ATTEMPT", "")
event = os.environ.get("EVENT_HUB_EVENT", "")

print(f"echo: event_id={event_id} tentativa={tentativa}")
print(f"echo: event={event}")
