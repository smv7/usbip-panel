# SPEC-REMOTE.md — Proxmox & Windows Sync Contract

## 1. Proxmox Host (`192.168.1.253`, user `usbipctl`)
- **Installed artifacts:**
  - `/usr/local/bin/usbip-ctl.sh` (`0755`, root-owned)
  - `/usr/local/bin/usbip-ssh-wrapper.sh` (`0755`, root-owned)
  - `/var/lib/usbipctl/.ssh/authorized_keys` (`0600`, `usbipctl:usbipctl`) with `command="/usr/local/bin/usbip-ssh-wrapper.sh",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty`
- **Allowed `SSH_ORIGINAL_COMMAND` values:**
  - `snapshot` -> outputs `<busid>\t<vid>:<pid>\t<serial>` lines and trailing `MATCH_COUNT:<n>`.
  - `apply <busid>...` -> validates each `<busid>` against `^[0-9]+-[0-9]+(\.[0-9]+)*$`, enforces max `16` slots, restarts `usbip_host`/`usbipd`, binds requested busids.
- **Privilege rule:**
  - If `sudo` exists, `/etc/sudoers.d/usbipctl` (`0440`) permits `NOPASSWD: /usr/local/bin/usbip-ctl.sh`.
  - If `sudo` is absent on PVE, either install `sudo` or explicitly document the non-sudo root-wrapper strategy before relying on `sudo -n` inside `usbip-ssh-wrapper.sh`.

## 2. Container-to-Proxmox SSH Contract
- **Client key:** `/run/secrets/usbip_key` (mounted from `/opt/usbip-panel/secrets/id_ed25519`).
- **Known hosts:** `/run/secrets/known_hosts` (mounted from `/opt/usbip-panel/secrets/known_hosts`) must contain `192.168.1.253`.
- **Failure triage:** `Ошибка запроса snapshot.` in UI maps to SSH auth failure, missing `known_hosts` entry, `command=` wrapper rejection, or `sudo: not found`.

## 3. Windows Client (`client-sync.ps1` / `install-client.ps1`)
- **Auth:** `CLIENT_TOKEN` sent via `X-Client-Token` header or `token` query parameter when non-empty.
- **Lifecycle:** Wizard Step 2 unlocks only after client heartbeat/sync updates `state` with a fresh timestamp.
- **Execution hygiene:** Run installer in an elevated PowerShell session; keep download/install URLs free of trailing whitespace or line breaks.

## 4. Acceptance Checks
- `ssh -i /run/secrets/usbip_key -o UserKnownHostsFile=/run/secrets/known_hosts -o BatchMode=yes usbipctl@192.168.1.253 snapshot` exits `0` and prints `MATCH_COUNT:`.
- `curl -fsS "http://127.0.0.1:8081/api.php?action=state"` reflects green Proxmox status after clicking **«Проверить Proxmox»**.