# M2d — env por subscriber/etapa (fechar o vazamento global)

Data: 2026-12-05 · Repos: `event-hub` (env por subscriber) + `media-stack` (config)

## Intenção

No M1/M2a, `--executor-env` do hub é **global**: todo command container recebe a mesma lista
(incluindo `DEPLOY_REGISTRY_TOKEN`). O M2a já permite `stage.env` por etapa, mas o worker o
resolve do ambiente do hub e o vazamento global continua. O M2d fecha isso: um subscriber/etapa
declara quais nomes quer, e o hub injeta **apenas** esses no container desse command.

## Objetivos (M2d-a)

1. Subscriber `kind=command` ganha `env: Vec<String>` (nomes), reconciliado, persistido e exposto
   na API, com o mesmo contrato de `stage.env` no motor.
2. `command::deliver` mescla `subscriber.env` (resolvido do ambiente do hub) ao env da entrega;
   segredos não são mais o caminho padrão de `config.env`.
3. media-stack: `DEPLOY_REGISTRY_TOKEN` (e equivalentes) deixam de ser repassados via
   `--executor-env` global; ficam declarados no `env` das etapas capture/deploy e no `.env` do
   stack.
4. Prova: `docker inspect` de um container de command não-pipeline não mostra o token; os
   containers de pipeline mostram apenas os nomes declarados.

## Não-objetivos (M2d-a)

- Secret store em arquivo (M2d-b): o valor ainda vive no ambiente do hub; `docker inspect hub`
  ainda o mostra. O ganho principal é o isolamento entre commands.
- Criptografia em repouso, rotação automática, UI.

## Desenho

- `SubscriberConfig`/`CachedSubscriber`/`NewSubscriberRequest`/`SubscriberSummary`: novo campo
  `env: Vec<String>` (default `[]`), coluna `env TEXT NOT NULL DEFAULT '[]'`.
- Reconcile compara o campo; `provision::aplicar` envia a lista normalizada (trim, dedupe).
- `command::deliver`: `env = montar_env(event) + env_do_executor(config, subscriber.env)` — hoje
  `env_do_executor` só usa `config.env`; passa a receber os nomes do subscriber também.
- `db::subscribers` (create/update): persiste `env` como JSON.
- media-stack: remove segredos do `--executor-env` global; mantém `DEPLOY_PROJECT/SERVICE/DIR/
  FILES/STACK_DIR` (não-segredos) global; credenciais só no `env` das etapas do pipeline (já
  declarado no M2c) e no `.env` do stack.

## Riscos

- **Leitura de env por nome:** o hub resolve o valor do seu próprio processo; se o nome não
  existir, vira aviso (como hoje) e a etapa roda sem ele. Teste deve cobrir ausência.
- **Compatibilidade:** configs antigas sem `env` defaultam para `[]`; reconcile sem divergência.
- **Dois caminhos:** estágio (`stage.env`) e subscriber estático (`subscriber.env`) coexistem;
  o motor só usa o do stage. Documentar.
- **M2d-b:** secret store em arquivo para tirar o valor do `docker inspect hub`.
