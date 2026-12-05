# Pipeline M1 (imagem externa) — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fazer o `anime2` atualizar o `anime-tracker` a partir da imagem publicada no GHCR, via cadeia de eventos captura → deploy, sem build e sem serviço residente novo.

**Architecture:** Uma activity publica `pipeline.requested`; um command `pipeline-capture` (sem socket) resolve o digest no registry e publica `pipeline.deployable`; o command `deploy` (com socket + `/stack`) faz `pull` e `up -d --no-deps` do serviço nomeado. Tudo é configuração/render do `media-stack`; o hub 1.13.1 não muda.

**Tech Stack:** Bash, jq, curl, Docker CLI/Compose, Python 3 (`events-render.py`), SQLite do hub para inspeção.

**Spec:** `docs/superpowers/specs/2026-12-05-pipeline-anime-tracker-design.md`

## Global Constraints

- Não alterar código do `event-hub`; usar o hub 1.13.1 já publicado.
- `DEPLOY_AUTO=0` mantém o `events.json` byte a byte igual ao de hoje.
- Deploy nunca roda sem serviço nomeado e nunca sem `--no-deps`.
- O token nunca aparece em stdout, stderr, `attempts.output` ou argv; pode aparecer no env do hub/executor (risco aceito no M1).
- Captura não recebe socket nem `/stack`; só o `deploy` recebe.
- Testes de shell seguem o estilo do repo (`executor/tests/*.test.sh`, sem framework, `ok -`/`FAIL -`, exit ≠ 0 no fim se falhar).
- Nomes, flags, tópicos e logs em inglês; comentários de setup/README no estilo do arquivo.
- Commit por tarefa com caminhos explícitos; nunca `git add -A`.

## Review Focus

- Registry responde 401/403 ou token expirado: captura tem que falhar alto (rc 1, stderr claro) e não publicar evento.
- Manifest multi-arch (`Content-Type` de index) vs single-arch: a captura lê o header `Docker-Content-Digest` do que o registry devolver para a tag; o deploy é quem decide de verdade pelo image id.
- Token vazando por `-u user:token` ou por `ps`: teste com curl stub que grava argv.
- Serviço com `build:` e `image:` de registry: `compose pull` não pode tentar build; deploy test cobre a chamada.
- Duas execuções sobrepostas: M1 não tem lock; a prova é sequencial (idempotência), a concorrência fica registrada como risco.

---

### Task 1: Contrato da cadeia no render

**Files:**
- Modify: `scripts/events.json` (bloco `deploy`, hoje em `deploy.poll`/`deploy-poll`)
- Modify: `scripts/events-render.py` (docstring e `COMMAND_SERVICE`)
- Create: `scripts/tests/test_events_render.py`

**Interfaces:**
- Consumes: `scripts/events-render.py <in> <out> --stack plex|jellyfin|headless [--with ...] [--anime] [--deploy]`
- Produces: tópicos `pipeline.requested` e `pipeline.deployable`; activity `pipeline-poll` (15 min, payload `{"pipeline":"anime-tracker","reason":"schedule"}`); subscriber `pipeline-capture` em `pipeline.requested` com `outputs=[{"kind":"event","topic":"pipeline.deployable"}]`; subscriber `deploy` em `pipeline.deployable` com `docker: true`.

- [ ] **Step 1: Escrever o teste que falha**

Criar `scripts/tests/test_events_render.py` com `unittest`, rodando o script real por `subprocess`:

