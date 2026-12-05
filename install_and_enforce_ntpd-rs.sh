#!/bin/bash
# =============================================================================
# install_and_enforce_ntpd-rs.sh
#
# Installs ntpd-rs 1.x on a Firewalla, syncs it to the NTS servers listed in
# ~/.firewalla/config/ntpd-rs.env, serves NTP on every LAN interface and transparently
# intercepts LAN NTP traffic (UDP 123, IPv4 and IPv6) to that local server.
#
# Meant to live in /home/pi/.firewalla/config/post_main.d/. Firewalla runs that
# directory at boot and every time its services restart, so every step below is
# idempotent: re-running only changes what is out of date.
#
# Modes:
#   (default)          install/upgrade if needed, apply config, enforce rules
#   --update-config    re-apply ntpd-rs.env without touching the package
#   --rollback         undo everything and hand time sync back to the OS
# =============================================================================
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
    exec sudo "$0" "$@"
fi

# ─────────────────── CONSTANTS ──────────────────────
SCRIPT_PATH="$(realpath "$0")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"

# Firewalla reverts changes to the base OS (including /etc) at every reboot;
# only /home/pi and packages installed via apt-get.sh persist. Anything the
# script must still have at boot therefore lives under CONFIG_HOME.
CONFIG_HOME="/home/pi/.firewalla/config"
ENV_FILE="${CONFIG_HOME}/ntpd-rs.env"
LEGACY_ENV_FILE="/etc/ntpd-rs.env"
LEGACY_URL_FILE="${CONFIG_HOME}/ntpd-rs-url.conf"
LEGACY_ETC_URL_FILE="/etc/ntpd-rs-url.conf"
INSTALLED_URL_FILE="${CONFIG_HOME}/ntpd-rs-installed-url"
LEGACY_IFACE_FILE="/etc/ntpd-rs-interface.conf"
HOSTS_FILE="/etc/hosts"
NTPD_CONFIG_DIR="/etc/ntpd-rs"
NTPD_CONFIG="${NTPD_CONFIG_DIR}/ntp.toml"
APT_PIN_FILE="/etc/apt/preferences.d/block-ntp"
SYSTEMD_DIR="/etc/systemd/system"
STATE_DIR="/var/lib/ntpd-rs"
RESTART_COUNTER_FILE="${STATE_DIR}/restart_counter"
LEGACY_HEALTH_FILE="${STATE_DIR}/last_health"
LOCK_FILE="${STATE_DIR}/installer.lock"
LOG_DIR="/log"
LOG_FILE="${LOG_DIR}/ntpd-rs-installer.log"
LEGACY_DEB_FILE="${LOG_DIR}/ntpd-rs_latest.deb"
POST_MAIN_DIR="${CONFIG_HOME}/post_main.d"
APT_GET_WRAPPER="/home/pi/firewalla/scripts/apt-get.sh"
TMP_BASE="/tmp"

SYSTEMCTL="/usr/bin/systemctl"
IPTABLES="/sbin/iptables"
IP6TABLES="/sbin/ip6tables"
IP="/sbin/ip"

NAT_CHAIN="NTPD_RS_INTERCEPT"
HOSTS_BEGIN="# BEGIN NTPD-RS HOSTS"
HOSTS_END="# END NTPD-RS HOSTS"
DEFAULT_NTPD_RS_VERSION="1.9.0"
UPSTREAM_RELEASES="https://github.com/pendulum-project/ntpd-rs/releases/download"
MAX_RESTARTS=3
# Stratum 16 right after a (re)start is normal; only call it a failure after this long.
SYNC_GRACE_SECONDS=900
# Interactive runs only: how long to wait for the first sync before printing status.
STATUS_WAIT_SECONDS=120
STATUS_POLL_SECONDS=5
# --verify-sources: per-connection timeout and the exit code for "problems found".
VERIFY_TIMEOUT=8
NTS_KE_PORT=4460
EXIT_SOURCES_NEED_FIX=3

COMPETING_SERVICES=(ntp ntpdate systemd-timesyncd ntp-systemd-netif chrony chronyd ntpsec)
PURGE_PACKAGES=(chrony ntpsec ntp ntpdate)

# ─────────────────── RUNTIME STATE ──────────────────────
INTERACTIVE=0
[ -t 0 ] && INTERACTIVE=1
WORK_DIR=""
NTPD_SERVICE=""
CONFIG_CHANGED=0          # set by apply_* when a file the daemon reads changed
WRITE_CHANGED=0           # set by write_if_changed
LAN_IFACES=()             # interfaces we serve + intercept on
LAN_V4_ADDRS=()           # every IPv4 address on those interfaces
declare -A LAN_V6_TARGET  # iface -> IPv6 address we listen on / DNAT to

mkdir -p "$LOG_DIR" "$STATE_DIR"

