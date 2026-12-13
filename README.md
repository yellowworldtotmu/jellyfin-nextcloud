# jellyfin-nextcloud

Jellyfin cannot read WebDAV folders. This small bridge copies the Nextcloud
`Movies` folder into Jellyfin's media folder, so a movie uploaded in Nextcloud
shows up in Jellyfin.

## How it runs

`nc-sync.sh` runs inside the Jellyfin container on Render. The Render start
command downloads this script, starts it in the background, then starts
Jellyfin:

```
/bin/sh -c curl -fsSL -o /tmp/nc-sync.sh https://raw.githubusercontent.com/yellowworldtotmu/jellyfin-nextcloud/main/nc-sync.sh && bash /tmp/nc-sync.sh & exec /jellyfin/jellyfin
```

Settings come from environment variables on the Render service:

| Variable | Meaning |
| --- | --- |
| `NC_MOVIES_URL` | WebDAV URL of the Nextcloud folder, with a trailing slash |
| `NC_USER` | Nextcloud user |
| `NC_PASS` | Nextcloud password |
| `SYNC_SECONDS` | Seconds between two copies (default 300) |
| `DEST` | Folder inside the container (default `/media/movies`) |

Jellyfin's Movies library points at `/media/movies`. Jellyfin notices new files
with its real time monitor. The copy runs again every five minutes.

## Limits

- The copy needs free space in the Jellyfin container.
- A Render redeploy of Jellyfin empties `/media/movies`; the next start copies
the movies again from Nextcloud.
- Files deleted in Nextcloud stay in Jellyfin until the next redeploy (the
script only adds and updates).
