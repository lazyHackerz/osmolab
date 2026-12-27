# shellcheck shell=bash
# Shared definitions and helpers for the osmolab GSM/GPRS laboratory tooling.
# Sourced by install.sh, osmolab-start.sh, osmolab-stop.sh and osmolab-diag.sh.

OSMOLAB_PREFIX=/opt/osmolab
OSMOLAB_ETC=/etc/osmolab
OSMO_CFG_DIR=/etc/osmocom/osmolab
OSMOLAB_LOG_DIR=/var/log/osmolab
OSMOLAB_STATE=/var/lib/osmolab
OSMOLAB_RUN=/run/osmolab
OSMO_STATE=/var/lib/osmocom
HLR_DB="$OSMO_STATE/hlr.db"
PCU_SOCK_DIR=/run/osmocom
PCU_SOCK="$PCU_SOCK_DIR/pcu_bts"

# Start order. Format: unit|vty-port|rf(1 = needs the B210)
COMPONENTS=(
  "osmo-stp|4239|0"
  "osmo-hlr|4258|0"
  "osmo-mgw|4243|0"
  "osmo-msc|4254|0"
  "osmo-ggsn|4260|0"
  "osmo-sgsn|4245|0"
  "osmo-bsc|4242|0"
  "osmo-trx-uhd|4237|1"
  "osmo-bts-trx|4241|1"
  "osmo-pcu|4240|1"
)

# Packages from the Osmocom "latest" feed (osmo-trx-uhd handled separately).
OSMO_PKGS=(osmo-stp osmo-hlr osmo-mgw osmo-msc osmo-bsc osmo-bts-trx osmo-pcu osmo-sgsn osmo-ggsn)

B210_USB_ID="2500:0020"        # B200/B210 with firmware loaded
B2XX_UNPROG_USB_ID="04b4:00f3" # Cypress FX3 before firmware upload

if [[ -t 1 ]]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[1m'; C_0=$'\e[0m'
else
  C_R=; C_G=; C_Y=; C_B=; C_0=
fi

ts()       { date '+%Y-%m-%d %H:%M:%S'; }
log_info() { printf '%s [INFO] %s\n' "$(ts)" "$*"; }
log_ok()   { printf '%s %s[ OK ]%s %s\n' "$(ts)" "$C_G" "$C_0" "$*"; }
log_warn() { printf '%s %s[WARN]%s %s\n' "$(ts)" "$C_Y" "$C_0" "$*" >&2; }
log_err()  { printf '%s %s[FAIL]%s %s\n' "$(ts)" "$C_R" "$C_0" "$*" >&2; }
die()      { log_err "$*"; exit 1; }
step()     { printf '\n%s==== %s ====%s\n' "$C_B" "$*" "$C_0"; }

require_root() { [[ $EUID -eq 0 ]] || die "Run as root (sudo $0)."; }

# Run a command, log it, fail loudly with its output on error.
run() {
  log_info "+ $*"
  local out rc=0
  out=$("$@" 2>&1) || rc=$?
  [[ -n $out ]] && printf '%s\n' "$out" | sed 's/^/    /'
  if (( rc != 0 )); then
    log_err "Command failed (exit $rc): $*"
    return "$rc"
  fi
}

# wait_until TIMEOUT_SECONDS command [args...]
wait_until() {
  local timeout=$1; shift
  local t=0
  while (( t < timeout )); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 1; t=$((t + 1))
  done
  "$@" >/dev/null 2>&1
}

load_lab_conf() {
  local f="${1:-$OSMOLAB_ETC/lab.conf}"
  [[ -r $f ]] || die "Lab configuration $f not found. Run install.sh first."
  # shellcheck disable=SC1090
  source "$f"
}

load_install_env() {
  local f="$OSMOLAB_STATE/install.env"
  [[ -r $f ]] || die "$f missing: the lab is not installed (run install.sh)."
  # shellcheck disable=SC1090
  source "$f"
}

vty() { # vty PORT cmd...
  local port=$1; shift
  python3 -I "$OSMOLAB_PREFIX/lib/osmo_vty.py" --port "$port" --allow-errors -- "$@"
}

unit_user() {
  local u
  u=$(systemctl show -p User --value "$1" 2>/dev/null || true)
  echo "${u:-root}"
}

tcp_listening() { ss -Hltn "sport = :$1" 2>/dev/null | grep -q .; }
udp_bound()     { ss -Huln "sport = :$1" 2>/dev/null | grep -q .; }
tcp_estab_count() { ss -Htn state established "( sport = :$1 )" 2>/dev/null | wc -l; }

# Number of SCTP associations accepted on local port $1 (server side).
sctp_server_assocs() {
  [[ -r /proc/net/sctp/assocs ]] || { echo 0; return; }
  awk -v p="$1" 'NR>1 && $12==p {n++} END{print n+0}' /proc/net/sctp/assocs
}

b210_usb_present() { lsusb -d "$B210_USB_ID" >/dev/null 2>&1 || lsusb -d "$B2XX_UNPROG_USB_ID" >/dev/null 2>&1; }

tun_ip() { echo "${LAB_TUN_CIDR%/*}"; }

uplink_if() {
  if [[ ${LAB_UPLINK_IF:-auto} != auto ]]; then echo "$LAB_UPLINK_IF"; return; fi
  ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

# ---------------------------------------------------------------------------
# Integration checks (used by start and diag). Each prints one line and
# returns 0 (pass) or 1 (fail). They never hide the reason for a failure.
# ---------------------------------------------------------------------------
CHECK_FAILS=0
check() { # check "description" command...
  local desc=$1; shift
  if "$@"; then log_ok "$desc"; else log_err "$desc"; CHECK_FAILS=$((CHECK_FAILS + 1)); fi
}

chk_unit_active() { systemctl is-active --quiet "$1"; }
chk_vty()         { tcp_listening "$1"; }
chk_stp_links()   { (( $(sctp_server_assocs 2905) >= 2 )); }          # MSC + BSC M3UA/SCTP
chk_gsup_links()  { (( $(tcp_estab_count 4222) >= ${1:-2} )); }        # MSC + SGSN -> HLR
chk_mgw()         { udp_bound 2427; }
chk_oml()         { (( $(tcp_estab_count 3002) >= 1 )); }
chk_rsl()         { (( $(tcp_estab_count 3003) >= 1 )); }
chk_ts_enabled()  { vty 4242 "show timeslot 0 0 $1" 2>/dev/null | grep -q "Oper 'Enabled'"; }
chk_ns_up()       { vty 4245 "show ns" 2>/dev/null | grep -qi 'unblocked'; }
chk_apn_if()      { ip -4 addr show dev apn0 2>/dev/null | grep -q "inet $(tun_ip)/"; }
chk_pcu_sock()    { [[ -S $PCU_SOCK ]]; }

subscriber_count() {
  [[ -r $HLR_DB ]] || { echo 0; return; }
  sqlite3 -readonly "$HLR_DB" 'SELECT count(*) FROM subscriber;' 2>/dev/null || echo 0
}
