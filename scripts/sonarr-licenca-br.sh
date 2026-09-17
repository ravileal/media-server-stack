#!/bin/bash
# ============================================================
# sonarr-license-br.sh
# Detecta a licença BR do anime recém-adicionado no Sonarr (via JustWatch —
# ofertas de streaming por país) e applies o Quality Profile de fonte correto.
#
# Acionado pelo Sonarr via Custom Script (event: On Series Add)
# Variáveis fornecidas pelo Sonarr:
#   sonarr_series_id, sonarr_series_title, sonarr_series_path,
#   sonarr_series_tvdbid, sonarr_eventtype
# ============================================================

LOG="/config/license-br.log"
SONARR_URL="http://localhost:8989"
API_KEY=$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' /config/config.xml)

# Profiles: name → id (consultados dinamicamente)
# Regra de prioridade: Star+/Disney > Crunchyroll > Amazon > Netflix > Genérico
declare -A PROFILE_IDS

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') | $1" >> "$LOG"
}

# Consulta a API do Sonarr
sonarr_api() {
    curl -s -H "X-Api-Key: $API_KEY" "$SONARR_URL$1"
}

# Só age no event de adição de série
if [ "$sonarr_eventtype" != "SeriesAdd" ]; then
    log "Ignorado (event=$sonarr_eventtype)"
    exit 0
fi

SERIES_ID="$sonarr_series_id"
SERIES_TITLE="$sonarr_series_title"
log "=== Série adicionada: $SERIES_TITLE (id=$SERIES_ID) ==="

# Carrega os Quality Profiles
PROFILES=$(sonarr_api "/api/v3/qualityprofile")
for name in "CR padrão" "DSNP" "AMZ" "Genérico"; do
    id=$(echo "$PROFILES" | jq -r --arg n "$name" '.[] | select(.name==$n) | .id')
    [ -n "$id" ] && PROFILE_IDS["$name"]="$id"
done
log "Profiles: CR=${PROFILE_IDS[CR padrão]} DSNP=${PROFILE_IDS[DSNP]} AMZ=${PROFILE_IDS[AMZ]} Genérico=${PROFILE_IDS[Genérico]}"

# Consulta o JustWatch (GraphQL) pelas ofertas de streaming NO BRASIL —
# license real por pais, muito mais precisa que o heurístico antigo do
# AniList (que via so os sites dos eps e errava fonte). Com retry 3x:
# cair na network acontece; error da API NAO pode virar troca de profile
# (mantem o escolhido + avisa).
JW_PAYLOAD=$(jq -nc --arg t "$SERIES_TITLE" '{
  "operationName": "GetSuggestedTitles",
  "variables": {"country": "BR", "first": 1, "filter": {"searchQuery": $t}},
  "query": "query GetSuggestedTitles($country: Country!, $first: Int!, $filter: TitleFilter) { popularTitles(country: $country, filter: $filter, first: $first) { edges { node { offers(country: $country, platform: WEB) { package { clearName } } } } } }"
}')
JW_RESP=""
JW_ERR=""
for attempt in 1 2 3; do
    JW_RESP=$(curl -s -X POST "https://apis.justwatch.com/graphql" \
        -H "Content-Type: application/json" \
        -H "User-Agent: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36" \
        -d "$JW_PAYLOAD")
    JW_ERR=$(echo "$JW_RESP" | jq -r '.errors[0].message // empty' 2>/dev/null)
    [ -z "$JW_ERR" ] && [ -n "$(echo "$JW_RESP" | jq -r '.data.popularTitles // empty' 2>/dev/null)" ] && break
    log "JustWatch tentativa $attempt/3: ${JW_ERR:-resposta invalid}"
    sleep 5
done
JW_EDGES=$(echo "$JW_RESP" | jq -r '.data.popularTitles.edges | length' 2>/dev/null)
if [ -n "$JW_ERR" ] || [ "$JW_EDGES" = "0" ] || [ -z "$JW_EDGES" ]; then
    log "AVISO: JustWatch sem resposta/match — profile MANTIDO (sem alteracao). Ajuste manual se precisar."
    exit 0
fi

# Ofertas do 1o match (o search do JustWatch ja ordena por relevancia)
OFFERS=$(echo "$JW_RESP" | jq -r '[.data.popularTitles.edges[0].node.offers[].package.clearName] | unique | join("|")' 2>/dev/null)
log "JustWatch BR: $OFFERS"

# Regra de prioridade (a ordem importa: "Crunchyroll Amazon Channel" contem
# "Amazon" — CR tem que vir antes do AMZ; Netflix nao tem profile dedicado)
PROFILE=""
if echo "$OFFERS" | grep -qi "disney"; then
    PROFILE="DSNP"
elif echo "$OFFERS" | grep -qi "crunchyroll"; then
    PROFILE="CR padrão"
elif echo "$OFFERS" | grep -qiE "prime video|amazon"; then
    PROFILE="AMZ"
elif echo "$OFFERS" | grep -qi "netflix"; then
    PROFILE="Genérico"  # Netflix: sem profile dedicado, cai no genérico
else
    PROFILE="Genérico"  # sem oferta BR de streaming WEB
fi

PROFILE_ID="${PROFILE_IDS[$PROFILE]}"
log "Profile detectado: $PROFILE (id=$PROFILE_ID)"

if [ -z "$PROFILE_ID" ]; then
    log "ERRO: profile '$PROFILE' não found no Sonarr"
    exit 1
fi

# Applies o profile na série (+ folders flat: sem subpasta Season, default do stack)
SERIES_JSON=$(sonarr_api "/api/v3/series/$SERIES_ID")
UPDATED=$(echo "$SERIES_JSON" | jq --argjson pid "$PROFILE_ID" '.qualityProfileId = $pid | .seasonFolder = false')
RESULT=$(curl -s -X PUT "$SONARR_URL/api/v3/series/$SERIES_ID" \
    -H "X-Api-Key: $API_KEY" -H "Content-Type: application/json" \
    -d "$UPDATED" | jq -r '.qualityProfileId // "ERRO"')

if [ "$RESULT" = "$PROFILE_ID" ]; then
    log "✅ Profile aplicado: $SERIES_TITLE → $PROFILE (id=$PROFILE_ID)"
else
    log "❌ Failure ao apply profile: resposta=$RESULT"
fi

# Busca automatica dos episodes faltantes DEPOIS do profile (a politica de
# monitor all/future/none so assenta ~60-80s pos-add — find antes corria na
# frente e caçava a series INTEIRA, packs antigos inclusos; ver d68e6f2).
# MissingEpisodeSearch procura SO os episodes MONITORADOS sem file no
# momento em que roda (~2min): add com future busca so o que sobrou
# monitorado (futuro), add com all busca o backlog inteiro — sem corrida.
(
    sleep 120
    curl -s -X POST "$SONARR_URL/api/v3/command" \
        -H "X-Api-Key: $API_KEY" -H "Content-Type: application/json" \
        -d "{\"name\": \"MissingEpisodeSearch\", \"seriesId\": $SERIES_ID}" \
        -o /dev/null 2>&1
    echo "$(date '+%Y-%m-%d %H:%M:%S') | Busca de faltantes disparada (series $SERIES_ID)" >> "$LOG"
) >/dev/null 2>&1 &
disown 2>/dev/null || true

exit 0