# ─────────────────── LOGGING / CLEANUP ──────────────────────
# Logs go to stderr (never stdout) so they can't leak into $(...) captures.
log() {
    local msg
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    printf '%s\n' "$msg" >&2
    printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

die() {
    log "ERROR: $*"
    exit 1
}

cleanup() {
    local exit_code=$?
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    if [ "$exit_code" -ne 0 ] && [ "$exit_code" -ne "$EXIT_SOURCES_NEED_FIX" ]; then
        log "Script exited with error code ${exit_code}."
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
    cat <<EOF
Usage: sudo ${SCRIPT_PATH} [--update-config | --verify-sources [--fix] | --rollback] [https-url-to-ntpd-rs-deb]

  (no options)      Install ntpd-rs if needed, apply ${ENV_FILE}, enforce NTP intercept.
                    The package comes from NTPD_RS_VERSION / NTPD_RS_DEB_URL in ${ENV_FILE};
                    a URL given on the command line overrides it for this run only.
  --update-config   Re-apply ${ENV_FILE} (hosts pins, ntp.toml, intercept rules) without
                    touching the installed package; restarts ntpd-rs only if something changed.
  --verify-sources  Check every NTS server in ${ENV_FILE}: look up its name via
                    NTPD_RS_VERIFY_RESOLVER and test an NTS key exchange (TLS + ntske/1, certificate
                    valid for the name) on the pinned IP. Reports OK / STALE / DEAD; exits ${EXIT_SOURCES_NEED_FIX}
                    if anything needs fixing. Changes nothing.
  --verify-sources --fix
                    Same check, then back up ${ENV_FILE}, replace stale IPs, comment out
                    dead servers, and apply the result (like --update-config).
  --rollback        Emergency revert: stop ntpd-rs, remove intercept rules, hosts pins and
                    apt pin, restore systemd-timesyncd, and disable this script in post_main.d.
  -h, --help        Show this help.

Only ntpd-rs 1.x is supported. ntpd-rs 2.x (renamed "Statime") uses an incompatible
configuration format and is refused.

Place this script in ${POST_MAIN_DIR} so Firewalla re-runs it at boot and
whenever its services restart.
EOF
}

# ─────────────────── SMALL HELPERS ──────────────────────
# Write $2 (a temp file) to $1 only if the content differs. Sets WRITE_CHANGED.
write_if_changed() {
    local target="$1" tmp="$2" mode="$3"
    WRITE_CHANGED=0
    if [ -f "$target" ] && cmp -s "$tmp" "$target"; then
        return 0
    fi
    mkdir -p "$(dirname "$target")"
    cat "$tmp" > "$target"
    chmod "$mode" "$target"
    WRITE_CHANGED=1
}

ensure_work_dir() {
    if [ -z "$WORK_DIR" ]; then
        WORK_DIR="$(mktemp -d "${TMP_BASE}/ntpd-rs-installer.XXXXXX")"
        # Readable by apt's _apt sandbox user when installing a local .deb.
        chmod 755 "$WORK_DIR"
    fi
}

find_ntpd_service_name() {
    if $SYSTEMCTL cat ntpd-rsd.service &>/dev/null; then
        echo "ntpd-rsd"
    else
        echo "ntpd-rs"
    fi
}

package_installed() {
    [ "$(dpkg-query -W -f='${Status}' ntpd-rs 2>/dev/null || true)" = "install ok installed" ]
}

installed_version() {
    dpkg-query -W -f='${Version}' ntpd-rs 2>/dev/null || true
}

ntp_ctl_bin() {
    local bin
    bin="$(command -v ntp-ctl 2>/dev/null || true)"
    if [ -z "$bin" ]; then
        bin="$(dpkg -L ntpd-rs 2>/dev/null | grep 'bin/ntp-ctl$' | head -n1 || true)"
    fi
    if [ -n "$bin" ] && [ -x "$bin" ]; then
        echo "$bin"
    fi
}

# ─────────────────── ENV FILE ──────────────────────
load_env() {
    if [ ! -f "$ENV_FILE" ] && [ -f "$LEGACY_ENV_FILE" ]; then
        log "WARNING: using $LEGACY_ENV_FILE, which Firewalla deletes at reboot. Move it: sudo mv $LEGACY_ENV_FILE $ENV_FILE"
        ENV_FILE="$LEGACY_ENV_FILE"
    fi
    [ -f "$ENV_FILE" ] || die "$ENV_FILE not found. Download ntpd-rs.env from the repo to $ENV_FILE first."

    local owner perms
    owner="$(stat -c '%u' "$ENV_FILE")"
    perms="$(stat -c '%a' "$ENV_FILE")"
    [ "$owner" = "0" ] || die "$ENV_FILE is not owned by root. Refusing to source it."
    # It is sourced by a root script: group/world-writable would be a root escalation.
    if (( (8#$perms & 8#022) != 0 )); then
        die "$ENV_FILE is group/world-writable (mode $perms). Run: chmod 644 $ENV_FILE"
    fi

    # shellcheck source=ntpd-rs.env
    source "$ENV_FILE"

    if ! declare -p NTPD_RS_NTS_SERVERS &>/dev/null || [ "${#NTPD_RS_NTS_SERVERS[@]}" -eq 0 ]; then
        die "NTPD_RS_NTS_SERVERS is missing or empty in $ENV_FILE."
    fi

    local entry host addr
    for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
        host="${entry%%:*}"
        addr="${entry#*:}"
        # Values end up in ntp.toml and /etc/hosts, so keep them strictly shaped.
        if [[ "$entry" != *:* ]] || [[ ! "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
           || [[ ! "$addr" =~ ^[0-9A-Fa-f.:]+$ ]]; then
            die "Malformed NTPD_RS_NTS_SERVERS entry '$entry' (expected hostname:ip)."
        fi
    done

    : "${NTPD_RS_OBSERVATION_PATH:=/run/ntpd-rs/observe}"
    [[ "$NTPD_RS_OBSERVATION_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]] \
        || die "NTPD_RS_OBSERVATION_PATH must be an absolute path (got '$NTPD_RS_OBSERVATION_PATH')."

    : "${NTPD_RS_VERSION:=}"
    : "${NTPD_RS_DEB_URL:=}"
    : "${NTPD_RS_DEB_SHA256:=}"
    : "${NTPD_RS_VERIFY_RESOLVER:=1.1.1.1}"
    [[ "$NTPD_RS_VERIFY_RESOLVER" =~ ^[0-9A-Fa-f.:]+$ ]] \
        || die "NTPD_RS_VERIFY_RESOLVER must be an IP address (got '$NTPD_RS_VERIFY_RESOLVER')."
    if [ -n "$NTPD_RS_DEB_SHA256" ] && [[ ! "$NTPD_RS_DEB_SHA256" =~ ^[0-9A-Fa-f]{64}$ ]]; then
        die "NTPD_RS_DEB_SHA256 is not a 64-character hex SHA256."
    fi
}

# ─────────────────── NETWORK DISCOVERY ──────────────────────
is_excluded_iface() {
    local iface="$1" wan_ifaces="$2"
    case "$iface" in
        docker*|br-*|virbr*|lxc*|lxdbr*|cni*|podman*|veth*) return 0 ;;
    esac
    [[ "$iface" =~ (wan|ppp|tun|wg|vpn) ]] && return 0
    [[ " $wan_ifaces " == *" $iface "* ]] && return 0
    return 1
}

has_ipv4() {
    $IP -4 -o addr show dev "$1" 2>/dev/null | grep -q ' inet '
}

# Populates LAN_IFACES, LAN_V4_ADDRS and LAN_V6_TARGET.
discover_network() {
    local wan_ifaces iface addr v6
    wan_ifaces="$($IP -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u | tr '\n' ' ')"

    LAN_IFACES=()
    for iface in $($IP -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1); do
        if ! is_excluded_iface "$iface" "$wan_ifaces" && has_ipv4 "$iface"; then
            LAN_IFACES+=("$iface")
        fi
    done
    if [ "${#LAN_IFACES[@]}" -eq 0 ]; then
        for iface in $($IP -o link show 2>/dev/null | awk -F': ' '$2 ~ /^(eth|en|wl)/ {print $2}' | cut -d'@' -f1); do
            if ! is_excluded_iface "$iface" "$wan_ifaces" && has_ipv4 "$iface"; then
                LAN_IFACES+=("$iface")
            fi
        done
    fi
    [ "${#LAN_IFACES[@]}" -gt 0 ] || die "No LAN interfaces detected. Cannot configure ntpd-rs."

    LAN_V4_ADDRS=()
    LAN_V6_TARGET=()
    for iface in "${LAN_IFACES[@]}"; do
        while read -r addr; do
            [ -n "$addr" ] && LAN_V4_ADDRS+=("$addr")
        done < <($IP -4 -o addr show dev "$iface" | awk '{print $4}' | cut -d'/' -f1)

        # Prefer a stable ULA (fc00::/7) over a delegated global prefix.
        v6="$($IP -6 -o addr show dev "$iface" scope global -tentative -deprecated 2>/dev/null \
              | awk '{print $4}' | cut -d'/' -f1 \
              | awk 'tolower($0) ~ /^f[cd]/ {ula = ula ? ula : $0} !first {first = $0} END {print (ula ? ula : first)}')"
        if [ -n "$v6" ]; then
            LAN_V6_TARGET["$iface"]="$v6"
        fi
    done

    log "LAN interfaces: ${LAN_IFACES[*]}"
    log "IPv4 listen addresses: ${LAN_V4_ADDRS[*]}"
    for iface in "${LAN_IFACES[@]}"; do
        if [ -n "${LAN_V6_TARGET[$iface]:-}" ]; then
            log "IPv6 listen address on ${iface}: ${LAN_V6_TARGET[$iface]}"
        fi
    done
}

# ─────────────────── COMPETING SERVICES ──────────────────────
neutralize_conflicts() {
    log "Neutralizing competing NTP services..."
    ensure_work_dir
    cat > "${WORK_DIR}/block-ntp" <<'EOF'
Package: ntp ntpdate systemd-timesyncd chrony ntpsec
Pin: release *
Pin-Priority: -1
EOF
    write_if_changed "$APT_PIN_FILE" "${WORK_DIR}/block-ntp" 644

    # Masking (plus the apt pin above) is what actually keeps these services
    # off; purging below is cleanup on top of it.
    local svc pkg
    for svc in "${COMPETING_SERVICES[@]}"; do
        $SYSTEMCTL stop "${svc}.service" 2>/dev/null || true
        $SYSTEMCTL disable "${svc}.service" 2>/dev/null || true
        $SYSTEMCTL mask "${svc}.service" 2>/dev/null || true
    done

    # Only packages that are really installed: leftover config files
    # ("rc" state) can't run anything. One call for all of them, because
    # Firewalla's apt-get.sh runs `apt-get update` on every invocation.
    local -a to_purge=()
    for pkg in "${PURGE_PACKAGES[@]}"; do
        if pkg_present "$pkg"; then
            to_purge+=("$pkg")
        fi
    done
    [ "${#to_purge[@]}" -gt 0 ] || return 0

    log "Purging: ${to_purge[*]}..."
    # apt-get.sh can exit non-zero even when apt succeeded, so judge the
    # result by what dpkg reports afterwards, not by the exit code.
    run_apt purge -y "${to_purge[@]}" || true
    for pkg in "${to_purge[@]}"; do
        if pkg_present "$pkg"; then
            log "WARNING: $pkg is still installed (its service stays masked and apt-pinned)."
        else
            log "Purged $pkg."
        fi
    done
}

# True if a package's files are on disk (installed, or marked for removal but
# not yet removed). Packages with only leftover config files don't count.
pkg_present() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" installed" ]]
}

run_apt() {
    if [ -x "$APT_GET_WRAPPER" ]; then
        DEBIAN_FRONTEND=noninteractive "$APT_GET_WRAPPER" "$@"
    else
        DEBIAN_FRONTEND=noninteractive apt-get "$@"
    fi
}

# ─────────────────── PACKAGE ──────────────────────
official_package_url() {
    local version="$1" arch
    [[ "$version" =~ ^1\.[0-9]+\.[0-9]+$ ]] \
        || die "NTPD_RS_VERSION='$version' is not a 1.x release. ntpd-rs 2.x (Statime) is not supported."
    arch="$(dpkg --print-architecture)"
    echo "${UPSTREAM_RELEASES}/v${version}/ntpd-rs_${version}-1_${arch}.deb"
}

# Precedence: command-line URL > NTPD_RS_DEB_URL > NTPD_RS_VERSION >
# legacy ntpd-rs-url.conf (old installs) > built-in default version.
resolve_package_url() {
    local cli_url="$1"
    if [ -n "$cli_url" ]; then
        echo "$cli_url"
    elif [ -n "$NTPD_RS_DEB_URL" ]; then
        echo "$NTPD_RS_DEB_URL"
    elif [ -n "$NTPD_RS_VERSION" ]; then
        official_package_url "$NTPD_RS_VERSION"
    elif [ -s "$LEGACY_URL_FILE" ]; then
        log "Using legacy $LEGACY_URL_FILE; set NTPD_RS_VERSION in $ENV_FILE instead."
        head -n1 "$LEGACY_URL_FILE"
    elif [ -s "$LEGACY_ETC_URL_FILE" ]; then
        log "Using legacy $LEGACY_ETC_URL_FILE; set NTPD_RS_VERSION in $ENV_FILE instead."
        head -n1 "$LEGACY_ETC_URL_FILE"
    else
        official_package_url "$DEFAULT_NTPD_RS_VERSION"
    fi
}

validate_url() {
    [[ "$1" =~ ^https://[^[:space:]]+\.deb$ ]] || die "Package URL must be an https:// link to a .deb (got '$1')."
}

download_file() {
    local url="$1" dest="$2"
    if command -v curl &>/dev/null; then
        curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 15 -o "$dest" "$url"
    elif command -v wget &>/dev/null; then
        wget -q --tries=3 --timeout=15 -O "$dest" "$url"
    else
        log "ERROR: Neither curl nor wget is available."
        return 1
    fi
}

# Checks package name, 1.x version and SHA256. Returns non-zero on any failure.
verify_package() {
    local deb="$1" url="$2" pkg version actual expected=""
    pkg="$(dpkg-deb -f "$deb" Package 2>/dev/null || true)"
    version="$(dpkg-deb -f "$deb" Version 2>/dev/null || true)"
    if [ "$pkg" != "ntpd-rs" ]; then
        log "ERROR: downloaded file is not the ntpd-rs package (Package: '${pkg}')."
        return 1
    fi
    if [[ "$version" != 1.* ]]; then
        log "ERROR: ntpd-rs ${version} is not 1.x. 2.x (renamed Statime) uses an incompatible config format."
        return 1
    fi

    actual="$(sha256sum "$deb" | awk '{print $1}')"
    if [ -n "$NTPD_RS_DEB_SHA256" ]; then
        expected="${NTPD_RS_DEB_SHA256,,}"
    elif [[ "$url" == "${UPSTREAM_RELEASES}/"* ]]; then
        local sums="${WORK_DIR}/SHA256SUMS" name
        name="$(basename "$url")"
        if ! download_file "$(dirname "$url")/SHA256SUMS" "$sums"; then
            log "ERROR: could not download SHA256SUMS for this release."
            return 1
        fi
        expected="$(awk -v n="$name" '$2 == n || $2 == "*" n {print tolower($1); exit}' "$sums")"
        if [ -z "$expected" ]; then
            log "ERROR: $name is not listed in the release SHA256SUMS."
            return 1
        fi
    else
        log "WARNING: custom package URL and no NTPD_RS_DEB_SHA256 set; integrity not verified."
        return 0
    fi

    if [ "$actual" != "$expected" ]; then
        log "ERROR: SHA256 mismatch (expected ${expected}, got ${actual})."
        return 1
    fi
    log "Verified ntpd-rs ${version} (sha256 ${actual})."
}

# Downloads, verifies and installs. Returns non-zero (never exits) on failure.
install_package() {
    local url="$1" deb attempt want_version
    ensure_work_dir
    deb="${WORK_DIR}/$(basename "$url")"

    log "Downloading ntpd-rs from: ${url}"
    download_file "$url" "$deb" || { log "ERROR: download failed."; return 1; }
    chmod 644 "$deb"
    verify_package "$deb" "$url" || return 1

    want_version="$(dpkg-deb -f "$deb" Version)"
    for attempt in 1 2 3; do
        log "Install attempt ${attempt}/3..."
        # apt-get.sh can exit non-zero even when apt succeeded, so judge the
        # result by what dpkg reports afterwards, not by the exit code.
        run_apt -y -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confold \
            --allow-downgrades install "$deb" || true
        if package_installed && [ "$(installed_version)" = "$want_version" ]; then
            echo "$url" > "$INSTALLED_URL_FILE"
            log "ntpd-rs ${want_version} installed."
            return 0
        fi
        [ "$attempt" -lt 3 ] && sleep 10
    done
    log "ERROR: failed to install ntpd-rs."
    return 1
}

ensure_package() {
    local url="$1" current
    current="$(installed_version)"
    if package_installed && [[ "$current" == 1.* ]] \
       && [ "$(cat "$INSTALLED_URL_FILE" 2>/dev/null || true)" = "$url" ]; then
        log "ntpd-rs ${current} already installed from the configured URL."
        return 0
    fi
    if install_package "$url"; then
        return 0
    fi
    # A failed upgrade (e.g. WAN not up yet at boot) must not stop enforcement.
    if package_installed && [[ "$(installed_version)" == 1.* ]]; then
        log "WARNING: keeping installed ntpd-rs $(installed_version); will retry the package on the next run."
        return 0
    fi
    die "ntpd-rs is not installed and the package could not be installed."
}

# ─────────────────── CONFIG FILES ──────────────────────
strip_hosts_block() {
    # Removes our marked block. An unterminated block is left untouched rather
    # than deleting everything after the BEGIN marker.
    awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '
        $0 == b           { inblk = 1; buf = $0 ORS; next }
        inblk && $0 == e  { inblk = 0; buf = ""; next }
        inblk             { buf = buf $0 ORS; next }
                          { print }
        END               { if (inblk) printf "%s", buf }
    ' "$1"
}

apply_hosts_block() {
    local tmp="${WORK_DIR}/hosts" entry
    {
        strip_hosts_block "$HOSTS_FILE"
        echo "$HOSTS_BEGIN"
        for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
            printf '%-16s %s\n' "${entry#*:}" "${entry%%:*}"
        done
        echo "$HOSTS_END"
    } > "$tmp"
    write_if_changed "$HOSTS_FILE" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Updated pinned NTS server addresses in $HOSTS_FILE."
        CONFIG_CHANGED=1
    fi
}

render_ntp_config() {
    local entry addr iface
    echo "# ntpd-rs NTS configuration for Firewalla."
    echo "# Generated by ${SCRIPT_NAME} from ${ENV_FILE} -- edit that file, not this one."
    echo ""
    echo "[observability]"
    echo "observation-path = \"${NTPD_RS_OBSERVATION_PATH}\""
    echo ""
    for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
        echo "[[source]]"
        echo "mode = \"nts\""
        echo "address = \"${entry%%:*}\""
        echo ""
    done
    echo "# Serve NTP on every LAN address that intercepted traffic is sent to."
    for addr in "${LAN_V4_ADDRS[@]}"; do
        echo "[[server]]"
        echo "listen = \"${addr}:123\""
        echo ""
    done
    # Iterate LAN_IFACES (not the map's keys) so the output order is stable.
    for iface in "${LAN_IFACES[@]}"; do
        [ -n "${LAN_V6_TARGET[$iface]:-}" ] || continue
        echo "[[server]]"
        echo "listen = \"[${LAN_V6_TARGET[$iface]}]:123\""
        echo ""
    done
}

apply_ntp_config() {
    local tmp="${WORK_DIR}/ntp.toml" ctl
    render_ntp_config > "$tmp"
    ctl="$(ntp_ctl_bin)"
    if [ -n "$ctl" ] && ! "$ctl" validate --config "$tmp" >/dev/null 2>&1; then
        "$ctl" validate --config "$tmp" >&2 || true
        die "Generated ntp.toml failed 'ntp-ctl validate'; leaving $NTPD_CONFIG unchanged."
    fi
    write_if_changed "$NTPD_CONFIG" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Wrote $NTPD_CONFIG."
        CONFIG_CHANGED=1
    fi
}

apply_unit_override() {
    local dir="${SYSTEMD_DIR}/${NTPD_SERVICE}.service.d" tmp="${WORK_DIR}/override.conf"
    cat > "$tmp" <<'EOF'
[Unit]
Conflicts=chrony.service chronyd.service ntp.service ntpsec.service systemd-timesyncd.service

[Service]
RuntimeDirectory=ntpd-rs
# The upstream unit ships Restart=no; this script only runs at boot and on
# Firewalla service restarts, so let systemd recover crashes in between.
Restart=on-failure
RestartSec=10s
EOF
    write_if_changed "${dir}/override.conf" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Updated ${dir}/override.conf."
        $SYSTEMCTL daemon-reload
        CONFIG_CHANGED=1
    fi
}

# ─────────────────── INTERCEPT RULES ──────────────────────
# All rules live in our own nat chain, rebuilt on every run, so interface or
# address changes never leave stale rules behind.
remove_legacy_rules() {
    local tool="$1" line
    local -a args
    # Rules added by earlier versions of this script directly in PREROUTING.
    while read -r line; do
        read -r -a args <<< "${line/#-A /-D }"
        "$tool" -t nat "${args[@]}" >/dev/null 2>&1 || true
    done < <("$tool" -t nat -S PREROUTING 2>/dev/null \
             | grep -E '^-A PREROUTING -i [^ ]+ -p udp -m udp --dport 123 -j REDIRECT --to-ports 123$' || true)
}

reset_nat_chain() {
    local tool="$1"
    # Some iptables builds (Firewalla's included) echo the rule on stdout for
    # -C/-A/-N; discard it so it doesn't clutter the run output.
    "$tool" -t nat -N "$NAT_CHAIN" >/dev/null 2>&1 || true
    "$tool" -t nat -F "$NAT_CHAIN" >/dev/null
    "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1 \
        || "$tool" -t nat -A PREROUTING -j "$NAT_CHAIN" >/dev/null
}

apply_intercept_rules() {
    local iface
    remove_legacy_rules "$IPTABLES"
    reset_nat_chain "$IPTABLES"
    for iface in "${LAN_IFACES[@]}"; do
        log "IPv4 intercept on ${iface} -> local ntpd-rs"
        $IPTABLES -t nat -A "$NAT_CHAIN" -i "$iface" -p udp --dport 123 -j REDIRECT --to-ports 123 >/dev/null
    done

    if ! $IP6TABLES -t nat -S PREROUTING &>/dev/null; then
        log "WARNING: ip6tables nat table unavailable; IPv6 NTP is not intercepted."
        return 0
    fi
    remove_legacy_rules "$IP6TABLES"
    reset_nat_chain "$IP6TABLES"
    # IPv6 uses DNAT to the exact address ntpd-rs listens on: REDIRECT would
    # pick the interface's first address, which may not be one we bind.
    for iface in "${LAN_IFACES[@]}"; do
        [ -n "${LAN_V6_TARGET[$iface]:-}" ] || continue
        log "IPv6 intercept on ${iface} -> [${LAN_V6_TARGET[$iface]}]:123"
        $IP6TABLES -t nat -A "$NAT_CHAIN" -i "$iface" -p udp --dport 123 \
            -j DNAT --to-destination "[${LAN_V6_TARGET[$iface]}]:123" >/dev/null
    done
}

remove_intercept_rules() {
    local tool
    for tool in "$IPTABLES" "$IP6TABLES"; do
        remove_legacy_rules "$tool"
        while "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1; do
            "$tool" -t nat -D PREROUTING -j "$NAT_CHAIN" >/dev/null
        done
        "$tool" -t nat -F "$NAT_CHAIN" 2>/dev/null || true
        "$tool" -t nat -X "$NAT_CHAIN" 2>/dev/null || true
    done
}

# ─────────────────── HEALTH ──────────────────────
current_stratum() {
    local ctl
    ctl="$(ntp_ctl_bin)"
    [ -n "$ctl" ] || return 0
    "$ctl" --config "$NTPD_CONFIG" status 2>/dev/null | awk '$1 == "Stratum:" {print $2; exit}' || true
}

# Seconds since the service last entered the active state (0 if unknown).
service_age_seconds() {
    local since_us now
    since_us="$($SYSTEMCTL show -p ActiveEnterTimestampMonotonic --value "$NTPD_SERVICE" 2>/dev/null || echo 0)"
    now="$(awk '{print int($1)}' /proc/uptime)"
    if [[ "$since_us" =~ ^[0-9]+$ ]] && [ "$since_us" -gt 0 ]; then
        echo $(( now - since_us / 1000000 ))
    else
        echo 0
    fi
}

restart_counter() {
    case "$1" in
        get)       cat "$RESTART_COUNTER_FILE" 2>/dev/null || echo 0 ;;
        increment) echo $(( $(restart_counter get) + 1 )) > "$RESTART_COUNTER_FILE" ;;
        reset)     rm -f "$RESTART_COUNTER_FILE" ;;
    esac
}

restart_unhealthy_service() {
    local count
    count="$(restart_counter get)"
    if [ "$count" -ge "$MAX_RESTARTS" ]; then
        log "CRITICAL: $NTPD_SERVICE failed ${count} consecutive health checks; not restarting again." \
            "Investigate with 'journalctl -u $NTPD_SERVICE', then delete $RESTART_COUNTER_FILE."
        return 0
    fi
    restart_counter increment
    log "Restarting $NTPD_SERVICE (attempt $((count + 1))/${MAX_RESTARTS})..."
    $SYSTEMCTL restart "$NTPD_SERVICE" || log "ERROR: restart of $NTPD_SERVICE failed."
}

run_health_check() {
    local stratum age
    if ! $SYSTEMCTL is-active --quiet "$NTPD_SERVICE"; then
        log "WARNING: $NTPD_SERVICE is not running."
        restart_unhealthy_service
        return 0
    fi
    stratum="$(current_stratum)"
    if [[ ! "$stratum" =~ ^[0-9]+$ ]]; then
        log "WARNING: could not read stratum from ntp-ctl; skipping health check."
        return 0
    fi
    if [ "$stratum" -lt 16 ]; then
        log "Health check passed (stratum ${stratum})."
        restart_counter reset
        return 0
    fi
    age="$(service_age_seconds)"
    if [ "$age" -lt "$SYNC_GRACE_SECONDS" ]; then
        log "$NTPD_SERVICE is still synchronizing (stratum 16, running ${age}s)."
        return 0
    fi
    log "WARNING: $NTPD_SERVICE unsynchronized (stratum 16) after ${age}s."
    restart_unhealthy_service
}

# Interactive runs only. Right after a (re)start ntpd-rs reports stratum 16 with
# no sources for a while, so wait until it has synchronized (or give up after
# STATUS_WAIT_SECONDS) before printing the status.
wait_for_sync() {
    local waited=0 stratum
    while [ "$waited" -lt "$STATUS_WAIT_SECONDS" ]; do
        stratum="$(current_stratum)"
        if [[ "$stratum" =~ ^[0-9]+$ ]] && [ "$stratum" -lt 16 ]; then
            log "Synchronized (stratum ${stratum}) after ${waited}s."
            return 0
        fi
        if [ "$waited" -eq 0 ]; then
            log "Waiting up to ${STATUS_WAIT_SECONDS}s for ntpd-rs to synchronize..."
        fi
        sleep "$STATUS_POLL_SECONDS"
        waited=$(( waited + STATUS_POLL_SECONDS ))
    done
    log "Not synchronized yet after ${STATUS_WAIT_SECONDS}s; this can be normal. Re-check with: sudo ntp-ctl status"
}

show_status() {
    local ctl
    ctl="$(ntp_ctl_bin)"
    if [ -n "$ctl" ]; then
        "$ctl" --config "$NTPD_CONFIG" status || log "Unable to fetch status (the daemon may still be starting)."
    fi
}

# ─────────────────── NTS SERVER CHECK ──────────────────────
PROBE_REASON=""     # set by nts_ke_probe on failure
VERIFY_ACTIONS=()   # "replace|host|old_ip|new_ip" or "disable|host|ip|reason"
VERIFY_USABLE=0     # servers that work as-is or after an IP replacement

# NTS key exchange on ip:4460 with the hostname as SNI. Passes only if the
# certificate verifies for that hostname AND the server agrees to ntske/1 --
# a plain TLS endpoint (or the wrong host) is not enough. Sets PROBE_REASON.
nts_ke_probe() {
    local ip="$1" host="$2" target out
    if [[ "$ip" == *:* ]]; then
        target="[${ip}]:${NTS_KE_PORT}"
    else
        target="${ip}:${NTS_KE_PORT}"
    fi
    out="$(timeout "$VERIFY_TIMEOUT" openssl s_client -connect "$target" -servername "$host" \
            -verify_hostname "$host" -alpn ntske/1 </dev/null 2>&1 || true)"
    if grep -q '^ALPN protocol: ntske/1$' <<<"$out" && grep -q 'Verify return code: 0 (ok)' <<<"$out"; then
        PROBE_REASON=""
        return 0
    fi
    if grep -qE 'Verify return code: [1-9]' <<<"$out"; then
        PROBE_REASON="certificate not valid for ${host} ($(grep -oE 'Verify return code: [0-9]+ \([^)]*\)' <<<"$out" | head -n1 | sed -E 's/.*\((.*)\)$/\1/'))"
    elif grep -q 'No ALPN negotiated' <<<"$out"; then
        PROBE_REASON="TLS answers on ${NTS_KE_PORT} but it is not NTS-KE"
    elif grep -qiE 'refused' <<<"$out"; then
        PROBE_REASON="connection refused on ${NTS_KE_PORT}"
    else
        PROBE_REASON="no response on ${NTS_KE_PORT}"
    fi
    return 1
}

# Current A/AAAA addresses for a name from NTPD_RS_VERIFY_RESOLVER (one per line).
# Asking a public resolver directly bypasses this box's DNS, which would just
# return the /etc/hosts pins.
resolve_host() {
    local host="$1" type
    command -v dig &>/dev/null || return 0
    for type in A AAAA; do
        dig +short +time=3 +tries=1 "$host" "$type" "@${NTPD_RS_VERIFY_RESOLVER}" 2>/dev/null \
            | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$|^[0-9A-Fa-f:]+:[0-9A-Fa-f:]*$' || true
    done
}

# Checks every server. Fills VERIFY_ACTIONS / VERIFY_USABLE.
# Returns 0 if all are fine, EXIT_SOURCES_NEED_FIX if any is stale or dead,
# 2 if the check can't run (openssl missing).
verify_sources() {
    local entry host ip addr found note
    local -a dns_ips
    VERIFY_ACTIONS=()
    VERIFY_USABLE=0
    if ! command -v openssl &>/dev/null; then
        log "Cannot check NTS servers: openssl is not installed."
        return 2
    fi
    command -v dig &>/dev/null \
        || log "NOTE: dig not found; only the pinned IPs are tested, stale IPs can't be replaced."

    log "Checking ${#NTPD_RS_NTS_SERVERS[@]} NTS servers (DNS via ${NTPD_RS_VERIFY_RESOLVER}, NTS-KE on port ${NTS_KE_PORT})..."
    for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
        host="${entry%%:*}"
        ip="${entry#*:}"
        mapfile -t dns_ips < <(resolve_host "$host")

        if nts_ke_probe "$ip" "$host"; then
            VERIFY_USABLE=$((VERIFY_USABLE + 1))
            note=""
            if [ "${#dns_ips[@]}" -gt 0 ] && [[ " ${dns_ips[*]} " != *" ${ip} "* ]]; then
                note=" (works; DNS now lists ${dns_ips[*]})"
            fi
            log "  OK     ${host} ${ip}${note}"
            continue
        fi

        local pinned_reason="$PROBE_REASON"
        found=""
        for addr in "${dns_ips[@]}"; do
            [ "$addr" = "$ip" ] && continue
            if nts_ke_probe "$addr" "$host"; then
                found="$addr"
                break
            fi
        done

        if [ -n "$found" ]; then
            VERIFY_USABLE=$((VERIFY_USABLE + 1))
            VERIFY_ACTIONS+=("replace|${host}|${ip}|${found}")
            log "  STALE  ${host} ${ip} -> ${found} (pinned IP: ${pinned_reason})"
        else
            if [ "${#dns_ips[@]}" -eq 0 ]; then
                pinned_reason="${pinned_reason}; name does not resolve"
            elif [ "${#dns_ips[@]}" -gt 1 ] || [ "${dns_ips[0]}" != "$ip" ]; then
                pinned_reason="${pinned_reason}; DNS addresses ${dns_ips[*]} fail too"
            fi
            VERIFY_ACTIONS+=("disable|${host}|${ip}|${pinned_reason}")
            log "  DEAD   ${host} ${ip} (${pinned_reason})"
        fi
    done

    if [ "${#VERIFY_ACTIONS[@]}" -eq 0 ]; then
        log "All ${#NTPD_RS_NTS_SERVERS[@]} NTS servers are OK."
        return 0
    fi
    log "${#VERIFY_ACTIONS[@]} of ${#NTPD_RS_NTS_SERVERS[@]} NTS servers need attention; ${VERIFY_USABLE} usable."
    return "$EXIT_SOURCES_NEED_FIX"
}

# Rewrites ENV_FILE from VERIFY_ACTIONS: stale IPs are replaced, dead entries
# are commented out with a dated reason. Lines are matched by their exact
# "hostname:ip" token, so the rest of the file is left exactly as it was.
apply_source_fixes() {
    local action kind host old new tmp backup mode today
    if [ "$VERIFY_USABLE" -eq 0 ]; then
        die "Every NTS server failed the check -- that looks like a network or DNS problem, not dead servers. ${ENV_FILE} was not changed."
    fi
    ensure_work_dir
    tmp="${WORK_DIR}/ntpd-rs.env.new"
    cp "$ENV_FILE" "$tmp"
    today="$(date +%F)"

    for action in "${VERIFY_ACTIONS[@]}"; do
        IFS='|' read -r kind host old new <<<"$action"
        awk -v tok="${host}:${old}" -v kind="$kind" -v repl="${host}:${new}" \
            -v note="disabled ${today} by --verify-sources: ${new}" '
            function has_tok(s, t,   i, a, b) {
                i = index(s, t)
                if (!i) return 0
                a = (i == 1) ? "" : substr(s, i - 1, 1)
                b = substr(s, i + length(t), 1)
                return (a == "" || a ~ /["'"'"' (]/) && (b == "" || b ~ /["'"'"' )]/)
            }
            !done && $0 !~ /^[[:space:]]*#/ && has_tok($0, tok) {
                if (kind == "replace") {
                    i = index($0, tok)
                    $0 = substr($0, 1, i - 1) repl substr($0, i + length(tok))
                } else {
                    match($0, /^[[:space:]]*/)
                    $0 = substr($0, 1, RLENGTH) "# " substr($0, RLENGTH + 1) "  # " note
                }
                done = 1
            }
            { print }
        ' "$tmp" > "${tmp}.next"
        mv "${tmp}.next" "$tmp"
    done

    if cmp -s "$tmp" "$ENV_FILE"; then
        log "No matching entries found to change in ${ENV_FILE}; edit it by hand."
        return 0
    fi
    backup="${ENV_FILE}.bak-$(date +%Y%m%d-%H%M%S)"
    cp -p "$ENV_FILE" "$backup"
    mode="$(stat -c '%a' "$ENV_FILE")"
    write_if_changed "$ENV_FILE" "$tmp" "$mode"
    log "Updated ${ENV_FILE} (backup: ${backup}):"
    for action in "${VERIFY_ACTIONS[@]}"; do
        IFS='|' read -r kind host old new <<<"$action"
        if [ "$kind" = "replace" ]; then
            log "  replaced ${host} ${old} -> ${new}"
        else
            log "  commented out ${host} (${old})"
        fi
    done
}

# ─────────────────── MODES ──────────────────────
# Shared by the default mode and --update-config.
apply_and_enforce() {
    ensure_work_dir
    NTPD_SERVICE="$(find_ntpd_service_name)"
    log "Using systemd unit: ${NTPD_SERVICE}.service"

    apply_hosts_block
    apply_ntp_config
    apply_unit_override

    $SYSTEMCTL unmask "$NTPD_SERVICE" 2>/dev/null || true
    $SYSTEMCTL is-enabled --quiet "$NTPD_SERVICE" 2>/dev/null || $SYSTEMCTL enable "$NTPD_SERVICE"

    if [ "$CONFIG_CHANGED" -eq 1 ] || ! $SYSTEMCTL is-active --quiet "$NTPD_SERVICE"; then
        log "Starting/restarting $NTPD_SERVICE..."
        $SYSTEMCTL restart "$NTPD_SERVICE" \
            || die "$NTPD_SERVICE failed to start; intercept rules not changed. See 'journalctl -u $NTPD_SERVICE'."
    else
        run_health_check
    fi

    apply_intercept_rules
    rm -f "$LEGACY_IFACE_FILE" "$LEGACY_HEALTH_FILE" "$LEGACY_DEB_FILE"
}

mode_enforce() {
    local cli_url="$1" url
    load_env
    discover_network
    url="$(resolve_package_url "$cli_url")"
    validate_url "$url"
    # Install first: if that fails on a fresh box, the stock time service keeps running.
    ensure_package "$url"
    neutralize_conflicts
    apply_and_enforce
    if [ "$INTERACTIVE" -eq 1 ]; then
        # Warnings only: never rewrite the env file during an install.
        local rc=0
        verify_sources || rc=$?
        if [ "$rc" -eq "$EXIT_SOURCES_NEED_FIX" ]; then
            log "Review with --verify-sources; apply the fixes with --verify-sources --fix."
        fi
        wait_for_sync
        show_status
    fi
    log "Done."
}

mode_verify_sources() {
    local fix="$1" rc=0
    load_env
    verify_sources || rc=$?
    case "$rc" in
        0) return 0 ;;
        2) exit 1 ;;
    esac
    if [ "$fix" -eq 0 ]; then
        log "Nothing changed. Run with --verify-sources --fix to apply these fixes."
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
    apply_source_fixes
    load_env
    if package_installed; then
        discover_network
        apply_and_enforce
        log "Applied the updated server list."
    else
        log "ntpd-rs is not installed yet; the new server list will be used by the next install run."
    fi
}

