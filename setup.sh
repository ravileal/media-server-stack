#!/usr/bin/env bash
# Setup do media stack reproduzível.
# Detecta o que da (PUID/PGID/whitelist da LAN), pergunta o que nao da
# (paths de media/downloads, claim do Plex) e sobe o stack ja configurado:
# .env + settings.json do transmission + compose up + Sonarr (download client
# Transmission, indexer Nyaa, custom formats, profiles por fonte e script de
# license BR via scripts/sonarr-customize.py).
#
# Uso:
#   ./setup.sh                 # interativo: pergunta e oferece subir o stack
#   ./setup.sh --yes           # aceita defaults, sobe e configura (1 command)
#   ./setup.sh --no-up         # so gera configs, nao sobe o stack
#   ./setup.sh --up-external   # idem --yes, mas o CICLO DE VIDA e' de quem chamou: nao roda
#                              # `docker compose up` (imagens e pos-up continuam aqui)
#   MEDIA_DIR=/x DOWNLOAD_DIR=/y ./setup.sh --yes
set -euo pipefail
cd "$(dirname "$0")"

# --- resumo de falha persistido (Frente J) ---
# Mesmo mecanismo do pipeline-provision-stack.sh: arquivo na raiz do stack
# com secao atual (pelos headers # --- N. abaixo), rc e ultimo comando,
# mais uma linha PROVISION-FAILURE ao final. Sucesso nao deixa artefato.
PROVISION_FAILURE_FILE="$PWD/.provision-failure.txt"
PROGRESS_CUR="init"
_provision_last_cmd=""
_provision_note_cmd() {
  case "$BASH_COMMAND" in
    exit* | _provision_* | trap\ *) return 0 ;;
  esac
  _provision_last_cmd="$BASH_COMMAND"
}
_provision_fail_summary() {
  local _rc=$?
  if [ "$_rc" -ne 0 ]; then
    {
      printf 'provision-failure\n'
      printf 'generated_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo '?')"
      printf 'exit_code=%s\n' "$_rc"
      printf 'section=%s\n' "${PROGRESS_CUR:-init}"
      printf 'last_command=%s\n' "${_provision_last_cmd:-?}"
      printf 'stack_root=%s\n' "$PWD"
    } >"$PROVISION_FAILURE_FILE" 2>/dev/null || true
    printf 'PROVISION-FAILURE rc=%s section=%s last="%s" (resumo persistido em %s)\n' "$_rc" "${PROGRESS_CUR:-init}" "${_provision_last_cmd:-?}" "$PROVISION_FAILURE_FILE" >&2 || true
  fi
  return 0
}
rm -f "$PROVISION_FAILURE_FILE"
set -E
trap _provision_note_cmd DEBUG
trap _provision_fail_summary EXIT

AUTOYES=0
DO_UP=ask
for a in "$@"; do
  case "$a" in
    --yes) AUTOYES=1 ;;
    --up)  DO_UP=yes ;;
    --no-up) DO_UP=no ;;
    --up-external) DO_UP=external ;;
    *) echo "option desconhecida: $a" >&2; exit 2 ;;
  esac
done

# >>> setup-deps >>>
ask() { # ask <varname> <prompt> <default> [--secret]
  local var="$1" prompt="$2" def="${3:-}" val=""
  # Em modo pipeline sem TTY nunca lemos stdin: pipe aberto do hub travava no
  # prompt ate o EOF de quem produz — default direto, como no AUTOYES.
  # Fora do pipeline, TTY interativo e respostas via pipe (setup-deps-flow)
  # seguem lendo normalmente; o dep_wait_manual mantem sua leitura propria.
  if [ "$AUTOYES" = "1" ] || { [ ! -t 0 ] && [ -n "${EVENT_HUB_PIPELINE:-}" ]; }; then
    printf -v "$var" '%s' "$def"
    echo "  $prompt [$def]"
    return
  fi
  if [ -n "${!var:-}" ]; then
    printf -v "$var" '%s' "${!var}"
    echo "  $prompt [${!var}] (env)"
    return
  fi
  read -rp "  $prompt [$def]: " val || true
  printf -v "$var" '%s' "${val:-$def}"
}

# Dependencias do host que rodam o stack. Formato: bin|rotulo|pacote-base|check
# check=command -> `command -v <bin>`; check=compose -> `docker compose version`.
# O pacote-base e' o nome canonico; dep_package_for traduz a diferenca por
# gerenciador (ex.: docker.io no apt, docker-compose no pacman).
DEPS=(
  "docker|Docker|docker|command"
  "docker compose|Docker Compose plugin|docker-compose-plugin|compose"
  "jq|jq|jq|command"
  "curl|curl|curl|command"
)

dep_present() { # dep_present <bin> <check>
  case "$2" in
    compose) docker compose version >/dev/null 2>&1 ;;
    *) command -v "$1" >/dev/null 2>&1 ;;
  esac
}

dep_detect_manager() { # echo pacman|apt|dnf|brew, ou vazio quando nao mapeado
  local f="${SETUP_OS_RELEASE:-/etc/os-release}" id="" like=""
  if [ -r "$f" ]; then
    id="$(sed -n 's/^ID=//p' "$f" | tr -d '"' | head -1)"
    like="$(sed -n 's/^ID_LIKE=//p' "$f" | tr -d '"' | head -1)"
  fi
  case " $id $like " in
    *" arch "* | *" manjaro "* | *" cachyos "*) echo pacman ;;
    *" debian "* | *" ubuntu "*) echo apt ;;
    *" fedora "*) echo dnf ;;
    *)
      if [ "$(uname -s 2>/dev/null || true)" = Darwin ]; then echo brew; fi
      ;;
  esac
}

dep_package_for() { # dep_package_for <bin> <pacote-base> <manager>
  local bin="$1" pkg="$2" mgr="$3"
  case "$bin" in
    docker)
      [ "$mgr" = apt ] && pkg="docker.io"
      ;;
    "docker compose")
      case "$mgr" in
        pacman | brew) pkg="docker-compose" ;;
        *) pkg="docker-compose-plugin" ;;
      esac
      ;;
  esac
  printf '%s' "$pkg"
}

dep_install_cmd() { # dep_install_cmd <manager> <pacote> — comando para exibir
  case "$1" in
    pacman) printf 'sudo pacman -S --noconfirm %s' "$2" ;;
    apt) printf 'sudo apt-get update && sudo apt-get install -y %s' "$2" ;;
    dnf) printf 'sudo dnf install -y %s' "$2" ;;
    brew) printf 'brew install %s' "$2" ;;
  esac
}

dep_install() { # dep_install <manager> <pacote>
  case "$1" in
    pacman) sudo -n pacman -S --noconfirm "$2" ;;
    apt) sudo -n apt-get update && sudo -n apt-get install -y "$2" ;;
    dnf) sudo -n dnf install -y "$2" ;;
    brew) brew install "$2" ;;
  esac
}

dep_answer_yes() { # dep_answer_yes <resposta>
  case "$1" in
    s | S | y | Y | sim | SIM) return 0 ;;
    *) return 1 ;;
  esac
}

dep_wait_manual() { # dep_wait_manual <rotulo> <comando> — true se a pessoa confirmar
  local label="$1" cmd="$2" ans=""
  echo "  instale manualmente: $cmd"
  if [ "$AUTOYES" = "1" ]; then
    echo "  AUTOYES=1 nao instala sem aceite explicito e nao pode esperar confirmacao." >&2
    return 1
  fi
  read -rp "  $label instalado? (s/n) [s]: " ans || true
  dep_answer_yes "${ans:-s}"
}

ensure_dependencies() { # [bin] preflight das DEPS; arg opcional limita a uma entrada
  local only="${1:-}" entry bin label pkg check manager answer cmd
  manager="$(dep_detect_manager)"
  for entry in "${DEPS[@]}"; do
    IFS='|' read -r bin label pkg check <<<"$entry"
    if [ -n "$only" ] && [ "$bin" != "$only" ]; then
      continue
    fi
    if dep_present "$bin" "$check"; then
      echo "  deps: $label ok"
      continue
    fi
    echo "  deps: falta $label"
    pkg="$(dep_package_for "$bin" "$pkg" "$manager")"
    if [ -n "$manager" ]; then
      cmd="$(dep_install_cmd "$manager" "$pkg")"
      answer=""
      ask answer "Instalar $label agora? ($cmd) (s/n)" "n"
      if dep_answer_yes "$answer"; then
        echo "  deps: instalando $label com $cmd"
        if ! dep_install "$manager" "$pkg"; then
          echo "ERRO: falha ao instalar $label. Rode manualmente: $cmd" >&2
          exit 1
        fi
      elif ! dep_wait_manual "$label" "$cmd"; then
        echo "ERRO: $label continua ausente. Rode: $cmd" >&2
        exit 1
      fi
    else
      case "$bin" in
        "docker compose") cmd="instale o plugin Docker Compose (pacote $pkg)" ;;
        docker) cmd="instale Docker Engine + plugin compose (https://docs.docker.com/engine/install/)" ;;
        *) cmd="instale o pacote $pkg com o gerenciador da sua distro" ;;
      esac
      if ! dep_wait_manual "$label" "$cmd"; then
        echo "ERRO: $label continua ausente. Instale manualmente e rode de novo." >&2
        exit 1
      fi
    fi
    if ! dep_present "$bin" "$check"; then
      echo "ERRO: $label ainda ausente depois da instalacao. Rode: $cmd" >&2
      exit 1
    fi
    echo "  deps: $label ok"
  done
}
# <<< setup-deps <<<

open_url() {  # abre no navegador se houver sessão gráfica; senão imprime a URL
  local url="$1"
  if [ -n "${BROWSER:-}" ]; then "$BROWSER" "$url" >/dev/null 2>&1 && return 0; fi
  if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    command -v xdg-open >/dev/null 2>&1 && xdg-open "$url" >/dev/null 2>&1 && return 0
    command -v gio >/dev/null 2>&1 && gio open "$url" >/dev/null 2>&1 && return 0
  fi
  printf '  abra: %s\n' "$url"
}

echo "== Media stack setup =="

# --- 1. PUID/PGID/TZ: automáticos, override por env ---
PROGRESS_CUR="1. PUID/PGID/TZ: automáticos, override por env"
PUID="${PUID:-$(id -u)}"
VPN_PROXY="${VPN_PROXY:-socks5h://vpn:1080}"
PGID="${PGID:-$(id -g)}"
TZ="${TZ:-America/Fortaleza}"
echo "PUID=$PUID PGID=$PGID TZ=$TZ (detectado)"

# --- 2. Whitelist do Transmission: subnet da interface da route default ---
PROGRESS_CUR="2. Whitelist do Transmission: subnet da interface da route default"
GW_IF="$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' | head -1 || true)"
LAN_IP="$(ip -o -f inet addr show "$GW_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)"
if [ -n "$LAN_IP" ]; then
  LAN_PREFIX="$(echo "$LAN_IP" | cut -d. -f1-3)"
  WHITELIST_DETECTED="127.0.0.1,::1,172.*,${LAN_PREFIX}.*"
else
  WHITELIST_DETECTED="127.0.0.1,::1,172.*"
fi
echo "Interface LAN: ${GW_IF:-?} (${LAN_IP:-nao detectado})"
WHITELIST="${WHITELIST:-$WHITELIST_DETECTED}"
echo "Whitelist RPC do Transmission: $WHITELIST (detectada; WHITELIST=... sobrepõe)"

# --- 3. Paths de armazenamento ---
PROGRESS_CUR="3. Paths de armazenamento"
echo ""
echo "Onde ficam os data? (diretorios sao criados se nao existirem)"
# NAO pre-definir BASE_DIR antes do ask: o helper trata variavel ja' preenchida como "veio do
# ambiente", imprime "(env)" e NAO le' o stdin — com o default aplicado antes, a resposta do
# usuario era consumida pela pergunta seguinte (toda a sequencia saia deslocada).
# Re-run num stack ja' instalado: MEDIA_DIR/DOWNLOAD_DIR vem do .env anterior (o ambiente ainda
# vence). Sem isso, um `--yes` regrava os paths para dentro do diretorio do stack e a biblioteca
# existente sai da vista do compose — o setup nao pode mover a midia de lugar porque ninguem passou
# a variavel no ambiente desta vez.
for _dir_var in MEDIA_DIR DOWNLOAD_DIR; do
  if [ -z "${!_dir_var:-}" ] && [ -f .env ]; then
    printf -v "$_dir_var" '%s' "$(sed -n "s/^$_dir_var=//p" .env | head -1)"
  fi
done
unset _dir_var

if [ -z "${MEDIA_DIR:-}" ]; then
  ask BASE_DIR "Onde salvar animes e downloads (viram <base>/animes e <base>/downloads)" "."
else
  # Ja' sabemos onde esta' a midia: o default de BASE_DIR vem dela, sem perguntar de novo.
  BASE_DIR="${BASE_DIR:-$(dirname "$MEDIA_DIR")}"
fi
MEDIA_DIR="${MEDIA_DIR:-$BASE_DIR/animes}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$BASE_DIR/downloads}"

# absolutiza (compose e .env precisam de path absoluto; BASE_DIR relativo = folder do stack);
# MEDIA_DIR/DOWNLOAD_DIR relativos resolvem a partir de BASE_DIR.
case "$BASE_DIR" in
  /*) ;;
  .) BASE_DIR="$(pwd)" ;;
  ./*) BASE_DIR="$(pwd)/${BASE_DIR#./}" ;;
  *)   BASE_DIR="$(pwd)/$BASE_DIR" ;;
esac
for _dir_var in MEDIA_DIR DOWNLOAD_DIR; do
  case "${!_dir_var}" in
    /*) ;;
    ./*) printf -v "$_dir_var" '%s' "$BASE_DIR/${!_dir_var#./}" ;;
    *)   printf -v "$_dir_var" '%s' "$BASE_DIR/${!_dir_var}" ;;
  esac
done
unset _dir_var
echo "  -> MEDIA_DIR=$MEDIA_DIR"
echo "  -> DOWNLOAD_DIR=$DOWNLOAD_DIR"

# --- 4. Media server: plex (default) ou jellyfin (sem claim/conta) ---
PROGRESS_CUR="4. Media server: plex (default) ou jellyfin (sem claim/conta)"
PLEX_CLAIM="${PLEX_CLAIM:-}"
JELLYFIN_PASSWORD="${JELLYFIN_PASSWORD:-}"
# PLEX_URL / PLEX_TOKEN: os dois valores que o command `plex-refresh` precisa no executor do hub
# (flavor plex). A URL e' a interna do stack (name do service na media_net); o TOKEN nunca esta'
# no repo: e' o PlexOnlineToken que o Plex grava no Preferences.xml depois do claim — a MESMA
# fonte que scripts/plex-library.py, plex-prefs.py e seerr-setup.py ja' usam, so' que lida aqui
# no host, porque o container disposable do executor nao tem mount do /config do Plex.
# Resolvidos DEPOIS do ask STACK (o flavor decide se valem) e gravados no .env so' no plex.
PLEX_URL="${PLEX_URL:-}"
PLEX_TOKEN="${PLEX_TOKEN:-}"
# STACK: lido do .env ANTES do ask. Em rodada nao interativa o ask devolve o default (plex), e
# o clone inteiro trocava de flavor — os containers do outro flavor viravam orfaos e eram
# removidos. E' o unico dos flags sem leitura do .env ate' aqui (HUB/VPN_CONF ja' tinham).
if [ -z "${STACK:-}" ] && [ -f .env ]; then
  STACK="$(sed -n 's/^STACK=//p' .env | head -1)"
fi
ask STACK "Media server (plex|jellyfin|headless)" "${STACK:-plex}"
# STACK invalido NAO pode passar: todo o resto do script testa `= "plex"` e cai no ramo jellyfin,
# entao um typo (STACK=emby) subiria o media server errado sem nenhum aviso.
case "$STACK" in
  plex | jellyfin | headless) ;;
  *)
    echo "!! STACK invalido: '$STACK' — use 'plex', 'jellyfin' ou 'headless'." >&2
    exit 1
    ;;
esac
# Resolve PLEX_URL/PLEX_TOKEN agora (o flavor decide se valem): preserva o que veio do ambiente
# ou do .env anterior, e da' o default da URL interna do stack. O TOKEN so' e' lido do
# Preferences.xml na secao 11 (antes do claim ele ainda nao existe).
if [ "$STACK" = "plex" ]; then
  if [ -z "$PLEX_URL" ] && [ -f .env ]; then
    PLEX_URL="$(sed -n 's/^PLEX_URL=//p' .env | head -1)"
  fi
  if [ -z "$PLEX_TOKEN" ] && [ -f .env ]; then
    PLEX_TOKEN="$(sed -n 's/^PLEX_TOKEN=//p' .env | head -1)"
  fi
  PLEX_URL="${PLEX_URL:-http://plex:32400}"
  export PLEX_URL PLEX_TOKEN
fi

# Preflight do host logo apos o flavor e antes de qualquer configuracao: o .env da secao 5 e o
# `compose up` da secao 8 dependem de Docker+Compose, jq e curl. Falha aqui fecha o fluxo antes de
# gravar arquivo pela metade; `--yes` nao instala sem aceite (ver ensure_dependencies).
# >>> setup-deps-check >>>
ensure_dependencies
# <<< setup-deps-check <<<

# --- 4a. Apps opt-in: o que instalar neste deploy ---
PROGRESS_CUR="4a. Apps opt-in: o que instalar neste deploy"
#
# Antes cada flag era lida em silencio do ambiente/.env anterior e quem instalava do zero nao
# descobria que existiam (ou pior: herdava a flag de uma rodada antiga sem saber). Agora e' um
# passo unico, na ordem em que o operador pensa, e o resumo de uma linha fica no log.
# ask_app: como o `ask`, mas normaliza para 0/1 e, em AUTOYES=1, nao le' stdin (so' resolve o
# default: valor atual do ambiente ou do .env anterior) — a rodada nao interativa fica igual.
ask_app() { # ask_app <VAR> <pergunta> <default 0|1>
  local var="$1" prompt="$2" def="$3" cur="" ans="" human=""
  cur="$(eval "printf '%s' \"\${$var:-}\"")"
  [ -n "$cur" ] || cur="$def"
  case "$cur" in
    1) human="s" ;;
    *) human="n"; cur=0 ;;
  esac
  if [ "$AUTOYES" = "1" ]; then
    printf -v "$var" '%s' "$cur"
    echo "  $prompt [$human]"
    return 0
  fi
  ask ans "$prompt (s/n)" "$human"
  case "$ans" in s|S|y|Y|sim|Sim|SIM|1) printf -v "$var" '%s' 1 ;; *) printf -v "$var" '%s' 0 ;; esac
}
# Cada app vem do ambiente, senao do .env anterior, senao do default. A ORDEM das perguntas e'
# a mesma desta lista — o operador segue o fluxo de dependencia (hub antes dos consumidores).
_app_from_env() { # _app_from_env <VAR> <default>
  local var="$1" def="$2" tmp=""
  tmp="$(eval "printf '%s' \"\${$var:-}\"")"
  if [ -z "$tmp" ] && [ -f .env ]; then
    tmp="$(sed -n "s/^$var=//p" .env | head -1)"
  fi
  [ -n "$tmp" ] || tmp="$def"
  printf -v "$var" '%s' "$tmp"
}
for _app in HUB:0 ANIME:0 PTBR_SUBS:0 PLAYER:0 DNS:0 PROXY:0; do
  _app_from_env "${_app%%:*}" "${_app##*:}"
done
unset _app
ask_app HUB          "Hub de eventos (webhooks + commands)?"     "$HUB"
ask_app ANIME        "Anime-tracker (api + web)?"                "$ANIME"
ask_app PTBR_SUBS    "Legendas PT-BR (translator en->pt-BR)?"    "$PTBR_SUBS"
# PLAYER depende do translator: a traducao ao vivo da legenda e' o `POST /cues` dele. Pergunta
# DEPOIS do PTBR_SUBS de proposito (a ordem segue a dependencia) e o guard abaixo aborta a
# combinacao invalida em vez de subir um player que nao traduz.
ask_app PLAYER       "Player (HLS do torrent, atras do nginx)?"  "$PLAYER"
ask_app DNS          "Resolver DNS curinga do dominio?"          "$DNS"
ask_app PROXY        "Token proxy?"                              "$PROXY"
# LITEFIN_PLUGIN e' plugin DENTRO do Jellyfin: em stack Plex nao existe onde instalar, entao
# nem pergunta (forca 0). No jellyfin o default vem do ambiente/.env anterior, como os outros.
_app_from_env LITEFIN_PLUGIN 0
if [ "$STACK" = "jellyfin" ]; then
  ask_app LITEFIN_PLUGIN "Plugin Litefin no Jellyfin?" "$LITEFIN_PLUGIN"
else
  LITEFIN_PLUGIN=0
fi
# STACK=headless: sem media server, a UNICA biblioteca do deploy e' a do anideck (e' o
# importer dele que publica media.imported, e o player le dali). Transmission + nginx sem tracker
# seriam um cliente de torrent sem UI nem import — nao e' o flavor que este nome promete. Como o
# HUB=1 implicado do jellyfin, aqui a decisao e' deterministica: IMPLICA em vez de perguntar, e o
# aviso fica no log (responder "n" em 'Anime-tracker' nao pode deixar um headless sem nada dentro).
if [ "$STACK" = "headless" ]; then
  if [ "$ANIME" != "1" ] || [ "$HUB" != "1" ]; then
    echo "   STACK=headless: ANIME=1 e HUB=1 implicados (sem media server, o anideck e' a biblioteca)"
  fi
  ANIME=1
  HUB=1
fi
# ANIME_INPLACE (in-place): com ANIME=1 o torrent do anime baixa DIRETO na pasta final da
# biblioteca (o `dir` que o proprio event carrega), sem passar por /downloads/incomplete e sem
# mover nada na conclusao. Nesse modo remover o torrent NAO pode apagar o dado — o payload E' o
# arquivo da biblioteca —, entao os commands de remocao usam `delete-local-data: false`.
# Default: 1 quando ANIME=1, 0 no fluxo com Sonarr. Preserva o ambiente/`.env` anterior: quem
# ja' roda o fluxo antigo nao muda de comportamento sem escolher.
if [ -z "${ANIME_INPLACE:-}" ] && [ -f .env ]; then
  ANIME_INPLACE="$(sed -n 's/^ANIME_INPLACE=//p' .env | head -1)"
fi
if [ -z "${ANIME_INPLACE:-}" ]; then
  if [ "$ANIME" = "1" ]; then ANIME_INPLACE=1; else ANIME_INPLACE=0; fi
fi
case "$ANIME_INPLACE" in
  0|1) ;;
  *) echo "!! ANIME_INPLACE must be 0 or 1 (got '$ANIME_INPLACE')" >&2; exit 1 ;;
esac
# ANIME_DB_CLIENT/ANIME_DB_URL: libsql server mode (sqld) enables true blue/green for anideck.
# Default keeps better-sqlite3 local. When libsql is selected, anime-db profile is enabled.
if [ -z "${ANIME_DB_CLIENT:-}" ] && [ -f .env ]; then
  ANIME_DB_CLIENT="$(sed -n 's/^ANIME_DB_CLIENT=//p' .env | head -1)"
fi
ANIME_DB_CLIENT="${ANIME_DB_CLIENT:-better-sqlite3}"
if [ -z "${ANIME_DB_URL:-}" ] && [ -f .env ]; then
  ANIME_DB_URL="$(sed -n 's/^ANIME_DB_URL=//p' .env | head -1)"
fi
ANIME_DB_URL="${ANIME_DB_URL:-}"
# ANIME_INDEXERS: lista separada por virgula dos indexers que o anideck usa (nomes
# exatamente como no registry do app). Default nyaa,tokyotosho: o comportamento de hoje,
# quando essa lista morava hardcoded no app. Preserva do .env anterior quando unset/vazio,
# no mesmo padrao de ANIME_DB_CLIENT acima — sem ler de volta, a 2a rodada apagaria a
# escolha gravada. Quem valida cada nome (desconhecido ou research-only) e' o boot do
# app, dono unico do registry: aqui a string so' e' transportada (setup -> .env -> compose
# -> container) e nunca cai silenciosamente para o default com um nome invalido nela.
if [ -z "${ANIME_INDEXERS:-}" ] && [ -f .env ]; then
  ANIME_INDEXERS="$(sed -n 's/^ANIME_INDEXERS=//p' .env | head -1)"
fi
ANIME_INDEXERS="${ANIME_INDEXERS:-nyaa,tokyotosho}"
export HUB ANIME ANIME_INPLACE ANIME_DB_CLIENT ANIME_DB_URL ANIME_INDEXERS PTBR_SUBS DNS PROXY LITEFIN_PLUGIN PLAYER
echo "  Apps: hub=$HUB anime=$ANIME inplace=$ANIME_INPLACE db=$ANIME_DB_CLIENT indexers=$ANIME_INDEXERS ptbr=$PTBR_SUBS player=$PLAYER dns=$DNS proxy=$PROXY litefin=$LITEFIN_PLUGIN"

# Flag RETIRADA: o scale-to-zero agora e' o fluxo efemero do nerv (ephemeral/services no
# anime2: gate `hub:9381`, idle 900 s, pagina "Starting..."). Um SABLIER=1 esquecido no
# ambiente ou no .env anterior nao pode reativar um caminho que nao existe mais em silencio —
# falha aqui, com a saida na mao, em vez de subir um stack sem escala.
if [ -z "${SABLIER:-}" ] && [ -f .env ]; then
  SABLIER="$(sed -n 's/^SABLIER=//p' .env | head -1)"
fi
if [ "${SABLIER:-0}" = "1" ]; then
  echo "!! SABLIER=1 foi removido: o scale-to-zero e' o fluxo efemero do nerv." >&2
  echo "   anime2 declara o servico em /ephemeral/services (gate hub:9381, idle 900s)." >&2
  echo "   Apague SABLIER do ambiente e do .env antes de rodar o setup." >&2
  exit 1
fi
unset SABLIER

# HUB=1 applies o override docker-compose.hub.yml (hub de events por webhook): puxa a image
# publicada do hub (HUB_VERSION) e constroi a do executor a partir de ./executor.
# Preserva as flags do .env anterior.
if [ -f .env ]; then
  [ -z "${HUB:-}" ] && HUB="$(sed -n 's/^HUB=//p' .env | head -1)"
  [ -z "${HUB_EXECUTOR_IMAGE:-}" ] && HUB_EXECUTOR_IMAGE="$(sed -n 's/^HUB_EXECUTOR_IMAGE=//p' .env | head -1)"
fi
HUB="${HUB:-0}"
# STACK=jellyfin exige HUB=1: o refresh da biblioteca no import e' o command `jellyfin-refresh`,
# entregue pelo hub (media.imported, series.removed e file.removed). Nao existe outro caminho — o
# script que rodava dentro do Sonarr saiu do repo. Implica (como PROXY=1) em vez de falhar: o valor
# e' deterministico e o operador nao tem o que decidir; o aviso fica no log do setup.
if [ "$STACK" = "jellyfin" ] && [ "$HUB" != "1" ]; then
  HUB=1
  echo "   STACK=jellyfin: HUB=1 implicado (o refresh da biblioteca e' o command jellyfin-refresh)"
fi
HUB_DIR="${HUB_DIR:-$HOME/projects/nervature}"
# Alias de diretorio: quem ainda so tem o checkout com o nome antigo continua funcionando
# sem precisar setar HUB_DIR no .env. O caminho novo tem preferencia quando existe.
if [ ! -d "$HUB_DIR" ] && [ -d "$HOME/projects/event-hub" ]; then
  HUB_DIR="$HOME/projects/event-hub"
fi
HUB_DATA="${HUB_DATA:-./hub-data}"
# image dos subscribers de `command`: mesmo default do --executor-image do hub
# LOCAL-ONLY (nunca publicada): hub-executor:local e' dev/stack; a tag fixada
# hub-executor:trace-95538a3 e' preservada (o capture gated do anime2 depende
# dela) e nunca removida por cleanup/prune.
HUB_EXECUTOR_IMAGE="${HUB_EXECUTOR_IMAGE:-hub-executor:local}"
# Diretorio do HOST com os commands do executor. A image do executor NAO carrega script nenhum:
# o hub monta este diretorio (read-only) em /scripts no container descartavel, entao plugar um
# script novo e' escrever um arquivo aqui — sem rebuild, sem restart. Tem de ser caminho
# ABSOLUTO, porque quem resolve o bind mount e' o daemon do Docker, nao o container do hub.
HUB_SCRIPTS_DIR="${HUB_SCRIPTS_DIR:-./executor/scripts}"
case "$HUB_SCRIPTS_DIR" in
  /*) ;;
  *) HUB_SCRIPTS_DIR="$(pwd)/${HUB_SCRIPTS_DIR#./}" ;;
esac
# Versao do hub usada pelo stack: PIN DE PRODUCAO em versao publicada exata no GHCR
# (pacote publico => pull anonimo, sem credencial). O default e' HUB_VERSION (tag exata
# publicada; nunca `latest`/`local` silencioso). Uma tag que nao existe no GHCR nao falha
# aqui — ela vira `not found` no meio do `compose up`, longe do arquivo que a prometeu. Por isso o
# job `journey` do e2e.yml valida a tag com `docker manifest inspect` antes de puxar. O build a
# partir do FONTE local segue disponivel APENAS como opt-in dev explicito:
# HUB_IMAGE=nervature:local (o codigo mora em HUB_DIR).
# 1.10.0 e' o primeiro release com `--executor-scripts` (o mount de HUB_SCRIPTS_DIR em /scripts):
# sem ele a imagem do executor nao tem command nenhum e o setup aborta avisando.
# 1.12.0 e' o primeiro com `outputs` declarativo (o events.json declara `{kind:event|stream}` por
# command): antes disso o campo e' ignorado e o stdout do command nao publica nada.
# O default e' o digest imutavel da build publicada 1.1.0 atual (a tag `1.1.0` antiga ficou
# presa a um build anterior ao mdns.template); HUB_VERSION explicito continua escolhendo a tag
# `ghcr.io/ravileal/nervature:<versao>`, e HUB_IMAGE de registro/vizinho vence tudo.
# >>> hub-image-env >>>
_HUB_VERSION_EXPLICIT="${HUB_VERSION:-}"
HUB_VERSION="${HUB_VERSION:-1.1.0}"
# HUB_IMAGE volta do .env APENAS quando o valor gravado e' uma tag LOCAL (sem "/"), como
# `nervature:local` (build do fonte, opt-in dev): essa escolha precisa sobreviver entre rodadas.
# Uma referencia de registro (com "/", ex.: ghcr.io/ravileal/nervature:1.1.0) NAO e' lida de volta,
# senao bumpar HUB_VERSION aqui no script nunca teria efeito.
if [ -f .env ] && [ -z "${HUB_IMAGE:-}" ]; then
  _hub_image_env="$(sed -n 's/^HUB_IMAGE=//p' .env | head -1)"
  case "$_hub_image_env" in
    */*) ;;
    *) HUB_IMAGE="$_hub_image_env" ;;
  esac
