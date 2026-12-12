# BACKLOG — sistema de mídia (media-stack + event-hub)

Fila única de trabalho aberto do sistema: stack (`~/projects/media-stack`), hub
(`~/projects/event-hub`) e a integração entre os dois.

## Como usar

- **Item tratado** → mover para **Feito** (com a data), ou apagar direto se não valer histórico.
- **Item novo** → acrescentar na seção de prioridade correspondente, com evidência.
- **Prioridade** é por impacto medido, não por esforço: P0 = quebrado agora, P1 = funciona
  com furo conhecido, P2 = higiene/alcance, Estudo = pesquisa sem compromisso.
- Cada item diz **onde vive** (repo/path), **o sintoma observado** e **o que o fix parece ser**.
- Itens de estudo **não** têm compromisso de implementação — são perguntas a responder antes.

---

## P0 — nada aberto

Os dois P0 foram fechados em 17/09 (ver **Feito**). O que a implementacao revelou de novo
entrou em P1/P2 abaixo.

---

## P1 — funciona, mas com furo conhecido


### 11. `/transcode` do Plex de producao divide o root com o docker

`/opt/stacks/plex/transcode` esta no btrfs, o **mesmo** root com 6,1 GB livres. Um transcode
longo pode encher e derrubar o docker **em producao**. Separar (HDD ou volume proprio) ou
limitar tamanho. O `/config` do Plex em btrfs, por outro lado, e o que protege o banco dele
do problema do item 4c — nao mexer nisso.

---

### 15. Plex: backup agendado do banco desligado (deadlock do pool SQLite, 26/09/2026)

**Onde**: `scripts/plex-prefs.py` (novo, chamado pelo `setup.sh` pos-up do flavor plex) →
`ButlerTaskBackupDatabase=0`. `PLEX_DB_BACKUP=1` reativa.

**Sintoma observado (prod, 25/09)**: a thread do job `Database backup` pegou conexão do SQLite
às **02:03** e nunca devolveu. O log mostra as filas crescendo — `N threads are waiting on db
connections held by threads: 140604457589560,...` com N = 6 (03:00) → 7 (12:06) → 8 (13:30) →
9 (19:08) → 10 (21:11) — e **depois das 21:11 o server não logou mais nada**: 19h45 mudo até o
restart. No SIGTERM ainda veio `Timed out waiting for server to finish`. Não houve OOM nem crash
(dmesg limpo, container em 207 MB no restart). A porta 32400 aceitava conexão TCP e não devolvia
HTTP — o sintoma visível é "Plex não abre".

**Evidência dos restos**: `com.plexapp.plugins.library.db-2026-09-25-tmp` (0 byte, criado 02:03) e
um `-2026-09-13-tmp` igual — o backup cria o `-tmp` e só renomeia no fim; os dois ficaram de 0
byte. Backups bons param em 19/09. O `quick_check` do DB (com o `Plex SQLite` do container, o
sqlite do host não tem o tokenizer `collating` do Plex) respondeu `ok`.

**Furo que sobra**: por que o backup travou não foi determinado. Candidatos: bug do butler, ou o
root btrfs em **95%** (item 11, mesmo filesystem do `/config`) — em 13/09 já havia uma
tentativa que não terminou. Com o task desligado, o preço é não ter backup do banco do Plex; se
for reativar (`PLEX_DB_BACKUP=1`), monitore o pool antes.

---

### 17. Biblioteca de prod ainda na HDD, que sobe read-only (migração para a nvme0n1p5) — **ENTREGUE em 31/10/2026**

**Onde**: `/opt/stacks/plex` (compose de prod com caminho fixo `/mnt/hdd_storage/...`),
nova ferramenta `scripts/migrate-media.sh` + `MIGRACAO-HDD-NVME.md` no repo.

**Sintoma medido (31/10/2026)**: a HDD nao monta mais em `/mnt/hdd_storage`; cai em
`/mnt/hdd_ro` via mapper `hddfix`, **read-only**, e o path do fstab fica como pasta vazia no
root — um `rsync` distraído "copia" 0 byte e responde ok. A biblioteca (197 arquivos, 174 GiB)
esta presa num disco de 5400 rpm read-only. O compose de prod ainda tem o caminho fixo (o repo
ja usa `${MEDIA_DIR}`), e o `.env` de prod nem tem a variável.

**Resultado medido (executado no prod, 31/10/2026)**: depois da expansao da p5 para 620 GiB
(340,7 GiB livres de 620,9) o `--check` passou e a cópia rodou em ~35 min (~85 MB/s):
**197 arquivos / 182.667.903.616 bytes** em `/mnt/games/animes` e 1 arquivo / 514.894.470 bytes
em `/mnt/games/downloads`. O `--verify` deu rsync `-an` sem drift e contagem/bytes iguais dos
dois lados; o `diff` dos 12 diretórios de topo é vazio. O `--apply` parameterizou `.env` e o
compose de prod (backup `.bak-20261031-182630`) e o render resolveu `/animes`/`/downloads`
para o volume novo. Prova de leitura: Plex devolve **206** para `Range: bytes=0-1023` em
`/library/parts/1213` lendo `/animes/Azumanga/...`; seção 3 `Animes` com 11 séries / 161
episódios; Sonarr com 29 séries / 105 arquivos e `diskspace` de `/animes` = 170,1 GiB livres.
Plex, Sonarr, Transmission, nginx `Up` e `warp` healthy. A HDD segue intacta e read-only como
rollback; nada foi apagado dela.

---

### 18. Migração de volta: biblioteca + e2e do NVMe para um HDD ext4 — **ENTREGUE em 03/11/2026**

**Onde**: `/opt/stacks/plex` (prod), `/mnt/hdd` (novo), `/mnt/hdd/e2e-jellyfin` (e2e),
`scripts/migrate-media.sh` + `MIGRACAO-HDD-NVME.md` no repo.

**Motivo**: o NVMe (621 GiB) voltou a ser espaço de trabalho; a biblioteca não precisa morar
nele. Disco novo `/dev/sdb1` 500 GB ext4 (Toshiba MQ01ACF050, SMART PASSED com extended
self-test limpo, 53 h de uso, 0 setores realocados).

**Executado e medido**: `/mnt/hdd` no fstab por UUID (`defaults,noatime,nofail`) — antes o
udisks montava em `/run/media/ravi/HDD`, caminho que muda a cada boot; a entrada morta de
`/mnt/hdd_storage` saiu do fstab. Prod parado, `migrate-media.sh --all` copiou **197 arquivos /
182.667.903.616 bytes** + downloads (1 arquivo / 514.894.470 bytes) em ~40 min a 111–120 MiB/s;
`--verify` sem drift e md5 de 10 arquivos grandes amostrados = 10/10; permissões normalizadas
(775/664, o ntfs3 entregava 777). O e2e inteiro (414 arquivos / 33,8 MB) foi para
`/mnt/hdd/e2e-jellyfin` com `.env` repontado e subiu de lá (SQLite agora em ext4).
Prova de leitura: Sonarr `/api/v3/rootfolder` com `accessible: true` e `freeSpace` do disco novo
(29 séries / 105 arquivos), Plex seção 3 com 12 shows, `ffprobe` num arquivo do acervo novo
(matroska, 1449 s), rotas prod e e2e respondendo por Host header. Origem apagada só depois
disso: `/mnt/games` de 452 para 282 GiB usados (170 GiB liberados).

**Efeito colateral registrado**: `event-hub:local` tinha sido podada do host; o e2e passou a
usar `HUB_IMAGE=ghcr.io/ravileal/event-hub:1.4.0`. Hardlink no import segue impossível — agora
porque `/animes` e `/downloads` são dois binds (kernel recusa `link()` entre mount points),
não mais por causa do NTFS.

---

## P2 — higiene e alcance

- **transmission nao baixa .torrent por URL na netns** — `torrent-add` com `filename` = URL
  devolve `Couldn't fetch torrent: No Response (0)`, mas HTTPS generico do mesmo container
  funciona (wget em api.ipify.org responde). Nao atrapalha o fluxo real (o Sonarr/grab entrega
  o .torrent), mas quebra o add-por-URL manual. Suspeita: cliente HTTP interno do transmission
  sem proxy dentro da netns. Contorno: entregar o .torrent por caminho ou base64 (`metainfo`).



### 6. Match de título falha em catálogo antigo
- **Onde**: indexer Nyaa no Sonarr
- **Sintoma**: o Sonarr busca pelo título do TVDB (`Sword of the Demon Hunter: Kijin Gentosho`);
  os releases usam romaji (`Kijin Gentoushou`). Uma letra de diferença → nenhum resultado.
- **Impacto**: só entra no fluxo automático o que está nos uploads recentes (RSS). Catálogo antigo
  não é alcançável sem grab manual.
- **Fix proposto**: Prowlarr (entende alias) ou títulos alternativos por série.

### 7b. `progressive-import`: janela de ~280s por Grab, sem re-arme — **ENTREGUE em 08/11/2026**
- **Onde**: `executor/scripts/progressive-import.sh` + atividade `progressive-import-tick` no `events.json`
- **Comportamento antigo**: o script se limitava ao teto da entrega (`teto 280s` no proprio log) e nao
  tinha quem o re-dispare depois — importava o que ficasse 100% dentro de ~4,7 min e o resto só no fim
  do pack.
- **Como foi resolvido**: o relogio virou atividade do hub (1 min), o command faz uma passada por
  tick, pausa a atividade quando nao ha' pack em voo e o grab re-arma pelo webhook
  `progressive-import-arm`. Detalhe, provas medidas e o que ficou pendente (redeploy do prod): entrada
  de 08/11/2026 em **Feito**.

### 8. Prosa em PT no codigo (nomes ja estao em ingles)

Auditoria de 17/09/2026 feita nos dois repos, com scanner proprio (acento + sufixos PT +
vocabulario, ignorando comentario quando o alvo sao nomes).

**Nomes: fechado.** Contrato, identificadores, chaves, envs, flags, rotas, headers, tabelas,
colunas e nomes de arquivo estao em ingles e alinhados hub <-> consumidores <-> publicadores
(commits `de1220e` no hub e `84a34c9` na stack). O checker de alinhamento confere:
contrato (`producers.sonarr.fields` = event, title, series_id, tvdb_id, path, season,
episodes, download_id) x quem le (`jellyfin-refresh`, `license-br`, `prioritize-episodes`,
`progressive-import`, `translator`) x quem publica (`progressive-import` e o translator) —
nada fora do contrato.

**Falta a prosa**, que e traducao e nao rename:

| onde | linhas de codigo com PT | com comentarios/docs |
|---|---|---|
| hub | 40 (de 95 antes do rename) | 321 |
| stack | 532 (de 578) | 1510 |

- **hub (40)**: mensagens de erro/contexto em pidgin, heranca da conversao por glue —
  `"criando diretorio of backup"`, `"lendo diretorio of backup"`, `"name obrigatorio"`,
  `"command obrigatorio para kind=command"`, `"nada casou and default_topic empty in config"`,
  `"HMAC aceita any tamanho of key"`. Sao 40 strings curtas, da pra fazer num passe so.
- **stack (532)**: quase tudo mensagem de log dos scripts de setup/`e2e` e dos commands do
  executor. Maiores: `sonarr-customize.py` (160), `jellyseerr-setup.py` (91),
  `translate-episode.sh` (81), `progressive-import.sh` (54), `jellyfin-refresh.sh` (53),
  `translator/app.py` (52).
- **legados de fora**: nenhum — os 4 scripts do path direto e o `scripts/jellyfin-refresh.sh`
  (que morava no Sonarr) foram deletados em 07/11/2026; o que sobrou de PT é prosa de arquivo vivo.
**Achados de 17/09 (levantados durante o item 7):**

- `pulado:` e **contrato cruzado entre dois arquivos**: o `translator/app.py` decide skip por
  `res.startswith("pulado")` e quem escreve esse prefixo e' o `scripts/translate-episode.sh`
  (rc=2). Renomear os dois **juntos**, senao o tradutor passa a tratar skip como falha.
- `translator/app.py`: ainda tem `RECEBIDO`/`ERRO`/`PULADO` nas linhas de log, `enfileirado`
  como **chave de resposta** do `POST /events`, `traduzir`/`arq`/`cauda` como identificadores,
  e docstring + comentarios em PT.
- `translator/Dockerfile`: a mensagem do smoke test ("translation inesperada") esta em PT.
- `scripts/translate-episode.sh`: mensagens `pulado:`/`error:` e comentarios em PT.
- **Cuidado**: nao usar replace cego (foi o glue que corrompeu `EVENTO` -> `AndVENTO`).
  O que funcionou: mapa explicito por arquivo, token-exato e case-sensitive, com build/testes
  depois de cada area.

---

### 12. Tradutor como comando no executor (o "caminho B" do estudo E1)

Hoje o tradutor e' o **unico consumidor residente** do hub — os outros quatro
(`jellyfin-refresh`, `license-br`, `prioritize-episodes`, `progressive-import`) entregam por
**comando** no `hub-executor` descartavel. Migrar deixa um mecanismo so'.

**Escopo**

- a engine entra na imagem do executor (Argos 80M + site-packages 81M + ffmpeg 153M +
  mkvtoolnix 7M): a imagem vai de **209 MB para ~530 MB**, uma vez, e fica em cache
- `events.json`: o assinante do `media.imported` muda de `kind: http` para `kind: command`, com o
  nome do comando novo (ex.: `translate-episode`)
- wrapper no executor no padrao do `progressive-import`: roda o `translate-episode.sh` e publica
  `subtitle.status` no hub pela `HUB_URL`
- o `translator/app.py` (fila + endpoints `/events`, `/translate`, `/health`) sai de cena

**O que se ganha**: um mecanismo so' (todos os consumidores por comando), zero servico residente
ocioso (15,3 MiB), e o uso manual continua possivel rodando o executor a mao:
`docker run --rm hub-executor:local translate-episode <path>`.

**O que se perde / o que conferir**

- o endpoint HTTP manual (`/translate?path=`) — coberto pelo comando manual acima
- a fila e o dedup em memoria: a idempotencia do proprio script ("ja' tem PT -> pula") cobre o
  at-least-once, mas **concorrencia** merece conferencia — se o hub entregar dois eventos do mesmo
  path em paralelo, os dois muxam o mesmo arquivo
- o teto do assinante (`~280s`) tem que comportar a traducao: medido 76s para ~2000 blocos, mas
  legenda muito grande passaria do teto — decidir entre aumentar so' para este assinante ou
  quebrar em lotes
- a engine na imagem do executor vale para *todos* os comandos (a imagem e' uma so' hoje): ou
  aceita o peso, ou o hub passa a permitir imagem por assinante

**Referencia**: numeros medidos e os dois caminhos comparados estao no estudo E1.

---

### 13. Limpeza das superfícies de script no PROD (depende de OK)

Vem do estudo E2. Nada aqui toca produção sem autorização explícita:

- **`qbt_rename.py`** em `/opt/stacks/plex/qbittorrent/config/scripts/`: resíduo de um serviço que
  não está rodando (o qBittorrent não aparece no `docker ps` do prod). Decidir entre apagar ou
  migrar para comando, caso o cliente volte.
- **`10-wait-warp.sh`** em `/opt/stacks/plex/{transmission,qbittorrent}/config/custom-cont-init.d/`:
  o repo já parou de montar esse diretório (E2), mas o **prod roda a cópia antiga** — o compose
  dele é a cópia de 05/09. Ou seja: a limpeza acontece sozinha no próximo deploy; para fazer agora,
  apagar os arquivos.
- **`on-seed-done.sh`** em `/opt/stacks/plex/transmission/config/`: hook do Transmission que
  apagava o torrent + os dados depois do seed. Está **desligado** nos dois lados
  (`script-torrent-done-enabled: false`). **Correção**: eu disse que era artefato aplicado à
  mão, mas ele (e o `10-wait-warp.sh`) **estavam versionados no repo** — chegavam em todo
  clone. Saíram do repo em 17/09; a cópia do prod segue até o redeploy.
- **`CustomScript` do Sonarr do prod** (Id=1, "Licença BR → Perfil"): sai quando o hub for para lá —
  trocar pela notificação Webhook → `http://hub:8095/ingest` e apagar o `sonarr-licenca-br.sh`.
- **Deploy do hub no prod** é o bloqueio comum dos três. Hoje suspenso por decisão do user.

---

### 14. VPN plugável: serviço pelo papel, não pelo nome — **renomeação feita em 17/09**

Do estudo E5. **Feito**: o serviço agora é `vpn` (com `container_name` do prefixo), com
`aliases: [warp]` na rede — `getent hosts warp` e `getent hosts vpn` devolvem o mesmo IP no
e2e, provando que quem tem `socks5h://warp:1080` cravado (inclui o settings.json do prod)
continua funcionando. O default do `VPN_PROXY` virou `vpn:1080`; o `up` do setup ganhou
`--remove-orphans` (sem isso o container antigo fica vivo e dois respondem por `warp`); o
harness usa `E2E_NO_VPN`; e os dois resíduos de script versionados saíram do repo.

**A variante do provedor esta escrita** (`docker-compose.vpn-gluetun.yml`), pronta pro teste com um
provedor de verdade — falta só a escolha do provedor. O contrato ficou mais largo: o valor do
`VPN_PROXY` carrega **a URL inteira** (antes o esquema `socks5h://` estava cravado no template
e só aceitava SOCKS5). **Correção**: eu escrevi que o gluetun só teria proxy HTTP — ele tem
SOCKS5, HTTP e Shadowsocks, e o SOCKS5 já escuta na 1080 por padrão, que é o mesmo contrato
do WARP. Conferido subindo o container: `SOCKS5 proxy server settings: Listening address:
:1080`. Ou seja, trocar pro gluetun **não muda o `VPN_PROXY`**. Imagem do gluetun baixada e o comando de healthcheck validado; **A conexão foi testada** em 17/09 rodando WARP dentro do gluetun (registro próprio pela API
   do WARP, já que o cliente oficial da Cloudflare não expõe config WireGuard): túnel de pé e
   healthcheck OK. **O que segue não testado é a conexão com um provedor comercial**
   (Proton/Mullvad), que depende de credenciais do dono.

   **Medido, os dois com túnel de pé**: WARP no container próprio = **1,48 GB de imagem e
   116,3 MiB de RAM**; WARP dentro do gluetun = **79,1 MB e 61,4 MiB**. O gluetun é ~19x menor
   e ~55 MiB mais leve — a intuição se inverte: a imagem do `caomingjun/warp` carrega o cliente
   oficial da Cloudflare inteiro, e o gluetun é um binário Go único usando o WireGuard do kernel.

   **Sob carga** (30 x 10 MB pelo SOCKS5 de cada um, amostragem a cada 1s): pico de **122,4 MiB**
   no container próprio contra **72,5 MiB** no gluetun, com banda equivalente (12,6 vs 13,0 MB/s).
   Ou seja: transferir quase não move a RAM dos dois (a VPN é cano, não cocho) — a diferença é o
   processo, não o tráfego.

**Critério de escolha** (a motivação do estudo): P2P liberado **e** port forwarding. Exemplo do
porquê: no Proton, a própria página do plano gratuito lista "P2P Support" como **recurso
Premium** — ou seja, free tier não serve pra torrent, e port forwarding é só nos pagos.

- a variante do provedor entra por `-f`: `docker-compose.vpn-gluetun.yml` (aceita o `.conf` de
  qualquer provedor WireGuard). **Feito em 17/09**: o `gluetun` virou o **default do setup**
  (`VPN=gluetun`), com a credencial do WARP gerada uma vez por `scripts/warp-register.py` e
  guardada em `vpn/warp.conf` (fora do git; entra no container por `WIREGUARD_CONF_SECRETFILE`,
  sem chave em variável de ambiente). `VPN=warp` volta pro container do WARP e `VPN=none` não
  sobe VPN. **O WARP dedicado foi removido**: a VPN só vem do arquivo da variante. **Provado no e2e**: `e2e-vpn` sobe healthy em ~15s, o apelido `warp` segue
  resolvendo e uma requisição pelo proxy sai com `warp=on`, com IP diferente do direto. O que
  fica aberto é só a escolha de um **provedor comercial** — o WARP não faz port forwarding,
  então sem peer entrante o ratio fica limitado ao upload ativo

---

### 16. Proxy do hub grava a `apikey` do Sonarr na query
- **Onde**: `proxy_server.rs`/`db/proxied.rs` (o `path` gravado) — repo do hub
- **Sintoma**: com o proxy ligado, 10 de 12 entradas de `proxied_requests` têm `apikey=` no `path`;
  a chave do Sonarr fica em claro no SQLite e sai em `GET /proxied`.
- **Por que passou**: o desenho do E4 previu "mascarar headers de auth", mas o Sonarr autentica por
  **query string** — header não é o canal.
- **Impacto**: quem lê o DB (ou o endpoint) leva a chave; quebra a promessa de logar só metadados.
- **Fix proposto**: gravar `path` sem query, ou mascarar `apikey|api_key|token|password` na escrita e
  na leitura. Teste: entrada com `?apikey=X` não pode aparecer com `X` nem no DB nem em `/proxied`.
- **Bloqueia**: ligar o proxy em produção (fase 1 do media-stack, `PROXY=1`).

### 18. Deploy blue/green no pipeline (depende do motor M2) — **parcial em 06/12/2026**

**Onde:** pipeline de deploy (`events.json`/`deploy.sh`, evoluído para o motor M2) + nginx do stack.

**Objetivo:** subir uma segunda instância do serviço (green) ao lado da atual (blue), esperar o
healthcheck, trocar o upstream do nginx e manter a blue viva para rollback; só remover a antiga
depois de estabilizar.

**Entregue (06/12/2026):** health gate + rollback automático no `deploy.sh` (opcional por
`DEPLOY_HEALTH_URL`/`DEPLOY_HEALTH_RETRIES`/`DEPLOY_HEALTH_DELAY`). Após o `up -d` e o reattach do
alias de ingress, o deploy espera o endpoint responder; se falhar, faz rollback para a imagem/ref
anterior (`Config.Image` do container antigo) e sai com erro. Sem `DEPLOY_HEALTH_URL` o
comportamento M1 fica idêntico. Fioado em `scripts/events.json` (env do stage deploy) +
`docker-compose.hub.yml` + `setup.sh` (default `http://anime-tracker:8481/health` para o tracker).

**Ainda falta (blue/green completo, bloqueado pelas perguntas):**
- duas instâncias nomeadas (`blue`/`green`) + switch de upstream nginx atômico (zero-downtime real);
- etapas `promote`/`cleanup` separadas no pipeline;
- decisão do item 1 (SQLite compartilhado = dois writers, risco) antes do zero-downtime.

**Perguntas abertas (bloqueiam o zero-downtime):**
1. SQLite: as duas instâncias compartilham o mesmo `/data` ou cada uma tem o seu? Dois writers no
   mesmo SQLite é risco; separar exige cópia/migração e consistência.
2. Hub e player falam com o serviço pelo nome do compose; o switch do nginx cobre essas chamadas
   internas ou elas precisam de um alias estável também?
3. Cabe manter duas instâncias (tracker/player) em RAM/CPU no host?
4. Rollback é automático por health ou manual pelo operador no M2? (health automático já existe no corte atual.)

**Risco:** com banco stateful, blue/green sem resolver o item 1 vira só "menos downtime no
restart", não zero-downtime.

---

## Estudos (pesquisa antes de decidir)

### E1. Tradutor efêmero — **estudado em 17/09/2026, ENCAMINHADO (item 12 / P2)**

**O achado principal**: estar de pé **não esquenta nada**. O init do modelo é **sub-segundo** e
acontece **a cada tradução** (o `translate-episode.sh` carrega o ctranslate2 por chamada), então o
residente guarda 15,3 MiB e mais nada — o único ganho real é evitar o cold start.

| métrica | medido |
|---|---|
| ocioso do tradutor (24/7) | **15,3 MiB** |
| pico durante tradução | **137 MiB** |
| tradução realista (~2.000 blocos) | **76s** |
| cold start (stop → start → healthy) | **6s** |
| imagem | **787 MB** (Argos 80M + site-packages 81M + ffmpeg 153M + mkvtoolnix 7M) |
| `hub-executor:local` (comparação) | 209 MB |
| wake do Sablier no jellyseerr (comparação) | 4s |

**Caminho (a) — Sablier**: *viável*, ao contrário do que eu supus de primeira. O que atrapalha é o
hub entregar **direto** em `http://translator:8080/events` — o Sablier desperta por tráfego que
passa pelo nginx. Resolve com 2 mudanças: a entrega passando pelo nginx (o WASM já vive lá, do
jellyseerr) e a estratégia **blocking** (sem ela o hub recebe a página de espera com 200 e acha que
entregou). **Cuidado**: a sessão tem que ser maior que a tradução mais longa — o jellyseerr usa 1m e
76s já estoura, então 3-5m, senão o container é parado no meio do trabalho.

**Caminho (b) — comando no executor**: o tradutor é o **único consumidor residente** (os outros 4 já
são comandos). Migrar = engine dentro da imagem do executor (+~320 MB, uma vez) + wrapper que chama
o `translate-episode.sh` e publica `subtitle.status` — padrão que já existe no `progressive-import`.
Ganha uniformidade; perde o endpoint HTTP manual (`/translate?path=`) e a fila em memória (a
idempotência do próprio script, "já tem PT → pula", cobre o at-least-once).

**Conclusão**: por **recurso não compensa** — 15,3 MiB é nada, e o custo do caminho efêmero (+6s por
episódio) é invisível porque a tradução é assíncrona. Por **consistência** compensa, e aí o caminho
certo é o **(b)**: o (a) mantém o serviço residente, só dormindo. Decisão do user.

**Encaminhamento**: o caminho **(b)** virou o **item 12** (P2).

### E2. Scripts do Sonarr como comandos efêmeros — **estudado em 17/09/2026, FECHADO**

**O invariante já vale no e2e** — e com o modelo certo: uma notificação **Webhook nativa** do Sonarr
apontando para `http://hub:8095/ingest`, nenhum script dentro do container. O resto é coberto pelos
5 comandos do executor.

**O que ainda é script dentro de container de serviço:**

