# Aviso: event-hub foi renomeado para Nervature

O projeto event-hub foi renomeado para **Nervature** (repo `ravileal/nervature`, tagline "O sistema nervoso da sua infraestrutura").

Atualize referências em `docker-compose.hub.yml`, `setup.sh`, documentação e skills:
- `HUB_IMAGE` agora é `nervature:local` (`event-hub:local` segue como alias da mesma imagem por uma release);
- serviço systemd `nervature.service` (`event-hub-host.service` é alias);
- imagem publicada `ghcr.io/ravileal/nervature`;
- nova skill `nervature-deploy-trigger` (`event-hub-deploy-trigger` é stub de alias).

Namespaces e contratos de config NÃO mudaram: `.event-hub.yml` continua válido, `X-Event-Hub-*` e o ID de pipeline `event-hub` foram preservados. Confirme que os pipelines de deploy e o trigger de pipeline ainda funcionam com o nome novo.
