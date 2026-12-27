#!/usr/bin/env bash
# osmolab-diag.sh - collect diagnostics for the Osmocom GSM/GPRS lab.
# Usage: sudo osmolab-diag [--capture SECONDS]
#   --capture N  additionally record N seconds of lab traffic on loopback
#                (GSMTAP Um, Abis/IPA, A/M3UA, GSUP, Gb/NS, GTP) to a pcap.
# Produces /var/log/osmolab/diag-<time>.tar.gz and prints a PASS/FAIL summary.
set -Euo pipefail
SELF=$(readlink -f "${BASH_SOURCE[0]}")
# shellcheck source=../lib/common.sh
source "$(dirname "$SELF")/../lib/common.sh"
require_root

CAPTURE=0
while (( $# )); do
  case "$1" in
    --capture) CAPTURE=${2:-}; [[ $CAPTURE =~ ^[0-9]+$ ]] || die "--capture needs seconds"; shift 2 ;;
    -h|--help) sed -n '2,7p' "$SELF"; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

STAMP=$(date +%Y%m%d-%H%M%S)
D="$OSMOLAB_LOG_DIR/diag-$STAMP"
mkdir -p "$D"/{journal,vty,config,system}
[[ -r $OSMOLAB_ETC/lab.conf ]] && { load_lab_conf; cp "$OSMOLAB_ETC/lab.conf" "$D/config/"; }
[[ -r $OSMOLAB_STATE/install.env ]] && cp "$OSMOLAB_STATE/install.env" "$D/config/"
SINCE="-24h"; [[ -r $OSMOLAB_RUN/started_at ]] && SINCE="@$(cat "$OSMOLAB_RUN/started_at")"
CORE_ONLY=$(cat "$OSMOLAB_RUN/core_only" 2>/dev/null || echo 0)

cap() { local f=$1; shift; { echo "\$ $*"; "$@"; } >"$D/$f" 2>&1 || true; }

step "System"
cap system/os.txt bash -c 'cat /etc/os-release; uname -a; uptime; free -h; nproc'
cap system/cpufreq.txt bash -c 'grep . /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq'
cap system/packages.txt bash -c "dpkg-query -W -f='\${binary:Package} \${Version}\n' | grep -Ei 'osmo|uhd|gnuradio|libgtp|smpp|asn1c'"
cap system/apt-policy.txt bash -c 'for p in osmo-bsc osmo-msc osmo-trx-uhd libosmocore22 libuhd4.6.0; do apt-cache policy $p; done'
cap system/apt-sources.txt bash -c 'cat /etc/apt/sources.list.d/osmocom-latest.sources /etc/apt/preferences.d/osmocom-latest.pref'
cap system/ldd-trx.txt bash -c 'ldd "$(systemctl show -p ExecStart --value osmo-trx-uhd | grep -o "path=[^ ;]*" | cut -d= -f2)"'
cap system/usb.txt bash -c 'lsusb; lsusb -t'
cap system/dmesg-usb.txt bash -c 'dmesg --ctime | grep -Ei "usb|b210|ettus|xhci" | tail -200'
cap system/uhd-find.txt bash -c 'if pgrep -x osmo-trx-uhd >/dev/null; then echo "osmo-trx-uhd running: device scan skipped (device busy)"; else timeout 60 uhd_find_devices; fi'
cap system/network.txt bash -c 'ip -br addr; ip route; ip -4 addr show apn0; sysctl net.ipv4.ip_forward; nft list table ip osmolab; iptables -S FORWARD; command -v ufw >/dev/null && ufw status verbose'
cap system/sockets.txt bash -c 'ss -tulpn | grep -E "osmo|:(2427|2905|3002|3003|4222|23000|2123|2152|57[0-9]{2}|58[0-9]{2})\b"; echo; ss -tnp state established | grep -E ":(3002|3003|4222)\b"; echo; cat /proc/net/sctp/assocs'
cap system/processes.txt bash -c 'ps -eo pid,user,cls,rtprio,ni,pcpu,pmem,etime,cmd | grep -E "osmo-|PID" | grep -v grep'

step "Services and logs"
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  cap "journal/$u.log" journalctl -u "$u" --no-pager --since "$SINCE"
  cap "journal/$u.status" systemctl status "$u" --no-pager
  [[ -r $OSMO_CFG_DIR/$u.cfg ]] && cp "$OSMO_CFG_DIR/$u.cfg" "$D/config/"
  cap "config/$u.unit" systemctl cat "$u"
