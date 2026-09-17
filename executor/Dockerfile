# bus-executor — image disposable que o webhook-bus runs por event.
#
# Receives o name do command em argv[1] (ENTRYPOINT) e o event pelas variaveis
# WEBHOOK_BUS_EVENT / WEBHOOK_BUS_EVENT_ID / WEBHOOK_BUS_ATTEMPT. Sem estado
# e sem mounts: o container morre depois de cada run. A network e definida
# pelo hub (--executor-network). O runtime e python:3.12-slim; os commands
# .sh usam bash, e as APIs do Sonarr/Transmission falam curl + jq.
FROM python:3.12-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends bash curl jq ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY runner.py /runner.py
COPY scripts/ /scripts/

ENTRYPOINT ["python3", "/runner.py"]