mode_update_config() {
    load_env
    package_installed || die "ntpd-rs is not installed; run without --update-config first."
    discover_network
    apply_and_enforce
    log "Configuration applied."
}

mode_rollback() {
    log "===== ROLLBACK MODE ====="
    local svc hook
    for svc in ntpd-rs ntpd-rsd; do
        $SYSTEMCTL stop "${svc}.service" 2>/dev/null || true
        $SYSTEMCTL disable "${svc}.service" 2>/dev/null || true
        rm -rf "${SYSTEMD_DIR}/${svc}.service.d"
    done

    remove_intercept_rules
    log "Removed NTP intercept rules."

    if [ -f "$HOSTS_FILE" ]; then
        ensure_work_dir
        strip_hosts_block "$HOSTS_FILE" > "${WORK_DIR}/hosts"
        write_if_changed "$HOSTS_FILE" "${WORK_DIR}/hosts" 644
    fi
    rm -f "$APT_PIN_FILE"

    for svc in "${COMPETING_SERVICES[@]}"; do
        $SYSTEMCTL unmask "${svc}.service" 2>/dev/null || true
    done
    $SYSTEMCTL daemon-reload

    # Ubuntu 22.04 (Firewalla's base) uses systemd-timesyncd. It is masked,
    # never purged, so this normally works without network access.
    if ! $SYSTEMCTL cat systemd-timesyncd.service &>/dev/null; then
        run_apt install -y systemd-timesyncd || log "WARNING: could not install systemd-timesyncd."
    fi
    if $SYSTEMCTL enable --now systemd-timesyncd.service 2>/dev/null; then
        log "systemd-timesyncd restored."
    else
        log "ERROR: could not start systemd-timesyncd. Time sync is NOT running; fix manually."
    fi

    # Stop Firewalla from re-running the installer at the next boot.
    hook="${POST_MAIN_DIR}/${SCRIPT_NAME}"
    if [ -f "$hook" ]; then
        mv -f "$hook" "${hook}.disabled"
        log "Disabled hook: renamed to ${hook}.disabled (rename back to re-enable)."
    fi

    log "Rollback complete. ntpd-rs is still installed but stopped; see README to uninstall."
}

