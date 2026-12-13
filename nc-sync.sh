#!/bin/bash
# Copies the Nextcloud "Movies" folder into Jellyfin's media folder.
# Jellyfin has no WebDAV support, so this script runs inside the Jellyfin
# container: it mirrors the folder, then repeats the mirror every 5 minutes.
#
# It also repairs a fresh Jellyfin after a restart (free Render services lose
# their files): it completes the startup wizard, signs in, and adds the Movies
# library when the library is missing.
#
# Environment:
#   NC_MOVIES_URL  WebDAV URL of the Nextcloud folder (ends with /)
#   NC_USER        Nextcloud user
#   NC_PASS        Nextcloud password
#   JF_ADMIN_USER  Jellyfin admin name (default yellowworld)
#   JF_ADMIN_PASS  Jellyfin admin password
#   DEST           target folder inside the container (default /media/movies)
#   SYNC_SECONDS   time between two mirrors (default 300)
set -u

BASE="${NC_MOVIES_URL:-https://nextcloud-yw.onrender.com/remote.php/dav/files/yellowworld/Movies/}"
USER="${NC_USER:-yellowworld}"
PASS="${NC_PASS:-}"
DEST="${DEST:-/media/movies}"
SLEEP_FOR="${SYNC_SECONDS:-300}"
JF_URL="${JF_URL:-http://127.0.0.1:8096}"
JF_ADMIN_USER="${JF_ADMIN_USER:-yellowworld}"
JF_ADMIN_PASS="${JF_ADMIN_PASS:-}"
LOG=/tmp/nc-sync.log
CLIENT='MediaBrowser Client="freebuff-boot", Device="boot", DeviceId="boot-01", Version="1.0.0"'

# WebDAV answers with paths, not full URLs, so split the base URL once.
ORIGIN=$(printf '%s' "$BASE" | sed -n 's#^\(https\?://[^/]*\).*#\1#p')
BASE_PATH=$(printf '%s' "$BASE" | sed -n 's#^https\?://[^/]*\(.*\)#\1#p')
[ -z "$BASE_PATH" ] && BASE_PATH=/

log() { echo "$(date -u '+%H:%M:%S') $*" | tee -a "$LOG"; }

# Decode %XX escapes from a WebDAV href into a normal file name.
urldecode() { printf '%b' "${1//%/\\x}"; }

jf_token() {
  curl -sS -m 20 -X POST "$JF_URL/Users/AuthenticateByName" \
    -H 'Content-Type: application/json' -H "Authorization: $CLIENT" \
    -d "{\"Username\":\"$JF_ADMIN_USER\",\"Pw\":\"$JF_ADMIN_PASS\"}" 2>/dev/null |
    sed -n 's/.*"AccessToken":"\([^"]*\)".*/\1/p'
}

# Waits for Jellyfin, finishes a fresh setup, and adds the Movies library.
ensure_jellyfin() {
  local info token auth folders
  for i in $(seq 1 60); do
    info=$(curl -sS -m 10 "$JF_URL/System/Info/Public" 2>/dev/null) || { sleep 5; continue; }
    case "$info" in
      *'"StartupWizardCompleted":true'*) break ;;
      *'"StartupWizardCompleted":false'*)
        log "jellyfin: fresh server, running the startup wizard"
        curl -sS -m 15 -X POST "$JF_URL/Startup/Configuration" -H 'Content-Type: application/json' \
          -d '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}' -o /dev/null
        curl -sS -m 15 "$JF_URL/Startup/User" -o /dev/null            # creates the first user object
        curl -sS -m 15 -X POST "$JF_URL/Startup/User" -H 'Content-Type: application/json' \
          -d "{\"Name\":\"$JF_ADMIN_USER\",\"Password\":\"$JF_ADMIN_PASS\"}" -o /dev/null
        curl -sS -m 15 -X POST "$JF_URL/Startup/Complete" -o /dev/null
        break
        ;;
    esac
    sleep 5
  done

  token=$(jf_token)
  if [ -z "$token" ]; then
    log "jellyfin: sign-in failed, will retry on the next pass"
    return 1
  fi
  auth="Authorization: MediaBrowser Token=\"$token\""
  curl -sS -m 20 "$JF_URL/System/Configuration" -H "$auth" -o /tmp/jf-config.json 2>/dev/null
  if [ -s /tmp/jf-config.json ]; then
    sed -i 's/"ServerName":"[^"]*"/"ServerName":"YWFin"/' /tmp/jf-config.json
    curl -sS -m 20 -X POST "$JF_URL/System/Configuration" -H "$auth" \
      -H 'Content-Type: application/json' --data-binary @/tmp/jf-config.json -o /dev/null
  fi
  folders=$(curl -sS -m 20 "$JF_URL/Library/VirtualFolders" -H "$auth" 2>/dev/null)
  case "$folders" in
    *'"Name":"Movies"'*) ;;
    *)
      log "jellyfin: adding the Movies library"
      curl -sS -m 60 -X POST "$JF_URL/Library/VirtualFolders?name=Movies&collectionType=movies&paths=$DEST&refreshLibrary=true" \
        -H "$auth" -H 'Content-Type: application/json' -d '{}' -o /dev/null
      ;;
  esac
  return 0
}

# One full mirror pass. Files that did not change are not downloaded again.
sync_once() {
  local queue=("$BASE_PATH") path xml resp href rel out copied=0 failed=0
  mkdir -p "$DEST"
  while [ ${#queue[@]} -gt 0 ]; do
    path="${queue[0]}"
    queue=("${queue[@]:1}")
    xml=$(curl -sS -m 120 -u "$USER:$PASS" -X PROPFIND -H 'Depth: 1' "$ORIGIN$path" 2>/dev/null)
    if [ -z "$xml" ]; then
      log "list failed: $path"
      failed=$((failed + 1))
      continue
    fi
    while IFS= read -r resp; do
      [ -z "$resp" ] && continue
      href=$(printf '%s' "$resp" | sed -n 's#.*<d:href>\([^<]*\)</d:href>.*#\1#p')
      [ -z "$href" ] && continue
      rel="${href#"$BASE_PATH"}"
      [ -z "$rel" ] && continue
      case "$href" in */) rel="${rel%/}" ;; esac
      out="$DEST/$(urldecode "$rel")"
      if printf '%s' "$resp" | grep -q '<d:collection/>'; then
        mkdir -p "$out"
        queue+=("$href")
      else
        mkdir -p "$(dirname "$out")"
        if curl -sS -m 1800 -u "$USER:$PASS" -z "$out" -o "$out" "$ORIGIN$href" 2>>"$LOG"; then
          copied=$((copied + 1))
        else
          log "download failed: $rel"
          failed=$((failed + 1))
        fi
      fi
    done < <(printf '%s' "$xml" | sed 's#</d:response>#\n#g')
  done
  log "mirror done: $copied files checked, $failed errors, $(du -sh "$DEST" 2>/dev/null | cut -f1) in $DEST"
  return "$copied"
}

log "sync start: $BASE -> $DEST"
ensure_jellyfin
while true; do
  sync_once
  if [ $? -gt 0 ]; then
    token=$(jf_token)
    if [ -n "$token" ]; then
      curl -sS -m 30 -X POST "$JF_URL/Library/Refresh" -H "Authorization: MediaBrowser Token=\"$token\"" -o /dev/null \
        && log "library scan requested"
    fi
  fi
  ensure_jellyfin >/dev/null 2>&1
  sleep "$SLEEP_FOR"
done
