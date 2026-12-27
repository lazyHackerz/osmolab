#!/usr/bin/env bash
# install.sh - Osmocom 2G GSM/GPRS laboratory installer
# Target: Ubuntu 24.04 LTS (amd64), Ettus USRP B210, existing UHD (4.6.0)
#
# Installs and integrates: OsmoSTP, OsmoHLR, OsmoMGW, OsmoMSC, OsmoBSC,
# OsmoTRX (UHD), OsmoBTS-TRX, OsmoPCU, OsmoSGSN, OsmoGGSN.
# Idempotent: safe to re-run. Every step is checked; any failure aborts with
# the reason and the log path.
#
# Usage: sudo ./install.sh [--no-rf-test] [--skip-start-test]
set -Eeuo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SRC_DIR/lib/common.sh"

OSMO_FEED_URL="https://downloads.osmocom.org/packages/osmocom:/latest/xUbuntu_24.04/"
OSMO_KEY_FILE=/etc/apt/keyrings/osmocom-latest.asc
OSMO_SOURCES=/etc/apt/sources.list.d/osmocom-latest.sources
OSMO_PIN=/etc/apt/preferences.d/osmocom-latest.pref
OSMO_TRX_GIT="https://gitea.osmocom.org/cellular-infrastructure/osmo-trx"

FORCE_NO_RF=0
SKIP_START_TEST=0
for a in "$@"; do
  case "$a" in
    --no-rf-test) FORCE_NO_RF=1 ;;
    --skip-start-test) SKIP_START_TEST=1 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) die "Unknown option: $a" ;;
  esac
done

require_root
mkdir -p "$OSMOLAB_LOG_DIR" "$OSMOLAB_STATE"
LOG="$OSMOLAB_LOG_DIR/install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1

POLICY_RC_INSTALLED=0
on_err() {
  log_err "Installer aborted at line $1: $2"
  log_err "Full log: $LOG"
  log_err "Collect diagnostics with: sudo $SRC_DIR/bin/osmolab-diag.sh"
}
cleanup() {
  if (( POLICY_RC_INSTALLED )); then
    if [[ -e /usr/sbin/policy-rc.d.osmolab-bak ]]; then
      mv -f /usr/sbin/policy-rc.d.osmolab-bak /usr/sbin/policy-rc.d
    else
      rm -f /usr/sbin/policy-rc.d
    fi
  fi
}
trap 'on_err $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold --no-install-recommends)

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q '^install ok installed$'; }

# Prevent package maintainer scripts from auto-starting daemons (and the radio).
block_service_autostart() {
  [[ -e /usr/sbin/policy-rc.d ]] && cp -a /usr/sbin/policy-rc.d /usr/sbin/policy-rc.d.osmolab-bak
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
  chmod 0755 /usr/sbin/policy-rc.d
  POLICY_RC_INSTALLED=1
}

apt_update_checked() {
  local out rc=0
  out=$(apt-get update 2>&1) || rc=$?
  printf '%s\n' "$out" | sed 's/^/    /'
  (( rc == 0 )) || die "apt-get update failed (exit $rc)."
  if grep -Eq '^(E:|W:.*(NO_PUBKEY|EXPKEYSIG|not signed|Failed to fetch|invalid))' <<<"$out"; then
    die "apt-get update reported repository errors (see above)."
  fi
}

# Simulate an install and refuse anything that removes packages or touches UHD/GNU Radio.
apt_install_guarded() {
  local sim
  sim=$(apt-get -s "${APT_OPTS[@]}" install "$@" 2>&1) || { printf '%s\n' "$sim"; die "apt cannot resolve: $*"; }
  if grep -q '^Remv ' <<<"$sim"; then
    grep '^Remv ' <<<"$sim" | sed 's/^/    /'
    die "Installing [$*] would REMOVE the packages above. Aborting to preserve your system."
  fi
  if [[ ${OSMOLAB_ALLOW_UHD:-0} != 1 ]] && grep -Eq '^Inst (libuhd|uhd-host|python3-uhd|gnuradio|libgnuradio|gr-osmosdr|libosmosdr)' <<<"$sim"; then
    grep -E '^Inst (libuhd|uhd-host|python3-uhd|gnuradio|libgnuradio|gr-osmosdr|libosmosdr)' <<<"$sim" | sed 's/^/    /'
    die "Installing [$*] would install/upgrade UHD or GNU Radio packages. Aborting (UHD must not be replaced)."
  fi
  local n; n=$(grep -c '^Inst ' <<<"$sim" || true)
  if (( n == 0 )); then log_ok "Already installed: $*"; return 0; fi
  log_info "apt will install/upgrade $n package(s):"
  grep '^Inst ' <<<"$sim" | sed 's/^/    /'
  run apt-get "${APT_OPTS[@]}" install "$@"
}

# ============================================================================
step "1/14 Detect Ubuntu system"
# ============================================================================
# shellcheck disable=SC1091
. /etc/os-release
[[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 24.04 ]] || die "Ubuntu 24.04 required, found: ${PRETTY_NAME:-unknown}"
ARCH=$(dpkg --print-architecture)
[[ $ARCH == amd64 ]] || die "amd64 required, found $ARCH"
log_ok "OS: $PRETTY_NAME ($ARCH), kernel $(uname -r)"
log_info "CPU: $(awk -F: '/model name/{print $2; exit}' /proc/cpuinfo | sed 's/^ //'), $(nproc) threads, RAM $(awk '/MemTotal/{printf "%.1f GiB", $2/1048576}' /proc/meminfo)"
GOV=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo n/a)
log_info "CPU governor: $GOV  (driver: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || echo n/a))"
command -v systemctl >/dev/null || die "systemd is required"
log_info "systemd: $(systemctl --version | head -1)"
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
  log_info "ufw is active (forwarding rules for GPRS will be added at lab start)"