fi
# image do hub: default = digest imutavel da build publicada; HUB_VERSION explicito
# escolhe a tag exata `<repo>:<versao>`; valor com "/" e' registro e vira pull.
if [ -n "${HUB_IMAGE:-}" ]; then
  :
elif [ -n "$_HUB_VERSION_EXPLICIT" ]; then
  HUB_IMAGE="ghcr.io/ravileal/nervature:${HUB_VERSION}"
else
  HUB_IMAGE="ghcr.io/ravileal/nervature@sha256:aea280f9fbf03ca418ba3843266edf6a22db6faf42f4730b2721e6783f8211d7"
fi
# Politica de pull coerente com o pin (docker-compose.hub.yml usa
# ${HUB_PULL_POLICY:-missing}): digest (@sha256:) e tag imutavel de versao exata
# (v?X.Y.Z...) nao puxam de novo (missing); tag mutavel de registro
# (latest/local/alias) puxa sempre para nao ficar presa em cache local velho;
# tag local sem "/" (build do fonte) so' puxa se faltar.
case "$HUB_IMAGE" in
  *@sha256:*) HUB_PULL_POLICY="${HUB_PULL_POLICY:-missing}" ;;
  */*)
    case "${HUB_IMAGE##*:}" in
      latest|local|beta|alpha|edge|main|master|develop|"")
        HUB_PULL_POLICY="${HUB_PULL_POLICY:-always}" ;;
      v[0-9]*.[0-9]*.[0-9]*|[0-9]*.[0-9]*.[0-9]*)
        HUB_PULL_POLICY="${HUB_PULL_POLICY:-missing}" ;;
      *)
        HUB_PULL_POLICY="${HUB_PULL_POLICY:-always}" ;;
    esac
    ;;
  *) HUB_PULL_POLICY="${HUB_PULL_POLICY:-missing}" ;;
esac
# <<< hub-image-env <<<
export HUB HUB_VERSION HUB_DIR HUB_DATA HUB_EXECUTOR_IMAGE HUB_IMAGE HUB_PULL_POLICY HUB_SCRIPTS_DIR

# ANIME=1 (opt-in): liga o fluxo do anideck no stack. Preserva a flag do .env anterior,
# como HUB. Com ANIME=1 o setup: acrescenta o override docker-compose.anime.yml,
# renderiza events.json com --anime (topicos download.* + producer `transmission` + o subscriber
# webhook da api do anime), sobe o service `anideck` e liga o slot `script-torrent-done` do
# Transmission apontando para /config/on-torrent-done.sh.
# A flag e' um FLAVOR: o anideck faz busca, fila e import por conta propria, entao Sonarr e
# seerr (que vivem do fluxo de serie) ficam ESTACIONADOS pelo profile `series` do override — nao
# sobem, nao sao configurados e nao aparecem no events.json (ver os guards abaixo e o
# `--without sonarr` do render). Trazer os dois de volta e' `--profile series`, explicito.
# ANIME=0 (default) nao muda NADA no deploy atual: sem override, sem servico novo, sem topicos de
# anime e o settings.json fica com o false/"" de sempre. EXIGE HUB=1: o hook publica no hub e o
# importer do tracker e' o subscriber — sem hub nao ha' fluxo (ver o erro logo abaixo).
if [ -z "${ANIME:-}" ] && [ -f .env ]; then
  ANIME="$(sed -n 's/^ANIME=//p' .env | head -1)"
fi
ANIME="${ANIME:-0}"
case "$ANIME" in
  0|1) ;;
  *) echo "!! ANIME must be 0 or 1 (got '$ANIME')" >&2; exit 1 ;;
esac
# ANIME_IMAGE/ANIME_DIR/ANIME_DATA: imagem do service `anideck`, checkout de onde ela e'
# construida (o repo nao mora aqui — mesmo padrao do HUB_DIR/HUB_IMAGE) e o dir do SQLite dentro do
# stack. Preserva cada um do .env anterior: sem isso, a 2a rodada trocava o path do banco e deixava
# o anterior inalcancavel (mesmo motivo do STACK/HUB_DIR).
# PIN DE PRODUCAO: default e' o digest imutavel publicado da api do anideck (nunca
# `:local`/`:latest` silencioso). Build local e' opt-in dev explicito:
# ANIME_IMAGE=<tag local de dev> ./setup.sh ... (o compose exige ANIME_IMAGE, sem fallback).
# ANIME_REPO: de onde o setup CLONA esse checkout quando ANIME_DIR ainda nao existe. O repo do
# anideck tem remote publicado, entao o flavor deixa de depender de um diretorio que so'
# existia na maquina do dono. So' e' lido no clone — um checkout existente nunca e' trocado por ele.
if [ -f .env ]; then
  [ -z "${ANIME_IMAGE:-}" ] && ANIME_IMAGE="$(sed -n 's/^ANIME_IMAGE=//p' .env | head -1)"
  [ -z "${ANIME_DIR:-}" ] && ANIME_DIR="$(sed -n 's/^ANIME_DIR=//p' .env | head -1)"
  [ -z "${ANIME_DATA:-}" ] && ANIME_DATA="$(sed -n 's/^ANIME_DATA=//p' .env | head -1)"
  [ -z "${ANIME_IMPORT_MODE:-}" ] && ANIME_IMPORT_MODE="$(sed -n 's/^ANIME_IMPORT_MODE=//p' .env | head -1)"
  [ -z "${ANIME_REPO:-}" ] && ANIME_REPO="$(sed -n 's/^ANIME_REPO=//p' .env | head -1)"
fi
ANIME_IMAGE="${ANIME_IMAGE:-ghcr.io/ravileal/anideck-api@sha256:77c13432e9fa065d3205b5da216653e9738489faf32f9749a0179de543a14140}"
case "$ANIME_IMAGE" in
  *:latest)
    echo "!! ANIME_IMAGE='$ANIME_IMAGE' usa tag mutavel ':latest' — pine versao exata ou digest @sha256:." >&2
    exit 1
    ;;
esac
ANIME_DIR="${ANIME_DIR:-$HOME/projects/AniDeck}"
ANIME_DATA="${ANIME_DATA:-./anime-data}"
ANIME_IMPORT_MODE="${ANIME_IMPORT_MODE:-copy}"
ANIME_REPO="${ANIME_REPO:-https://github.com/ravileal/AniDeck.git}"
case "$ANIME_IMPORT_MODE" in
  copy|hardlink|auto) ;;
  *) echo "!! ANIME_IMPORT_MODE must be copy, hardlink or auto (got '$ANIME_IMPORT_MODE')" >&2; exit 1 ;;
esac
export ANIME ANIME_IMAGE ANIME_DIR ANIME_DATA ANIME_IMPORT_MODE ANIME_REPO
if [ "$ANIME" = "1" ] && [ "$HUB" != "1" ]; then
  # Sem hub o fluxo inteiro fica mudo: o hook do transmission POSTa em hub:8095, o
  # download.completed nunca existe e o importer do tracker nunca roda. Antes isso era so' um
  # aviso e o deploy "passava" com a fiacao morta — o tipo de falha silenciosa que este flavor
  # existe para nao ter. As duas flags andam juntas.
  echo "!! ANIME=1 exige HUB=1: o hook do transmission publica download.completed no hub e o" >&2
  echo "   importer do anideck e' o subscriber. Sem hub nao ha' fluxo, so' containers de pe." >&2
  exit 1
fi

# DEPLOY_AUTO=1 (opt-in): declara o bloco `deploy` no events.json renderizado (topicos
# observaveis + pipelines de captura/deploy e de release explicita). Sem rotina automatica:
# nao ha activity periodica de publish/promote/prune; runs rodam sob comando/evento de release.
# As etapas `capture` e `deploy` rodam no motor do hub: a captura resolve o digest da imagem
# publicada no registry e o deploy faz `docker compose pull` + `up -d --no-deps` de UM servico.
# Preserva a flag do .env anterior, como ANIME. Sem HUB=1 o bloco nem chega ao events.json
# (o render so' roda no fluxo do hub), entao DEPLOY_AUTO=0 e' o unico valor que nao muda nada.
if [ -z "${DEPLOY_AUTO:-}" ] && [ -f .env ]; then
  DEPLOY_AUTO="$(sed -n 's/^DEPLOY_AUTO=//p' .env | head -1)"
fi
DEPLOY_AUTO="${DEPLOY_AUTO:-0}"
case "$DEPLOY_AUTO" in
  0|1) ;;
  *) echo "!! DEPLOY_AUTO must be 0 or 1 (got '$DEPLOY_AUTO')" >&2; exit 1 ;;
esac
export DEPLOY_AUTO

# Dev opt-in explicito HUB_IMAGE=nervature:local (build do fonte) continua suportado; o default
# e' o pin de release exato. Um build local feito de um checkout com mudancas nao commitadas
# nao corresponde a commit nenhum; avisa (nao falha) para a imagem nao virar um artefato sem
# origem quando o pipeline esta ligado.
if [ "$DEPLOY_AUTO" = "1" ] && [ -n "$HUB_DIR" ]; then
  case "$HUB_IMAGE" in
    */*) ;;
    *)
      if [ "$(git -C "$HUB_DIR" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] \
        && [ -n "$(git -C "$HUB_DIR" status --porcelain 2>/dev/null)" ]; then
        echo "   AVISO: HUB_IMAGE=$HUB_IMAGE e' build local de $HUB_DIR, que tem mudancas nao commitadas — a imagem nao corresponde a um commit." >&2
      fi
      ;;
  esac
fi

# Checkout do anideck (ANIME_DIR): o build do service usa esse diretorio como contexto e o
# codigo nao mora neste repo. Com o repo publicado, o setup passa a poder traze-lo:
#   - ANIME_DIR ausente (ou sem .git): clone raso da main para um `.cloning` e so' entao move para
#     ANIME_DIR. Clone que falha (rede, credencial do repo privado) nao deixa diretorio pela
#     metade — um diretorio incompleto seria lido como "checkout invalido" pelo build.
#   - ANIME_DIR com .git: fetch e, se o local estiver atras do origin/main, apenas AVISA com a
#     contagem. E' o checkout de TRABALHO do dono e pode ter commit nao publicado: reset, pull e
#     checkout estao fora de questao — o setup nunca toca numa arvore que nao seja dele.
# Com ANIME=0 o bloco inteiro nao existe: sem clone, sem fetch, sem mensagem nova no fluxo do Sonarr.
# Com ANIME_IMAGE de registro (tem "/") o service nem roda `build` — o fonte nao serve para nada e
# o setup nao clona nem faz fetch: um deploy que so' faz pull nao pode pedir credencial do repo
# privado (e' o caso do CI do flavor, que roda com ANIME_DIR ausente e ANIME_IMAGE do GHCR).
if [ "$ANIME" = "1" ] && [ "${ANIME_IMAGE%%/*}" = "$ANIME_IMAGE" ]; then
  if [ ! -e "$ANIME_DIR/.git" ]; then
    if [ -d "$ANIME_DIR" ] && [ -n "$(ls -A "$ANIME_DIR" 2>/dev/null)" ]; then
      echo "!! ANIME_DIR='$ANIME_DIR' existe, nao e' checkout git (sem .git) e nao esta' vazio." >&2
      echo "   O setup nao apaga nem sobrescreve diretorio alheio. Aponte ANIME_DIR para um path" >&2
      echo "   livre (ou vazio) para clonar de ANIME_REPO='$ANIME_REPO'." >&2
      exit 1
    fi
    if [ -d "$ANIME_DIR" ]; then rmdir "$ANIME_DIR"; fi   # vazio: so' o nome atrapalha o mv
    mkdir -p "$(dirname "$ANIME_DIR")"
    _anime_clone="${ANIME_DIR%/}.cloning"
    rm -rf "$_anime_clone"
    echo "   anime: checkout ausente — clonando ANIME_REPO='$ANIME_REPO' (main, depth 1) em $ANIME_DIR"
    if ! git clone --quiet --depth 1 --branch main "$ANIME_REPO" "$_anime_clone"; then
      rm -rf "$_anime_clone"
      echo "!! clone de ANIME_REPO='$ANIME_REPO' falhou (rede, credencial do repo privado ou branch" >&2
      echo "   main ausente). $ANIME_DIR NAO foi criado." >&2
      echo "   Ajuste ANIME_REPO, aponte ANIME_DIR para um checkout que ja' exista, ou use ANIME_IMAGE" >&2
      echo "   com '/' (referencia de registro): nesse caso o fonte nem e' necessario." >&2
      exit 1
    fi
    mv "$_anime_clone" "$ANIME_DIR"
    echo "   anime: checkout criado em $ANIME_DIR (main, $(git -C "$ANIME_DIR" rev-parse --short HEAD))"
  else
    echo "   anime: checkout ja existe em $ANIME_DIR"
    if git -C "$ANIME_DIR" fetch --quiet origin 2>/dev/null \
      && git -C "$ANIME_DIR" rev-parse --verify --quiet origin/main >/dev/null; then
      _anime_behind="$(git -C "$ANIME_DIR" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)"
      if [ "${_anime_behind:-0}" -gt 0 ]; then
        echo "   anime: AVISO — o checkout esta' $_anime_behind commit(s) atras de origin/main" >&2
        echo "   anime: nada foi aplicado (o setup nao faz reset/checkout num checkout de trabalho)." >&2
        echo "   anime: para atualizar: git -C '$ANIME_DIR' pull --ff-only" >&2
      fi
    else
      echo "   anime: AVISO — git fetch origin falhou em $ANIME_DIR; seguindo com o checkout local" >&2
    fi
  fi
fi
# PTBR_SUBS=1 exige ANIME=1: o translator e' executor do control plane no AniDeck; em flavor sem
# AniDeck nao ha' quem enfileire jobs, acorde o translator pelo hub nem publique subtitle.status.
# Falha fechada aqui, antes de gravar .env e antes do --no-up.
if [ "${PTBR_SUBS:-0}" = "1" ] && [ "$ANIME" != "1" ]; then
  echo "!! PTBR_SUBS=1 exige ANIME=1: o translator so' existe no flavor com o AniDeck (control" >&2
  echo "   plane da traducao). Ligue o anime-tracker (ANIME=1) ou desligue as legendas com" >&2
  echo "   PTBR_SUBS=0." >&2
  exit 1
fi
# PTBR_SUBS=1 exige HUB=1: o hub e' o maestro do translator efemero (gate/ephemeral_services) e o
# caminho de publicacao do subtitle.status. Sem hub a fiacao morre em silencio (mesmo tipo de
# fiacao morta que o guard do ANIME evita).
if [ "${PTBR_SUBS:-0}" = "1" ] && [ "$HUB" != "1" ]; then
  echo "!! PTBR_SUBS=1 exige HUB=1: o translator e' efemero pelo hub e o subtitle.status passa" >&2
  echo "   por ele. Ligue o hub (responda 's' em 'Hub de eventos' ou rode com HUB=1) ou desligue" >&2
  echo "   as legendas com PTBR_SUBS=0." >&2
  exit 1
fi

# PLAYER=1 (opt-in): sobe o service `player` (o player de HLS do torrent-play-poc) atras do nginx,
# sem porta publicada. O player NAO carrega modelo: a traducao ao vivo da legenda passa pelo
# AniDeck (`/api/v1/translator`), que acorda o translator efemero via hub e encaminha o
# `POST /cues`; sem ANIME=1/PTBR_SUBS=1 a rota existiria e o player mostraria a legenda em ingles
# para sempre — o mesmo tipo de fiacao morta que os guards do ANIME/PTBR_SUBS evitam. Aborta AQUI,
# antes de gravar o .env.
if [ "${PLAYER:-0}" = "1" ] && [ "$ANIME" != "1" ]; then
  echo "!! PLAYER=1 exige ANIME=1: a traducao ao vivo passa pelo AniDeck (control plane), que so'" >&2
  echo "   existe com o anime-tracker. Ligue o anime-tracker (ANIME=1) ou desligue o player com" >&2
  echo "   PLAYER=0." >&2
  exit 1
fi
if [ "${PLAYER:-0}" = "1" ] && [ "${PTBR_SUBS:-0}" != "1" ]; then
  echo "!! PLAYER=1 exige PTBR_SUBS=1: o player chama o AniDeck (POST /cues via /api/v1/translator)" >&2
  echo "   para traduzir a legenda ao vivo — ele nao carrega modelo nenhum. Ligue as legendas" >&2
  echo "   (responda 's' em 'Legendas PT-BR' ou rode com PTBR_SUBS=1) ou desligue o player com" >&2
  echo "   PLAYER=0." >&2
  exit 1
fi
# PLAYER_TOKEN: segredo do player (16+ chars). Preserva o do .env anterior — reescrever o token a
# cada rodada derrubaria toda sessao aberta no player. Sem ele, o setup GERA (48 hex) e grava no
# .env; com menos de 16 chars aborta, porque o token e' o unico controle de acesso do service.
if [ -z "${PLAYER_TOKEN:-}" ] && [ -f .env ]; then
  PLAYER_TOKEN="$(sed -n 's/^PLAYER_TOKEN=//p' .env | head -1)"
fi
if [ "${PLAYER:-0}" = "1" ]; then
  if [ -z "${PLAYER_TOKEN:-}" ]; then
    PLAYER_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
    echo "   player: PLAYER_TOKEN gerado (48 chars, gravado no .env — nao aparece no resumo)"
  elif [ "${#PLAYER_TOKEN}" -lt 16 ]; then
    echo "!! PLAYER_TOKEN com ${#PLAYER_TOKEN} char(s): o minimo e' 16 (e' o unico controle de" >&2
    echo "   acesso do player). Rode com PLAYER_TOKEN=<16+ chars> ou deixe vazio para o setup" >&2
    echo "   gerar um." >&2
    exit 1
  fi
fi
# TRANSLATION_JOB_TOKEN: segredo compartilhado entre o AniDeck e o translator executor
# (X-Translation-Token no callback autenticado e no POST /jobs). Preserva o do .env anterior —
# reescrever a cada rodada invalidaria o token que o translator/AniDeck ja' usam. Gera 48 hex
# quando o translator esta habilitado (ANIME=1 e PTBR_SUBS=1); o print do .env mascara o valor e
# ele nunca vai para argv/log. O callback padrao aponta para o AniDeck na media_net.
if [ -z "${TRANSLATION_JOB_TOKEN:-}" ] && [ -f .env ]; then
  TRANSLATION_JOB_TOKEN="$(sed -n 's/^TRANSLATION_JOB_TOKEN=//p' .env | head -1)"
fi
if [ "$ANIME" = "1" ] && [ "${PTBR_SUBS:-0}" = "1" ] && [ -z "${TRANSLATION_JOB_TOKEN:-}" ]; then
  TRANSLATION_JOB_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
  echo "   translator: TRANSLATION_JOB_TOKEN gerado (48 chars, gravado no .env — nao aparece no resumo)"
fi
if [ -z "${ANIDECK_CALLBACK_URL:-}" ] && [ -f .env ]; then
  ANIDECK_CALLBACK_URL="$(sed -n 's/^ANIDECK_CALLBACK_URL=//p' .env | head -1)"
fi
ANIDECK_CALLBACK_URL="${ANIDECK_CALLBACK_URL:-http://anideck:8481/api/v1/events/translation-job}"
export TRANSLATION_JOB_TOKEN ANIDECK_CALLBACK_URL
# PLAYER_IMAGE / PLAYER_VERSION / PLAYER_FROM_SOURCE: a imagem do player vem PUBLICADA
# (ghcr.io/ravileal/liveplay:<PLAYER_VERSION>) — compilar do checkout virou override. Os tres
# preservam o valor do .env anterior porque o setup reescreve o arquivo INTEIRO a cada rodada; sem
# isso a rodada seguinte trocaria a versao que o operador escolheu pelo default.
# PLAYER_IMAGE e' o REPOSITORIO (sem tag): a tag e' PLAYER_VERSION, e um valor com tag no fim
# geraria `img:tag:tag` no compose — aborta em vez de adivinhar.
if [ -f .env ]; then
  [ -n "${PLAYER_VERSION:-}" ] || PLAYER_VERSION="$(sed -n 's/^PLAYER_VERSION=//p' .env | head -1)"
  [ -n "${PLAYER_IMAGE:-}" ] || PLAYER_IMAGE="$(sed -n 's/^PLAYER_IMAGE=//p' .env | head -1)"
  [ -n "${PLAYER_FROM_SOURCE:-}" ] || PLAYER_FROM_SOURCE="$(sed -n 's/^PLAYER_FROM_SOURCE=//p' .env | head -1)"
fi
PLAYER_IMAGE="${PLAYER_IMAGE:-ghcr.io/ravileal/liveplay}"
# A tag e' VERBATIM a publicada no GHCR. O player versiona com prefixo `v` (v0.3.11, v0.3.10, ...),
# entao `PLAYER_VERSION=0.3.11` aponta para uma tag que nao existe e o deploy morre num pull — o
# mesmo buraco que a 0.1.0 sem o `v` deixou aberto no job `journey`. Copie a tag da lista do pacote.
PLAYER_VERSION="${PLAYER_VERSION:-v0.6.17}"
PLAYER_FROM_SOURCE="${PLAYER_FROM_SOURCE:-0}"
case "$PLAYER_VERSION" in
  latest|local)
    echo "!! PLAYER_VERSION='$PLAYER_VERSION' e' mutavel — pine uma versao exata publicada (ex.: v0.6.17)." >&2
    exit 1
    ;;
