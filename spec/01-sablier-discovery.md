# Spec 01 — inventário Sablier → fluxo efêmero do nerv

Leia `~/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Tipo: discovery, read-only. Não edite arquivos, não suba/derrube container, não commite.

## Contrato

Mapear tudo que ainda depende do Sablier no media-stack, para remover a flag/stack sem perder o scale-to-zero que o nerv já faz. O contexto medido: 0 containers Sablier, `SABLIER` ausente do `.env`, sem `nginx/nginx.sablier.conf`; anime2 já tem `anime-tracker` em `/ephemeral/services` (gate 9381, idle 900s); `nginx/nginx.conf:110` aponta `hub:9381`; com `ANIME=1` o seerr já é estacionado (`setup.sh:428-432`).

## Owner paths (somente leitura)

- `setup.sh` (flag/prompt SABLIER em ~199–272 e vizinhos)
- `docker-compose.sablier.yml`, `scripts/sablier-render-conf.py`, `docker-compose.nginx-conf.yml`
- `scripts/e2e-estado.sh`, `scripts/e2e-rerun.sh`, `scripts/e2e-sablier.sh`
- `README.md`, `.env.example`, `TODO.md`
- `docker-compose*.yml`, `scripts/*.sh`, `scripts/*.py` para grep de referências
- `/opt/stacks/anime2/**` somente leitura para confirmar o fluxo efêmero real

## Ban-list

- Nenhuma edição, nenhum container criado/destruído, nenhum push/merge.
- Não tocar `executor/scripts/pipeline-build.sh` nem `executor/scripts/pipeline-sync-stack.sh`.
- Não alterar `src` do nervature, mdns, gate SSE, chat, pipelines ou imagem dos hubs.

## Critério de aceite

1. Lista completa de referências ativas a `SABLIER`/`sablier` (arquivo:linha), separando config, compose, scripts, docs e testes.
2. Cadeia do `docker-compose.nginx-conf.yml` e como `nginx/nginx.sablier.conf` era gerado/consumido; provar que a geração não é mais usada.
3. Comportamento exato de `SABLIER=1` hoje (prompt, variável gravada, branches e efeitos) com `arquivo:linha`.
4. Como o fluxo efêmero do nerv cobre o caso do seerr/anime2 hoje: onde `ephemeral/services` é declarado, gate, idle e resposta "Starting..." — com arquivo:linha.
5. Plano de remoção em passos pequenos: arquivos a apagar/editar, ordem, e como cada passo é verificado (`bash -n`, compose config, grep sem referências, gate).
6. Prova ao vivo reproduzível do critério 3 do item: comando/URL que acorda o serviço efêmero, o que medir nos estados ativo e idle, e como contar containers antes/depois sem criar lixo.

## Formato de saída

Curto: inventário com `arquivo:linha`, cadeia do nginx-conf, comportamento de `SABLIER=1`, cobertura do nerv, plano numerado e roteiro da prova ao vivo.