```python
import json, pathlib, subprocess, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
RENDER = ROOT / "scripts" / "events-render.py"
BASE = ROOT / "scripts" / "events.json"

def render(src, dst, *args):
    subprocess.run(["python3", str(RENDER), str(src), str(dst), "--stack", "plex", *args],
                   cwd=ROOT, check=True, capture_output=True, text=True)
    return json.loads(pathlib.Path(dst).read_text())

class EventsRenderTest(unittest.TestCase):
    def test_without_deploy_flag_is_identical_to_file_without_block(self):
        data = json.loads(BASE.read_text())
        data.pop("deploy")
        with tempfile.TemporaryDirectory() as tmp:
            stripped = pathlib.Path(tmp) / "base.json"
            stripped.write_text(json.dumps(data))
            a = pathlib.Path(tmp) / "a.json"; b = pathlib.Path(tmp) / "b.json"
            render(stripped, a); render(BASE, b)
            self.assertEqual(a.read_bytes(), b.read_bytes())

    def test_deploy_renders_capture_and_deploy_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        topics = data["topics"]
        self.assertNotIn("deploy.poll", topics)
        self.assertEqual(
            [s["name"] for s in topics["pipeline.requested"]["subscribers"]],
            ["pipeline-capture"])
        self.assertEqual(
            [s["name"] for s in topics["pipeline.deployable"]["subscribers"]],
            ["deploy"])
        capture = topics["pipeline.requested"]["subscribers"][0]
        self.assertNotIn("docker", capture)
        self.assertEqual(capture["outputs"],
                         [{"kind": "event", "topic": "pipeline.deployable"}])
        deploy = topics["pipeline.deployable"]["subscribers"][0]
        self.assertTrue(deploy["docker"])
        activity = [a for a in data["activities"] if a["slug"] == "pipeline-poll"][0]
        self.assertEqual(activity["topic"], "pipeline.requested")
        self.assertEqual(activity["schedule"]["interval_minutes"], 15)
        self.assertEqual(activity["payload"],
                         {"pipeline": "anime-tracker", "reason": "schedule"})
        self.assertEqual(len(topics), 13)

    def test_headless_anime_flavor_keeps_the_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            subprocess.run(
                ["python3", str(RENDER), str(BASE), str(out), "--stack", "headless",
                 "--with", "anime-tracker", "--anime", "--without", "sonarr", "--deploy"],
                cwd=ROOT, check=True, capture_output=True, text=True)
            data = json.loads(out.read_text())
        self.assertIn("pipeline-capture", data["topics"]["pipeline.requested"]["subscribers"][0]["name"])
        self.assertIsNotNone([a for a in data["activities"] if a["slug"] == "pipeline-poll"])
```

- [ ] **Step 2: Rodar e ver falhar**

Run: `python3 -m unittest scripts/tests/test_events_render.py -v`
Expected: FAIL (não existe `pipeline.requested` / `pipeline-poll`).

- [ ] **Step 3: Trocar o bloco `deploy` em `scripts/events.json`**

Substituir o objeto atual (`deploy.poll` + activity `deploy-poll`) por:

```json
"deploy": {
  "topics": {
    "pipeline.requested": {
      "description": "Clock of the deploy pipeline: the activity `pipeline-poll` publishes here every 15 min",
      "subscribers": [
        {
          "name": "pipeline-capture",
          "kind": "command",
          "command": "pipeline-capture",
          "timeout_ms": 60000,
          "outputs": [{"kind": "event", "topic": "pipeline.deployable"}]
        }
      ]
    },
    "pipeline.deployable": {
      "description": "Captured artifact ready to deploy: the subscriber pulls the published image of one service and recreates only it",
      "subscribers": [
        {
          "name": "deploy",
          "kind": "command",
          "command": "deploy",
          "docker": true,
          "timeout_ms": 900000
        }
      ]
    }
  },
  "activities": [
    {
      "slug": "pipeline-poll",
      "name": "Pipeline poll",
      "topic": "pipeline.requested",
      "description": "Every 15 min: captures the published image digest and deploys the named service if it changed",
      "action": "publish_event",
      "payload": {"pipeline": "anime-tracker", "reason": "schedule"},
      "tags": ["deploy"],
      "schedule": {"kind": "interval", "interval_minutes": 15}
    }
  ]
}
```

- [ ] **Step 4: Mapear o command novo no render**