esac
case "${PLAYER_IMAGE##*/}" in
  *:*)
    echo "!! PLAYER_IMAGE='$PLAYER_IMAGE' carrega tag: a tag e' PLAYER_VERSION (o compose junta" >&2
    echo "   \${PLAYER_IMAGE}:\${PLAYER_VERSION}). Use o repositorio puro, ex.: ghcr.io/ravileal/liveplay." >&2
    exit 1
    ;;
esac
case "$PLAYER_FROM_SOURCE" in
  0 | 1) ;;
  *)
    echo "!! PLAYER_FROM_SOURCE='$PLAYER_FROM_SOURCE' invalido: 0 = imagem publicada (default)," >&2
    echo "   1 = compila do checkout. Sem valor claro o setup nao escolhe por voce." >&2
    exit 1
    ;;
esac
export PLAYER PLAYER_TOKEN PLAYER_IMAGE PLAYER_VERSION PLAYER_FROM_SOURCE

# PROXY=1 (opt-in): liga o proxy transparente do hub (override docker-compose.proxy.yml) e faz o
# seerr enxergar o name `sonarr` no hub em vez do Sonarr real — fase 1: so' seerr -> sonarr.
# O proxy roda DENTRO do hub, entao PROXY=1 implica HUB=1 (feito aqui, ANTES do COMPOSE_F ser
# montado). Preserva a flag do .env anterior, como HUB.
if [ -z "${PROXY:-}" ] && [ -f .env ]; then
  PROXY="$(sed -n 's/^PROXY=//p' .env | head -1)"
fi
PROXY="${PROXY:-0}"
# PROXY_SUBNET/PROXY_HUB_IP/PROXY_IP_RANGE: rede, IP do hub e faixa dinamica usados pelo proxy.
# Preserva o valor do .env anterior como PROXY/HUB, e exporta para que o render do compose (e o
# `.env` gravado abaixo) vejam os mesmos valores que o setup usou.
#
# Os tres andam JUNTOS: o IP estatico do hub exige um ip_range fora do pool, e o ip_range tem que
# cair DENTRO do subnet. Trocar so o subnet deixava o ip_range default (10.42.0.128/25) fora da
# rede e o compose morria com "invalid ip_range". O ip_range e' derivado do subnet quando ninguem
# define (metade de cima: 10.44.0.0/24 -> 10.44.0.128/25).
if [ -f .env ]; then
  [ -z "${PROXY_SUBNET:-}" ] && PROXY_SUBNET="$(sed -n 's/^PROXY_SUBNET=//p' .env | head -1)"
  [ -z "${PROXY_HUB_IP:-}" ] && PROXY_HUB_IP="$(sed -n 's/^PROXY_HUB_IP=//p' .env | head -1)"
  [ -z "${PROXY_IP_RANGE:-}" ] && PROXY_IP_RANGE="$(sed -n 's/^PROXY_IP_RANGE=//p' .env | head -1)"
fi
PROXY_SUBNET="${PROXY_SUBNET:-10.42.0.0/24}"
# O hub tambem e' derivado do subnet quando ninguem define (2o host: 10.44.0.0/24 -> 10.44.0.2).
# Sem isso, definir so' PROXY_SUBNET (ex.: o e2e, p/ fugir do 10.42.0.0/24 de um stack vivo) deixava
# o hub com o IP default FORA da rede -> o compose morria com "invalid ipv4_address".
if [ -z "${PROXY_HUB_IP:-}" ]; then
  PROXY_HUB_IP="$(python3 - "$PROXY_SUBNET" <<'PY' 2>/dev/null || true
import ipaddress, sys
print(list(ipaddress.ip_network(sys.argv[1], strict=False).hosts())[1])
PY
)"
fi
PROXY_HUB_IP="${PROXY_HUB_IP:-10.42.0.2}"
if [ -z "${PROXY_IP_RANGE:-}" ]; then
  PROXY_IP_RANGE="$(python3 - "$PROXY_SUBNET" <<'PY' 2>/dev/null || true
import ipaddress, sys
print(list(ipaddress.ip_network(sys.argv[1], strict=False).subnets(1))[1])
PY
)"
fi
PROXY_IP_RANGE="${PROXY_IP_RANGE:-10.42.0.128/25}"
if [ "$PROXY" = "1" ] && [ "$HUB" != "1" ]; then
  HUB=1
  echo "   PROXY=1: HUB=1 implicado (o proxy roda dentro do hub)"
fi
# HUB=1: o diretorio de commands do executor e' do HOST (quem resolve o bind mount e' o daemon) e
# o hub o monta em /scripts. Conferir AQUI — antes de gravar .env e antes do --no-up: o caminho e'
# escrito por este script, e um diretorio inexistente so' apareceria na primeira entrega, como
# exit 64 (unknown command) com o evento ja consumido e o hub reportando "healthy". O CONTEUDO do
# diretorio e a combinacao com a image do hub exigem docker e ficam no pre-flight, antes do up.
if [ "$HUB" = "1" ] && [ ! -d "$HUB_SCRIPTS_DIR" ]; then
  echo "ERRO: HUB_SCRIPTS_DIR=$HUB_SCRIPTS_DIR nao existe — o hub subiria sem nenhum command." >&2
  exit 1
fi
# HUB_PROXY e' o path DENTRO do container passado ao `--proxy-config`: VAZIO deixa o proxy OFF e
# /data/proxy.json (exportado pelo setup com PROXY=1) liga a interceptacao na interpolacao.
HUB_PROXY=""
[ "$PROXY" = "1" ] && HUB_PROXY="/data/proxy.json"
export PROXY HUB HUB_PROXY PROXY_SUBNET PROXY_HUB_IP PROXY_IP_RANGE

# Idem para o projeto do compose: sem isto, um clone cujo projeto foi fixado na 1a rodada volta
# a derivar do nome do diretorio na rodada seguinte (o e2e roda no diretorio 'stack' com projeto
# 'e2e' — e o projeto errado faz o compose enxergar tudo como orfao).
# NOMEADO = veio do ambiente ou do .env (alguem escolheu o nome). NAO nomeado = derivado do
# diretorio, que e' o caso do prod. A distincao importa pro NAME_PREFIX logo abaixo.
# Resolvido AQUI (antes do render do events.json) porque o ephemeral_services do translator
# precisa do nome REAL do container (`<prefixo>translator`), que deriva deste projeto.
if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
  PROJECT_NAMED=1
elif [ -f .env ] && [ -n "$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' .env | head -1)" ]; then
  COMPOSE_PROJECT_NAME="$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' .env | head -1)"
  PROJECT_NAMED=1
elif [ -n "${EVENT_HUB_PIPELINE:-}" ]; then
  # Zero-config (Frente H): em modo pipeline sem projeto explicito, o nome e'
  # gerado por run — sufixo do EVENT_HUB_RUN_ID ou rand hex — em vez de derivar
  # do diretorio (num clone /work todos os runs colidiriam no projeto "work").
  # PROJECT_NAMED=1 abaixo faz o NAME_PREFIX derivar media-stack-<sufixo>-.
  _auto_suffix="$(printf '%s' "${EVENT_HUB_RUN_ID:-}" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9')"
  if [ -z "$_auto_suffix" ]; then
    _auto_suffix="$(openssl rand -hex 3 2>/dev/null | tr -cd 'a-z0-9' || true)"
  fi
  [ -n "$_auto_suffix" ] || _auto_suffix="run$$"
  COMPOSE_PROJECT_NAME="media-stack-${_auto_suffix}"
  PROJECT_NAMED=1
  echo "   projeto automatico (zero-config): COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME"
  unset _auto_suffix
else
  COMPOSE_PROJECT_NAME="$(basename "$PWD" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9_-]//g')"
  PROJECT_NAMED=0
fi
export COMPOSE_PROJECT_NAME

# O hub monta ./events.json (a tabela de rotas do POST /ingest) e o arquivo vive versionado em
# scripts/. O compose nao monta de scripts/ direto porque o ./events.json local e' o ponto de
# customizacao do deploy — entao a copia e' responsabilidade do setup. Sem ela o Docker cria um
# DIRETORIO vazio no lugar do arquivo e o hub morre no boot ("Is a directory (os error 21)"),
# em crash-loop — visto no build limpo do e2e. O rm -rf cobre justamente esse diretorio.
# O render (scripts/events-render.py) tira do deploy os subscribers cujo SERVICO nao existe neste
# flavor: no prod (plex) o `media.imported` levava o webhook do translator (servico ausente) e o
# command `jellyfin-refresh` (sem JELLYFIN_API_KEY) — delivery impossivel, 4 retries por evento.

# PIPELINE_FLAVORS: lista separada por virgula dos pipelines a declarar (default
# anideck,media-stack,event-hub + as releases explicitas). Resolvido AQUI, fora do bloco HUB=1, porque o heredoc do
# .env sempre expande a variavel: com HUB=0 e ela unset, `set -u` derrubava o setup em "unbound
# variable" antes de qualquer config ser gravada. Preserva a flag do .env anterior, como
# ANIME/DEPLOY_AUTO.
if [ -z "${PIPELINE_FLAVORS:-}" ] && [ -f .env ]; then
  PIPELINE_FLAVORS="$(sed -n 's/^PIPELINE_FLAVORS=//p' .env | head -1)"
fi
# `event-hub` aqui e' o ID do pipeline declarado no events.json (contrato de config), nao o nome
# do binario/imagem — manter para nao quebrar GET/POST /pipelines/event-hub.
PIPELINE_FLAVORS="${PIPELINE_FLAVORS:-anideck,media-stack,event-hub,anideck-release,liveplay-release,nervature-release,nervature-packages-release,translator-release}"
export PIPELINE_FLAVORS

# TRANSLATOR_CONTAINER: nome real do container do translator (com NAME_PREFIX de instancia
# secundaria). O render precisa dele para o ephemeral_services do hub. Espelha a resolucao do
# bloco de isolamento mais abaixo (env/.env gravado tem prioridade; projeto nomeado sem prefixo
# gravado deriva `<projeto>-`), sem antecipar as portas/zero-config que ficam no lugar delas.
_translator_prefix="${NAME_PREFIX:-}"
_translator_recorded=0
if [ -f .env ] && grep -q '^NAME_PREFIX=' .env; then
  _translator_recorded=1
  if [ -z "$_translator_prefix" ]; then
    _translator_prefix="$(sed -n 's/^NAME_PREFIX=//p' .env | head -1)"
  fi
fi
if [ "$_translator_recorded" != "1" ] && [ -z "$_translator_prefix" ] && [ "${PROJECT_NAMED:-0}" = "1" ]; then
  _translator_prefix="${COMPOSE_PROJECT_NAME}-"
fi
TRANSLATOR_CONTAINER="${_translator_prefix}translator"
unset _translator_prefix _translator_recorded
export TRANSLATOR_CONTAINER TRANSLATION_JOB_TOKEN ANIDECK_CALLBACK_URL

if [ "$HUB" = "1" ]; then
  rm -rf ./events.json
  # PTBR_SUBS resolvido aqui (o bloco dele vem depois): quem tem translator (ANIME=1 +
  # PTBR_SUBS=1) declara o servico efemero no hub e o render injeta ephemeral_services.
  _ptbr="${PTBR_SUBS:-}"
  if [ -z "$_ptbr" ] && [ -f .env ]; then
    _ptbr="$(sed -n 's/^PTBR_SUBS=//p' .env | head -1)"
  fi
  _events_extra=()
  if [ "${_ptbr:-0}" = "1" ] && [ "$ANIME" = "1" ]; then
    _events_extra+=(--with translator --translator-container "$TRANSLATOR_CONTAINER" \
      --translator-gate-port "${TRANSLATOR_GATE_PORT:-8091}")
  fi
  # ANIME=1 acrescenta os topicos e o producer do anime + o subscriber webhook da api do
  # anideck (o render base fica byte a byte igual ao de antes). Sem a flag o events.json
  # renderizado nao cita download.* nem o servico `anideck` — e' o ANIME=0 que garante o
  # prod intocado.
  # E tira o Sonarr do flavor (`--without sonarr`): com ANIME=1 ele nao sobe (profile `series` do
  # override), entao license-br/prioritize-episodes/progressive-import sairiam como delivery
  # impossivel e o executor os listaria como command obrigatorio sem ter a quem falar.
  if [ "$ANIME" = "1" ]; then
    _events_extra+=(--with anideck --anime --without sonarr)
  fi
  # DEPLOY_AUTO=1 acrescenta os pipelines comuns/de release (etapas `capture`/`deploy` e
  # publish/smoke/promote/prune explicitas) e os topicos observaveis. Sem rotina automatica:
  # nenhuma activity periodica de publish/deploy. Nao ha' subscriber estatico na cadeia: quem
  # executa as etapas e' o motor do hub. Sem a flag o render descarta o bloco e o events.json
  # sai identico.
  if [ "$DEPLOY_AUTO" = "1" ]; then
    _events_extra+=(--deploy --pipelines "$PIPELINE_FLAVORS")
  fi
  python3 scripts/events-render.py scripts/events.json ./events.json --stack "$STACK" "${_events_extra[@]}"
fi

# O proxy le ./proxy.json (destinos/bypass da interceptacao) e o arquivo vive versionado em
# scripts/. Mesmo padrao do events.json: o rm -rf cobre o DIRETORIO vazio que o Docker cria no
# lugar do arquivo ausente. So' com PROXY=1 (que ja' implica HUB=1).
if [ "$PROXY" = "1" ]; then
  rm -rf ./proxy.json
  cp scripts/proxy.json ./proxy.json
  echo "   proxy.json: copiado de scripts/ (destinos do proxy)"
fi

# VPN provider. There is no VPN service in the base compose: it comes from
# docker-compose.vpn-gluetun.yml, which the setup always passes. The engine is gluetun, running
# whatever WireGuard config VPN_CONF points at (default: a WARP identity registered by
# scripts/warp-register.py). To use another provider, put its .conf in vpn/ and set VPN_CONF.
# VPN=none runs without any VPN (the harness does that).
# The service exposes SOCKS5 on 1080 as `vpn` with the `warp` network alias kept, so VPN_PROXY
# (default socks5h://vpn:1080). An install with the old value gets it rewritten here.
if [ -z "${VPN:-}" ] && [ -f .env ]; then
  VPN="$(sed -n 's/^VPN=//p' .env | head -1)"
fi

# --- 4b. VPN: pergunta em 3 passos ---
PROGRESS_CUR="4b. VPN: pergunta em 3 passos"
#
# Antes o VPN tinha default silencioso (`gluetun` = WARP) e nunca perguntava: quem queria
# configurar outra VPN descobria depois que o setup ignorou a intencao e subiu o WARP.
#
# Agora o setup pergunta, na ordem que a decisao acontece:
#   1) vai usar VPN?                 (s/n)      -> s: gluetun   n: none
#   2) qual credencial?              (warp/outro)
#   3) (se outro) onde esta' o .conf?           -> o setup copia para vpn/ e resolve
#
# Em `--yes` (AUTOYES) o `ask` devolve o default e nao le' stdin: a rodada nao interativa fica
# igual a antes (gluetun + warp.conf). Quem roda o harness com VPN=none continua passando a env.
VPN_ESCOLHA="${VPN:-}"
if [ -z "$VPN_ESCOLHA" ]; then
  ask VPN_USA "Usar VPN? (s/n)" "s"
  case "$(echo "$VPN_USA" | tr 'A-Z' 'a-z')" in
    n|nao|não|no|none|0) VPN_ESCOLHA="none" ;;
    *)                   VPN_ESCOLHA="gluetun" ;;
  esac
fi

if [ "$VPN_ESCOLHA" = "gluetun" ]; then
  # Passo 2: qual credencial.
  #
  # A pergunta aceita as duas formas que o usuario pensa, em vez de exigir uma palavra-chave:
  #   [Enter]      -> WARP (o default; o warp-register.py gera a identidade Cloudflare)
  #   /caminho/x   -> .conf WireGuard de outro provedor (Proton, Mullvad, ...)
  #   outro/other  -> pergunta o caminho no passo 3, para quem prefere responder por palavra
  VPN_CRED="${VPN_CRED:-}"
  # so' pergunta a credencial se ninguem apontou um .conf pelo ambiente
  if [ -z "$VPN_CRED" ] && [ -z "${VPN_CONF:-}" ]; then
    ask VPN_CRED "Credencial da VPN ([Enter]=warp, ou o caminho do .conf)" ""
  fi
  case "${VPN_CRED:-}" in
    ""|warp|WARP|cloudflare|default)
      : # Enter / warp -> segue com vpn/warp.conf (o warp-register.py gera)
      ;;
    outro|other|OUTRO|Other)
      # resposta por palavra: pede o caminho (o que o usuario ja' sabe que precisa informar)
      ask VPN_CONF "Caminho do .conf WireGuard" "${VPN_CONF:-}"
      ;;
    *)
      # O usuario digitou um CAMINHO direto na pergunta da credencial — usa como o .conf.
      # E' o atalho: um Enter a menos para quem ja' sabe onde esta' o arquivo.
      VPN_CONF="$VPN_CRED"
      ;;
  esac
  # a partir daqui, ter caminho sem ter escolhido "outro" tambem e' legittimo (o caso acima)
  if [ -n "${VPN_CONF:-}" ] && [ "$VPN_CONF" != "vpn/warp.conf" ] && [ ! -f "$VPN_CONF" ]; then
    echo "!! VPN_CONF=$VPN_CONF nao encontrado" >&2
    exit 1
  fi
fi
VPN="${VPN_ESCOLHA:-gluetun}"
NETNS=""
TRANSMISSION_URL="${TRANSMISSION_URL:-http://transmission:9091/transmission/rpc}"

# Deploy command (DEPLOY_AUTO=1): projeto e servico do compose que a etapa `deploy` atualiza
# (sob comando/evento de release), e o directory do stack que o hub monta READ-ONLY em /stack
# no container do command.
# DEPLOY_PROJECT default = o projeto deste proprio compose; DEPLOY_SERVICE default vazio (o
# command sai 64 sem tocar em nada ate o operador escolher o servico); DEPLOY_STACK_DIR e' sempre
# o directory absoluto de onde o setup roda (e' o caminho do HOST que o daemon resolve no mount).
if [ -z "${DEPLOY_SERVICE:-}" ] && [ -f .env ]; then
  DEPLOY_SERVICE="$(sed -n 's/^DEPLOY_SERVICE=//p' .env | head -1)"