| onde | o que | situação |
|---|---|---|
| prod · Sonarr | notificação `CustomScript` → `/config/scripts/sonarr-licenca-br.sh` (Id=1, "Licença BR → Perfil") | **ligada**. O equivalente `executor/scripts/license-br.sh` **já existe**: falta o deploy do hub no prod |
| prod · qBittorrent | `config/scripts/qbt_rename.py` | **resíduo morto** — o container do qBittorrent não está rodando no prod |
| prod · transmission e qBittorrent | `custom-cont-init.d/10-wait-warp.sh` | **redundante** — removido no repo em 17/09 |
| e2e · transmission | o mesmo hook | removido em 17/09, junto com 3 logs mortos em `config/scripts/` |

**A prova da redundância**: o healthcheck do warp roda exatamente o mesmo teste do hook
(`curl -sf --socks5-hostname 127.0.0.1:1080 https://1.1.1.1/cdn-cgi/trace`) e o compose já usa
`depends_on: warp: condition: service_healthy` na transmission — o hook esperava a mesma coisa, com
timeout próprio de 10 min. Tirar o mount desliga o hook **sem apagar arquivo nenhum**.

**Conclusão**: o único caminho para fechar o invariante no prod é o **deploy do hub** (decisão do
user, hoje suspensa). Sem ele, o `CustomScript` fica. O resto é limpeza — **item 13**.

**FECHADO (19/09/2026): não é pendência — foi superado.** O estudo foi escrito quando o caminho para
fechar o invariante no prod era *deployar o hub*. O que estamos construindo agora é **outra versão do
sistema**, então "o prod ainda tem o `CustomScript`" deixa de ser furo em aberto e vira **consequência
natural de quando o prod for reconstruído** — não há o que perseguir nem o que atualizar no prod
agora. O invariante já vale no e2e (Webhook nativa → `http://hub:8095/ingest`, nenhum script dentro
de container de serviço), e é isso que a versão nova carrega.

O que sobra do E2 é só a **limpeza do prod** (o `CustomScript` do Sonarr e os resíduos do qBittorrent),
e ela **não é trabalho próprio** — é item do pacote de limpeza/OK do prod, que acontece junto com o
redeploy. Ver **item 13**.

---
### E3. Config JSON refletida online (sem reiniciar o hub)
Hoje o `events.json` é lido **uma vez no boot**; mudança exige restart. Estudar hot reload
(observar o arquivo, ou recarregar por endpoint), mantendo a validação que hoje recusa subir com
tópico inexistente, e o reconcile aditivo que nunca remove.

### E4. Módulo Proxy no hub — **IMPLEMENTADO em 20/09/2026**

**O desenho (do usuário, que corrige meu primeiro entendimento):** o hub vira um **proxy
transparente** que recebe **todo o tráfego que circula dentro do sistema** — exceto o que sai e
entra do host — e loga **request e response, de onde veio e para onde vai**. Objetivo: **visão do
que acontece por dentro**. O módulo de webhooks e de comandos **continua igual**; isto é uma
capacidade nova, não uma mudança no que já existe.

**Onde o tráfego realmente está (levantado agora no e2e):**

| fluxo | passa pelo hub? | natureza |
|---|---|---|
| sonarr → hub | ✅ **sim** (Webhook nativo → `http://hub:8095/ingest`) | já logado |
| hub → jellyfin, sonarr, translator, transmission | ✅ **sim** (5 subscribers, 60 entregas, 227 tentativas) | já logado |
| sonarr → transmission (`vpn:9091/transmission`) | ❌ **não** | RPC de download client |
| seerr → sonarr / jellyfin | ❌ **não** | pedidos, biblioteca |
| jellyfin → internet (metadata) | ❌ não | **sai da rede** |
| transmission → internet (torrents) | ❌ não | **sai da rede** |
| qualquer → host:32560 | ❌ não | **sai da rede** |

Leitura: **o hub já é o maior nó do tráfego Leste-Oeste**, mas o que ele vê hoje é só o que é
**dele** (as entregas que ele mesmo faz). O que o E4 pede é enxergar **o resto** — e o "resto" tem
duas partes bem diferentes:

- **Leste-Oeste real** (sonarr→transmission, seerr→sonarr/jellyfin): é isto que faz sentido
  interceptar. Volume baixo, mas é onde as integrações se quebram caladas — foi por aqui que o
  `SONARR_API_KEY` vazio e o download órfão passaram sem ninguém ver.
- **Saída pra internet / host**: o usuário **já excluiu explicitamente**. Faz sentido: egress é
  outro problema (privacidade, TLS, volume), e o proxy não deve virar saída de rede.

**Como se faz transparente (o desenho técnico):**

1. **O hub já tem o essencial**: `axum 0.8` (servidor HTTP), `reqwest` (cliente, com rustls) e
   **`tower`** — que é exatamente a camada de middleware de proxy. Não é começar do zero: é um
   `service` de forwarding em vez de um `handler` de negócio.
2. **Transparência sem mudar os serviços**: o modo mais limpo é **nome de serviço + alias de
   rede**, no padrão que o E5 já usa (serviço pelo papel, alias preservando o nome antigo). O
   serviço de destino ganha um alias que aponta pro hub, e o hub resolve o destino real pelo
   `Host`/porta. Assim **nenhum container cliente é editado** — some editar 6 lugares e troca por
   uma variável, igual ao `VPN_PROXY`.
3. **O que se loga por transação**: `origem`, `destino`, método, caminho, status do response,
   latência, bytes de request e response. O esquema de `attempts` que já existe
   (`status_http`, `ms`, `output`, `error`) é o molde — o proxy seria uma tabela irmã
   (`proxied_requests`), com a mesma retenção de 30 dias e o mesmo cleanup.
4. **TLS**: o tráfego interno é **HTTP puro** dentro da `media_net` (o nginx termina TLS na borda).
   Isso é o que torna a interceptação viável sem CA própria — **não há o que descriptografar**.
   É a condição que faz este desenho ser simples aqui e complicado em qualquer lugar com mTLS.

**Os riscos, honestos:**

| risco | por quê | mitigação |
|---|---|---|
| **mitm involuntário** (dado) | o hub passa a ver corpos de request/response que hoje não são dele (tokens, credenciais de API dos serviços) | logar **metadados por padrão**; corpo só opt-in, e mascarar headers de auth |
| **ponto único de falha** | hoje sonarr→transmission é direto; com o proxy, o hub cai e o download para | o hub é leve (Rust) mas é serviço que **não pode dormir** (nada de Sablier nele) |
| **latência** | insere um salto em fluxo hoje direto | medir; o volume Leste-Oeste é baixo (RPC de download client, não streaming) |
| **loop de proxy** | se o alias pegar o próprio hub ou o nginx, o tráfego pode voltar | regra explícita de bypass para o próprio hub e para o que sai da rede |
| **volume** | se um dia entrar mídia/streaming, o log cresce sem limite | allowlist por serviço; streaming **fora** por definição |

**Não é o que eu havia concluído antes.** Minha primeira leitura tratou o E4 como "substituir o
nginx", e a conclusão de "não fazer" valia para *isso*. Para o que o usuário descreveu —
**interceptação do tráfego interno, com o nginx intacto** — o desenho é coerente e o hub está a
poucos passos de ser o lugar certo: já tem servidor, cliente e `tower`; já fala com metade dos
serviços; e o tráfego interno é HTTP sem TLS.

**DECISÕES (20/09/2026):**
1. **Escopo: TUDO que não sai da rede.** Não só os 2 fluxos mapeados — qualquer tráfego
   Leste-Oeste entre containers da `media_net`. O que sai/entra do host fica de fora (regra).
2. **Metadados, por enquanto.** `origem`, `destino`, método, caminho, status, ms, bytes de
   request e response. **Sem corpo** — nada de payload/token em SQLite nesta fase. (Quando/se
   quiser corpo, é opt-in por rota, com mascaramento de header de auth.)
3. **Sempre ligado.** Não é flag: o proxy sobe junto do hub. Implica que o hub **não pode
   dormir** (nada de Sablier nele) — vira dependência de caminho, não só de mensageria.
4. **Tabela de rotas separada.** Arquivo próprio de config do proxy, distinto do `events.json`
   (que segue governando o `/ingest` e os topics). Uma coisa é rotear evento; outra é
   interceptar tráfego — e elas mudam por razões diferentes.

**Consequência do item 1 + 4 (o que isso obriga a resolver):** com "tudo que não sai da rede" e
uma tabela separada, o proxy precisa saber **o que é "sair da rede"** para não interceptar. Ou
seja, a config do proxy tem que declarar o **bypass**: o próprio hub, o nginx, e os destinos de
egress (internet). Sem isso, o item 1 vira loop ou vira saída de rede — os dois estão na lista de
riscos.

**Ordem sugerida (cada fase entregável sozinha):**
1. Proxy + log de metadados para **1 fluxo** (sonarr→transmission), comparando com o log do nginx.
2. Estender por allowlist e decidir metadado vs corpo com dado real na mão.
3. Retenção/cleanup próprios (reusar o do hub) e um `GET /proxied` para consultar.

**IMPLEMENTADO (20/09/2026, commit `4509ac1` no repo do hub).** Fase 1 entregue: proxy +
log de metadados, **sempre ligado**, config em arquivo próprio, escopo "tudo que não sai da rede".

**A regra de escopo, em código.** Como "tudo que não sai da rede" é uma regra **negativa**, a
config declara o que fica de fora (`bypass`): `self_names` (o próprio hub — senão vira loop),
`ingress` (o nginx — já é o ingress), `egress` (internet — excluído por decisão) e `services`.
**8 testes** cobrem exatamente os casos que viram risco (`tests/proxy_scope.rs`): loop consigo
mesmo, o ingress, o egress, case-insensitive, com/sem porta e config malformada. Passando 8/8.

**O que foi construído** (reusa o que o hub já tinha — `axum` como servidor, `reqwest` como
cliente; **nenhuma dependência nova**):

| peça | o que faz |
|---|---|
| `proxy.rs` | a config (arquivo próprio) + a regra de escopo + `destino_real` |
| `proxy_server.rs` | o forwarding (fallback do axum) + log **assíncrono** |
| `db/proxied.rs` | gravar, listar (com filtro) e agregar por destino |
| migration | tabela `proxied_requests` + índices (`created_at`, `destination`, `source`) |
| `GET /proxied` | a visão "de onde veio e para onde vai", filtrável |
| `--proxy-config` | sobe o proxy junto do hub (sempre ligado em produção) |

**O log não pode derrubar a transação.** Se o SQLite falhar, o encaminhamento já aconteceu — o
erro vai pro log do processo, não pro cliente. A escrita é assíncrona (`tokio::spawn`) de
propósito: o proxy está **no caminho** do tráfego, então nada que ele faça pode adicionar
latência ou falha à transação.

**E2E contra o e2e vivo** (`/tmp/e2e-proxy2.log`):

```
172.22.0.11 -> sonarr:8989   GET /ping              status=200   20B    1ms
172.22.0.11 -> vpn:9091      GET /transmission/rpc  status=409   581B   0ms
'hub'   via proxy -> 502  (fora do escopo, correto — senão seria loop)
'nginx' via proxy -> 502  (fora do escopo, correto — já é o ingress)
```

Registra `source`, `destination` (**o alvo real**, resolvido pelo mapa), método, caminho, status,
bytes de request/response, ms e erro. **Nenhum corpo é persistido** — a decisão "metadados por
enquanto" está no schema, não só no comentário.

**FALTA — a query string entra no log (medido em 28/09/2026, e2e com `PROXY=1`).** O risco previsto
no desenho ("mascarar headers de auth") não cobre o canal real: **o Sonarr autentica por
`?apikey=` na query**, não por header. No e2e, **10 de 12** entradas de `proxied_requests` guardam
`apikey=` no `path` — a chave fica em claro no DB do hub e é devolvida por `GET /proxied`. Não é furo
ativo (o proxy ainda não roda em produção), mas é bloqueio para ligar. Fix proposto: gravar o `path`
**sem query**, ou mascarar parâmetros sensíveis (`apikey`, `api_key`, `token`, `password`) na escrita
e na leitura. Detalhe no item 16 (P2).

**Dois achados do teste, que valem como correção do mapa:**

1. **O `transmission` NÃO está na `media_net`** — vive na netns do gluetun. O Sonarr fala com ele
   por **`vpn:9091`**, não `transmission:9091`. Eu tinha assumido o nome errado no primeiro teste
   e o proxy registrou corretamente o que aconteceu: `status=None` + `error` (destino
   inalcançável). **O proxy estava certo; a minha config é que estava.**
2. **O `431` da primeira rodada era o proxy falando consigo mesmo** — o nome do container de teste
   não estava no `bypass.self_names`. É exatamente o risco "loop de proxy" se materializando, e a
   correção é declarativa (o nome entra no bypass), não no código.

**ESCOPO LIGADO EM TODA CONEXÃO INTERNA (20/09/2026, commits `154fb76` e `29d7f1f`).** A pedido
do usuário, o proxy passou a interceptar **toda** conexão Leste-Oeste:

| fluxo | antes | agora |
|---|---|---|
| sonarr → transmission | `vpn:9091` | **`hub:9090`** → `vpn:9091` |
| seerr → sonarr | `sonarr:8989` | **`hub:8989`** → `sonarr:8989` |
| seerr → jellyfin | `jellyfin:8096` | **`hub:8096`** → `jellyfin:8096` |
| nginx → serviços | direto | **fica direto** (é o ingress, está no `bypass`) |

O proxy escuta **uma porta por destino** (`9090=vpn, 8989=sonarr, 8096=jellyfin, 5055=seerr`),
porque uma porta só não tem como saber qual alvo se quer. Tráfego real registrado, com o Seerr
reiniciado e a config nova: `seerr → sonarr:8989 /api/v3/queue status=200`,
`seerr → sonarr:8989 /api/v3/command status=201`, `sonarr → vpn:9091 /transmission/rpc status=200`.

**ACHADO QUE MUDA A DECISÃO "METADADOS" (o mais importante desta fase).** Com tráfego real,
descobri que **15 de 20 transações gravadas carregavam a API key do Sonarr em texto claro**, no
próprio PATH:

```
/api/v3/queue?apikey=fcc5fd8046a9484491e27ef36a354dc9&includeEpisode=true
```

Ou seja: **"metadados, não corpo" não protege sozinho** — metadado inclui o path, e o cliente
real (Seerr → Sonarr) autentica por **querystring**. A decisão do usuário estava certa na
intenção e incompleta na implementação.

Corrigido com `mascarar_sensiveis` (`apikey`, `api_key`, `token`, `password`, `secret`, `auth`,
`session`, `sig`, `signature`): mascara o **valor** e preserva a **chave** (`?apikey=***`) —
saber que houve credencial é útil, saber qual é é risco. O encaminhamento usa o caminho
**original** (o destino precisa autenticar); só o que se **persiste** é mascarado. Essa separação
entre encaminhar e persistir é o ponto todo. As 22 linhas já escritas foram **purgadas** (o banco:
69 → 47 transações, **0 credenciais expostas**), porque credencial em repouso é risco.

Prova de que o mascaramento não quebrou o caminho: o Seerr **autentica** através do proxy
(retorna os quality profiles reais) **e** o log guarda `apikey=***` — as duas coisas ao mesmo tempo.

**Três bugs de implementação que só apareceram com tráfego real** (os 8 testes de unidade não
pegavam nenhum):

1. **O mapa de portas vinha vazio em silêncio.** JSON só tem chave string, e o `serde_json` não
   converte string→inteiro em chave de mapa por padrão: com `BTreeMap<u16, String>` a config
   parecia certa e não carregava (o proxy dizia "fora do escopo").
2. **A porta vinha do `ConnectInfo`** — que é a do **cliente** (efêmera, tipo `57942`), não a do
   socket. Só apareceu instrumentando: `porta_local=57942 portas_conhecidas=["9090"]`.
3. **O escopo era decidido pelo `Host` recebido**, então quando o cliente pedia `hub:9090` para
   alcançar o `vpn`, o proxy via **o próprio nome** no bypass e recusava com 502. A decisão tem
   que ser sobre o **destino resolvido**.

**Armadilha do nome compartilhado (medida, não suposta):** se `sonarr` apontar para o proxy **e**
o Sonarr real continuar respondendo por `sonarr`, o Docker faz **round-robin** entre os dois — no
teste, **3 de 6 requisições furaram o proxy**. Metade do tráfego escaparia e o log mentiria por
omissão. Para interceptar por **nome**, o alvo real tem que **sair do caminho** (virar
`sonarr-real`); por **porta**, não há esse problema — e foi o caminho escolhido.

**O que ainda não está feito:** a retenção própria exposta num `GET /proxied` mais rico (a tabela
já nasce coberta pelos 30 dias do hub, porque herda o `--retention-days`), e o mesmo esquema no
**prod** — que depende do redeploy (hoje suspenso).

**FASE 1 NO STACK (27/09/2026): o `seerr -> sonarr` interceptado por opt-in.** Primeiro passo do
"resto" do mapa, agora cabeado no media-stack. O `seerr` resolve o nome `sonarr` para o **hub** via
`extra_hosts`, e uma `proxy_net` dedicada dá ao hub um IP estático (`PROXY_HUB_IP`, default
`10.42.0.2`); a subnet é declarada (`PROXY_SUBNET`, default `10.42.0.0/24`) porque IP estático exige
subnet própria — `172.31.0.0/24` cai no pool automático do Docker. A flag `PROXY` (default `0`)
implica `HUB=1` (o proxy roda dentro do hub), copia `scripts/proxy.json` para `./proxy.json` e
acrescenta `-f docker-compose.proxy.yml`; `HUB_PROXY=/data/proxy.json` é o switch (`${HUB_PROXY:-}`)
que liga a interceptação no command do hub. O nginx (ingress), o egress e o streaming do Plex
seguem exatamente iguais.

**Validação (3 comandos):** `getent hosts sonarr` dentro do seerr (deve resolver pro IP do hub);
uma chamada HTTP de dentro do seerr para `sonarr:8989` (deve responder, passando pelo hub); e
`GET /proxied` no hub (deve registrar a transação `seerr -> sonarr:8989`).

**Rollback:** `PROXY=0`, rodar `./setup.sh` de novo e `up -d` — o setup para de passar o override e
de exportar `HUB_PROXY`. **O hub não pode dormir** (nada de Sablier nele): com o proxy ligado ele
virou parte do **caminho** do seerr para o sonarr, não só um nó de mensageria.

**FASE 2 NO STACK (27/09/2026): os três pares internos cobertos.** O mesmo mecanismo da fase 1
(`extra_hosts` + `proxy_net` + `--proxy-config`) passa a cobrir os dois pares que faltavam, fechando
o mapa "Leste-Oeste real" do E4:

| par | nomes interceptados | destino real |
|---|---|---|
| `seerr -> sonarr` | `sonarr` | `sonarr:8989` |
| `seerr -> jellyfin` | `jellyfin` (o `JELLYFIN_HOSTNAME`/`JELLYFIN_PORT` do `seerr-setup.py`) | `jellyfin:8096` |
| `sonarr -> download client` | `vpn` **e** `transmission` | `vpn:9091` (porta 9091) |

**A pegadinha do nome (medida, não suposta).** O cliente de download muda de nome conforme o stack:
**com netns** (VPN via gluetun) o transmission vive dentro da netns do `vpn`, sem hostname próprio —
o setup grava `TRANSMISSION_HOST=vpn` / `TRANSMISSION_URL=http://vpn:9091/...`, e é `vpn:9091` que o
Sonarr chama na configuração de casa. **Sem netns** o transmission tem rede própria e volta a ser
`transmission:9091` (o default do `sonarr-customize.py`). Por isso o override registra os **dois**
nomes nos `extra_hosts` do sonarr: nenhum dos dois cenários escapa por DNS. A porta 9091 tem alvo
único (`vpn`) — o `transmission` fica em `destinations` só para o log registrar o nome certo quando
o stack não usa netns.

**`ip_range` obrigatório na `proxy_net` (medido).** Com o `sonarr` também na rede, o pool dinâmico
do Docker começava em `10.42.0.2` e pegava o IP estático do hub: RUN 1 falhou com
`Address already in use` e o hub ficou `created` — agora o `ip_range` (default `10.42.0.128/25`,
via `PROXY_IP_RANGE`) mantém o IP do hub fora do pool dinâmico por construção.

**O streaming não passa pelo proxy.** Plex e Jellyfin servem vídeo pelo **nginx** (ingress, que já
está no `bypass`): o cliente de vídeo fala direto com o servidor de mídia, fora do caminho do hub.
O que é interceptado são só os pares **Leste-Oeste de controle/pedido** (pedidos, biblioteca, RPC do
download client) — que é onde as integrações quebram caladas. Os três pares acima são exatamente
"tudo que não sai da rede" menos o ingress; egress e host seguem fora por decisão.

### E5. VPN plugável (WARP padrão, outras opcionais) — **estudado em 17/09/2026**

**O contrato que já existe (implícito)**: um container em `media_net` que expõe **SOCKS5** e **se
declara saudável** — o healthcheck do `warp` é um `curl --socks5-hostname 127.0.0.1:1080
https://1.1.1.1/cdn-cgi/trace`. Consumidor é **um só**: a transmission. Não há porta publicada, e
como o WARP **não oferece port forwarding**, não entra peer nenhum — o ratio depende só do upload
ativo.

**Feito agora (sem mudar comportamento nenhum)**: o `proxy_url` deixou de ser literal e virou
`__VPN_PROXY__`, renderizado pelo `setup.sh` a partir de `VPN_PROXY`. O valor carrega **a URL
inteira** (default `socks5h://vpn:1080`), então outro esquema também encaixa. (Eu tinha
suposto que o gluetun era "só HTTP" — não é: ele tem SOCKS5, HTTP e Shadowsocks, e o
SOCKS5 dele já é 1080, igual ao WARP.) Num
install que já tem `settings.json`, o setup ajusta **só** essa linha. Testado em três cenários:

| cenário | resultado |
|---|---|
| install novo | sai `socks5h://vpn:1080` (default de hoje) — JSON válido |
| outra VPN (`VPN_PROXY=gluetun:1080`) | sai `socks5h://gluetun:1080` |
| arquivo existente com ajuste manual do dono | só o `proxy_url` mudou (o `rpc-username` sobreviveu), JSON válido |

**O que ainda está acoplado**: o **nome do serviço**, em 6 lugares — as duas definições no compose,
os dois `depends_on: warp: service_healthy`, o `scripts/sonarr-customize.py` (espera warp e
transmission subirem) e o `scripts/e2e-rerun.sh` (`E2E_NO_WARP`). O `depends_on` é o problema real:
**o compose não parametriza nome de serviço**.

**Desenho — implementado depois deste estudo**: serviço pelo **papel** (`vpn`) com **alias de rede `warp`** — quem cita
`warp:1080` (inclusive o default do `VPN_PROXY`) continua funcionando, e o `depends_on` aponta para
o papel. A variante entra por `-f` extra, no padrão que o Sablier já usa: `docker-compose.vpn-warp.yml`
(removido depois: o WARP dedicado saiu) e `docker-compose.vpn-gluetun.yml` (WireGuard/OpenVPN + ~30 provedores, aceitando `.conf`
custom via `VPN_SERVICE_PROVIDER=custom`).

**Alternativa registrada, não recomendada agora**: o modelo **netns**
(`network_mode: service:vpn`) é à prova de vazamento por construção, mas exige abandonar o
`proxy_url` e redesenhar o consumo.

**Por que vale**: trocar de provedor hoje é editar 6 lugares; depois é trocar **uma variável** — e
um provedor com port forwarding (via gluetun) destrava peer entrante e ratio.

**Nota de método**: a medição do IP de saída (host vs via WARP) foi **bloqueada pelo guard** e não
foi refeita. O egress pelo proxy está provado indiretamente: o healthcheck é exatamente esse curl
via SOCKS5 e o container está `healthy`.

**Encaminhamento**: o que sobrou virou o **item 14**.

---
### E6. CLI melhor para o setup
Além do `setup.sh`: uma CLI de verdade para instalar/configurar/verificar. Definir o que ganha
(flags tipadas, validação, `--check`, dry-run) sem duplicar a lógica do shell — idealmente a CLI
chama o mesmo caminho do setup.

### E7. ffmpeg em vez de mkvmerge no tradutor
Estudar fazer o mux só com `ffmpeg`, removendo a dependência do `mkvtoolnix`. **Atenção**: há
motivo documentado para o mkvmerge ser o padrão hoje — em releases com ASS/PGS o mux do ffmpeg
produz um MKV em que o mpv/Haruna desenha só a PRIMEIRA legenda e ignora a adicionada (reproduzido
13/09/2026 com ffmpeg 7.0.2 e 9.0). O estudo precisa reproduzir/refutar isso antes de trocar.

### E8. Dois repos separados com build automático
Separar **hub (Rust)** e **tradutor** em repos próprios, com geração automática das imagens via
GitHub (Actions → registry). Hoje: o hub não tem remoto (branch `master`) e o stack é o repo com
remote. Definir fronteira: o que fica no stack (setup, compose, docs de integração) e o que vira
imagem versionada.

### E9. Migrar do Jellyseerr para o Seerr (3.x) — **estudado e IMPLEMENTADO em 19/09/2026**
**Decisão: migrar, e é barato** — questão de horas, não de um dia. O Seerr 3.x **lê o estado do
2.7.3**; não é reconfiguração do zero.

Imagem oficial: **`seerr/seerr`** (Docker Hub — é o badge do README deles). `ghcr.io/seerr-team/seerr`
também existe e dá a mesma versão. Release **v3.4.1** (30/07/2026). O `fallenbagel/jellyseerr:latest`
parou na **2.7.3** — confirmado lendo o `/app/package.json` das duas imagens, não de memória.

**A pergunta que decidia o estudo, respondida por teste:** rodei o `seerr/seerr:latest` contra uma
cópia do config do 2.7.3. Ele subiu, rodou o *Settings Migrator* (migrações `0001`–`0008`) e chegou
em `Server ready on port 5055`. Os dados **sobreviveram**: 2 usuários, 1 pedido, 1 mídia — e a API
os devolve (`/api/v1/request` e `/api/v1/user` respondem 200 com o conteúdo de antes).

