#!/usr/bin/env bash
set -euo pipefail

PVE_HOST="${1:-${PVE_HOST:-192.168.1.253}}"
mkdir -p ./secrets ./data
chmod 777 ./data 2>/dev/null || true

if [ ! -f .env ]; then
  if [ -f .env.example ]; then
    cp .env.example .env
  else
    : > .env
  fi
fi

if [ ! -f ./secrets/id_ed25519 ]; then
  ssh-keygen -t ed25519 -N "" -f ./secrets/id_ed25519 -C "usbip-panel"
fi

: > ./secrets/known_hosts
chmod 600 ./secrets/id_ed25519
chmod 644 ./secrets/id_ed25519.pub

SCAN="$(ssh-keyscan -T 5 -t ed25519 "$PVE_HOST" 2>/dev/null || true)"
KEYLINE="$(printf '%s\n' "$SCAN" | grep -v '^#' | grep . | head -n 1 || true)"
if [ -n "$KEYLINE" ]; then
  HOST_KEY="${PVE_HOST} $(printf '%s\n' "$KEYLINE" | cut -d' ' -f2-)"
elif [ -t 0 ]; then
  echo "ssh-keyscan returned no ed25519 key for ${PVE_HOST}; paste it manually:" >&2
  read -r -p "Paste 'ssh-ed25519 AAAA...' (or a full known_hosts line): " PVE_KEY || PVE_KEY=""
  case "$PVE_KEY" in
    ssh-*|ecdsa-*|sk-*) HOST_KEY="${PVE_HOST} ${PVE_KEY}" ;;
    *) HOST_KEY="$PVE_KEY" ;;
  esac
else
  echo "ERROR: ssh-keyscan failed for ${PVE_HOST} and stdin is not a TTY." >&2
  echo "Run on Proxmox: awk '{print \$1, \$2}' /etc/ssh/ssh_host_ed25519_key.pub" >&2
  echo "Then add '${PVE_HOST} ssh-ed25519 AAAA...' to ./secrets/known_hosts and re-run." >&2
  exit 1
fi
if [ -n "$HOST_KEY" ]; then
  case "$HOST_KEY" in
    "${PVE_HOST} "*)
      HOST_KEY="${PVE_HOST} $(printf '%s\n' "${HOST_KEY#"${PVE_HOST} "}" | awk '{print $1, $2}')"
      ;;
  esac
  printf '%s\n' "$HOST_KEY" >> ./secrets/known_hosts
fi
chmod 644 ./secrets/known_hosts
if ! ssh-keygen -F "$PVE_HOST" -f ./secrets/known_hosts >/dev/null 2>&1; then
  echo "ERROR: secrets/known_hosts is empty or invalid for ${PVE_HOST}" >&2
  exit 1
fi

if command -v openssl >/dev/null 2>&1; then
  CLIENT_TOKEN="$(openssl rand -hex 24)"
elif command -v python3 >/dev/null 2>&1; then
  CLIENT_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
else
  CLIENT_TOKEN="$(tr -dc 'a-f0-9' < /proc/sys/kernel/random/uuid | head -c 32)"
fi

PUBKEY="$(cat ./secrets/id_ed25519.pub)"

export PVE_HOST CLIENT_TOKEN PUBKEY

python3 - <<'PY'
import os
from pathlib import Path

env_path = Path(".env")
lines = env_path.read_text(encoding="utf-8").splitlines()

existing_token = ""
for line in lines:
    if line.startswith("CLIENT_TOKEN="):
        existing_token = line.split("=", 1)[1].strip().strip('"').strip("'")
        break

token = existing_token if existing_token and existing_token != "change-me-client-token" else os.environ["CLIENT_TOKEN"]

updates = {
    "PVE_HOST": os.environ["PVE_HOST"],
    "CLIENT_TOKEN": token,
    "PVE_PUBKEY": f'"{os.environ["PUBKEY"]}"',
}

seen = set()
out = []
for line in lines:
    matched = False
    for key, val in updates.items():
        if line.startswith(f"{key}="):
            out.append(f"{key}={val}")
            seen.add(key)
            matched = True
            break
    if not matched:
        out.append(line)

for key, val in updates.items():
    if key not in seen:
        out.append(f"{key}={val}")

env_path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY

echo "Configured .env for PVE_HOST=${PVE_HOST} and wrote PVE_PUBKEY."