fi
DEPLOY_PROJECT="${DEPLOY_PROJECT:-$COMPOSE_PROJECT_NAME}"
DEPLOY_SERVICE="${DEPLOY_SERVICE:-}"
DEPLOY_STACK_DIR="${DEPLOY_STACK_DIR:-$(pwd)}"
case "$DEPLOY_STACK_DIR" in
  /*) ;;
  *) DEPLOY_STACK_DIR="$(pwd)/${DEPLOY_STACK_DIR#./}" ;;
esac
# DEPLOY_FILES (os -f do compose em /stack) e' derivado do COMPOSE_F mais abaixo, depois da
# cadeia de overrides fechar.
# Healthcheck do deploy (blue/green): se definido, o deploy so' declara sucesso depois do
# endpoint responder; se falhar, faz rollback para a imagem anterior.
DEPLOY_HEALTH_URL="${DEPLOY_HEALTH_URL:-}"
if [ -z "$DEPLOY_HEALTH_URL" ] && [ "${DEPLOY_SERVICE:-}" = "anideck" ]; then
  DEPLOY_HEALTH_URL="http://anideck:8481/health"
fi
DEPLOY_HEALTH_RETRIES="${DEPLOY_HEALTH_RETRIES:-12}"
DEPLOY_HEALTH_DELAY="${DEPLOY_HEALTH_DELAY:-5}"
# Limpeza de imagens antigas apos deploy bem-sucedido (apos o health gate): remove as
# imagens do repositorio do servico alem das retidas para rollback (atual + N anteriores).
DEPLOY_PRUNE_OLD_IMAGES="${DEPLOY_PRUNE_OLD_IMAGES:-1}"
DEPLOY_KEEP_PREVIOUS_IMAGES="${DEPLOY_KEEP_PREVIOUS_IMAGES:-1}"
# O deploy usa o artefato que o stage anterior publicou (capture/build) em vez da
# ANIME_IMAGE do .env — e' o que faz os modos remote/local/gated da pipeline valerem.
DEPLOY_USE_ARTIFACT="${DEPLOY_USE_ARTIFACT:-1}"
# Modo gated da pipeline: fonte do checkout (o ref vem do input do run quando
# SOURCE_REF esta' vazio) e o token de clone para repo privado.
REPO_URL="${REPO_URL:-https://github.com/ravileal/AniDeck.git}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
export DEPLOY_PROJECT DEPLOY_SERVICE DEPLOY_STACK_DIR DEPLOY_FILES DEPLOY_HEALTH_URL DEPLOY_HEALTH_RETRIES DEPLOY_HEALTH_DELAY DEPLOY_PRUNE_OLD_IMAGES DEPLOY_KEEP_PREVIOUS_IMAGES DEPLOY_USE_ARTIFACT REPO_URL GITHUB_TOKEN

# O executor do hub roda `docker run --network <nome>`: precisa do nome COMPLETO da rede, que o
# Docker prefixa com o projeto. O default antigo era "media_net" cru, que so' existe se o projeto
# se chamar "media" — em qualquer clone com projeto proprio (e2e, prod) o container nao subia e a
# entrega morria em permanent_failure ("network media_net not found").
HUB_EXECUTOR_NETWORK="${HUB_EXECUTOR_NETWORK:-${COMPOSE_PROJECT_NAME}_media_net}"
export HUB_EXECUTOR_NETWORK
TRANSMISSION_HOST="${TRANSMISSION_HOST:-transmission}"
export TRANSMISSION_URL TRANSMISSION_HOST
if [ -z "${VPN_CONF:-}" ] && [ -f .env ]; then
  VPN_CONF="$(sed -n 's/^VPN_CONF=//p' .env 2>/dev/null | head -1)"
fi
VPN_CONF="${VPN_CONF:-vpn/warp.conf}"

# --- VPN: aceitar um .conf de QUALQUER lugar e trazer para vpn/ ---
#
# Antes: o setup exigia que o arquivo JA' estivesse em vpn/ (so' esse diretorio e' montado em
# /vpn). Passar um caminho de fora quebrava em silencio: o `basename` virava /vpn/<nome>, o
# arquivo nao estava montado ali, e o gluetun falhava dizendo que o .conf nao existia — sem
# ligacao obvia com o caminho que voce passou.
#
# Agora: ponha o .conf onde ele estiver e aponte. O setup COPIA para vpn/ e ajusta o valor.
#   VPN_CONF=~/Downloads/proton.conf ./setup.sh
VPN_ORIGEM=""   # de onde o arquivo veio, quando houve copia (para a mensagem final)
if [ "$VPN" = "gluetun" ] && [ -f "$VPN_CONF" ]; then
  # caminho canonico do diretorio montado (compara realpath: `vpn/`, `./vpn` e o absoluto sao
  # o mesmo lugar, e copiar um arquivo sobre ele mesmo daria "same file")
  VPN_DIR_ABS="$(cd vpn 2>/dev/null && pwd || echo "$(pwd)/vpn")"
  CONF_DIR="$(cd "$(dirname "$VPN_CONF")" 2>/dev/null && pwd || echo "")"
  if [ "$CONF_DIR" != "$VPN_DIR_ABS" ]; then
    NOME_CONF="$(basename "$VPN_CONF")"
    mkdir -p vpn
    if [ -e "vpn/$NOME_CONF" ] && [ "$(readlink -f "$VPN_CONF")" != "$(readlink -f "vpn/$NOME_CONF")" ]; then
      # Se o conteudo for IDENTICO, nao ha' o que decidir: ja' foi copiado antes, so' segue.
      # (sem isto, rodar o setup duas vezes com o mesmo arquivo abortava na segunda.)
      if cmp -s "$VPN_CONF" "vpn/$NOME_CONF"; then
        VPN_CONF="vpn/$NOME_CONF"
        CONF_JA_COPIADO=1
        echo "   VPN: vpn/$NOME_CONF ja' esta' igual ao de origem — usando o existente"
      else
        echo "!! vpn/$NOME_CONF ja' existe e e' outro arquivo — nao vou sobrescrever" >&2
        echo "   renomeie o novo ($NOME_CONF) ou remova o antigo de vpn/" >&2
        exit 1
      fi
    fi
    if [ "${CONF_JA_COPIADO:-0}" != "1" ]; then
      cp "$VPN_CONF" "vpn/$NOME_CONF" || { echo "!! falhou copiar $VPN_CONF para vpn/" >&2; exit 1; }
      chmod 600 "vpn/$NOME_CONF"   # tem chave privada
      VPN_ORIGEM="$VPN_CONF"
      VPN_CONF="vpn/$NOME_CONF"
      echo "   VPN: $VPN_ORIGEM copiado para $VPN_CONF (600, gitignored)"
    fi
  fi
fi

# caminho dentro do container: e' o diretorio vpn/ montado em /vpn
VPN_CONF_FILE="/vpn/$(basename "$VPN_CONF")"
export VPN VPN_CONF VPN_CONF_FILE VPN_ORIGEM

# Isolamento opcional de nomes e portas. Vazio = comportamento do prod (default
# vem do proprio compose). O e2e usa NAME_PREFIX=e2e- e as portas alternativas
# pra nao colidir com os containers/portas de producao na mesma maquina.
# Resolvido AQUI (antes da cadeia do compose) porque o overlay de ingress da instancia secundaria
# depende do NAME_PREFIX — o alias `<prefixo>-tracker` que o nginx de producao procura na rede
# `ingress` sai deste valor.
for v in NAME_PREFIX NGINX_HTTP_PORT NGINX_ALT_PORT PLEX_PORT JELLYFIN_HTTP_PORT; do
  if [ -z "${!v:-}" ] && [ -f .env ]; then
    # ".env tem a chave" e' uma DECISAO gravada: NAME_PREFIX vazio ali significa "sem prefixo"
    # e nao pode ser re-derivado depois. Sem esta marca, um clone sem COMPOSE_PROJECT_NAME
    # explicito rodava a 1a vez sem prefixo e a 2a com `<projeto>-`, renomeando todos os
    # containers (e recriando-os) na segunda execucao.
    grep -q "^$v=" .env && [ "$v" = "NAME_PREFIX" ] && NAME_PREFIX_RECORDED=1
    printf -v "$v" '%s' "$(sed -n "s/^$v=//p" .env | head -1)"
  fi
  # garante que existe mesmo vazia: cada flavor usa so' parte destes portos, e o heredoc do
  # .env expande todos — com set -u, um indefinido derruba o setup
  printf -v "$v" '%s' "${!v:-}"
  export "${v?}"
done

# Zero-config de portas (Frente H, so' modo pipeline): porta vazia (sem input
# nem .env) e' sondada no daemon — quem publica porta no host e' container, e
# `docker ps` ve todos (producao incluida) de qualquer netns. Ocupada cai para
# a proxima livre e o valor resolvido e' o gravado no .env; livre mantem a
# base (80/32560) explicitada. Fora do pipeline, vazio segue vazio (default
# do compose, comportamento legado do setup direto).
if [ -n "${EVENT_HUB_PIPELINE:-}" ]; then
  _next_free_port() { # _next_free_port <base> [exclude] — proxima porta sem publicacao no daemon (nem a excluida)
    local _p="$1" _ex="${2:-}" _n=0
    while [ "$_n" -lt 50 ]; do
      if [ "$_p" != "$_ex" ] && ! docker ps --format '{{.Ports}}' 2>/dev/null | grep -qE "(^|[^0-9])${_p}->"; then
        printf '%s' "$_p"
        return 0
      fi
      _p=$((_p + 1))
      _n=$((_n + 1))
    done
    return 1
  }
  _port_in_use() { docker ps --format '{{.Ports}}' 2>/dev/null | grep -qE "(^|[^0-9])${1}->"; }
  if [ -z "${NGINX_HTTP_PORT:-}" ]; then
    NGINX_HTTP_PORT="$(_next_free_port 80 "${NGINX_ALT_PORT:-}")" || { echo "ERRO: nenhuma porta livre em 80..129 para o NGINX_HTTP_PORT automatico" >&2; exit 1; }
    export NGINX_HTTP_PORT
    echo "   porta automatica (zero-config): NGINX_HTTP_PORT=$NGINX_HTTP_PORT"
  elif _port_in_use "$NGINX_HTTP_PORT"; then
    _new_port="$(_next_free_port "$NGINX_HTTP_PORT" "${NGINX_ALT_PORT:-}")" || { echo "ERRO: nenhuma porta livre a partir de NGINX_HTTP_PORT=$NGINX_HTTP_PORT" >&2; exit 1; }
    echo "AVISO: porta explicita ocupada NGINX_HTTP_PORT=$NGINX_HTTP_PORT no host; usando a proxima livre $_new_port (zero-config)" >&2
    NGINX_HTTP_PORT="$_new_port"
    export NGINX_HTTP_PORT
    unset _new_port
  fi
  if [ -z "${NGINX_ALT_PORT:-}" ]; then
    NGINX_ALT_PORT="$(_next_free_port 32560 "$NGINX_HTTP_PORT")" || { echo "ERRO: nenhuma porta livre em 32560..32609 para o NGINX_ALT_PORT automatico" >&2; exit 1; }
    export NGINX_ALT_PORT
    echo "   porta automatica (zero-config): NGINX_ALT_PORT=$NGINX_ALT_PORT"
  elif _port_in_use "$NGINX_ALT_PORT"; then
    _new_port="$(_next_free_port "$NGINX_ALT_PORT" "$NGINX_HTTP_PORT")" || { echo "ERRO: nenhuma porta livre a partir de NGINX_ALT_PORT=$NGINX_ALT_PORT" >&2; exit 1; }
    echo "AVISO: porta explicita ocupada NGINX_ALT_PORT=$NGINX_ALT_PORT no host; usando a proxima livre $_new_port (zero-config)" >&2
    NGINX_ALT_PORT="$_new_port"
    export NGINX_ALT_PORT
    unset _new_port
  fi
  unset -f _next_free_port _port_in_use
  unset -f _next_free_port
fi

# The stack file is ALWAYS named explicitly: `-f` replaces compose's default file list, so
# adding any other file (the VPN provider) to a plex install would silently drop
# docker-compose.yml — and compose then fails with "service transmission has neither an image
# nor a build context".
COMPOSE_F="-f docker-compose.yml"
[ "$STACK" = "jellyfin" ] && COMPOSE_F="-f docker-compose.jellyfin.yml"
# STACK=headless: o base continua sendo o docker-compose.yml (o do plex) e este overlay manda os
# quatro nomes de media server para o profile `media` — o `up` sem `--profile media` nao cria nem
# `plex`, nem `jellyfin`, nem `sonarr`, nem `seerr` (o ANIME=1 ja' estaciona os dois ultimos por
# outro profile; aqui o motivo e' o flavor, nao o fluxo de serie).
[ "$STACK" = "headless" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.headless.yml"
# os dois -f juntos: todo uso de $COMPOSE_F abaixo ja herda o override
[ "$HUB" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.hub.yml"
# ANIME=1: o producer do download.completed (hook + HUB_INGEST_URL no transmission). Entra
# depois do hub (e' o par dele) e antes do proxy. Com ANIME=0 o file nem e' passado, entao o
# compose renderizado fica identico ao de antes da task.
[ "$ANIME" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.anime.yml"
[ "$ANIME" = "1" ] && [ "$ANIME_DB_CLIENT" = "libsql" ] && COMPOSE_F="$COMPOSE_F --profile anime-db"
# INSTANCIA SECUNDARIA (NAME_PREFIX nao vazio): o nginx de PRODUCAO tem um bloco
# `server_name anime2.*` que faz `proxy_pass http://anime2-tracker:8481` na rede EXTERNA `ingress`.
# Esse nome so' resolve se o tracker DESTA instancia estiver na `ingress` com o alias
# `<prefixo sem hifen>-tracker` — era o `docker network connect --alias` digitado a mao, que sumia
# a cada container recriado. O setup passa a faze-lo sozinho (bloco depois do `up`).
#
# POR QUE NAO UM OVERLAY DO COMPOSE: anexar o service a uma rede pelo compose leva junto o ALIAS DO
# NOME DO SERVICO — o container ficaria com `anideck` na `ingress`, e o nginx de producao
# (que esta' nas duas redes) passaria a resolver `anideck` para o tracker da INSTANCIA: o
# `anime.localhost` do prod responderia com o banco da instancia, 200 e silencioso. O
# `docker network connect --alias` publica SO' o alias pedido.
#
# Vale so' com prefixo E ANIME=1 (sem tracker nao ha' o que publicar). No prod (NAME_PREFIX vazio)
# nada acontece: nenhum alias, nenhuma conexao nova, o compose intocado.
INGRESS_TRACKER_ALIAS=""
INGRESS_NGINX_ALIAS=""
if [ -n "${NAME_PREFIX:-}" ] && [ "$ANIME" = "1" ]; then
  _ingress_base="${NAME_PREFIX%/}"
  _ingress_base="${_ingress_base%-}"          # "anime2-" -> "anime2"
  INGRESS_TRACKER_ALIAS="$(printf '%s' "$_ingress_base" | tr -d '-')-tracker"
  INGRESS_NGINX_ALIAS="${_ingress_base}-nginx"
  unset _ingress_base
fi
export INGRESS_TRACKER_ALIAS INGRESS_NGINX_ALIAS
# o proxy vive DENTRO do hub, entao entra depois do -f do hub
[ "$PROXY" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.proxy.yml"
# DNS=1: resolver dos nomes de LAN (wildcard -> ingress). Servico proprio, independente do resto;
# entra antes do -f do nginx-conf, que fica sempre por ultimo.
[ "${DNS:-0}" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.dns.yml"
# PTBR_SUBS=1 + ANIME=1: overlay do translator (executor efemero do control plane no AniDeck).
# Vale nos dois flavors: antes o service vivia no overlay do jellyfin e nao existia em stack Plex.
# ffmpeg externo: so' entra na cadeia quando ha' algum consumer (translator ou player); o service
# one-shot popula o volume e os dois leem /opt/ffmpeg somente-leitura. Entra ANTES dos overlays
# dos consumers para que o depends_on deles referencie um service ja' declarado.
if [ "${PTBR_SUBS:-0}" = "1" ] || [ "${PLAYER:-0}" = "1" ]; then
  COMPOSE_F="$COMPOSE_F -f docker-compose.ffmpeg.yml"
fi
# O bloco `player` do overlay so' e' ativado quando ha' imagem: sem PLAYER=1 ele ficaria
# sem image/build (o image vem do overlay do player). Preserva perfis ja' escolhidos.
COMPOSE_PROFILES="${COMPOSE_PROFILES:-}"
if [ -f .env ]; then
  [ -n "$COMPOSE_PROFILES" ] || COMPOSE_PROFILES="$(sed -n 's/^COMPOSE_PROFILES=//p' .env | head -1)"
fi
if [ "${PLAYER:-0}" = "1" ]; then
  [[ ",${COMPOSE_PROFILES}," == *,ffmpeg-player,* ]] \
    || COMPOSE_PROFILES="${COMPOSE_PROFILES:+$COMPOSE_PROFILES,}ffmpeg-player"
else
  # re-run: um .env de deploy com player nao pode ressuscitar o profile quando PLAYER=0
  # (sem o overlay do player, o player do overlay ffmpeg ficaria sem image/build).
  if [[ ",${COMPOSE_PROFILES}," == *,ffmpeg-player,* ]]; then
    COMPOSE_PROFILES="$(printf '%s\n' "$COMPOSE_PROFILES" | tr ',' '\n' \
      | grep -vx 'ffmpeg-player' | paste -sd, - || true)"
  fi
fi
export COMPOSE_PROFILES
[ "${PTBR_SUBS:-0}" = "1" ] && [ "$ANIME" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.translator.yml"
# PLAYER=1: overlay do player (HLS atras do ingress, sem porta publicada). A traducao ao vivo
# passa pelo AniDeck (TRANSLATOR_URL default), que acorda o translator efemero via hub; o player
# nao declara depends_on do translator (um 503 mantem a legenda original). Com PLAYER=0 o file nem
# e' passado, entao o compose renderizado fica identico ao de antes.
[ "${PLAYER:-0}" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.player.yml"
# PLAYER_FROM_SOURCE=1: build do CHECKOUT em vez da imagem publicada. O -f entra depois do overlay
# do player (ele sobrescreve `build:` e o `image:` daquele service) e antes do nginx-conf, que fica
# sempre por ultimo. Com 0 o arquivo nem entra na cadeia, entao o compose nao olha o source tree.
[ "${PLAYER:-0}" = "1" ] && [ "${PLAYER_FROM_SOURCE:-0}" = "1" ] && COMPOSE_F="$COMPOSE_F -f docker-compose.player.source.yml"
# SEMPRE por ultimo: monta o conf GERADO do nginx (a cadeia de renders do passo 5b). Ficando por
# ultimo, nenhum outro -f consegue montar um conf intermediario.
COMPOSE_F="$COMPOSE_F -f docker-compose.nginx-conf.yml"

# VPN: gluetun needs a WireGuard config. scripts/warp-register.py creates a WARP one on the
# first run and keeps it in vpn/ (gitignored — it holds a private key). Fail loudly if it
# cannot: the way out is another provider's .conf (VPN_CONF).
case "$VPN" in
  gluetun)
    mkdir -p vpn
    if [ "$VPN_CONF" = "vpn/warp.conf" ]; then
      # idempotent: an existing config is kept, so a hand-placed one is never overwritten
      if ! python3 scripts/warp-register.py --out "$VPN_CONF"; then
        echo "!! could not prepare $VPN_CONF" >&2
        exit 1
      fi
    elif [ ! -f "$VPN_CONF" ]; then
      echo "!! VPN_CONF=$VPN_CONF nao encontrado" >&2
      echo "   aponte para o .conf WireGuard do seu provedor, de onde ele estiver:" >&2
      echo "     VPN_CONF=/caminho/proton.conf ./setup.sh" >&2
      echo "   (o setup copia para vpn/ e o gluetun le em $VPN_CONF_FILE)" >&2
      exit 1
    fi
    COMPOSE_F="$COMPOSE_F -f docker-compose.vpn-gluetun.yml -f docker-compose.vpn-netns.yml"
    NETNS=1
    # netns: o trafego ja' sai pelo tunel, entao o proxy do gluetun viraria proxy duplo
    VPN_PROXY=""
    export VPN_PROXY
    TRANSMISSION_URL="http://vpn:9091/transmission/rpc"
    TRANSMISSION_HOST="vpn"
    export TRANSMISSION_URL TRANSMISSION_HOST
    ;;
  none)
    : # no VPN service at all: the base compose has none and no provider file is passed
    ;;
  *)
    echo "!! VPN must be gluetun or none (got '$VPN')" >&2
    exit 1
    ;;
esac

# PLAYER=1: variaveis do service `player` (checkout de origem do build, RPC do transmission,
# translator e as opcoes do proprio player). Resolvidas AQUI, depois do bloco da VPN, porque em
# modo gluetun o TRANSMISSION_URL acabou de virar `vpn:9091` — o player tem que falar com o MESMO
# endereco que o nginx usa (o transmission vive no netns da vpn e o nome `transmission` nao
# resolve para a media_net). Preserva o valor do .env anterior: quem apontou outro checkout ou
# outro RPC nao perde a escolha na rodada seguinte.
if [ "${PLAYER:-0}" = "1" ]; then
  if [ -f .env ]; then
    [ -n "${PLAYER_BUILD_CONTEXT:-}" ] || PLAYER_BUILD_CONTEXT="$(sed -n 's/^PLAYER_BUILD_CONTEXT=//p' .env | head -1)"
    [ -n "${PLAYER_TRANSMISSION_URL:-}" ] || PLAYER_TRANSMISSION_URL="$(sed -n 's/^PLAYER_TRANSMISSION_URL=//p' .env | head -1)"
    [ -n "${PLAYER_TRANSLATOR_URL:-}" ] || PLAYER_TRANSLATOR_URL="$(sed -n 's/^PLAYER_TRANSLATOR_URL=//p' .env | head -1)"
    [ -n "${PLAYER_TRANSCODE:-}" ] || PLAYER_TRANSCODE="$(sed -n 's/^PLAYER_TRANSCODE=//p' .env | head -1)"
    [ -n "${PLAYER_SUB_TRANSLATE:-}" ] || PLAYER_SUB_TRANSLATE="$(sed -n 's/^PLAYER_SUB_TRANSLATE=//p' .env | head -1)"
    [ -n "${PLAYER_ALLOWED_ORIGINS:-}" ] || PLAYER_ALLOWED_ORIGINS="$(sed -n 's/^PLAYER_ALLOWED_ORIGINS=//p' .env | head -1)"
  fi
  PLAYER_BUILD_CONTEXT="${PLAYER_BUILD_CONTEXT:-../torrent-play-poc}"
  PLAYER_TRANSMISSION_URL="${PLAYER_TRANSMISSION_URL:-$TRANSMISSION_URL}"
  # Live passa pelo AniDeck (control plane): ele acorda o translator efemero pelo hub e encaminha
  # o POST /cues; um 503 mantem a legenda original no player.
  PLAYER_TRANSLATOR_URL="${PLAYER_TRANSLATOR_URL:-http://anideck:8481/api/v1/translator}"
  # O default legado gravado em .env (http://translator:8080) aponta direto para o translator,
  # que agora e' efemero (restart "no", parado pelo reaper do hub): connection refused em vez do
  # 503 do AniDeck e sem wake. Migra para o AniDeck; valores customizados seguem preservados.
  if [ "$PLAYER_TRANSLATOR_URL" = "http://translator:8080" ]; then
    echo "   player: PLAYER_TRANSLATOR_URL legado http://translator:8080 migrado para http://anideck:8481/api/v1/translator" >&2
    PLAYER_TRANSLATOR_URL="http://anideck:8481/api/v1/translator"
  fi
  PLAYER_TRANSCODE="${PLAYER_TRANSCODE:-auto}"
  PLAYER_SUB_TRANSLATE="${PLAYER_SUB_TRANSLATE:-auto}"
  PLAYER_ALLOWED_ORIGINS="${PLAYER_ALLOWED_ORIGINS:-}"
  # O player abre o arquivo PARCIAL pelo nome final: isso so' funciona com o modo in-place
  # (ANIME_INPLACE=1). Com incomplete-dir ligado o torrent fica em /downloads/incomplete e o
  # player so' ve' o file depois de terminar — funciona, mas perde o "assistir baixando".
  if [ "${ANIME_INPLACE:-0}" != "1" ]; then
    echo "   player: ANIME_INPLACE=0 — o transmission baixa em incomplete/ e o player so' enxerga" >&2
    echo "   o file na conclusao. Para assistir durante o download, use ANIME_INPLACE=1." >&2
  fi
fi
export PLAYER PLAYER_BUILD_CONTEXT PLAYER_TRANSMISSION_URL PLAYER_TRANSLATOR_URL \
       PLAYER_TRANSCODE PLAYER_SUB_TRANSLATE PLAYER_ALLOWED_ORIGINS

# COMPOSE_FILE lets a bare `docker compose` in this directory — `ps`, `logs`, and the harness's
# `down` — use the same file set the setup uses. Without it compose falls back to the default
# and misses the VPN file. Computed here, OUTSIDE the .env heredoc below: inside an unquoted
# heredoc `$( )` and backticks are expanded (and break the file's syntax).
COMPOSE_FILE="$(printf '%s' "$COMPOSE_F" | sed 's/ -f /:/g; s/^-f //')"
export COMPOSE_FILE
# DEPLOY_FILES: the SAME `-f` chain as paths INSIDE the executor container, where the stack
# directory is mounted at /stack. `:`-separated and in the same order as COMPOSE_F — the last
# override wins in compose, so reordering here would silently change the rendered stack. The
# `deploy` command uses this instead of assuming docker-compose.yml alone, which does not know
# the services declared only in an override (anime, hub, ...).
DEPLOY_FILES="$(printf '%s' "$COMPOSE_FILE" | sed 's|^|/stack/|; s|:|:/stack/|g')"
export DEPLOY_FILES

# pipeline (DEPLOY_AUTO=1): a captura usa a MESMA imagem publicada que o deploy puxa. Imagem e
# registry sao re-derivados a cada run (nunca lidos do .env): trocar ANIME_IMAGE move os dois
# lados juntos, em vez de deixar a captura presa na imagem antiga. Registry sai da propria
# referencia (ghcr.io/owner/img:tag -> ghcr.io); imagem local (sem "/") e' erro explicito quando
# o pipeline esta ligado. Credenciais sao opcionais e ficam no .env: registry publico nao usa.
# >>> pipeline-env >>>
PIPELINE_IMAGE="${PIPELINE_IMAGE:-$ANIME_IMAGE}"
if [ -z "${DEPLOY_REGISTRY:-}" ]; then
  case "$PIPELINE_IMAGE" in
    */*) DEPLOY_REGISTRY="${PIPELINE_IMAGE%%/*}" ;;
    *) DEPLOY_REGISTRY="" ;;
  esac
fi
# As credenciais NASCEM DEFINIDAS (vazias): sem .env anterior e sem env do stage,
# o heredoc do .env as expande sob set -u e o provision morria com
# "DEPLOY_REGISTRY_USER: unbound variable" num clone limpo (run 6 do hub).
DEPLOY_REGISTRY_USER="${DEPLOY_REGISTRY_USER:-}"
DEPLOY_REGISTRY_TOKEN="${DEPLOY_REGISTRY_TOKEN:-}"
if [ -z "${DEPLOY_REGISTRY_USER:-}" ] && [ -f .env ]; then
  DEPLOY_REGISTRY_USER="$(sed -n 's/^DEPLOY_REGISTRY_USER=//p' .env | head -1)"
