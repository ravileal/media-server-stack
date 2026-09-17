# BACKLOG — sistema de mídia (media-stack + webhook-bus)

Fila única de trabalho aberto do sistema: stack (`~/projects/media-stack`), hub
(`~/projects/webhook-bus`) e a integração entre os dois.

## Como usar

- **Item tratado** → mover para **Feito** (com a data), ou apagar direto se não valer histórico.
- **Item novo** → acrescentar na seção de prioridade correspondente, com evidência.
- **Prioridade** é por impacto medido, não por esforço: P0 = quebrado agora, P1 = funciona
  com furo conhecido, P2 = higiene/alcance, Estudo = pesquisa sem compromisso.
- Cada item diz **onde vive** (repo/path), **o sintoma observado** e **o que o fix parece ser**.
- Itens de estudo **não** têm compromisso de implementação — são perguntas a responder antes.

---

## P0 — quebrado agora

### 1. A imagem `bus-executor:local` não é construída pelo setup
- **Onde**: `media-stack/setup.sh` (ausente) + `media-stack/executor/` (existe) + hub `--executor-image`
- **Sintoma**: **20 entregas em `permanent_failure`** — 7 `jellyfin-refresh`, 5 `prioritize-episodes`,
  5 `progressive-import`, 3 `license-br`. Erro: `docker create: Docker responded with status code 404:
  No such image: bus-executor:local`.
- **Impacto**: **os 4 comandos do hub estão mortos** — refresh da biblioteca, licença BR, prioridade
  de episódios e import progressivo. Não é um recurso: é toda a camada de ações.
- **Causa**: o `executor/` tem Dockerfile, `runner.py` e os 5 scripts, mas **ninguém constrói a
  imagem** (`grep executor setup.sh` = vazio). Foi construída à mão uma vez e saiu do host (prune).
- **Fix proposto**: `setup.sh` constrói a imagem no mesmo padrão dos outros serviços
  (`docker build -t bus-executor:local executor/`), e o **hub falha no boot** se a imagem não
  existir — hoje ele sobe e só descobre no primeiro comando, quando o evento já foi perdido.

### 2. `progressive-import` está no tópico errado
- **Onde**: `media-stack/scripts/events.json` (rotas) + `executor/scripts/progressive-import.sh`
- **Sintoma**: o script assina `media.imported`, mas foi escrito para o **evento On Grab** do Sonarr
  (o cabeçalho dele diz isso). `media.imported` só dispara **depois** de um import acontecer →
  o watcher nasce tarde e encontra a fila vazia.
- **Rotas hoje**: `Grab -> ['episode.priority']` (só `prioritize-episodes`);
  `media.imported -> ['translator', 'progressive-import', 'jellyfin-refresh']`.
- **Impacto**: é exatamente o caso "quero o EP 1 sem esperar o pack inteiro" — o mecanismo existe
  mas nunca roda no momento certo.
- **Fix proposto**: rotear `Grab` também para o `progressive-import` (seja no tópico
  `episode.priority`, seja num tópico próprio tipo `episode.grabbed`). Decide nome depois.

---

## P1 — funciona, mas com furo conhecido

### 3. `ManualImport` não emite o evento de Download
- **Onde**: comportamento do Sonarr + quem importa por essa via
- **Sintoma**: import feito por `ManualImport` (API, ou arquivo largado na biblioteca) **nunca**
  dispara o webhook. O episódio entra só com `eng` e o tradutor não fica sabendo.
- **Impacto**: todo import manual (e todo import progressivo, ver item 2) fica sem tradução.
  Caso real: Kijin E24 — na biblioteca só em inglês.
- **Fix proposto**: o importador publica o evento ele mesmo no hub (mesmo mecanismo dos outros,
  nada paralelo). Fecha o furo e torna o item 2 realmente útil.

### 4. Upgrade de release descarta tradução pronta
- **Onde**: quality profile do Sonarr (preferência por MultiSub)
- **Sintoma**: EP EN-only chega → tradutor traduz (~30s) → minutos depois o RSS pega o MultiSub
  "melhor" → Sonarr troca e **apaga o arquivo traduzido**.
- **Impacto**: desperdício de CPU, não de legenda (o MultiSub já vem com `por`). O sistema acerta
  no fim; só joga trabalho fora no meio.
- **Fix proposto**: *custom format* preferindo MultiSub (pega direto o que já tem PT-BR), ou aceitar
  como está e registrar que o tradutor é o **fallback**.
- **Já mitigado em parte**: o race do `mv` foi corrigido (`1e5a5af`) — não ressuscita mais arquivo
  fantasma nem deixa tmp órfão.

---

## P2 — higiene e alcance

