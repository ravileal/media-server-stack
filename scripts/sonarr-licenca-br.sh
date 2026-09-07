#!/bin/bash
# ============================================================
# sonarr-licenca-br.sh
# Detecta a licença BR do anime recém-adicionado no Sonarr e
# aplica o Quality Profile de fonte correto automaticamente.
#
# Acionado pelo Sonarr via Custom Script (evento: On Series Add)
# Variáveis fornecidas pelo Sonarr:
#   sonarr_series_id, sonarr_series_title, sonarr_series_path,
#   sonarr_series_tvdbid, sonarr_eventtype
# ============================================================

LOG="/config/licenca-br.log"
SONARR_URL="http://localhost:8989"
API_KEY=$(sed -n 's/.*<ApiKey>\([^<]*\)<\/ApiKey>.*/\1/p' /config/config.xml)

# Perfis: nome → id (consultados dinamicamente)
# Regra de prioridade: Star+/Disney > Crunchyroll > Amazon > Netflix > Genérico
declare -A PROFILE_IDS

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') | $1" >> "$LOG"
}

# Consulta a API do Sonarr
sonarr_api() {
    curl -s -H "X-Api-Key: $API_KEY" "$SONARR_URL$1"
}

# Só age no evento de adição de série
if [ "$sonarr_eventtype" != "SeriesAdd" ]; then
    log "Ignorado (evento=$sonarr_eventtype)"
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
log "Perfis: CR=${PROFILE_IDS[CR padrão]} DSNP=${PROFILE_IDS[DSNP]} AMZ=${PROFILE_IDS[AMZ]} Genérico=${PROFILE_IDS[Genérico]}"

# Consulta o AniList (GraphQL) pelo título — com retry: a API vive em
# instabilidade ("temporarily disabled") e cair na rede acontece; erro da API
# NAO pode virar troca de perfil (mantem o escolhido + avisa).
QUERY='{"query":"query($s:String){Media(search:$s,type:ANIME){title{romaji english} streamingEpisodes{site} externalLinks{site}}}","variables":{"s":"'"$SERIES_TITLE"'"}}'
ANILIST=""
ANILIST_ERR=""
for attempt in 1 2 3; do
    # Referer do Apollo Studio: o AniList bloqueia trafego nao-browser com 403
    # "temporarily disabled" (gate anti-bot) — o referer e a chave minima.
    ANILIST=$(curl -s -X POST "https://graphql.anilist.co/" \
        -H "Content-Type: application/json" \
        -H "Referer: https://studio.apollographql.com/" \
        -d "$QUERY")
    ANILIST_ERR=$(echo "$ANILIST" | jq -r '.errors[0].message // empty' 2>/dev/null)
    [ -z "$ANILIST_ERR" ] && break
    log "AniList tentativa $attempt/3: $ANILIST_ERR"
    sleep 5
done
if [ -n "$ANILIST_ERR" ]; then
    log "AVISO: AniList indisponível — perfil MANTIDO (sem alteracao). Ajuste manual se precisar."
    exit 0
fi

# Extrai os sites (streaming + external links)
SITES=$(echo "$ANILIST" | jq -r '[.data.Media.streamingEpisodes[].site, .data.Media.externalLinks[].site] | unique | join("|")' 2>/dev/null)
log "Sites AniList: $SITES"

# Regra de prioridade BR
PROFILE=""
if echo "$SITES" | grep -q "Star+\|Disney"; then
    PROFILE="DSNP"
elif echo "$SITES" | grep -q "Crunchyroll"; then
    PROFILE="CR padrão"
elif echo "$SITES" | grep -q "Amazon\|Prime Video"; then
    PROFILE="AMZ"
elif echo "$SITES" | grep -q "Netflix"; then
    PROFILE="Genérico"  # Netflix: sem perfil dedicado, cai no genérico
else
    PROFILE="Genérico"
fi

PROFILE_ID="${PROFILE_IDS[$PROFILE]}"
log "Perfil detectado: $PROFILE (id=$PROFILE_ID)"

if [ -z "$PROFILE_ID" ]; then
    log "ERRO: perfil '$PROFILE' não encontrado no Sonarr"
    exit 1
fi

# Aplica o perfil na série (+ pastas flat: sem subpasta Season, padrao do stack)
SERIES_JSON=$(sonarr_api "/api/v3/series/$SERIES_ID")
UPDATED=$(echo "$SERIES_JSON" | jq --argjson pid "$PROFILE_ID" '.qualityProfileId = $pid | .seasonFolder = false')
RESULT=$(curl -s -X PUT "$SONARR_URL/api/v3/series/$SERIES_ID" \
    -H "X-Api-Key: $API_KEY" -H "Content-Type: application/json" \
    -d "$UPDATED" | jq -r '.qualityProfileId // "ERRO"')

if [ "$RESULT" = "$PROFILE_ID" ]; then
    log "✅ Perfil aplicado: $SERIES_TITLE → $PROFILE (id=$PROFILE_ID)"
else
    log "❌ Falha ao aplicar perfil: resposta=$RESULT"
fi

# Busca automatica dos episodios faltantes DEPOIS do perfil (a politica de
# monitor all/future/none so assenta ~60-80s pos-add — buscar antes corria na
# frente e caçava a serie INTEIRA, packs antigos inclusos; ver d68e6f2).
# MissingEpisodeSearch procura SO os episodios MONITORADOS sem arquivo no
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
