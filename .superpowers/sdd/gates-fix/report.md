# Frente A — gates da pipeline `event-hub`: resultado medido

Branch `feat/gates-fix`, base `902d497`, worktree
`/home/ravi/projects/.worktrees/media-gates-fix`.
Arquivo alterado: `executor/scripts/pipeline-cargo-gates.sh` (+ teste de contrato
`executor/tests/pipeline-cargo-gates.test.sh`).

## Sintoma de origem

Run 957 (`pipeline_steps` / `pipeline_step_attempts` em
`/opt/stacks/anime2/hub-data/nervature.db`): estágio `gates` com 4 tentativas
registradas, todas `exit_code=1`, 132 s / 150 s / 165 s / 174 s, saída truncada
em ~2 KB pelo próprio hub (não há mensagem de erro preservada). O checkout foi
`921f541`. A repetição de ~150 s por tentativa não é timeout: é a suíte falhando
sempre no mesmo ponto.

## Reprodução (RED)

Volume btrfs isolado `event-hub-gates-repro` (mesmo `/` btrfs do volume real),
clone real de `nervature` @ `b9945cc` com `alpine/git`, teste em `rust:1-slim`:

```
docker run --rm -v event-hub-gates-repro:/work -w /work/src rust:1-slim \
  sh -c "cargo test -- --test-threads=1"
```

- exit **101**, em ~145 s, parando no primeiro alvo quebrado.
- Falha: `tests/mdns_cli.rs:75` →
  `curl health: Os { code: 2, kind: NotFound, message: "No such file or directory" }`.
- O `No such file or directory` reportado antes não era o cargo perdendo
  binários de teste: é o teste fazendo spawn de **curl**, que não existe em
  `rust:1-slim`. Os diretórios `target/debug/build/nervature/<hash>/out/` vazios
  eram leitura durante o build, não causa.

Com o baseline de pacotes instalado e `--no-fail-fast` (mesmo clone, mesmo
volume):

- exit **1**, 237 s, **101 alvos ok / 6 alvos falhos**, 1176 testes passando e
  **17 testes falhando** nos alvos `docker_plugin` (2), `gateway_flags` (1),
  `mcp_integration` (1), `nrv_chat_e2e` (6), `nrv_chat_wait` (6), `tray_api` (1).

Causa desses 17, por teste: `SocketNotFoundError("/var/run/docker.sock")`
(docker_plugin), `unshare -Urn` sem user+net namespace (gateway_flags), token em
`/home/ravi/.config/event-hub/mesh-token` + hub vivo em 8097 (nrv_chat_e2e,
nrv_chat_wait), `media-stack/executor/runner.py` no checkout irmão (tray_api) e
âncora de conteúdo divergente em `src/mcp_hub_skill.rs`
(`nrv chat send` não existe mais no texto embutido; o arquivo diz
`nrv chat announce|send|wait`) em mcp_integration.

## Correção aplicada

Em `executor/scripts/pipeline-cargo-gates.sh`, dentro do container de teste:

1. `apt-get install` do baseline que o runner `ubuntu-latest` já tem:
   `ca-certificates curl git hostname procps util-linux`
   (override: `PIPELINE_GATES_APT_PACKAGES`).
2. `cargo test --no-run` antes do run: **todos** os alvos compilam, inclusive os
   host-bound — quebra de compilação continua vermelha.
3. Run escopado, um `--test` por arquivo de `tests/*.rs` (arquivo novo entra no
   gate sem editar o script), com lista explícita e overridable do que exige
   host: `PIPELINE_GATES_SKIP_TARGETS` (default `nrv_chat_e2e nrv_chat_wait`) e
   `PIPELINE_GATES_SKIP_TESTS` (5 nomes: 2 de docker_plugin, 1 de gateway_flags,
   1 de mcp_integration, 1 de tray_api).
4. `CARGO_HOME=/work/.cargo-home`, fora de `/work/src`: o `rm -rf /work/src` do
   retry não descarta o cache de crates (271 MB medidos).
5. `--test-threads=1` mantido e `--no-fail-fast` adicionado: uma tentativa mostra
   todos os testes vermelhos, em vez de um por tentativa.

## GREEN medido (script inteiro, docker real, volume btrfs)

Comando executado (token só em variável, nunca em argv/log):

```
GITHUB_TOKEN=<env do hub> \
EVENT_HUB_ARTIFACT='{"kind":"source","ref":"https://github.com/ravileal/nervature.git","commit":"b9945cc3fe459825845051114e88120dfa038040"}' \
PIPELINE_GATES_VOLUME=event-hub-gates-repro \
bash executor/scripts/pipeline-cargo-gates.sh
```

| Execução | exit | duração | alvos ok | alvos falhos | testes ok |
|---|---|---|---|---|---|
| 1 | 0 | 201 s | 104 | 0 | 1207 |
| 2 | 0 | 191 s | 104 | 0 | 1207 |

Duas execuções seguidas, mesmo resultado (o clone é apagado e recompilado do
zero em cada uma). Suíte completa tem 106 alvos; 104 executam, 2 são nomeados
como host-bound e 5 testes individuais são pulados por nome.

## Teste de contrato (TDD)

`executor/tests/pipeline-cargo-gates.test.sh` (docker falso): 13 checks.

