#!/bin/bash
# Vérifie les épisodes manquants via Sonarr, tente de les télécharger depuis
# Hydracker (avec débridage), puis notifie via Discord si ZT a du nouveau.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Chargement .env 
ENV_FILE="$SCRIPT_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
  echo "Erreur : fichier .env introuvable ($ENV_FILE)"
  exit 1
fi
# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

# Valeurs par défaut 
CACHE_FILE="${CACHE_FILE:-$SCRIPT_DIR/episode-tracker.json}"
LOG_FILE="${LOG_FILE:-$SCRIPT_DIR/episode-tracker.log}"
WATCHLIST_FILE="${WATCHLIST_FILE:-$SCRIPT_DIR/watchlist.json}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-/mnt/media/downloads/complete}"
SONARR_API="${SONARR_API:-http://localhost:8989/api/v3}"
ZT_DOMAIN="${ZT_DOMAIN:-zone-telechargement.win}"

UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
HY_UA="homelab-sonarr/1.0"
LOCK_FILE="/tmp/episode-tracker.lock"

# Vérification des variables obligatoires 
for var in DISCORD_WEBHOOK HYDRACKER_TOKEN SONARR_KEY WATCHLIST_FILE; do
  if [ -z "${!var}" ]; then
    echo "Erreur : variable $var non définie dans .env"
    exit 1
  fi
done

if [ ! -f "$WATCHLIST_FILE" ]; then
  echo "Erreur : watchlist introuvable ($WATCHLIST_FILE)"
  exit 1
fi

# Fonctions utilitaires

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"; }

discord_notify() {
  curl -s -X POST "$DISCORD_WEBHOOK" \
    -H "Content-Type: application/json" \
    -d "{\"content\": \"$1\"}"
}

hy_curl() {
  sleep 1
  curl -s "$1" \
    -H "Authorization: Bearer $HYDRACKER_TOKEN" \
    -H "User-Agent: $HY_UA" \
    -H "Accept: application/json"
}

#  Téléchargement depuis Hydracker 
# Retourne : 0 = téléchargé ou déjà fait / 1 = pas de lien dispo / 2 = échec
try_download() {
  local hy_id=$1 name=$2 saison=$3 episode=$4 cache_key=$5 slug=$6

  # Déjà téléchargé ?
  local already_dl
  already_dl=$(jq -r --arg k "$cache_key" '(.downloaded // {})[$k] // empty' "$CACHE_FILE")
  if [ -n "$already_dl" ]; then
    log "$name: S${saison}E${episode} — déjà téléchargé, skip"
    return 0
  fi

  # Liens disponibles sur Hydracker
  local liens_response lien_id
  liens_response=$(hy_curl "https://hydracker.com/api/v1/titles/$hy_id/content/liens?saison=$saison&episode=$episode")
  lien_id=$(echo "$liens_response" | jq '[.liens[] | select(.host.alldebrid_supported == true and .host.alldebrid_status == "up")] | sort_by(.host.priority_backup) | last | .id // empty')

  if [ -z "$lien_id" ] || [ "$lien_id" = "null" ]; then
    log "$name: S${saison}E${episode} — aucun lien débridable sur Hydracker"
    return 1
  fi

  # Débridage
  local debrid_response directDL download_url filename
  debrid_response=$(hy_curl "https://hydracker.com/api/v1/content/liens/$lien_id")
  directDL=$(echo "$debrid_response" | jq -r '.directDL // empty')
  download_url=""
  filename=""

  if [ -n "$directDL" ] && [ "$directDL" != "null" ]; then
    download_url="$directDL"
    log "$name: S${saison}E${episode} — URL directe obtenue"
  else
    local client_apikey client_url encoded_url alldebrid_response
    client_apikey=$(echo "$debrid_response" | jq -r '.client_resolve.apikey // empty')
    client_url=$(echo "$debrid_response" | jq -r '.client_resolve.url // empty')
    if [ -n "$client_apikey" ] && [ -n "$client_url" ]; then
      encoded_url=$(python3 -c "import urllib.parse, sys; print(urllib.parse.quote(sys.argv[1], safe=''))" "$client_url")
      alldebrid_response=$(curl -s "https://api.alldebrid.com/v4/link/unlock?agent=homelab-sonarr&apikey=$client_apikey&link=$encoded_url")
      download_url=$(echo "$alldebrid_response" | jq -r '.data.link // empty')
      filename=$(echo "$alldebrid_response" | jq -r '.data.filename // empty')
      log "$name: S${saison}E${episode} — débridage Alldebrid"
    fi
  fi

  if [ -z "$download_url" ] || [ "$download_url" = "null" ]; then
    log "$name: S${saison}E${episode} — débridage échoué"
    discord_notify "🎬 **$name** — S${saison}E${episode} dispo sur Hydracker (débrid indispo).\nhttps://hydracker.com/titles/$hy_id/$slug"
    return 2
  fi

  # Téléchargement
  log "$name: S${saison}E${episode} — téléchargement en cours..."
  if [ -n "$filename" ] && [ "$filename" != "null" ]; then
    wget -q -O "$DOWNLOAD_DIR/$filename" "$download_url"
  else
    wget -q -P "$DOWNLOAD_DIR" "$download_url"
  fi

  if [ $? -eq 0 ]; then
    local tmp
    tmp=$(mktemp)
    jq --arg k "$cache_key" '.downloaded[$k] = true' "$CACHE_FILE" > "$tmp" && mv "$tmp" "$CACHE_FILE"
    log "$name: S${saison}E${episode} — téléchargement terminé ✅"
    discord_notify "✅ **$name** — S${saison}E${episode} téléchargé et disponible dans Jellyfin !"
    return 0
  else
    log "$name: S${saison}E${episode} — échec wget"
    discord_notify "⚠️ **$name** — S${saison}E${episode} dispo sur Hydracker mais échec du téléchargement.\nhttps://hydracker.com/titles/$hy_id/$slug"
    return 2
  fi
}

