#!/bin/bash
# =============================================================================
# tests/service-smoke.sh -- the real ntpd-rs under a real systemd, with the
# drop-ins install_and_enforce_ntpd-rs.sh writes.
#
# The other tests use a stub systemctl. This one shows that ntpd-rs starts in
# the sandbox, serves NTP, can still set the clock, and that the intercept
# commands of the unit (which run outside the sandbox) work.
#
# Usage: sudo tests/service-smoke.sh --modify-this-system
# Installs ntpd-rs and stops this machine's time sync: only for a throwaway VM.
# =============================================================================
# shellcheck disable=SC2016,SC2034
set -uo pipefail

[ "${1:-}" = "--modify-this-system" ] || { sed -n '3,14s/^# \{0,1\}//p' "$0"; exit 2; }

# Uses plain dpkg, which must never happen on a Firewalla (see run_apt in the installer).
if [ -e /home/pi/.firewalla ] || [ -e /home/pi/firewalla ]; then
    echo "This is a Firewalla: not running here." >&2
    exit 2
fi

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FAILED=0
check() {  # check "name" command...
    local name="$1"
    shift
    if "$@"; then printf '  ok    %s\n' "$name"; else printf '  FAIL  %s\n' "$name"; FAILED=1; fi
}

# shellcheck source=install_and_enforce_ntpd-rs.sh
source "${REPO_DIR}/install_and_enforce_ntpd-rs.sh"
set +e
LOG_FILE=/tmp/service-smoke.log
DEB_BASE=/tmp
NTPD_RS_DEB_SHA256=""
mkdir -p "$STATE_DIR" "$NTPD_CONFIG_DIR"
ensure_work_dir
trap 'rm -rf -- "$WORK_DIR"' EXIT

deb="${WORK_DIR}/ntpd-rs.deb"
url="$(official_package_url "$DEFAULT_NTPD_RS_VERSION")"
# apt, not dpkg: like the installer, it removes the time service the package conflicts with (GitHub's
# runners come with chrony).
download_file "$url" "$deb" && verify_package "$deb" "$url" \
    && apt-get install -y -qq --no-install-recommends "$deb" >/dev/null || exit 1
NTPD_SERVICE="$(find_ntpd_service_name)"

cat > "$NTPD_CONFIG" <<EOF
[observability]
observation-path = "/run/ntpd-rs/observe"
[[source]]
mode = "nts"
address = "time.cloudflare.com"
[[source]]
mode = "nts"
address = "ptbtime1.ptb.de"
[[source]]
mode = "nts"
address = "sth1.nts.netnod.se"
[[server]]
listen = "127.0.0.1:123"
EOF
nat_payload "-i nosuchif0 -p udp --dport 123 -j REDIRECT --to-ports 123" > "$INTERCEPT_V4_FILE"
cp "$INTERCEPT_V4_FILE" "$INTERCEPT_V6_FILE"

chain_rules() { "$IPTABLES" -w 5 -t nat -S "$NAT_CHAIN" 2>/dev/null | grep -c '^-A'; }
main_pid() { $SYSTEMCTL show -p MainPID --value "$NTPD_SERVICE"; }
proc_status() { awk -v k="$1:" '$1 == k { print $2 }' "/proc/$(main_pid)/status"; }
# Asks 127.0.0.1:123 the time; true if a well-formed NTP server answer comes back.
ntp_answers() {
    python3 - <<'EOF'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(5)
s.sendto(b'\x23' + bytes(47), ('127.0.0.1', 123))
sys.exit(0 if len(a := s.recv(512)) >= 48 and a[0] & 7 == 4 else 1)
EOF
}

apply_unit_override
check "sandbox drop-in written" [ -f "${SYSTEMD_DIR}/${NTPD_SERVICE}.service.d/10-sandbox.conf" ]
check "systemd knows every setting in it" \
    eval '! systemd-analyze verify "${NTPD_SERVICE}.service" 2>&1 | grep -i "sandbox.conf"'
$SYSTEMCTL restart "$NTPD_SERVICE"
sleep 3
check "ntpd-rs runs in the sandbox" $SYSTEMCTL is-active --quiet "$NTPD_SERVICE"
check "it can't gain privileges" [ "$(proc_status NoNewPrivs)" = 1 ]
# CAP_NET_BIND_SERVICE (10) and CAP_SYS_TIME (25)
check "it can set the clock and use port 123, nothing else" [ "$(proc_status CapBnd)" = 0000000002000400 ]
check "it still holds both" [ "$(proc_status CapEff)" = 0000000002000400 ]
check "ntp-ctl reads its state" timeout "$NTP_CTL_TIMEOUT" "$(ntp_ctl_bin)" status
check "it answers NTP clients" ntp_answers
check "the unit turned the intercept on" [ "$(chain_rules)" = 1 ]

# Same sandbox, a call that needs CAP_SYS_TIME: sets the frequency to what it is.
mapfile -t props < <(render_sandbox | grep -E '^[A-Z][A-Za-z]+=')
check "the clock can be set from inside it" systemd-run --quiet --wait --pipe -p User=ntpd-rs \
    -p "AmbientCapabilities=CAP_SYS_TIME CAP_NET_BIND_SERVICE" "${props[@]/#/--property=}" \
    python3 -c 'import time; time.clock_settime(time.CLOCK_REALTIME, time.time())'

echo "--- waiting up to 60 s for the first sync (needs UDP 123 to the internet; not a failure without) ---"
for _ in $(seq 1 12); do
    [ "$(current_stratum)" = 16 ] || break
    sleep 5
done
"$(ntp_ctl_bin)" status | head -n 14

$SYSTEMCTL stop "$NTPD_SERVICE"
check "the intercept is off once ntpd-rs stops" [ "$(chain_rules)" = 0 ]

[ "$FAILED" -eq 0 ] || { journalctl -u "$NTPD_SERVICE" --no-pager | tail -n 40; exit 1; }
echo "all checks passed"
