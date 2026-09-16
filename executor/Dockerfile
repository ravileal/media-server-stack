# bus-executor — imagem descartavel que o webhook-bus executa por evento.
#
# Recebe o nome do comando em argv[1] (ENTRYPOINT) e o evento pelas variaveis
# WEBHOOK_BUS_EVENTO / WEBHOOK_BUS_EVENTO_ID / WEBHOOK_BUS_TENTATIVA. Sem estado
# e sem mounts: o container morre depois de cada execucao. A rede e definida
# pelo hub (--executor-rede). O runtime e python:3.12-slim; os comandos
# .sh usam bash, e as APIs do Sonarr/Transmission falam curl + jq.
FROM python:3.12-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends bash curl jq ca-certificates \
 && rm -rf /var/lib/apt/lists/*

COPY runner.py /runner.py
COPY scripts/ /scripts/

ENTRYPOINT ["python3", "/runner.py"]