done
cp "$OSMOLAB_LOG_DIR"/install-*.log "$OSMOLAB_LOG_DIR"/start-*.log "$D/" 2>/dev/null || true

step "VTY state"
vcap() { local f=$1 port=$2; shift 2; tcp_listening "$port" && vty "$port" "$@" >"$D/vty/$f" 2>&1 || echo "VTY $port not reachable" >"$D/vty/$f"; }
vcap stp.txt   4239 "show cs7 instance 0 asp" "show cs7 instance 0 as all" "show cs7 instance 0 users"
vcap hlr.txt   4258 "show gsup-connections" "show subscribers all"
vcap msc.txt   4254 "show subscriber cache" "show connections" "show transaction"
vcap mgw.txt   4243 "show mgcp stats"
vcap bsc.txt   4242 "show bts 0" "show trx 0 0" "show timeslot 0 0 0" "show timeslot 0 0 4" "show lchan summary" "show mscs" "show subscriber all"
vcap bts.txt   4241 "show bts 0" "show transceivers" "show phy 0"
vcap trx.txt   4237 "show trx" "show trx-statistics"
vcap pcu.txt   4240 "show bts statistics" "show ms all" "show tbf all"
vcap sgsn.txt  4245 "show ns" "show bssgp" "show sgsn" "show mm-context all" "show pdp-context all"
vcap ggsn.txt  4260 "show ggsn ggsn0" "show pdp-context ggsn ggsn0"
if [[ -r $HLR_DB ]]; then
  sqlite3 -readonly -header "$HLR_DB" 'SELECT id,imsi,msisdn,nam_cs,nam_ps,vlr_number,sgsn_number,last_lu_seen FROM subscriber;' >"$D/vty/hlr-db.txt" 2>&1 || true
fi

if (( CAPTURE > 0 )); then
  step "Capturing $CAPTURE s of lab traffic on loopback"
  timeout "$CAPTURE" tcpdump -i lo -n -w "$D/lab-traffic.pcap" \
    'udp port 4729 or tcp port 3002 or tcp port 3003 or sctp or tcp port 4222 or udp port 23000 or udp port 2123 or udp port 2152 or udp port 2427' \
    >"$D/system/tcpdump.txt" 2>&1 || true
  log_ok "pcap: $D/lab-traffic.pcap (open in Wireshark; GSMTAP decodes the lab cell's Um frames)"
fi

step "Health summary"
CHECK_FAILS=0
{
  for c in "${COMPONENTS[@]}"; do
    IFS='|' read -r u port rf <<<"$c"
    (( CORE_ONLY && rf )) && continue
    check "$u active" chk_unit_active "$u"
    check "$u VTY reachable" chk_vty "$port"
  done
  check "STP: MSC+BSC SCTP associations" chk_stp_links
  check "HLR: MSC+SGSN GSUP connections" chk_gsup_links 2
  check "MGW listening" chk_mgw
  check "GGSN apn0 address" chk_apn_if
  if (( ! CORE_ONLY )); then
    b210_usb_present && log_ok "B210 on USB" || { log_err "B210 not on USB"; CHECK_FAILS=$((CHECK_FAILS+1)); }
    check "Abis OML" chk_oml
    check "Abis RSL" chk_rsl
    check "TS0 operational" chk_ts_enabled 0
    check "PCU socket" chk_pcu_sock
    check "Gb NS unblocked" chk_ns_up
  fi
  log_info "HLR subscribers: $(subscriber_count)"
  for c in "${COMPONENTS[@]}"; do
    u=${c%%|*}
    n=$(grep -Eci '(ERROR|FATAL|failed|Assert)' "$D/journal/$u.log" 2>/dev/null || true)
    (( n > 0 )) && log_warn "$u: $n error-level log lines (journal/$u.log)"
  done
} 2>&1 | tee "$D/summary.txt"
FAILS=$(grep -c '\[FAIL\]' "$D/summary.txt" || true)

tar -C "$OSMOLAB_LOG_DIR" -czf "$D.tar.gz" "diag-$STAMP" && rm -rf "$D"
chmod 0600 "$D.tar.gz"
echo
log_info "Diagnostic bundle: $D.tar.gz"
log_info "Note: the bundle contains lab configs and IMSIs, but no SIM keys."
(( FAILS == 0 )) && log_ok "All health checks passed" || log_err "$FAILS health check(s) failed - see summary.txt in the bundle"
exit $(( FAILS > 0 ))
