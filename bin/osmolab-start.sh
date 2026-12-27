#!/usr/bin/env bash
# osmolab-start.sh - start the Osmocom GSM/GPRS lab and verify integration.
# Usage: sudo osmolab-start [--core-only]
#   --core-only  start STP/HLR/MGW/MSC/GGSN/SGSN/BSC only (no radio)
# Exit 0 only if every component runs and every integration check passes.
set -Eeuo pipefail
SELF=$(readlink -f "${BASH_SOURCE[0]}")
# shellcheck source=../lib/common.sh
source "$(dirname "$SELF")/../lib/common.sh"

CORE_ONLY=0; FROM_INSTALLER=0
for a in "$@"; do
  case "$a" in
    --core-only) CORE_ONLY=1 ;;
    --from-installer) FROM_INSTALLER=1 ;;
    -h|--help) sed -n '2,5p' "$SELF"; exit 0 ;;
    *) die "Unknown option: $a" ;;
  esac
done

require_root
load_install_env
load_lab_conf
mkdir -p "$OSMOLAB_RUN" "$OSMOLAB_LOG_DIR"
if (( ! FROM_INSTALLER )); then
  [[ -e $OSMOLAB_STATE/installed ]] || die "Installation not completed. Run install.sh."
  LOG="$OSMOLAB_LOG_DIR/start-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee -a "$LOG") 2>&1
fi
trap 'log_err "osmolab-start aborted at line $LINENO: $BASH_COMMAND"; log_err "Run: sudo osmolab-diag"' ERR

date +%s > "$OSMOLAB_RUN/started_at"
echo "$CORE_ONLY" > "$OSMOLAB_RUN/core_only"

show_unit_failure() {
  log_err "$1 failed. Last log lines:"
  journalctl -u "$1" --no-pager -n 40 --since "@$(cat "$OSMOLAB_RUN/started_at")" 2>&1 | sed 's/^/    /'
  systemctl status "$1" --no-pager 2>&1 | head -5 | sed 's/^/    /'
}

# ---------------------------------------------------------------- preflight
step "Preflight"
if (( ! CORE_ONLY )); then
  b210_usb_present || die "USRP B210 not found on USB. Connect it or use --core-only."
  log_ok "USRP B210 present on USB"
  for p in uhd_usrp_probe uhd_fft grgsm_livemon gnuradio-companion; do
    pgrep -f "(^|/)$p( |$)" >/dev/null && die "$p is running and may hold the B210 - close it first"
  done
fi
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  if pgrep -x "$u" >/dev/null && ! systemctl is-active --quiet "$u"; then
    die "$u runs outside systemd (pid $(pgrep -x "$u" | tr '\n' ' ')); stop it first"
  fi
done
if [[ $LAB_CPU_PERFORMANCE == 1 ]] && [[ -w /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]]; then
  [[ -e $OSMOLAB_RUN/governor.prev ]] || cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor > "$OSMOLAB_RUN/governor.prev"
  for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > "$g"; done
  log_ok "CPU governor: performance (previous: $(cat "$OSMOLAB_RUN/governor.prev"))"
fi
if [[ ${LAB_OPEN_ACCESS:-0} == 1 ]]; then
  log_warn "OPEN ACCESS: any SIM may attach with no authentication/ciphering. Shielded enclosure only."
elif (( $(subscriber_count) == 0 )) && ! grep -Eq '^[0-9]' "$OSMOLAB_ETC/subscribers.csv"; then
  log_warn "No test SIMs in $OSMOLAB_ETC/subscribers.csv: every phone will be rejected until you add yours."
fi

# ------------------------------------------------------------- NAT helpers
setup_ip_path() {
  nft delete table ip osmolab 2>/dev/null || true
  local up=""
  if [[ $LAB_NAT == 1 ]]; then
    up=$(uplink_if)
    if [[ -z $up ]]; then
      log_warn "LAB_NAT=1 but no default route/uplink found: running isolated (devices reach only $(tun_ip))."
    fi
  fi
  if [[ -n $up ]]; then
    [[ -e $OSMOLAB_RUN/ip_forward.prev ]] || sysctl -n net.ipv4.ip_forward > "$OSMOLAB_RUN/ip_forward.prev"
    sysctl -qw net.ipv4.ip_forward=1
    nft -f - <<EOF
table ip osmolab {
  chain forward {
    type filter hook forward priority filter; policy accept;
    iifname "apn0" oifname "$up" accept
    iifname "$up" oifname "apn0" ct state established,related accept
    iifname "apn0" drop
    oifname "apn0" drop
  }
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr $LAB_UE_POOL oifname "$up" masquerade
  }
}
EOF
    # Distros/ufw/docker may set the iptables FORWARD policy to DROP; open exactly this path.
    if iptables -S FORWARD 2>/dev/null | grep -q -- '-P FORWARD DROP'; then
      iptables -I FORWARD 1 -i apn0 -o "$up" -m comment --comment osmolab -j ACCEPT
      iptables -I FORWARD 1 -i "$up" -o apn0 -m conntrack --ctstate ESTABLISHED,RELATED -m comment --comment osmolab -j ACCEPT
      log_info "Added iptables FORWARD exceptions for apn0 <-> $up (policy is DROP)"
    fi
    echo "$up" > "$OSMOLAB_RUN/uplink"
    log_ok "GPRS IP path: $LAB_UE_POOL -> NAT via $up (DNS for devices: $LAB_UE_DNS)"
  else
    nft -f - <<'EOF'
