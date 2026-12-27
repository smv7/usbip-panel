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
    # Bound devices are the busid-named entries in the driver dir.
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

    # Unbind busids currently bound but not in the target set.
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

    # Bind target busids, skipping already-bound ones.
    for b in "$@"; do
      [ -e "$drv/$b" ] && continue
      usbip bind -b "$b"
    done

    # Restart usbipd cleanly AFTER all bind/unbind operations are complete.
    # This ensures usbipd correctly scans sysfs and exports all bound devices.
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
