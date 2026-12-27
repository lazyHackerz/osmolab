#!/usr/bin/env bash
# osmolab-stop.sh - stop the Osmocom GSM/GPRS lab (RF off first), remove the
# GPRS NAT rules, restore CPU governor / IP forwarding, and verify shutdown.
set -Euo pipefail
SELF=$(readlink -f "${BASH_SOURCE[0]}")
# shellcheck source=../lib/common.sh
source "$(dirname "$SELF")/../lib/common.sh"
require_root

step "Stop components"
FAILED=0
for (( i=${#COMPONENTS[@]}-1; i>=0; i-- )); do
  u=${COMPONENTS[$i]%%|*}
  if systemctl is-active --quiet "$u"; then
    if systemctl stop "$u"; then log_ok "stopped $u"; else log_err "could not stop $u"; FAILED=1; fi
  fi
  systemctl reset-failed "$u" 2>/dev/null || true
done

step "Network cleanup"
if nft list table ip osmolab >/dev/null 2>&1; then
  nft delete table ip osmolab && log_ok "removed nftables table osmolab" || { log_err "could not remove nft table osmolab"; FAILED=1; }
fi
while read -r rule; do
  [[ -z $rule ]] && continue
  # shellcheck disable=SC2086
  iptables ${rule/-A /-D } && log_ok "removed iptables rule: $rule" || { log_err "could not remove: $rule"; FAILED=1; }
done < <(iptables -S FORWARD 2>/dev/null | grep -- '--comment osmolab' || true)
if [[ -e $OSMOLAB_RUN/ip_forward.prev ]]; then
  sysctl -qw "net.ipv4.ip_forward=$(cat "$OSMOLAB_RUN/ip_forward.prev")" && rm -f "$OSMOLAB_RUN/ip_forward.prev"
  log_ok "restored net.ipv4.ip_forward=$(sysctl -n net.ipv4.ip_forward)"
fi
if [[ -e $OSMOLAB_RUN/governor.prev ]]; then
  prev=$(cat "$OSMOLAB_RUN/governor.prev")
  for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo "$prev" > "$g" 2>/dev/null || true; done
  rm -f "$OSMOLAB_RUN/governor.prev"
  log_ok "restored CPU governor: $prev"
fi
rm -f "$OSMOLAB_RUN/uplink"

step "Verify"
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  if pgrep -x "$u" >/dev/null; then log_err "$u still running (pid $(pgrep -x "$u" | tr '\n' ' '))"; FAILED=1; fi
done
if ip link show apn0 >/dev/null 2>&1; then log_warn "apn0 still present (removed by osmo-ggsn normally)"; fi
if (( FAILED )); then log_err "Shutdown incomplete - see messages above"; exit 1; fi
log_ok "Lab stopped: radio off, all services down, host networking restored"
