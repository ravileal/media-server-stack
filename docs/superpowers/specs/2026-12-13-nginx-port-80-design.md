# Nginx gerenciado na porta 80 — design

Status: aprovado e implementado em 2026-12-13 (T1–T4), com a onda de fixes da revisão final aplicada.

## Intenção

O operador quer que o nginx gerenciado pelo nerv (`anime2-nginx`, `nginx.generated.conf`) assuma a porta 80, para que nomes publicados via mDNS pelo nerv abram direto, sem `/etc/hosts` manual nem `default_server` do Plex. Decide também migrar **todas** as rotas que hoje só o nginx do Plex serve.

## Goals

- `anime2-nginx` publica `80:80`; o nginx do Plex passa a `8091:80`.
- Todas as rotas do `nginx.conf` do Plex existem no template gerenciado (`/opt/stacks/anime2/nginx/nginx.conf`), resolvendo os 2 conflitos.
- `nrv nginx apply` regenera o `nginx.generated.conf` com as rotas migradas e passa no `nginx -t`/health probe.
- Nomes mDNS publicados pelo host incluem os aliases migrados.
- `32562` permanece como ponte (`EVENT_HUB_URL`) durante e depois da troca.

## Non-goals

- Não mudar o schema/render do nerv: o recon mostrou que nenhum campo novo é necessário (`nginx_render.rs:236-267` já acrescenta sufixo a `.localhost`; nomes literais de domínio passam intactos).
- Não fazer o plugin gerenciar o `nginx.conf` do Plex (exigiria base por instância e múltiplas raízes).
- Não mexer na malha mDNS nem no código do nerv nesta frente.
- Não alterar o token mesh.

## Constraints medidas

- Plex: `80:80` + `32560:80` (`plex/docker-compose.yml:65-67`), volume `./nginx:/etc/nginx:ro` (`:69`).
- Anime2: `NGINX_HTTP_PORT=8090` (`anime2/.env:33`), `8090:80` + `32562:80` (`docker-compose.gateway.yml:329,333`), monta `nginx.generated.conf` como `/etc/nginx/nginx.conf` (`:322-325`).
- Render: base `{render.stack}/nginx/nginx.conf` (`nginx_render.rs:95-101`); cadeia fixa player→lan-domain→headless→netns (`:105-124`); só acrescenta `<label><sufixo>.<domínio>` a nomes `.localhost` (`:236-267`); `anime2-`→`2` (`:165-177`). Nomes que não terminam em `.localhost` não são estendidos (`tests/nginx_render.rs:244-251`).
- Schema: `NginxConfig`/`NginxInstanceConfig`/`NginxRenderConfig` com `deny_unknown_fields` (`routes.rs:707,722,743`) — nenhum campo novo necessário.
- Rotas ausentes no gerado (`nginx.conf` do Plex): jellyfin+jellyfin2→192.168.1.12:8496 (L106), hub2.localhost→:8495 (L127), transmission2→:8491 (L147), plex2→:8497 (L165), e2e `*3`→:32561 (L186-190), couple→172.27.0.1:9301 (L295), anime2.localhost→anime2-nginx:80 (L360), nerv→172.21.0.1:8097 (L380).
- Conflitos: gerado L200 `hub2.ravipc-cachy.local`→`hub:8095` vs Plex L127→`:8495`; gerado L108 `anime2.localhost`→`hub:9381` vs Plex L360→`anime2-nginx:80`.
- Consumidores de 8090/32562: `pipeline-verify-stack.sh:24-25,63-64,138`, testes `:126-127,187-231`, `EVENT_HUB_URL=...:32562` (`media-stack/.env:1`, `nervature/.env:34`), `e2e-rerun.sh:61-62`.
- `health_url` da instância no `events.json` do host hoje é `127.0.0.1:8090/health`; se não mudar, o apply faz rollback (`nginx_plugin.rs:491-500`).

## Abordagens

1. **Trocar portas + migrar rotas para o template (escolhida):** copiar os blocos ausentes para `/opt/stacks/anime2/nginx/nginx.conf`, resolver conflitos, trocar portas com Plex primeiro. Sem código novo no nerv.
2. **Plugin gerenciar o nginx do Plex (descartada):** exigiria base de render por instância e múltiplas raízes em `write_allowed` (`nginx_render.rs:91-100`, `nginx_plugin.rs:306-312`).
3. **Manter topologia (descartada):** já rejeitada pelo operador.

## Partes decididas