### 5. Quatro scripts legados com nome em PT, sem uso
- **Onde**: `media-stack/scripts/` — `sonarr-import-progressivo.sh`, `sonarr-prioriza-eps.sh`,
  `sonarr-licenca-br.sh`, `ptbr-subs-notify.sh`
- **Sintoma**: referências = **nenhuma** (verificado). As versões em inglês já vivem em
  `executor/scripts/`.
- **Fix**: deletar (ou mover para `docs/legacy/` se quiser histórico).

### 6. Match de título falha em catálogo antigo
- **Onde**: indexer Nyaa no Sonarr
- **Sintoma**: o Sonarr busca pelo título do TVDB (`Sword of the Demon Hunter: Kijin Gentosho`);
  os releases usam romaji (`Kijin Gentoushou`). Uma letra de diferença → nenhum resultado.
- **Impacto**: só entra no fluxo automático o que está nos uploads recentes (RSS). Catálogo antigo
  não é alcançável sem grab manual.
- **Fix proposto**: Prowlarr (entende alias) ou títulos alternativos por série.

### 7. Resíduos do teste de 17/09
- Kijin E24 na biblioteca sem PT-BR (import manual) — decidir se traduz, remove ou deixa.
- 2 arquivos órfãos em `/downloads` (o import não limpa a origem).
- Arquivo traduzido ficou com dono `root` (uid do container do Sonarr) — **conferir se acontece no prod**.

### 8. Literalismo residual em comentários e docs
- Frases que passaram pelo mapa palavra-a-palavra (`table carregada of /data/events.json`).
- Não afeta execução. Passada de polimento quando sobrar tempo.

---

## Estudos (pesquisa antes de decidir)

### E1. Tradutor efêmero
Como o `translator` pode deixar de ser serviço residente: **Sablier** (escala para zero, como o
jellyseerr) ou **execução por comando** no container efêmero, em vez de API sempre de pé.
Medir: latência de cold start vs. os 10,4 MiB ociosos e o pico de 128 MiB durante tradução.

### E2. Scripts do Sonarr como comandos efêmeros
Hoje ainda há scripts do lado do Sonarr. Estudar como transformá-los em **comandos** no mesmo padrão
dos outros (executor descartável), eliminando a última superfície de script em container de serviço.
Invariante do user: **zero script em container de serviço**.

### E3. Config JSON refletida online (sem reiniciar o hub)
Hoje o `events.json` é lido **uma vez no boot**; mudança exige restart. Estudar hot reload
(observar o arquivo, ou recarregar por endpoint), mantendo a validação que hoje recusa subir com
tópico inexistente, e o reconcile aditivo que nunca remove.

### E4. Módulo Proxy no hub
Ampliar o escopo do hub para incluir um **proxy** que permita rastrear e logar as interações que
passam por ele. Definir escopo: só HTTP da LAN? só os serviços da stack? impacto em latência?
Comparar com o nginx que já faz parte do caminho.

### E5. VPN plugável (WARP padrão, outras opcionais)
Suporte a config de VPN além do WARP: aceitar configs de WireGuard ou de outros provedores
(o user citou "Blueturn"), com o setup deixando escolher entre **WARP (padrão)** e uma **customizada**.
Encaixa no que já foi preparado: o dependente só conhece "algo que se declare saudável"
(`depends_on: service_healthy`), então trocar o proxy = trocar 1 serviço + o mesmo healthcheck.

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

---

## Feito (histórico recente — pode remover daqui quando perder valor)

- **17/09/2026 — `1e5a5af`** · `translate-episode.sh` aborta (rc=2 "pulado") se o Sonarr substituir
  o arquivo durante a tradução; trap de EXIT limpa o `.translate.tmp.mkv` (vazamento de 965 MB que
  já existia). Verificado com regressão determinística.
- **17/09/2026 — `157b48b`** · chaves do assinante no `events.json` em inglês (`kind`/`max_attempts`):
  o hub ignorava `tipo` e, na reconciliação, gravava a **url como nula** → entregas em falha
  permanente e o tradutor nunca chamado.
- **17/09/2026 — `05104b3`** · tópicos em inglês (`media.imported`, `episode.priority`,
  `series.removed`, `file.removed`, `file.renamed`, `subtitle.status`, `unclassified`), banco do hub
  recriado pela reconciliação, quality profiles renomeados (`CR default`, `Generic`).
- **17/09/2026** · fluxo ponta a ponta validado **automático**: Sonarr pega o release → importa →
  evento → hub → tradutor → faixa `por`/PT-BR em 29s (pico de 128 MiB de RAM).
- **17/09/2026 — `1c82927`** · Sablier validado no e2e (escala para zero do jellyseerr).
- **16/09/2026 — `037c2f2`** · QA do tradutor só avalia diálogo, limpa tags HTML e traduz por frase;
  E12 do Mushoku passou a injetar PT-BR.
