# TASK — o pack inteiro baixou mesmo com `narrow_to_episodes: true`

Owner: `executor/` (image `hub-executor`). Nada fora daqui.

## Sintoma medido (sandbox do anime-tracker, 05/11/2026)

O anime-tracker publicou `download.queued` para **um episódio**:

```jsonc
{"download_id":"c92b48a4-3ad4-4e5c-ae02-8bfa0166ef0f",
 "info_hash":"4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c",
 "title":"[Vanilla] Yagate Kimi ni Naru | Bloom Into You Season 1 (BD 1080p HEVC x265 10-bit FLAC) [Dual-Audio]",
 "magnet":"magnet:?xt=urn:btih:4e211b4783d3b9cf9ee2cf9be5acedcf2f62fd6c",   // sem `tr=`, sem torrent_url
 "season":1, "episodes":[1], "narrow_to_episodes":true}
```

O `transmission-add` **saiu 0** e o cliente ficou com os 15 arquivos queridos:

| onde | o que mostra |
|---|---|
| `attempts` id 1496 (delivery 1367) | `exit_code=0`, `ms=41141`, output de 2 013 chars |
| o output | `added: "4e21…" (4e21…)` e **18 linhas** `handshake: got session id on 409, retrying (attempt 2)`, nenhuma linha `selected:` |
| Transmission (id 98) no momento | 15 arquivos, **15 wanted**, 46,87 % baixado quando o usuário cancelou |
| outro delivery (pack SAO) | imprimiu `selected: 7 of 161` — o caminho de seleção **funciona** |

## Causa raiz

Três defeitos somados, nenhum deles visível no exit code:

1. **O `X-Transmission-Session-Id` nunca era cacheado.** `rpc` é chamado por command substitution
   (`resp=$(rpc …)`), então `TR_SID=$(awk …)` rodava **dentro do subshell** e morria com ele: a
   cada chamada o script refazia o 409 + retry. 18 linhas de handshake = uma por poll, e o
   `attempts.output` (cortado pelo hub) ficou só disto.
2. **`paused: true` + magnet = metadados impossíveis.** O narrowing adicionava o torrent pausado
   e esperava a lista de arquivos, mas **torrent parado não anuncia nem troca metadados**. Medido
   num cliente descartável, mesmo magnet e mesmo tracker: parado por 36 s = **0 peers / 0
   files**; o **mesmo** torrent iniciado = metadados em **6 s**. Como o magnet desse release não
   tem `tr=` (só DHT), os 40 s de `TRANSMISSION_ADD_METADATA_TIMEOUT` nunca podiam dar certo.
3. **O timeout virava sucesso silencioso.** `metadata-timeout: … adding the whole torrent`
   seguido de `torrent-start` e `exit 0`. O contrato "narrowing aplicado ou pulado com segurança"
   entregava o pack inteiro — o usuário só descobria pelo download.

O matcher **não** era o problema: sobre os nomes reais do pack (`Extras/… Creditless OP`,
`… - S01E01 - (BD 1080p HEVC FLAC) [Dual-Audio] [E767FFBE].mkv`) ele devolve `[2]` para o
episódio 1 e `[]` para os extras.

## Correção

- **Sessão RPC em file** (`$WORK_DIR/session-id`): um handshake por run, reusado em todas as
  chamadas até um 409 invalidar. O log deixou de ser inundado e o tempo é gasto nos metadados.
- **Start só para os metadados**: com `narrow_to_episodes: true` o add continua `paused: true`;
  o script então **inicia** o torrent (única forma de receber a lista de um magnet), aplica
  `torrent-set` no primeiro poll em que a lista aparece (~1 s de janela) e deixa rodando.
- **Aplica ou falha alto**: `metadata-unavailable`, `no-file` (com a lista de arquivos que viu) e
  `rpc-error` deixam o torrent **PAUSADO** (`left-paused: <hash>`) e saem com **exit 3**; o hub
  retenta e o caminho `already-added` reaplica a seleção (nunca pula o narrowing).
- **Trap de saída**: se o processo morrer entre o start e o `torrent-set` (kill do `timeout`,
  erro de RPC), o `EXIT` trap para o torrent (`guard: <hash> left paused`).
- **`NARROW_DRY_RUN=1`**: diagnóstico ao vivo sem nenhum RPC que muda o cliente.
- Contrato de `narrow_to_episodes: false` intacto (add e start, sem seleção) e união do segundo
  episódio intacta (`files-wanted` = atual ∪ novo).

