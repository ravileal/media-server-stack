# Preflight de dependências no setup — design aprovado

Status: aprovado pelo operador em 2026-12-12 (escopo: `setup.sh`, fora da bandeja e do `setup-apply`).

## Intenção

Quem roda `setup.sh` deve entender o que falta antes de instalar o stack. Se faltar uma dependência, o setup sugere instalar, pede aceite e instala antes de seguir; quando não houver instalador suportado no sistema, imprime o comando e espera a pessoa confirmar que instalou. Exemplo citado: Docker ausente.

## Goals

- Declarar dependências em uma tabela única no `setup.sh`.
- Checar antes de gravar `.env` (`:1338`) e antes do `up` (`:1933`).
- Perguntar com `ask()` (`:31-45`); instalar com `sudo -n` quando houver instalador mapeado; senão instruir e esperar confirmação.
- Fail-closed: se a dependência ainda faltar depois da instalação, parar com mensagem clara.
- Lista inicial: **Docker + Compose plugin, jq, curl**.

## Non-goals

- Não mexer na bandeja (`nervature-tray`) nem no `nerv.setup.json`/pipeline `setup-apply` (dockerizado e proibido de referenciar `setup.sh`).
- Não instalar pacotes dentro de containers; a checagem é do host que roda o setup.
- Não mexer em `executor/scripts/pipeline-build.sh` nem `pipeline-sync-stack.sh` (modificados por outra frente).
- Não gravar segredos em log; token não participa do preflight.

## Constraints medidas

- `media-stack/setup.sh`: 2429 linhas, versionado; interativo (`read -rp` em 43/1757/2335).
- Checks atuais: `docker` com `exit 1` sem prompt (`:1781`); `jq` opcional com fallback (`:1557-1561`); `curl` sem check (`:2087,2314`); `ufw` sem privilégio já instrua e continue (`:1732-1748`); `ask()` em `:31-45`.
- Host observado: CachyOS/Arch (`ID=cachyos`, `ID_LIKE=arch`), `pacman`, `sudo -n` sem senha, Docker 29.10.1 ativo.
- `nerv.setup.json:4-28` proíbe executar `setup.sh`; `tests/nerv_setup_manifest.rs:66-99,156-169` fixa isso.

## Abordagens

1. **Tabela declarativa no `setup.sh` (escolhida):** uma função de preflight percorre a tabela; reaproveita `ask()` e o padrão "sem privilégio → instrua e continue". Custo: tocar num script grande; testes com stub.
2. **Manifest `setup-deps.json` separado (descartado):** mais indireção e parser novo, sem ganho para três dependências.
3. **Só melhorar o check do Docker (descartado):** não entrega instalação antes da execução.

## Partes decididas

- **Tabela:** entradas `{bin, rótulo, pacote, check}` para `docker`, `docker compose plugin`, `jq`, `curl`. Compose é checado com `docker compose version`; as demais com `command -v`.
- **Instalador por sistema:** ler `/etc/os-release` (`ID`/`ID_LIKE`): `arch|manjaro|cachyos` → `sudo -n pacman -S --noconfirm <pacote>`; `debian|ubuntu` → `sudo -n apt-get update && sudo -n apt-get install -y <pacote>`; `fedora` → `sudo -n dnf install -y <pacote>`; `darwin` → `brew install <pacote>`. Sem mapeamento = modo manual.
- **Aceite:** `ask()` antes de qualquer comando de instalação; recusa = instrução manual e espera `read -rp` confirmando instalação, com recheque.
- **Ordem:** preflight depois da detecção/flavor (`:163`) e antes de gravar `.env` (`:1338`); um segundo recheck mínimo de Docker antes do `up` (`:1933`).
- **Falha:** dependência faltando após instalação/tentativa → `exit 1` com nome da dependência e comando sugerido; nenhuma instalação silenciosa.
- **Testes:** script de teste com stub de `command -v`, `sudo`, `pacman` e stdin controlado; medir ANTES (falta detectada), DURANTE (aceite e chamada de instalação), DEPOIS (recheque verde); casos: aceita, recusa, instalador ausente, instalação falha,TAINER recheck.

## Deixado ao builder

- Nome da função (`ensure_dependencies` preferido) e formato literal da tabela (array de strings delimitadas ou paralelo).
- Mensagens exatas do prompt e do erro; preferência: português, mesmo padrão do `ask()` atual.
- Se o prompt de confirmação manual aceita `s/n` ou exige digitar "ok"; preferência: `s/n` consistente com `ask()`.