main() {
    local mode="enforce" cli_url="" fix=0 arg
    for arg in "$@"; do
        case "$arg" in
            -h|--help)        usage; exit 0 ;;
            --update-config)  mode="update" ;;
            --verify-sources) mode="verify" ;;
            --fix)            fix=1 ;;
            --rollback)       mode="rollback" ;;
            -*)              usage >&2; die "Unknown option: $arg" ;;
            *)
                [ -z "$cli_url" ] || die "Only one package URL may be given."
                cli_url="$arg"
                ;;
        esac
    done
    if [ "$mode" != "enforce" ] && [ -n "$cli_url" ]; then
        die "A package URL is only accepted in the default (install) mode."
    fi
    if [ "$fix" -eq 1 ] && [ "$mode" != "verify" ]; then
        die "--fix is only valid together with --verify-sources."
    fi

    exec 9>"$LOCK_FILE"
    flock -w 300 9 || die "Another run of ${SCRIPT_NAME} is still active."

    log "===== ntpd-rs enforcement (${mode}) started: ${SCRIPT_PATH}, interactive=${INTERACTIVE} ====="
    case "$mode" in
        enforce)  mode_enforce "$cli_url" ;;
        update)   mode_update_config ;;
        verify)   mode_verify_sources "$fix" ;;
        rollback) mode_rollback ;;
    esac
}

main "$@"