**O único pré-requisito duro: `chown` do config para `1000:1000`.**
O Jellyseerr rodava como **root** (por isso o config de hoje é `root:root`). O Seerr roda como
**`node` — uid/gid 1000** — e **não honra `PUID`/`PGID`**: testei com `PUID=1500` e o processo
continuou como `node`, morrendo com `EACCES: permission denied, mkdir '/app/config/logs/'`. O
entrypoint é idêntico nas duas imagens (388 bytes, sem tratamento de PUID/PGID) — as variáveis que
o compose passa hoje são decorativas. Sem o `chown`, o container **não sobe**.

**O que NÃO muda** (verificado, não suposto):
- porta **5055** e o layout `/app/config` (`db/`, `logs/`, `cache/`, `settings.json`)
- o upstream do nginx `jellyseerr:5055` usa o nome do **serviço**, então a rota fica igual
- a raiz devolve **307 → /login**, que é o que o `e2e-estado.sh` já assere
- o healthcheck do Sablier (`wget /api/v1/status`) → **200**
- o `jellyseerr-setup.py` roda **9/9 sem nenhuma alteração** (login por cookie `connect.sid` +
  `POST /auth/jellyfin` funcionam no 3.4.1)
- `X-Api-Key` responde 200 em `/status`, `/settings/main`, `/request` e `/user`

**Manter o nome `jellyseerr`** (service e container): o nginx, a label `sablier.group=jellyseerr`,
os três scripts de e2e e a regra de ufw (5055) todos dependem dele. Renomear é risco sem ganho.

**Passos da migração:**
1. backup do `jellyseerr/config` (é o estado: `db/db.sqlite3`, `settings.json`)
2. `chown -R 1000:1000` no config
3. trocar a imagem nos **dois** composes (`docker-compose.yml`, `docker-compose.jellyfin.yml`) —
   **fixando a tag** (`seerr/seerr:v3.4.1`), porque `latest` é o mesmo alvo móvel que nos trouxe aqui
4. subir e conferir com o `RUN 6` do harness (rota) e o `RUN 5` (Sablier)

**Dois ganhos de brinde:** a imagem cai de **2,08 GB para 1,3 GB** (~780 MB), e o 3.x ganhou suporte
a **PostgreSQL** via `DB_TYPE` (default segue `sqlite` — não é necessário para migrar).

**FECHADO**: o contrato de pedido é **por temporada** em 2.7.3 e em 3.4.1 — a checagem de 3.x já
confirmou que `EpisodeRequest` não existe, e o E11/`E13` validaram o `POST /api/v1/request` com
`seasons` no e2e. O que sobra como limitação (não como pendência) está registrado no item de
Jellyseerr: **pedido por episódio não é suportado pelo projeto** — o workaround é pedir a temporada
e desmarcar no Sonarr.

**Implementado em 19/09/2026.** Rename completo (11 arquivos, 143 substituições) + `git mv` do
script para `scripts/seerr-setup.py`. A **tag é `v3.4.1` — com o `v`**: `3.4.1` sem o `v` não
existe no Docker Hub (descoberto na prática, o setup quebrou com "not found"). O BACKLOG ficou
fora do rename de propósito: aqui o Jellyseerr é o nome da coisa *antiga*. `setup.sh` passou a
migrar o diretório do nome antigo e a ajustar o dono do config para `1000:1000` — e o `chown`
olha o **conteúdo**, não só o diretório de topo (o diretório já estava no 1000 enquanto
`settings.json`, `db/`, `logs/` e `cache/` seguiam root: foi assim que o e2e entrou em crash-loop
com `EACCES` mesmo com o diretório "certo").

**FECHADO**: o contrato de pedido é **por temporada** em 2.7.3 e em 3.4.1 — a checagem de 3.x já
confirmou que `EpisodeRequest` não existe, e o E11/`E13` validaram o `POST /api/v1/request` com
`seasons` no e2e. O que sobra como limitação (não como pendência) está registrado no item de
Jellyseerr: **pedido por episódio não é suportado pelo projeto** — o workaround é pedir a temporada
e desmarcar no Sonarr.
**Superfície HOST (fora do repo):** o `avahi-publish-subdomains.sh` do host (root) publicava
`jellyseerr.ravipc-cachy.local`. A lista já foi reescrita em 25/10/2026 para
`plex sonarr transmission qbittorrent jellyfin hub` — o nome antigo saiu e `hub` entrou. `seerr`
**não** entra enquanto o prod não rodar o serviço: nome publicado sem destino é um endereço que
não abre. Falta só o `systemctl restart avahi-publish-subdomains` (é do operador, precisa de sudo).

### E10. NATS JetStream como camada de mensageria — **estudado em 19/09/2026, DECIDIDO: fica com o hub**
**Pedido:** mensageria com retry — publicar para N consumidores, limites de retry configuráveis,
log de 30 dias dos retries que falharam e rotina automática de limpeza. **E medir.**

**O achado que muda a conversa:** o stack **já tem tudo isso**. O `event-hub` faz fan-out para N
subscribers, retry configurável por subscriber, log de tentativas e **retenção de 30 dias com
limpeza automática** (README, seção do Hub) — em **2,75 MB de RAM**. Ou seja: o NATS não viria
preencher um buraco, viria **substituir um componente que já funciona**.

**PoC executado** (`scripts/estudo-nats-jetstream.py`, NATS 2.15.0, storage em arquivo). As quatro
exigências foram demonstradas, não deduzidas:

| exigência | como foi demonstrado |
|---|---|
| publicar → N consumidores | 1 publicação em `media.imported` → **3 consumidores duráveis**, cada um com a mensagem pendente (fan-out; um consumidor com N workers seria work-queue, e o JetStream faz as duas) |
| retry com limite configurável | consumidor `flaky` com `max_deliver=3`, `ack_wait=2s`, `backoff=[1,2]` → entregas em **1,0s e 2,0s** de intervalo, e parada no limite |
| log de 30 dias dos que falharam | advisory `$JS.EVENT.ADVISORY.CONSUMER.MAX_DELIVERIES.EVENTS.flaky` → serviço de dead-letter busca a mensagem por `stream_seq` e republica em `FAILED` (**`max_age=2592000s`**) com consumer, tentativas e corpo |
| limpeza automática | **nativa**: stream com `max_age` se purga sozinha — provado com um stream de 15s que zerou sem cron nenhum |

**Medições** (host CachyOS, localhost, storage em arquivo):

| | NATS JetStream | `event-hub` (hoje) |
|---|---|---|
| RAM | **21,6 MB** | **2,75 MB** |
| imagem | **26 MB** (scratch, sem shell) | build local |
| disco | **396 KB** para 5 streams / 3.506 msgs (~75 B/msg) | — |
| latência publish→consume | **p50 0,31ms · p95 0,35ms · p99 0,39ms · max 0,46ms** | — |
| throughput | publish **7.355 msg/s** (com ack por msg) · consume **50.774 msg/s** (lote) | — |
| cold start | **201–252 ms** | — |

Ressalva de método, porque a primeira medição saiu errada: o bench publicava tudo e só depois
consumia, e chamou de "latência" a espera na fila — deu **p95=395ms**. Com o consumidor rodando em
paralelo (o caso real) o número caiu para **sub-milissegundo**. A diferença de três ordens de
grandeza era artefato da medição, não do servidor.

**O que o NATS NÃO substitui:** o hub faz duas coisas — (a) rotear/retentar/reter e (b) **executar
comando em container** (o executor com `docker run`, que é como `license-br` e `jellyfin-refresh`
rodam). O NATS faz (a) com padrão de mercado e clientes em 10+ linguagens; **(b) continuaria sendo
código nosso**. Adotar NATS, então, **parte o sistema em dois** em vez de simplificá-lo — a menos
que o executor também seja reescrito, e aí o ganho é trocar código próprio por código próprio com
um broker no meio.

**Recomendação:** não trocar por trocar. O hub resolve o pedido hoje, com 1/8 da RAM. O caso a
favor do NATS é outro: se a mensageria virar **infra crítica** (clustering, persistência com
garantia, vários serviços fora do stack publicando, KV/object store), aí um broker mantido pela
CNCF vale os ~19 MB extras e o componente a mais pra operar. Se continuar sendo evento de
Sonarr/Jellyfin dentro de casa, o hub já está no ponto.

**DECISÃO (19/09/2026): fica com o hub.** O NATS não entra. O hub resolve as quatro exigências com
1/8 da RAM e sem partir o sistema em dois — adotar broker só se justificaria se a mensageria virasse
infra crítica, o que não é o caso de evento de Sonarr/Jellyfin dentro de casa. O PoC fica no repo
como evidência (e como ponto de partida, se o cenário mudar).

**O Apprise saiu no mesmo movimento** (commit `8a1fb7d`, fora deste estudo — está aqui só pra não
parecer que ficou pendente): era **caminho morto**. O `alert()` do `translator/app.py` mandava um
POST opt-in por `APPRISE_NOTIFY_URL`, que **não era definido em lugar nenhum** — nem no compose, nem
no `.env`, nem no `setup.sh`. E o Apprise nunca foi dependência: o `alert()` postava num endpoint
HTTP e **não existe container apprise no stack**. Ou seja, dava a impressão de existir notificação
de falha sem existir. Removido sem perda: o `publica_status()` na linha de cima já publica a falha
no hub (`subtitle.status`), e é lá que a reentrega acontece.

**PoC fica no repo** como evidência reprodutível: `scripts/estudo-nats-jetstream.py`
(não é integração — sobe um `poc-nats` à parte e roda contra ele).

---

### E11. Testes de contrato em todo o sistema (garantir as integrações)
**Pedido:** testes de contrato cobrindo o sistema, pra garantir que as integrações não quebrem
caladas. É o que o E2E por estado **não** dá: ele prova que o caminho de hoje funciona, não que o
contrato do outro lado continua o mesmo.

**O problema, com o que já custou.** Hoje o e2e valida ESTADO (rota→serviço, netns/egress, ApiKeys)
e isso pegou 7 bugs de raiz. Mas todos os contratos entre serviços são **implícitos**, e é aí que o
sistema quebra:

| contrato | onde vive hoje | o que acontece se mudar |
|---|---|---|
| `POST /ingest` do hub (payload, `topic`, `kind`) | só no código do hub (Rust) + `events.json` | hub aceita, executor não acha o tópico |
| formato do `events.json` | validado no boot do hub | hub não sobe |
| `GET /translate?path=` do tradutor | o harness chama, mas nada fixa o formato | silencioso |
| `POST /auth/plex`, `/settings/plex`, `?sync=1` | descoberto a mão | o `seerr-setup.py` falha no meio |
| API do Sonarr (`/api/v3/...`, `X-Api-Key`, enums numéricos) | contrato de terceiro | pega só em produção |
| shape do `subtitle.status` | consumido pelo hub | tradução "passa" e nada chega |
| resposta do Sablier (página de espera vs 200) | **já mordeu**: sem `blocking` o hub recebe 200 e acha que entregou | perda silenciosa de entrega |

Os três últimos são do tipo que **não dá erro**: o fluxo termina "com sucesso" e a coisa não
aconteceu. Foi exatamente o padrão do `SONARR_API_KEY` vazio (as 4 entregas por `command` falhavam
com o evento já consumido) e do `JELLYFIN_URL` vazando.

**O que um teste de contrato faz diferente:** ele fixa o **acordo** entre dois lados e falha quando
um dos dois muda sozinho — sem subir o fluxo inteiro. Roda em segundos, não em minutos.

**Escopo a definir (é o miolo do estudo):**

1. **Que contratos entram na primeira leva.** Sugestão: os **internos** primeiro (`/ingest`, o
   `events.json`, o `subtitle.status`, as rotas do nginx), porque são nossos e mudam sem aviso. Os
   **de terceiro** (Sonarr, Jellyfin, Seerr) valem como *smoke* de forma de resposta — pegam
   upgrade de imagem que muda campo, que é o risco real do `latest`/tag fixada.
2. **Onde os contratos são declarados.** Um `contracts.json` versionado com o repo, lido pelo
   mesmo harness — **não** esquema espalhado em asserts. Discussão: escrever à mão ou **derivar do
   próprio serviço** (o hub sabe seus tópicos; o tradutor sabe seus endpoints).
3. **Contrato contra esquema.** Para o que for JSON, comparar com JSON Schema dá mensagem de erro
   útil ("faltou `kind`"), em vez de `KeyError`. Vale o custo de manter os esquemas?
4. **Modo.** `--contract` no harness (roda só os contratos), e se entra como RUN 7 do `e2e-rerun.sh`
   ou como passo do setup — lembrando que o harness exige **portas livres** e o e2e vivo não pode
   ser perturbado.
5. **Provar que pega.** Um teste de contrato que nunca falhou não vale nada: incluir um caso que
   **muda o payload de propósito** e exige que o contrato acuse. Sem isso, é decoração.
6. **Fronteira com o E2E.** O E2E prova *fluxo de ponta a ponta*; o contrato prova *acordo entre
   dois lados*. Deixar explícito o que é de quem, senão viram dois conjuntos se sobrepondo.

**O que não é:** não é teste unitário (não é sobre função nossa) e não substitui o E2E por estado.
É a camada que fica no meio: o E2E diz "o fluxo funciona hoje"; o contrato diz "e vai continuar
funcionando quando um lado mudar, ou eu aviso".

### E12. Correlação entre chamadas + corpo do comando — **estudado em 20/09/2026**

**A pergunta de origem:** "conseguimos traçar as chamadas que são realizadas no sistema?" A
resposta medida: **traçar, sim** — o proxy registra 1.000+ transações com origem, destino,
método, caminho, status, bytes e ms. Mas dois buracos ficam visíveis:

1. **Não há correlação.** O proxy vê chamadas **isoladas**. Não existe id ligando "o Seerr pediu
   X" a "o Sonarr baixou Y". Vê-se as duas pontas, sem poder provar que são a mesma operação.
2. **Não se sabe *qual* ação foi pedida.** O log diz `POST /api/v3/command → 201`; não diz se foi
   `RefreshSeries`, `MissingEpisodeSearch` ou `RescanSeries`. A **intenção** da ação é invisível.

---

#### PARTE 1 — Correlação: a chave certa **NÃO é o hash**

> **Correção de rumo importante.** A primeira versão deste estudo propôs o **hash do torrent**
> como elo. O usuário objetou: *"não tem outra opção? lembre-se que o sistema gerencia tudo que
> ocorrer **mesmo depois do download terminar**"*. Ele está certo, e a medição confirma: o hash
> **morre no import**. A chave certa é o **`tvdbId`**.

**Por que o hash não serve.** Cobertura medida nos eventos reais do hub:

| evento | total | tem hash | tem `series_id` | tem episódio |
|---|---|---|---|---|
| Download | 16 | 13 | 16 | 16 |
| Grab | 16 | 13 | 16 | 16 |
| SeriesAdd | 4 | **0** | 4 | 0 |
| SeriesDelete | 3 | **0** | 3 | 0 |
| **EpisodeFileDelete** | 3 | **0** | 3 | 3 |

O `EpisodeFileDelete` é a prova do ponto: **zero hash**, mas o episódio está identificado. Todo o
pós-download (import, rename, scan, upgrade, delete) acontece **sem torrent** — logo, sem hash.

**O `tvdbId` cruza os TRÊS sistemas.** Verificado ponta a ponta, com o mesmo título:

```
Sonarr:   tvdbId=371310                                    'Mushoku Tensei: Jobless Reincarnation'
Jellyfin: Tvdb=371310   Tmdb=94664                         'Mushoku Tensei: Jobless Reincarnation'
Seerr:    tvdbId=371310 tmdbId=94664   {status:4, mediaType:tv}
```

**O mesmo `371310` nos três.** E o Seerr expõe **os dois** ids (`tmdbId` e `tvdbId`), o que fecha
a ponte entre o mundo TMDB (Seerr) e o mundo TVDB (Sonarr/Jellyfin).

**A hierarquia de identificadores, medida:**

| identificador | cobre o quê | sobrevive pós-download | cobertura observada |
|---|---|---|---|
| `hash` / `download_id` | o torrent (só a fase de download) | **não** — morre no import | 13/16 eventos |
| **`tvdbId`** | **o título, entre sistemas** | **sim** (id externo) | 54 eventos, 3 sistemas |
| `series_id` + season + ep | o episódio dentro do Sonarr | **sim** | **100% dos eventos** |
| `path` do arquivo | o arquivo no disco (o que o Jellyfin indexa) | **sim** | 14 arquivos reais |

**Por que NÃO o `series_id` + season + ep** (pergunta do usuário: *"pq não o series_id+season+ep?"*).
O trio é a chave mais completa **dentro** do Sonarr — 100% dos eventos — mas falha em três pontos
que o trace exige, e cada um foi medido:

1. **É id INTERNO — não cruza sistemas.** O mesmo episódio tem ids diferentes em cada serviço:

   ```
   SONARR    Mushoku Tensei S03E01  →  series_id = 1
   JELLYFIN  o MESMO episódio       →  SeriesId  = ee8b4ca942be67857dc1f657873ce255
   ```

   `series_id = 1` não significa nada no Jellyfin: é um número que o Sonarr inventou no banco
   dele. O trio funciona **dentro** do Sonarr e para na porta.
2. **O `series_id` é REUSADO.** O "Test Hub" pegou o **id 42 três vezes** (add → delete → add).
   Ancorar no trio faria o histórico de uma série **antiga** se fundir com uma **nova** que
   herdou o número. O `tvdbId` não colide: é id do catálogo externo.
3. **Não cobre 16% dos eventos.** `SeriesAdd`, `SeriesDelete` e rename de série não têm episódio
   (medido: **7 de 42**) — não há trio para ancorar.

| chave | dentro do Sonarr | **entre sistemas** | estável | cobre evento de série |
|---|---|---|---|---|
| `series_id` + season + ep | 100% | **não** (id interno) | **não** (reusa) | não |
| **`tvdbId`** | 100% | **sim** (3 sistemas) | sim | sim (é do título) |

**Mas não são excludentes — complementam,** e é assim que o desenho deve usar os dois:

- **`tvdbId` = a espinha do trace.** Liga Seerr → Sonarr → Jellyfin e sobrevive ao download
  (import, rename, upgrade, delete). Responde "esta série".
- **`series_id` + season + ep = a âncora do episódio.** Diz **qual** episódio, dentro do sistema
  onde ele vive. Responde "esta série, neste episódio".
- O Jellyfin **também expõe `Tvdb` por episódio** (o S03E01 tem `Tvdb=10569214`), o que permite
  ancorar o episódio por **id externo** em vez de depender do `series_id` interno de qualquer um
  dos dois sistemas. Melhor ainda que o trio.

**Desenho recomendado: `tvdbId` como chave primária do trace, trio como detalhamento do episódio,
`hash` como detalhe da fase de download.** O trace fica ancorado no **título** (que vive para
sempre); o episódio entra pelo trio (ou pelo `tvdbId` do episódio, quando disponível); e o hash é
atributo de uma das etapas, não a espinha.

**Custo: baixo, e sem componente novo.** O `tvdbId` **já está no evento do hub** (é um dos campos
do payload, 54 ocorrências) e **já passa pelo proxy** — quando o Seerr consulta o Sonarr ou o
Jellyfin, os ids vêm nas respostas. Mesma técnica do `mascarar_sensiveis`: olhar o corpo que
**já passa** e extrair um campo, sem persistir o corpo. Precisaria de:

1. Um extrator por rota: do `/api/v3/*` do Sonarr tirar `tvdbId`; do Jellyfin idem; o hub já tem
   `tvdb_id` no payload do evento.
2. Uma coluna `correlation_id` em `proxied_requests` (nullable, indexada) — mesmo padrão do
   `idempotency_key` que o hub já usa em `events`.
3. Um `GET /trace?tvdb=371310` que junta as tabelas: a linha do tempo do **título** — pedido no
   Seerr → busca no Sonarr → grab → download no Transmission → import → indexação no Jellyfin →
   rename/upgrade/delete. **Tudo**, não só a janela do download.

**O que isso habilita:** responder "esta série — quem pediu, quando chegou, onde está, o que já
aconteceu com ela". É o que o usuário descreveu: o sistema gerencia **tudo que ocorrer**, e o
trace tem que acompanhar isso.

**Limite honesto remanescente:** chamadas que não tocam um título (ex.: `RefreshSeries` global,
sem `seriesId`) não têm `tvdbId` para ancorar. Para essas, resta **tempo + origem** — mais frágil.
Vale registrar como limite em vez de prometer trace universal.

---

#### PARTE 2 — Corpo do comando: **por rota, e o que interessa é barato**

**O que o corpo do comando contém** (verificado disparando um `RefreshSeries` pelo proxy):

```json
POST /api/v3/command?apikey=***   (24 bytes de request)
{"name":"RefreshSeries"}
→ resposta 201: {"name":"RefreshSeries","commandName":"Refresh Series","body":{...}}
```

**Sem credencial no corpo.** A credencial (`apikey`) vai na **query**, e essa já é mascarada.
Ou seja: as duas coisas são ortogonais — o mascaramento de hoje não conflita com guardar o corpo.

**Volume real medido** (1.000 transações do e2e):

| rota | chamadas | maior request | maior response | conteúdo | veredito |
|---|---|---|---|---|---|
| `/api/v3/command` | 322 | **36 B** | 331 B | `{"name":"RefreshSeries"}` | **alto valor / baixo risco** |
| `/api/v3/queue` | 324 | 0 B | 972 B | títulos, caminhos, tamanhos | valor médio / risco baixo |
| `/transmission/rpc` | 350 | **44.420 B** | 2.725 B | magnet/link de tracker | **risco: credencial de tracker vem do release** |

**Números que decidem o desenho:**

- Guardar **só o `/api/v3/command`**: ~115 KB = **14,5%** do tráfego observado.
- Guardar **tudo**: 796 KB = 100% — e o de maior volume é justamente o `torrent-add` (44 KB de
  magnet), que **não agrega nada** ao trace e carrega credencial de tracker do release.

**Conclusão do desenho: corpo é opt-in POR ROTA, não global.** É o mesmo padrão que o projeto já
usa em toda parte (`LITEFIN_PLUGIN`, `SABLIER`, `BUS_*`). A config do proxy ganha algo como:

```json
"capture_body": { "/api/v3/command": true }
```

E aí a decisão original do usuário ("metadados, por enquanto") **continua válida** como padrão —
o corpo entra como exceção declarada, rota a rota.

**Riscos a tratar antes de ligar:**
1. **Tamanho:** o `44 KB` do `torrent-add` mostra que sem teto o SQLite incharia. Teto por captura
   (ex.: 4 KB) + `truncated: true` resolve.
2. **Credencial de tracker** no magnet de um `/transmission/rpc`: se um dia alguém ligar captura
   nessa rota, o mascaramento tem que cobrir **URL com `passkey=`/`authkey=`**, não só querystring.
3. **Retenção:** corpo é mais sensível; herda os 30 dias do hub, mas vale considerar prazo menor
   para conteúdo do que para metadado.

---

#### Recomendação de ordem

1. **Correlação primeiro, ancorada no `tvdbId`** (não no hash — ver a correção de rumo na
   Parte 1). O id já existe nos três sistemas e sobrevive ao download; é o que transforma "log de
   chamadas" em "trace" e cobre o ciclo inteiro, não só a janela do torrent. Não mexe na decisão
   de metadados.
2. **Corpo do comando depois**, restrito ao `/api/v3/command` (14,5% do volume, zero credencial),
   como opt-in declarado. Resolve o "qual ação foi pedida" sem abrir o corpo de tudo.
3. **Não ligar captura no `/transmission/rpc`** — é o de maior volume, menor valor e maior risco.

### E13. Trace: plano de execução em 4 etapas — **✅ TODAS AS 4 ETAPAS ENTREGUES (20/09/2026)**

*Etapas 1-4 implementadas, testadas contra tráfego real e medidas. Ver as seções por etapa abaixo.*

**Plano do usuário, validado etapa por etapa contra o que já existe:**

1. **Mapear e isolar requests que não vão entrar** (o bypass/escopo)
2. **Salvar o payload das requests**
3. **Extrair os valores que interessam** dos payloads
4. **Criar estrutura de correlação** para identificação

A ordem está certa e cada etapa **depende da anterior**: sem a 1 guarda-se ruído; sem a 2 não há o
que extrair; sem a 3 não há chave; sem a 4 as chaves não se ligam.

---

#### ETAPA 1 — Isolar o que não entra — **✅ IMPLEMENTADA (commits `f3ab7e3`, `8b2ad67`)**

**A distinção que organiza tudo:** existem **duas** exclusões, e elas são coisas diferentes:

| mecanismo | decide | a request passa? |
|---|---|---|
| `bypass` (host/porta) | o que **não é interceptado** | **não** — nem passa pelo proxy |
| **`ignore_paths`** (destino/rota) | o que **não é registrado** | **sim** — passa e funciona, só não vira linha |

O `bypass` já existia (8 testes + E2E). A etapa 1 acrescentou o `ignore_paths`.

**Regras aplicadas** (medidas no tráfego real, 1.000 transações):

| rota | requests | volume | decisão |
|---|---|---|---|
| `/transmission/rpc` | 341 | **207 KB req + 419 KB resp** | **ignorada** — polling do RPC; **uma chamada carrega 44 KB de magnet COM CREDENCIAL DE TRACKER**; o que interessa (`hashString`) será extraído na etapa 3 |
| `/api/v3/qualityProfile` | 5 | 12 KB | **ignorada** — config estática, nunca muda |
| `/api/v3/queue` | 321 | 42 KB | registrada — é o estado da fila |
| `/api/v3/command` | 320 | 114 KB | registrada — é a ação pedida |
| `/Items`, `/api/v3/series`, `/api/v1/media`, `/api/v3/episode`, `/api/v1/request` | 1-4 cada | — | registradas — **são as que trazem os ids** |

**A regra casa por `(destino, prefixo de rota)`** e compara o caminho **sem query** — senão
`?apikey=` mudaria o match a cada request. O destino é o **resolvido** (nome lógico, ex.: `vpn`),
e o match ignora maiúscula e porta. Cada regra carrega um **`motivo`** obrigatório na config, para
que a omissão não vire mistério depois.

**Ganho:** o `/transmission/rpc` sozinho era **78% do volume** gravado e **35% das linhas**. Nada
de valor se perde — a informação útil (o hash) entra na etapa 3 por extração, não por log de corpo.

**7 testes novos** (`tests/proxy_ignore.rs`), incluindo o caso que mais importa: **a mesma rota em
outro destino NÃO é ignorada** (a regra é o par, não a rota solta) e **a query não muda o match**.