fi
if [ -z "${DEPLOY_REGISTRY_TOKEN:-}" ] && [ -f .env ]; then
  DEPLOY_REGISTRY_TOKEN="$(sed -n 's/^DEPLOY_REGISTRY_TOKEN=//p' .env | head -1)"
fi
# Package signing secrets: empty defaults, preserved from previous .env, exported
# for compose interpolation and masked in the generated .env dump below.
PIPELINE_PACKAGE_GPG_KEY_B64="${PIPELINE_PACKAGE_GPG_KEY_B64:-}"
PIPELINE_PACKAGE_GPG_PASSPHRASE="${PIPELINE_PACKAGE_GPG_PASSPHRASE:-}"
PIPELINE_PACKAGE_APK_KEY_B64="${PIPELINE_PACKAGE_APK_KEY_B64:-}"
PIPELINE_PACKAGE_APK_PASSPHRASE="${PIPELINE_PACKAGE_APK_PASSPHRASE:-}"
if [ -z "${PIPELINE_PACKAGE_GPG_KEY_B64:-}" ] && [ -f .env ]; then
  PIPELINE_PACKAGE_GPG_KEY_B64="$(sed -n 's/^PIPELINE_PACKAGE_GPG_KEY_B64=//p' .env | head -1)"
fi
if [ -z "${PIPELINE_PACKAGE_GPG_PASSPHRASE:-}" ] && [ -f .env ]; then
  PIPELINE_PACKAGE_GPG_PASSPHRASE="$(sed -n 's/^PIPELINE_PACKAGE_GPG_PASSPHRASE=//p' .env | head -1)"
fi
if [ -z "${PIPELINE_PACKAGE_APK_KEY_B64:-}" ] && [ -f .env ]; then
  PIPELINE_PACKAGE_APK_KEY_B64="$(sed -n 's/^PIPELINE_PACKAGE_APK_KEY_B64=//p' .env | head -1)"
fi
if [ -z "${PIPELINE_PACKAGE_APK_PASSPHRASE:-}" ] && [ -f .env ]; then
  PIPELINE_PACKAGE_APK_PASSPHRASE="$(sed -n 's/^PIPELINE_PACKAGE_APK_PASSPHRASE=//p' .env | head -1)"
fi
export PIPELINE_PACKAGE_GPG_KEY_B64 PIPELINE_PACKAGE_GPG_PASSPHRASE \
  PIPELINE_PACKAGE_APK_KEY_B64 PIPELINE_PACKAGE_APK_PASSPHRASE
# O guard olha a IMAGEM, nao o registry: um DEPLOY_REGISTRY exportado/antigo nao pode mascarar
# uma tag local, senao a captura passaria e falharia so' na hora de resolver o digest.
case "$PIPELINE_IMAGE" in
  */*) ;;
  *)
    if [ "$DEPLOY_AUTO" = "1" ]; then
      echo "!! DEPLOY_AUTO=1 exige PIPELINE_IMAGE de registry (com '/'); recebido '$PIPELINE_IMAGE'." >&2
      exit 1
    fi
    ;;
esac
# <<< pipeline-env <<<
export PIPELINE_IMAGE DEPLOY_REGISTRY DEPLOY_REGISTRY_USER DEPLOY_REGISTRY_TOKEN

if [ "$STACK" = "plex" ]; then
  echo ""
  echo "Plex: se ja tem servidor, deixe empty. Se for new, gere um codigo em"
  echo "https://plex.tv/claim e cole abaixo (expira em ~4 minutos)."
  open_url https://plex.tv/claim
  ask PLEX_CLAIM "PLEX_CLAIM" ""
elif [ "$STACK" = "headless" ]; then
  # Sem media server: nao ha' claim a pedir nem senha de admin do Jellyfin a escolher. Os dois
  # ficam vazios (o .env os grava assim, entao uma troca de flavor de volta pergunta de new).
  echo ""
  echo "Headless: sem Plex e sem Jellyfin — nada de claim nem de senha de admin."
  PLEX_CLAIM=""
  JELLYFIN_PASSWORD=""
else
  echo ""
  echo "Jellyfin: sem claim — o setup configura o admin e a biblioteca via API."
  ask JELLYFIN_PASSWORD "Password do admin do Jellyfin (LAN; marque Remember me no 1o login)" "${JELLYFIN_PASSWORD:-admin123}"
  PLEX_CLAIM=""
fi

# --- 5. Gera .env ---
PROGRESS_CUR="5. Gera .env"
# O .env e reescrito a cada run: preserva as flags opcionais do .env anterior
# (a menos que venham no ambiente) pra um reprovisionamento nao perde-las.
if [ -z "${LITEFIN_PLUGIN:-}" ] && [ -f .env ]; then
  LITEFIN_PLUGIN="$(sed -n 's/^LITEFIN_PLUGIN=//p' .env | head -1)"
fi
LITEFIN_PLUGIN="${LITEFIN_PLUGIN:-0}"
export LITEFIN_PLUGIN
# PTBR_SUBS ja' foi resolvido no passo 4a (junto do resto dos apps opt-in), antes do COMPOSE_F —
# o overlay do translator depende dele.
PTBR_SUBS="${PTBR_SUBS:-0}"
export PTBR_SUBS

# Isolamento opcional de nomes e portas (resolvido acima, antes da cadeia do compose, porque o
# alias de ingress depende do NAME_PREFIX). Esta secao termina com os BINDs publicados.

# BINDs publicados (lado HOST da porta do media server). Default 0.0.0.0 = comportamento de antes.
# 127.0.0.1 restringe a UI ao proprio host (quem chega de fora passa pelo nginx). Mesmas regras dos
# portos acima: ambiente > .env anterior > default, e sempre definido para o heredoc do .env.
for v in PLEX_BIND JELLYFIN_BIND; do
  if [ -z "${!v:-}" ] && [ -f .env ]; then
    printf -v "$v" '%s' "$(sed -n "s/^$v=//p" .env | head -1)"
  fi
  printf -v "$v" '%s' "${!v:-0.0.0.0}"
  export "${v?}"
done
unset v

# JELLYFIN_HTTP_PORT e' a porta PUBLICADA no HOST; JELLYFIN_PORT e' a porta INTERNA do
# container (fixa 8096), usada pelos scripts que falam com o jellyfin dentro da network.
JELLYFIN_PORT=8096
export JELLYFIN_PORT

# LAN_DOMAIN: sufixo dos nomes de LAN. As rotas do nginx sao por Host header e
# `*.localhost` so' vale na propria maquina — no celular resolve pro proprio aparelho. Com o
# dominio, cada rota ganha um segundo nome (`sonarr.<dominio>`) que o hub nervature publica em
# `.local`. Sem ele o pedido do celular cai no servidor DEFAULT do nginx (UI errada).
# Default: o hostname desta maquina.
if [ -z "${LAN_DOMAIN:-}" ] && [ -f .env ]; then
  LAN_DOMAIN="$(sed -n 's/^LAN_DOMAIN=//p' .env | head -1)"
fi
if [ -z "${LAN_DOMAIN:-}" ]; then
  LAN_DOMAIN="$(hostname | tr 'A-Z' 'a-z').local"
fi
[ "$LAN_DOMAIN" = "-" ] && LAN_DOMAIN=""
export LAN_DOMAIN

# VPN_DOMAIN: sufixo dos nomes que o DNS do NetBird serve (o FQDN do proprio peer, ex.:
# `<host>.<vpn-domain>`). Cada rota ganha também `<rota>.<VPN_DOMAIN>`, então
# `http://sonarr.<host>.<vpn-domain>` cai no bloco certo em qualquer peer da VPN — o
# `.local` nao serve para isso em cliente movel (mDNS intercepta antes do DNS). Sem o nome,
# o pedido chega no nginx sem `server_name` casando e cai no servidor DEFAULT (UI errada).
# Default: o FQDN que o `netbird status` reporta; `VPN_DOMAIN=-` desliga.
#
# A variavel NASCE DEFINIDA (mesmo que vazia). Num clone limpo — sem .env — rodando num host sem
# netbird (o runner do CI), nenhuma das duas fontes existe, e o heredoc que grava o .env a expande
# com `set -u`: o setup morria em "VPN_DOMAIN: unbound variable" na PRIMEIRA linha do heredoc, ou
# seja depois de truncar o .env e antes de gravar qualquer coisa (o clone ficava com um .env de
# 0 byte e o re-run caia no flavor default). Variavel opcional tem de ter default explicito.
VPN_DOMAIN="${VPN_DOMAIN:-}"
if [ -z "$VPN_DOMAIN" ] && [ -f .env ]; then
  VPN_DOMAIN="$(sed -n 's/^VPN_DOMAIN=//p' .env | head -1)"
fi
if [ -z "$VPN_DOMAIN" ] && command -v netbird >/dev/null 2>&1; then
  # netbird instalado com o daemon fora (ou sem FQDN) nao pode derrubar o setup: com `set -e` +
  # pipefail um `netbird status` que sai != 0 matava o script nesta atribuicao, sem mensagem.
  # Sem FQDN o sufixo simplesmente fica vazio (= so' LAN/avahi), como num host sem netbird.
  NB_FQDN="$(netbird status 2>/dev/null | sed -n 's/^FQDN: *//p' | head -1)" || NB_FQDN=""
  # so' o dominio que o cliente resolve: <label>.<dns_domain> -> usa o FQDN inteiro
  if [ -n "$NB_FQDN" ]; then VPN_DOMAIN="$NB_FQDN"; fi
fi
[ "$VPN_DOMAIN" = "-" ] && VPN_DOMAIN=""
export VPN_DOMAIN

# DNS=1 (opt-in): resolver proprio para os nomes de LAN. O avahi publica so' o nome do HOST, entao
# `plex.<LAN_DOMAIN>` nao resolve em nenhum cliente — no celular, so' resta digitar o IP. Com DNS=1
# o servico `dns` (docker-compose.dns.yml) responde *.<LAN_DOMAIN> com o IP do ingress e o NetBird
# distribui esse resolver para os peers (nameserver com match domain = LAN_DOMAIN). Preserva a flag
# do .env anterior, como HUB/ANIME.
if [ -z "${DNS:-}" ] && [ -f .env ]; then
  DNS="$(sed -n 's/^DNS=//p' .env | head -1)"
fi
DNS="${DNS:-0}"
case "$DNS" in
  0|1) ;;
  *) echo "!! DNS must be 0 or 1 (got '$DNS')" >&2; exit 1 ;;
esac
# Sem LAN_DOMAIN o wildcard nao tem dominio para servir: as duas flags vivem juntas.
if [ "$DNS" = "1" ] && [ -z "$LAN_DOMAIN" ]; then
  echo "!! DNS=1 exige LAN_DOMAIN (LAN_DOMAIN=- desliga os dois)" >&2
  exit 1
fi
# DNS_TARGET: IP que o wildcard devolve e onde o resolver publica. Default: o IP da LAN detectado
# acima (o que o celular alcanca via NetBird). Preservado do .env: quem apontou um IP especifico
# nao pode ver o setup troca'-lo pelo detectado na rodada seguinte.
if [ -f .env ]; then
  [ -z "${DNS_TARGET:-}" ] && DNS_TARGET="$(sed -n 's/^DNS_TARGET=//p' .env | head -1)"
  [ -z "${DNS_PORT:-}" ] && DNS_PORT="$(sed -n 's/^DNS_PORT=//p' .env | head -1)"
fi
DNS_TARGET="${DNS_TARGET:-$LAN_IP}"
DNS_PORT="${DNS_PORT:-53}"
if [ "$DNS" = "1" ] && [ -z "$DNS_TARGET" ]; then
  echo "!! DNS=1: nao detectei o IP da LAN; defina DNS_TARGET" >&2
  exit 1
fi
export DNS DNS_TARGET DNS_PORT


# VPN_CIDR: rede da VPN (NetBird) que pode entrar no host pelas portas do ingress e do resolver.
# O nginx publica em 0.0.0.0, mas o ufw so' liberava a LAN — o peer da VPN via a porta fechada
# mesmo com a rota anunciada (`Networks:` no `netbird status`). Vazio = nao toca em firewall.
if [ -z "${VPN_CIDR:-}" ] && [ -f .env ]; then
  VPN_CIDR="$(sed -n 's/^VPN_CIDR=//p' .env | head -1)"
fi
VPN_CIDR="${VPN_CIDR:-}"
export VPN_CIDR

# SONARR_BASE: endereco do Sonarr DESTE stack, usado na espera da API e na customizacao. Tem que
# ser a porta do proprio nginx — a do default (32560) e' a do prod, e num clone com porta
# alternativa a espera batia no nginx de PRODUCAO (401, porque a ApiKey e' outra) ate' o timeout
# de 6min abortar o setup antes de customizar. Derivado do NGINX_ALT_PORT, que ja' esta' resolvido
# acima; o prod nao define porta alternativa, entao segue em 32560.
if [ -z "${SONARR_BASE:-}" ] && [ -f .env ]; then
  SONARR_BASE="$(sed -n 's/^SONARR_BASE=//p' .env | head -1)"
fi
SONARR_BASE="${SONARR_BASE:-http://127.0.0.1:${NGINX_ALT_PORT:-32560}}"
export SONARR_BASE

# JELLYFIN_CONFIG: origem do /config do Jellyfin. O compose interpola
# ${JELLYFIN_CONFIG:-./jellyfin/config}, entao o default e' o bind de sempre (prod intacto) e quem
# precisa aponta uma alternativa (o e2e usa um VOLUME NOMEADO: SQLite em ntfs3 corrompe — item 4c do
# BACKLOG). Preservado aqui como HUB/PTBR_SUBS porque o .env e' REESCRITO a cada run: sem
# isto a escolha desaparece em silencio e o servico volta pro bind — o banco corrompe de novo.
if [ -z "${JELLYFIN_CONFIG:-}" ] && [ -f .env ]; then
  JELLYFIN_CONFIG="$(sed -n 's/^JELLYFIN_CONFIG=//p' .env | head -1)"
fi
JELLYFIN_CONFIG="${JELLYFIN_CONFIG:-./jellyfin/config}"
export JELLYFIN_CONFIG

# NAME_PREFIX vazio e' o default do prod (containers chamados nginx/sonarr/plex). Num clone que
# divide a maquina com ele, prefixo vazio faz o compose tentar os MESMOS nomes: o Docker recusa
# com conflito no meio do `up` (visto no e2e, que ficou sem subir) ou, pior, adota o container do
# outro stack. Projeto nomeado => prefixo derivado dele. O prod nao nomeia, entao nada muda la.
if [ "$PROJECT_NAMED" = 1 ] && [ -z "$NAME_PREFIX" ] && [ "${NAME_PREFIX_RECORDED:-0}" != "1" ]; then
  NAME_PREFIX="${COMPOSE_PROJECT_NAME}-"
  export NAME_PREFIX
  echo "   Nomes isolados pelo projeto: NAME_PREFIX=$NAME_PREFIX"
fi

# Grava/atualiza uma chave no .env preservando as demais. Usado depois do up, quando a
# ApiKey do Sonarr/Jellyfin so' existe (o .env e' escrito antes de subir o stack).
set_env() { # set_env CHAVE VALOR
  local k="$1" v="$2"
  if grep -q "^${k}=" .env 2>/dev/null; then
    python3 - "$k" "$v" <<'PY'
import pathlib, sys
k, v = sys.argv[1], sys.argv[2]
p = pathlib.Path(".env")
linhas = [f"{k}={v}\n" if l.startswith(f"{k}=") else l for l in p.read_text().splitlines(True)]
p.write_text("".join(linhas))
PY
  else
    printf '%s=%s\n' "$k" "$v" >> .env
  fi
}

# ATENCAO: o heredoc abaixo e' EXPANDIDO (<<EOF sem aspas). Tudo que estiver dentro dele roda de
# verdade — backticks e $( ) viram command substitution. Por isso, comentarios aqui dentro NAO
# podem conter backticks: use texto puro. (a linha do $(date ...) e' intencional e fica.)
# O guard a seguir verifica isso antes de escrever o .env.
#
# Escreve em .env.tmp e so' promove com mv: o heredoc expande dezenas de variaveis e, se UMA delas
# estiver indefinida (set -u), o bash aborta o `cat` no meio — com o redirect direto em .env o
# clone ficava com um .env de 0 byte, e o proximo run (sem flags no ambiente) caia no flavor
# default com o stack inteiro diferente. Arquivo pela metade nunca e' o .env do deploy.
if ! python3 - "$0" <<'PY'
import re, sys
caminho = sys.argv[1] if len(sys.argv) > 1 else "setup.sh"
linhas = open(caminho, encoding="utf-8").read().splitlines()
no_bloco = False
for linha in linhas:
    if not no_bloco:
        if re.match(r"^cat > \.env(\.tmp)? <<EOF$", linha):
            no_bloco = True
        continue
    if linha == "EOF":
        break
    if "`" in linha:
        sys.stderr.write("ERRO: backtick no corpo do heredoc do .env: %s\n" % linha.strip())
        sys.stderr.write(
            "  o heredoc e' EXPANDIDO: backticks EXECUTAM command substitution.\n"
            "  Isto ja' subiu o stack no meio do setup e quebrou o bind mount do nginx.\n"
            "  Escreva texto puro nos comentarios (o $( ) intencional do date pode ficar).\n"
        )
        sys.exit(1)
PY
then
  echo "ERRO: backtick no heredoc do .env — abortei antes de executar (ver acima)." >&2
  exit 1
fi

# ANIME=1: as variaveis do service `anideck` vao para o .env porque o COMPOSE_FILE gravado
# ali inclui o override — um `docker compose up -d` sem o setup tem que interpolar os MESMOS
# valores (imagem, checkout de origem do build e dir do SQLite). Entra na linha do ANIME, sem
# quebra de linha quando a flag e' 0: com ANIME=0 o .env fica byte a byte igual ao de antes.
_anime_env=""
if [ "$ANIME" = "1" ]; then
  _anime_env="$(
    printf '%s\n' "" \
      "# anideck (ANIME=1): imagem, checkout do build, remote do clone e dir do SQLite (bind)" \
      "ANIME_IMAGE=$ANIME_IMAGE" \
      "ANIME_DIR=$ANIME_DIR" \
      "ANIME_REPO=$ANIME_REPO" \
      "ANIME_DATA=$ANIME_DATA" \
      "ANIME_IMPORT_MODE=$ANIME_IMPORT_MODE" \
      "ANIME_INDEXERS=$ANIME_INDEXERS"
  )"
fi

# PLAYER=1: as variaveis do service `player` vao para o .env porque o COMPOSE_FILE gravado inclui
# o overlay — um `docker compose up -d` sem o setup tem que interpolar os MESMOS valores (segredo,
# checkout de origem do build, RPC do transmission com o endereco da VPN resolvido e as opcoes do
# player). O TOKEN e' segredo: o print do .env logo abaixo o esconde. Com PLAYER=0 o bloco nao
# existe, entao o .env fica sem PLAYER_TOKEN.
_player_env=""
if [ "${PLAYER:-0}" = "1" ]; then
  _player_env="$(
    printf '%s\n' "" \
      "# player (PLAYER=1): segredo do service, imagem/tag, checkout do build, RPC do transmission e opcoes" \
      "PLAYER_TOKEN=$PLAYER_TOKEN" \
      "PLAYER_IMAGE=$PLAYER_IMAGE" \
      "PLAYER_VERSION=$PLAYER_VERSION" \
      "PLAYER_FROM_SOURCE=$PLAYER_FROM_SOURCE" \
      "PLAYER_BUILD_CONTEXT=$PLAYER_BUILD_CONTEXT" \
      "PLAYER_TRANSMISSION_URL=$PLAYER_TRANSMISSION_URL" \
      "PLAYER_TRANSLATOR_URL=$PLAYER_TRANSLATOR_URL" \
      "PLAYER_TRANSCODE=$PLAYER_TRANSCODE" \
      "PLAYER_SUB_TRANSLATE=$PLAYER_SUB_TRANSLATE" \
      "PLAYER_ALLOWED_ORIGINS=$PLAYER_ALLOWED_ORIGINS"
  )"
fi

# ANIME=1 + PTBR_SUBS=1: o translator efemero precisa do callback autenticado e do segredo
# compartilhado com o AniDeck. O token e' segredo (o print do .env o mascara); com o bloco vazio
# (translator desligado) o .env fica igual ao de antes.
_translator_env=""
if [ "$ANIME" = "1" ] && [ "${PTBR_SUBS:-0}" = "1" ]; then
  _translator_env="$(
    printf '%s\n' "" \
      "# translator (ANIME=1 + PTBR_SUBS=1): callback autenticado e segredo compartilhado com o AniDeck" \
      "ANIDECK_CALLBACK_URL=$ANIDECK_CALLBACK_URL" \
      "TRANSLATION_JOB_TOKEN=$TRANSLATION_JOB_TOKEN"
  )"
fi