table ip osmolab {
  chain forward {
    type filter hook forward priority filter; policy accept;
    iifname "apn0" drop
    oifname "apn0" drop
  }
}
EOF
    log_ok "GPRS IP path: isolated - devices can reach only this host ($(tun_ip))"
  fi
}

# ------------------------------------------------------------ start units
start_unit() { # unit vty-port timeout
  local u=$1 port=$2 to=$3
  log_info "Starting $u"
  if ! systemctl start "$u"; then show_unit_failure "$u"; return 1; fi
  if ! wait_until "$to" chk_vty "$port"; then
    show_unit_failure "$u"; log_err "$u: VTY port $port not reachable after ${to}s"; return 1
  fi
  sleep 2
  if ! systemctl is-active --quiet "$u"; then show_unit_failure "$u"; return 1; fi
  log_ok "$u running (VTY 127.0.0.1:$port)"
}

step "Start components"
STARTED=()
for c in "${COMPONENTS[@]}"; do
  IFS='|' read -r u port rf <<<"$c"
  (( CORE_ONLY && rf )) && continue
  to=20; [[ $u == osmo-trx-uhd ]] && to=60
  start_unit "$u" "$port" "$to" || { log_err "Start sequence stopped at $u. Components started so far stay up for diagnosis: ${STARTED[*]:-none}"; exit 1; }
  STARTED+=("$u")
  case $u in
    osmo-hlr)
      if grep -Eq '^[0-9]' "$OSMOLAB_ETC/subscribers.csv"; then
        python3 -I "$OSMOLAB_PREFIX/lib/osmo_vty.py" provision --port 4258 --csv "$OSMOLAB_ETC/subscribers.csv" \
          || die "Subscriber provisioning failed (see messages above)"
      fi
      ;;
    osmo-ggsn)
      wait_until 10 chk_apn_if || { show_unit_failure osmo-ggsn; die "apn0 did not come up with $(tun_ip)"; }
      setup_ip_path
      ;;
  esac
done

# ------------------------------------------------------- integration checks
step "Integration checks"
CHECK_FAILS=0
for u in "${STARTED[@]}"; do check "$u active" chk_unit_active "$u"; done
check "STP: MSC and BSC M3UA/SCTP associations established (A interface transport)" wait_until 30 chk_stp_links
check "HLR: MSC and SGSN connected via GSUP" wait_until 30 chk_gsup_links 2
check "MGW: MGCP endpoint listening on 127.0.0.1:2427" chk_mgw
check "GGSN: apn0 up with $(tun_ip) for APN '$LAB_APN'" chk_apn_if
NSUB=$(subscriber_count)
if (( NSUB > 0 )); then
  log_ok "HLR: $NSUB authorized subscriber(s) provisioned"
  BAD=$(sqlite3 -readonly "$HLR_DB" 'SELECT imsi FROM subscriber WHERE nam_cs=0 OR nam_ps=0;' 2>/dev/null || true)
  [[ -z $BAD ]] || log_warn "Subscribers with CS or PS access disabled: $BAD"
else
  log_warn "HLR: 0 subscribers - network runs, but no phone can register"
fi
if (( ! CORE_ONLY )); then
  check "Abis OML: BTS connected to BSC" wait_until 60 chk_oml
  check "Abis RSL: TRX 0 connected to BSC" wait_until 60 chk_rsl
  check "Um: BCCH/CCCH timeslot 0 operational (radio carrier on ARFCN $LAB_ARFCN)" wait_until 60 chk_ts_enabled 0
  check "PCU: connected to BTS via $PCU_SOCK" chk_pcu_sock
  check "Gb: PCU <-> SGSN NS-VC unblocked (GPRS path BTS-PCU-SGSN)" wait_until 90 chk_ns_up
  if journalctl -u osmo-trx-uhd --no-pager --since "@$(cat "$OSMOLAB_RUN/started_at")" 2>/dev/null | grep -Eqi 'underrun|overrun|late'; then
    log_warn "osmo-trx reported under/overruns: check CPU governor, USB 3 port and close other heavy programs"
  fi
fi

step "Result"
if (( CHECK_FAILS > 0 )); then
  log_err "$CHECK_FAILS check(s) failed. Run: sudo osmolab-diag"
  exit 1
fi
if (( CORE_ONLY )); then
  log_ok "Core network (no radio) is up and integrated."
else
  cat <<EOF
${C_G}Lab GSM/GPRS network is UP and integrated.${C_0}
  Access    : $( [[ ${LAB_OPEN_ACCESS:-0} == 1 ]] && echo 'OPEN - any SIM, no auth, no ciphering (shield only)' || echo 'closed - listed SIMs authenticate' )
  PLMN      : $LAB_MCC-$LAB_MNC "$LAB_NET_SHORT"   (select manually on the test phone)
  Cell      : $LAB_BAND ARFCN $LAB_ARFCN, LAC $LAB_LAC, CI $LAB_CI, BSIC $LAB_BSIC
  GPRS APN  : $LAB_APN   pool $LAB_UE_POOL  gateway $(tun_ip)
  Subscribers: $NSUB (edit $OSMOLAB_ETC/subscribers.csv, then restart)
  USSD test : *#100# returns the phone's MSISDN
  Monitor   : sudo osmolab-diag --capture 60   |  tshark -i lo -f "udp port 4729"
EOF
fi