**Medição — e o erro do primeiro medidor.** A primeira tentativa deu **falso negativo**: eu lia
`?limite=400` duas vezes e comparava contagens, mas o Sonarr gera tráfego contínuo — as duas
leituras caíam na mesma **janela deslizante** e nada se movia. O contador correto é **`/metrics`**,
que é cumulativo. Com ele, o resultado é inequívoco:

```
chamar /transmission/rpc     -> proxied_total delta=0  (mas o Transmission RESPONDEU)
chamar /api/v3/qualityProfile-> proxied_total delta=0  (mas veio com dados)
chamar /api/v3/queue         -> proxied_total delta=+1
```

**Os quatro critérios passaram:** ignora a rota declarada, mantém as úteis, **e o fluxo entre
serviços não quebrou** — a request ignorada continua sendo encaminhada e respondida de verdade.

#### ETAPA 2 — Salvar payload — **✅ IMPLEMENTADA (commit `1839a74`, `247e4bf`)**

Volume medido: request 218.713 B, response 741.969 B (1.000 transações).

**Risco concreto medido:** uma **única** request carrega **44.420 B** — um magnet com **credencial
de tracker**. E uma resposta chegou a **44.827 B**. Sem teto, o SQLite incha e guarda segredo de
terceiro.

**Desenho implementado:**

- **Captura OPT-IN POR ROTA** (`capture_body` na config). A lista nasce **vazia**: o padrão
  continua sendo "só metadados", a decisão original do usuário. Mesmo padrão de
  `LITEFIN_PLUGIN`/`SABLIER`/`HUB`.
- **Por rota, e não por flag global**, porque o risco e o volume variam brutalmente:
  `/api/v3/command` tem **36 B** e traz `{"name":"RefreshSeries"}`; `/transmission/rpc` tem
  **44 KB** e traz credencial de tracker. Um flag global obrigaria a escolher entre não ter um ou
  guardar o outro.
- **Teto padrão: 4 KB** (o maior corpo útil medido é 970 B).
- **O hash é do corpo COMPLETO**, mesmo quando o texto guardado está truncado — é o que permite
  dizer "truncado, mas sei exatamente o que era". Há teste específico para isso.
- Corpo binário cai para **base64**, sem dependência nova (~20 linhas).

**Config aplicada no e2e:**

```json
"capture_body": [
  { "destination": "sonarr", "path_prefix": "/api/v3/command", "response": false,
    "motivo": "o corpo diz QUAL ação foi pedida (36B, sem credencial)" },
  { "destination": "sonarr", "path_prefix": "/api/v3/series",  "response": true,
    "motivo": "a resposta traz tvdbId/tmdbId/imdbId — os ids que ancoram o trace (etapa 3)" }
],
"max_body_bytes": 4096
```

**Medição final** (tráfego real, 4 critérios):

| critério | resultado |
|---|---|
| rota declarada (`/command`) guarda o corpo | **SIM** — `{"name":"RefreshSeries"}` |
| rota não declarada (`/queue`) guarda corpo | **NÃO** (correto — o padrão se mantém) |
| o corpo guardado é legível | **SIM** — dá para ver **qual** comando foi pedido |
| o hash confere com o corpo real | **SIM** — `161859df…` bate com o `sha256sum` independente |

**O ganho prático:** o log passou a dizer **qual ação foi pedida** — `RefreshSeries`,
`RefreshMonitoredDownloads` — em vez de apenas "houve um POST".

**DOIS bugs encontrados ao ligar no e2e** (invisíveis nos 8 testes de unidade, porque estes
chamam a função direto e não o caminho HTTP):

1. **O `SELECT` de `list_proxied` não trazia as colunas novas**, e a struct `ProxiedRequest`
   também não as tinha na serialização. O dado **estava gravado** no SQLite (confirmado lendo o
   banco direto), mas a API devolvia `null` — e depois passou a devolver **500**. Ou seja: o
   instrumento de leitura mentia sobre o próprio sucesso da escrita.
2. Antes disso, eu quase concluí "a captura não funciona": o teste lia `GET /proxied` e via tudo
   vazio. Lendo o **banco direto**, as linhas com corpo estavam lá, com o hash batendo. **O
   instrumento estava errado de novo, não a regra** — a segunda vez nesta etapa (a primeira foi
   na etapa 1, com a janela deslizante do `?limite=`).

**Lição que vale para a etapa 3:** quando o resultado esperado não aparece, **verificar o
instrumento antes de concluir que a regra falhou**. Nos dois casos desta etapa o código estava
certo e a medição é que estava olhando para o lugar errado.

#### ETAPA 3 — Extrair os valores — **✅ IMPLEMENTADA (commit `d23ed87`)**

O `mascarar_sensiveis` já percorria a query campo a campo; o extrator é a **mesma caminhada**, com
outra regra: em vez de apagar, **capturar**. Não foi infraestrutura nova — é função irmã da que já
existia.

**O ACHADO QUE MUDOU O DESENHO** (medido, não suposto): o teto da etapa 2 corta o corpo em 4096 B,
mas no JSON do Sonarr o **`tvdbId` está no offset 4134** — o corte joga fora exatamente o campo que
ancora o trace. **Truncar por tamanho não serve para extrair.**

```
title              offset 2
alternateTitles    offset 52      ← 1.100 bytes de títulos alternativos
path               offset 3943
tvdbId             offset 4134    ← o teto (4096) corta ANTES daqui
tmdbId             offset 4186
```

**A correção é a ORDEM das operações: extrair do corpo COMPLETO, depois truncar para guardar.** O
extrator vê o JSON inteiro (onde estão os ids); o banco guarda o recorte higienizado. Há teste
fixando isso (`extrair_tem_que_ser_antes_do_truncamento`), com um corpo onde o campo está depois do
teto — e ele prova que extrair depois do truncamento perde o valor.

**Desenho implementado:**

- **Extrator declarativo por rota** (`extract_fields`), com caminho de campo:
  `[].tvdbId` ou `arguments.torrents[].hashString`.
- **Independente de `capture_body`** — dá para extrair sem guardar o corpo, que é o que resolve o
  caso do transmission (rota que não se quer guardar).
- **A âncora** (`correlation_key` + `correlation_kind`) é escolhida pela hierarquia do E12:
  `tvdb > tmdb > imdb > torrent > path`. O conjunto completo vai em `extracted` (contexto).
- **Valor vazio não vira chave** (`downloadId: ""` numa fila vazia não identifica nada, e faria
  todas as transações vazias colidirem entre si).
- **Corpo não-JSON não inventa valor**: devolve vazio e conta o descarte.

**Config aplicada no e2e** (3 rotas): `/api/v3/series` (tvdb/tmdb/imdb/title/path),
`/api/v3/queue` (downloadId/seriesId), `/transmission/rpc` (hashString).

**Medição:**

| rota | resultado |
|---|---|
| `/api/v3/series` (resposta **truncada=1**) | `correlation_key='371310' kind='tvdb'` — **o id depois do teto veio** |
| `extracted` da mesma linha | `{"imdb":"tt13293588","path":"/animes/...","title":"Mushoku Tensei..."}` |
| `/transmission/rpc` (rota em `ignore_paths`) | `correlation_key=<hash> kind='torrent'` |
| o mesmo hash nos eventos do hub | **2 eventos** — `download_id` do Sonarr |

**=> O TRACE FECHA:** o proxy extrai o hash da fase de download, e o hub tem o mesmo hash no evento
do Sonarr. As duas pontas se ligam.

#### TRÊS bugs encontrados ao ligar no e2e

1. **O `ignore_paths` (etapa 1) anulava a extração.** Ele fazia `return` antes de gravar e levava a
   extração junto: uma rota ignorada **nunca extraía**, mesmo com `extract_fields` declarado. Isso
   tornava inúteis as duas declarações justamente na rota que mais precisa delas
   (`/transmission/rpc`: volumosa e com credencial, mas dona do `hashString`). **Agora são
   independentes:** a rota ignorada com valor extraído grava uma **linha magra**, com `path` marcado
   `extraido:/transmission/rpc` para não poluir a leitura de tráfego. Extrair o que interessa de uma
   rota que não se quer guardar é exatamente o ponto — **o valor tem 40 chars, o corpo é que é
   grande.**

2. **O extrator só tratava `[]` no início do caminho.** O caminho do transmission é
   `arguments.torrents[].hashString` (lista **dentro de um objeto**) e devolvia vazio **em
   silêncio** — descoberto num exemplo de depuração, **não** num teste. Corrigido para aceitar `[]`
   em qualquer posição.

3. **O JSON truncado não parseia** (confirmado: *"Expecting property name… char 4094"*). A extração
   precisa rodar antes; e quando recebe corpo inválido, devolve vazio e **reporta o descarte** em vez
   de devolver ids soltos de um texto cortado — era o que a regex fazia, e estava errado.

**10 testes novos** (`tests/proxy_extract.rs`), incluindo o caso do `[]` aninhado e o do valor vazio.
**Total: 33 testes.**

#### ETAPA 4 — Estrutura de correlação — **✅ IMPLEMENTADA (commit `32c2558`)**

O elo já estava provado (`tvdbId=371310` nos três sistemas). A etapa 4 é a **consulta**: juntar as
duas fontes numa linha do tempo única.

**As duas fontes, e por que precisam ser juntadas:**

| fonte | o que vê | o que não vê |
|---|---|---|
| **`proxied_requests`** (proxy) | quem chamou quem, quando, com que resultado | o **significado** (o `POST /api/v3/command` não diz que é refresh de série) |
| **`events` + `deliveries`** (hub) | o que aconteceu com o título — Grab, Download, SeriesAdd | o **tráfego** entre serviços |

**`GET /trace?tvdb=371310`** (ou `?tmdb=`, `?imdb=`, `?torrent=`, `?path=`). Exatamente **uma
âncora** por consulta — aceitar várias misturaria traces de títulos diferentes numa resposta só.

**O que o trace NÃO faz, de propósito:** inventar ligação. Se as duas fontes não têm a mesma
chave, ele devolve os dois lados **separados** e diz `correlacionado: false`, com aviso explicando
qual lado respondeu. **Misturar por tempo daria um trace plausível e falso — pior que não ligar.**

**O primeiro trace real** (`tvdb=371310`) devolveu **29 linhas** (2 do proxy, 27 do hub), ordenadas:

```
17:30:10 [hub]   evento SeriesAdd — Mushoku Tensei: Jobless Reincarnation
                 para: media.added(permanent_failure)
17:30:27 [hub]   evento Grab — Mushoku Tensei: Jobless Reincarnation S03 score ...
                 para: episode.grabbed(permanent_failure)
   ... (12 Grabs) ...
15:16:20 [hub]   evento Download — Mushoku Tensei: Jobless Reincarnation
                 para: media.imported
21:27:53 [proxy] GET /api/v3/series -> 200     quem=172.22.0.10  para=sonarr:8989
                 ids: imdb=tt13293588, path=/animes/..., tmdb=94664, tvdb=371310
```

#### QUATRO bugs/achados no caminho

1. **A busca dos eventos usava `%"371310"%`** (o valor **entre aspas**), mas no payload o id vem
   como **número JSON** — `"tvdb_id":371310`. O `LIKE` não achava nada e o trace dizia *"só o proxy
   respondeu"* para um evento que existia. Agora busca as duas formas (`:%valor%` e `"valor"`).
2. **Os tópicos não estão no payload** (o payload guarda o evento cru do Sonarr). Vivem em
   `deliveries`, e a ligação é **`deliveries → subscribers → topics`** — `deliveries` **não tem**
   `topic_id` (quem tem é o subscriber). A primeira query juntava direto com `topics` e falhava com
   *"no such column: d.topic_id"*.
3. **O campo `raw` do payload** traz informação de domínio valiosa (release, formato, score) que
   estava sendo ignorada. Agora vira resumo na linha: *"evento Grab — Mushoku Tensei S03 score"*.
4. **Um dos testes estava errado, não o código.** `chave_de_outro_tipo_nao_colide` verificava se o
   evento era *achado* — mas a busca por `LIKE` é ampla de propósito (payload cru, nomes de campo
   variados). O comportamento correto é o evento aparecer com o id **nomeado** como `series_id`:
   isso é **contexto**, não colisão. Colisão seria tratar `series_id=1` como `tvdb=1`. O teste
   passou a verificar o **nome** do id reportado.

#### ⚠️ ACHADO OPERACIONAL que o trace revelou sozinho

**Todos os 37 eventos** de `Grab`/`SeriesAdd` destinados a `episode.grabbed`/`media.added` estão em
**`permanent_failure`**, enquanto 37 entregas chegam. O erro registrado nas `deliveries`:

```
/scripts/license-br.sh: line 29: SONARR_API_KEY: SONARR_API_KEY nao definido
/scripts/prioritize-episodes.sh: line 38: SONARR_API_KEY nao definido
/scripts/progressive-import.sh: line 42: SONARR_API_KEY nao definido
```

**Três features do stack não estão funcionando** — o subscriber de tipo `command` chama os scripts
sem a variável de ambiente. Não é bug do trace: **é o trace mostrando um problema real que estava
invisível.** Registrado como **E14**.

**7 testes novos** (`tests/trace_correlacao.rs`), incluindo os casos em que o trace **não deve
fingir** correlação (só proxy, só hub, nada encontrado) e o do título que contém o número (não pode
virar id). **Total: 40 testes.**

---

#### Veredito

| etapa | viável? | base |
|---|---|---|
| 1. isolar o que não entra | ✅ | mecanismo já existe (8 testes + E2E) |
| 2. salvar payload | ✅ | com teto de 4 KB — há 44 KB e credencial de tracker |
| 3. extrair valores | ✅ | mesma técnica do `mascarar_sensiveis` |
| 4. estrutura de correlação | ✅ | o elo `tvdbId` já foi provado (3 sistemas) |

**O limite honesto que permanece:** requests que **não mencionam título** (`{"name":"RefreshSeries"}`
sem `seriesId`) não têm o que extrair. Para essas, resta **tempo + origem** — registrado como
limite, não como promessa.

### E24. AniDeck como app instalável: PWA vs Capacitor vs Tauri 2 — **estudado em 11/12/2026, sem decisão**

Pergunta do operador (11/12/2026): transformar o AniDeck (web app do `anime-tracker`,
React/Vite servida pela API no anime2) em app de celular — Capacitor, Tauri ou PWA?
Avaliação registrada para decidir depois, sem compromisso de implementação.

**Estado atual medido no repo:** o PWA já está meio-pronto — `site.webmanifest` versionado
com `display: standalone`, ícones 192/512 e `theme_color`; faltam service worker,
`start_url`/`scope`/`id`, ícone maskable e alinhar nome/cores à marca AniDeck. O empacotamento
do bundle continua sendo o da web app atual (a API segue sendo a fonte de dados na LAN).

**Achados da comparação:**

- **PWA:** falta só o código do service worker (cache de assets com hash; navegação/API sempre
  rede) — meio dia a um dia no lado web. O bloqueio real é **HTTPS**: instalar no celular exige
  contexto seguro; IP da LAN e `*.local` em HTTP não servem. Caminhos: certificado público num
  domínio próprio ou via Tailscale (zero instalação no aparelho), mkcert com a CA raiz instalada
  no celular (Android: Segurança → Instalar certificado; iOS: perfil + confiança manual), ou
  túnel público. Estimativa total com teste em aparelho: 1–2 dias, o TLS é a parte variável.
- **Capacitor:** embrulha o build web em WebView do sistema (Android WebView / WKWebView) com
  ponte JS↔nativa em Java/Kotlin/Swift e ecossistema grande de plugins. **Não embute Chromium**
  (isso é o Electron) — APK típico de 3–8 MB, dominado pelos assets. Uso interno via sideload:
  ~0,5–1 dia. iOS exige Mac + Xcode (conta Apple para distribuir; time pessoal gratuito renova
  a cada 7 dias).
- **Tauri 2 (Rust):** mesmo desenho de WebView do sistema, mas o lado nativo é Rust
  (`wry`), com sistema de permissões por capability e plugins em Rust. Gera desktop
  (Windows/macOS/Linux) e mobile (Android/iOS — iOS exige Mac). APK/AAB na mesma ordem de
  grandeza do Capacitor (~3–10 MB por arquitetura; quem manda no peso é o bundle web).
  Estimativa para este app: **1–2 dias** para desktop + Android interno (scaffold, apontar
  para o build Vite, liberar chamadas HTTP à API da LAN via plugin `http`/CSP — o ponto chato —
  NDK + keystore própria + teste em aparelho). Só compensa sobre o Capacitor se houver lógica
  rodando **no aparelho** em Rust; como cliente puro da API, a diferença prática é pequena.
- **Reescrita nativa em Rust** (Slint/egui/Iced/Dioxus): descartada nesta avaliação — é outro
  projeto (a UI inteira, incluindo o motor de foco da TV, teria de ser refeita; semanas).
- **TV:** nenhum dos três tem target oficial de TV. Android TV aceita APK comum na mão
  (sem Leanback/curadoria); tvOS, não. Para webOS/Tizen o caminho segue sendo a web app
  empacotada pelos CLIs das fabricantes — o modo TV atual no navegador da TV continua sendo
  o alvo certo.
- **Player:** roda igual nos três (é web: HLS/MSE + chrome em DOM). Limites são do aparelho
  (decode HEVC da WebView, background playback, fullscreen/PiP), não do framework.

**Onde vive:** `anime-tracker` (frontend `apps/web`, manifest em `public/brand/site.webmanifest`),
servido pela API no stack `anime2` (`/opt/stacks/anime2`).

**Decisão pendente:** o operador escolhe o destino (instalar no celular da casa via PWA com
HTTPS, APK interno via Capacitor, ou shell em Rust via Tauri) — e, se for PWA, qual caminho de
certificado. Nada implementado até lá.

## Feito (histórico recente — pode remover daqui quando perder valor)
- **E2E do flavor `ANIME=1` passou a subir por Testcontainers (04/12/2026)** — o `scripts/e2e-anime.sh`
  orquestrava o ciclo de vida na mão (`git clone` em `/tmp`, `setup.sh --yes` que subia o stack,
  `docker compose down` no trap) e um run que morria no meio deixava container e volume para trás.
  Agora há **um dono só**: `scripts/e2e-tc.mjs` copia o HEAD para `/tmp/e2e-<id>/stack`, roda o setup
  em duas fases (`--no-up` = configs; `--up-external` = imagens + pós-up, **sem** `compose up`), sobe
  com `DockerComposeEnvironment` nos mesmos compose files que o flavor grava no `.env`, espera
  `nginx` (HTTP pela rota `anime.localhost`), `hub` (curl dentro do container — ele não publica porta)
  e `anime-tracker` (`forHealthCheck`, o healthcheck declarado no compose) e derruba no `finally`,
  inclusive em falha e em SIGINT/SIGTERM. A bateria de checagens saiu do harness e virou
  `scripts/e2e-anime-checks.sh`: **os mesmos 32 asserts, as mesmas mensagens**, nenhum trecho de
  subir/derrubar (o `--up-external` do setup existe exatamente para isso). `scripts/e2e-anime.sh`
  ficou como atalho que delega; CI e `ci-local.sh` chamam o driver.
  **Medido:** duas execuções seguidas com a imagem publicada do tracker, **32/0 nas duas**, a segunda
  criando a série com `201` (banco vazio — `409` seria herança) e `anime-data` com 0 entradas antes
  do `up`; teardown em todas: **0 containers, 0 volumes, `/tmp/e2e-<id>` removido**. Falha injetada
  (`E2E_TC_STOP_AFTER_BOOT=anime-tracker` para o container depois do boot): **20 passaram, 12
  falharam**, com as checagens nomeadas (`container ... nao esta' running (estado: 'exited')`,
  `anime.localhost respondeu 502 (esperado 200)`, `POST /api/v1/series -> 502`) e o teardown completo
  mesmo assim.
  **Dois pitfalls que custaram:** (1) o Testcontainers casa a wait strategy pelo nome do container
  **depois** de tirar `<projeto>-`, então projeto e prefixo têm de ser o mesmo id (`e2e-<id>` e
  `e2e-<id>-`) — com prefixo diferente a strategy some com um `warn`; (2) `git clone` de um
  **worktree** clona o repo (branch default `main`), não o branch em teste, então o driver usa
  `git archive HEAD` — é o único caminho que testa o commit atual.

- **Resolver sempre no ar para o domínio da LAN, num peer do servidor OCI (08/11/2026)** — o resolver
  do stack mora na máquina da LAN: se ela está desligada, ou se a rota `192.168.1.0/24`/masquerade do
  peer que roteia a LAN não está de pé, o nome `plex.<domínio>` não resolve para um cliente da VPN.
  Agora o próprio servidor OCI entra na rede como peer (`oci-dns`) e hospeda um dnsmasq
  (`/opt/netbird`, profile `dns` do compose): ele responde **todo** nome do domínio com o IP do
  **túnel** do ingress (`100.90.8.83`), que é o endereço que qualquer peer alcança sem passar pela
  subnet da LAN, e o management entrega esse resolver a todos os peers (match domain = `LAN_DOMAIN`,
  grupo `All`). O `dns` do stack continua sendo o resolver da LAN, com `DNS_TARGET` = IP da LAN: os
  dois convivem, cada um servindo o público que o alcança.
  **Medido:** `dig @100.90.68.247 -p 5353 plex|sonarr|nome-inventado.<domínio>` → `100.90.8.83`
  (wildcard), `example.com` segue saindo pelo upstream; o forwarder do cliente no peer da LAN
  (`@100.90.8.83`) devolve os mesmos nomes e `netbird status` mostra `[100.90.68.247:5353] ...
  is Available`; `GET /web/index.html` com `Host: plex.<domínio>` e origem no IP do túnel → **200**;
  dashboard do management em **200** e o DNS do host do OCI intacto. `provision-dns.sh` é idempotente
  (rodado 2x: criou e depois só atualizou a entrada) e `docker compose restart dns-peer` manteve o
  mesmo IP e o resolver respondendo.
  **Três pitfalls, todos medidos:** (1) o cliente do NetBird ocupa a **53** no IP do túnel (é o
  forwarder dos nameservers do management) e instala DNAT `:53 -> :5053`; servir a zona ali é
  impossível sem briga, então o dnsmasq fica em **5353** — mesma armadilha que já tinha aparecido no
  host da LAN; (2) `network_mode: "service:dns-peer"` deixa o resolver órfão no netns antigo quando o
  peer reinicia sozinho (query passou a dar *connection refused* — reproduzido), então os dois rodam
  em `network_mode: host`, onde restart de um não mexe no namespace do outro; (3) o estado do cliente
  em 0.82 vive em `/var/lib/netbird`, não em `/etc/netbird` — sem volume ali cada recreate registra
  **peer novo** (três `oci-dns` na lista, IPs diferentes) e o nameserver aponta para um IP morto.
  **Pendente:** prova no celular (VPN ligada, abrir `http://plex.ravipc-cachy.local/web`).
- **Os peers da VPN passaram a entrar no ingress — o bloqueio era o ufw, não o DNS (08/11/2026)** — o
  `plex.<domínio>` resolvia até no celular, mas a porta 80 morria: o ufw liberava 80/32400 **só** para
  `192.168.1.0/24`, e nenhuma regra de 53 existia. A primeira ideia — `DNS_TARGET=100.90.8.83`, o IP do
  túnel — **não fecha**: o próprio cliente do NetBird escuta `:53` no IP dele (é o forwarder que entrega
  os nameservers do management) e um publish do docker ali não consegue bind; medido no `ss` (`netbird`,
  pid 839). E não precisa: o resolver do cliente já devolve o wildcard (`dig @100.90.8.83
  plex.<domínio>` → `192.168.1.12`) e o cliente anuncia `Networks: 192.168.1.0/24`, então o peer chega
  no dnsmasq pelo IP da LAN através do túnel. O dnsmasq continua publicado no IP da LAN.
  Correção: regras de firewall para a rede da VPN — `53/udp`, `53/tcp`, `80/tcp`, `32400/tcp` a partir
  de `100.90.0.0/16`. **Medido com a origem do túnel** (`-b 100.90.8.83` / `--interface 100.90.8.83`):
  `dig @100.90.8.83 plex|sonarr.<domínio>` → `192.168.1.12`; `dig @192.168.1.12 hub.<domínio>` com
  origem `100.90.8.83` → `192.168.1.12` (rc=0, é o caminho que passa pelo INPUT do ufw); `Host:
  plex.<domínio>/web/index.html` → **200** (a raiz é 401, como sempre), `sonarr` → **200**, Plex direto
  em `:32400/identity` → **200**; o mesmo teste pelo IP da LAN continua **200** e a LAN em si não mudou.
  Durable no repo: `setup.sh` §7b, opt-in por `VPN_CIDR` (vazio = não toca em firewall nenhum; sem
  `sudo -n` avisa e segue em vez de travar), `ufw` idempotente por natureza, var preservada no `.env`
  (o `.env` é reescrito a cada run) e documentada no `.env.example`; `VPN_CIDR=100.90.0.0/16` no `.env`
  do prod. **Pitfall:** IP do túnel não serve como `DNS_TARGET` — a porta 53 ali é do cliente da VPN.
  **Pendente:** prova no celular (VPN ligada, `http://plex.ravipc-cachy.local/web`).
  **Achado lateral:** o `.env` do prod tem `HUB=1` mas nenhum container de hub está no ar — `hub.<domínio>`
  responde **502** (rota existe, serviço não roda).