Cadeia de tempo: `TRANSMISSION_ADD_METADATA_TIMEOUT` (40 s) < hard cap do script (100 s) <
`timeout_ms` do subscriber (120 s) — inalterada, agora documentada no header do script.

## Testes (`executor/tests/`)

`transmission-add.test.sh` (novo, 37 checks) roda o script de verdade com um curl falso
(`tests/fake-transmission/curl`, que fala 409/handshake e serve respostas por método) e cobre:
handshake único, seleção no add, seleção no `already-added`, retry que recebe os metadados e
seleciona, timeout → pausado + exit 3, `no-file` → pausado + lista no log + exit 3, extras nunca
casando, `narrow_to_episodes=false`, união `[2]`+`[2,3]` e dry-run sem `torrent-set`/`start`/`stop`.

`episode-files.test.sh` ganhou 4 casos com os nomes reais do pack (extras na frente): 13/13 ok.

**Os mesmos testes contra o script anterior falham em 14 dos 37 checks** — inclusive
"handshake acontece uma vez", "timeout sai != 0" e "torrent fica pausado".

## Prova ao vivo (05/11/2026)

Cliente descartável (`packnarrow-probe`, Transmission linuxserver, porta 8499, removido no fim);
`.torrent` de fixture com 3 arquivos (`Show - S01E01`, `Show - S01E02`, `Extras/… Creditless OP`)
e, para o caso do magnet, o hash real do Bloom Into You.

```
$ EVENT_HUB_EVENT='{"info_hash":"41828b91…","torrent_url":"/tmp/show-pack.torrent","season":1,
  "episodes":[1],"narrow_to_episodes":true}' TRANSMISSION_URL=http://127.0.0.1:8499/transmission/rpc \
  bash executor/scripts/transmission-add.sh
added: "Show Pack" (41828b91…)
selected: 1 of 3 files (episodes 1) name="Show Pack"
started: 41828b91… (narrowing applied)
exit=0        → cliente: wanted=[0], os 3 arquivos presentes
```

| caso | resultado |
|---|---|
| segundo episódio do mesmo pack (already-added) | `selected: 2 of 3 files (episodes 2)`, `wanted=[0,1]`, exit 0 |
| pack sem episódio (`Show Movie`) | `narrow-failed: no-file` + lista, `left-paused:`, **exit 3**, `status=0` (parado), seleção intocada |
| magnet que nunca recebe metadados (12 s) | `narrow-failed: metadata-unavailable`, `left-paused:`, **exit 3**, `status=0` |
| magnet real com metadados já no cliente | `already-added` → `started … (metadata)` → `selected: 1 of 15 files (episodes 1)` |

**Dry-run contra o torrent do usuário** (sandbox `127.0.0.1:8491`, hash `4e211b47…`, o pack que
baixou inteiro), só leitura:

```
already-added: "Bloom Into You …" (4e211b47…)
dry-run: would set files-wanted=[2] files-unwanted=[0,1,3,4,5,6,7,8,9,10,11,12,13,14]
selected: 1 of 15 files (episodes 1) name="Bloom Into You …"
exit=0
```

Antes e depois: `wanted=15`, `status=0`, `percentDone=0.4687` — **estado do cliente idêntico**
(o run não escreveu nada).

## O que continua não provado

- Não rodei o caminho **real** (sem dry-run) contra o torrent do usuário: isso voltaria a baixar
  o EP1 e mexeria no estado dele. A prova do caminho de escrita é o cliente descartável.
- O primeiro `torrent-add` de um magnet ainda paga a janela de ~1 s entre o start e o
  `torrent-set`; peças pedidas nesse intervalo podem baixar alguns MB antes de ficarem
  indesejadas. Não medi o tamanho dessa janela num swarm real.
- `exit 3` faz o hub retentar para sempre um pack em que **nenhum** arquivo nomeia o episódio
  (o subscriber `transmission-add` não declara `max_attempts`). É o comportamento pedido — o
  delivery fica visivelmente falhando em vez de "sucesso" com o pack inteiro —, mas é ruído
  caso apareça um release com nomes fora do padrão.
- `transmission-select-files` tem o mesmo defeito de sessão não cacheada (cada chamada refaz o
  409). Não foi tocado aqui; o custo lá é só log/round-trip, porque aquele script não espera
  metadados.
