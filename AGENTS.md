# AGENTS.md — usbip-panel

## Scope & Architecture
- **Service:** `usbip-panel` running on Docker Compose at `/opt/usbip-panel` (host `azurelinux`, user `ds_vital`).
- **Runtime:** FrankenPHP Caddy (`dunglas/frankenphp:php8.5-alpine`, PHP 8.5.x), published on host port `8081` -> container `80` (kept off Traefik to avoid routing conflicts).
- **Target host:** Proxmox VE (`PVE_HOST=192.168.1.253`) controlled over SSH as `PVE_USER=usbipctl`.
- **Mounts:**
  - `public/` -> `/app/public` (`ro`)
  - `scripts/` -> `/app/scripts` (`ro`)
  - `data/` -> `/app/data` (`rw`)
  - `secrets/id_ed25519` -> `/run/secrets/usbip_key` (`ro`)
  - `secrets/known_hosts` -> `/run/secrets/known_hosts` (`ro`)

## Key Entry Points
- `public/api.php` — API endpoints (`state`, `setup-pve`, `download`, `install-client`, snapshot/apply actions).
- `public/app.js` — Wizard UI logic and clipboard handling.
- `scripts/setup-pve.sh` — Template for provisioning `usbipctl`, `/usr/local/bin/usbip-ctl.sh`, `/usr/local/bin/usbip-ssh-wrapper.sh`, and `authorized_keys`.
- `scripts/usbip-ctl.sh` — Proxmox USB/IP `snapshot` and `apply` (16-slot kernel limit).
- `scripts/install-client.ps1`, `scripts/client-sync.ps1` — Windows client setup and sync scripts.

## Engineering Rules & Gotchas
- **Minimal, direct edits:** Keep changes scoped to the task; preserve existing `body.night` styling and avoid adding unrequested dependencies or abstractions.
- **usbip-ctl.sh execution order:** In the `apply` and `unbind` blocks, `systemctl restart usbipd` MUST be executed strictly AFTER all `usbip unbind` and `usbip bind` operations complete. The daemon reads exported device state from sysfs only on startup. Restarting it before binding leaves devices invisible to Windows clients after a host reboot.
- **SSH public key validation:** In `public/api.php`, `action=setup-pve` must match whitespace after the key type (`\s+`), not `-`, and support OpenSSH key formats (`ssh-ed25519`, `ssh-rsa`, `ecdsa-sha2-*`, `sk-*`) with optional comments.
- **Template placeholders:** Never leave `__PUBKEY__` inside guard checks in `scripts/setup-pve.sh` so `str_replace` cannot accidentally turn the empty-key check into a false positive.
- **No `sudo` assumption on Proxmox:** Base PVE shells may lack `sudo`. Verify `sudo` availability before relying on `sudo -n` inside `usbip-ssh-wrapper.sh`, and run Proxmox setup commands as `root`.
- **HTTP clipboard fallback:** `navigator.clipboard.writeText()` is blocked on non-HTTPS origins like `http://192.168.0.251:8081`. Always keep the `textarea` + `document.execCommand('copy')` fallback and manual-selection hint in `public/app.js`.
- **Env hygiene:** Strip `\r` and outer quotes when updating `PVE_PUBKEY`, and recreate the container (`docker compose up -d --force-recreate`) after env changes.
- **Proxmox SSH User**: All SSH operations (`snapshot`, `apply`, `unbind`, `update-pve`) must use `$pveSshUser` (configured via `PVE_SSH_USER=root` in `.env`), not `$pveUser`. The `usbip-ssh-wrapper.sh` requires root execution, and sudo is unavailable for the unprivileged user.
- **Secrets Directory Mounting**: `docker-compose.yml` must mount the entire `./secrets` directory to `/app/secrets:ro`. Mounting individual files to `/run/secrets/` is forbidden, as `api.php` needs access to both `id_ed25519` and `id_ed25519.pub` for the `update-pve` action.
- **Proxmox Update Mechanism**: The `update-pve` API action executes `setup-pve.sh` by passing it via SSH stdin using the `setup` command. This command must be explicitly allowed in `usbip-ssh-wrapper.sh` on the Proxmox host.
- **No Inline Comments**: Do not add inline comments to PHP, JS, or YAML files. Keep the codebase clean and minimal.

## Verification Commands
- Check PHP env injection:
  `docker compose exec usbip-panel php -r 'var_dump(getenv("PVE_PUBKEY"));'`
- Check `setup-pve` output locally:
  `curl -i -sS "http://127.0.0.1:8081/api.php?action=setup-pve" | head -n 20`
- Test SSH `snapshot` from container:
  `docker compose exec usbip-panel sh -c 'ssh -i "${SSH_KEY_PATH:-/run/secrets/usbip_key}" -o UserKnownHostsFile="${SSH_KNOWN_HOSTS:-/run/secrets/known_hosts}" -o BatchMode=yes -o ConnectTimeout=5 "${PVE_USER:-usbipctl}@${PVE_HOST:-192.168.1.253}" snapshot'`

## Execution Boundaries (Docker-First)
- This project is a Docker Compose deployment (`usbip-panel`); treat the host OS as immutable for tooling.
- NEVER run `apt`, `apt-get`, `dpkg`, `snap`, `pip`, `npm`, or OS package installs on `azurelinux` or Proxmox.
- NEVER install extra packages just to debug; report missing binaries instead.
- Allowed shell commands: read/inspect repo files, `php -l`, `docker compose config|ps|logs`, `docker compose exec usbip-panel` (env + read-only `ssh -BatchMode=yes ... snapshot`), and `docker compose up -d --force-recreate` only after explicit env/mount edits.
- Do not modify `docker-compose.yml` volumes or startup commands without stating why in the diff summary.
