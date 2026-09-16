# bus-executor — imagem descartavel que o webhook-bus executa por evento.
#
# Recebe o nome do comando em argv[1] (ENTRYPOINT) e o evento pelas variaveis
# WEBHOOK_BUS_EVENTO / WEBHOOK_BUS_EVENTO_ID / WEBHOOK_BUS_TENTATIVA. Sem rede,
# sem estado, sem mounts: o container morre depois de cada execucao.
FROM python:3.12-slim

COPY runner.py /runner.py
COPY scripts/ /scripts/

ENTRYPOINT ["python3", "/runner.py"]
