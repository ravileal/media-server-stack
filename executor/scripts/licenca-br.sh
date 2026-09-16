#!/bin/bash
# ============================================================
# licenca-br.sh — comando do bus-executor (topico midia.adicionada)
#
# Detecta a licenca BR do anime recem-adicionado no Sonarr (via JustWatch —
# ofertas de streaming por pais) e aplica o Quality Profile de fonte correto.
#
# Entrada: WEBHOOK_BUS_EVENTO (JSON) com titulo, series_id (e tvdb_id).
# APIs por env (nunca fixas no codigo):
#   SONARR_URL (ex.: http://sonarr:8989), SONARR_API_KEY,
#   JUSTWATCH_URL (default https://apis.justwatch.com/graphql).
# Saida: stdout/stderr (o hub guarda em tentativas.saida). Sem log em arquivo.
# Sincrono: sem background — a espera da politica de monitoramento roda em
# foreground e o timeout_ms do assinante cobre a espera.
# Exit 0 em sucesso/no-op; != 0 em falha (o hub retenta).
#
# Env opcional:
#   LICENCA_BR_ESPERA=90  segundos de espera antes do MissingEpisodeSearch
#                         (a politica de monitor all/future/none so assenta
#                         ~60-80s pos-add). 0 pula a espera (usado no teste).
# ============================================================

SONARR_URL="${SONARR_URL:?SONARR_URL nao definido}"
API_KEY="${SONARR_API_KEY:?SONARR_API_KEY nao definido}"
JUSTWATCH_URL="${JUSTWATCH_URL:-https://apis.justwatch.com/graphql}"
ESPERA="${LICENCA_BR_ESPERA:-90}"

# Perfis: nome → id (consultados dinamicamente)
# Regra de prioridade: Star+/Disney > Crunchyroll > Amazon > Netflix > Generico
declare -A PROFILE_IDS

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*"; }
err() { echo "$(date '+%Y-%m-%d %H:%M:%S') | $*" >&2; }

# Consulta a API do Sonarr
sonarr_api() {
    curl -s -H "X-Api-Key: $API_KEY" "$SONARR_URL$1"
}

# ---------- evento ----------
EVENTO_JSON="${WEBHOOK_BUS_EVENTO:-}"
if [ -z "$EVENTO_JSON" ]; then
    err "sem WEBHOOK_BUS_EVENTO — nada a fazer"
    exit 2
fi
SERIES_ID=$(printf '%s' "$EVENTO_JSON" | jq -r '.series_id // empty' 2>/dev/null)
SERIES_TITLE=$(printf '%s' "$EVENTO_JSON" | jq -r '.titulo // "?"' 2>/dev/null)

[ -n "$SERIES_ID" ] || { log "sem series_id no evento — nada a fazer"; exit 0; }
log "=== Serie adicionada: $SERIES_TITLE (id=$SERIES_ID) ==="

# Carrega os Quality Profiles
PROFILES=$(sonarr_api "/api/v3/qualityprofile")
for name in "CR padrão" "DSNP" "AMZ" "Genérico"; do
    id=$(echo "$PROFILES" | jq -r --arg n "$name" '.[] | select(.name==$n) | .id')
    [ -n "$id" ] && PROFILE_IDS["$name"]="$id"
done
log "Perfis: CR=${PROFILE_IDS[CR padrão]:-} DSNP=${PROFILE_IDS[DSNP]:-} AMZ=${PROFILE_IDS[AMZ]:-} Genérico=${PROFILE_IDS[Genérico]:-}"

