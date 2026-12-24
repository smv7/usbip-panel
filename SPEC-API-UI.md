# SPEC-API-UI.md — API, Wizard & Frontend Contract

## 1. HTTP Endpoints (`public/api.php`)
- `action=state` — returns current Proxmox/Windows status and device snapshot state (used for header indicators and wizard gating).
- `action=setup-pve` — renders `scripts/setup-pve.sh` as `text/plain; charset=utf-8` with `__PVE_USER__` and `__PUBKEY__` substituted; validates optional/env SSH public key and returns `400 JSON` on invalid format.
- `action=download` — allowlisted download for `usbip-ctl.sh`, `client-sync.ps1`, and `setup-pve.sh` (`400` on invalid filename, `404` if missing).
- `action=install-client` — renders `scripts/install-client.ps1` using request scheme and `HTTP_HOST`.
- **Auth:** when `CLIENT_TOKEN` is non-empty, accept `X-Client-Token` header or `token` query parameter via timing-safe comparison (`hash_equals`).

## 2. Wizard State Machine & Gating (`public/app.js`)
- **Steps:** `1. Сервер Proxmox` -> `2. Клиент Windows` -> `3. Управление USB`.
- **Lock rule:** Keep USB control actions gated until the first successful SSH `snapshot` response from Proxmox is recorded.
- **Verification feedback:** Clicking **«Проверить Proxmox»** triggers a backend check and surfaces explicit error text inline (e.g., `Ошибка запроса snapshot.`) on failure instead of silently advancing.

## 3. UI, Clipboard & Transport Constraints
- **Non-HTTPS origin (`http://192.168.0.251:8081`):** `navigator.clipboard` is unavailable in insecure contexts; keep the `textarea` selection + `execCommand('copy')` fallback.
- **Input hygiene:** Strip leading/trailing whitespace, `\r`, and `\n` from pasted URLs and SSH keys before sending requests or rendering copyable commands.
- **Visual consistency:** Preserve dark-theme overrides (`body.night`) and avoid adding unrequested build steps or client frameworks.

## 4. Persistence & Error Handling
- **State storage:** Persist panel/runtime artifacts under `data/` (mounted `rw`); keep `public/` and `scripts/` read-only in Compose.
- **Error responses:** Always return JSON with `error` and an explicit `4xx`/`5xx` status code for API validation or missing-file failures; never return `200` with an error payload for script endpoints.