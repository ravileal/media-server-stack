#!/usr/bin/env python3
"""eco.py — comando de exemplo/teste: ecoa o evento recebido e sai 0.

Usado pelo E2E do webhook-bus para provar que o container recebe o evento e que o
exit code 0 conta como sucesso. Le o contexto das variaveis WEBHOOK_BUS_*.
"""
import os

evento_id = os.environ.get("WEBHOOK_BUS_EVENTO_ID", "")
tentativa = os.environ.get("WEBHOOK_BUS_TENTATIVA", "")
evento = os.environ.get("WEBHOOK_BUS_EVENTO", "")

print(f"eco: evento_id={evento_id} tentativa={tentativa}")
print(f"eco: evento={evento}")