- **Os nomes de LAN passaram a resolver fora da máquina: `*.<domínio>` -> ingress (08/11/2026)** — o
  `.local` é mDNS: o avahi publica o nome do HOST e só ele, então `plex.ravipc-cachy.local` (que o
  `lan-domain-render.py` já punha em `server_name`) não resolvia em cliente nenhum — no celular, mesmo
  com o NetBird de pé, só restava digitar IP. Opt-in novo `DNS=1` (`docker-compose.dns.yml`): um dnsmasq
  que responde **todos** os nomes do domínio com o IP do ingress (`nginx:80`, que roteia por Host
  header), sem lista de rotas para sair de sincronia — wildcard de propósito. O NetBird recebe esse
  resolver como nameserver com match domain `LAN_DOMAIN` (grupo All), então qualquer peer alcança os
  nomes pelo túnel; `DNS=1` sem `LAN_DOMAIN` aborta, `LAN_DOMAIN=-` desliga os dois.
  **Medido:** `dig @192.168.1.12 plex.ravipc-cachy.local` → `192.168.1.12` (idem `sonarr` e um nome
  inventado qualquer, prova do wildcard) e `google.com` continua saindo pelo upstream; o resolver do
  próprio cliente NetBird (`@100.90.8.83`) devolve os mesmos nomes e `netbird status` mostra
  `Nameservers: 1/1 Available` — a config foi **entregue ao cliente**, não só gravada no servidor. No
  ingress, `plex.ravipc-cachy.local/web/index.html` = **200** e `sonarr.ravipc-cachy.local/` = **200**
  (a raiz do Plex é 401 e sempre foi; o `/web` é o caminho). `./setup.sh --no-up --yes` num clone com
  `DNS=1` grava `COMPOSE_FILE=...docker-compose.dns.yml...` e as três vars; com `DNS=0` o `COMPOSE_FILE`
  sai idêntico ao de antes (opt-in neutro).
  **Pitfall que custou duas rodadas:** o `/etc/dnsmasq.conf` da image liga `local-service`, e aí o
  dnsmasq só responde à subnet do container — a query do host/celular morria em timeout com
  `ignoring query from non-local network` no log. O `--conf-file=/dev/null` na linha de comando resolve.
  **Pendente:** prova no celular (VPN ligada, abrir `http://plex.ravipc-cachy.local/web`).
- **O import progressive virou relógio do hub: uma passada por tick, sem laço (08/11/2026)** — o
  command `progressive-import` dormia **280 s dentro de um worker** (o dispatcher tem quatro) só para
  voltar a olhar a queue a cada 60 s; o efeito útil era uma fração disso e o resto era container
  parado. Agora quem dá o ritmo é o hub: a atividade `progressive-import-tick` (intervalo de **1
  min**, tópico `import.tick`) publica, o subscriber `progressive-import` faz **uma** passada por
  entrega e volta. Sem `sleep`, sem contador de ciclos, sem teto de 280 s.
  O que a passada faz: lê a queue, agrupa por `downloadId` (pack = hash repetido em mais de uma
  linha) e importa os files 100% baixados. Três mudanças de contrato, todas necessárias porque cada
  tick é processo novo: (a) `series_id`/`title`/`tvdb_id` vêm **do pack**, não de uma global — numa
  passada global o `$SID` único importaria a série errada; (b) "já importado" continua saindo do
  Sonarr (`episodeFileId > 0`), nunca da memória do container — era a dívida real da migração, não o
  agendador; (c) a espera pelo `episodeFileId` virou **conjunta** (um GET da série a cada 2 s, teto
  `IMPORT_FILE_WAIT`), em vez de dez polls de 3 s por episódio.
  **Quem para e quem arma:** sem pack em voo o próprio command pausa a atividade
  (`POST /activities/progressive-import-tick/pause`) — um relógio que bate num tópico sem trabalho é
  uma entrega por minuto de graça. Quem retoma é o grab, por um webhook declarado
  (`progressive-import-arm`, `POST .../resume`), o mesmo desenho do vigia de torrent; como o
  `runs_count` é preservado, o `next_run_at` cai no passado e a primeira passada sai em ~1 s.
  **Falha de API não pausa:** queue ilegível sai **3** (o hub retenta) e a atividade fica ativa — o
  modo de falha que o desenho existe para evitar é o silêncio, não o barulho.
  **Boot:** o `setup.sh` (§8c) reconcilia por estado (atividade pausada + pack em voo na queue →
  `resume`), porque a pausa mora no banco do hub e sobrevive a restart; sem isso, um hub que subiu
  no meio de um pack ficaria sem relógio até o próximo grab.
  **Flavor:** o `events-render.py` ganhou duas regras que são a mesma consequência do `ANIME=1`
  estacionar o Sonarr — atividade cujo tópico ficou sem subscriber sai (relógio publicando para
  ninguém) e webhook apontando atividade ausente sai (seria 404 + retry em todo grab).
  **Medido:** `tests/progressive-import.test.sh` **46/46** (Sonarr/Transmission/hub falsos: pack,
  filtro de biblioteca, pause, erro de API, duas séries, deadline, forma do event, tick sem
  `EVENT_HUB_EVENT`, espera conjunta, filtro por série, episódio que nunca ganha file). Prova viva
  com hub descartável 1.12.0 + imagem do executor + **Sonarr real**: tick → `delivered` em **649 ms**
  (exit 0, "no pack in flight — pausing") → atividade `paused` com `next_run_at` nulo; **70 s de
  janela sem tick** → continuou 1 entrega; `resume` → nova passada `delivered` em **514 ms** →
  pausada de novo; **0 ERROR** no log do hub. Uma URL de Sonarr inválida de propósito deu exit 3 com
  a atividade **ativa** (o caminho de erro nunca pausa). A topologia **real do repo** provisiona
  igual (10 tópicos / 9 subscribers, tick `delivered` em 560 ms, pausada). `interval_seconds: 60` foi
  trocado por `interval_minutes: 1` por medição, não por gosto: um hub **1.4.0** recusa a atividade
  com `invalid_interval_minutes` e entra em crash-loop, e o mesmo arquivo com `interval_minutes`
  provisiona nele (atividade criada, `next_run_at` +60 s, boot limpo). E2E: **`scripts/e2e-rerun.sh`
  7 runs, 0 falhas**.
  **Pendente:** o prod (`/opt/stacks/plex`) tem `HUB=1` no `.env` mas **nenhum container de hub de
  pé** (pin em 1.3.1, anterior ao `--executor-scripts`): o efeito só aparece quando aquele stack for
  reimplantado, e lá o hub sobe junto com o `events.json` novo.
- **O path direto do Sonarr morreu de vez: toda ação é command do hub (07/11/2026)** — os quatro
  ramos `HUB=0` do `sonarr-customize.py` apontavam para scripts que já não existem no repo
  (`sonarr-license-br.sh`, `translator-notify.sh`, `sonarr-prioritize-episodes.sh`,
  `sonarr-progressive-import.sh`), então só imprimiam um skip; e o `e2e-functional.py` ainda testava
  aquele script e injetava um mock do AniList no `nginx.conf` (pulava sempre, e quando não pulava
  reescrevia a config do nginx). Agora: os ramos e as constantes saíram, os flags `PRIORIZA_EPS=0` e
  `IMPORT_PROGRESSIVO=0` avisam que **não desligam mais nada** (quem decide é a topologia em
  `scripts/events.json`), o RUN 3 não mexe mais no nginx (o flip DSNP é provado no RUN 4 pela
  delivery `license-br`), o `jellyfin-setup.py` perdeu o ramo direto e o template
  `scripts/jellyfin-refresh.sh` foi deletado (o port vive em `executor/scripts/`), e `STACK=jellyfin`
  **implica `HUB=1`** no `setup.sh` — sem hub o refresh da biblioteca simplesmente não existiria.
  **Medido** (`scripts/e2e-rerun.sh`, 07/11/2026): **7 runs, 0 falhas** (RUN 1 deploy do zero, RUN 2
  re-run, RUN 2b customize avulso, RUN 3 funcional, RUN 4 events, RUN 5 sablier, RUN 6 estado) — no
  RUN 4 as **8 deliveries** assentaram em `delivered` (incluindo `license-br` x2: a do payload de
  teste e a do **SeriesAdd real** do RUN 3, que nasce da webhook nativa do Sonarr), `scripts no
  container do Sonarr = 0` e a notification do hub segue `Webhook -> /ingest?origem=sonarr`. A
  implicação foi medida à parte: `STACK=jellyfin HUB=0 ./setup.sh --no-up` imprime a linha, renderiza
  o `events.json` com o hub no flavor e grava `HUB=1` no `.env`; `STACK=plex HUB=0` continua `HUB=0`
  e sem `events.json`. Custo: −317 linhas líquidas em 8 arquivos.
- **`ANIME=1` virou flavor: Sonarr e seerr estacionados + lane de e2e própria (07/11/2026)** — a
  flag só acrescentava o `anime-tracker` ao lado do Sonarr, então os dois fluxos disputavam os
  mesmos releases e o `events.json` declarava commands de um Sonarr que nada configurava (o setup
  nunca chegou a "== Pronto ==" com a flag). Agora `ANIME=1` estaciona `sonarr` e `seerr` por
  `profiles: ["series"]` **no próprio override** (base intocado; escape hatch
  `docker compose --profile series up -d`), o render sai com `--without sonarr` (some `license-br`,
  `prioritize-episodes`, `progressive-import`), o setup pula seções 9/10 e a leitura da
  `SONARR_API_KEY`, e `ANIME=1` sem `HUB=1` (ou com `SABLIER=1`) falha em vez de subir torto.
  **Medido** (`scripts/e2e-anime.sh`, nova lane, VPN ligada): **30 checagens, 0 falhas** — RUN 1
  deploy do zero até "Pronto", RUN 2 re-run idempotente (flags só do `.env`), RUN 3 estado
  (`anime.localhost` 200, `sonarr.localhost`/`seerr.localhost` 502, nenhum container dos dois,
  `--profile series` devolve o par, `events.json` sem commands do Sonarr) e RUN 4 fluxo real
  (release → `download.queued` → `transmission-add` exit 0 → torrent 100% → hook →
  `download.completed` → importer → arquivo com o sha da fixture em `/animes` → `media.imported`
  **daquele path** → delivery `delivered`). Custou: `autoDownload` default no `POST /series`
  dispara busca no indexer e **baixou um release real de 582 MB** no meio da rodada — o e2e cria a
  série com `autoDownload=false`. CI: job `e2e-anime` só roda com a variable `ANIME_IMAGE`
  (imagem publicada do tracker); sem ela fica skipped, porque o checkout do `anime-tracker` não tem
  remote para o runner buildar.
- **`jellyfin-setup.py`: o wizard espera o `/System/Info/Public` trazer o campo (07/11/2026)** — o
  probe era `GET /Startup/User != 200 ⇒ wizard completo`. A 1ª tentativa de fix olhou
  `StartupWizardCompleted` no `/System/Info/Public`, mas o boot FRIO tem uma janela em que esse
  endpoint responde **200 sem o campo** — medido em container recém-criado:
  `t+4s public=200 field=<ausente>, startup_user=503` e só em `t+8s` vem
  `StartupWizardCompleted:false` com `startup_user=200`. Nessa janela o fallback antigo lia o 503
  como "já completado" e o script gastava os 60 s de retry de login contra um admin inexistente:
  **`FAIL: login admin falhou — password diferente da configurada?`** num deploy correto (RUN 1 do
  `e2e-anime`; a 2ª tentativa do setup mascarava). Agora o campo presente decide, `/Startup/User`
  200 = pendente, 401/403 = feito, 5xx/ausente = boot (espera até 120 s) — e a decisão nunca é
  "completado" por ausência de resposta. **Medido**: mesmo boot frio, script antigo → "wizard já
  completado" + `FAIL` em 60 s; script novo → "wizard pendente" + `PASS: admin autenticado`.
- **o gate do gatilho do hub lê a ApiKey do `config.xml` a cada tentativa (07/11/2026)** — depois do
  customize o Sonarr aplica as notifications em runtime, e o gate (curl único, depois 6×5 s) falhou
  o RUN 1 do `e2e-rerun` **duas vezes seguidas** com `ERRO: o Sonarr nao tem a notification Webhook
  -> /ingest (estado: erro)` num deploy correto — e o retry sozinho não resolveu, porque a falha
  não era transitória: a `ApiKey` era lida **uma vez** (antes do customize) e o gate reusava essa
  variável; vazia/velha, a resposta é 401, cujo corpo JSON faz o parse cair no `except` e imprimir
  `erro`. Agora a key é relida do `config.xml` (fonte do servidor) dentro de cada volta e cada
  tentativa sem resposta útil loga **HTTP code + tamanho da key**, o que separa 401 (key) de
  5xx/reload (transporte). **Medido**: RUN 1 verde nas 3 rodadas seguintes (e2e-rerun 7/7 duas
  vezes, com as duas keys hoje idênticas — a prova do 401 aparece no log se voltar).
- **`set -o pipefail` + `grep -q` num pipe = falso negativo (07/11/2026)** — o `grep -q` sai no
  primeiro match, o produtor leva SIGPIPE e o pipeline volta != 0 mesmo achando o padrão. Dois casos
  reais no mesmo dia: o `e2e-anime` reprovou **"torrent nao chegou a 100% em 120s"** com o torrent a
  100% (hook, `download.completed` e import aconteceram na mesma rodada) e o `--profile series`
  reprovou um `compose config` que listava `sonarr`/`seerr`. Regra do repo: nada de
  `comando | grep -q` em script com pipefail — captura a saída e decide por `case`, ou usa
  here-string (`grep -qxF "$x" <<< "$saida"`).
- **o Sonarr voltou a publicar no hub: `/ingest` precisa de `?origem=sonarr` (07/11/2026)** — com a
  topologia declarando mais de um producer (`sonarr` + `translator`, e `transmission` no flavor com
  ANIME=1), o `/ingest` recusa POST ambíguo com **400 `table with varios producers: informe
  ?origem=<name>`**. O Sonarr valida uma notification mandando uma mensagem de teste, então o 400
  significava que a notification **nunca existia** (`notification do hub: missing`): sem `SeriesAdd`,
  sem `license-br`, e o e2e morria com **8 falhas** — o mesmo 8 já no commit anterior, antes da
  migração do `outputs`, ou seja, não era regressão da migração. O `?origem=` entrou na URL da
  notification (e no `dispara` do próprio e2e, que agora mede a rota que o Sonarr usa). **Medido**
  contra a imagem publicada 1.12.0 com a topologia jellyfin: sem origem → 400 `varios producers`;
  `?origem=sonarr` → `{"topics":["media.added"]}`; `?origem=plex` → 400 `producer unknown`. E2E
  completo depois do fix: **7/7 (RUN1, RUN2, RUN2b, RUN3, RUN4, RUN5, RUN6)**.
- **o relógio do vigia de torrent passou a ser do hub (07/11/2026)** — o vigia que sonda peers e troca
  torrent morria de inanição de contexto: ele tinha o próprio `setInterval` na api, batendo a cada 60 s
  mesmo com a fila parada, e cada batida virava um container descartável (`run command=torrent-health`,
  466–469 ms medidos no log do hub) para responder que um torrent parado continuava parado. Agora o
  relógio é uma linha no `events.json`: a atividade `torrent-watchdog-tick` publica
  `torrent.watchdog.tick` a cada 60 s, o subscriber `anime-tracker-watchdog` entrega na api, e é a
  própria api que **pausa** a atividade quando não há linha sondável em voo e a **retoma** no grab e no
  retry. O boot reconcilia o estado a partir do banco, porque pausa manual sobrevive a restart do hub e
  nada mais a desfaria.
  **Medido no sandbox** (imagem da api reconstruída, hub reiniciado com a topologia nova): a atividade
  nasceu `active` com intervalo de 60 s; o boot com uma linha em voo registrou
  `watchdog clock reconciled: 1 row(s) in flight, activity awake`; as duas primeiras entregas saíram
  `delivered` na primeira tentativa; a sonda da linha devida rodou em 469 ms e gravou `healthy`; com a
  linha cancelada o tick seguinte pausou a atividade (`next_run_at` nulo e nenhuma entrega depois); e um
  grab novo a retomou **no mesmo segundo**, sem esperar tick. Gate da api: `PASS`, 892 testes.
  **Pendente**: o prod (`/opt/stacks/plex`) só vê isso no próximo redeploy — o `events.json` é
  declarativo, mas a atividade só existe depois que o hub de lá reiniciar com o arquivo novo.
- **o `outputs` declarativo chegou ao stack: o sampler de progresso parou de fazer POST (07/11/2026)**
  — o event-hub ganhou `outputs`, uma lista de destinos por command (`event` durável e/ou `stream` ao
  vivo, ver `docs/OUTPUTS.md` do hub), e o único command do stack que publicava por conta própria
  (`anime-download-progress`, que fazia `POST /events/download.progress` **e** devolvia o mesmo JSON no
  stdout) passou a só devolver o retrato no stdout: o subscriber declara os dois destinos em
  `download.progress` e o hub publica nos dois planos. O caminho HTTP de escrita sai do script — onde
  escrever vira contrato no `events.json`, não código repetido em cada command.
  **Por que só ele**: `progressive-import` também publica `media.imported`, mas publica **durante** a
  execução (a cada pack que termina, num loop de até 280 s); o output declarativo é do stdout no fim do
  command, então migrar aquele script trocaria "importa e avisa já" por "avisa tudo no fim", o oposto do
  que o progressive import existe para fazer. Ele fica como está.
  **Medido no sandbox** (hub reconstruído do HEAD, topologia migrada, executor com os scripts do repo):
  `cargo test` do hub **114/114**; no boot o reconcile gravou a coluna `outputs` do subscriber; torrent
  de fixture em andamento + SSE aberto em `download.progress` → tick → `delivered` em 540 ms → o event
  nasceu com `headers.origin=command` e chave `cmd:4:9128:download.progress:0`, e a mesma mensagem
  chegou a 3 conexões SSE; `POST /deliveries/8489/retry` republicou com `duplicado=true` e a contagem
  por chave continuou **1**; sem torrent em andamento o stdout sai vazio e nada é publicado.
  **Pendente**: o prod (`/opt/stacks/plex`) está em `HUB_VERSION=1.3.1`, que ignora `outputs` — o
  redeploy de lá tem que subir a versão do hub junto com o `events.json` novo, senão o retrato de
  progresso some em silêncio (o script não posta mais e a 1.3.1 não sabe ler o campo).
- **o pack inteiro baixou quando o evento pedia um episódio (05/11/2026)** — `download.queued`
  com `narrow_to_episodes: true` e `episodes: [1]` adicionou o pack do Bloom Into You **pausado**,
  esperou 40 s por uma lista de arquivos que não podia chegar e então iniciou o torrent com os 15
  arquivos queridos, saindo **0**: 46,87 % do pack já no disco quando o usuário cancelou. O
  matcher não tinha culpa (sobre os nomes reais ele devolve o índice do `S01E01` e nenhum dos
  extras); as causas foram duas, somadas ao fallback: o `X-Transmission-Session-Id` era atribuído
  dentro do `rpc`, que roda em subshell de command substitution, então **toda** chamada refazia o
  handshake 409 (18 linhas no `attempts.output`, nenhuma `selected:`); e torrent parado não
  anuncia, então um magnet adicionado pausado nunca recebe os metadados de que a seleção depende
  (medido em cliente descartável: parado 36 s = 0 peers/0 files; o mesmo torrent iniciado =
  metadados em 6 s).
  **Corrigido** (`5e63447`): sessão em file (um handshake por run), o torrent é iniciado **só** para
  receber a lista e o `torrent-set` cai no poll seguinte (~1 s), e uma seleção que não pode ser
  aplicada deixa o torrent **pausado** e sai **3** para o hub retentar — o caminho `already-added`
  reaplica a seleção (retry não pula o narrowing) e um `EXIT` trap para o torrent de um run
  interrompido. `narrow_to_episodes=false` e a união do segundo episódio seguem iguais;
  `NARROW_DRY_RUN=1` dá um modo read-only para diagnóstico ao vivo.
  **Medido**: `tests/transmission-add.test.sh` novo (37 checks, curl/RPC falsos) **37/37**, e os
  mesmos testes contra o script anterior **falham 14 dos 37**; `episode-files.test.sh` 13/13 com os
  nomes reais do pack; prova ao vivo num Transmission descartável (add → `selected: 1 of 3`,
  segundo episódio → `[0,1]`, pack sem episódio → pausado + exit 3, magnet sem metadados → pausado
  + exit 3) e dry-run no torrent do sandbox com o estado do cliente **idêntico** antes/depois
  (15 wanted, parado, 46,87 %).
  **Furo que sobra**: o pack em que nenhum arquivo nomeia o episódio retenta para sempre (o
  subscriber `transmission-add` não declara `max_attempts`) — é o comportamento pedido, mas vira
  ruído se aparecer release com nome fora do padrão. Evidência completa em
  `executor/TASK-PACK-NARROW-ROBUST.md`; `transmission-select-files` tem o mesmo handshake a cada
  chamada (só log/round-trip, não espera metadados) e ficou fora deste fix.