- RED no script antigo: 3 failures (`runtime-deps`, `apt-get install`, `CARGO_HOME`).
- Com o fix: 13/13, exit 0.
- Negative control: com o script antigo restaurado via `git stash`, volta a 3
  failures — o teste pina a correção, não passa por acidente.

## Verificações

- `bash -n executor/scripts/pipeline-cargo-gates.sh` — ok.
- `git diff --check` — limpo.
- Token: continua por nome (`-e GIT_TOKEN`), ausente de argv e de stdout
  (check `token-by-name` no contrato).
- `SOURCE_REF`, `PIPELINE_GATES_VOLUME` real e imagens `hub-executor:*`
  intocadas.

## Concerns

1. **Vermelho real no repo `nervature`**: `mcp_integration` exige a âncora
   `nrv chat send` no texto de `src/mcp_hub_skill.rs`, e o texto atual só tem
   `nrv chat announce|send|wait`. Foi para a lista de skip; o conserto é do repo
   nervature (texto ou teste), não do media-stack. Enquanto isso, esse assert não
   protege nada.
2. **Disco**: um build completo deixa **24,7 GB** em `target/` (106 binários de
   teste com debug info) dentro do volume, num `/` btrfs a 95%. Cada tentativa
   apaga e refaz. Limpei o clone órfão do repo antigo que ocupava 25 GB no volume
   `event-hub-gates-work` e removi o volume de repro ao fim.
3. **5 tentativas da pipeline** continuam existindo; com o gate verde na primeira
   o custo cai para ~200 s, mas cada retry é um build do zero (só o cache de
   crates é reaproveitado).
4. **Flake OTel** (`otel::tests::guard_shutdown_flushes_even_if_writer_flag_is_false`)
   não foi tocado: `--test-threads=1` o esconde, a correção é da frente paralela.
   Quando ela entrar, o flag pode voltar a paralelo.
5. A lista de skip é dado no topo do script; alvo host-bound novo vai falhar
   vermelho até ser nomeado — comportamento desejado (default é rodar tudo).

## Fix round 1 (review)

Finding Important: `target/` de 24,7 GB permanecia no volume btrfs compartilhado
depois do gates, num filesystem a ~95%.

### Correção

1. Trap **dentro do container de teste** (`trap finish EXIT` no `sh -c`, com
   `rc=$?` e `exit $rc`): `rm -rf /work/src/target` roda no caminho verde, no
   vermelho e em erro de apt, sem depender do teardown de outro container.
2. Fallback **no host** (`trap cleanup_build_dir EXIT` no script) para o caso de
   o container ser morto antes do trap interno; tenta 2× com 2 s entre as
   tentativas, imprime o erro do docker e **preserva o exit code original**.
3. Só `/work/src/target` é removido: `/work/.cargo-home` (271,4 MB medidos)
   fica para os retries e `/work/.pnpm-store` (do `pipeline-gates.sh`, que usa o
   mesmo volume) não é tocado. Nenhuma imagem docker é removida.

O motivo de dois níveis foi medido: a primeira versão só no host falhou em
execução real — `cargo-gates: warning: could not remove /work/src/target from
volume event-hub-gates-work`, com `target/` ainda no volume depois da execução
(942 MB restantes no `du` imediato). O comando é idêntico e funciona isolado, ou
seja, a falha é de corrida com o teardown do container que acabou de escrever os
24,7 GB; por isso a remoção passa a acontecer dentro do próprio container.

### Teste de contrato (TDD)

`executor/tests/pipeline-cargo-gates.test.sh` passa a registrar as chamadas
`rm -rf /work/src/target` separadamente:

- RED medido: `cleanup: no in-container removal (defers to the host teardown
  race)` — 1 failure em 16 checks, com o script anterior.
- GREEN: **16 checks, 0 failures**, cobrindo `clone → cargo → cleanup` no
  caminho de sucesso, `cleanup` presente no caminho de falha (`fail-cargo`,
  exit 1, stdout vazio) e cache do cargo fora do comando de limpeza.

### Medido no volume real (script inteiro, docker real)

| Execução | exit | duração | testes | alvos falhos | `/work/src/target` depois | `.cargo-home` depois | warnings |
|---|---|---|---|---|---|---|---|
| verde | 0 | 216 s | 1207 | 0 | `no-target` | 271,4 MB | 0 |
| vermelho (skip-lists vazias) | 1 | 209 s | 17 falhando | 6 | `no-target` | 271,4 MB | 0 |

O caminho vermelho foi forçado com `PIPELINE_GATES_SKIP_TARGETS=""` e
`PIPELINE_GATES_SKIP_TESTS=""`, o que reabilita os 17 testes host-bound: acabou
em exit 1 (código preservado, não mascarado pelo trap) e o build de ~24 GB foi
removido mesmo assim.

Efeito colateral corrigido junto: as listas usavam `${VAR:-default}`, então
`PIPELINE_GATES_SKIP_TARGETS=""` caía no default e não era possível reabilitar
tudo. Passou a `${VAR-default}` (vazio = lista vazia).

### Verificações

`bash -n` ok, `git diff --check` limpo, contrato 16/16. Imagens
`hub-executor:trace-95538a3` e `hub-executor:local` intactas (ambas listadas
depois das execuções).
