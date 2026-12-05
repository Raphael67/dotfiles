#!/usr/bin/bash
# Nightly restic snapshot of the home-automation data, run by homeserver-backup.service
# (installed to /usr/local/bin/homeserver-backup). Settings come from /srv/homeserver/.env.
set -euo pipefail

DATA_DIR="${DATA_DIR:-/srv/homeserver}"

if [[ -z "${RESTIC_REPOSITORY:-}" || -z "${RESTIC_PASSWORD:-}" ]]; then
    echo "RESTIC_REPOSITORY or RESTIC_PASSWORD not set in $DATA_DIR/.env: backup skipped"
    exit 0
fi
export RESTIC_REPOSITORY RESTIC_PASSWORD

if ! restic cat config >/dev/null 2>&1; then
    echo "Initialising restic repository $RESTIC_REPOSITORY"
    restic init
fi

# Taken live: Home Assistant's SQLite history database may be caught mid-write;
# configuration and the Zigbee2MQTT network data are plain files and restore cleanly.
restic backup "$DATA_DIR" --tag homeserver --exclude-caches
restic forget --prune --tag homeserver --keep-daily 7 --keep-weekly 4 --keep-monthly 6
