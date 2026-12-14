#!/bin/bash
# Copies the Nextcloud "Movies" folder into Jellyfin's media folder.
# Jellyfin has no WebDAV support, so this script runs inside the Jellyfin
# container: it mirrors the folder, then repeats the mirror every 5 minutes.
#
# It also repairs a fresh Jellyfin after a restart (free Render services lose
# their files): it completes the startup wizard, signs in, adds the Movies
# library, and recreates the extra admins.
#
# Environment:
#   NC_MOVIES_URL  WebDAV URL of the Nextcloud folder (ends with /)
#   NC_USER        Nextcloud user
#   NC_PASS        Nextcloud password
#   JF_ADMIN_USER  Jellyfin admin name (default yellowworld)
#   JF_ADMIN_PASS  Jellyfin admin password
#   JF_USERS       extra admins, comma separated name:password pairs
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

# Runs the startup wizard on a fresh server. The wizard is completed only when
# the admin account can sign in, so a half-made server does not lock us out.
wait_for_jellyfin() {
  local info code i
  while true; do
    info=$(curl -sS -m 10 "$JF_URL/System/Info/Public" 2>/dev/null) || { sleep 5; continue; }
    case "$info" in
      *'"StartupWizardCompleted":true'*) return 0 ;;
      *'"StartupWizardCompleted":false'*)
        log "jellyfin: fresh server, running the startup wizard"
        code=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -X POST "$JF_URL/Startup/Configuration" \
          -H 'Content-Type: application/json' \
          -d '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}')
        log "jellyfin: startup configuration -> $code"
        curl -sS -m 15 "$JF_URL/Startup/User" -o /dev/null   # creates the first user object
        i=0
        while [ $i -lt 8 ]; do
          code=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -X POST "$JF_URL/Startup/User" \
            -H 'Content-Type: application/json' \
            -d "{\"Name\":\"$JF_ADMIN_USER\",\"Password\":\"$JF_ADMIN_PASS\"}")
          log "jellyfin: create admin -> $code"
          [ -n "$(jf_token)" ] && break
          i=$((i + 1))
          sleep 5
        done
        if [ -n "$(jf_token)" ]; then
          curl -sS -m 15 -X POST "$JF_URL/Startup/Complete" -o /dev/null && log "jellyfin: wizard complete"
        else
          log "jellyfin: admin sign-in failed, wizard left open"
        fi
        return 0
        ;;
    esac
    sleep 5
  done
}

# Names the server and adds the Movies library. Runs on every pass, because a
# Jellyfin restart can drop the library while the server keeps its name.
prepare_library() {
  local token auth folders code
  token=$(jf_token)
  if [ -z "$token" ]; then
    log "jellyfin: sign-in failed, will retry"
    return 1
  fi
  auth="Authorization: MediaBrowser Token=\"$token\""

  curl -sS -m 20 "$JF_URL/System/Configuration" -H "$auth" -o /tmp/jf-config.json 2>/dev/null
  if [ -s /tmp/jf-config.json ] && ! grep -q '"ServerName":"YWFin"' /tmp/jf-config.json; then
    sed -i 's/"ServerName":"[^"]*"/"ServerName":"YWFin"/' /tmp/jf-config.json
    curl -sS -m 20 -X POST "$JF_URL/System/Configuration" -H "$auth" \
      -H 'Content-Type: application/json' --data-binary @/tmp/jf-config.json -o /dev/null
    log "jellyfin: server name set"
  fi

  folders=$(curl -sS -m 20 "$JF_URL/Library/VirtualFolders" -H "$auth" 2>/dev/null)
  case "$folders" in
    *'"Name":"Movies"'*) ;;
    *)
      log "jellyfin: adding the Movies library"
      code=$(curl -sS -m 60 -o /dev/null -w '%{http_code}' -X POST "$JF_URL/Library/VirtualFolders?name=Movies&collectionType=movies&paths=$DEST&refreshLibrary=true" \
        -H "$auth" -H 'Content-Type: application/json' -d '{}')
      folders=$(curl -sS -m 20 "$JF_URL/Library/VirtualFolders" -H "$auth" 2>/dev/null)
      case "$folders" in
        *'"Name":"Movies"'*) log "jellyfin: Movies library ready" ;;
        *) log "jellyfin: Movies library failed (HTTP $code), will retry" ;;
      esac
      ;;
  esac
  return 0
}

# Recreates the extra admins after a restart. JF_USERS is a comma-separated
# list of name:password pairs. Users that already exist keep their password and
# get admin rights back. An account that is already an admin is not touched.
#
# The policy body must carry both provider ids. Without them Jellyfin answers
# 400 and the account stays a normal user, so the reply code is checked.
ADMIN_POLICY='{"AuthenticationProviderId":"Jellyfin.Server.Implementations.Users.DefaultAuthenticationProvider","PasswordResetProviderId":"Jellyfin.Server.Implementations.Users.DefaultPasswordResetProvider","IsAdministrator":true,"IsDisabled":false,"IsHidden":false,"EnableAllFolders":true,"EnabledFolders":[],"EnableRemoteAccess":true,"EnableContentDeletion":true,"EnableContentDownloading":true,"EnableLiveTvAccess":true,"EnableLiveTvManagement":true,"EnableMediaPlayback":true,"EnableAudioPlaybackTranscoding":true,"EnableVideoPlaybackTranscoding":true,"EnablePlaybackRemuxing":true,"EnableSyncTranscoding":true,"EnableMediaConversion":true,"EnableAllDevices":true,"EnableAllChannels":true}'