cat > .env.tmp <<EOF
# Gerado por setup.sh em $(date '+%Y-%m-%d %H:%M') — nao commitar
PUID=$PUID
PGID=$PGID
TZ=$TZ
WHITELIST=$WHITELIST
MEDIA_DIR=$MEDIA_DIR
DOWNLOAD_DIR=$DOWNLOAD_DIR
STACK=$STACK
PLEX_CLAIM=$PLEX_CLAIM
JELLYFIN_PASSWORD=$JELLYFIN_PASSWORD
LITEFIN_PLUGIN=$LITEFIN_PLUGIN
PTBR_SUBS=$PTBR_SUBS
# ffmpeg externo: os paths absolutos dentro do volume ffmpeg-bin, montado :ro nos consumers.
# Ficam no .env (gerado) para um docker compose up avulso interpolar os mesmos valores do setup.
FFMPEG_BIN=/opt/ffmpeg/ffmpeg
FFPROBE_BIN=/opt/ffmpeg/ffprobe
# player do torrent (opt-in PLAYER=1): exige PTBR_SUBS=1; vem com o TOKEN e as vars do service
PLAYER=$PLAYER$_player_env
NAME_PREFIX=$NAME_PREFIX
NGINX_HTTP_PORT=$NGINX_HTTP_PORT
NGINX_ALT_PORT=$NGINX_ALT_PORT
PLEX_PORT=$PLEX_PORT
JELLYFIN_HTTP_PORT=$JELLYFIN_HTTP_PORT
# bind PUBLICADO no host do Plex/Jellyfin (0.0.0.0 = toda a LAN; 127.0.0.1 = so' o proprio host)
PLEX_BIND=$PLEX_BIND
JELLYFIN_BIND=$JELLYFIN_BIND
JELLYFIN_PORT=$JELLYFIN_PORT
# origem do /config do Jellyfin: bind (default, = prod) ou volume nomeado (o e2e tira o SQLite do ntfs3)
JELLYFIN_CONFIG=$JELLYFIN_CONFIG
HUB=$HUB
# fluxo do anideck (hook download.completed + topicos no events.json + service api); opt-in
ANIME=$ANIME$_anime_env$_translator_env
# 1 = torrent do anime baixa direto na pasta final da biblioteca, sem mover em /downloads/incomplete
ANIME_INPLACE=$ANIME_INPLACE
PROXY=$PROXY
# HUB_PROXY (e PROXY_SUBNET/PROXY_HUB_IP) ficam no .env DE PROPOSITO: um bare
# docker compose up -d no dir do stack usa o COMPOSE_FILE daqui e interpola estas vars — sem
# elas no .env, HUB_PROXY viraria vazio e o --proxy-config com valor vazio desligaria o proxy em silencio.
HUB_PROXY=$HUB_PROXY
PROXY_SUBNET=$PROXY_SUBNET
PROXY_HUB_IP=$PROXY_HUB_IP
PROXY_IP_RANGE=$PROXY_IP_RANGE
HUB_EXECUTOR_IMAGE=$HUB_EXECUTOR_IMAGE
# image do hub RESOLVIDA (pin de release ou build local dev opt-in): o compose tem default de
# versao exata para quando roda avulso, e sem esta linha um docker compose up -d depois do setup
# subiria por engano outra image — hub sem --executor-scripts, entrega em 64. O setup reescreve
# esta linha a cada rodada, entao bumpar HUB_VERSION aqui no script basta — EXCECAO: quando o
# .env guarda uma tag LOCAL (sem "/", ex.: nervature:local), ela e' preservada de proposito
# (build do fonte entre rodadas, opt-in dev) e o bump de versao nao a substitui.
HUB_IMAGE=$HUB_IMAGE
# politica de pull da image do hub (digest/versao imutavel: missing; tag mutavel: always)
HUB_PULL_POLICY=$HUB_PULL_POLICY
# diretorio de commands do executor (caminho do HOST): o hub o monta em /scripts; sem ele no
# .env um docker compose avulso subiria o hub sem nenhum command disponivel
HUB_SCRIPTS_DIR=$HUB_SCRIPTS_DIR
# deploy (opt-in DEPLOY_AUTO=1): etapas sob comando/evento de release (sem rotina periodica); a
# etapa capture (command pipeline-capture) resolve o digest no registry e a etapa deploy (command
# deploy) faz docker compose pull + up -d --no-deps de UM servico, a partir da imagem publicada.
# PROJECT default = o projeto do
# compose acima; SERVICE vazio = o command sai 64 sem tocar em nada; STACK_DIR e' o caminho do
# HOST montado ro em /stack no container DESSE command. O token do registry fica no .env (o
# print abaixo o mascara) e so' chega ao executor por --executor-env.
DEPLOY_AUTO=$DEPLOY_AUTO
# flavors de pipeline a declarar quando DEPLOY_AUTO=1 (lista separada por virgula; default inclui
# anideck, media-stack, event-hub e as releases, inclusive translator-release).
# Opt-in: adicione anideck-source e/ou anideck-local para habilitar os caminhos alternativos.
PIPELINE_FLAVORS=$PIPELINE_FLAVORS
DEPLOY_PROJECT=$DEPLOY_PROJECT
DEPLOY_SERVICE=$DEPLOY_SERVICE
DEPLOY_STACK_DIR=$DEPLOY_STACK_DIR
DEPLOY_HEALTH_URL=$DEPLOY_HEALTH_URL
DEPLOY_HEALTH_RETRIES=$DEPLOY_HEALTH_RETRIES
DEPLOY_HEALTH_DELAY=$DEPLOY_HEALTH_DELAY
DEPLOY_PRUNE_OLD_IMAGES=$DEPLOY_PRUNE_OLD_IMAGES
DEPLOY_KEEP_PREVIOUS_IMAGES=$DEPLOY_KEEP_PREVIOUS_IMAGES
DEPLOY_USE_ARTIFACT=$DEPLOY_USE_ARTIFACT
REPO_URL=$REPO_URL
GITHUB_TOKEN=$GITHUB_TOKEN
# assinatura dos pacotes/indices (segredos do hub; o dump abaixo mascara os valores)
PIPELINE_PACKAGE_GPG_KEY_B64=$PIPELINE_PACKAGE_GPG_KEY_B64
PIPELINE_PACKAGE_GPG_PASSPHRASE=$PIPELINE_PACKAGE_GPG_PASSPHRASE
PIPELINE_PACKAGE_APK_KEY_B64=$PIPELINE_PACKAGE_APK_KEY_B64
PIPELINE_PACKAGE_APK_PASSPHRASE=$PIPELINE_PACKAGE_APK_PASSPHRASE
DEPLOY_FILES=$DEPLOY_FILES
# pipeline: a imagem que a captura resolve e o registry (com credenciais opcionais) que o deploy
# usa no login. Imagem e registry sao re-derivados a cada run (PIPELINE_IMAGE = ANIME_IMAGE quando
# ausente); so' as credenciais sao lidas do .env.
PIPELINE_IMAGE=$PIPELINE_IMAGE
DEPLOY_REGISTRY=$DEPLOY_REGISTRY
DEPLOY_REGISTRY_USER=$DEPLOY_REGISTRY_USER
DEPLOY_REGISTRY_TOKEN=$DEPLOY_REGISTRY_TOKEN
VPN=$VPN
VPN_CONF=$VPN_CONF
VPN_CONF_FILE=$VPN_CONF_FILE
COMPOSE_FILE=$COMPOSE_FILE
# perfis ativos (player do ffmpeg externo): um compose avulso precisa do mesmo profile do setup
COMPOSE_PROFILES=$COMPOSE_PROFILES
TRANSMISSION_URL=$TRANSMISSION_URL
TRANSMISSION_HOST=$TRANSMISSION_HOST
SONARR_BASE=$SONARR_BASE
COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME
HUB_EXECUTOR_NETWORK=$HUB_EXECUTOR_NETWORK
# rede "ingress" (instancia secundaria): aliases PUBLICADOS nela pelo tracker e pelo nginx. Vazio =
# esta instancia nao entra na rede (o caso do prod). Ficam no .env para o operador ver o que o
# setup publicou; quem (re)conecta e' o setup, nao o compose — pelo compose o service levaria junto
# o alias do proprio nome e sombrearia o tracker do prod.
INGRESS_TRACKER_ALIAS=$INGRESS_TRACKER_ALIAS
INGRESS_NGINX_ALIAS=$INGRESS_NGINX_ALIAS
LAN_DOMAIN=$LAN_DOMAIN
# sufixo dos nomes servidos pelo DNS do NetBird (vazio = so' LAN/avahi)
VPN_DOMAIN=$VPN_DOMAIN
# resolver dos nomes de LAN (opt-in): 1 sobe o servico dns (wildcard *.<LAN_DOMAIN> -> ingress)
DNS=$DNS
DNS_TARGET=$DNS_TARGET
DNS_PORT=$DNS_PORT
# rede da VPN autorizada no firewall do host (vazio = nao mexe em firewall)
VPN_CIDR=$VPN_CIDR
EOF
mv .env.tmp .env
echo ""
echo ".env gerado:"
sed -e 's/^PLEX_CLAIM=.*/PLEX_CLAIM=<oculto>/' -e 's/^JELLYFIN_PASSWORD=.*/JELLYFIN_PASSWORD=<oculto>/' -e 's/^PLEX_TOKEN=.*/PLEX_TOKEN=<oculto>/' -e 's/^PLAYER_TOKEN=.*/PLAYER_TOKEN=<oculto>/' -e 's/^TRANSLATION_JOB_TOKEN=.*/TRANSLATION_JOB_TOKEN=<oculto>/' -e 's/^DEPLOY_REGISTRY_TOKEN=.*/DEPLOY_REGISTRY_TOKEN=<oculto>/' -e 's/^PIPELINE_PACKAGE_GPG_KEY_B64=.*/PIPELINE_PACKAGE_GPG_KEY_B64=<oculto>/' -e 's/^PIPELINE_PACKAGE_GPG_PASSPHRASE=.*/PIPELINE_PACKAGE_GPG_PASSPHRASE=<oculto>/' -e 's/^PIPELINE_PACKAGE_APK_KEY_B64=.*/PIPELINE_PACKAGE_APK_KEY_B64=<oculto>/' -e 's/^PIPELINE_PACKAGE_APK_PASSPHRASE=.*/PIPELINE_PACKAGE_APK_PASSPHRASE=<oculto>/' .env | sed 's/^/  /'

# Plex (flavor plex): PLEX_URL/PLEX_TOKEN no .env — o hub os repassa ao executor por
# --executor-env e o command plex-refresh fala com a API por eles. So' no plex: no jellyfin o
# .env sai byte a byte como antes. Escrito DEPOIS do print acima (o sed esconde o token) e via
# set_env (idempotente: atualiza a linha existente em vez de duplicar).
if [ "$STACK" = "plex" ]; then
  set_env PLEX_URL "$PLEX_URL"
  if [ -n "$PLEX_TOKEN" ]; then
    set_env PLEX_TOKEN "$PLEX_TOKEN"
  fi
fi

# --- 5b. conf do nginx: cadeia de renders sobre o conf do flavor ---
PROGRESS_CUR="5b. conf do nginx: cadeia de renders sobre o conf do flavor"
# O conf do flavor (nginx/nginx.conf[.jellyfin]) nunca e' editado. Cada ajuste le' a saida do
# anterior, e o resultado final vai pro arquivo que o docker-compose.nginx-conf.yml monta:
#   0. player — scripts/player-render-conf.py, quando PLAYER=1 (a rota player.localhost)
#   1. nomes de LAN (celular) — scripts/lan-domain-render.py, quando ha' LAN_DOMAIN
#   2. headless — scripts/headless-render-conf.py, quando STACK=headless (default_server -> anime)
#   3. netns — o upstream do transmission passa a ser a vpn
# Antes cada opt-in montava o proprio conf no mesmo target, e o compose deixava vencer o ULTIMO
# -f: bastava a ordem mudar (ou um opt-in novo entrar) pra montar um conf intermediario, sem os
# ajustes do outro. Com um artefato unico e o override sempre por ultimo, qualquer combinacao
# monta o mesmo conf.
CONF_BASE="nginx/nginx.conf"
[ "$STACK" = "jellyfin" ] && CONF_BASE="nginx/nginx.conf.jellyfin"
SRC="$CONF_BASE"
# 0. player (opt-in PLAYER=1) — a rota `player.localhost` -> `player:8080` entra ANTES do
# lan-domain: e' o passo 1 que acrescenta `player.<LAN_DOMAIN>`/`player.<VPN_DOMAIN>` a cada
# server_name `.localhost`, entao entrando depois a rota ficaria sem nome de LAN.
if [ "${PLAYER:-0}" = "1" ]; then
  python3 scripts/player-render-conf.py "$SRC" nginx/nginx.player.conf
  SRC="nginx/nginx.player.conf"
else
  rm -f nginx/nginx.player.conf
fi
# LAN_DOMAIN_SUFFIX: sufixo dos nomes de LAN por stack (`2`, `3`, ...), derivado do NAME_PREFIX
# logo antes do render. Sem ele um segundo stack no mesmo host/dominio gera os MESMOS
# `sonarr.<dominio>` e briga pelo nome; o render le esta variavel e produz `sonarr2.<dominio>`.
# O prefixo e' `<projeto>-` (ex.: `anime2-`), entao o sufixo e' a sequencia de digitos no fim do
# nome sem o traco (`anime2` -> `2`). Prefixo sem digitos (`e2e-`) ou vazio -> sem sufixo.
LAN_DOMAIN_SUFFIX="${NAME_PREFIX:-}"
LAN_DOMAIN_SUFFIX="${LAN_DOMAIN_SUFFIX%-}"
LAN_DOMAIN_SUFFIX="${LAN_DOMAIN_SUFFIX##*[!0-9]}"
export LAN_DOMAIN_SUFFIX
if [ -n "$LAN_DOMAIN$VPN_DOMAIN" ]; then
  python3 scripts/lan-domain-render.py "$SRC" nginx/nginx.lan.conf \
    ${LAN_DOMAIN:+"$LAN_DOMAIN"} ${VPN_DOMAIN:+"$VPN_DOMAIN"}
  SRC="nginx/nginx.lan.conf"
else
  rm -f nginx/nginx.lan.conf
fi
# headless (STACK=headless): o conf base marca `default_server` no bloco do Plex, que neste flavor
# nao existe — o IP:porta sem Host cairia num upstream `plex:32400` que nunca resolve (502). O
# passo MOVE o default para o bloco do anideck; e' o unico ajuste que o flavor precisa no
# conf, por isso vem depois dos renders e antes do sed do netns.
if [ "$STACK" = "headless" ]; then
  python3 scripts/headless-render-conf.py "$SRC" nginx/nginx.headless.conf
  SRC="nginx/nginx.headless.conf"
else
  rm -f nginx/nginx.headless.conf
fi
if [ -n "$NETNS" ]; then
  sed 's|set \$tr_upstream transmission:9091;|set $tr_upstream vpn:9091;|' "$SRC" > nginx/nginx.generated.conf
  echo "  nginx: upstream do transmission -> vpn:9091"
else
  cp "$SRC" nginx/nginx.generated.conf
fi
echo "  nginx: conf gerado (LAN=${LAN_DOMAIN:-off} VPN=${VPN_DOMAIN:-off} player=${PLAYER:-0} netns=${NETNS:-0})"

# --- 6. Renderiza settings.json do transmission (whitelist da LAN) ---
PROGRESS_CUR="6. Renderiza settings.json do transmission (whitelist da LAN)"
# O diretorio e' criado aqui, antes do render: num clone novo ele nao existe (o config do
# transmission e' gitignored) e o redirect falharia. O mkdir do passo 7 vem depois.
mkdir -p transmission/config
if [ ! -f transmission/config/settings.json ]; then
  sed -e "s|__LAN_WHITELIST__|$WHITELIST|g" -e "s|__VPN_PROXY__|$VPN_PROXY|g" \
    transmission/settings.template.json > transmission/config/settings.json
  echo "transmission/config/settings.json gerado do template"
else
  echo "transmission/config/settings.json ja existe — mantido (confira o rpc-whitelist)"
  # Num arquivo que ja existe, o setup so se permite mexer na linha do proxy: e o ponto
  # de troca de VPN. Sem isso, mudar de VPN exige editar na mao.
  if grep -q '"proxy_url"' transmission/config/settings.json 2>/dev/null; then
    sed -i "s|\"proxy_url\": *\"[^\"]*\"|\"proxy_url\": \"$VPN_PROXY\"|" transmission/config/settings.json
    echo "  proxy_url ajustado para $VPN_PROXY"
  fi
fi

# ANIME=1: liga o slot `script-torrent-done` para o producer do download.completed — o MESMO
# mecanismo do on-seed-done.sh (outro campo do settings.json), sem segundo hook. O patch vem
# DEPOIS do if/else acima de proposito: vale para o arquivo recem-gerado do template E para o
# que ja' existia (o setup so' reescreve o settings.json no primeiro run, entao sem isto a flag
# nao teria efeito numa instalacao existente). Idempotente: o sed troca o VALOR das duas
# chaves (que o template sempre traz) e nunca duplica a chave.
if [ "$ANIME" = "1" ]; then
  _tr_cfg=transmission/config/settings.json
  sed -i \
    -e 's|"script-torrent-done-enabled": *[a-z]*|"script-torrent-done-enabled": true|' \
    -e 's|"script-torrent-done-filename": *"[^"]*"|"script-torrent-done-filename": "/config/on-torrent-done.sh"|' \
    "$_tr_cfg"
  if ! grep -q '"script-torrent-done-enabled": *true' "$_tr_cfg" \
     || ! grep -q '"script-torrent-done-filename": *"/config/on-torrent-done.sh"' "$_tr_cfg"; then
    echo "ERRO: $_tr_cfg sem as chaves script-torrent-done-* — regenere do template" >&2
    exit 1
  fi
  if command -v jq >/dev/null 2>&1; then
    jq -e . "$_tr_cfg" >/dev/null
  else
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$_tr_cfg"
  fi || { echo "ERRO: $_tr_cfg nao e' JSON valido apos o patch do ANIME=1" >&2; exit 1; }
  echo "  transmission: script-torrent-done -> /config/on-torrent-done.sh (ANIME=1)"
fi

# ANIME_INPLACE e PLAYER decidem o `incomplete-dir-enabled` do Transmission. Vale para o settings.json
# recem-gerado do template E para o que ja' existia (o setup so' reescreve o arquivo na primeira
# rodada, entao sem isto a flag nao teria efeito numa instalacao existente):
#   ANIME_INPLACE=1 = o torrent do anime baixa direto na pasta final; um /downloads/incomplete faria
#       o Transmission MOVER o dado na conclusao — exatamente o que o modo dispensa;
#   PLAYER=1 = o player le o arquivo PARCIAL em /downloads; com incomplete-dir ligado o parcial mora
#       em /downloads/incomplete e o player (que usa o download_dir do torrent) nunca o acha — foi
#       o que o E2E de 13/11 mostrou: HLS so' funcionava depois do torrent terminar;
#   nenhum dos dois = fluxo antigo (baixa em incomplete e move na conclusao).
# O python troca SO' o valor da chave, preservando o resto do arquivo byte a byte (o que o
# operador ajustou na mao fica). Idempotente: com o valor certo o arquivo nem e' reescrito.
_tr_cfg=transmission/config/settings.json
if [ "$ANIME_INPLACE" = "1" ] || [ "${PLAYER:-0}" = "1" ]; then _tr_incomplete=0; else _tr_incomplete=1; fi
if grep -q '"incomplete-dir-enabled"' "$_tr_cfg" 2>/dev/null; then
  _tr_rc=0
  python3 - "$_tr_cfg" "$_tr_incomplete" <<'PY' || _tr_rc=$?
import re
import sys

path, inplace = sys.argv[1], sys.argv[2]
want = "false" if inplace == "0" else "true"
with open(path, encoding="utf-8") as fh:
    text = fh.read()
new, changes = re.subn(
    r'"incomplete-dir-enabled"(\s*:\s*)(?:true|false)',
    lambda m: '"incomplete-dir-enabled"' + m.group(1) + want,
    text,
)
if changes == 0:
    sys.exit(3)
if new != text:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(new)
PY
  case "$_tr_rc" in
    0)
      if [ "$_tr_incomplete" = "0" ]; then
        if [ "${PLAYER:-0}" = "1" ]; then
          echo "  transmission: incomplete-dir-enabled=false (PLAYER=1/ANIME_INPLACE=$ANIME_INPLACE — o player le o parcial)"
        else
          echo "  transmission: incomplete-dir-enabled=false (ANIME_INPLACE=1 — baixa direto na biblioteca)"
        fi
      else
        echo "  transmission: incomplete-dir-enabled=true (ANIME_INPLACE=0 — baixa em incomplete e move)"
      fi
      ;;
    3)
      echo "ERRO: $_tr_cfg sem a chave incomplete-dir-enabled — regenere do template" >&2
      exit 1
      ;;
    *)
      echo "ERRO: falhou ajustar incomplete-dir-enabled em $_tr_cfg" >&2
      exit 1
      ;;
  esac
else
  echo "ERRO: $_tr_cfg sem a chave incomplete-dir-enabled — regenere do template" >&2
  exit 1
fi

# O `rename-partial-files` do Transmission segue o PLAYER: com PLAYER=1 o player abre o arquivo
# PARCIAL pelo nome FINAL (o torrent ainda baixando ja' aparece na pasta com o nome definitivo).
# Por default o Transmission sufixa o parcial (`.part`) e renomeia na conclusao — com isso o player
# nunca acha o arquivo durante o download, so' depois. Com PLAYER=0 a chave volta para `true` (o
# default): ninguem lembra de reverter na mao, e um parcial com nome final na pasta de downloads
# atrapalha o import do Sonarr. Vale para o settings.json recem-gerado E para o que ja' existia (o
# setup so' reescreve o arquivo na primeira rodada), e e' idempotente: o python troca so' o VALOR da
# chave e nem reescreve o arquivo quando ele ja' esta' certo.
if [ "${PLAYER:-0}" = "1" ]; then _tr_rename="false"; else _tr_rename="true"; fi
_tr_rc=0
python3 - "$_tr_cfg" "$_tr_rename" <<'PY' || _tr_rc=$?
import re
import sys

path, want = sys.argv[1], sys.argv[2]
if want not in ("true", "false"):
    sys.exit(2)
with open(path, encoding="utf-8") as fh:
    text = fh.read()
new, changes = re.subn(
    r'"rename-partial-files"(\s*:\s*)(?:true|false)',
    lambda m: '"rename-partial-files"' + m.group(1) + want,
    text,
)
if changes == 0:
    sys.exit(3)
if new != text:
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(new)
PY
case "$_tr_rc" in
  0)
    if [ "$_tr_rename" = "false" ]; then
      echo "  transmission: rename-partial-files=false (PLAYER=1 — o player abre o arquivo parcial)"
    else
      echo "  transmission: rename-partial-files=true (PLAYER=0 — volta o default: parcial vira .part)"
    fi
    ;;
  3)
    echo "ERRO: $_tr_cfg sem a chave rename-partial-files — regenere do template" >&2
    exit 1
    ;;
  *)
    echo "ERRO: falhou ajustar rename-partial-files em $_tr_cfg" >&2
    exit 1
    ;;
esac
if [ "${PLAYER:-0}" = "1" ] && [ "$ANIME_INPLACE" != "1" ]; then
  echo "   AVISO: PLAYER=1 com ANIME_INPLACE=0 — o transmission baixa em /downloads/incomplete e"
  echo "   so' move na conclusao, entao o player so' enxerga o file depois de terminar."
fi

# --- 7. Diretorios + permissões ---
PROGRESS_CUR="7. Diretorios + permissões"
# Rede de ingress compartilhada entre este stack e as instancias secundarias (ex.: `anime2`). O
# bloco `server_name anime2.*` do nginx resolve `anime2-tracker` por ela; sem a rede o `up` do
# nginx falha com "network ingress declared as external, but could not be found". Criar aqui,
# idempotente, e' o que faz um deploy limpo (e o CI) funcionar sem passo manual.
docker network inspect ingress >/dev/null 2>&1 \
  || docker network create ingress >/dev/null \
  || echo "  aviso: nao criei a rede 'ingress' (sem permissao?) — o nginx vai falhar se precisar dela"
SEERR_CFG="${SEERR_CONFIG:-./seerr/config}"
if [ -d jellyseerr/config ] && [ ! -d "$SEERR_CFG" ]; then
  mkdir -p "$(dirname "$SEERR_CFG")"
  mv jellyseerr/config "$SEERR_CFG" 2>/dev/null \
    && echo "  config migrado: jellyseerr/config -> $SEERR_CFG (o service mudou de nome)"
fi
for d in config transcode jellyfin/config sonarr/config "$SEERR_CFG" hub-data "$MEDIA_DIR" "$DOWNLOAD_DIR" "$DOWNLOAD_DIR/incomplete" "$DOWNLOAD_DIR/tv-sonarr"; do
  mkdir -p "$d"
done
# ANIME=1: dir do SQLite do anideck. Bind (nao volume nomeado) criado AQUI como o usuario do
# host, que e' o uid que o service usa (`user: ${PUID}:${PGID}` no docker-compose.anime.yml) — o
# `node` (1000) fixo da imagem deixou de ser o contrato. O unico caso que sobra e' um diretorio
# root-owned de uma rodada antiga (bind criado pelo proprio Docker): a api nao conseguiria abrir o
# SQLite (SQLITE_CANTOPEN), entao o dono e' ajustado no uid do host — sem sudo, com o mesmo
# container descartavel que o bloco do seerr logo abaixo usa.
if [ "$ANIME" = "1" ]; then
  mkdir -p "$ANIME_DATA"
  if [ -n "$(find "$ANIME_DATA" \( ! -uid "$PUID" -o ! -gid "$PGID" \) -print -quit 2>/dev/null)" ]; then
    _anime_data_abs="$(cd "$ANIME_DATA" && pwd)"
    docker run --rm -v "$_anime_data_abs":/d alpine:latest chown -R "$PUID:$PGID" /d >/dev/null 2>&1 \
      && echo "  anime: dono de $ANIME_DATA ajustado para $PUID:$PGID (o service roda com PUID/PGID)" \
      || echo "   AVISO: nao ajustei o dono de $ANIME_DATA — a api pode falhar no boot com SQLITE_CANTOPEN"
  fi
fi
# (o antigo chmod do on-seed-done.sh/10-wait-warp.sh saiu: nada no repo cria esses
# arquivos e o hook do warp ficou redundante com o healthcheck)

# O seerr roda como `node` (uid/gid 1000) e NAO honra PUID/PGID: o entrypoint e' byte a byte o
# mesmo do Jellyseerr antigo, que rodava como root — as duas variaveis que o compose passa sao
# decorativas. Config que nao pertence ao 1000 faz o container morrer no boot com
# `EACCES ... /app/config/logs`. Instalacao que vem do nome antigo tem o config root-owned, e o
# usuario do host nao pode dar chown em arquivo de root: dai o container descartavel.
SEERR_CFG_ABS="$(cd "$(dirname "$SEERR_CFG")" 2>/dev/null && pwd)/$(basename "$SEERR_CFG")"
# A checagem olha o CONTEUDO, nao so' o diretorio: o de topo pode ja' estar no 1000 enquanto os
# arquivos dentro (settings.json, db/, logs/, cache/) continuam root-owned — foi assim que o
# seerr entrou em crash-loop com EACCES mesmo com o diretorio "certo".
if [ -d "$SEERR_CFG" ] && [ -n "$(find "$SEERR_CFG" \( ! -uid 1000 -o ! -gid 1000 \) -print -quit 2>/dev/null)" ]; then
  docker run --rm -v "$SEERR_CFG_ABS":/c alpine:latest chown -R 1000:1000 /c >/dev/null 2>&1 \
    && echo "  seerr: dono do config ajustado para 1000:1000 (o container roda como node)" \
    || echo "  AVISO: nao ajustei o dono de $SEERR_CFG — o seerr pode falhar no boot com EACCES"