- **Migração:** cada rota ausente entra no template base com o `server_name` do Plex; nomes `.localhost` ganham o sufixo do render automaticamente; aliases de domínio literais (`couple.ravipc-cachy.local`, `nerv.ravipc-cachy.local`) entram como estão.
- **Conflitos:** `hub2` mantém o destino do Plex (`:8495`); `anime2.localhost` mantém o destino do Plex (`anime2-nginx:80`) — o gerado deixa de roteá-lo para `hub:9381`.
- **Portas:** Plex nginx `80→8091` (e `32560` permanece ou acompanha, conforme o compose); anime2-nginx `8090→80`, mantendo `32562`. Ordem: subir o Plex em 8091 antes de mover o 80, para não haver janela sem porta 80.
- **Plugin:** `health_url` da instância passa a `http://127.0.0.1/health` (ou `:80`); `nrv nginx apply` valida e publica; `nrv nginx plan` antes.
- **mDNS:** nomes migrados que ainda não estiverem publicados entram no bloco `mdns` do host; `nrv config reload` aplica.
- **Validação:** `nginx -t` nos dois containers; `curl -H 'Host: <nome>'` na 80 para cada rota migrada; `nrv nginx status`; health dos três hubs; `EVENT_HUB_URL:32562` preservado.
- **Rollback (ordem inversa do cutover):** com os backups de
  `/opt/stacks/plex/docker-compose.yml`, `/opt/stacks/anime2/.env` e
  `/opt/stacks/anime2/nginx/nginx.conf`: (1) restaurar o `.env` (`NGINX_HTTP_PORT=8090`) e o
  template do anime2; (2) `docker compose up -d --no-deps nginx` no anime2 (volta a 8090 e
  libera a 80); (3) `docker compose up -d --no-deps nginx` no Plex (volta a `80:80`; `32560`
  intacto); (4) `nrv config reload` (health_url de volta ao endpoint 8090) e `nrv nginx apply`
  (regera o conf pré-cutover). Não exercitado em produção na revisão final, para não abrir uma
  nova janela; a prontidão é provada pelos backups e pelo teste de cutover.

## Decisões do gestor (builder check, 2026-12-13)

- **`anime2.localhost`:** apontar direto para `anideck:8481` — manter `anime2-nginx:80` viraria proxy para si mesmo (loop) e `hub:9381` está em estado `error`. Custo: o gate 9381 deixa de ser usado por esse nome.
- **Conflitos de sufixo `2`:** `plex2`/`transmission2`/`hub2` mantêm o destino gerado atual (sandbox anime2); os blocos duplicados do Plex não são copiados. Custo: esses nomes continuam indo para o sandbox, como hoje na 8090.
- **`default_server`:** o bloco do AniDeck permanece como `default_server` da 80; não copiar o `default_server` do Plex (daria dois defaults e `nginx -t` falharia). `health_url` segue `http://127.0.0.1/health` → 200. Custo: acesso por IP:80 continua abrindo o AniDeck, não o Plex.
- **Nginx do Plex em 8091:** manter a config atual (cópia inteira) e `32560` como está; não reduzir a plex-only nem versionar. Custo: rotas duplicadas entre os dois nginx, mas preserva quem usa 32560.
- **Destino dos nomes de produção (decisão do operador):** `plex`, `sonarr`, `qbittorrent`, `seerr`, `jellyfin`, `couple` e `nerv` apontam para `192.168.1.12:<porta real de produção>`, não para os containers do sandbox anime2. Custo: IPs do host escritos no template gerenciado; evitar depender da rede `plex_media_net` nem anexá-la ao anime2-nginx.

## Decisões do gestor (revisão final, 2026-12-13)

- **Aliases `2` (colisão do render):** bloco explícito vence. `plex2`, `transmission2` e `hub2`
  declaram o próprio alias `<nome>.<domínio>` e o render
  (`scripts/lan-domain-render.py`) não deriva mais `<nome>2.<domínio>` de
  `plex.localhost`/`transmission.localhost`/`hub.localhost`. Nenhum `server_name` aparece duas
  vezes no conf gerado e os nomes publicados (`plex`, `transmission` na 80; `plex2`,
  `transmission2`, `hub2` no sandbox 8497/8491/8495) não mudam. Custo: o render do nerv
  (`src/nginx_render.rs`) é uma segunda implementação e precisa da mesma regra antes do
  próximo `nrv nginx apply`; a onda de fixes registra isso no relatório.
- **Janela de cutover (requisito revisado):** "sem janela sem 80" virou "janela curta medida
  < 15s". Medido em **9,7s** no T3 (o Plex respondeu na 80 até 11:17:11.852Z; o anime2-nginx
  respondeu a partir de 11:17:21.599Z, sonda `000` no intervalo). Republicar a porta de dois
  containers não é atômico sem um proxy ou keepalived na frente; a janela de ~10s é aceita.
  Nenhuma nova troca de portas é executada na revisão final.
- **T4 e rollback:** o gate de rotas/health foi executado e medido (ledger). O rollback fica
  documentado na ordem inversa e **não** é exercitado em produção nesta onda, para não abrir
  outra janela; o teste de cutover só confere que os backups de rollback existem.
- **Prova do Sonarr:** limitação de prova registrada — o Sonarr não está no ar e não há log
  dedicado do app. O salto pela cadeia é provado pelo log de erro do nginx do Plex e pelo
  `502` (como seerr/qbittorrent); a prova não exige o Sonarr disponível.

## Deixado ao builder

- Ordem exata dos comandos e quais arquivos são editados manualmente versus renderizados.
- Nomes exatos a adicionar no mDNS; preferência: união dos aliases migrados que ainda faltam.
- Mapeamento exato de cada nome de produção → porta real (confirmar com os containers do Plex antes de escrever no template).
