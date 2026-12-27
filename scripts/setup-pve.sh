#!/usr/bin/env bash
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: must run as root (e.g. ssh root@<pve> 'curl -fsSL ... | bash')" >&2
  exit 1
fi

PVE_USER="__PVE_USER__"
PUBKEY="__PUBKEY__"

if [ -z "$PUBKEY" ]; then
  echo "ERROR: empty SSH public key" >&2
  exit 1
fi

if [ "$PVE_USER" = "root" ]; then
  PVE_HOME="/root"
else
  PVE_HOME="/var/lib/${PVE_USER}"
  if ! id "$PVE_USER" >/dev/null 2>&1; then
    useradd -r -m -d "$PVE_HOME" -s /bin/bash "$PVE_USER"
  fi
fi

install -m 0755 /dev/stdin /usr/local/bin/usbip-ctl.sh <<'CTL_EOF'
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

cmd="${1:-}"
shift || true

case "$cmd" in
  snapshot)
    usbip list -p -l 2>/dev/null | awk -F'[=#]' '{print $2}' | while read -r b; do
      [ -n "$b" ] || continue
      vid=$(cat "/sys/bus/usb/devices/$b/idVendor" 2>/dev/null || echo "0000")
      pid=$(cat "/sys/bus/usb/devices/$b/idProduct" 2>/dev/null || echo "0000")
      ser=$(cat "/sys/bus/usb/devices/$b/serial" 2>/dev/null || echo "NO_SERIAL")
      printf "%s\t%s:%s\t%s\n" "$b" "$vid" "$pid" "$ser"
    done
    count=$(wc -w < /sys/bus/usb/drivers/usbip-host/match_busid 2>/dev/null || echo 0)
    echo "MATCH_COUNT:${count}"
    for b in /sys/bus/usb/drivers/usbip-host/[0-9]*; do
      [ -e "$b" ] || continue
      echo "BOUND:${b##*/}"
    done
    ;;

  apply)
    if [ "$#" -gt 16 ]; then
      echo "ERROR: kernel limit 16 slots exceeded ($#)" >&2
      exit 1
    fi
    drv="/sys/bus/usb/drivers/usbip-host"
    modprobe usbip_host 2>/dev/null || true

    for b in "$drv"/*; do
      b="${b##*/}"
      case "$b" in
        [0-9]*) ;;
        *) continue ;;
      esac
      keep=0
      for t in "$@"; do
        if [ "$t" = "$b" ]; then keep=1; break; fi
      done
      if [ "$keep" -eq 0 ]; then
        usbip unbind -b "$b" 2>/dev/null || true
      fi
    done

    for b in "$@"; do
      [ -e "$drv/$b" ] && continue
      usbip bind -b "$b"
    done

    systemctl restart usbipd 2>/dev/null || usbipd -D 2>/dev/null || true
    ;;

  unbind)
    if [ "$#" -ne 1 ]; then
      echo "Usage: $0 unbind <busid>" >&2
      exit 1
    fi
    b="$1"
    case "$b" in
      \"*\") b="${b#\"}"; b="${b%\"}" ;;
      \'*\') b="${b#\'}"; b="${b%\'}" ;;
    esac
    [[ "$b" =~ ^[0-9]+-[0-9]+(\.[0-9]+)*$ ]] || { echo "Invalid busid: $b" >&2; exit 1; }
    usbip unbind -b "$b"
    systemctl restart usbipd 2>/dev/null || usbipd -D 2>/dev/null || true
    ;;

  *)
    echo "Usage: $0 {snapshot | apply <busid>... | unbind <busid>}" >&2
    exit 1
    ;;
esac
CTL_EOF

if [ "$PVE_USER" != "root" ] && command -v sudo >/dev/null 2>&1 && command -v visudo >/dev/null 2>&1 && [ -d /etc/sudoers.d ]; then
  cat <<SUDO_EOF > "/etc/sudoers.d/${PVE_USER}"
${PVE_USER} ALL=(root) NOPASSWD: /usr/local/bin/usbip-ctl.sh
SUDO_EOF
  chmod 0440 "/etc/sudoers.d/${PVE_USER}"
  visudo -c >/dev/null
fi

install -m 0755 /dev/stdin /usr/local/bin/usbip-ssh-wrapper.sh <<'WRAP_EOF'
#!/usr/bin/env bash
set -euo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
orig="${SSH_ORIGINAL_COMMAND:-}"

run_ctl() {
  if [ "$(id -u)" -eq 0 ]; then
    exec /usr/local/bin/usbip-ctl.sh "$@"
  elif command -v sudo >/dev/null 2>&1; then
    exec sudo -n /usr/local/bin/usbip-ctl.sh "$@"
  else
    echo "usbip-ctl requires root (no sudo available)" >&2
    exit 1
  fi
}

case "$orig" in
  snapshot)
    run_ctl snapshot
    ;;
  apply|apply\ *)
    set -- $orig
    shift
    for b in "$@"; do
      [[ "$b" =~ ^[0-9]+-[0-9]+(\.[0-9]+)*$ ]] || { echo "Invalid busid: $b" >&2; exit 1; }
    done
    run_ctl apply "$@"
    ;;
  unbind|unbind\ *|usbip\ unbind\ *|usbip\ unbind\ -b\ *)
    set -- $orig
    shift
    [ "$1" = "unbind" ] && shift
    [ "$1" = "-b" ] && shift
    [ "$#" -ge 1 ] || { echo "Usage: unbind <busid>" >&2; exit 1; }
    for b in "$@"; do
      case "$b" in
        \"*\") b="${b#\"}"; b="${b%\"}" ;;
        \'*\') b="${b#\'}"; b="${b%\'}" ;;
      esac
      [[ "$b" =~ ^[0-9]+-[0-9]+(\.[0-9]+)*$ ]] || { echo "Invalid busid: $b" >&2; exit 1; }
    done
    run_ctl unbind "$@"
    ;;
  setup)
    if [ "$(id -u)" -ne 0 ]; then
      echo "setup requires root" >&2
      exit 1
    fi
    exec bash -s
    ;;
  *)
    echo "Forbidden command" >&2
    exit 1
    ;;
esac
WRAP_EOF

install -d -m 0700 "${PVE_HOME}/.ssh"
touch "${PVE_HOME}/.ssh/authorized_keys"

grep -v -e 'usbip-ssh-wrapper.sh' -e "${PUBKEY}" "${PVE_HOME}/.ssh/authorized_keys" > "${PVE_HOME}/.ssh/authorized_keys.tmp" || true
mv "${PVE_HOME}/.ssh/authorized_keys.tmp" "${PVE_HOME}/.ssh/authorized_keys"
echo "command=\"/usr/local/bin/usbip-ssh-wrapper.sh\",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty ${PUBKEY}" >> "${PVE_HOME}/.ssh/authorized_keys"
if [ "$PVE_USER" = "root" ]; then
  chown root:root "${PVE_HOME}/.ssh" "${PVE_HOME}/.ssh/authorized_keys"
else
  chown "${PVE_USER}:${PVE_USER}" "${PVE_HOME}/.ssh" "${PVE_HOME}/.ssh/authorized_keys"
fi
chmod 0700 "${PVE_HOME}/.ssh"
chmod 0600 "${PVE_HOME}/.ssh/authorized_keys"

echo "PVE setup complete for user ${PVE_USER}."
if [ -f /etc/ssh/ssh_host_ed25519_key.pub ]; then
  echo "KNOWN_HOSTS_KEY: $(awk '{print $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub)"
  echo "Add '<PVE_IP> $(awk '{print $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub)' to /opt/usbip-panel/secrets/known_hosts"
fi