Em `scripts/events-render.py`, no `COMMAND_SERVICE`, adicionar:

```python
    # captura do pipeline: fala com o registry, nao com um servico do stack; mapeado para `hub`
    # (sempre presente) para o filtro por servico nunca dropar o command.
    "pipeline-capture": "hub",
```

E atualizar o docstring do bloco `deploy` (tópicos `pipeline.requested`/`pipeline.deployable`, activity `pipeline-poll`).

- [ ] **Step 5: Rodar e ver passar**

Run: `python3 -m unittest scripts/tests/test_events_render.py -v`
Expected: 3 testes PASS.

- [ ] **Step 6: Commit**

```bash
git add scripts/events.json scripts/events-render.py scripts/tests/test_events_render.py
git commit -m "feat(pipeline): render the capture -> deploy chain behind DEPLOY_AUTO"
```

---

### Task 2: `pipeline-capture` (digest no registry, sem socket)

**Files:**
- Create: `executor/scripts/pipeline-capture.sh` (executável)
- Create: `executor/tests/pipeline-capture.test.sh`
- Create: `executor/tests/fake-registry/server.py`

**Interfaces:**
- Consumes (env): `EVENT_HUB_EVENT_ID`, `PIPELINE_IMAGE`, `PIPELINE_NAME` (default `anime-tracker`), `DEPLOY_REGISTRY` (derivado da imagem quando vazio), `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN`, `PIPELINE_REGISTRY_URL` (default `https://<registry>`), `PIPELINE_CURL` (default `curl`).
- Produces (stdout): exatamente um objeto JSON `{"run_id","pipeline","stage":"capture","image","registry","digest","status":"found"}`; logs em stderr.
- Exit: `64` env inválido (sem imagem/run_id), `1` falha de auth/rede/parse.

- [ ] **Step 1: Criar o registry falso e o teste que falha**

`executor/tests/fake-registry/server.py`: `http.server` em `127.0.0.1:<porta>` (porta e arquivo de estado por argv). Rotas:
- `GET /token?...` → exige `Authorization: Basic <user:token>`; 401 sem ela; 200 `{"token":"test-bearer"}`.
- `HEAD /v2/<owner>/<repo>/manifests/<tag>` → exige `Authorization: Bearer test-bearer`; 200 com `Docker-Content-Digest: sha256:1111...` (64 hex) ou 401 quando o arquivo de estado pedir `fail=1`.
- grava cada request (método, path, headers relevantes) no arquivo de estado.

`executor/tests/pipeline-capture.test.sh` (estilo dos outros testes): sobe o servidor em porta livre, aponta `PIPELINE_REGISTRY_URL`, define `PIPELINE_CURL` como wrapper que grava `"$@"` num arquivo e chama o curl real, e cobre:
1. sucesso: JSON com `digest`, `image`, `registry=ghcr.io`, `pipeline`, `run_id` igual a `EVENT_HUB_EVENT_ID`, `stage=capture`.
2. sem `PIPELINE_IMAGE` → rc 64, stdout vazio.
3. credencial errada → rc 1, stdout vazio, stderr não vazio.
4. token não aparece no arquivo de argv do curl, nem em stdout/stderr.
5. a request de manifest levou `Accept` de index e de manifest.

- [ ] **Step 2: Rodar e ver falhar**

Run: `bash executor/tests/pipeline-capture.test.sh`
Expected: FAIL — `executor/scripts/pipeline-capture.sh` não existe.

- [ ] **Step 3: Implementar `pipeline-capture.sh`**

