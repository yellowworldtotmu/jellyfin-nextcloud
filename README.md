# Jellyfin + Nextcloud on Render (free plan)

Two free Render web services:

| Service | URL |
| --- | --- |
| Jellyfin | https://jellyfin-media.onrender.com |
| Nextcloud | https://nextcloud-yw.onrender.com |

Nextcloud holds the movies. Jellyfin copies them. Jellyfin has no WebDAV
support, so the copy runs inside the Jellyfin container.

## Jellyfin start command

```sh
/bin/sh -c curl -fsSL -o /tmp/nc-sync.sh https://raw.githubusercontent.com/yellowworldtotmu/jellyfin-nextcloud/main/nc-sync.sh && bash /tmp/nc-sync.sh & exec /jellyfin/jellyfin
```

The script `nc-sync.sh` runs in the background:

1. Completes the Jellyfin startup wizard on a fresh server. It completes the
   wizard only when the admin login works.
2. Copies `Movies/` from Nextcloud into `/media/movies` and repeats this every
   5 minutes. Files that did not change are not downloaded again.
3. Asks Jellyfin to scan only when a file changed.
4. Sets the server name to `YWFin` and adds the `Movies` library once.
5. Recreates the extra admins from `JF_USERS`.

## Nextcloud start command

```sh
/bin/sh -c if [ ! -f /var/www/html/config/config.php ]; then echo bootdb-reset-start; php -r '...drop all tables...'; echo bootdb-reset-ok; fi; exec /entrypoint.sh apache2-foreground
```

Why: the Nextcloud image installs itself only into an **empty** database.
On a fresh container the command empties the PostgreSQL database (Neon) and
then lets the entrypoint install Nextcloud again.

## Environment variables

Jellyfin:

- `NC_MOVIES_URL`, `NC_USER`, `NC_PASS` - Nextcloud folder and login
- `JF_ADMIN_USER`, `JF_ADMIN_PASS` - first admin
- `JF_USERS` - extra admins, comma separated `name:password`
- `JELLYFIN_PublishedServerUrl`, `PORT`

Nextcloud:

- `POSTGRES_HOST`, `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`
- `NEXTCLOUD_ADMIN_USER`, `NEXTCLOUD_ADMIN_PASSWORD`

## Free plan limits

A free Render service has no disk. A restart or a long sleep deletes every
file in the container. The scripts above rebuild the two apps after such a
reset, but the Nextcloud files are gone with the old database. A paid Render
instance with a disk keeps the files.