# Consulta o JustWatch (GraphQL) pelas ofertas de streaming NO BRASIL —
# licenca real por pais, muito mais precisa que o heuristico antigo do
# AniList. Com retry 3x: cair na rede acontece; erro da API NAO pode virar
# troca de perfil (mantem o escolhido + avisa).
JW_PAYLOAD=$(jq -nc --arg t "$SERIES_TITLE" '{
  "operationName": "GetSuggestedTitles",
  "variables": {"country": "BR", "first": 1, "filter": {"searchQuery": $t}},
  "query": "query GetSuggestedTitles($country: Country!, $first: Int!, $filter: TitleFilter) { popularTitles(country: $country, filter: $filter, first: $first) { edges { node { offers(country: $country, platform: WEB) { package { clearName } } } } } }"
}')
JW_RESP=""
JW_ERR=""
for attempt in 1 2 3; do
    JW_RESP=$(curl -s -X POST "$JUSTWATCH_URL" \
        -H "Content-Type: application/json" \
        -H "User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        -d "$JW_PAYLOAD")
    JW_ERR=$(echo "$JW_RESP" | jq -r '.errors[0].message // empty' 2>/dev/null)
    [ -z "$JW_ERR" ] && [ -n "$(echo "$JW_RESP" | jq -r '.data.popularTitles // empty' 2>/dev/null)" ] && break
    log "JustWatch tentativa $attempt/3: ${JW_ERR:-resposta invalida}"
    sleep 5
done
JW_EDGES=$(echo "$JW_RESP" | jq -r '.data.popularTitles.edges | length' 2>/dev/null)
if [ -n "$JW_ERR" ] || [ "$JW_EDGES" = "0" ] || [ -z "$JW_EDGES" ]; then
    log "AVISO: JustWatch sem resposta/match — perfil MANTIDO (sem alteracao). Ajuste manual se precisar."
    exit 0
fi

# Ofertas do 1o match (o search do JustWatch ja ordena por relevancia)
OFFERS=$(echo "$JW_RESP" | jq -r '[.data.popularTitles.edges[0].node.offers[].package.clearName] | unique | join("|")' 2>/dev/null)
log "JustWatch BR: $OFFERS"

# Regra de prioridade (a ordem importa: "Crunchyroll Amazon Channel" contem
# "Amazon" — CR tem que vir antes do AMZ; Netflix nao tem perfil dedicado)
PROFILE=""
if echo "$OFFERS" | grep -qi "disney"; then
    PROFILE="DSNP"
elif echo "$OFFERS" | grep -qi "crunchyroll"; then
    PROFILE="CR padrão"
elif echo "$OFFERS" | grep -qiE "prime video|amazon"; then
    PROFILE="AMZ"
elif echo "$OFFERS" | grep -qi "netflix"; then
    PROFILE="Genérico"  # Netflix: sem perfil dedicado, cai no generico
else
    PROFILE="Genérico"  # sem oferta BR de streaming WEB
fi

PROFILE_ID="${PROFILE_IDS[$PROFILE]:-}"
log "Perfil detectado: $PROFILE (id=$PROFILE_ID)"

if [ -z "$PROFILE_ID" ]; then
    err "ERRO: perfil '$PROFILE' nao encontrado no Sonarr"
    exit 1
fi

# ---------- idempotencia ----------
SERIES_JSON=$(sonarr_api "/api/v3/series/$SERIES_ID")
ATUAL=$(echo "$SERIES_JSON" | jq -r '.qualityProfileId // empty' 2>/dev/null)
SEASON_ATUAL=$(echo "$SERIES_JSON" | jq -r '.seasonFolder' 2>/dev/null)
if [ "$ATUAL" = "$PROFILE_ID" ] && [ "$SEASON_ATUAL" = "false" ]; then
    log "ja aplicado: $SERIES_TITLE ja esta no perfil $PROFILE (id=$PROFILE_ID) — nada a fazer"
    exit 0
fi

# Aplica o perfil na serie (+ pastas flat: sem subpasta Season, padrao do stack)
UPDATED=$(echo "$SERIES_JSON" | jq --argjson pid "$PROFILE_ID" '.qualityProfileId = $pid | .seasonFolder = false')
RESULT=$(curl -s -X PUT "$SONARR_URL/api/v3/series/$SERIES_ID" \
    -H "X-Api-Key: $API_KEY" -H "Content-Type: application/json" \
    -d "$UPDATED" | jq -r '.qualityProfileId // "ERRO"')

if [ "$RESULT" != "$PROFILE_ID" ]; then
    err "ERRO: falha ao aplicar perfil em $SERIES_TITLE (resposta=$RESULT)"
    exit 1
fi
log "Perfil aplicado: $SERIES_TITLE → $PROFILE (id=$PROFILE_ID)"

# Busca automatica dos episodios faltantes DEPOIS do perfil: a politica de
# monitor all/future/none so assenta ~60-80s pos-add — buscar antes corria na
# frente e cacava a serie INTEIRA, packs antigos inclusos. MissingEpisodeSearch
# procura SO os episodios MONITORADOS sem arquivo no momento em que roda.
if [ "${ESPERA:-0}" -gt 0 ]; then
    log "aguardando ${ESPERA}s pra politica de monitoramento assentar..."
    sleep "$ESPERA"
fi
curl -s -X POST "$SONARR_URL/api/v3/command" \
    -H "X-Api-Key: $API_KEY" -H "Content-Type: application/json" \
    -d "{\"name\": \"MissingEpisodeSearch\", \"seriesId\": $SERIES_ID}" \
    -o /dev/null
log "Busca de faltantes disparada (series $SERIES_ID)"

exit 0