`#!/bin/bash`, `set -euo pipefail`. Fluxo:
1. Validar `PIPELINE_IMAGE` e `EVENT_HUB_EVENT_ID`; sem eles, mensagem no stderr e `exit 64`.
2. Parse da imagem: `registry` = parte antes da primeira `/` (ou `DEPLOY_REGISTRY`); `repo` = resto sem a tag; `tag` = depois do último `:` (default `latest`). Sem `/` na imagem → erro 64.
3. Token: montar config do curl **no stdin** (`printf 'user = "%s:%s"\nurl = "..."\nsilent\nshow-error\nfail\n' | "$PIPELINE_CURL" --config -`) e extrair `.token` com `jq -r`.
4. Manifest: `HEAD` na URL `/v2/<repo>/manifests/<tag>` com `header = "Authorization: Bearer <token>"` e `header = "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"`, também via `--config -`; ler `docker-content-digest` do stdout (case-insensitive).
5. Publicar com `jq -nc --arg ...` o objeto da interface; logs (`"capture: image=... digest=..."`) no stderr.
6. Nenhum `set -x`; nenhuma credencial em argv.

- [ ] **Step 4: Rodar e ver passar**

Run: `bash executor/tests/pipeline-capture.test.sh`
Expected: todos os casos `ok -`, exit 0.

- [ ] **Step 5: Commit**

```bash
git add executor/scripts/pipeline-capture.sh executor/tests/pipeline-capture.test.sh executor/tests/fake-registry/server.py
git commit -m "feat(pipeline): capture the published image digest without the docker socket"
```

---

### Task 3: login no `deploy.sh`

**Files:**
- Modify: `executor/scripts/deploy.sh:53-70` (bloco de validação/env) e antes do `compose pull`
- Create: `executor/tests/deploy.test.sh`

**Interfaces:**
- Consumes (novas): `DEPLOY_REGISTRY`, `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN`.
- Produces: mesmo contrato atual (`deploy: unchanged` / `deploy: recreated <id12>` / rc 64 / rc 1), com `docker login` antes do `pull` quando as duas variáveis existirem.

- [ ] **Step 1: Escrever o teste que falha**

`executor/tests/deploy.test.sh` com um `docker` falso em `PATH` que grava argv em log, lê stdin no `login`, mantém um arquivo de estado com container id e image ids, e responde:
- `compose ... ps -q <service>` → container do estado;
- `inspect --format {{.Image}} <id>` → image id do estado;
- `compose ... pull <service>` e `compose ... up -d --no-deps <service>` → registram no log; o `up` grava o "novo" image id.

Casos:
1. imagem igual antes/depois → rc 0, stdout exatamente `deploy: unchanged`.
2. imagem diferente após `up` → rc 0, stdout `deploy: recreated <12 hex>`.
3. ordem: `login` antes de `pull`, `pull` antes de `up`; todo `up` contém `--no-deps` e o serviço nomeado.
4. sem `DEPLOY_SERVICE` → rc 64, log do docker vazio.
5. senha lida do stdin: o token aparece no arquivo de stdin, nunca no log de argv.
6. sem `DEPLOY_REGISTRY_USER/TOKEN` → nenhum `login` e o fluxo segue.

- [ ] **Step 2: Rodar e ver falhar**

Run: `bash executor/tests/deploy.test.sh`
Expected: FAIL no caso de login/ordem (o script ainda não faz login).

- [ ] **Step 3: Implementar o login condicional**

Depois da validação de `PROJECT`/`SERVICE` e antes de `compose pull`:

```bash
if [ -n "${DEPLOY_REGISTRY_USER:-}" ] && [ -n "${DEPLOY_REGISTRY_TOKEN:-}" ]; then
  printf '%s' "$DEPLOY_REGISTRY_TOKEN" \
    | docker login "${DEPLOY_REGISTRY:?DEPLOY_REGISTRY required with credentials}" \
        --username "$DEPLOY_REGISTRY_USER" --password-stdin
fi
```

Manter todo o resto do script. Comentário no topo explicando que o login é efêmero (container descartável) e que o token vem por env.

- [ ] **Step 4: Rodar e ver passar**

Run: `bash executor/tests/deploy.test.sh`
Expected: todos `ok -`, exit 0.

- [ ] **Step 5: Commit**

```bash
git add executor/scripts/deploy.sh executor/tests/deploy.test.sh
git commit -m "feat(deploy): log in to the registry before pulling a private image"
```