fi

# --- 7b. Firewall: portas do ingress e do resolver para a rede da VPN ---
PROGRESS_CUR="7b. Firewall: portas do ingress e do resolver para a rede da VPN"
# O peer da VPN chega pelo IP do tunel (o nginx esta' em 0.0.0.0) ou pela rota da LAN que o cliente
# anuncia; quem barrava era o ufw, com regra so' para 192.168.1.0/24. Idempotente: o proprio ufw
# ignora regra repetida. Sem `sudo -n` (senha) o setup nao trava — avisa e segue.
if [ -n "$VPN_CIDR" ]; then
  if command -v ufw >/dev/null 2>&1 && sudo -n ufw status 2>/dev/null | grep -q '^Status: active'; then
    _rules=("53:udp:dns wildcard (vpn)" "53:tcp:dns wildcard (vpn)" \
            "${NGINX_HTTP_PORT:-80}:tcp:media stack nginx (vpn)")
    # headless nao tem Plex: a regra da porta dele seria uma abertura para um service que nao existe
    # neste deploy (o flavor e' literalmente a ausencia do media server).
    [ "$STACK" = "headless" ] || _rules+=("${PLEX_PORT:-32400}:tcp:plex direto (vpn)")
    for _r in "${_rules[@]}"; do
      _port="${_r%%:*}"; _rest="${_r#*:}"; _proto="${_rest%%:*}"; _comment="${_rest#*:}"
      sudo -n ufw allow from "$VPN_CIDR" to any port "$_port" proto "$_proto" comment "$_comment" >/dev/null \
        || echo "  AVISO: ufw recusou a regra ${_port}/${_proto} para $VPN_CIDR"
    done
    unset _rules _r _port _rest _proto _comment
    echo "Firewall: $VPN_CIDR liberado em ${NGINX_HTTP_PORT:-80}/tcp e 53/udp+tcp$([ "$STACK" = headless ] || echo " e ${PLEX_PORT:-32400}/tcp")"
  else
    echo "!! VPN_CIDR=$VPN_CIDR definido, mas o ufw nao esta' ativo ou o sudo pede senha:"
    echo "   sudo ufw allow from $VPN_CIDR to any port ${NGINX_HTTP_PORT:-80} proto tcp   # e 32400/tcp, 53/udp, 53/tcp"
  fi
fi

# --- 8. Sobe o stack? ---
PROGRESS_CUR="8. Sobe o stack?"
if [ "$DO_UP" = "ask" ]; then
  if [ "$AUTOYES" = "1" ] || { [ ! -t 0 ] && [ -n "${EVENT_HUB_PIPELINE:-}" ]; }; then DO_UP=yes; else
    # o que vem depois do `up` depende do flavor: com ANIME=1 nao ha' Sonarr a configurar
    [ "$ANIME" = "1" ] && _prompt="Subir o stack agora (docker compose up -d) e configurar o anideck? [S/n]: " \
      || _prompt="Subir o stack agora (docker compose up -d) e configurar o Sonarr? [S/n]: "
    read -rp "$_prompt" r || true
    case "${r:-s}" in s|S|"") DO_UP=yes ;; *) DO_UP=no ;; esac
  fi
fi

if [ "$DO_UP" = "no" ]; then
  echo ""
  echo "== Configs prontas. Suba com: docker compose $COMPOSE_F up -d =="
  if [ "$ANIME" = "1" ]; then
    echo "  (pos-up manual: abra o anideck em http://localhost:32560 — Host: anime.localhost)"
  else
    echo "  (pos-up manual: configure o Sonarr em http://localhost:32560 — Host: sonarr.localhost)"
  fi
  if [ "${PLAYER:-0}" = "1" ]; then
    if [ "${PLAYER_FROM_SOURCE:-0}" = "1" ]; then
      echo "player: ativo — build do checkout ${PLAYER_BUILD_CONTEXT} (imagem ${PLAYER_SOURCE_IMAGE:-liveplay:source}), sem porta publicada;"
    else
      echo "player: ativo — imagem ${PLAYER_IMAGE}:${PLAYER_VERSION}, sem porta publicada;"
    fi
    echo "        Host: player.localhost (ou player.$LAN_DOMAIN); UI em http://localhost:${NGINX_ALT_PORT:-32560}/ com esse Host"
  fi
  exit 0
fi

# Recheck minimo antes do up: o preflight ja passou, mas um Docker que sumiu no meio do setup
# (removido, PATH trocado) tem que parar AQUI, com a mesma mensagem/fail-closed, nao no compose.
# >>> setup-deps-recheck >>>
ensure_dependencies docker
# <<< setup-deps-recheck <<<

# Preflight de colisao de nomes (Frente J): container alvo ja existente de
# OUTRO projeto compose faz o compose up morrer com Conflict cru no meio da
# criacao (run 18: testhub do stack manual). Nomear aqui, antes de build/pull.
for _svc in hub anideck nginx transmission vpn; do
  _cn="${NAME_PREFIX:-}${_svc}"
  _proj="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$_cn" 2>/dev/null || true)"
  if [ -n "$_proj" ] && [ "$_proj" != "$COMPOSE_PROJECT_NAME" ]; then
    echo "ERRO: colisao de nome: container $_cn ja existe (projeto compose $_proj, esperado $COMPOSE_PROJECT_NAME) — NAME_PREFIX colide com um stack existente no host" >&2
    exit 1
  fi
done
unset _svc _cn _proj

# Pre-flight do proxy (opt-in): antes de subir, confere que ./proxy.json e' JSON valido e que
# TODO destino tem a forma host:porta. Um erro aqui e' barato; um proxy.json malformado vira
# proxy que recusa conexoes em runtime — e o seerr perde o caminho pro Sonarr.
if [ "$PROXY" = "1" ]; then
  if ! python3 - <<'PY'
import json, re, sys
try:
    cfg = json.load(open("proxy.json"))
except Exception as e:
    sys.stderr.write(f"proxy.json nao e' JSON valido: {e}\n")
    sys.exit(1)
dests = cfg.get("destinations") or {}
if not isinstance(dests, dict):
    sys.stderr.write("proxy.json: 'destinations' deve ser um objeto\n")
    sys.exit(1)
for nome, alvo in dests.items():
    m = re.fullmatch(r"([^:\s]+):(\d+)", str(alvo))
    if not m or not (1 <= int(m.group(2)) <= 65535):
        sys.stderr.write(f"proxy.json: destino '{nome}' invalido (esperado host:porta): {alvo!r}\n")
        sys.exit(1)
PY
  then
    echo "ERRO: ./proxy.json invalido — corrija antes de subir (modelo em scripts/proxy.json)." >&2
    exit 1
  fi
fi

echo ""
echo "== Subindo o stack (STACK=$STACK) =="
# --up-external: o chamador (o driver de e2e) e' o dono do ciclo de vida E da preparacao das
# imagens — ele puxa/builda o que o `up` nao resolve antes de subir. Repetir pull/build aqui
# duplicaria o trabalho e falharia numa maquina sem credencial do registro (o compose que ele
# sobe usa a copia local). O bloco do EXECUTOR continua nos dois modos: ele nao e' servico do
# compose e o guard dos commands e' barato.
PREPARE_IMAGES=1
[ "$DO_UP" = "external" ] && PREPARE_IMAGES=0
# com HUB=1 a image do hub vem do projeto dele (o codigo do hub nao mora neste repo)
# HUB_IMAGE com "/" e' referencia de registro/namespace (ex.: ghcr.io/owner/img:tag):
# nesse caso a image ja' esta publicada e so' fazemos o pull. Sem "/" (ex.: nervature:local)
# mantemos o build local a partir de HUB_DIR.
# CARGO_BUILD_JOBS limita os jobs paralelos do cargo: sem isso o build do hub
# dentro do Docker pega todos os nucleos e trava o uso interativo da maquina.
if [ "$HUB" = "1" ] && [ "$PREPARE_IMAGES" = "1" ]; then
  case "$HUB_IMAGE" in
    */*)
      docker pull "$HUB_IMAGE" \
        || { echo "ERRO: pull da image do hub '$HUB_IMAGE' falhou — verifique o registro e a tag." >&2; exit 1; }
      ;;
    *)
      docker build -q --build-arg "CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-3}" \
        -t "$HUB_IMAGE" "$HUB_DIR" >/dev/null
      ;;
  esac
fi
# A image do executor (subscribers de `command`) mora NESTE repo, em executor/, e NAO e um
# service do compose: se faltar, o hub sobe normal e so descobre na hora da entrega — o
# container nao pode ser criado (404 no pull), o comando vira falha permanente e o evento ja
# foi consumido. Builda e confere aqui, antes de subir o stack, pra falhar cedo e alto.
if [ "$HUB" = "1" ]; then
  docker build -q -t "$HUB_EXECUTOR_IMAGE" ./executor >/dev/null \
    || { echo "ERRO: build da image do executor falhou — os comandos do hub nao vao rodar." >&2; exit 1; }
  docker image inspect "$HUB_EXECUTOR_IMAGE" >/dev/null 2>&1 \
    || { echo "ERRO: image '$HUB_EXECUTOR_IMAGE' nao encontrada depois do build." >&2; exit 1; }
  # A image nao carrega command nenhum: quem manda e' o DIRETORIO montado em /scripts. Sem esta
  # conferencia o deploy sobe "healthy" e cada entrega por `command` morre depois com exit 64
  # (unknown command), com o evento ja consumido. Compara o que o events.json declara com o que
  # o runner da image consegue resolver naquele diretorio.
  if declaration=$(python3 - ./events.json <<'PY'
import json, sys
try:
    topology = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(0)
for topic in (topology.get("topics") or {}).values():
    for subscriber in topic.get("subscribers") or []:
        if subscriber.get("kind") == "command" and subscriber.get("command"):
            print(subscriber["command"])
PY
  ) && [ -n "$declaration" ]; then
    available=$(docker run --rm --entrypoint python3 -v "$HUB_SCRIPTS_DIR:/scripts:ro" \
      "$HUB_EXECUTOR_IMAGE" /runner.py --list 2>/dev/null)
    for command in $declaration; do
      grep -qxF "$command" <<< "$available" \
        || { echo "ERRO: command '$command' esta no events.json e nao em $HUB_SCRIPTS_DIR (o runner da image nao o resolve)." >&2; exit 1; }
    done
    echo "== executor: $(printf '%s\n' "$declaration" | wc -l) command(s) do events.json presentes em $HUB_SCRIPTS_DIR"
  fi
  # O par (hub, executor) tem de combinar: como a image do executor nao carrega command, quem
  # monta o diretorio e' o hub — e so' um hub que conhece HUB_EXECUTOR_SCRIPTS faz isso. Uma tag
  # publicada antiga ignora a variavel em silencio e TODO command morreria em exit 64 (o hub
  # ficaria "healthy"). Checa a capacidade na propria image do hub, antes de subir.
  if [ -z "$(docker run --rm --entrypoint python3 "$HUB_EXECUTOR_IMAGE" /runner.py --list 2>/dev/null)" ]; then
    # `docker run ... --help | grep -q`: o grep sai no primeiro match e o docker run leva SIGPIPE
    # no meio dos ~3,5 kB de help; com `set -o pipefail` o pipeline inteiro falha, de forma
    # intermitente (medido: 1 falha espuria em 15 execucoes). Le o help inteiro para uma variavel
    # e decide sem pipe.
    hub_help="$(docker run --rm "$HUB_IMAGE" --help 2>/dev/null || true)"
    case "$hub_help" in
      *--executor-scripts*) ;;
      *) echo "ERRO: a image do hub '$HUB_IMAGE' nao conhece HUB_EXECUTOR_SCRIPTS/--executor-scripts e a do executor nao tem script embutido: nenhum command rodaria. Use HUB_IMAGE=nervature:local (build do fonte) ou uma versao publicada do hub com esse suporte." >&2; exit 1 ;;
    esac
  fi
  # DEPLOY_AUTO=1: a etapa deploy do pipeline passa pelo `--executor-stack-dir` (o hub entrega ao
  # executor o caminho do HOST que o deploy usa como --project-directory). Uma imagem publicada
  # antiga rejeita a flag e o hub entra em restart loop; falha aqui, antes do `compose up`.
  if [ "$DEPLOY_AUTO" = "1" ]; then
    hub_help="${hub_help:-$(docker run --rm "$HUB_IMAGE" --help 2>/dev/null || true)}"
    case "$hub_help" in
      *--executor-stack-dir*) ;;
      *) echo "ERRO: a image do hub '$HUB_IMAGE' e' antiga demais para o pipeline de deploy (nao conhece --executor-stack-dir) e entraria em restart loop. Use HUB_IMAGE=nervature:local (build do fonte) ou um release publicado mais novo." >&2; exit 1 ;;
    esac
  fi
fi
# ANIME=1: a imagem do anideck vem do CHECKOUT do repo dele (o codigo nao mora aqui, mesmo
# padrao do hub). O checkout ja' foi garantido no bloco do ANIME la' em cima (clone de ANIME_REPO
# quando ausente, fetch quando existe). ANIME_IMAGE com "/" e' referencia de registro (ex.:
# ghcr.io/owner/img:tag) e vira pull; sem "/" e' tag local e vira build. Falha cedo: sem a imagem o
# service entra em create-failed e o `download.completed` fica em retry contra um container que nao existe.
if [ "$ANIME" = "1" ] && [ "$PREPARE_IMAGES" = "1" ]; then
  case "$ANIME_IMAGE" in
    */*)
      docker pull "$ANIME_IMAGE" \
        || { echo "ERRO: pull da image do anideck '$ANIME_IMAGE' falhou — verifique o registro e a tag." >&2; exit 1; }
      ;;
    *)
      [ -f "$ANIME_DIR/pnpm-workspace.yaml" ] \
        || { echo "ERRO: ANIME_DIR='$ANIME_DIR' nao parece o checkout do anideck (falta pnpm-workspace.yaml) — aponte ANIME_DIR ou use ANIME_IMAGE de registro." >&2; exit 1; }
      docker compose $COMPOSE_F build anideck \
        || { echo "ERRO: build da image do anideck falhou — o importer do fluxo de anime nao vai rodar." >&2; exit 1; }
      ;;
  esac
fi
# PLAYER=1 + PLAYER_FROM_SOURCE=1: compila o service do CHECKOUT. A tag do build e' outra
# (PLAYER_SOURCE_IMAGE, default liveplay:source) para nao sombrear a tag publicada no host — senao um
# pull futuro de ghcr.io/ravileal/liveplay:<tag> viraria no-op e o build local responderia pela
# release. `up -d` nao rebuilda tag existente, entao o build e' explicito: com a flag em 1, o que sobe
# e' sempre este source tree.
if [ "$PREPARE_IMAGES" = "1" ] && [ "${PLAYER:-0}" = "1" ] && [ "${PLAYER_FROM_SOURCE:-0}" = "1" ]; then
  echo "   player: build do checkout ${PLAYER_BUILD_CONTEXT} (PLAYER_FROM_SOURCE=1)"
  docker compose $COMPOSE_F build player \
    || { echo "ERRO: build do player falhou — com PLAYER_FROM_SOURCE=1 a imagem publicada NAO e' usada. Verifique ${PLAYER_BUILD_CONTEXT}/app/Dockerfile ou volte com PLAYER_FROM_SOURCE=0." >&2; exit 1; }
fi
if [ "$DO_UP" = "external" ]; then
  echo ""
  echo "== ciclo de vida EXTERNO: os containers sao de quem chamou (sem 'compose up' aqui) =="
  echo "   imagens ja' preparadas pelo chamador; o pos-up abaixo assume o stack no ar (o chamador sobe ANTES deste ponto)."
else
# O translator e' efemero: imagem e deploy saem SOMENTE pela pipeline translator-release do hub
# (README). Quando o overlay esta no compose, o up generico recebe a lista explicita de servicos
# sem ele — `up -d --remove-orphans` sem lista criaria/buildaria o translator fora da pipeline.
_up_services=""
if [ "${PTBR_SUBS:-0}" = "1" ] && [ "$ANIME" = "1" ]; then
  _up_services="$(docker compose $COMPOSE_F config --services 2>/dev/null | grep -vx translator || true)"
  if [ -z "$_up_services" ]; then
    echo "ERRO: nao consegui listar os servicos do compose para excluir o translator do up." >&2
    exit 1
  fi
fi
if [ -n "$_up_services" ]; then
  # shellcheck disable=SC2086
  docker compose $COMPOSE_F up -d --remove-orphans $_up_services
else
  docker compose $COMPOSE_F up -d --remove-orphans
fi
unset _up_services

# STACK=headless: container de um service que saiu do projeto por PROFILE nao e' orfao para o
# compose — ele conhece o service (o overlay o declara), so' nao o habilita —, entao o
# `--remove-orphans` acima NAO o remove e um `jellyfin` de um flavor anterior continuaria de pe'
# (porta publicada, RAM, e o `ps` mostrando media server num deploy que promete nao ter nenhum).
# Remove os quatro explicitamente: no headless eles nao existem, e sem container o `rm` nao faz
# nada (idempotente). `--profile media` e' o que os traz para o modelo do compose; o `-f` (force)
# evita o prompt interativo do rm.
if [ "$STACK" = "headless" ]; then
  docker compose $COMPOSE_F --profile media rm -sf plex jellyfin sonarr seerr >/dev/null 2>&1 \
    && echo "   headless: nenhum container de media server (plex/jellyfin/sonarr/seerr)" \
    || echo "   AVISO: nao removi containers de media server — veja 'docker compose ps -a --profile media'"
fi

# O compose monta a conf do nginx como ARQUIVO unico, e bind-mount de arquivo fica preso ao
# inode: reescrever a conf no host pode nao chegar no container, e nem `restart` resolve (o mount
# e' do container, nao do processo). So' recriar. Por isso a checagem compara o que o container
# REALMENTE esta' lendo com o arquivo no host — assim ela tambem conserta um container que subiu
# com conf antiga, nao so' reage a uma mudanca desta rodada.
# O sintoma nao aparece em log nenhum: a rota NOVA cai no servidor default (abre a UI errada) e a
# ANTIGA responde 502 — foi o que aconteceu ao renomear a rota do seerr (seerr.* abria o Jellyfin).
if docker inspect "${NAME_PREFIX:-}nginx" >/dev/null 2>&1; then
  CONF_HOST="$(sha256sum nginx/nginx.generated.conf 2>/dev/null | cut -d' ' -f1)"
  CONF_CTR="$(docker exec "${NAME_PREFIX:-}nginx" sha256sum /etc/nginx/nginx.conf 2>/dev/null | cut -d' ' -f1)"
  if [ -n "$CONF_HOST" ] && [ "$CONF_HOST" != "$CONF_CTR" ]; then
    echo "   nginx: o container le' uma conf antiga (bind-mount preso ao inode) — recriando"
    docker compose $COMPOSE_F up -d --force-recreate nginx
  fi
fi
# INSTANCIA SECUNDARIA: publica os aliases na rede `ingress` (ver o bloco do NAME_PREFIX).
# Idempotente por ESTADO, nao por "tentar e ignorar o erro": le' os aliases que o container ja'
# tem na rede e so' age quando o alias pedido nao esta' la' (container recem-criado pelo `up`,
# primeira rodada, ou conectado a mao com outro nome). Reconecta em vez de so' `connect` porque
# connect de um container que ja' esta' na rede falha com "already exists" e NAO corrige o alias.
# Roda DEPOIS do `up` e do recreate do nginx: um container recriado depois perderia a conexao.
ingress_publish_alias() { # ingress_publish_alias <container-name> <alias>
  local ctr="$1" alias="$2" cur=""
  if ! docker inspect "$ctr" >/dev/null 2>&1; then
    echo "   AVISO: container '$ctr' ausente — alias $alias nao publicado" >&2
    return 0
  fi
  cur="$(docker inspect -f '{{with index .NetworkSettings.Networks "ingress"}}{{json .Aliases}}{{end}}' "$ctr" 2>/dev/null || true)"
  if printf '%s' "$cur" | grep -q "\"$alias\""; then
    echo "   ingress: $ctr -> $alias (ja' publicado)"
    return 0
  fi
  docker network disconnect -f ingress "$ctr" >/dev/null 2>&1 || true
  if docker network connect --alias "$alias" ingress "$ctr" >/dev/null 2>&1; then
    echo "   ingress: $ctr -> $alias"
  else
    echo "   AVISO: nao consegui ligar $ctr na rede 'ingress' (alias $alias)" >&2
  fi
}
if [ -n "$INGRESS_TRACKER_ALIAS" ]; then
  ingress_publish_alias "${NAME_PREFIX:-}anideck" "$INGRESS_TRACKER_ALIAS"
  ingress_publish_alias "${NAME_PREFIX:-}nginx" "$INGRESS_NGINX_ALIAS"
fi

fi
if [ "$HUB" = "1" ]; then
  echo "   Hub: hub de events em http://hub.localhost (retry por subscriber, retention de 30 days)."
fi

# --- 8b. ApiKeys do executor do hub ---
PROGRESS_CUR="8b. ApiKeys do executor do hub"
# O .env e' escrito ANTES do up (o compose precisa dele), mas a ApiKey do Sonarr so' existe
# depois que o container sobe e o config.xml e' criado — e a do Jellyfin so' depois do wizard.
# O hub passa esses valores ao container do executor por --executor-env: sem eles, TODA entrega
# por `command` falha com "SONARR_API_KEY nao definido" (license-br, jellyfin-refresh,
# prioritize-episodes, e o progressive-import, que agora roda por tick e morre igual sem a key)
# e o evento ja' foi consumido. Por isso a gravacao e' aqui: le' a key que o Sonarr gerou e
# recria o hub pra ele pegar o valor novo.
if [ "$HUB" = "1" ] && [ "$ANIME" = "1" ]; then
  # ANIME=1: nao ha' Sonarr de quem ler ApiKey, e os commands que a usavam (license-br,
  # prioritize-episodes, progressive-import) ja' sairam do events.json pelo `--without sonarr`.
  # O executor continua recebendo SONARR_* vazios do compose — nenhum command do flavor os le'.
  echo "== ApiKeys do executor (hub): SONARR_API_KEY nao se aplica (ANIME=1, Sonarr estacionado)"
fi
if [ "$HUB" = "1" ] && [ "$ANIME" != "1" ]; then
  echo "== ApiKeys do executor (hub) =="
  CFG_SONARR=""
  for i in $(seq 1 60); do
    CFG_SONARR="$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' sonarr/config/config.xml 2>/dev/null || true)"
    [ -n "$CFG_SONARR" ] && break
    sleep 4
  done
  if [ -n "$CFG_SONARR" ]; then
    set_env SONARR_API_KEY "$CFG_SONARR"
    echo "   SONARR_API_KEY: gravada (lida do config.xml do Sonarr)"
  else
    echo "   AVISO: sem ApiKey no config.xml — as entregas por command vao falhar." >&2
  fi
  # Jellyfin: a key e' criada pelo wizard (secao 11). Sem STACK=jellyfin nao ha' o que ler aqui.
  if [ "$STACK" = "jellyfin" ]; then
    echo "   JELLYFIN_API_KEY: gravada pelo wizard (secao 11) — o hub e' recriado la'."
  fi
  docker compose $COMPOSE_F up -d --force-recreate hub >/dev/null 2>&1 \
    || echo "   AVISO: nao recriei o hub — rode 'docker compose $COMPOSE_F up -d --force-recreate hub'." >&2

  # --- 8c. Relogio do progressive-import: sempre ativo, sem pausa/resume ---
  # A atividade virou sempre ativa (interval_seconds 20): a passada sem pack e' ociosa e sai 0.
  # O estado `paused` de um deploy antigo sobrevive ao restart e nenhum grab o retoma mais, entao
  # o boot garante UMA vez que a atividade esta' ativa. Nao le' a queue do Sonarr: a cadencia nao
  # depende de pack em voo. O hub nao publica porta — a leitura e o POST saem de dentro do
  # container do Sonarr, que esta' na mesma rede.
  TICK_URL="http://hub:8095/activities/progressive-import-tick"
  TICK_STATUS=""
  for i in $(seq 1 15); do  # ate ~30 s: o hub acabou de ser recriado
    if TICK_JSON="$(docker exec "${NAME_PREFIX:-}sonarr" curl -s -m 10 "$TICK_URL")"; then
      TICK_STATUS="$(printf '%s' "$TICK_JSON" | python3 -c 'import json, sys
try:
    print(json.load(sys.stdin).get("status", ""))