USERS_BAD=1
ensure_users() {
  local token auth users_json pair name pass id code state missing=0
  [ -z "${JF_USERS:-}" ] && return 0
  token=$(jf_token)
  [ -z "$token" ] && return 1
  auth="Authorization: MediaBrowser Token=\"$token\""
  users_json=$(curl -sS -m 20 "$JF_URL/Users" -H "$auth" 2>/dev/null)
  for pair in $(printf '%s' "$JF_USERS" | tr ',' ' '); do
    name="${pair%%:*}"
    pass="${pair#*:}"
    # Each user object is one line after tr, and holds both Name and Id.
    id=$(printf '%s' "$users_json" | tr '{' '\n' | grep -F "\"Name\":\"$name\"" |
      sed -n 's/.*"Id":"\([^"]*\)".*/\1/p' | head -n 1)
    if [ -z "$id" ]; then
      id=$(curl -sS -m 20 -X POST "$JF_URL/Users/New" -H "$auth" -H 'Content-Type: application/json' \
        -d "{\"Name\":\"$name\",\"Password\":\"$pass\"}" 2>/dev/null |
        sed -n 's/.*"Id":"\([^"]*\)".*/\1/p')
      if [ -z "$id" ]; then
        log "jellyfin: could not create user $name"
        missing=1
        continue
      fi
      log "jellyfin: user $name created"
    else
      # Leave a healthy account alone, including its other permissions.
      state=$(curl -sS -m 20 "$JF_URL/Users/$id" -H "$auth" 2>/dev/null)
      if printf '%s' "$state" | grep -q '"IsAdministrator":true'; then
        continue
      fi
    fi
    code=$(curl -sS -m 20 -o /dev/null -w '%{http_code}' -X POST "$JF_URL/Users/$id/Policy" \
      -H "$auth" -H 'Content-Type: application/json' -d "$ADMIN_POLICY")
    # Read the account back, so a failed call is not reported as success.
    state=$(curl -sS -m 20 "$JF_URL/Users/$id" -H "$auth" 2>/dev/null)
    if ! printf '%s' "$state" | grep -q '"IsAdministrator":true'; then
      log "jellyfin: admin rights for $name failed (HTTP $code), will retry"
      missing=1
    else
      log "jellyfin: user $name is admin"
    fi
  done
  # One line when the accounts get healthy, then silent while they stay so.
  if [ "$missing" -eq 0 ] && [ "$USERS_BAD" -eq 1 ]; then
    log "jellyfin: extra admins ok"
    USERS_BAD=0
  elif [ "$missing" -ne 0 ]; then
    USERS_BAD=1
  fi
  return "$missing"
}

# One full mirror pass. Files that did not change are not downloaded again.
# Sets SYNC_CHANGED to the number of changed files, so a full 256 does not wrap
# to a fake success.
SYNC_CHANGED=0
sync_once() {
  local queue=("$BASE_PATH") path xml resp href rel out changed=0 failed=0 code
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
        # 200 means a new or newer file, 304 means it is already up to date.
        code=$(curl -sS -m 1800 -u "$USER:$PASS" -z "$out" -o "$out" -w '%{http_code}' "$ORIGIN$href" 2>>"$LOG")
        case "$code" in
          200|201|204) changed=$((changed + 1)) ;;
          000|"") log "download failed: $rel"; failed=$((failed + 1)) ;;
        esac
      fi
    done < <(printf '%s' "$xml" | sed 's#</d:response>#\n#g')
  done
  log "mirror done: $changed changed, $failed errors, $(du -sh "$DEST" 2>/dev/null | cut -f1) in $DEST"
  SYNC_CHANGED=$changed
  return 0
}

log "sync start: $BASE -> $DEST"
# Jellyfin rejects a library path that does not exist yet.
mkdir -p "$DEST"
while true; do
  # Repair the server first. A slow or failed media mirror must not stop the
  # library and the admins from coming back after a Jellyfin restart.
  wait_for_jellyfin
  prepare_library
  ensure_users
  sync_once
  if [ "$SYNC_CHANGED" -gt 0 ]; then
    token=$(jf_token)
    if [ -n "$token" ]; then
      curl -sS -m 30 -X POST "$JF_URL/Library/Refresh" \
        -H "Authorization: MediaBrowser Token=\"$token\"" -o /dev/null && log "library scan requested"
    fi
  fi
  sleep "$SLEEP_FOR"
done