---

### Task 4: ligar tudo no setup, compose e docs

**Files:**
- Modify: `setup.sh:361-374` (leitura de `DEPLOY_AUTO`), `setup.sh:594-598` (render), `setup.sh:696-713` (env do deploy), `setup.sh:935-941` (`DEPLOY_FILES`), `setup.sh:1378-1387` (heredoc do `.env`), `setup.sh:1426-1440` (máscara do print)
- Modify: `docker-compose.hub.yml:60-80` (`--executor-env`) e `:125-136` (`environment`)
- Modify: `executor/README.md` (tabela de commands/variáveis)
- Modify: `TODO.md` (status do marco)

**Interfaces:**
- Consumes: tópicos, commands e env das Tasks 1–3.
- Produces: `DEPLOY_AUTO=1` renderiza a cadeia; `.env` com `PIPELINE_IMAGE`, `DEPLOY_REGISTRY`, `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN`; hub recebe os quatro por `--executor-env`.

- [ ] **Step 1: Derivar as novas variáveis no setup**

Depois de `DEPLOY_FILES` (`setup.sh:935-941`):

```bash
# pipeline (DEPLOY_AUTO=1): a captura usa a MESMA imagem publicada que o deploy puxa. Registry
# sai da propria referencia (ghcr.io/owner/img:tag -> ghcr.io); imagem local (sem "/") e' erro
# explicito quando o pipeline esta ligado. Credenciais sao opcionais: registry publico nao usa.
if [ -z "${PIPELINE_IMAGE:-}" ] && [ -f .env ]; then
  PIPELINE_IMAGE="$(sed -n 's/^PIPELINE_IMAGE=//p' .env | head -1)"
fi
PIPELINE_IMAGE="${PIPELINE_IMAGE:-$ANIME_IMAGE}"
if [ -z "${DEPLOY_REGISTRY:-}" ] && [ -f .env ]; then
  DEPLOY_REGISTRY="$(sed -n 's/^DEPLOY_REGISTRY=//p' .env | head -1)"
fi
if [ -z "${DEPLOY_REGISTRY:-}" ]; then
  case "$PIPELINE_IMAGE" in
    */*) DEPLOY_REGISTRY="${PIPELINE_IMAGE%%/*}" ;;
    *) DEPLOY_REGISTRY="" ;;
  esac
fi
if [ -z "${DEPLOY_REGISTRY_USER:-}" ] && [ -f .env ]; then
  DEPLOY_REGISTRY_USER="$(sed -n 's/^DEPLOY_REGISTRY_USER=//p' .env | head -1)"
fi
if [ -z "${DEPLOY_REGISTRY_TOKEN:-}" ] && [ -f .env ]; then
  DEPLOY_REGISTRY_TOKEN="$(sed -n 's/^DEPLOY_REGISTRY_TOKEN=//p' .env | head -1)"
fi
if [ "$DEPLOY_AUTO" = "1" ] && [ -z "$DEPLOY_REGISTRY" ]; then
  echo "!! DEPLOY_AUTO=1 exige PIPELINE_IMAGE de registry (com '/'); recebido '$PIPELINE_IMAGE'." >&2
  exit 1
fi
export PIPELINE_IMAGE DEPLOY_REGISTRY DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN
```

- [ ] **Step 2: Gravar no `.env` e mascarar**

No heredoc do `.env` (junto de `DEPLOY_*`):

```
PIPELINE_IMAGE=$PIPELINE_IMAGE
DEPLOY_REGISTRY=$DEPLOY_REGISTRY
DEPLOY_REGISTRY_USER=$DEPLOY_REGISTRY_USER
DEPLOY_REGISTRY_TOKEN=$DEPLOY_REGISTRY_TOKEN
```

No `sed` do print do `.env`, adicionar `-e 's/^DEPLOY_REGISTRY_TOKEN=.*/DEPLOY_REGISTRY_TOKEN=<oculto>/'`.