except Exception:
    print("")')"
      [ -n "$TICK_STATUS" ] && break
    fi
    sleep 2
  done
  if [ -z "$TICK_STATUS" ]; then
    echo "   AVISO: nao li o estado da atividade progressive-import-tick — relogio nao reconciliado." >&2
  elif [ "$TICK_STATUS" = "paused" ]; then
    if docker exec "${NAME_PREFIX:-}sonarr" curl -sf -m 10 -X POST "$TICK_URL/resume" >/dev/null; then
      echo "   progressive-import: relogio retomado (sempre ativo, sem pausa)"
    else
      echo "   AVISO: POST $TICK_URL/resume falhou — relogio segue pausado." >&2
    fi
  else
    echo "   progressive-import: atividade $TICK_STATUS — sempre ativa"
  fi
fi

# ANIME=1: o Sonarr nao sobe neste deploy (profile `series` do override), entao as secoes 9 e 10
# inteiras saem do caminho — nao ha' API para esperar, download client/indexer/profiles a
# aplicar, nem gatilho do hub a conferir: e' tudo do fluxo de serie que a flag estaciona.
# Servico parado que ainda assim e' configurado e' pior que servico ausente: o setup falharia
# no wait de 6min ("Sonarr nao respondeu") e derrubaria um deploy que estava correto.
if [ "$ANIME" = "1" ]; then
  echo ""
  echo "== ANIME=1: Sonarr estacionado — secao 9/10 (espera + customize) pulada =="
else
  # --- 9. Pós-up: espera o Sonarr (config.xml + API) — o customize (secao 10)
  #        creates download client/indexer/formats/profiles de forma idempotente ---
  # SONARR_BASE: override p/ tests/portas alternativas (default: nginx do stack)
  # SONARR_BASE ja' definido no topo (lido do .env quando existe)
  API="$SONARR_BASE/api/v3"
  HOST_H="Host: sonarr.localhost"

  echo "== Aguardando Sonarr subir (config.xml com ApiKey + API) =="
  # boot FRIO (config zerada) roda a migracao do DB e pode levar 2-3min ate a
  # API abrir — loop unico (ate 6min) lendo a key do config.xml a cada tick
  UP=0
  for i in $(seq 1 90); do
    CFG="$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' sonarr/config/config.xml 2>/dev/null || true)"
    if [ -n "$CFG" ]; then
      CODE="$(curl -s -o /dev/null -w '%{http_code}' -H "$HOST_H" -H "X-Api-Key: $CFG" "$API/system/status" || true)"
      [ "$CODE" = "200" ] && UP=1 && break
    fi
    sleep 4
  done
  if [ "$UP" != "1" ]; then
    echo "ERRO: Sonarr nao respondeu a API em 6min — configure o download client manualmente (README)." >&2
    exit 1
  fi
  echo "  Sonarr no ar."

  # --- 10. Customize: download client + indexer + profiles por fonte + license BR ---
  if command -v python3 >/dev/null 2>&1; then
    echo ""
    echo "== Customizando Sonarr (formats, profiles CR/DSNP/AMZ/Genérico, license BR) =="
    LAN_IP="${LAN_IP:-}" python3 scripts/sonarr-customize.py || echo "  customize falhou — rode manualmente: python3 scripts/sonarr-customize.py"

    # --- 10b. o gatilho do hub tem que existir DE VERDADE ---
    # Sem a notification Webhook -> /ingest o Sonarr nunca publica SeriesAdd: o topico
    # media.added nao dispara e o command license-br nao roda (a serie fica no profile que
    # veio do add). O customize a cria; aqui a gente CONFERE pelo estado (API), nao pelo log
    # dele — foi assim que a webhook sumiu em silencio e o setup fechou 0.
    if [ "$HUB" = "1" ]; then
      # O customize acabou de reescrever as notifications e o Sonarr aplica isso em runtime: uma
      # leitura que caia no meio da recarga volta sem JSON, e um curl unico derrubava o setup com
      # "o Sonarr nao tem a notification" num deploy correto (medido: RUN 1 exit 1 no e2e local).
      # Aqui "missing" (estado de verdade) falha na hora; transporte/5xx ganham 6 tentativas de 5s,
      # e a ApiKey e' RELIDA do config.xml a cada volta: se o Sonarr regravou o config no meio, a
      # variavel antiga viraria 401 e o gate mediria a key em vez do gatilho.
      GATILHO=""
      for i in $(seq 1 6); do
        CFG="$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' sonarr/config/config.xml 2>/dev/null || true)"
        gatilho_body="$(mktemp)"
        gatilho_code="$(curl -s -o "$gatilho_body" -w '%{http_code}' --max-time 15 \
          -H "$HOST_H" -H "X-Api-Key: $CFG" "$API/notification" 2>/dev/null || true)"
        GATILHO="$(python3 -c 'import json,sys
try: ns = json.load(sys.stdin)
except Exception: print("erro"); raise SystemExit
print("ok" if any(n.get("implementation") == "Webhook"
                  and any("/ingest" in str(f.get("value")) for f in (n.get("fields") or []))
                  for n in ns) else "missing")' < "$gatilho_body" 2>/dev/null || echo erro)"
        rm -f "$gatilho_body"
        case "$GATILHO" in
          ok|missing) break ;;
        esac
        echo "   (gatilho: tentativa $i sem resposta util — HTTP ${gatilho_code:-nenhum}, key de ${#CFG} chars)" >&2
        sleep 5
      done
      if [ "$GATILHO" != "ok" ]; then
        echo "ERRO: o Sonarr nao tem a notification Webhook -> /ingest (estado: $GATILHO)." >&2
        echo "      Sem ela o hub nao recebe SeriesAdd e o license-br nao roda." >&2
        exit 1
      fi
      echo "   hub: gatilho confirmado (Sonarr -> Webhook -> /ingest)"
    fi
  else
    echo ""
    echo "AVISO: python3 nao installed — pulei a customizacao de profiles/formats."
    echo "  Instale python3 e rode: python3 scripts/sonarr-customize.py"
  fi

fi
# --- 11. Media server pos-up ---
PROGRESS_CUR="11. Media server pos-up"
#      plex: provisionador (claim + biblioteca via SQLite + prefs + token)
#      jellyfin: wizard automatico (admin + biblioteca 'Animes') via API
# Diretorio de config do Plex no host: env > flavor com Preferences.xml ja' criado
# (plex/config ou config, como o setup ja' resolvia) > ./config (bind do compose).
if [ -z "${PLEX_CONFIG_DIR:-}" ]; then
  PLEX_CONFIG_DIR=""
  for c in "plex/config" "config"; do
    if [ -f "$c/Library/Application Support/Plex Media Server/Preferences.xml" ]; then
      PLEX_CONFIG_DIR="$c"
      break
    fi
  done
  [ -n "$PLEX_CONFIG_DIR" ] || PLEX_CONFIG_DIR="config"
fi
export PLEX_CONFIG_DIR

# translator (opt-in PTBR_SUBS=1): traduz a subtitle embutida EN->PT-BR no import. A imagem e o
# deploy saem SOMENTE pela pipeline translator-release do hub (checkout -> gates -> build ->
# smoke -> deploy); o setup nunca builda nem sobe o servico — so' reporta o estado e aponta a
# pipeline. O hub o acorda sob demanda (ephemeral_services) e o `up` generico o exclui.
postup_translator() {
  [ "${PTBR_SUBS:-0}" = "1" ] || return 0
  echo ""
  echo "== translator (traducao EN->PT-BR da subtitle embutida no import) =="
  echo "  imagem e deploy saem SOMENTE pela pipeline translator-release do hub;"
  echo "  o setup nao builda nem sobe o translator — o hub o acorda sob demanda."
  local cid status
  cid="$(docker compose $COMPOSE_F ps -q translator 2>/dev/null || true)"
  if [ -n "$cid" ]; then
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || true)"
    echo "  translator: container presente (status: ${status:-desconhecido})"
  else
    echo "  translator: sem container ainda — dispare a pipeline translator-release no hub"
  fi
}

if [ "$STACK" = "plex" ] && command -v python3 >/dev/null 2>&1; then
  echo ""
  echo "== Provisionando o Plex (claim, biblioteca, prefs e token) =="
  # Um caminho so' (host e e2e chamam o mesmo script). Saida 3 = claim pendente:
  # nao e' falha de infra, o setup segue e o Seerr/hub ficam como estao.
  PLEX_CONFIG_DIR="$PLEX_CONFIG_DIR" PLEX_PORT="$PLEX_PORT" \
  PLEX_CONTAINER="${PLEX_CONTAINER:-${NAME_PREFIX:-}plex}" \
  PLEX_SECTION="${PLEX_SECTION:-Animes}" PLEX_ROOT="${PLEX_ROOT:-/animes}" \
  PLEX_LAN_IP="${LAN_IP:-}" \
  ENV_FILE=.env PLEX_COMPOSE="$COMPOSE_F" PLEX_SERVICE=plex \
    bash scripts/plex-provision.sh || echo "  provisionamento do Plex pendente — veja a mensagem acima"

  # O provisionador grava no .env a URL de SONDA (127.0.0.1). O executor do hub fala
  # com o Plex pela media_net, entao a URL gravada tem que ser a INTERNA do stack.
  set_env PLEX_URL "$PLEX_URL"

  # HUB=1: o env do executor e' fixado na criacao. Recria o hub so' quando o .env
  # tem PLEX_TOKEN; a saida 3 do provisionador nao aborta nem inventa token.
  if [ "${HUB:-0}" = "1" ]; then
    PLEX_TOKEN_ENV="$(sed -n 's/^PLEX_TOKEN=//p' .env 2>/dev/null | head -1)"
    if [ -n "$PLEX_TOKEN_ENV" ]; then
      PLEX_TOKEN="$PLEX_TOKEN_ENV"
      export PLEX_URL PLEX_TOKEN
      echo "   PLEX_TOKEN: gravada no .env (PlexOnlineToken do Preferences.xml) — hub recriado"
      docker compose $COMPOSE_F up -d --force-recreate hub >/dev/null 2>&1 \
        || echo "   AVISO: nao recriei o hub — rode 'docker compose $COMPOSE_F up -d --force-recreate hub'." >&2
    else
      echo "   AVISO: sem PLEX_TOKEN no .env (Plex ainda nao claimado?) — hub nao recriado." >&2
      echo "          o command plex-refresh vai falhar com PLEX_TOKEN nao definido." >&2
      echo "          Depois do claim: docker compose $COMPOSE_F up -d --force-recreate hub" >&2
    fi
  fi

  # Seerr (Seerr) apontado pro PLEX: usa o token do plex.tv do dono, que
  # ja mora no Preferences.xml do Plex claimado — sem tela e sem PIN (defina
  # PLEX_TOKEN=... pra forcar outro token). Media server = plex.
  # ANIME=1 estaciona o seerr (profile `series`): configurar um servico que nao subiu so' gera
  # erro no log e uma dica falsa ("seerr ainda subindo?"). O bloco sai inteiro.
  if [ "$ANIME" = "1" ]; then
    echo ""
    echo "== ANIME=1: seerr estacionado — setup de pedidos (seerr) pulado =="
  else
    echo ""
    echo "== Configurando Seerr/Seerr (pedidos de media: Plex + Sonarr) =="
    SEERR_URL="${SEERR_URL:-$SONARR_BASE}" SONARR_BASE="$SONARR_BASE" \
    SEERR_SERVER=plex \
      python3 scripts/seerr-setup.py \
      || echo "  seerr ainda subindo? rode depois: SEERR_SERVER=plex python3 scripts/seerr-setup.py"
  fi
elif [ "$STACK" = "jellyfin" ] && command -v python3 >/dev/null 2>&1; then
  echo ""
  echo "== Configurando Jellyfin (wizard automatico: admin + biblioteca) =="
  # jellyfin-setup.py cria a JELLYFIN_API_KEY no .env e recria o hub (que a
  # repassa ao executor). O `|| echo` antigo engolia o exit: o setup fechava 0
  # com o hub sem a chave e toda entrega do jellyfin-refresh morria em
  # temporary_failure. Insiste 3x (o runner lento as vezes perde o wait de 120s)
  # e, com HUB=1, falhar aqui derruba o setup.
  JA_SETUP_OK=0
  for i in $(seq 1 3); do
    JELLYFIN_URL="${JELLYFIN_URL:-$SONARR_BASE}" JELLYFIN_PASSWORD="${JELLYFIN_PASSWORD:-admin123}" \
      python3 scripts/jellyfin-setup.py && { JA_SETUP_OK=1; break; }
    if [ "$i" -lt 3 ]; then
      echo "  jellyfin-setup tentativa $i/3 falhou — nova tentativa em 20s"
      sleep 20
    fi
  done
  if [ "$JA_SETUP_OK" != "1" ]; then
    echo "  FALHOU: jellyfin-setup.py nao concluiu (3 tentativas) — a JELLYFIN_API_KEY nao foi gravada no .env"
    if [ "${HUB:-0}" = "1" ]; then
      echo "  sem a JELLYFIN_API_KEY o hub deixa toda entrega do jellyfin-refresh em temporary_failure"
      exit 1
    fi
    echo "  jellyfin ainda subindo? rode depois: JELLYFIN_PASSWORD=... python3 scripts/jellyfin-setup.py"
  fi

  if [ "$ANIME" = "1" ]; then
    echo ""
    echo "== ANIME=1: seerr estacionado — setup de pedidos (seerr) pulado =="
  else
    echo ""
    echo "== Configurando Seerr (pedidos de media: Jellyfin + Sonarr) =="
    SEERR_URL="${SEERR_URL:-$SONARR_BASE}" SONARR_BASE="$SONARR_BASE" \
    JELLYFIN_PASSWORD="${JELLYFIN_PASSWORD:-admin123}" \
      python3 scripts/seerr-setup.py \
      || echo "  seerr ainda subindo? rode depois: python3 scripts/seerr-setup.py"
  fi

  # Plugin companion do Litefin (cliente de TV Tizen/webOS). Instala codigo de
  # terceiro (md5 conferido contra o manifesto), por isso e opt-in: LITEFIN_PLUGIN=1.
  # Sem ele o app mostra "o servidor nao encontra o seerr".
  if [ "${LITEFIN_PLUGIN:-0}" = "1" ]; then
    echo ""
    echo "== Plugin do Litefin no Jellyfin (integração Seerr do client de TV) =="
    JELLYFIN_URL="${JELLYFIN_URL:-http://127.0.0.1:8096}" \
    JELLYFIN_PASSWORD="${JELLYFIN_PASSWORD:-admin123}" \
      python3 scripts/litefin-plugin-setup.py \
      || echo "  rode depois: LITEFIN_PLUGIN=1 python3 scripts/litefin-plugin-setup.py"
  fi

  # translator (opt-in PTBR_SUBS=1): translate a subtitle embutida EN->PT-BR no import.
  # O build baixa ffmpeg estatico + modelo Argos (~100 MB) e roda um smoke test de
  # translation — por isso so e construido quando pedido. A notification que dispara
  # isso no Sonarr e criada pelo sonarr-customize.py (mesma flag).
  postup_translator
elif [ "$STACK" = "headless" ]; then
  # Sem media server nao ha' claim do Plex nem wizard do Jellyfin: o que sobra de pos-up e' o
  # translator (quando PTBR_SUBS=1), que neste flavor e' o mesmo service do resto do stack.
  echo ""
  echo "== headless: sem media server — claim do Plex e wizard do Jellyfin fora deste flavor =="
  postup_translator
fi

echo ""
# --- 12. Verifica o claim do Plex (codigo expira ~4min e o 1o boot precisa de plex.tv) ---
PROGRESS_CUR="12. Verifica o claim do Plex (codigo expira ~4min e o 1o boot precisa de plex.tv)"
#      (flavor jellyfin: sem claim — nada a verify)
if [ "$STACK" = "plex" ] && [ -n "$PLEX_CLAIM" ]; then
  echo "== Verificando claim do Plex =="
  PLEXTOK=""
  PLEX_PREFS="${PLEX_CONFIG_DIR:-config}/Library/Application Support/Plex Media Server/Preferences.xml"
  PLEX_API="http://127.0.0.1:${PLEX_PORT:-32400}"
  CLAIMED=""
  for i in $(seq 1 40); do  # ate ~2min
    CLAIMED="$(curl -fsS --max-time 5 "$PLEX_API/identity" 2>/dev/null \
      | sed -n 's/.*claimed="\([^"]*\)".*/\1/p' | head -1 || true)"
    PLEXTOK="$(sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p' "$PLEX_PREFS" 2>/dev/null | head -1 || true)"
    { [ "$CLAIMED" = "1" ] && [ -n "$PLEXTOK" ]; } && break
    sleep 3
  done

  # claimed=0: o codigo expirou (~4min) ou nao valeu. Interativo: pede outro e
  # recria o plex (ate 3 rodadas de 120s). --yes: so' imprime a retomada.
  TRIES=0
  while [ "$CLAIMED" = "0" ] && [ "$TRIES" -lt 3 ]; do
    TRIES=$((TRIES + 1))
    if [ "$AUTOYES" = "1" ] || { [ ! -t 0 ] && [ -n "${EVENT_HUB_PIPELINE:-}" ]; }; then
      echo "  AVISO: Plex ainda NAO claimado — o codigo expirou (~4min) ou nao valeu."
      echo "  Retome com um codigo novo: PLEX_CLAIM=claim-... ./setup.sh"
      break
    fi
    echo "  AVISO: o PLEX_CLAIM nao valeu (expira em ~4min ou sem acesso a plex.tv)."
    open_url https://plex.tv/claim
    printf '  cole o token claim-... (vazio para pular) [%d/3]: ' "$TRIES"
    NOVO_CLAIM=""
    read -r NOVO_CLAIM || true
    [ -n "$NOVO_CLAIM" ] || break
    PLEX_CLAIM="$NOVO_CLAIM"
    export PLEX_CLAIM
    set_env PLEX_CLAIM "$PLEX_CLAIM"
    docker compose $COMPOSE_F up -d --force-recreate plex >/dev/null 2>&1 || true
    for i in $(seq 1 40); do  # ate ~2min
      CLAIMED="$(curl -fsS --max-time 5 "$PLEX_API/identity" 2>/dev/null \
        | sed -n 's/.*claimed="\([^"]*\)".*/\1/p' | head -1 || true)"
      PLEXTOK="$(sed -n 's/.*PlexOnlineToken="\([^"]*\)".*/\1/p' "$PLEX_PREFS" 2>/dev/null | head -1 || true)"
      { [ "$CLAIMED" = "1" ] && [ -n "$PLEXTOK" ]; } && break
      sleep 3
    done
  done
  if [ "$CLAIMED" = "1" ] && [ -n "$PLEXTOK" ]; then
    echo "  Plex claimado (token presente)."
    echo "  Depois que aparecer em app.plex.tv: sed -i '/^PLEX_CLAIM=/d' .env"
  else
    echo "  AVISO: Plex NAO claimado (sem PlexOnlineToken em Preferences.xml)."
    echo "  Causas comuns: codigo PLEX_CLAIM expirou (~4min de validade) antes do"
    echo "  1o boot, ou sem acesso a plex.tv na network. Fix: gere codigo new em"
    echo "  https://www.plex.tv/claim/ e rode no host:"
    echo "    curl -X PUT 'http://localhost:32400/:/claim?token=CODIGO_NOVO'"
    echo "  (validade ~4min; alternativamente recrie o plex com PLEX_CLAIM new)"
  fi
fi

echo ""
echo "== Pronto =="
echo "  Media:     $MEDIA_DIR   (folders romaji por series, ex: /animes/Bleach)"
echo "  Downloads: $DOWNLOAD_DIR"
# Quem faz o import depende do flavor: sem ANIME=1 e' o Sonarr; com ANIME=1 e' o anideck,
# que publica media.imported no hub. As linhas de refresh seguem essa fonte para nao anunciar um
# gatilho que nao existe neste deploy.
if [ "$ANIME" = "1" ]; then IMPORT_ORIGEM="o anideck"; else IMPORT_ORIGEM="o Sonarr"; fi
if [ "$STACK" = "plex" ]; then
  if [ -n "$PLEX_CLAIM" ]; then
    echo "  Plex: ver status do claim na secao acima"
  else
    echo "  Plex: configure em http://localhost:32400/web (primeiro acesso pede claim)"
  fi
  echo "  Plex: biblioteca 'Animes' criada automaticamente (se o plex estava no ar);"
  echo "        senao: scripts/plex-provision.sh quando o plex subir"
  if [ "${HUB:-0}" = "1" ]; then
    echo "  Plex: refresh automatico quando $IMPORT_ORIGEM importar (command plex-refresh, via hub);"
    echo "        sem PLEX_TOKEN no .env o hub deixa a entrega em temporary_failure"
  fi
  if [ "$ANIME" = "1" ]; then
    echo "  Seerr: estacionado (ANIME=1) — o anideck faz busca/fila; volta com --profile series"
  else
    echo "  Seerr/Seerr: pedidos de media (Discover + busca) — http://localhost:32560"
    echo "                    com Host: seerr.localhost; ja configurado com Plex+Sonarr"
    echo "                    (login com a conta Plex; Watchlist do Plex vira pedido sozinho)"
  fi
elif [ "$STACK" = "headless" ]; then
  # O resumo e' o lugar onde a ausencia TEM de aparecer: quem le' a saida e nao sabe do flavor
  # nao pode procurar um Plex/Jellyfin que nao existe. Reforca tambem o que NAO tem refresh.
  echo "  Media server: NENHUM (STACK=headless) — sem Plex, sem Jellyfin, sem Sonarr, sem Seerr"
  if [ "${HUB:-0}" = "1" ]; then
    echo "  Refresh de biblioteca: nao existe — o importer do anideck escreve direto em /animes;"
    echo "        sem media server nao ha' scan a pedir (os commands jellyfin-refresh/plex-refresh saem do events.json)"
  fi
  echo "  Seerr/Sonarr: fora do flavor headless; voltam com 'docker compose --profile media up -d'"
else
  echo "  Jellyfin: configurado automaticamente — user '${JELLYFIN_USER:-default}' SEM password"
  echo "            (so digita o name); admin p/ configurar: admin / ${JELLYFIN_PASSWORD:-admin123}"
  echo "  Jellyfin: refresh automatico quando $IMPORT_ORIGEM importar (command jellyfin-refresh, via hub);"
  echo "            scan periodico (JELLYFIN_SCAN_MIN) fica como network de seguranca"
  echo "  Jellyfin: playback default audio japones + subtitle pt-BR sempre (override:"
  echo "            JELLYFIN_AUDIO_LANG / JELLYFIN_SUBTITLE_LANG / JELLYFIN_SUBTITLE_MODE)"
  if [ "$ANIME" = "1" ]; then
    echo "  Seerr: estacionado (ANIME=1) — o anideck faz busca/fila; volta com --profile series"
  else
    echo "  Seerr: pedidos de media (Jellyfin atras dele) — http://localhost:32560"
    echo "              com Host: seerr.localhost; ja configurado com Jellyfin+Sonarr"
  fi
  [ "${PTBR_SUBS:-0}" = "1" ] && echo "  translator: translation EN->PT-BR automatica no import (log: docker logs translator)"
  [ "${LITEFIN_PLUGIN:-0}" = "1" ] && echo "  Litefin (TV): plugin companion installed + Discover so de anime"
fi
if [ "$ANIME" = "1" ]; then
  echo "  Anime: tracker (UI + API no mesmo processo) — Host: anime.localhost"
  echo "  UIs: http://localhost:${NGINX_ALT_PORT:-32560} (Host: anime.localhost / transmission.localhost) — ver README"
else
  echo "  UIs: http://localhost:32560 (Host: sonarr.localhost / transmission.localhost) — ver README"
fi
if [ "$DNS" = "1" ]; then
  echo "  DNS: *.$LAN_DOMAIN -> ${DNS_TARGET}:${DNS_PORT} (servico dns)"
  echo "       fora desta maquina: registrar ${DNS_TARGET}:${DNS_PORT} como nameserver no NetBird"
  echo "       com match domain $LAN_DOMAIN; depois http://plex.$LAN_DOMAIN (porta 80 do nginx)"
fi
[ -n "$VPN_CIDR" ] && echo "  Firewall: $VPN_CIDR liberado no ufw em ${NGINX_HTTP_PORT:-80}, ${PLEX_PORT:-32400} e 53"
if [ "${PLAYER:-0}" = "1" ]; then
  echo "  Player: HLS do torrent atras do ingress — Host: player.localhost / player.$LAN_DOMAIN"
  echo "          (nenhuma porta publicada; a legenda ao vivo vem do translator via POST /cues)"
fi
