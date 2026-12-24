# SPEC-SECURITY.md — Security, Auth & Hardening Contract

## 1. Threat Model & Trust Boundaries
- **Panel host (`azurelinux`):** Runs `usbip-panel` (`dunglas/frankenphp:php8.5-alpine`) on `http://192.168.0.251:8081`. Treat HTTP traffic as LAN-only; plain `http://` exposes tokens and headers to passive sniffing on untrusted networks.
- **Proxmox VE (`192.168.1.253`):** Accepts SSH connections only for `usbipctl` using `id_ed25519` (`command="/usr/local/bin/usbip-ssh-wrapper.sh"`).
- **Windows client:** Connects to the panel API using `CLIENT_TOKEN`; treat any client-side script (`install-client.ps1`, `client-sync.ps1`) as untrusted to invoke arbitrary shell commands.

## 2. SSH & Privilege Escalation Controls
- **Forced command:** Keep `no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty` on every entry in `/var/lib/usbipctl/.ssh/authorized_keys` (`0600`, `usbipctl:usbipctl`).
- **Command allowlist:** `/usr/local/bin/usbip-ssh-wrapper.sh` (`0755`, root-owned) must reject anything outside `snapshot` and `apply <busid>...` (`Forbidden command`, exit `1`).
- **BusID validation:** Validate every `<busid>` against `^[0-9]+-[0-9]+(\.[0-9]+)*$` before execution, and enforce the 16-slot kernel limit in `apply`.
- **`sudo` / root-wrapper rule:**
  - Preferred: install `sudo` on Proxmox and scope `/etc/sudoers.d/usbipctl` (`0440`) strictly to `NOPASSWD: /usr/local/bin/usbip-ctl.sh` (validated with `visudo -c`).
  - Fallback when `sudo` is absent: do not leave broken `sudo -n` calls in `usbip-ssh-wrapper.sh`; either document/approve a dedicated root-only wrapper or keep privilege elevation out of unverified templates.

## 3. Secrets & Mount Hygiene
- **Read-only code & keys:** Keep `public/`, `scripts/`, `/run/secrets/usbip_key`, and `/run/secrets/known_hosts` mounted `ro` in Compose; restrict `data/` to `rw`.
- **No accidental pubkey exposure:** Do not mount private keys into `public/` or `scripts/`. Strip `\r`, `\n`, and surrounding quotes from `PVE_PUBKEY` before container creation.
- **Host key pinning:** Verify `192.168.1.253` in `secrets/known_hosts` before enabling automated `BatchMode=yes` checks.

## 4. API Authentication & Input Validation
- **Constant-time token check:** When `CLIENT_TOKEN` is non-empty, validate `X-Client-Token` or `token` via `hash_equals()`. Never leave `PANEL_TOKEN` or `CLIENT_TOKEN` committed in VCS.
- **Download allowlist:** Restrict `action=download` strictly to `usbip-ctl.sh`, `client-sync.ps1`, and `setup-pve.sh` to prevent path traversal.
- **Key validation:** Validate `PVE_PUBKEY` / `?pubkey=` against OpenSSH key types and whitespace delimiters before template substitution, returning `400 JSON` on mismatch.
- **Transport note:** If exposed outside the LAN or across untrusted segments, terminate TLS (HTTPS) in front of port `8081` and disable HTTP clipboard workarounds where not needed.