- [ ] **Step 3: Repassar ao executor**

Em `docker-compose.hub.yml`, na lista de `command:` após `DEPLOY_FILES`:

```yaml
              "--executor-env", "PIPELINE_IMAGE",
              "--executor-env", "DEPLOY_REGISTRY",
              "--executor-env", "DEPLOY_REGISTRY_USER",
              "--executor-env", "DEPLOY_REGISTRY_TOKEN"
```

Em `environment:`, junto de `DEPLOY_FILES`:

```yaml
      - PIPELINE_IMAGE=${PIPELINE_IMAGE:-}
      - DEPLOY_REGISTRY=${DEPLOY_REGISTRY:-}
      - DEPLOY_REGISTRY_USER=${DEPLOY_REGISTRY_USER:-}
      - DEPLOY_REGISTRY_TOKEN=${DEPLOY_REGISTRY_TOKEN:-}
```

- [ ] **Step 4: Atualizar comentários e README**

- `setup.sh`: comentários dos blocos citados passam de `deploy-poll`/`deploy.poll` para `pipeline-poll`/`pipeline.requested`.
- `executor/README.md`: linha do `deploy` passa a citar `pipeline.deployable`/`pipeline-poll` e as novas env de registry; nova linha `pipeline-capture` com env `PIPELINE_IMAGE`, `PIPELINE_NAME`, `DEPLOY_REGISTRY*`.

- [ ] **Step 5: Verificar sintaxe e config**

Run: `bash -n setup.sh` → sem saída.
Run: `bash -n executor/scripts/pipeline-capture.sh` e `bash -n executor/scripts/deploy.sh` → sem saída.
Run: `python3 scripts/events-render.py scripts/events.json /tmp/out.json --stack headless --with anime-tracker --anime --without sonarr --deploy` → exit 0; `jq '.topics | keys' /tmp/out.json` mostra `pipeline.requested` e `pipeline.deployable`.
Run: `DEPLOY_AUTO=1 docker compose -f docker-compose.hub.yml config` → exit 0; a saída contém `PIPELINE_IMAGE`, `DEPLOY_REGISTRY`, `DEPLOY_REGISTRY_USER`, `DEPLOY_REGISTRY_TOKEN` em `--executor-env`.
Run: `grep -q 'DEPLOY_REGISTRY_TOKEN=<oculto>' setup.sh` → exit 0.

- [ ] **Step 6: Atualizar `TODO.md`**

Marcar como feitas as Tasks 1–4 e deixar a 5 pendente.

- [ ] **Step 7: Commit**

```bash
git add setup.sh docker-compose.hub.yml executor/README.md TODO.md
git commit -m "feat(pipeline): wire the capture stage into DEPLOY_AUTO"
```

---

### Task 5: ligar no anime2 e provar

**Files:**
- Modify (host, fora do repo): `/opt/stacks/anime2/.env`
- No repo change

**Interfaces:**
- Consumes: tudo das Tasks 1–4.
- Produces: stack `anime2` rodando a cadeia; prova `unchanged` sem tocar nos outros containers.

- [ ] **Step 0: Sincronizar os arquivos revisados no stack**

O diretório `/opt/stacks/anime2` é um clone antigo do repo, com modificações locais não commitadas em
`executor/scripts/anime-download-progress.sh`, `executor/scripts/lib/anime-filter.jq` e
`executor/scripts/transmission-add.sh`. Copiar **só** os arquivos desta feature, nunca o repo inteiro,
e nunca tocar nos três arquivos acima:

```bash
SRC=/home/ravi/projects/media-stack-wt/m1
DST=/opt/stacks/anime2
for f in setup.sh docker-compose.hub.yml scripts/events.json scripts/events-render.py \
         executor/Dockerfile executor/scripts/pipeline-capture.sh executor/scripts/deploy.sh \
         executor/README.md TODO.md; do
  cp "$SRC/$f" "$DST/$f"
done
chmod +x "$DST/executor/scripts/pipeline-capture.sh"
bash -n "$DST/setup.sh"
git -C "$DST" status --short   # deve listar só os arquivos desta feature + os 3 locais já modificados
```