#  Initialisation

if [ -f "$LOCK_FILE" ]; then
  log "Script déjà en cours (lock présent), skip"
  exit 0
fi
touch "$LOCK_FILE"
trap "rm -f $LOCK_FILE" EXIT

[ ! -f "$CACHE_FILE" ] && echo '{"hydracker":{},"zt":{},"downloaded":{}}' > "$CACHE_FILE"

if ! jq -e '.downloaded' "$CACHE_FILE" > /dev/null 2>&1; then
  tmp=$(mktemp)
  jq '. + {"downloaded": {}}' "$CACHE_FILE" > "$tmp" && mv "$tmp" "$CACHE_FILE"
fi

# Boucle principale

log "=== Début du check ==="

series_count=$(jq 'length' "$WATCHLIST_FILE")

for i in $(seq 0 $((series_count - 1))); do
  entry=$(jq ".[$i]" "$WATCHLIST_FILE")
  name=$(echo "$entry"     | jq -r '.name')
  hy_id=$(echo "$entry"    | jq -r '.hydracker_id')
  sonarr_id=$(echo "$entry"| jq -r '.sonarr_id // empty')
  zt_url=$(echo "$entry"   | jq -r '.zt_url // empty')

  hy_found=false
  need_zt=false

  # Slug pour les URLs Discord
  response=$(hy_curl "https://hydracker.com/api/v1/titles/$hy_id")
  slug=$(echo "$response" | jq -r '.title.name' | tr '[:upper:]' '[:lower:]' | tr ' ' '-' | tr -cd '[:alnum:]-')

  # Série avec Sonarr
  if [ -n "$sonarr_id" ]; then
    wanted_json=$(curl -s "$SONARR_API/wanted/missing?apikey=$SONARR_KEY&pageSize=20" | \
      jq --argjson sid "$sonarr_id" \
      '[.records[] | select(.seriesId == $sid) | {saison: .seasonNumber, episode: .episodeNumber}]')
    count=$(echo "$wanted_json" | jq 'length')
    if [ "$count" -eq 0 ]; then
      log "$name: aucun épisode manquant dans Sonarr"
    else
      log "$name: $count épisode(s) manquant(s), vérification Hydracker..."
      need_zt=true
      while read -r saison episode; do
        cache_key="${hy_id}_${saison}_${episode}"
        try_download "$hy_id" "$name" "$saison" "$episode" "$cache_key" "$slug"
        rc=$?
        [ "$rc" -ne 1 ] && hy_found=true
      done < <(echo "$wanted_json" | jq -r '.[] | "\(.saison) \(.episode)"')
    fi
  # Série sans Sonarr (logique last_link)
  else
    last_link=$(echo "$response" | jq '.title.last_link.link // .title.last_link')
    episode_id=$(echo "$last_link" | jq -r '.episode_id // empty')
    saison=$(echo "$last_link" | jq -r '.saison')
    episode=$(echo "$last_link" | jq -r '.episodes[0] // .episode')

    if [ -z "$episode_id" ]; then
      log "$name: pas d'episode_id, skip"
      continue
    fi

    seen=$(jq -r --arg eid "$episode_id" '.hydracker[$eid] // empty' "$CACHE_FILE")
    if [ -z "$seen" ]; then
      tmp=$(mktemp)
      jq --arg eid "$episode_id" '.hydracker[$eid] = true' "$CACHE_FILE" > "$tmp" && mv "$tmp" "$CACHE_FILE"
      log "$name: S${saison}E${episode} — nouveau sur Hydracker, notif"
      discord_notify "🎬 **$name** — S${saison}E${episode} dispo sur Hydracker !\nhttps://hydracker.com/titles/$hy_id/$slug"
      hy_found=true
    else
      log "$name: S${saison}E${episode} — déjà vu sur Hydracker, skip"
      need_zt=true
    fi
  fi
  #  ZT fallback 
  if [ "$need_zt" = true ] && [ "$hy_found" = false ] && [ -n "$zt_url" ]; then
    zt_datetime=$(curl -s -A "$UA" "https://www.$ZT_DOMAIN/$zt_url" \
      | grep -o 'datetime="[0-9-]* [0-9:]*"' | head -1 | cut -d'"' -f2)

    if [ -n "$zt_datetime" ]; then
      zt_cache=$(jq -r --arg id "$hy_id" '.zt[$id] // empty' "$CACHE_FILE")
      tmp=$(mktemp)
      jq --arg id "$hy_id" --arg dt "$zt_datetime" '.zt[$id] = $dt' "$CACHE_FILE" > "$tmp" && mv "$tmp" "$CACHE_FILE"
      if [ -z "$zt_cache" ]; then
        log "$name: première lecture ZT ($zt_datetime), cache initialisé sans notif"
      elif [ "$zt_datetime" != "$zt_cache" ]; then
        log "$name: nouveau sur ZT ($zt_datetime), notif"
        discord_notify "🎬 **$name** — Nouvelle mise à jour sur Zone-Téléchargement !\nhttps://www.$ZT_DOMAIN/$zt_url"
      else
        log "$name: pas de changement sur ZT"
      fi
    else
      log "$name: impossible de lire la date ZT"
    fi
  fi
done
log "=== Fin du check ==="
