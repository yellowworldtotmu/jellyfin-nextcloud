#!/bin/bash
# Copies the Nextcloud "Movies" folder into Jellyfin's media folder.
# Jellyfin has no WebDAV support, so this script runs inside the Jellyfin
# container: it mirrors the folder, then repeats the mirror every 5 minutes.
#
# Environment:
#   NC_MOVIES_URL  WebDAV URL of the Nextcloud folder (ends with /)
#   NC_USER        Nextcloud user
#   NC_PASS        Nextcloud password
#   DEST           target folder inside the container (default /media/movies)
#   SYNC_SECONDS   time between two mirrors (default 300)
#   JF_KEY         optional Jellyfin API key; triggers a library scan after a copy
set -u

BASE="${NC_MOVIES_URL:-https://nextcloud-yw.onrender.com/remote.php/dav/files/yellowworld/Movies/}"
USER="${NC_USER:-yellowworld}"
PASS="${NC_PASS:-}"
DEST="${DEST:-/media/movies}"
SLEEP_FOR="${SYNC_SECONDS:-300}"
JF_URL="${JF_URL:-http://127.0.0.1:8096}"
LOG=/tmp/nc-sync.log

# WebDAV answers with paths, not full URLs, so split the base URL once.
ORIGIN=$(printf '%s' "$BASE" | sed -n 's#^\(https\?://[^/]*\).*#\1#p')
BASE_PATH=$(printf '%s' "$BASE" | sed -n 's#^https\?://[^/]*\(.*\)#\1#p')
[ -z "$BASE_PATH" ] && BASE_PATH=/

log() { echo "$(date -u '+%H:%M:%S') $*" | tee -a "$LOG"; }

# Decode %XX escapes from a WebDAV href into a normal file name.
urldecode() { printf '%b' "${1//%/\\x}"; }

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
  if [ -n "${JF_KEY:-}" ]; then
    curl -sS -m 30 -X POST "$JF_URL/Library/Refresh" -H "Authorization: MediaBrowser Token=\"$JF_KEY\"" -o /dev/null \
      && log "library scan requested"
  fi
}

log "sync start: $BASE -> $DEST"
while true; do
  sync_once
  sleep "$SLEEP_FOR"
done