- [ ] **Step 1: Registrar o estado de partida**

Run:
```bash
docker inspect anime2-anime-tracker --format '{{.Image}} {{.Created}}'
docker ps --format '{{.Names}} {{.CreatedAt}}' | grep '^anime2-' | sort
```
Guardar as saídas para comparar no fim.

- [ ] **Step 2: Rodar o setup com o pipeline ligado**

Run (na pasta do stack; o token pode vir do `~/.docker/config.json` ou de um PAT novo):
```bash
cd /opt/stacks/anime2
ANIME_IMAGE=ghcr.io/ravileal/anime-tracker-api:latest \
HUB_IMAGE=event-hub:local \
DEPLOY_AUTO=1 DEPLOY_SERVICE=anime-tracker \
PIPELINE_IMAGE=ghcr.io/ravileal/anime-tracker-api:latest \
DEPLOY_REGISTRY=ghcr.io DEPLOY_REGISTRY_USER=ravileal \
DEPLOY_REGISTRY_TOKEN='<PAT read:packages>' \
bash setup.sh
```
Expected: exit 0; `.env` com as quatro chaves; `events.json` com `pipeline.requested`/`pipeline.deployable`; hub recriado.

O PAT pode ser um novo `read:packages` ou o que já está salvo em `~/.docker/config.json` (extraia para uma
variável sem imprimir: `AUTH=$(jq -r '.auths["ghcr.io"].auth' ~/.docker/config.json)` e decodifique em
`DEPLOY_REGISTRY_USER`/`DEPLOY_REGISTRY_TOKEN`). O setup grava o token no `.env` e o mascara no print.

- [ ] **Step 3: Acionar a activity uma vez**

Run:
```bash
docker exec anime2-hub curl -fsS -X POST http://127.0.0.1:8095/activities/pipeline-poll/run
```
Expected: 200/202 com a activity; `docker logs anime2-hub --since 2m | grep -E 'pipeline-capture|pipeline\.deployable|deploy:'` mostra a captura e o `deploy: unchanged` (a imagem já é a corrente).

- [ ] **Step 4: Provar idempotência e isolamento**

Run:
```bash
docker exec anime2-hub curl -fsS -X POST http://127.0.0.1:8095/activities/pipeline-poll/run
docker inspect anime2-anime-tracker --format '{{.Image}} {{.Created}}'
docker ps --format '{{.Names}} {{.CreatedAt}}' | grep '^anime2-' | sort
```
Expected: segundo run também `unchanged`; `Created` do anime-tracker e dos demais containers igual ao Step 1.

- [ ] **Step 5: (opcional, quando houver push novo) provar `recreated`**

Depois que o CI publicar uma imagem nova (ex.: push dos 3 commits locais do anime-tracker), acionar a activity de novo; Expected: `deploy: recreated <id12>` e só o `anime2-anime-tracker` com `CreatedAt` novo.

- [ ] **Step 6: Atualizar `TODO.md` e commitar**

Marcar Task 5, registrar as saídas dos Steps 3–5 no `TODO.md` (uma linha cada) e:

```bash
git add TODO.md
git commit -m "chore(pipeline): record the anime2 rollout proof"
```

---

## Self-Review

- **Cobertura do spec:** cadeia (Task 1), captura sem socket (Task 2), login/deploy (Task 3), setup/compose/env/docs (Task 4), operação/provas (Task 5). Não-objetivos não entram.
- **Contrato:** tópicos, payloads, commands e env das Tasks 1–3 batem com o spec; `run_id` é `EVENT_HUB_EVENT_ID` (Task 2).
- **Riscos:** token global aceito e documentado; sem lock no M1; `:latest` deliberado.
