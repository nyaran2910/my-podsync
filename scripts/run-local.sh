#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ ! -f "${ROOT_DIR}/.env" ]]; then
  echo "Create ${ROOT_DIR}/.env from .env.example first." >&2
  exit 1
fi

docker build -t podsync-youtube-local "$ROOT_DIR"
docker run --rm --env-file "${ROOT_DIR}/.env" podsync-youtube-local