fi
if fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then die "Another apt/dpkg process is running. Wait for it to finish."; fi

# ============================================================================
step "2/14 Base tools"
# ============================================================================
BASE_PKGS=(ca-certificates curl gnupg gettext-base iproute2 usbutils python3 sqlite3 nftables iptables psmisc git)
# Our feed definition is (re)written in step 8; remove it here so a previous
# aborted run cannot leave apt with conflicting definitions of the same feed.
rm -f "$OSMO_SOURCES"
MISSING=()
for p in "${BASE_PKGS[@]}"; do pkg_installed "$p" || MISSING+=("$p"); done
apt_update_checked
if (( ${#MISSING[@]} )); then apt_install_guarded "${MISSING[@]}"; else log_ok "Base tools present"; fi
modprobe sctp 2>/dev/null || die "Kernel SCTP module could not be loaded (needed by OsmoSTP/M3UA)."
log_ok "SCTP kernel module available"

# ============================================================================
step "3/14 Detect UHD"
# ============================================================================
UHD_FIND=$(command -v uhd_find_devices || true)
if [[ -z $UHD_FIND ]]; then
  log_warn "No UHD tools found. Installing Ubuntu's UHD (uhd-host, libuhd4.6.0)."
  OSMOLAB_ALLOW_UHD=1 apt_install_guarded uhd-host || die "UHD installation failed"
  UHD_FIND=$(command -v uhd_find_devices)
fi
UHD_LIB=$(ldd "$UHD_FIND" | awk '/libuhd\.so/{print $3; exit}')
[[ -n $UHD_LIB && -e $UHD_LIB ]] || die "Cannot determine which libuhd $UHD_FIND uses."
UHD_LIB_REAL=$(readlink -f "$UHD_LIB")
UHD_VERSION=$(uhd_config_info --version 2>/dev/null | head -1 || true)
log_info "UHD: $UHD_VERSION"
log_info "UHD library in use: $UHD_LIB_REAL"
if UHD_PKG=$(dpkg -S "$UHD_LIB_REAL" 2>/dev/null | head -1 | cut -d: -f1); [[ -n $UHD_PKG ]]; then
  UHD_MODE=pkg
  log_ok "UHD is the distribution package $UHD_PKG ($(dpkg-query -W -f='${Version}' "$UHD_PKG"))"
else
  UHD_MODE=source
  UHD_PKG=
  UHD_PREFIX=$(dirname "$(dirname "$UHD_LIB_REAL")")
  log_ok "UHD is a source installation under $UHD_PREFIX"
fi
mapfile -t ALL_UHD_LIBS < <(ldconfig -p | awk '/libuhd\.so\./{print $NF}' | xargs -r -n1 readlink -f | sort -u)
if (( ${#ALL_UHD_LIBS[@]} > 1 )); then
  log_warn "Multiple libuhd copies are visible to the dynamic linker:"
  printf '    %s\n' "${ALL_UHD_LIBS[@]}"
  log_warn "osmo-trx will be bound to the one your UHD tools use ($UHD_LIB_REAL)."
fi
[[ $UHD_VERSION == *4.6* ]] || log_warn "Installed UHD is not 4.6.x; continuing with the installed version (not replacing it)."

# ============================================================================
step "4/14 Detect GNU Radio"
# ============================================================================
if command -v gnuradio-config-info >/dev/null; then
  log_ok "GNU Radio $(gnuradio-config-info --version 2>/dev/null) (not required by the GSM stack; left untouched)"
  GR_UHD=$(find /usr/lib /usr/local/lib -name 'libgnuradio-uhd.so*' -type f 2>/dev/null | head -1 || true)
  if [[ -n $GR_UHD ]]; then
    GR_UHD_LIB=$(ldd "$GR_UHD" | awk '/libuhd\.so/{print $3; exit}' | xargs -r readlink -f)
    if [[ -n $GR_UHD_LIB && $GR_UHD_LIB != "$UHD_LIB_REAL" ]]; then
      log_warn "gr-uhd links $GR_UHD_LIB but UHD tools use $UHD_LIB_REAL (pre-existing mismatch; not changed)."
    fi
  fi
else
  log_info "GNU Radio not installed (not required for the GSM/GPRS network)."
fi

# ============================================================================
step "5/14 Detect USRP B210"
# ============================================================================
B210_SERIAL=
B210_FOUND=0
for p in osmo-trx-uhd osmo-bts-trx; do
  if systemctl is-active --quiet "$p" 2>/dev/null; then
    log_info "Stopping running $p to free the radio for detection"
    run systemctl stop osmo-pcu osmo-bts-trx osmo-trx-uhd || true
    break
  fi
done
if b210_usb_present; then
  lsusb -d "$B210_USB_ID" 2>/dev/null | sed 's/^/    /' || true
  UHD_IMAGES_DIR=$(uhd_config_info --images-dir 2>/dev/null | awk -F': ' '{print $2}' | tail -1 || true)
  if [[ -n $UHD_IMAGES_DIR ]] && ! ls "$UHD_IMAGES_DIR"/usrp_b210_fpga.bin >/dev/null 2>&1; then
    log_warn "B210 FPGA image not found in $UHD_IMAGES_DIR - downloading B2xx images only"
    run uhd_images_downloader -t b2xx || die "uhd_images_downloader failed"
  fi
  FIND_OUT=$(timeout 60 uhd_find_devices --args "type=b200" 2>&1 || true)
  printf '%s\n' "$FIND_OUT" | sed 's/^/    /'
  mapfile -t SERIALS < <(awk '/serial:/{s=$2} /product:/{if($2=="B210") print s}' <<<"$FIND_OUT")
  # shellcheck disable=SC1090
  [[ -r $OSMOLAB_ETC/lab.conf ]] && source "$OSMOLAB_ETC/lab.conf"
  WANT=${LAB_B210_SERIAL:-auto}
  if [[ $WANT != auto ]]; then
    for s in "${SERIALS[@]}"; do [[ $s == "$WANT" ]] && B210_SERIAL=$s; done
    [[ -n $B210_SERIAL ]] || die "Configured B210 serial $WANT not found by UHD."
  elif (( ${#SERIALS[@]} == 1 )); then
    B210_SERIAL=${SERIALS[0]}
  elif (( ${#SERIALS[@]} > 1 )); then
    die "Several B210 found (${SERIALS[*]}). Set LAB_B210_SERIAL in /etc/osmolab/lab.conf."
  fi
  if [[ -n $B210_SERIAL ]]; then
    log_info "Probing B210 serial $B210_SERIAL (loads FPGA, ~20 s)"
    PROBE=$(timeout 120 uhd_usrp_probe --args "serial=$B210_SERIAL" 2>&1) || {
      printf '%s\n' "$PROBE" | tail -30 | sed 's/^/    /'
      die "uhd_usrp_probe failed for B210 $B210_SERIAL"
    }
    B210_FOUND=1
    log_ok "USRP B210 serial $B210_SERIAL responds to UHD"
    if grep -q 'USB 3' <<<"$PROBE"; then log_ok "B210 operating over USB 3"
    elif grep -q 'USB 2' <<<"$PROBE"; then log_warn "B210 is on USB 2. Use a USB 3 port (blue) on the T580 for reliable 4-sps operation."
    fi
  else
    log_err "A B2xx USB device is present but UHD did not report a B210 (device busy or permissions?)."
  fi
else
  log_warn "No USRP B200/B210 on USB. Software will be installed; the radio part cannot be tested."
fi
if ! ls /lib/udev/rules.d/*uhd* /etc/udev/rules.d/*uhd* >/dev/null 2>&1; then
  log_warn "No UHD udev rule found - installing one for Ettus USB devices"
  printf 'SUBSYSTEMS=="usb", ATTRS{idVendor}=="2500", ATTRS{idProduct}=="002[0-2]", MODE:="0666"\nSUBSYSTEMS=="usb", ATTRS{idVendor}=="04b4", ATTRS{idProduct}=="00f3", MODE:="0666"\n' \
    > /etc/udev/rules.d/60-osmolab-uhd.rules
  run udevadm control --reload-rules
fi

# ============================================================================
step "6/14 Check for conflicting software"
# ============================================================================
CONFLICT=0
for p in openbts osmocom-nitb osmo-nitb openbsc yate yatebts; do
  if pkg_installed "$p"; then log_warn "Legacy GSM package installed: $p (will not be used; ports may clash if it runs)"; fi
done
for proc in OpenBTS transceiver osmo-nitb sipauthserve smqueue yate grgsm_livemon; do
  if pgrep -x "$proc" >/dev/null; then log_err "Conflicting process running: $proc"; CONFLICT=1; fi
done
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  if pgrep -x "$u" >/dev/null && ! systemctl is-active --quiet "$u" 2>/dev/null; then
    log_err "$u is running outside systemd (pid $(pgrep -x "$u" | tr '\n' ' ')) - stop it first"
    CONFLICT=1
  fi
done
TCP_PORTS=(3002 3003 4222 4237 4239 4240 4241 4242 4243 4245 4254 4258 4260)
UDP_PORTS=(2427 23000 23001 2123 2152 5700 5701 5702 5800 5801 5802)
for port in "${TCP_PORTS[@]}"; do
  owner=$(ss -Hltnp "sport = :$port" 2>/dev/null | grep -o 'users:(("[^"]*' | head -1 | cut -d'"' -f2 || true)
  if [[ -n $owner && $owner != osmo-* ]]; then log_err "TCP port $port in use by $owner"; CONFLICT=1; fi
done
for port in "${UDP_PORTS[@]}"; do
  owner=$(ss -Hlunp "sport = :$port" 2>/dev/null | grep -o 'users:(("[^"]*' | head -1 | cut -d'"' -f2 || true)
  if [[ -n $owner && $owner != osmo-* ]]; then log_err "UDP port $port in use by $owner"; CONFLICT=1; fi
done
if pkg_installed osmo-trx-uhd && [[ $UHD_MODE == source ]]; then
  log_err "Package osmo-trx-uhd is installed but your UHD is a source build; it pulls a second libuhd. Remove it (apt remove osmo-trx-uhd) and re-run."
  CONFLICT=1
fi
mapfile -t DISTRO_OSMO < <(dpkg-query -W -f='${binary:Package}\n' 'libosmo*' 'osmo-*' 2>/dev/null | while read -r p; do
  pkg_installed "$p" || continue
  apt-cache policy "$p" | awk '/\*\*\*/{getline; print}' | grep -q 'downloads.osmocom.org' || echo "$p"
done)
if (( ${#DISTRO_OSMO[@]} )); then
  log_warn "Osmocom packages from the Ubuntu archive are installed: ${DISTRO_OSMO[*]}"
  log_warn "They will be upgraded to the maintained Osmocom 'latest' feed versions where those exist."
fi
(( CONFLICT == 0 )) || die "Resolve the conflicts above and re-run install.sh."
log_ok "No blocking conflicts"

# ============================================================================
step "7/14 Laboratory configuration"
# ============================================================================
mkdir -p "$OSMOLAB_ETC"
if [[ ! -e $OSMOLAB_ETC/lab.conf ]]; then
  install -m 0644 "$SRC_DIR/lab.conf" "$OSMOLAB_ETC/lab.conf"
  log_ok "Created $OSMOLAB_ETC/lab.conf"
else
  # add keys introduced by newer installer versions, keep user values
  while IFS= read -r line; do
    key=${line%%=*}
    grep -q "^${key}=" "$OSMOLAB_ETC/lab.conf" || { echo "$line" >> "$OSMOLAB_ETC/lab.conf"; log_info "Added new setting $key to lab.conf"; }
  done < <(grep -E '^LAB_[A-Z0-9_]+=' "$SRC_DIR/lab.conf")
  log_ok "Keeping existing $OSMOLAB_ETC/lab.conf"
fi
if [[ ! -e $OSMOLAB_ETC/subscribers.csv ]]; then
  install -m 0600 "$SRC_DIR/subscribers.csv" "$OSMOLAB_ETC/subscribers.csv"
  log_ok "Created $OSMOLAB_ETC/subscribers.csv (add your test SIMs there)"
fi
chmod 0600 "$OSMOLAB_ETC/subscribers.csv"
load_lab_conf

[[ $LAB_MCC =~ ^(001|999)$ ]] || die "LAB_MCC=$LAB_MCC refused: only test (001) or private (999) MCCs are allowed."
[[ $LAB_MNC =~ ^[0-9]{2,3}$ ]] || die "LAB_MNC must be 2 or 3 digits"
[[ $LAB_NET_SHORT =~ ^[A-Za-z0-9-]{1,20}$ && $LAB_NET_LONG =~ ^[A-Za-z0-9-]{1,40}$ ]] || die "LAB_NET_SHORT/LONG: letters, digits, '-' only"
[[ $LAB_ARFCN =~ ^[0-9]+$ && $LAB_LAC =~ ^[0-9]+$ && $LAB_CI =~ ^[0-9]+$ && $LAB_BSIC =~ ^[0-9]+$ ]] || die "ARFCN/LAC/CI/BSIC must be numbers"
case $LAB_BAND in
  GSM850)  (( LAB_ARFCN >= 128 && LAB_ARFCN <= 251 )) ;;
  GSM900)  (( LAB_ARFCN <= 124 || (LAB_ARFCN >= 975 && LAB_ARFCN <= 1023) )) ;;
  DCS1800) (( LAB_ARFCN >= 512 && LAB_ARFCN <= 885 )) ;;
  PCS1900) (( LAB_ARFCN >= 512 && LAB_ARFCN <= 810 )) ;;
  *) die "LAB_BAND must be GSM850|GSM900|DCS1800|PCS1900" ;;
esac || die "ARFCN $LAB_ARFCN is not valid for band $LAB_BAND"
(( LAB_BSIC <= 63 && LAB_LAC >= 1 && LAB_LAC <= 65533 && LAB_CI <= 65535 )) || die "BSIC 0-63, LAC 1-65533, CI 0-65535"
(( LAB_MAX_POWER_RED >= 0 && LAB_MAX_POWER_RED <= 22 )) || die "LAB_MAX_POWER_RED must be 0..22"
[[ $LAB_APN =~ ^[A-Za-z0-9.-]+$ ]] || die "Invalid LAB_APN"
python3 -I - "$LAB_UE_POOL" "$LAB_TUN_CIDR" "$LAB_UE_DNS" <<'PY' || die "Invalid GPRS IP settings (pool / tun / DNS)"
import ipaddress, sys
pool = ipaddress.ip_network(sys.argv[1], strict=True)
tun = ipaddress.ip_interface(sys.argv[2])
ipaddress.ip_address(sys.argv[3])
assert pool.subnet_of(tun.network), "pool must be inside LAB_TUN_CIDR"
assert tun.ip not in pool, "tun address must not be inside the pool"
PY
[[ ${LAB_OPEN_ACCESS:-0} =~ ^[01]$ ]] || die "LAB_OPEN_ACCESS must be 0 or 1"
log_ok "lab.conf valid: PLMN $LAB_MCC-$LAB_MNC, $LAB_BAND ARFCN $LAB_ARFCN, APN $LAB_APN, pool $LAB_UE_POOL"
if [[ $LAB_OPEN_ACCESS == 1 ]]; then
  log_warn "OPEN ACCESS is enabled: ANY SIM may attach with no authentication and no ciphering."
  log_warn "Operate this ONLY inside the Faraday-shielded enclosure. Outside it, it will attach"
  log_warn "nearby phones that are not part of your lab, which is unlawful."
fi

# ============================================================================
step "8/14 Osmocom package repository (maintained 'latest' release feed)"
# ============================================================================
install -d -m 0755 /etc/apt/keyrings
TMPK=$(mktemp)
curl -fsSL --retry 3 "${OSMO_FEED_URL}Release.key" -o "$TMPK" || die "Cannot download ${OSMO_FEED_URL}Release.key"
KEYINFO=$(gpg --batch --show-keys --with-colons "$TMPK") || die "Release.key is not a valid OpenPGP key"
NOW=$(date +%s)
VALID=$(awk -F: -v now="$NOW" '$1=="pub" && $2!="e" && $2!="r" && ($7=="" || $7>now) {print $5}' <<<"$KEYINFO" | head -1)
[[ -n $VALID ]] || die "Osmocom repository key is expired or revoked."
log_info "Osmocom repository key id $VALID"
if ! cmp -s "$TMPK" "$OSMO_KEY_FILE" 2>/dev/null; then install -m 0644 "$TMPK" "$OSMO_KEY_FILE"; log_ok "Installed key $OSMO_KEY_FILE"; fi
rm -f "$TMPK"
SIGNED_BY=$OSMO_KEY_FILE
[[ -s /usr/share/osmocom-keyring/osmocom.asc ]] && SIGNED_BY=/usr/share/osmocom-keyring/osmocom.asc
# apt refuses two definitions of the same repository with different Signed-By.
# Disable pre-existing Osmocom feed entries (manual, extrepo, older setups);
# originals are backed up to $OSMOLAB_STATE/apt-backup.
APT_BK="$OSMOLAB_STATE/apt-backup"
mapfile -t OLD_SRC_FILES < <(grep -lsE '^[^#]*downloads\.osmocom\.org' /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true)
for f in "${OLD_SRC_FILES[@]}"; do
  [[ $f == "$OSMO_SOURCES" ]] && continue
  mkdir -p "$APT_BK"
  cp -a "$f" "$APT_BK/$(basename "$f").$(date +%Y%m%d%H%M%S)"
  if [[ $f == *.sources ]]; then
    if grep -E '^[[:space:]]*URIs:' "$f" | grep -vq 'downloads\.osmocom\.org'; then
      die "$f mixes the Osmocom feed with other repositories; remove its Osmocom stanza manually and re-run."
    fi
    mv "$f" "$APT_BK/$(basename "$f").disabled"
    log_ok "Disabled pre-existing Osmocom source $f (moved to $APT_BK)"
  else
    sed -i -E '/^[^#]*downloads\.osmocom\.org/ s/^/# disabled by osmolab: /' "$f"
    log_ok "Commented out pre-existing Osmocom entries in $f (backup in $APT_BK)"
  fi
done
NEW_SRC=$(printf 'Types: deb\nURIs: %s\nSuites: ./\nSigned-By: %s\n' "$OSMO_FEED_URL" "$SIGNED_BY")
if [[ $(cat "$OSMO_SOURCES" 2>/dev/null) != "$NEW_SRC" ]]; then printf '%s\n' "$NEW_SRC" > "$OSMO_SOURCES"; log_ok "Wrote $OSMO_SOURCES"; fi
# Only Osmocom packages may come from this feed; everything else (UHD,
# strongswan, ...) stays with Ubuntu.
NEW_PIN=$(cat <<'EOF'
Package: *
Pin: origin downloads.osmocom.org
Pin-Priority: 1

Package: /^libosmosdr/ /^gr-osmosdr/ /^osmo-sdr/
Pin: origin downloads.osmocom.org
Pin-Priority: -1

Package: /^osmo-/ /^libosmo/ /^osmocom-/ /^libasn1c/ /^libsmpp34/ /^libgtp/ /^libgtpnl/ /^abisip-find/ /^ipaccess-utils/ /^osmo/
Pin: origin downloads.osmocom.org
Pin-Priority: 900
EOF
)
if [[ $(cat "$OSMO_PIN" 2>/dev/null) != "$NEW_PIN" ]]; then printf '%s\n' "$NEW_PIN" > "$OSMO_PIN"; log_ok "Wrote apt pin $OSMO_PIN"; fi
apt_update_checked
log_ok "Osmocom feed reachable and signature valid"

# ============================================================================
step "9/14 Select compatible component versions"
# ============================================================================
feed_candidate() { # prints candidate version if it comes from the Osmocom feed
  local p=$1 cand src
  cand=$(apt-cache policy "$p" 2>/dev/null | awk '/Candidate:/{print $2}')
  [[ -n $cand && $cand != "(none)" ]] || return 1
  src=$(apt-cache madison "$p" | awk -F'|' -v v="$cand" '{gsub(/ /,"",$2)} $2==v {print $3}' | head -1)
  [[ $src == *downloads.osmocom.org* ]] || return 1
  echo "$cand"
}
printf '    %-16s %s\n' COMPONENT VERSION
for p in "${OSMO_PKGS[@]}" osmo-trx-uhd; do
  v=$(feed_candidate "$p") || die "$p is not available from the Osmocom feed for Ubuntu 24.04"
  printf '    %-16s %s\n' "$p" "$v"
done
TRX_VERSION=$(feed_candidate osmo-trx-uhd)
TRX_UHD_DEP=$(apt-cache depends osmo-trx-uhd | awk '$1=="Depends:" && $2 ~ /^libuhd/ {print $2; exit}')
log_info "osmo-trx-uhd package is linked against: ${TRX_UHD_DEP:-unknown}"
if [[ $UHD_MODE == pkg && -n $TRX_UHD_DEP && $TRX_UHD_DEP == "$UHD_PKG" ]]; then
  TRX_MODE=pkg
  log_ok "Packaged osmo-trx-uhd matches your installed $UHD_PKG - no UHD change needed"
else
  TRX_MODE=source
  log_ok "osmo-trx $TRX_VERSION will be built from source against your installed UHD ($UHD_LIB_REAL)"
fi
log_info "OpenBTS is not used: it is unmaintained and does not build against UHD 4.x on Ubuntu 24.04 without unsupported patches. Osmocom provides the maintained BTS/BSC/MSC/HLR/SGSN/GGSN stack."

# ============================================================================
step "10/14 Install Osmocom packages and monitoring tools"
# ============================================================================
echo "wireshark-common wireshark-common/install-setuid boolean false" | debconf-set-selections
block_service_autostart
INSTALL_LIST=("${OSMO_PKGS[@]}" libosmocore-utils tcpdump tshark)
[[ $TRX_MODE == pkg ]] && INSTALL_LIST+=(osmo-trx-uhd)
pkg_installed osmocom-keyring || { feed_candidate osmocom-keyring >/dev/null && INSTALL_LIST+=(osmocom-keyring); } || true
apt_install_guarded "${INSTALL_LIST[@]}"
for p in "${INSTALL_LIST[@]}"; do pkg_installed "$p" || die "Package $p is not installed after apt run"; done
log_ok "All packages installed"
if [[ $SIGNED_BY != /usr/share/osmocom-keyring/osmocom.asc && -s /usr/share/osmocom-keyring/osmocom.asc ]]; then
  printf 'Types: deb\nURIs: %s\nSuites: ./\nSigned-By: /usr/share/osmocom-keyring/osmocom.asc\n' "$OSMO_FEED_URL" > "$OSMO_SOURCES"
  log_ok "Repository now uses osmocom-keyring (automatic key renewal)"
fi

# ============================================================================
step "11/14 OsmoTRX for the USRP B210"
# ============================================================================
if [[ $TRX_MODE == pkg ]]; then
  TRX_BIN=$(command -v osmo-trx-uhd) || die "osmo-trx-uhd binary missing"
else
  TRX_TAG=${TRX_VERSION#*:}; TRX_TAG=${TRX_TAG%%[-+~]*}
  TRX_STAMP="$OSMOLAB_STATE/osmo-trx-src.version"
  TRX_BIN=/usr/local/bin/osmo-trx-uhd
  if [[ -x $TRX_BIN && $(cat "$TRX_STAMP" 2>/dev/null) == "$TRX_TAG $UHD_LIB_REAL" ]]; then
    log_ok "osmo-trx-uhd $TRX_TAG already built against $UHD_LIB_REAL"
  else
    apt_install_guarded build-essential autoconf automake libtool pkg-config libosmocore-dev libfftw3-dev libtalloc-dev libusb-1.0-0-dev libboost-dev
    SRC=/opt/osmolab/src/osmo-trx
    mkdir -p /opt/osmolab/src
    [[ -d $SRC/.git ]] || run git clone "$OSMO_TRX_GIT" "$SRC"
    run git -C "$SRC" fetch --tags --force
    git -C "$SRC" rev-parse -q --verify "refs/tags/$TRX_TAG" >/dev/null || die "osmo-trx tag $TRX_TAG not found in $OSMO_TRX_GIT"
    run git -C "$SRC" checkout -f "refs/tags/$TRX_TAG"
    run git -C "$SRC" clean -fdx
    export PKG_CONFIG_PATH="$UHD_PREFIX/lib/pkgconfig:$UHD_PREFIX/lib/x86_64-linux-gnu/pkgconfig:${PKG_CONFIG_PATH:-}"
    pkg-config --exists uhd || die "uhd.pc not found under $UHD_PREFIX (needed to build osmo-trx against your UHD)"
    log_info "Building osmo-trx $TRX_TAG against UHD $(pkg-config --modversion uhd)"
    ( cd "$SRC" && autoreconf -fi && ./configure --prefix=/usr/local --with-uhd && make -j"$(nproc)" && make install ) \
      >"$OSMOLAB_LOG_DIR/osmo-trx-build.log" 2>&1 || { tail -40 "$OSMOLAB_LOG_DIR/osmo-trx-build.log"; die "osmo-trx build failed (log: $OSMOLAB_LOG_DIR/osmo-trx-build.log)"; }
    ldconfig
    echo "$TRX_TAG $UHD_LIB_REAL" > "$TRX_STAMP"
    log_ok "Built and installed $TRX_BIN"
  fi
fi
TRX_LINK=$(ldd "$TRX_BIN" | awk '/libuhd\.so/{print $3; exit}' | xargs -r readlink -f)
[[ $TRX_LINK == "$UHD_LIB_REAL" ]] || die "$TRX_BIN links $TRX_LINK, expected $UHD_LIB_REAL"
log_ok "$TRX_BIN uses your UHD library $TRX_LINK"

# ============================================================================
step "12/14 Generate configuration and systemd integration"
# ============================================================================
mkdir -p "$OSMO_CFG_DIR" "$OSMOLAB_PREFIX"/{bin,lib,templates} "$OSMO_STATE"
install -m 0755 "$SRC_DIR"/bin/osmolab-*.sh "$OSMOLAB_PREFIX/bin/"
install -m 0644 "$SRC_DIR/lib/common.sh" "$SRC_DIR/lib/osmo_vty.py" "$OSMOLAB_PREFIX/lib/"
install -m 0644 "$SRC_DIR"/templates/*.tmpl "$OSMOLAB_PREFIX/templates/"
for s in start stop diag; do ln -sfn "$OSMOLAB_PREFIX/bin/osmolab-$s.sh" "/usr/local/sbin/osmolab-$s"; done

export LAB_MCC LAB_MNC LAB_NET_SHORT LAB_NET_LONG LAB_BAND LAB_ARFCN LAB_LAC LAB_CI LAB_BSIC \
       LAB_MAX_POWER_RED LAB_APN LAB_UE_POOL LAB_TUN_CIDR LAB_UE_DNS
export LAB_TRX_DEV_ARGS="type=b200"
[[ -n $B210_SERIAL ]] && LAB_TRX_DEV_ARGS="serial=$B210_SERIAL"
if [[ $LAB_GSMTAP == 1 ]]; then
  LAB_GSMTAP_BLOCK=$' gsmtap-remote-host 127.0.0.1\n gsmtap-sapi bcch\n gsmtap-sapi ccch\n gsmtap-sapi sdcch'
else
  LAB_GSMTAP_BLOCK=' ! GSMTAP disabled (LAB_GSMTAP=0)'
fi
export LAB_GSMTAP_BLOCK
# Access-control blocks (see LAB_OPEN_ACCESS in lab.conf).
if [[ $LAB_OPEN_ACCESS == 1 ]]; then
  LAB_MSC_AUTH=optional
  LAB_MSC_A5=0                       # no keys -> no ciphering possible
  LAB_HLR_COD_BLOCK=' subscriber-create-on-demand 10 cs+ps'  # auto-assign a random 10-digit MSISDN
  LAB_SGSN_AUTH_BLOCK=' auth-policy accept-all'
else
  LAB_MSC_AUTH=required
  LAB_MSC_A5='0 1 3'
  LAB_HLR_COD_BLOCK=' ! subscriber-create-on-demand disabled (LAB_OPEN_ACCESS=0)'
  LAB_SGSN_AUTH_BLOCK=$' auth-policy remote\n authentication required'
fi
export LAB_MSC_AUTH LAB_MSC_A5 LAB_HLR_COD_BLOCK LAB_SGSN_AUTH_BLOCK
VARS='${LAB_MCC} ${LAB_MNC} ${LAB_NET_SHORT} ${LAB_NET_LONG} ${LAB_BAND} ${LAB_ARFCN} ${LAB_LAC} ${LAB_CI} ${LAB_BSIC} ${LAB_MAX_POWER_RED} ${LAB_APN} ${LAB_UE_POOL} ${LAB_TUN_CIDR} ${LAB_UE_DNS} ${LAB_TRX_DEV_ARGS} ${LAB_GSMTAP_BLOCK} ${LAB_MSC_AUTH} ${LAB_MSC_A5} ${LAB_HLR_COD_BLOCK} ${LAB_SGSN_AUTH_BLOCK}'
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  tmpl="$SRC_DIR/templates/$u.cfg.tmpl"; out="$OSMO_CFG_DIR/$u.cfg"
  tmp=$(mktemp)
  envsubst "$VARS" <"$tmpl" >"$tmp"
  grep -q '\${' "$tmp" && die "Unresolved variable in $tmpl"
  if ! cmp -s "$tmp" "$out" 2>/dev/null; then
    [[ -e $out ]] && cp -a "$out" "$out.bak-$(date +%Y%m%d%H%M%S)"
    install -m 0644 "$tmp" "$out"; log_ok "Wrote $out"
  fi
  rm -f "$tmp"
done

run systemctl daemon-reload
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  [[ $u == osmo-trx-uhd && $TRX_MODE == source ]] && continue
  systemctl cat "$u.service" >/dev/null 2>&1 || die "Package unit $u.service not found"
done
if [[ $TRX_MODE == source ]]; then
  cat > /etc/systemd/system/osmo-trx-uhd.service <<EOF
[Unit]
Description=Osmocom SDR transceiver for USRP (osmolab source build)
After=network-online.target

[Service]
Type=simple
Environment=HOME=/root
ExecStart=$TRX_BIN -C $OSMO_CFG_DIR/osmo-trx-uhd.cfg
LimitRTPRIO=99

[Install]
WantedBy=multi-user.target
EOF
fi
dropin() { # unit execstart [extra lines]
  local u=$1 exec=$2 extra=${3:-} d="/etc/systemd/system/$1.service.d" f
  mkdir -p "$d"; f="$d/50-osmolab.conf"
  local body
  body=$(printf '# managed by osmolab install.sh\n[Unit]\nStartLimitIntervalSec=0\n\n[Service]\nExecStart=\nExecStart=%s\nRestart=no\n%s\n' "$exec" "$extra")
  [[ $(cat "$f" 2>/dev/null) == "$body" ]] || { printf '%s\n' "$body" > "$f"; log_ok "systemd drop-in $f"; }
}
B() { command -v "$1" || die "binary $1 missing"; }
dropin osmo-stp     "$(B osmo-stp) -c $OSMO_CFG_DIR/osmo-stp.cfg"
dropin osmo-hlr     "$(B osmo-hlr) -c $OSMO_CFG_DIR/osmo-hlr.cfg -l $HLR_DB"
dropin osmo-mgw     "$(B osmo-mgw) -c $OSMO_CFG_DIR/osmo-mgw.cfg"
dropin osmo-msc     "$(B osmo-msc) -c $OSMO_CFG_DIR/osmo-msc.cfg"
dropin osmo-ggsn    "$(B osmo-ggsn) -c $OSMO_CFG_DIR/osmo-ggsn.cfg"
dropin osmo-sgsn    "$(B osmo-sgsn) -c $OSMO_CFG_DIR/osmo-sgsn.cfg"
dropin osmo-bsc     "$(B osmo-bsc) -c $OSMO_CFG_DIR/osmo-bsc.cfg"
[[ $TRX_MODE == pkg ]] && dropin osmo-trx-uhd "$TRX_BIN -C $OSMO_CFG_DIR/osmo-trx-uhd.cfg" "LimitRTPRIO=99"
dropin osmo-bts-trx "$(B osmo-bts-trx) -c $OSMO_CFG_DIR/osmo-bts-trx.cfg" "LimitRTPRIO=99"
dropin osmo-pcu     "$(B osmo-pcu) -c $OSMO_CFG_DIR/osmo-pcu.cfg"
run systemctl daemon-reload

BTS_USER=$(unit_user osmo-bts-trx); PCU_USER=$(unit_user osmo-pcu)
[[ $BTS_USER == "$PCU_USER" ]] || die "osmo-bts-trx runs as $BTS_USER but osmo-pcu as $PCU_USER; the PCU socket needs the same user."
printf 'd %s 0755 %s root -\n' "$PCU_SOCK_DIR" "$BTS_USER" > /etc/tmpfiles.d/osmolab.conf
run systemd-tmpfiles --create /etc/tmpfiles.d/osmolab.conf
own() { # unit path
  local usr; usr=$(unit_user "$1")
  if id -u "$usr" >/dev/null 2>&1; then chown "$usr" "$2"
  else log_warn "$1 runs as '$usr' (not a static user): ownership of $2 left to systemd"; fi
}
for pair in "osmo-sgsn:$OSMO_STATE/osmo-sgsn" "osmo-ggsn:$OSMO_STATE/osmo-ggsn"; do
  u=${pair%%:*}; d=${pair#*:}; mkdir -p "$d"; own "$u" "$d"
done
own osmo-hlr "$OSMO_STATE"
if [[ -e $HLR_DB ]]; then own osmo-hlr "$HLR_DB"; fi

# RF must never come up by itself at boot: all units disabled, started only by osmolab-start.
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  systemctl is-active --quiet "$u" && run systemctl stop "$u"
  systemctl is-enabled --quiet "$u" 2>/dev/null && run systemctl disable "$u"
  systemctl reset-failed "$u" 2>/dev/null || true
done
log_ok "All lab services installed and disabled at boot (start with: sudo osmolab-start)"

cat > "$OSMOLAB_STATE/install.env" <<EOF
# written by install.sh $(date -Is)
UHD_MODE=$UHD_MODE
UHD_PKG=$UHD_PKG
UHD_LIB=$UHD_LIB_REAL
TRX_MODE=$TRX_MODE
TRX_BIN=$TRX_BIN
B210_SERIAL=$B210_SERIAL
EOF

# ============================================================================
step "13/14 Verify installed components"
# ============================================================================
for c in "${COMPONENTS[@]}"; do
  u=${c%%|*}
  bin=$(systemctl show -p ExecStart --value "$u" | grep -o 'path=[^ ;]*' | tail -1 | cut -d= -f2)
  [[ -x $bin ]] || die "$u: ExecStart binary '$bin' not executable"
  [[ -r $OSMO_CFG_DIR/$u.cfg ]] || die "$u: config missing"
  ver=
  [[ $u != osmo-trx-uhd ]] && ver=$(timeout 5 "$bin" --version 2>&1 | grep -m1 -Eo '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' || true)
  missing=$(ldd "$bin" | grep 'not found' || true)
  [[ -z $missing ]] || die "$u has unresolved libraries: $missing"
  log_ok "$u ${ver:-?} -> $bin"
done

# ============================================================================
step "14/14 Start-up and integration test"
# ============================================================================
if (( SKIP_START_TEST )); then
  log_warn "Start-up test skipped (--skip-start-test). Run: sudo osmolab-start"
else
  START_ARGS=(--from-installer)
  if (( FORCE_NO_RF )) || [[ $LAB_RF_TEST_ON_INSTALL != 1 ]] || (( ! B210_FOUND )); then
    START_ARGS+=(--core-only)
    log_warn "Testing the core network only (no RF): $( (( B210_FOUND )) && echo 'disabled by option/lab.conf' || echo 'B210 not detected')"
  fi
  TEST_RC=0
  "$OSMOLAB_PREFIX/bin/osmolab-start.sh" "${START_ARGS[@]}" || TEST_RC=$?
  "$OSMOLAB_PREFIX/bin/osmolab-stop.sh" || log_warn "Stop after test reported problems"
  if (( TEST_RC != 0 )); then
    log_err "Integration test FAILED. Diagnostics: sudo osmolab-diag"
    exit 1
  fi
fi

touch "$OSMOLAB_STATE/installed"
step "Installation complete"
cat <<EOF
  Start network : sudo osmolab-start        (RF on, all checks)
  Stop network  : sudo osmolab-stop
  Diagnostics   : sudo osmolab-diag [--capture 60]
  Lab settings  : $OSMOLAB_ETC/lab.conf      (then re-run install.sh)
  Test SIMs     : $OSMOLAB_ETC/subscribers.csv (applied at every start)
  Install log   : $LOG
EOF
