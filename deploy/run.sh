#!/bin/sh
# Start OpenBin in rootless podman with the data directory bound from the host.
set -eu

cd "$(dirname "$0")/.."

[ -f .env ] || { echo ".env not found — copy .env.example.selfhost to .env first" >&2; exit 1; }

# shellcheck disable=SC1091
HOST_PORT=$(sed -n 's/^HOST_PORT=//p' .env | tail -1)
HOST_PORT=${HOST_PORT:-1453}
IMAGE=${OPENBIN_IMAGE:-openbin:prod}
DATA_DIR=$(sed -n 's/^OPENBIN_DATA=//p' .env | tail -1)
DATA_DIR=${DATA_DIR:-$PWD/data}

mkdir -p "$DATA_DIR"

podman rm -f openbin >/dev/null 2>&1 || true
podman run -d --name openbin --restart unless-stopped \
  --env-file .env \
  -p "${HOST_PORT}:1453" \
  --user 0:0 \
  -v "${DATA_DIR}:/data" \
  -e DATABASE_PATH=/data/openbin.db \
  -e PHOTO_STORAGE_PATH=/data/photos \
  -e BACKUP_PATH=/data/backups \
  "${IMAGE}"

echo "OpenBin started on port ${HOST_PORT}, data in ${DATA_DIR}"