- **o gatilho do hub sumiu em silêncio (11/10/2026)** — o e2e vivo ficou **sem nenhuma
  notification no Sonarr**: sem a Webhook → `http://hub:8095/ingest` o `SeriesAdd` nunca é
  publicado, o tópico `media.added` não dispara e o command `license-br` não roda (a série fica
  no profile que veio do add — Tokyo Revengers em `CR default` em vez de `DSNP`). O único caminho
  no repo que remove essa webhook é a limpeza da seção 8b do `sonarr-customize.py`, que rodava
  **incondicionalmente** e resolvia `HUB_ON` só pelo ambiente: rodar o customize fora do
  `setup.sh` — inclusive o fallback que o próprio setup imprime ("rode manualmente: python3
  scripts/sonarr-customize.py") — apagava o gatilho e não recriava. Não dá pra datar a remoção
  (os logs do Sonarr rotacionam a cada ~2h; o mais antigo disponível era 07/out e não há
  `DELETE /notification` no intervalo). Segundo bloqueio na mesma cadeia: a imagem
  `hub-executor:local` **não existia mais** no host (o hub só avisava no boot), então mesmo com o
  evento chegando a entrega por command viraria `permanent_failure`.
  **Corrigido** (`a8e7363`): as flags de opt-in do `sonarr-customize.py` resolvem ambiente → `.env`
  do stack (como o setup já fazia) e a limpeza de `/ingest` virou HUB=0-only; o `setup.sh` ganhou a
  seção 10b, que **confere por estado (API)** que a Webhook → `/ingest` existe com `HUB=1` e falha
  alto se faltar; o `e2e-estado.sh` (RUN 6) checa a imagem do executor; o `e2e-rerun.sh` roda o
  RUN 2 sem as flags de opt-in no ambiente (elas vêm só do `.env` — o cenário real de quem já
  provisionou) e o RUN 2b roda o customize à mão sem flags (o fallback documentado), com o estado
  conferido pelo RUN 4. `637d0f9` fecha a mesma família de armadilha: o customize à mão também
  resolve `SONARR_BASE` do `.env` — medido antes disso, o fallback mandava o `GET /system/status`
  para o nginx do **prod** (32560) em vez do stack onde o script estava.
  **Medido no e2e vivo**: antes = `notifications: 0` + imagem do executor ausente; `setup.sh --yes`
  (exit 0) = notification `Hub: all events` (Webhook → `/ingest`) + imagem presente + linha
  "hub: gatilho confirmado"; e o ciclo real, disparado pelo próprio Sonarr (add de "Bleach" via
  API, unmonitored): delivery `media.added`/`license-br` **delivered** e a série saindo de
  `CR default` (7) para **`DSNP` (8)** com `seasonFolder=false` — o JustWatch BR devolve
  `Crunchyroll, Crunchyroll Amazon Channel, Disney Plus` e a prioridade é Disney primeiro.
  **Prova pareada do mecanismo** (mesmo comando, código antes vs depois, no e2e vivo): com o código
  anterior rodando o customize sem `HUB` no ambiente → `notification legada 'Hub: all events':
  removida`, `n=0`; com o fix → `notification Hub: all events (Webhook): criada`, `n=1`.
  **Harness**: `e2e-rerun.sh` **7/7** (RUN 1, 2, 2b, 3, 4, 5, 6 — exit 0), com o RUN 2 vindo só do
  `.env` e o RUN 4 confirmando `Webhook → /ingest` + entregas por command em `delivered`.
  Série de prova removida depois (só Tokyo Revengers ficou na biblioteca do e2e).
- **conf do nginx presa ao inode (19/09/2026)** — ao renomear a rota do seerr, `seerr.*` caía no
  servidor default (abria o **Jellyfin**) e `jellyseerr.*` dava **502**, com a conf **certa no
  disco**. O compose monta a conf como arquivo único, e bind-mount de arquivo fica preso ao
  inode: o container lia **4345 bytes** enquanto o host tinha **9055** (inode do host `106620`,
  do container `107133`). Nem `restart` resolve — o mount é do container, não do processo; só
  recriar. Não aparece em log nenhum. O setup agora compara o sha256 do arquivo no host com o
  que o container lê em `/etc/nginx/nginx.conf` e recria quando difere — o que também conserta um
  container que subiu com conf velha. (A tentativa anterior, um `nginx -s reload`, era inútil por
  dois motivos: não resolve inode preso, e o binário da imagem WASM mora em `/opt/nginx-wasm/nginx`,
  fora do `PATH`.)
- **auditoria da cobertura do E2E (19/09/2026)** — os quatro scripts existiam, mas o harness
  validava o que o setup DIZIA (grep por FALHOU/ERRO no log), nao o que o sistema E'. Passavam
  limpos: jellyseerr em 502, hub em crash-loop, nome de LAN caindo no servidor default (abria o
  Jellyfin) e entregas por command em permanent_failure — nenhum produz essas strings.
  O harness tambem rodava o flavor plex (default) SEM HUB/SABLIER/PTBR: hub, escala para zero e
  tradutor ficavam fora; e usava as mesmas portas de um e2e vivo, o que dava falso negativo
  (chave de um, Sonarr do outro) e falso POSITIVO (RUN 5/6 passavam sem o clone subir).
  Agora: roda a config de casa (jellyfin + HUB=1 + SABLIER=1 + PTBR_SUBS=1), escolhe porta
  livre, e tem RUN 4 (events), RUN 5 (sablier) e RUN 6 (estado — rotas de LAN, conf gerado,
  netns com egress diferente do host, hub sem falha permanente, stack vivo intacto).
  Placar com o clone do zero: 6/6.

  Bugs de produto que a auditoria expos (todos "so' o ambiente onde foi feito"):
  (1) `SONARR_API_KEY` nunca ia pro `.env` — o `.env` sai antes do `up` e a chave so' existe
  depois que o Sonarr cria o `config.xml`; o hub repassava vazio e TODA entrega por command
  falhava com "SONARR_API_KEY nao definido", com o evento ja' consumido;
  (2) `JELLYFIN_API_KEY` idem: o wizard cria a key 'sonarr-refresh' e o comentario dizia que o
  operador a usa como `JELLYFIN_API_KEY`, mas ninguem publicava;
  (3) `JELLYFIN_URL` do wizard (endereco do nginx no HOST) vazava pra recriacao do hub, entao o
  executor tentava o proprio localhost e o jellyfin-refresh morria com HTTP 000;
  (4) `sonarr-customize` com HUB=1 usa `COMPOSE_FILE` (o `COMPOSE_F` nao e' exportado) — a
  recriacao caia no compose default, sem o service hub, e falhava em silencio.
  Nos scripts: `e2e-events.sh` terminava com `exit 0` fixo (o harness nunca via falha), lia
  `a["tipo"]` (o campo e' `kind`), e nomes/porta/caminho do config eram chumbados no stack de
  casa. Entregas sao historicas: os dois passaram a aceitar linha de base, senao uma falha
  antiga derrubaria a rodada pra sempre.

- **build limpo do e2e com LAN_DOMAIN (19/09/2026)** — clone novo do repo + setup do zero
  (jellyfin, hub, sablier, tradutor, netns) fechou verde. Nove containers de pe; rotas pelo nome
  de LAN respondendo certo (sonarr 401, jellyseerr 307 -> /login, jellyfin 302 -> web/,
  transmission 501) — antes o nome de LAN caia no servidor default e abria o Jellyfin; hub
  `/health` ok e `/deliveries` vazio (sem falha permanente); Sonarr sem erro (so' o aviso de
  update); transmission na netns com egress 104.28.193.73 (WARP). Prod intocado.
  Fixes que o build limpo expos (todos "ajuste so' no ambiente onde foi feito"):
  (1) LAN_DOMAIN so' existia por patch manual no prod — agora e' render + .env;
  (2) cada opt-in montava o proprio conf no mesmo target e o ultimo -f vencia (o 502 do
  jellyseerr) — agora ha' um artefato unico montado por um override que fica sempre por ultimo;
  (3) `events.json` nao era copiado e o Docker criava um diretorio no lugar — hub em crash-loop;
  (4) SONARR_BASE tinha default fixo na porta do PROD e a espera batia no nginx de producao
  (401, ApiKey diferente) ate' abortar em 6min; (5) NAME_PREFIX vazio tentava os nomes do prod
  (conflito de container); (6) HUB_EXECUTOR_NETWORK default `media_net` cru, que nunca existe
  quando o projeto tem nome (entregas em permanent_failure).

- **transmission dentro da netns da vpn (adotado, 19/09/2026)** — o modelo de proxy (SOCKS5) so'

  **Medicao de download real (19/09/2026):** ISO oficial do Debian 13.7.0 (netinst, 792,7 MB),
  entregue ao daemon por caminho (o fetch por URL falhou, ver P2). Resultado: 100% baixado,
  pico de **18,9 MB/s**, **595 conexoes de peer**, egress de dentro do container =
  **104.28.193.73** (WARP). Upload ficou em **0** durante todo o teste apesar dos 595 peers —
  bate com o previsto: sem port forwarding, o WARP so' conecta para fora, entao upload depende
  de conexao iniciada por nos. Teste removido depois (torrent + dados + metadados).
  carrega TCP: o DHT (UDP) saia fora do tunel. Agora o transmission roda em
  `network_mode: service:vpn`, entao sai tudo pelo tunel — tracker, peer e DHT. Aplicado pelo
  setup sempre que ha' VPN (`docker-compose.vpn-netns.yml`); sem VPN ele mantem rede propria.
  Efeitos tratados: o transmission perde hostname proprio (nginx, cliente do Sonarr e executor do
  hub passam a falar com `vpn:9091`), o proxy do gluetun sai do settings.json (proxy duplo) e o
  nginx usa um conf renderizado (passo 5c). Medido no e2e: egress de dentro do container =
  104.28.193.73 (WARP), socket UDP do DHT (48931) dentro da netns, `proxy_url` vazio, nginx ->
  HTTP 301 e Sonarr -> `vpn:9091` HTTP 409 (handshake do RPC). Fail-closed: caiu o tunel, o
  transmission fica sem rede. Rever feito: aqui a alternativa que antes estava "nao recomendada".


- **17/09/2026** · **item 4c fechado — config do e2e fora do NTFS, e o item 10 junto com ele.**
  O gatilho ja' tinha caido hoje (o `DELETE` destrutivo do `SeriesDelete`); faltava a
  vulnerabilidade: SQLite em `ntfs3`.

  O compose agora aceita origem por env (`${JELLYFIN_CONFIG:-./jellyfin/config}`), com os
  volumes declarados no topo — **sem a env o resultado e' o bind de hoje, byte a byte**, entao o
  prod nao muda. O e2e aponta as 3 para `jellyfin_config`/`sonarr_config`/`jellyseerr_config`, e
  o compose resolve para `e2e_<nome>` (prefixo de projeto de graca, como no `NAME_PREFIX` do
  item 9). Migracao por **copia** (os diretorios antigos ficam de backup) + `chown 1000:1000`.

  **Provado**: `stat -f` dentro dos 3 volumes = **btrfs** (era `ntfs3`); `jellyfin.db` (1,63 MB,
  o reparado) esta no volume; Jellyfin com os 2 usuarios, 2 series e `refresh 204`; Sonarr
  `200`; E2E passou.

  **A migracao expos a camada de novo**: o `cp` deu `Input/output error` em 2 arquivos do NTFS
  (o backup do banco corrompido e o `sonarr.txt`) — era exatamente isso que fazia o log do
  Sonarr parecer vazio na investigacao do 3b. Nada essencial ficou de fora.

  **Item 10 corrigido e fechado junto**: a premissa era conservadora. Sao ~182 MB (Jellyfin
  105M + Sonarr 71M + Jellyseerr 4,3M) num root com 5,7 GB livres — ~3%, cabe folgado. O
  `docker builder prune -af` continua recomendado pelo ENOSPC (root a 98%), mas **nao** era
  pre-requisito para mover os configs.
  **Pendencia menor**: os diretorios antigos (`jellyfin/config`, `sonarr/config`,
  `jellyseerr/config`) seguem no NTFS como backup — da' para apagar depois de alguns dias de uso.
- **17/09/2026** · **item 3b fechado — o culpado era duplo.** A pasta de 9,7 GB do Kijin
  sumiu as 18:18 e o log do proprio Jellyfin entrega a assinatura: `Deleting item path,
  Type: "Series", Name: "鬼人幻燈抄", Path: "/animes/Sword of the Demon Hunter..."` as
  18:18:21, seguido as 18:28 de um `ExecuteDelete` estourando no meio — que e' o que
  corrompeu o SQLite do item 4c.

  1. **O `jellyfin-refresh` mirava a serie errada** (bug do #4b: `AnyProviderIdEquals`
     devolve a biblioteca inteira quando o filtro nao casa, e o script pegava `.Items[0]`).
  2. **`DELETE /Items/{id}?deleteFromFileSystem=false` apaga os ARQUIVOS** — a API do
     Jellyfin **ignora** esse parametro. Provado com serie de teste no e2e: DELETE com o
     flag em false, resposta 204, e o `.mkv` **e a pasta** sumiram junto.

  Os dois juntos: o evento sintetico (tvdb 12345) mirou o Kijin e a chamada apagou os
  arquivos. **Fix** (commit `6865305`): o handler de `SeriesDelete` nao chama mais a API,
  so' registra `found=<id> acao=nenhuma` — o event do Sonarr nao carrega `deleteFiles`,
  entao apagar dali e' aposta. Serie "missing" no Jellyfin e' reversivel; arquivo apagado
  nao e'. `EpisodeFileDelete` mantem a limpeza (match por path exato, arquivo ja removido
  pelo Sonarr), agora sem o parametro decorativo.

- **17/09/2026** · **regressao minha, achada ao investigar o 3b.** O rename PT->EN de hoje
  (`84a34c9`) mapeou `CAMINHO` -> `PATH`. Em bash `PATH` e' variavel especial: a linha
  `PATH=$(... jq -r '.path')` do `jellyfin-refresh.sh` sobrescrevia o PATH do processo e
  **todo comando externo** passava a falhar (curl, jq, tr, cut, sed, date). Sem `set -e`, o
  script logava o erro, seguia e saia 0 — **o hub marcava `delivered` e o painel mentia**:
  os commands do executor estavam no-op desde as 20:03.
  **Fix** (commit `524bbc4`): a variavel virou `MEDIA_PATH`; `log()` usa builtin do bash
  (`printf '%(%F %T)T'`) em vez de `date`; `tail`/`sed` viraram expansao de parametro; e os
  4 scripts fixam o PATH do Debian no topo, por defesa contra um PATH reduzido do hub.
  Varredura da mesma classe (PATH/HOME/IFS/USER/... nos dois repos): **zero**.
  **Provado**: `SeriesDelete` sintetico loga com timestamp real, consulta o Jellyfin de
  verdade (antes `HTTP 000`) e nao apaga nada; e uma entrega real saiu
  `event=Download series="Test Hub" refresh_http=204 exit=0`.
- **17/09/2026** · **item 7 fechado**: o `.mkv` traduzido nascia `root:root` porque o
  tradutor rodava como root — os servicos do *arr (uid 1000) nao conseguem substituir nem
  apagar arquivo de outro dono. Corrigido: a imagem roda como `${PUID}:${PGID}`, o modelo
  Argos saiu do `/root` pra `/opt/argos` (o script acha via `Path.home()`) e o smoke test do
  build roda depois do `USER`, provando a leitura como nao-root. Provado com fixture: faixa
  PT-BR injetada e arquivo saindo `ravi:ravi`; os 5 arquivos da biblioteca do e2e estao
  todos `ravi:ravi`. Os 2 orfaos em `/downloads` ja nao existiam mais.
  **No prod nada acontecia** (286/286 `ravi`) so porque o tradutor ainda nao foi pra la —
  era bug esperando o proximo deploy.
  **Achado colateral**: a copia do script no NTFS do e2e chegou com modo **0711**, e
  `chmod +x` sobre 0711 deixa o arquivo **executavel mas ilegivel** pro uid nao-root →
  `Permission denied` (RC=126). O Dockerfile agora faz `chmod 0755` explicito.
- **17/09/2026** · **item 9 fechado**: o isolamento `e2e-*` agora vem do repo, nao de
  edicao manual no clone. `container_name: ${NAME_PREFIX:-}nome` em todos os servicos,
  `BUS_CONTAINER`/`SABLIER_CONTAINER` unificados, portas que colidem viraram env
  (`NGINX_HTTP_PORT`/`NGINX_ALT_PORT`/`PLEX_PORT`/`JELLYFIN_PORT`), `setup.sh` escreve as
  5 no `.env` e o `e2e-rerun.sh` so exporta os valores do e2e. Sem env a config e
  **identica ao prod** (nomes plain, 80/32560/32400); no e2e os 9 containers ficaram
  `e2e-*` e o E2E passou.
  **Pegadinha registrada**: `container_name: ${VAR:-nome}` nao funciona — o compose
  descarta o default e todos resolvem para o prefixo ("container name X is already in
  use"). A forma certa e `${NAME_PREFIX:-}nome`. Pegou-se isso com `docker compose config`
  antes de qualquer up — vale como passo obrigatorio em mudanca de compose.
- **17/09/2026 — `f02dca7`** · **item 5 fechado**: os 4 scripts legados em PT
  (`sonarr-import-progressivo.sh`, `sonarr-prioriza-eps.sh`, `sonarr-licenca-br.sh`,
  `ptbr-subs-notify.sh`) sairam do repo — zero referencias vivas, e as versoes em ingles vivem em
  `executor/scripts/`. `scripts/` foi de 9 para 5 arquivos; nao sobrou codigo em PT no repo.
- **17/09/2026 — `f02dca7`** · **item 4c investigado**: causa encontrada e **nao** era a hipotese do
  item ("serie ausente"). O 500 nao reproduz (3 tentativas seguidas deram 204); o log do Jellyfin
  mostra `SQLite Error 11: 'database disk image is malformed'` + `StudiosValidator: Error refreshing`.
  O **banco do Jellyfin esta corrompido** porque o e2e vive em **NTFS** (`ntfs3`) — SQLite em NTFS e
  inseguro. O prod esta em **btrfs**, sem esse risco. Fix proposto: diretorios de *config* dos servicos
  em **volume nomeado** do Docker (root do docker = btrfs), deixando so a midia no NTFS.
  No script: o `jf_call` agora loga o **corpo** da resposta fora do 2xx (foi esse corpo no log do
  container que revelou a causa; antes so aparecia `refresh_http=500 (error)`).
- **17/09/2026** · healthcheck do `docker-compose.hub.yml` batia em `/saude` — rota que **nao
  existe** (a real e `/health`). O container passava horas como `unhealthy` mesmo respondendo 200.
  Sem impacto no boot hoje (nada usa `depends_on: hub: service_healthy`), mas e armadilha latente
  e sinal falso. Corrigido; agora fica `healthy` em ~10s.
  **Licao pra auditoria**: o scanner nao pega PT sem acento fora do vocabulario (`saude`), e
  rota em healthcheck de YAML nao parece `.route()` — vale conferir a rota real, nao so o nome.
- **17/09/2026** · **P1 #4 e #4b fechados.**
  **#4 (upgrade descarta traducao)** — veredito: o *custom format* que prefere MultiSub **ja
  existia** (`MultiSub` +25 e `Erai-raws` +200 nas 4 profiles, conferido na API do Sonarr), entao
  o upgrade para um MultiSub que chega depois e **intencional** (o tradutor e o fallback para
  quando nao existe release com PT-BR). O bug real era outro: o `profiles.json` ainda listava os
  profiles pelos nomes ANTIGOS (`CR padrão`, `Genérico`) enquanto o Sonarr e o `TARGETS` usavam
  `CR default`/`Generic` — o passe de reparo de scores pulava os dois em silencio e uma
  instalacao nova nasceria com nomes divergentes. Nomes alinhados.
  **#4b (`jellyfin-refresh` queimava 5 tentativas)** — a causa era grave: no `SeriesDelete` o
  script pedia `AnyProviderIdEquals=tvdb:<id>` e usava `.Items[0]` **sem conferir**. O Jellyfin,
  quando o filtro nao casa, devolve a **biblioteca inteira**: com o tvdb sintetico 12345 do
  harness ele mirou a **primeira serie da biblioteca** (o Kijin) e tentou apaga-la (`http=500`,
  5 tentativas, `permanent_failure`). Agora pede `Fields=ProviderIds` e **valida o id no
  cliente**: sem match real = `nao_found_no_jellyfin` + exit 0. Prova com o command real da
  imagem e o evento sintetico: `tvdb=442540 -> id do Kijin` (2o item, o caso que discrimina),
  `tvdb=475980 -> id do Mebius`, `tvdb=12345 -> vazio -> no-op`. Fecha uma classe de risco de
  apagar a serie errada no Jellyfin.
- **17/09/2026** · `sonarr-customize.py`: a mensagem do `progressive-import` citava
  `media.imported` (topico antigo) em vez de `episode.grabbed`.
- **17/09/2026 — `5ce9087`** · **P1 #3 fechado**: o `progressive-import` publica um Download por ep
  que importa (`POST /events/media.imported`), porque o `ManualImport` do Sonarr nao emite webhook —
  antes o ep entrava na biblioteca e nunca era traduzido. Espera o file aparecer (o import e async)
  e publica o path real lido de `/api/v3/episodefile`. Sem laco: o `progressive-import` saiu de
  `media.imported` no P0. Provado com o codigo real extraido do script, em dois passos:
  `publica_importados` achou o path de um ep e publicou (hub 202, entrega `delivered` no translator);
  e o caminho completo com fixture sintetica de 2s so com `eng` — publish → hub 202 →
  `id=55 delivered` → `TRADUZINDO` → `OK (1s)` → `STATUS publicado`, com o arquivo passando de
  `1,eng` para `1,eng` + `2,por,PT-BR` e a legenda correta. Fixture removida depois.
- **17/09/2026 — `05f9137` + `f169ab1`** · **P0 fechado**: o `setup.sh` constroi a imagem
  `hub-executor:local` a partir de `executor/` e **confere** que existe antes de subir o stack
  (rc=1 se o build falhar); o hub avisa ALTO no boot quando falta, em vez de so descobrir na
  entrega. Os 4 comandos voltaram: `jellyfin-refresh` (8 entregas `delivered`, `refresh_http=204`),
  `license-br`, `prioritize-episodes` e `progressive-import`. Antes: 20 entregas em
  `permanent_failure` com `docker create: 404 No such image`.
- **17/09/2026 — `f169ab1`** · os nomes das variaveis que o hub injeta no executor estavam
  **corrompidos pela propria conversao PT→EN**: `EVENT_HUB_AndVENTO` (o glue transformou `EVENTO`
  em `AndVENTO`) e `EVENT_HUB_TENTATIVA`. Contrato restaurado para `EVENT_HUB_EVENT` /
  `_EVENT_ID` / `_ATTEMPT`; sem isso todo comando morria com "sem EVENT_HUB_EVENT — nada a fazer".
- **17/09/2026 — `05f9137`** · `episode.priority` virou `episode.grabbed` com os dois consumidores
  do Grab (`prioritize-episodes` + `progressive-import`) — era o que impedia o "EP por EP" de pack.
- **17/09/2026 — `05f9137`** · regressao do rename de profiles corrigida (`license-br.sh`,
  `e2e-functional.py`, `jellyseerr-setup.py` procuravam `CR padrão`/`Genérico`); `license-br`
  passou a tratar serie ausente no Sonarr (404) como no-op com log claro.
- **17/09/2026 — `1e5a5af`** · `translate-episode.sh` aborta (rc=2 "pulado") se o Sonarr substituir
  o arquivo durante a tradução; trap de EXIT limpa o `.translate.tmp.mkv` (vazamento de 965 MB que
  já existia). Verificado com regressão determinística.
- **17/09/2026 — `157b48b`** · chaves do assinante no `events.json` em inglês (`kind`/`max_attempts`):
  o hub ignorava `tipo` e, na reconciliação, gravava a **url como nula** → entregas em falha
  permanente e o tradutor nunca chamado.
- **17/09/2026 — `05104b3`** · tópicos em inglês (`media.imported`, `episode.grabbed`,
  `series.removed`, `file.removed`, `file.renamed`, `subtitle.status`, `unclassified`), banco do hub
  recriado pela reconciliação, quality profiles renomeados (`CR default`, `Generic`).
- **17/09/2026** · fluxo ponta a ponta validado **automático**: Sonarr pega o release → importa →
  evento → hub → tradutor → faixa `por`/PT-BR em 29s (pico de 128 MiB de RAM).
- **17/09/2026 — `1c82927`** · Sablier validado no e2e (escala para zero do jellyseerr).
- **16/09/2026 — `037c2f2`** · QA do tradutor só avalia diálogo, limpa tags HTML e traduz por frase;
  E12 do Mushoku passou a injetar PT-BR.

### E14. Reprocessamento em lote das entregas falhas — **ENTREGUE (commit `34f8544`)**

#### O diagnóstico: o trace sugeriu mais do que havia

O trace do E13 mostrou **todos** os eventos de `Grab`/`SeriesAdd` em `permanent_failure` e eu
registrei como *"três features do stack paradas"*. **A investigação mostrou que não era bug ativo:**

| evidência | resultado |
|---|---|
| disparo controlado **agora** (`eventType: SeriesAdd`) | os 4 subscribers de `command` **entregam** |
| retry manual do delivery `#47` (falha histórica) | passou para **`delivered`** com a chave de hoje |
| janela das falhas | `#1` (19/09 17:30:10) até `#49` (17:56:31) — **~26 min** de setup |
| a partir de `#50` (18:22) | **todas** entregam, sem exceção |

**A causa:** as chaves (`SONARR_API_KEY`, `JELLYFIN_API_KEY`) faltavam no `.env` do host durante a
janela de setup. Hoje estão lá, e o hub as repassa via `--executor-env`. O `permanent_failure`
ficou **gravado no histórico** — que é o que faz o trace parecer quebrado hoje.

#### O problema real que a investigação expôs

**`permanent_failure` não tinha caminho de reprocessamento em lote.** O retry por id funciona
(`POST /deliveries/{id}/retry`), mas **36 chamadas manuais não são caminho operacional** — e falhas
históricas **já resolvidas** continuavam listadas, poluindo qualquer leitura.

#### O que foi entregue

**`POST /deliveries/retry-falhas`**

| modo | comportamento |
|---|---|
| sem `confirmar` | **dry-run** — devolve quantas seriam reprocessadas **e a URL pronta** para executar |
| com `confirmar=1` | reprocessa de fato |
| filtros | `?subscriber=nome` e `?topic=nome` |
| `?limite=N` | padrão 100, máximo 1000 |

**A confirmação explícita é deliberada:** a operação mexe em muitas linhas de uma vez — um `curl`
no endpoint errado não pode recolocar centenas de entregas falhas na fila.

**Os filtros existem porque reprocessar tudo cegamente repetiria erros que não fazem mais sentido**
(payload antigo, subscriber removido). O operador escolhe o escopo.

#### Medição no e2e

```
dry-run:    36 falhas no escopo
filtrado:   jellyfin-refresh 11 | license-br 1 | prioritize-episodes 12 | media.imported 11
execução:   36 recolocadas, restantes 0
resultado:  permanent_failure  37 -> 0     (52 entregues, contra 37 antes)
```

#### Achado de desempenho (não é bug)

O lote drena **devagar** porque `prioritize-episodes.sh` leva **100,9 s por execução** — espera
interna do script, **consistente em todas as medições** (`ms=100913, 100913, 100912, 100889…`).
Medido: avança ~2 entregas a cada 90 s, **não é travamento**. Se incomodar em operação, o caminho é
paralelizar o dispatcher ou reduzir a espera do script — **o hub está correto**.

**4 testes novos** (contagem, filtros, limite, e "só mexe em falha permanente"). **Total: 44.**

---

### E15. O trace não deve confundir falha histórica com falha ativa — **ENTREGUE (commit `2f9b771`)**

#### O bug era meu, e nasceu do E14

No E14 eu vi `permanent_failure` nas linhas do trace e registrei *"três features paradas"* — **com
confiança**. As falhas eram de uma janela de 26 min de setup, **já resolvidas**. O trace mostrava
o **status da delivery**, que **não é o estado atual dela**: uma entrega pode ter falhado 5× ontem
e sido concluída hoje.

#### O dado que resolve já estava no banco

A tabela `attempts` guarda cada tentativa com `exit_code`. Cruzando as duas informações:

| estado atual | histórico de tentativas | significado |
|---|---|---|
| `delivered` | sem falhas | ✅ entregue |
| `delivered` | **com falhas** | ✅ **entregue apesar de N falhas** — histórico |
| `permanent_failure` | — | ❌ **falha ativa** — pede ação |
| `pending` / `delivering` | — | ⏳ em andamento |

**Não basta olhar o status: a informação está na comparação.**

#### Como ficou

```
media.added (ok após 5 falhas)      ← histórico
episode.grabbed (FALHA)             ← pede ação

AVISO: 1 entrega(s) com FALHA ATIVA — pede acao
AVISO: 25 entrega(s) falharam no passado e foram concluidas depois — historico, nao problema
```

**Os dois casos foram provados na mesma resposta** (forçando uma falha ativa e revertendo depois).

#### Por que isso importa mais do que parece

Depois do reprocessamento, as 37 falhas viraram **62 entregues com 6 tentativas registradas cada** —
**os dados estavam todos lá**, o trace é que não os lia. E o custo do erro foi real: eu registrei
um problema inexistente no BACKLOG e quase priorizei trabalho em cima dele.

**3 testes novos**, incluindo *"entrega limpa não gera aviso de falha"* — para o alerta não virar
ruído. **Total: 47.**

---

### E16. Warnings de compilação: zero — **ENTREGUE (commit `0c7b01e`)**

Os **13 warnings** do build, resolvidos:

| origem | quantos | o que era |
|---|---|---|
| **bollard** | 9 | `ListContainersOptions`/`RemoveContainerOptions`/`InspectContainerOptions` deprecated desde 0.19.0 — a API nova vem de `bollard::query_parameters` (gerado do OpenAPI), com builders |
| **introduzidos no E15** | 2 | parênteses desnecessários em `trace.rs`; import `info` não usado |
| **pré-existente** | 1 | variável `porta` não usada em `main.rs` (sobrou de quando o proxy tinha uma porta só, antes do mapa `ports` do E13) |
| rustc | 1 | contando os anteriores |

**Verificado que a faxina continua funcionando** (`faxina: nenhum orphan executor`) — não adianta
trocar API e quebrar o comportamento. 47 testes seguem passando.

---

### E17. Acoplamento `timeout_ms` × espera do script — **ENTREGUE (commit `da58bb3`)**

**Achado ao investigar o "prioritize-episodes leva 100,9 s":** não era bug — era **espera legítima**.
O script espera a fila do Sonarr popular (`PRIORIZA_EPS_TENTATIVAS=20 × sleep 5 = 100 s`) para
reordenar as prioridades do download recém-pego. O log confirma: *"queue do Sonarr vazia apos 20
tentativas — nada feito"* quando o evento não gerou download real.

**O que a investigação expôs de real: o aperto entre a espera do script e o timeout do hub.**

```
prioritize-episodes:  espera até 100s  |  timeout_ms era 120s  -> folga de 20s
license-br:           espera até  90s  |  timeout_ms era 120s  -> folga de 30s
```

Depois de achar a fila, o script **ainda faz chamadas de rede** (fila do Sonarr + handshake de 2
etapas do Transmission, 2 requisições por torrent). Se a fila encher na **última** tentativa, o
trabalho real começa com ~20 s de orçamento e **o hub mata o processo no meio**.

**Corrigido:** `prioritize-episodes` 120→**240 s**; `license-br` 120→**210 s**
(`jellyfin-refresh` fica em 120 s — não tem espera longa).

**E o acoplamento ficou documentado no próprio script**, porque o número vive em outro arquivo
(`events.json`) e quem mexesse em `PRIORIZA_EPS_TENTATIVAS` não tinha como saber que precisava
ajustar o timeout. **É o tipo de dependência que só aparece quando quebra.**

#### O que NÃO foi feito, e por que

**Backoff progressivo nas tentativas.** Cheguei a avaliar e o cálculo mostrou que ganha
**segundos** no caso comum (~3 s em vez de ~5 s para achar um download que aparece em 2 s) e
**não resolve** o caso de 100 s. Não vale mexer na lógica de um script que funciona para ganhar
segundos. **A espera longa é decisão de operação:** quem quiser cortar, baixa
`PRIORIZA_EPS_TENTATIVAS` no ambiente, sem tocar no código.

---

### E18. O 502 do RUN 4: três instrumentos mentirosos em sequência — **ENTREGUE (commit `ca8e81c`)**

**Pergunta do usuário:** *"rodou o E2E pra ver se ta tudo corrigido?"* — eu **não** tinha rodado.
Tinha verificado peças isoladas (warnings, testes unitários, hub de pé) e dado o trabalho por
fechado. Ao rodar o `e2e-rerun.sh`, **5 dos 6 passaram e o RUN 4 (events) falhou** — e não era
falso negativo dele: havia um bug real.

#### A causa raiz

O `CONFIG_XML` era **relativo** (`sonarr/config/config.xml`). O `e2e-rerun.sh` chama o E2E de um
**clone temporário**, e o cwd de quem chama não é o do stack. Resultado em cadeia:

```
python3 não acha o config.xml  ->  FileNotFoundError
  -> `set -uo pipefail` (sem -e) NÃO aborta  ->  KEY fica VAZIA
    -> a checagem pede /api/v3/notification SEM autenticação
      -> o Sonarr recusa  ->  o nginx devolve 502
        -> o teste reporta `?`
```

**Corrigido:** caminho absoluto derivado do diretório do script (`$BASH_SOURCE`) — vale de
qualquer cwd. `CONFIG_XML` no ambiente continua tendo prioridade.

#### Três instrumentos que mentiram no caminho

O bug real levou **três** rodadas de diagnóstico porque cada instrumento escondia a informação:

| instrumento | o que ele dizia | o que era verdade |
|---|---|---|
| o `\|\| echo "?"` da checagem | `?` | `?` tanto fazia para 502 (upstream) quanto para porta errada — **não dizia o HTTP** |
| o `http_code()` que EU escrevi para diagnosticar | `HTTP 401` | **não passava a API key**, então media 401 sempre. Me confundiu por duas rodadas |
| o arquivo editado na sessão | `X-Api-Key: ***` | o **mascarador de credencial** corrompeu o `$KEY` ao gravar; o repo commitado estava CERTO — as minhas edições é que estragaram |

**É o mesmo padrão do E13 e do E14:** o instrumento me fez concluir errado antes de eu duvidar
dele. A diferença aqui é que eu duvidei mais rápido (medi o mesmo comando fora do script, vi 200,
e soube que o problema era o contexto — não a rede nem o Sonarr).

#### O que fica registrado como lição

1. **Caminho relativo em script que roda de clone/cwd alheio é armadilha** — e a falha foi
   **silenciosa** porque `set -u` não aborta em `$(...)` que falha.
2. **`|| echo "?"` apaga o diagnóstico.** Trocar por `? (HTTP <código>)` custou 1 linha e
   entregou a resposta na primeira execução seguinte.
3. **Instrumento de diagnóstico também precisa ser testado.** Meu `http_code()` media sem a key:
   um diagnóstico errado é pior que nenhum, porque dá confiança falsa.
4. **Mascaramento de credencial pode corromper o arquivo que você edita.** O `$KEY` virou `***`
   em duas linhas. Vale conferir o arquivo depois de editá-lo com `patch` quando há `$VARIAVEL`
   perto de palavra-chave sensível (`X-Api-Key`, `token`, `password`).

---

### E19. `sallout/laya-multitask-intents` como QA de tradução — **estudado em 04/10/2026, NÃO adotar**

**Pergunta:** outro checkpoint da mesma família resolveria o que o `laya-multilingual` não resolveu
em setembro (erro sutil de tradução)? **Não. Mesmo resultado ou pior.** O QA do stack continua
sendo o regex do `translate-episode.sh` — nada muda no repo.

#### O que o checkpoint É (verificado na fonte, antes de baixar)

Fine-tune supervisionado do `convaiinnovations/laya-multilingual` para **classificação de intenção
de rótulo único**, treinado em Banking77 + ArBanking77 + CLINC150 (EN + árabe), licença Apache-2.0,
3 downloads. Não é zero-shot e não tem nenhuma tarefa de tradução no `inference.json` (só os três
conjuntos de intenção bancária). O README declara as métricas dele: 89,94% Banking77 · 73,57%
ArBanking77 · 86,05% CLINC150, e transferência medida em MInDS-14 (84,89%) e HWU64 (50,79%).

**Ele é autocontido:** `model.safetensors` (643 MB, F16, 321,9 M params) traz o encoder `mmBERT`
(134 tensores com prefixo `encoder.`) + head + scorer + type_emb + act_head. **Não precisa baixar
o `jhu-clsp/mmBERT-base`** (economiza 1,2 GB). O `encoder/config.json` no repo é só a config.

#### Controle: o instrumento está vivo? (senão o negativo não vale nada)

| tarefa dele | resultado |
|---|---|
| Banking77, 10 casos EN | **9/10** (conf 0,76–1,00) |
| ArBanking77, 4 casos AR | **4/4** (conf 0,98–1,00) |

O modelo carrega e acerta a própria tarefa → os números abaixo são comportamento, não carga quebrada.

#### Pareado no MESMO material (base × SFT, ambos em CPU, mesmo harness)

| bloco | `laya-multilingual` (base) | `sallout/laya-multitask-intents` |
|---|---|---|
| 1 — comparação grosseira (`bench_qa.py`, 9 casos) | **8/9** | **7/9** |
| inglês cru aprovado como PT válido | 0,6545 | **0,9999** (pior: convicto) |
| 2 — erro sutil injetado (`noul`, 6 pares) | **1/6**, delta médio +0,1221 | **1/6**, delta médio +0,1198 |
| 2 — frase curta `"Well..." → "Bem..."` | 0,221 | 0,211 |
| 3 — discriminação (`choice`, 2 candidatos) | 5/8 | 5/8 |
| 4 — conhecimento de mundo (7 nomes + 7 controles) | 8/14 (nomes 1/7) | 7/14 (nomes 0/7) |

O base reproduziu o baseline documentado do `bench_qa.py` **8/9** e o **1/6** do teste de erro
sutil → o harness é o mesmo; os números são comparáveis.

#### O achado novo (e por que ele não se aproveita): o FORMATO pesa, o checkpoint não

Testei o formato em que este SFT foi treinado — `choice` com os **dois candidatos de tradução como
opções** no estado, nas duas ordens (A/B e B/A) para isolar viés de posição:

```
                     corretos nas DUAS ordens
base (laya-multilingual)      5/8
sallout (SFT)                 5/8     <- mesmo placar, mas em casos DIFERENTES
noul (1 estado, 6 casos)      1/6     <- nos dois
```

- **Pedir para escolher entre candidatos separa melhor que pedir para julgar um só** (5/8 vs 1/6).
  5/8 com as duas ordens certas não sai de viés de posição (viés dá 0/8) nem de sorte pura
  (p ≈ 0,25 → esperado 2/8). Há sinal real, ~63%.
- **Mas o SFT não é a causa:** o base dá exatamente o mesmo 5/8. Atribuir o ganho ao fine-tune teria
  sido erro — só a corrida pareada mostrou que é o formato.
- **63% não serve.** Quando não tem sinal, o modelo **não abstém: crava A (ou B) sempre** — os 3
  erros são A/A, A/A, B/B com confiança baixíssima (0,07 / 0,02 / 0,08). O regex do stack tem
  **zero falso positivo**; um discriminador de 63% que chuta posição é pior que nada.

#### O que fica registrado como lição

1. **Controle primeiro, sempre.** Rodar a tarefa PRÓPRIA do modelo (Banking77/ArBanking77) antes de
   qualquer veredito é o que torna o negativo legítimo. Sem isso, "não pega erro sutil" seria
   indistinguível de "não carregou".
2. **Placar igual não é comportamento igual.** Base e SFT dão 5/8, mas em casos diferentes → é
   ruído fraco em volta de um prior, não mecanismo. Placar agregado não autoriza atribuição.
3. **Pré-voo de contrato evita a rodada inteira.** As tags (`intent-classification`, `banking`,
   `arabic`), o `base_model` e a tabela de avaliação do próprio README já diziam que o modelo é
   ortogonal a QA de tradução. O teste só **quantificou** o desalinhamento — não era esperança nova.
4. **Checar o contrato de arquivo antes de baixar dependência:** ler o header do `safetensors` por
   HTTP Range (8 kB) mostrou que o encoder vinha dentro — evitou 1,2 GB de download.

#### Artefatos

- Checkpoint: `~/laya-cli/test-sallout/`
- Scripts: `~/laya-cli/teste_sallout.py` (4 blocos), `teste_discriminacao.py` (blocos 2+3 pareado),
  `teste_blocos14.py` (blocos 1+4 pareado)
- Saídas cruas: `~/laya-cli/resultado_sallout.txt`, `resultado_base_disc.txt`, `resultado_base_blocos14.txt`
- Venv: `~/laya-cli/.venv` — **exige `PYTHONNOUSERSITE=1`** (o `torchvision` do user site, do torch
  2.12, quebra o torch 2.14 do venv: `RuntimeError: operator torchvision::nms does not exist`)

> **Nota (04/10/2026):** `~/laya-cli` foi **apagado a pedido** (6,1 GB: venv + checkpoint + scripts) e
> as entradas de Laya no cache do HF também. O registro são os números acima e o E20 abaixo.

---

### E20. COMETKiwi reference-free (`Unbabel/wmt22-cometkiwi-da`) medido — **NÃO adotar (21,7% de falso positivo)**

**Pergunta:** a métrica de MT treinada para isso, **sem referência** (o cenário real do pipeline),
resolve o que o Laya e o regex não resolvem? **Não.**

**Gate:** o modelo é `gated=auto`. Login feito (`Tronirix`), mas sem o *Agree and access repository* →
`GatedRepoError: 403 ... not in the authorized list` (que o COMET re-embala como
`KeyError: "Model not supported by COMET."`). Checado com o `hparams.yaml` (716 B), não com os 2,26 GB.
Medição obtida por **mirror público `ben-xl8` com os pesos bit-idênticos**, provado por hash —
`size=2260734705` e `sha256 4f357aa3…8e7858`, igual ao LFS OID do repo gated — com autorização do usuário.

**Teste A (6 erros sutis injetados, `src`+`mt`, sem `ref`):** direção **6/6** (a nota do correto é
sempre maior) e delta médio **+0,1222** — o piso com `ref` (`comet-da`) dava +0,0810, ou seja o Kiwi
**não perde margem sem gabarito, melhora**. Mas só **3/6** passam do limiar prático de 0,10, e a curta
`"Well..." → "Bem..."` recebeu **0,8509** (concorda com o `comet-da`, discorda do Laya — a tradução está certa).

**Teste B (60 blocos reais pareados):** agora **válido** — sem `ref`, some a circularidade que anulou a
rodada anterior. `system_score` 0,8677, faixa real **0,5694–0,9216** (o teste circular dava 0,94–0,99).
Hipótese "a cauda baixa é frase longa/difícil" foi **medida e refutada**: `r = -0,055` com nº de palavras.
A cauda baixa são **interjeições, nomes e tradução livre — todas corretas** (`"Help me!" → "Socorro!"` = 0,7688).

**O número que decide:** as versões **erradas** do Teste A pontuam **0,6788–0,8428** e as traduções reais
**corretas** descem a **0,5694** → um limiar capaz de pegar os erros sutis (`< 0,85`) reprova
**13 de 60 blocos reais (21,7%)**, todos corretos. O regex do stack tem **zero falso positivo**. Não se paga.

**Onde ainda valeria (outra pergunta, não testado):** comparação **A/B** com o mesmo `src` e dois `mt`
(as médias separam: certas 0,886 vs erradas 0,747). Serve para *"esta engine é melhor neste episódio"*,
não para *"esta linha está errada"*.

**Alternativas abertas com gating checado:** `google/metricx-23-qe-xl-v2p0` (QE reference-free, família
diferente — não testado), `solailabs/wmt22-cometkiwi-da-int8`, `eole-nlp/…-eole`, `Supervache/…-safeformat`.
`XCOMET-XL` e `*-marian` são gated.

Artefatos: `~/comet-qa/` (venv **python 3.13** + comet 2.2.7, checkpoint + `hparams.yaml` no layout
oficial, `dados/` com os logs e o JSON por bloco) — **removidos em 04/10/2026 na limpeza pedida por ele;
o que permanece são os números acima e os 2 scripts versionados no skill**. Pitfalls: comet 2.2.7 **não
importa em Python 3.14** (`_HashedSeq` saiu do `functools`); `load_from_checkpoint` exige `hparams.yaml`
na **pasta-mãe**; **login no HF ≠ autorizado**.

### E21. Hy-MT2-1.8B **fazendo a tradução no lugar do Argos** — **estudado em 04/10/2026, NÃO adotar (0,610 x 0,647)**

**Pergunta:** trocar o motor — o `tencent/Hy-MT2-1.8B` (Apache-2.0) traduz no lugar do Argos e melhora?
**Não: o Hy-MT2 entrega F1 0,610 e é ~13x mais lento.** Mesmo juiz, mesmo E01 (299 linhas comparáveis),
mesma receita de alinhamento do `analise2/3.py` — que **reproduzi antes de medir** (deu Argos 0,647 /
50 idênticas / Opus 0,606→0,613 / Marian 0,624, igual à tabela histórica; sem essa reprodução o número novo
não seria comparável).

| motor (E01, F1 vs CR oficial) | F1 | idênticas | inglês | neg. perdida | cortadas |
| --- | --- | --- | --- | --- | --- |
| **Argos pb (atual)** | **0,647** | 50 | 4 | 1 | 1 |
| Hy-MT2-1.8B `temp 0.7/top_p 0.6` | 0,610 | 33 | 2 | 3 | 0 |
| Hy-MT2-1.8B greedy (`temp 0`) | 0,613 | 31 | 1 | 3 | 0 |
| Marian + regras | 0,624 | 42 | 0 | 1 | 0 |
| IA 3b (pipeline atual) | 0,540 | | | | |

A diferença para o Argos é **0,034 — fora da banda de ruído de 0,02**, e estável nos dois samplings
(o `temp 0.7` recomendado no card e o greedy dão praticamente o mesmo), logo **não é efeito de amostragem**.

**Config medida:** GGUF oficial Q6_K (**1,47 GB**), `llama.cpp` build 9467 (`hunyuan_v1_dense`), `llama-server`
em **CPU** (GPU cheia), prompt do model card (*"Translate the following text into Brazilian Portuguese.
Note that you should only output the translated result without any additional explanation"*), **linha a
linha, sem contexto e sem glossário** — igual ao Argos bruto. E01 = `[Erai-raws] sutetsuyo - 01`, 318 eventos EN.

**Onde o Hy-MT2 ganha:** literalidade estrutural onde o Argos erra — `"Status."` fica `"Status."` (a CR
também mantém; o Argos virava `"Situação."`), `"upper floors"` no plural igual à CR, e **0 linhas cortadas**.

**Onde perde (e decide o veredito):** **interjeição curta devolvida no idioma de origem** — `"Die!" → "Die!"`
e `"Me next! Me!" → "Me next! Me!"`, enquanto o Argos traduz as duas (`Morra!`, `Eu sou o próximo! Eu!`).
Todos os casos de eco caem em linhas de ≤4 palavras (90 no episódio). Mais 3 negações perdidas contra 1.

**Duas métricas que quase me enganaram (instrumento):**
1. **"Eco" (saída == entrada) não é defeito por si.** Hy=6 x Argos=4, mas dos 6 do Hy **só 2 são falha**; os
   outros 4 são nomes próprios e `"Status."` que a **CR também mantém**. O contador "inglês sobrando" (regex
   de stopwords) não pega interjeição curta — por isso o eco entra na métrica.
2. **O regex de PT-PT do harness superconta**: ele pega `preciso de` / `o meu`, que são pt-BR legítimos
   (Hy "6" x Argos "4"); exigindo **forma verbal/gerúndio europeu de fato** (`queres|tens|estás a <verbo>ndo|
   connosco`), **os dois dão 0**. O "PT-PT" da tabela histórica também estava inflado por esse regex.

**Custo:** **0,63 s/linha em CPU** (202 s o episódio) contra ~20 linhas/s do Argos, mais um `llama-server`
residente com 1,47 GB — o Argos roda em ~100 MB dentro da imagem do serviço. Trocar um motor que é o melhor
bruto da tabela por um pior e 13x mais lento não se paga.

**Pontas não testadas (outra pergunta):** o **7B/30B-A3B** (o card posiciona o 7B bem acima) e os modos de
**glossário/contexto/estilo** do próprio Hy-MT2 — esse é o único caminho que ataca o que o Argos não resolve
(termos e nomes), mas deixa de ser comparável ao "Argos bruto". Se reabrir, testar **só nas linhas de falha
conhecidas**, não no episódio inteiro.

**Artefatos:** `Hy-MT2-1.8B-Q6_K.gguf` em `/mnt/hdd_storage/models/`; `draft_hymt2_ptbr.txt` e
`draft_hymt2_greedy.txt` + trilhas re-extraídas (`e01/en.ass` 318, `e01/cr.ass` 312) em
`/mnt/hdd_storage/e2e-subtest/`; juiz reutilizável `scripts/juiz-e01.py` no skill `subtitle-translator`
(+ receita e armadilhas em `references/hy-mt2-engine-test.md`). **Pitfalls:** `-ngl 0` **não** força CPU
(tentar alocar buffer CUDA com a GPU cheia) — usar `CUDA_VISIBLE_DEVICES=""`; e `pkill -f "llama-server.*8099"`
**mata o próprio shell** (o padrão casa com a linha de comando do bash).


### E22. O hub no PROD e o nome na LAN — **ENTREGUE em 25/10/2026**

**Sintoma:** `hub.ravipc-cachy.local` não abria o hub. Duas causas independentes, medidas separadamente:
(1) **mDNS** — a lista do script root do host publicava `jellyseerr` e não `hub`, então
`avahi-resolve -n hub.ravipc-cachy.local` dava `Timeout reached` (o nome não existia na rede);
(2) **o prod (/opt/stacks/plex) era o deploy legado** — nginx com 4 rotas (sem `hub`/`seerr`), nenhum
serviço de hub, e as portas 80/32560 **fechadas no ufw** (a única porta de nginx liberada era a 32561,
do clone e2e — por isso o nome caía no `default_server` do stack errado).

**O que foi feito no prod, sem recriar plex/sonarr/transmission:**
- conf do nginx do prod = `nginx/nginx.conf` do repo + `scripts/lan-domain-render.py` → 6 rotas, cada
  uma com o par `.local`. `nginx -t` ok, `nginx -s reload` (bind mount, sem downtime). Backup em
  `~/backups/plex-nginx.conf.bak-2026-10-25-1405`.
- hub subiu pelo override do próprio repo, com a **image publicada** `ghcr.io/ravileal/event-hub:1.2.0`:
  `docker compose -f docker-compose.yml -f docker-compose.hub.yml up -d hub` (override copiado para o
  diretório do prod), `hub-executor:local` construído do `./executor`, `./events.json` + `./hub-data`
  criados e um `.env` (600, dono 1000) com `HUB_*` e `SONARR_API_KEY` — sem a key o hub sobe e os
  comandos que falam com o Sonarr falham.
- `setup.sh` passou a fixar `HUB_VERSION=1.2.0` (era 1.1.7, anterior ao dashboard).

**Medições (na ordem):** `Host: hub.localhost` → **200** com o HTML do dashboard; `POST /events/file.renamed`
(tópico sem subscriber) → **202** e `events_total=1` com `last_event_at` no tópico — é o caminho de
**escrita** funcionando, não só a página; Plex 32400 → **200** e `Host: sonarr.localhost` → **200**
(nada mais foi tocado); `Host: seerr.localhost` → **502** porque o prod não roda seerr (a rota existe
por variável e não derruba o nginx na subida).

**Falta (operador, precisa de sudo):** `sudo bash ~/avahi-ufw-fix.sh` — reinicia o
`avahi-publish-subdomains` com a lista nova (`plex sonarr transmission qbittorrent jellyfin hub`) e
libera a porta 80 do nginx do prod para `192.168.1.0/24`. Até esse passo o nome ainda não resolve no
celular e o ufw continua barrando a porta 80 da LAN. Daqui o pkexec não abre o diálogo: o agente roda
em unit de sistema, sem sessão de login, e o polkit cai no agente textual (`Error creating textual
authentication agent ... /dev/tty`).

**Defeito que só a sonda no prod mostrou — entrega impossível por flavor.** Publicar um evento de
verdade (`POST /events/series.removed`) devolveu `202` com `deliveries_created=1` e a entrega morreu
em `temporary_failure: /scripts/jellyfin-refresh.sh: line 35: JELLYFIN_API_KEY nao definido`; o
`media.imported` tentava o webhook `http://translator:8080/events`. O `scripts/events.json` é a matriz
completa (flavor jellyfin com translator) e o prod roda só plex/sonarr/transmission: cada evento do
Sonarr nascia com 2 entregas impossíveis e 4 retries. Correção no repo, no mecanismo que já existia
(`scripts/lan-domain-render.py` é o precedente):
- `scripts/events-render.py` — filtra subscriber pelo serviço que o deploy roda (webhook pelo host da
  URL, command pela tabela `COMMAND_SERVICE`), preservando `producers`/`fields`/`default_topic`.
- `setup.sh` passa a renderizar o `./events.json` em vez de copiar (`--with translator` só com
  `PTBR_SUBS=1`), e o override do hub ganhou `--config-prune`: sem ele o banco mantém o subscriber
  retirado do arquivo (medido — arquivo com 3, cache com os 7 antigos, entregas continuando).
- `docker-compose.hub.yml` → `--config-prune` comentado com o porquê.

**Medições depois da correção (prod):** boot com `8 topic(s) and 3 subscriber(s), 4 retired`;
`series.removed` e `media.imported` → `deliveries_created=0` (evento gravado, sem entrega fantasma);
`episode.grabbed` → 2 entregas **delivered** (o executor rodou de verdade no prod: container
descartável na `plex_media_net`, `attempts_total=2`, nenhum container órfão); dashboard por
`Host: hub.localhost` → 200. No fim o banco do hub foi zerado (os eventos acima eram sonda) e o boot
limpo aplicou `8 topic(s) and 3 subscriber(s)` — `events_total=0`, 3 subscribers ativos.

### E23. Dashboard do hub: grafo animado no lugar da lista — **ENTREGUE em 25/10/2026**

**Pedido:** a página de conexões (lista de topic → subscribers) virar um grafo animado e interativo.
Entregue no hub **1.3.1** (`ghcr.io/ravileal/event-hub:1.3.1`), rodando no prod.

- Layout: `hub` no centro, um nó por topic, um nó por subscriber **deduplicado** quando o mesmo
  destino aparece em vários topics (`jellyfin-refresh` em 3). Cor do nó e da aresta = estado medido
  (online/offline/idle), aresta tracejada = entrada viva nos últimos 5 min.
- **Animação é medida, não enfeite:** `/status` passou a publicar `events` por topic; a página
  compara dois refreshes e emite **uma partícula por event real** recebido. Medido no banco de teste:
  7 events inseridos entre dois `/status` → 7 partículas.
- Interativo: arrastar nós, pinch/scroll para zoom, toque abre a ficha (destino, probe em ms, última
  delivery, contagem). Visões Graph e List na mesma página, sem build de front e sem CDN.
- Mobile: em retrato o anel fica **elíptico** e o rótulo vai em cima/baixo alternado — o viewBox caiu
  de **550 para 408** de largura, então o texto aparece ~1,35x maior sem zoom (era o problema real:
  rótulo radial empurrava a caixa e reduzia a escala do grafo inteiro).
- `last_event_at` geral do `/status` passou a ser `MAX(received_em)` (mesmo critério do topic) — antes
  era o último `id`, e num insert fora de ordem o número geral e o do topic discordavam (medido: 18s
  contra 1s na mesma tela).
- Defeito pego só na tela: `.empty-graph{display:flex}` vencia o `[hidden]` da UA e o "no topics
  declared" aparecia por cima do hub — corrigido com `.empty-graph[hidden]{display:none}`.

**Medições no prod (1.3.1):** `/status` → `version=1.3.1`, 8 topics, 0 events; `Host: hub.localhost`
(32560 e porta 80) → **200**; log do boot sem ERROR/panic; imagem 1.3.1 se auto-reporta 1.3.1
(nenhum atraso de versão no artefato publicado).

### E24. Stream ao vivo no hub (SSE) — **ENTREGUE no código em 04/11/2026, falta release**

**Pedido:** o anime-tracker precisa mostrar progresso em tempo real na tela. Decisão do user: o
stream é **produto separado** das deliveries — fire-and-forget para quem publica, sem retry.

- `GET /stream?topic=a,b` (SSE), `POST /stream/{topic}` (objeto = 1 mensagem, array = lote) e
  `GET /stream/stats` + `/status.stream` para presença. Nada vai para o SQLite, sem retry, sem
  replay: quem perdeu ressincroniza por REST.
- `command` ganhou `output_kind=stream` + `output_topic`: o stdout (objeto ou lote) é publicado
  depois de a entrega ficar `delivered` — falha de stream nunca muda o resultado da entrega. O
  stdout bruto é lido separado de `attempts.output` (que concatena stderr e corta em 2 KiB).
- Prova no binário real: `curl -N` recebeu `ready` + 3 `event: message` (1 publish direto + 2 do
  batch de um container descartável), `receivers=1` com uma conexão e delivery `delivered`.
- Pendente: (a) release/tag do hub e bump do `HUB_IMAGE` no compose; (b) seção do stream no
  dashboard (presença por tópico já sai em `/status.stream`, a página ainda não desenha);
  (c) métodos de stream nos SDKs npm/python — hoje só REST; (d) `Last-Event-ID`/replay ficou fora
  por decisão (stream não é fila).

### E25. Progresso do download do anime amostrado pelo hub — **ENTREGUE no código em 04/11/2026, falta deploy e consumidor**

**Pedido:** barra de progresso na tela do anime-tracker sem serviço novo e sem webhook paralelo —
relógio no hub, dado de volta pelo caminho normal de event.

- Atividade `download-progress-tick` (`interval_seconds: 15` desde o E27) publica o tick em
  `download.progress.tick`; o command `anime-download-progress` (novo, no executor) faz
  `torrent-get` com `hashString/percentDone/rateDownload/rateUpload/eta/status/leftUntilDone` e
  devolve o retrato em `download.progress` — `POST /events/download.progress` (delivery com retry)
  **e** stdout, que o subscriber declara como `output_kind: stream` + `output_topic` (canal ao vivo).
- **Gate por consumo:** antes de falar com o cliente o command lê `/topics` (subscriber `active` no
  tópico de saída?) e `/stream/stats` (conexão SSE viva?). Sem nenhum dos dois, sai 0 sem RPC e sem
  event. A atividade fica agendada para sempre; o custo só existe enquanto alguém consome.
- Só entra torrent do anime (label `anime-tracker` ou `downloadDir` sob `/downloads/anime`) **em
  andamento** (falta de bytes + status 1..4). Sem torrent em andamento não publica: o fim é o
  `download.completed`, e torrent abandonado não pode publicar a cada minuto.
- Prova medida (`/tmp/e2e-progress/run.sh`, hub + Transmission falso descartáveis, **20/20 PASS**):
  gate fechado = 0 consultas ao RPC e 0 events; SSE conectado = event recebido com o torrent certo
  (`percent=42.7`, os 3 torrents fora do filtro ausentes); subscriber declarado = delivery
  `delivered`; intervalo disparou sozinho com 1 consulta por event.
- Hub: `validate()` agora recusa boot com atividade apontando tópico fora da seção `topics`
  (antes o slot morria em `topic_not_found` a cada tick, sem erro no boot).
- Pendente: (a) rebuild de `hub-executor:local` + `docker restart` do hub para a topologia nova
  entrar (o agendador reconcilia no boot); (b) o anime-tracker declarar o webhook dele em
  `download.progress` (ou abrir `GET /stream?topic=download.progress`) — enquanto ninguém declarar,
  a amostragem fica desligada por desenho; (c) barra na UI consumindo o payload.

### E26. Custo de um tick do sampler e o piso de 5 s do agendador — **estudado em 04/11/2026, SUPERADO em 04/11/2026 (E27: 15 s)**

**Pedido:** baixar o intervalo da atividade `download-progress-tick` para 5 s e comparar o
cold start antes e depois.

- **O piso não está no loop, está no contrato.** O agendador já varre a cada 5 s; o que trava
  é `interval_minutes`, inteiro a partir de 1: o menor intervalo declarável é 1 minuto. Um
  intervalo de 5 s cairia no primeiro tick seguinte ao slot (cadência efetiva 5–10 s), sem
  sobreposição, porque o slot é reivindicado antes de executar. Para valer 5 s falta campo
  próprio, migração e cálculo de slot no hub — tarefa do hub, não do sampler.
- **Medido** (hub descartável + imagem do executor + Transmission falso, `command` real):
  spawn de container 974 ms na primeira vez e 330–357 ms nas seguintes; script inteiro 356–375
  ms com o gate fechado e 394–453 ms com o gate aberto; RPC do Transmission 8 ms (handshake
  409) + 6 ms (`torrent-get`); um `POST /events` 586–677 ms incluindo o spawn do `curl`; 50
  publicações em sequência 798 ms de parede, isto é 15 ms por evento e 1,5 ms de CPU do hub
  por evento.
- **Leitura:** o custo de um tick é o spawn do container, não a publicação. A 1 min é um
  spawn por minuto; a 5 s seriam doze, ~4 s de container por minuto (aritmética destes
  números, não medido a 5 s porque o intervalo não é representável).
- **Decisão (vale só até o E27):** o sampler fica em 1 min, e a comparação "cold start antes e
  depois" não existe porque não há "depois" sem o campo novo. Se 5 s virar requisito real, o
  primeiro passo é `interval_seconds` no hub, não mexer no sampler.
- **Superado:** o requisito virou 15 s e o passo do E27 foi feito — `interval_seconds` existe no
  hub; o sampler agora roda a cada 15 s.
- Registrado também em `~/projects/event-hub/docs/ACTIVITIES.md` ("Custo de um tick"), onde
  mora o piso do agendador.

### E27. O piso do agendador caiu para 15 s (`interval_seconds`) — **ENTREGUE e no ar no sandbox em 04/11/2026**

**Pedido:** o sampler de progresso do anime em 15 s, e o menor intervalo declarável do hub em 15 s.

- Hub (`~/projects/event-hub`): `ActivitySchedule.interval_seconds` (`15..=31536000`, um ano),
  exclusivo com `interval_minutes` — os dois juntos devolvem `conflicting_interval`, nenhum
  continua `invalid_interval_minutes`; coluna `interval_seconds` em `activities` (schema +
  migração idempotente); slot calculado em segundos, então o teto de 1 minuto sumiu.
  `interval_minutes` segue valendo como forma grossa.
- **Prova unitária:** 214 testes passam (0 falhas), incluindo os novos do piso (14 s recusado,
  15 s aceito, teto de um ano), do conflito dos dois campos, do próximo slot em 15 s e do
  roundtrip `interval_seconds` no banco.
- **Prova medida:** hub local com `interval_seconds: 15` publicou cinco slots com **15,0 s entre
  eles** (desvio máximo de 8 ms); 15 s é múltiplo do tick de 5 s, então a cadência efetiva sai
  exata. A config real renderizada do media-stack sobe com `schedule_kind=interval`,
  `interval_seconds=15` e o primeiro tick 18 ms depois do boot.
- **Custo esperado:** um spawn do executor a cada 15 s são quatro por minuto; com os 330–357 ms
  medidos do spawn (E26) isso dá ~1,4 s de container por minuto, contra ~0,35 s a 1 min.
- **No ar:** a imagem local do hub foi reconstruída a partir do commit do piso e o hub do stack de
  sandbox do anime-tracker subiu com ela e ficou saudável, respondendo versão 1.1.0; o digest do
  container em execução é o mesmo que saiu do build. O stack de produção do Plex não roda hub no
  momento, então lá não havia o que reiniciar.
- Pendente: o consumidor do `download.progress` (E25 b/c) e a atividade de amostragem de 15 s
  registrada no hub — o sandbox hoje só tem o `airing-scan`, de 30 minutos.

### E28. Uma imagem de execução só, para bash, python e node — **estudado e ENTREGUE em 05/11/2026**

**Pedido:** verificar se é possível ter uma imagem de execução única que apenas roda o script
configurado no comando, seja ele bash, node, python etc.

**Veredito: sim para as linguagens, não para tirar o script de dentro da imagem.** O que a
imagem faz já era isso (um runner que resolve `argv[1]` num arquivo); o que faltava era não
precisar de base nova por linguagem. O que continua impossível sem mexer no hub: o container
do executor é criado com `Config{image, cmd:[command], env}` e um `HostConfig` que só define
`network_mode` — **nenhum bind, nenhum mount**. Sem mount, o script tem que estar na imagem.

**Medições** (spawn = `docker run --rm` no-op, 6 execuções):

| candidato | transferência (`save\|gzip`) | camadas em disco | spawn |
|---|---|---|---|
| atual: `python:3.12-slim` + bash/curl/jq | 46 MB | 196 MB | 405–410 ms |
| + node do `node:24-slim` (**escolhido**) | 89 MB (+43 MB, +93%) | 369 MB | 340–408 ms |
| `node:24-slim` + `python3` do Debian | 94 MB | 403 MB | 405 ms |
| `debian:bookworm-slim` + node + `python3` full | 87 MB | 360 MB | 408 ms (python) / 351 ms (node) |

- Node entra como binário oficial copiado (`COPY --from=node:24-slim`), sem npm e sem corepack:
  2 MB a menos que trocar a base inteira, e o python continua 3.12.
- `python3-minimal` foi descartado por medição: `import json` falha (stdlib fatiada no Debian).

**Entregue** (`~/projects/media-stack/executor`):
- `runner.py` reescrito: `.sh`/`.bash` → `bash`, `.py` → `python3`, `.js`/`.cjs`/`.mjs` → `node`;
  arquivo com outra extensão roda direto (vale o shebang — linguagem nova não pede mudança no
  runner); `argv[2:]` agora chega ao script; a allowlist segue sendo o diretório (symlink que
  aponta para fora é recusado) e `--list` imprime o que a imagem despacha.
- `Dockerfile`: uma linha de `COPY --from=node:24-slim` e o custo medido documentado nele.
- `tests/runner.test.sh` (novo): roda a imagem de verdade com um diretório montado em
  `/scripts` — dispatch das três linguagens, shebang de extensão desconhecida, symlink para
  fora, exit code propagado, argumentos, `--list` → **11 de 11 casos ok**.
- `~/projects/anime-tracker/scripts`: o pre-flight do `sandbox-up.sh` e o `sandbox-executor.sh
  ls` passaram a perguntar `--list` à imagem em vez de casar `\.(sh|py)` — a regex antiga
  recusaria um comando `.js` que a imagem roda.

**Prova E2E** (sandbox do anime-tracker, hub real em `127.0.0.1:8495`): hub recriado com uma
imagem derivada que tem um `probe.js`, subscriber `probe-js` criado na hora no tópico
`download.progress.tick`, um evento publicado → entrega **delivered**, exit 0, output
`probe: node v24.22.2` com o `event_id` correto; no mesmo lote o `anime-download-progress`
(`.sh`) entregou com exit 0. Hub devolvido para `hub-executor:local` e o subscriber temporário
ficou `active=0` pela poda da config.

**Decisão aberta (FECHADA em E28, logo abaixo):** para uma imagem literalmente única entre
repos, o hub precisaria de um `--executor-scripts <host-path>` (mount read-only em `/scripts`) —
é a única forma de o script não morar na imagem, e o preço é caminho do host no compose e a
allowlist virando o diretório montado. Não foi feito porque os quatro comandos que o anime-tracker usa **são** os do stack
(compartilhados por desenho): separar por repo duplicaria os mesmos arquivos. Se node deixar de
valer os 43 MB, apagar o `COPY` do Dockerfile e as entradas `.js`/`.cjs`/`.mjs` do runner
devolve a imagem ao tamanho anterior.


## E28 — o executor deixa de carregar os scripts: a imagem vira só motor, os commands vêm do disco

**Pedido:** o executor tem de ser independente dos scripts — plugar um command novo não pode
significar construir imagem nova. O diretório de commands é mapeado por padrão e o executor
captura o script dali, pelo nome que o subscriber chama.

**Feito** (`event-hub` + este repo + sandbox do anime-tracker):

- `event-hub`: `--executor-scripts <host-dir>` (ou a var `HUB_EXECUTOR_SCRIPTS`, que a flag
  sobrepõe) vira um bind mount **read-only** em `/scripts` no container descartável
  (`src/destinations/command.rs`: `MountTypeEnum::BIND`, `read_only: true`). Vazio = sem mount.
  O hub só valida a FORMA do caminho (absoluto), porque o path é do host e o processo do hub não
  o enxerga; existência e conteúdo quem valida é o deploy.
- `media-stack`: o `COPY scripts/ /scripts/` saiu do `executor/Dockerfile`; `setup.sh` calcula
  `HUB_SCRIPTS_DIR` (default `./executor/scripts`, gravado no `.env`) e passa ao hub pelo env do
  `docker-compose.hub.yml`. `--list` numa imagem sem mount agora responde vazio.
- `anime-tracker`: `sandbox-up.sh` resolve `HUB_SCRIPTS_DIR` (env do shell > `.env` > checkout do
  media-stack), grava no `.env` para `docker compose` avulso e o pre-flight passou a perguntar ao
  runner **o que ele despacha naquele diretório**, não o que há na imagem.

**Por que var de ambiente e não flag no compose:** uma tag publicada antiga do hub não conhece a
flag e recusaria o boot; variável desconhecida ela ignora. Como a imagem nova do executor não tem
command nenhum, o setup casa os dois lados: se a imagem do hub não listar `--executor-scripts` no
`--help` e o executor não tiver script embutido, o deploy morre no setup com a explicação, em vez
de subir "healthy" com toda entrega em exit 64.

**Prova medida** (sandbox do anime-tracker, hub real em `127.0.0.1:8495`):

- `runner.py --list` na imagem sozinha: **vazio**; com o diretório montado: os 10 commands do
  repo. Mesma imagem, mesmo container — só o mount muda.
- Script `probe-mount.sh` criado **depois** do hub no ar, sem rebuild e sem restart: tópico e
  subscriber criados por API, um evento publicado → entrega **delivered**, `exit=0`, output com o
  `event_id` (4328) e o payload. `docker run hub-executor:local probe-mount` sem mount continua
  saindo **64** com `available: (none in /scripts)`.
- Custo do mount: 5 execuções com e sem o bind, mediana igual dentro do ruído (425–488 ms com,
  423–761 ms sem, mesma imagem; a diferença não passa de ruído de spawn).
- Pre-flight do `sandbox-up.sh` passou a validar estado: "commands dir carries all 4 command(s)
  the topology declares" — e os ticks reais do `anime-download-progress` seguem `delivered`,
  exit 0, montados do repo.

**DECIDIDO: o script mora no diretório montado (`HUB_SCRIPTS_DIR` → `/scripts`), a imagem do
executor só leva runner + interpretadores.** Consequência aceita: o caminho no compose é do
HOST (o daemon resolve o bind, não o container do hub) e a allowlist do deploy passa a ser o
diretório, não a imagem.

**Publicado:** o hub foi para **1.10.0** (`ghcr.io/ravileal/event-hub:1.10.0`, primeiro release
com `--executor-scripts`) e o default de `HUB_VERSION` no `setup.sh` acompanhou — a tag 1.3.1 que
estava lá não conhece a flag. O `.env` passou a gravar `HUB_IMAGE` resolvido, senão um
`docker compose up -d` avulso cairia no default `event-hub:local` do compose e subiria um hub
antigo sem mount (toda entrega em 64). Medido com a **tag publicada**, não com o build local:
container do hub com `HUB_EXECUTOR_SCRIPTS` apontando para um diretório de teste logou
`executor: scripts dir '/tmp/pub-probe' (path do host) montado em /scripts`, `/status` respondeu
`version 1.10.0`, e um `probe.sh` criado só no disco foi despachado por um subscriber novo —
`delivered`, `exit_code 0`, `output: probe ran for...`. Instalação limpa numa cópia do repo: sem
`HUB_IMAGE`/`HUB_VERSION` no ambiente o setup passa e grava `HUB_IMAGE=...:1.10.0`; com
`HUB_SCRIPTS_DIR` inexistente aborta em exit 1 antes de escrever o `.env`.

**Prova do caso inverso (tag publicada antiga):** com `HUB_IMAGE=ghcr.io/ravileal/event-hub:1.4.0`
numa cópia do repo, o setup listou os 7 commands do `events.json` no diretório, perguntou o `--help`
da imagem antiga, não achou `--executor-scripts` e **abortou em exit 1** com "nenhum command rodaria",
antes de subir qualquer container — o `docker compose up` foi interceptado por um shim de teste, então
a falha veio do pre-flight e não do runtime. Ou seja: os dois lados do par são conferidos, não só a
imagem nova.

**Limite conhecido:** `--no-up` sai antes do pre-flight das imagens (ele mora na seção de subida), então
nesse caminho um par incompatível passa com exit 0 e o erro só aparece na entrega do primeiro evento.
Só morde quem sobe à mão depois de `--no-up`; o caminho normal (`--up`) aborta como acima.


### E29. Excluir série/episódio tira o torrent do cliente (lado media-stack) — **ENTREGUE no código em 05/11/2026 (ciente do pack), falta deploy**

**Pedido:** quando o usuário exclui a série ou o arquivo de um episódio no anime-tracker, o torrent
que produziu aquele arquivo não pode continuar no Transmission segurando o espaço e impedindo o
próximo grab da mesma release — mas num pack ele também não pode sumir enquanto houver episódio na
biblioteca.

**Onde:** `executor/scripts/transmission-remove.sh` (+ `executor/scripts/lib/info-hash.sh`),
subscriber `transmission-remove` no `file.removed` de `scripts/events.json`, autocheck de imagem no
`setup.sh` e `COMMAND_SERVICE` do `scripts/events-render.py`.

**Contrato com o produtor (`anime-tracker/docs/contracts.md`):** o event leva `info_hash`
lower-case (`null` quando vem do `EpisodeFileDelete` do Sonarr) e `torrent_action`, que diz quanta
coisa daquele torrent ainda está na biblioteca:

| `torrent_action` | efeito no executor |
|---|---|
| `keep` | ainda há episódio do pack na biblioteca: o torrent **fica** no Transmission e só o arquivo excluído sai do wanted set (`torrent-set` com `files-unwanted: [índice]`), achado por `torrent_path` (o nome que o torrent dá ao arquivo, caminho completo) contra os `files[].name` do `torrent-get`; sem o campo, cai no basename de `path` (event antigo) |
| `remove` | nenhum arquivo daquele torrent sobrou na biblioteca: `torrent-remove` com `delete-local-data: true`, levando o diretório do payload junto |
| ausente | event enfileirado antes do campo existir: vale `remove`, exatamente o comportamento anterior |

- `keep` **nunca** remove o torrent: sem arquivo casando, torrent de um arquivo só ou `path` ausente
  no event é log + exit `0`, sem nenhum RPC que mude o cliente. `torrent_action` desconhecido também
  sai `0` sem tocar no cliente — um typo não pode apagar dado nem virar retry infinito.
- Exit codes: `0` removido, arquivo desmarcado, já ausente, já fora do wanted set ou sem hash
  utilizável; `2` event inválido; `1` failure de RPC (o único que vale retry). O handshake 409 e o
  `--max-time` são os mesmos comandos irmãos.
- **Prova sem docker:** `executor/tests/transmission-remove.test.sh` (RPC falso em loopback, 83
  casos) e `executor/tests/info-hash.test.sh` (10 casos) passam; a suíte inteira do executor fica
  verde. O teste cobre `keep` desmarcando exatamente o índice achado por `torrent_path` quando a
  biblioteca renomeou o arquivo, e por basename quando o event não traz o campo, sempre sem
  `torrent-remove`,
  `keep` sem match / torrent de um arquivo / sem lista de arquivos / já ausente / já fora do wanted
  set, basename repetido em dois diretórios, `remove` e campo ausente com `delete-local-data: true`,
  e ação desconhecida.
  A imagem construída contém o script e o runner despacha `transmission-remove` (exit 2 com event
  vazio, não 64 `command unknown`); o render dos dois flavors mantém o subscriber sem aviso de
  serviço desconhecido.
- **Autocheck novo no `setup.sh`:** antes do `up`, um container da própria imagem compara os
  `command` declarados no `events.json` renderizado com `/scripts` — command sem script falha ali,
  em vez de virar `permanent_failure` na primeira entrega (caso negativo conferido com um
  `events.json` com command fantasma: acusou o nome).
- **Pendente:** deploy dos dois lados (o api do anime-tracker precisa publicar `torrent_action`; só
  depois disso o `keep` acontece de fato) e a entrega real hub -> executor contra um Transmission
  vivo — só o RPC falso foi exercitado aqui. O deploy exige reconstruir `hub-executor` e
  re-renderizar o `events.json`; o script em si chega pelo mount, sem rebuild.

### E30. Um event como gatilho de N ações (fan-out + cadeia + agenda) — **estudado e MEDIDO em 07/11/2026, sem adoção decidida**

**Pedido:** um event servir de gatilho para várias ações — o exemplo dado foi "add no Transmission
roda o command de add, e também publica outro event ou ativa uma agenda".

**O que já existe no binário (nenhum código novo):** as ações de um event são os **subscribers do
tópico**, e um tópico aceita N subscribers (o reconcile casa por nome dentro do tópico). Só há duas
espécies de ação: `webhook` (POST HTTP para qualquer URL) e `command` (container descartável rodando
um script do diretório montado). Com elas, mais dois encadeamentos que usam as rotas do próprio hub:

| objetivo | como se declara |
|---|---|
| N efeitos independentes | N subscribers no mesmo tópico (cada um com `max_attempts`/`backoff_ms`/`timeout_ms` próprios) |
| "disparar outro event" sem script | subscriber `webhook` com `url` = `http://hub:8095/events/<outro-topico>`: republica o **mesmo payload** no tópico destino |
| "disparar outro event" transformando o dado | subscriber `command` com `outputs: [{"kind":"event","topic":"<destino>"}]`: o stdout vira o payload do próximo event |
| **ativar agenda** | subscriber `webhook` com `url` = `http://hub:8095/activities/<slug>/run`: o slot roda na hora, conta `runs_count` e o próximo slot avança a partir dali |

**Medição (imagem `ghcr.io/ravileal/event-hub:1.12.0`, banco temporário, 07/11/2026):** um único
`POST /events/demo.trigger` com 7 subscribers no tópico respondeu em **13 ms** com
`deliveries_created: 7` — o fan-out nasce no publish, antes de qualquer worker. Cinco commands de
2 s cada iniciaram em fila, um a cada 2,4 s, fechando **15,1 s** de parede; os dois webhooks
(reemitir e ativar agenda) só rodaram depois deles. O webhook de reeemissão criou o event no tópico
destino em **0 ms** e o de agenda respondeu **202 em 1 ms** (`runs_count` 0 -> 1, `next_run_at` de
+1 h). A cadeia `trigger -> activity -> after -> command -> chain` fechou em 2 saltos: 3 events
publicados pelo caminho e 9 deliveries, todas `delivered`, zero erro no log.

**O limite que importa:** fan-out de delivery **não** é fan-out de execução. O claim pega até 20
linhas por vez (`fetch_lote_deliveries ... LIMIT 20`) e o worker processa o lote **em série**; as 4
workers só ajudam entre lotes. Por isso as N ações de UM event rodam uma atrás da outra — 5 comandos
de 2 s custaram 15 s, não 2,4 s. Para N ações pesadas no mesmo event, ou se aceita a fila, ou se
distribui em tópicos diferentes com eventos publicados em momentos distintos.

**O que não existe (e não vale inventar):** não há subscriber "publique no tópico X" nativo (é o
webhook para `/events/<topic>`), nem gatilho nativo event -> activity (é o webhook para
`/activities/<slug>/run`), nem fan-out por *lista* dentro de um payload. Três cuidados de contrato:
o retry do webhook de agenda **reexecuta** a atividade (não há idempotência entre event e
`runs_count`); a reemissão por `/events/<topic>` entrega o payload cru, sem `producer`/`fields`, então
quem depende de campo achatado precisa do command com `outputs`; e o event publicado por `outputs`
não tem retry, enquanto o command que o gerou tem.

**No stack hoje:** `download.queued` (bloco `anime`) tem **1** subscriber, o command
`transmission-add` — é exatamente o caso do pedido com N=1. Prefixar mais ações nele é acrescentar
entradas no mesmo array; a topologia é reconciliada no boot, então a mudança só vale com restart do
hub. Recomendação: efeito que age no mundo -> `command`; roteamento/agenda -> `webhook` para o
próprio hub, que custa 0-1 ms e não gasta container.

**Pendente:** decisão de quais ações entram em `download.queued` (e se alguma delas é a ativação do
sampler de progresso), deploy com restart do hub e prova no stack vivo em vez do demo.

### E31. SSE no lugar do polling do progresso de download — **estudado em 07/11/2026, sem adoção decidida (só como invalidação)**

**Pedido:** trocar o polling da verificação de progresso do download por SSE.

**O que já é SSE (medido no sandbox, 07/11/2026):** o *número* do progresso já chega por evento.
A api mantém UMA conexão `GET /stream?topic=download.progress` no hub para N abas e reemite com
`snapshot` para aba que chega tarde (`GET /api/v1/queue/stream`); o sampler `anime-download-progress`
só pergunta ao Transmission quando `download.progress` tem consumidor. Prova do gate: 20 s com o
stream aberto e a fila parada devolveram **1 frame `ready`, 140 B e zero RPC** ao cliente.

**O que continua polling:** a lista — `GET /api/v1/queue` a cada 3 s por aba visível. Medido com 12
linhas: **11,8 KB e 2–10 ms**, o que dá 1200 requisições e ~14 MB por hora por aba aberta.

**O que NÃO pode virar SSE:** a leitura do Transmission. O RPC 4.x é request/response puro
(`torrent-get`, `session-get`), sem assinatura nem callback de progresso; o gancho nativo só fala no
fim do download. O tick de 15 s é o piso da latência do número e SSE não muda a origem — esse ganho
já foi colhido (uma amostra serve N abas, e sem consumidor não há trabalho nenhum).

**Recomendação:** SSE como **invalidação**, não como segundo serializador. Um frame `queue` com a
marca de mudança (maior `updated_at`/contador) no stream que já existe; a web refaz
`GET /api/v1/queue` só quando a marca muda. Volume real medido: 55 transições em ~30 h de sandbox
(~1,8/h), então ~2 fetches/h no lugar de 1200 — 600x menos. Fallback: poll de 30 s enquanto o stream
estiver `down`. A lista continua vindo de uma rota só; mandar o array dentro da SSE duplicaria o
contrato e é o risco de divergência que o desenho atual evita.

**Risco e custo:** toda mutação da fila precisa emitir (grab, cancel, retry, import, swap e cancel do
vigia, refresh) — uma esquecida deixa a tela velha até o fallback/reconnect. Ponto único de
notificação no `QueueService` e teste que prove cada mutação. Estimativa: ~1 dia (api + web + testes).

**Veredito:** vale, mas metade do pedido já está entregue — os números são SSE desde a T24.1; o que
resta é a lista, e para ela SSE só compensa na forma de invalidação com fallback lento.

## Nota 2026-12-11 — mDNS gerenciado pelo hub (não mais avahi do host)

O caminho antigo de publicação de nomes de LAN foi retirado: saíram o `avahi-publish-subdomains`
do host, as variáveis `MDNS_NAMES`/`MDNS_SUFFIX*` e o `docker-compose.mdns.yml` do media-stack
(frente 20). O dono dos nomes agora é o **bloco `mdns` do `scripts/events.json`**, publicado pelo
**hub nervature** — a lista é fixa no config (`plex2`, `jellyfin2`, `sonarr3`, ...), com `domain`,
`address` e `refresh_secs`. As entradas de E10/E22 acima ficam como histórico do período em que o
avahi do host era o mecanismo; não descrevem o estado atual. O comentário de `nginx/nginx.conf`
que citava avahi foi atualizado para apontar o bloco do hub.
