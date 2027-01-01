#!/bin/bash
# =============================================================================
# install_and_enforce_ntpd-rs.sh
#
# Installs ntpd-rs 1.x on a Firewalla, syncs it to the NTS servers and NTS pools
# listed in ~/.firewalla/config/ntpd-rs.env, serves NTP on every LAN interface and transparently
# intercepts LAN NTP traffic (UDP 123, IPv4 and IPv6) to that local server.
#
# Meant to live in /home/pi/.firewalla/config/post_main.d/. Firewalla runs that
# directory at boot and every time its services restart, so every step below is
# idempotent: re-running only changes what is out of date.
#
# Modes:
#   (default)          install/upgrade if needed, apply config, enforce rules
#   --update-config    re-apply ntpd-rs.env without touching the package
#   --verify-sources   check the NTS servers; --fix or --refresh also corrects them
#   --install-cron     check the NTS servers once a month, with an alert if one is gone
#   --self-update      replace this script with its newest release
#   --rollback         undo everything and hand time sync back to the OS
#
# For tools that manage the box over SSH (JSON on stdout; see --help):
#   --status --json                        read-only state of the setup
#   --validate --env FILE --json           check an env file without installing it
#   --install-env FILE --expect-sha SHA    validate, back up and install an env file
# =============================================================================
set -euo pipefail

# Sourcing the script (tests/run-tests.sh does) defines the functions only.
if [[ "${BASH_SOURCE[0]}" == "$0" ]] && [ "${EUID}" -ne 0 ]; then
    exec sudo "$0" "$@"
fi

# Output of ip, dig, openssl, apt and ntp-ctl is parsed below; a localized
# message would silently change what the parsers see.
export LC_ALL=C

# ─────────────────── CONSTANTS ──────────────────────
SCRIPT_PATH="$(realpath "$0")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"
SCRIPT_VERSION="2.5.0"   # same as the release tag
CANONICAL_NAME="install_and_enforce_ntpd-rs.sh"
PROJECT="upmcplanetracker/ntpd-rs-nts-for-firewalla"

# Firewalla reverts changes to the base OS (including /etc) at every reboot;
# only /home/pi and packages installed via apt-get.sh persist. Anything the
# script must still have at boot therefore lives under CONFIG_HOME.
CONFIG_HOME="/home/pi/.firewalla/config"
ENV_FILE="${CONFIG_HOME}/ntpd-rs.env"
# Backups of ENV_FILE (ntpd-rs.env.bak-YYYYMMDD-HHMMSS[-PID]) kept next to it;
# older ones are deleted, on each new backup and on every default run.
ENV_BACKUP_KEEP=7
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
# Exists while a config change has been written but ntpd-rs not yet restarted
# on it, so a run that dies in between still restarts it next time.
PENDING_RESTART_FILE="${STATE_DIR}/restart_pending"
# Copy of the last ntp.toml ntpd-rs started on, for when a failed start has no
# copy from the current run to go back to (see restore_previous_config).
LAST_GOOD_CONFIG="${STATE_DIR}/ntp.toml.last-good"
# iptables-restore payloads of the intercept chain; the unit drop-in reloads
# them when ntpd-rs starts (the chain is flushed whenever it stops).
INTERCEPT_V4_FILE="${STATE_DIR}/intercept.v4"
INTERCEPT_V6_FILE="${STATE_DIR}/intercept.v6"
# Packages whose purge was skipped or failed, with their versions; the purge
# (and the apt-get update that apt-get.sh runs first) is not retried until
# this changes.
PURGE_MEMO_FILE="${STATE_DIR}/purge-skipped"
# Checksum of a sandbox drop-in ntpd-rs would not start with here; the same one
# is not tried again (see apply_sandbox).
SANDBOX_MEMO_FILE="${STATE_DIR}/sandbox-skipped"
# "iface address" lines: the fixed IPv6 addresses this script added (see
# sync_static_ula), so they can be removed again.
STATIC_ULA_FILE="${STATE_DIR}/static-ula"
# The ULA /48 that "auto" mode generated. Under CONFIG_HOME, not STATE_DIR:
# Firewalla may reset /var at reboot, and a prefix that changed every boot
# would defeat the point of a fixed address.
ULA_PREFIX_FILE="${CONFIG_HOME}/ntpd-rs-ipv6-ula-prefix"
SYS_IPV6_DIR="/proc/sys/net/ipv6/conf"
# A ULA /48 written as three groups: fd12:3456:789a
ULA_PREFIX_RE='^fd[0-9a-f]{2}(:[0-9a-f]{1,4}){2}$'
LEGACY_HEALTH_FILE="${STATE_DIR}/last_health"
LOCK_FILE="${STATE_DIR}/installer.lock"
LOG_DIR="/log"
LOG_FILE="${LOG_DIR}/ntpd-rs-installer.log"
# The log is moved to ${LOG_FILE}.1 once it grows past this, so it can't fill /log.
LOG_MAX_BYTES=1048576
LEGACY_DEB_FILE="${LOG_DIR}/ntpd-rs_latest.deb"
POST_MAIN_DIR="${CONFIG_HOME}/post_main.d"
FIREWALLA_HOME_DIR="/home/pi/firewalla"
APT_GET_WRAPPER="${FIREWALLA_HOME_DIR}/scripts/apt-get.sh"
TMP_BASE="/tmp"
# Downloaded packages go under /log, not /tmp: on boxes whose root is a RAM
# overlay, apt-get.sh repeats the install inside overlayroot-chroot, which
# sees /log (it bind-mounts it) but not this run's /tmp. A .deb in /tmp
# installs into the overlay only and is gone after a reboot.
DEB_BASE="${LOG_DIR}"
# apt-get.sh kills each apt-get after 60 s; wait for the dpkg lock for less
# than that, so apt fails cleanly instead of being killed mid-install.
APT_LOCK_TIMEOUT=30

SYSTEMCTL="/usr/bin/systemctl"
IPTABLES="/sbin/iptables"
IP6TABLES="/sbin/ip6tables"
IPTABLES_RESTORE="/sbin/iptables-restore"
IP6TABLES_RESTORE="/sbin/ip6tables-restore"
IP="/sbin/ip"

# Firewalla rebuilds its firewall while its services restart -- exactly when
# post_main.d runs -- so wait for the xtables lock instead of failing at once.
IPT_WAIT_SECONDS=30
# How long a run waits for another run to finish before giving up.
LOCK_WAIT_SECONDS=900
# How long to wait for a LAN interface to get its IPv4 address (post_main.d can
# run while Firewalla is still bringing the network up).
LAN_WAIT_SECONDS=60
# Upper bound for one package download (retries included), so a stalled transfer can't hang a run.
DOWNLOAD_MAX_TIME=300
# Upper bound for one ntp-ctl call (a hung daemon must not hang the script).
NTP_CTL_TIMEOUT=15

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
# NTS pools: servers ntpd-rs keeps per pool when an entry gives no count (its
# own default), the largest count accepted, and how many SRV targets
# --verify-sources test-connects to per pool.
DEFAULT_POOL_COUNT=4
MAX_POOL_COUNT=16
# ntpd-rs only adjusts the clock once this many sources agree (its default for
# minimum-agreeing-sources). `ntp-ctl validate` refuses a config with fewer.
MIN_AGREEING_SOURCES=3
POOL_PROBE_LIMIT=4
# Hostname as accepted in NTPD_RS_NTS_SERVERS / NTPD_RS_NTS_POOLS. These values
# are written into ntp.toml and /etc/hosts, so they are kept strictly shaped.
HOSTNAME_RE='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'

# The only variables taken from the env file (see load_env).
ENV_VARS=(NTPD_RS_NTS_SERVERS NTPD_RS_NTS_POOLS NTPD_RS_OBSERVATION_PATH NTPD_RS_VERSION
          NTPD_RS_DEB_URL NTPD_RS_DEB_SHA256 NTPD_RS_VERIFY_RESOLVER NTPD_RS_IPV6_ULA_PREFIX
          NTPD_RS_INTERCEPT_EXEMPT)

# Machine interface (--status, --validate, --install-env; see MACHINE INTERFACE
# below). SCRIPT_API changes only when a JSON shape changes incompatibly.
SCRIPT_API=1
# Largest env file --validate / --install-env will read.
MAX_ENV_BYTES=262144
# sha256 of the env file the last successful apply used; --status compares it
# with the live file to report a change that is saved but not applied yet.
APPLIED_ENV_FILE="${STATE_DIR}/applied-env.sha256"
# Outcome of the last --install-env (JSON, written when it exits, also after a
# failed apply), so a tool that lost its SSH connection can learn what happened.
LAST_INSTALL_FILE="${STATE_DIR}/last-install.json"
# Optional extras of the machine interface, listed in --status as "features".
SCRIPT_FEATURES=(lock-wait last-install protect-output self-update)
# 1 with --refresh: --verify-sources also replaces pinned IPs that still work but
# have left DNS.
VERIFY_REFRESH=0

# Alerts of the scheduled check (--verify-sources --notify). The first of these
# files that exists is used; the second is the one of firewalla-huge-blocklists,
# which has the same settings.
NOTIFY_FILES=("${CONFIG_HOME}/ntpd-rs-notify.conf" "${CONFIG_HOME}/blocklists-notify.conf")
# A server that fails is tested again after this long before anyone is told: a
# monthly check must not raise an alarm over a server that is being restarted.
NOTIFY_RECHECK_SECONDS=1800
# Firewalla merges this file into pi's crontab at boot; entries made with
# `crontab -e` are lost then.
USER_CRONTAB="${CONFIG_HOME}/user_crontab"
CRON_USER="pi"
CRON_SCHEDULE_DEFAULT="23 5 3 * *"   # the 3rd of each month, 05:23
CRON_TAG="# ntpd-rs-nts-for-firewalla"
# 1 while --notify runs; cleanup then also reports a check that could not run.
NOTIFY_FAILURE=0
LAST_ERROR=""
# Set while --install-env runs; read by cleanup to record its outcome.
INSTALL_RECORD=""

COMPETING_SERVICES=(ntp ntpdate systemd-timesyncd ntp-systemd-netif chrony chronyd ntpsec)
PURGE_PACKAGES=(chrony ntpsec ntp ntpdate)

# ─────────────────── RUNTIME STATE ──────────────────────
INTERACTIVE=0
[ -t 0 ] && INTERACTIVE=1
WORK_DIR=""
DEB_DIR=""                # per-run directory under DEB_BASE; removed on exit
NTPD_SERVICE=""
CONFIG_CHANGED=0          # set by apply_* when a file the daemon reads changed
WRITE_CHANGED=0           # set by write_if_changed
MARK_RESTART=0            # 1: write_if_changed records a pending restart first
PREV_NTP_CONFIG=""        # copy of ntp.toml from before this run changed it
TMP_FILES=()              # temp files next to their targets; removed on exit
LAN_IFACES=()             # interfaces we serve + intercept on
LAN_V4_ADDRS=()           # every IPv4 address on those interfaces
declare -A LAN_V6_TARGET  # iface -> IPv6 address we listen on / DNAT to
declare -A STATIC_ULA     # iface -> fixed IPv6 address added by this script
# 1 once a run may change the intercept or the daemon: a failed exit then
# removes the intercept if ntpd-rs isn't running (see cleanup).
FAIL_OPEN=0
LOADED_ENV_SHA=""         # sha256 of the env file load_env took the settings from
DNS_OK=1                  # 0: NTPD_RS_VERIFY_RESOLVER does not answer

# ─────────────────── LOGGING / CLEANUP ──────────────────────
# Logs go to stderr (never stdout) so they can't leak into $(...) captures.
log() {
    local msg
    # With the UTC offset: the clock may be stepped by ntpd-rs itself, and
    # local times repeat at the end of DST.
    msg="[$(date '+%Y-%m-%d %H:%M:%S %z')] $*"
    # A reader that went away (dropped SSH session) must not end the run here.
    printf '%s\n' "$msg" >&2 2>/dev/null || true
    printf '%s\n' "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

# Keeps a run going when whoever reads its output goes away (an SSH session
# without a terminal dropped, a tool killed). Without this, the next write ends
# the run half way: SIGPIPE, or EPIPE under set -e. stdout and stderr are routed
# through relays that keep reading and drop the output once it can't be
# delivered. Not used on a terminal: there a hang-up ends the run on purpose.
protect_output() {
    [ -t 1 ] || [ -t 2 ] && return 0
    trap '' PIPE
    exec 1> >(relay_lines 1) 2> >(relay_lines 2)
}

# Copies stdin to file descriptor $1 line by line, ignoring write errors.
relay_lines() {
    local line
    # fd 3 = where the output goes; errors about it (the reader is gone) go nowhere.
    exec 3>&"$1" 2>/dev/null
    while IFS= read -r line || [ -n "$line" ]; do
        printf '%s\n' "$line" >&3 || :
    done
}

die() {
    LAST_ERROR="$*"
    log "ERROR: $*"
    exit 1
}

cleanup() {
    local exit_code=$? f
    if [ -n "$INSTALL_RECORD" ]; then
        finish_install_record "$exit_code"
    fi
    for f in "${TMP_FILES[@]}"; do
        rm -f -- "$f"
    done
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    if [ -n "$DEB_DIR" ] && [ -d "$DEB_DIR" ]; then
        rm -rf -- "$DEB_DIR"
    fi
    if [ "$exit_code" -ne 0 ] && [ "$exit_code" -ne "$EXIT_SOURCES_NEED_FIX" ]; then
        log "Script exited with error code ${exit_code}."
        fail_open
        if [ "$NOTIFY_FAILURE" -eq 1 ]; then
            send_alert "could not check the time servers" "${LAST_ERROR:-It stopped with exit code ${exit_code}.} Log: ${LOG_FILE}" || true
        fi
    fi
}

# Fail open: after a failed run, LAN NTP must not stay redirected to an
# ntpd-rs that isn't running (a failed start, an upgrade cut short, a
# restart budget used up). Without the intercept, clients reach their own
# servers again; the next successful run puts it back.
fail_open() {
    local svc
    [ "$FAIL_OPEN" -eq 1 ] || return 0
    svc="${NTPD_SERVICE:-$(find_ntpd_service_name)}"
    if ! $SYSTEMCTL is-active --quiet "$svc" 2>/dev/null; then
        log "ERROR: ${svc} is not running; turning the NTP intercept off so LAN clients can reach other time servers."
        intercept_off
        # Fresh box: the unit's Conflicts= stopped timesyncd when ntpd-rs was
        # started, but neutralize_conflicts hasn't masked it yet. Bring it back
        # so the box isn't left without any time sync.
        if [ "$($SYSTEMCTL is-enabled systemd-timesyncd.service 2>/dev/null || true)" != "masked" ] \
           && $SYSTEMCTL start systemd-timesyncd.service 2>/dev/null; then
            log "Started systemd-timesyncd in the meantime."
        fi
    fi
}

# Empties the intercept chains but keeps the PREROUTING jumps and the saved
# payloads, so the unit's ExecStartPost turns the intercept back on as soon as
# ntpd-rs runs again. The unit's ExecStopPost does the same.
intercept_off() {
    local tool
    for tool in "$IPTABLES" "$IP6TABLES"; do
        remove_legacy_rules "$tool"
        ipt "$tool" -t nat -F "$NAT_CHAIN" >/dev/null 2>&1 || true
    done
}

# Keeps the log from growing without bound on Firewalla's small /log partition.
rotate_log() {
    local size
    size="$(stat -c '%s' "$LOG_FILE" 2>/dev/null || echo 0)"
    if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt "$LOG_MAX_BYTES" ]; then
        mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
    fi
}

usage() {
    cat <<EOF
Usage: sudo ${SCRIPT_PATH} [--update-config | --verify-sources [--fix | --refresh | --notify] | --rollback] [https-url-to-ntpd-rs-deb]
       sudo ${SCRIPT_PATH} --install-cron ["M H DOM MON DOW"] | --remove-cron | --test-notify | --self-update
       sudo ${SCRIPT_PATH} --status --json
       sudo ${SCRIPT_PATH} --validate --env FILE --json
       sudo ${SCRIPT_PATH} --install-env FILE --expect-sha SHA|none [--apply]
       (any mode that changes something also takes [--lock-wait SECONDS])
       ${SCRIPT_PATH} --version

  (no options)      Install ntpd-rs if needed, apply ${ENV_FILE}, enforce NTP intercept.
                    The package comes from NTPD_RS_VERSION / NTPD_RS_DEB_URL in ${ENV_FILE};
                    a URL given on the command line overrides it for this run only.
  --update-config   Re-apply ${ENV_FILE} (hosts pins, ntp.toml, intercept rules) without
                    touching the installed package; restarts ntpd-rs only if something changed.
  --verify-sources  Check every NTS server and pool in ${ENV_FILE}: look up names via
                    NTPD_RS_VERIFY_RESOLVER and test an NTS key exchange (TLS + ntske/1, certificate
                    valid for the name) on the pinned IP (or the DNS addresses if not pinned).
                    Pools: check the _ntske._tcp SRV records, that this box's resolver returns them
                    DNSSEC-signed, and test up to ${POOL_PROBE_LIMIT} SRV targets.
                    Reports OK / STALE / DEAD / FAIL; exits ${EXIT_SOURCES_NEED_FIX} if anything needs
                    fixing. Changes nothing.
  --verify-sources --fix
                    Same check, then back up ${ENV_FILE}, replace stale IPs, comment out
                    dead servers, and apply the result (like --update-config). Only entries
                    in NTPD_RS_NTS_SERVERS are edited, never pools; the file is left alone
                    if the edit doesn't come out as expected. Exits ${EXIT_SOURCES_NEED_FIX} if anything is
                    left to fix by hand.
  --verify-sources --refresh
                    Like --fix, and also replaces pinned IPs that still work but that DNS no
                    longer lists for the name, with a listed one that passes the check.
  --verify-sources --notify
                    For the scheduled check: a server that fails is tested again after
                    $((NOTIFY_RECHECK_SECONDS / 60)) minutes, and what still fails is sent as an alert. Changes nothing.
                    Settings (NOTIFY_URL=https://ntfy.sh/your-topic) are in
                    ${NOTIFY_FILES[0]}.
  --install-cron ["M H DOM MON DOW"]
                    Run that check regularly (default "${CRON_SCHEDULE_DEFAULT}": once a month).
  --remove-cron     Stop the scheduled check.
  --test-notify     Send a test alert.
  --self-update     Replace this script with its newest release from GitHub, after checking the
                    download. The old one is kept as ${SCRIPT_PATH}.previous.
                    Run the script without options afterwards to apply the new version.
  --rollback        Emergency revert: disable this script in post_main.d, remove intercept
                    rules, stop ntpd-rs, remove hosts pins and apt pin, restore
                    systemd-timesyncd. Every step is tried; exits 1 if any failed.
  --status --json   Print the state of the setup as one JSON document (service, env file and
                    whether it is applied, intercept chains and packet counts, competing time
                    services). Changes nothing and takes no lock. For tools; "api" is ${SCRIPT_API}.
  --validate --env FILE --json
                    Check FILE the way ${ENV_FILE} is checked at install time and print the
                    result and the parsed settings as JSON ("ok": true/false). Reads FILE once
                    (a regular file, at most ${MAX_ENV_BYTES} bytes); changes nothing.
  --install-env FILE --expect-sha SHA|none [--apply]
                    Validate FILE, then replace ${ENV_FILE} with it if the live file still has the
                    sha256 SHA ("none": there is no live file), keeping a backup next to it.
                    With --apply, also apply it like --update-config. Prints one JSON line.
                    The outcome (also of a failed apply) is kept in ${LAST_INSTALL_FILE}.
  --lock-wait SECONDS
                    How long to wait for another run of this script (default ${LOCK_WAIT_SECONDS};
                    0 = fail at once). For tools that would rather retry than wait.
  --version         Print the version of this script (${SCRIPT_VERSION}).
  -h, --help        Show this help.

Only ntpd-rs 1.x is supported. ntpd-rs 2.x (renamed "Statime") uses an incompatible
configuration format and is refused.

Place this script in ${POST_MAIN_DIR} so Firewalla re-runs it at boot and
whenever its services restart.
EOF
}

# ─────────────────── SMALL HELPERS ──────────────────────
mark_restart_pending() {
    : > "$PENDING_RESTART_FILE"
}

# Replaces $1 with the content of $2 (a temp file) if the content differs.
# Sets WRITE_CHANGED. The new content goes to a temp file in the target's own
# directory and is renamed over the target, so a kill, power loss or full disk
# never leaves a truncated /etc/hosts, ntp.toml or env file behind. A
# symlinked target is resolved; the existing owner is kept. When MARK_RESTART
# is 1, the restart-pending marker is written before the target changes.
# Checks every step itself (no reliance on set -e, which is off when this runs
# inside an `if`) and returns 1, target untouched, on failure.
write_if_changed() {
    local target="$1" src="$2" mode="$3" dir new
    WRITE_CHANGED=0
    mkdir -p -- "$(dirname -- "$target")" || return 1
    target="$(readlink -f -- "$target")" || return 1
    if [ -f "$target" ] && cmp -s -- "$src" "$target"; then
        return 0
    fi
    dir="$(dirname -- "$target")"
    if ! new="$(mktemp "${dir}/.$(basename -- "$target").XXXXXX")"; then
        log "ERROR: cannot create a temp file in ${dir}."
        return 1
    fi
    TMP_FILES+=("$new")
    if ! cat -- "$src" > "$new" || ! chmod "$mode" "$new"; then
        rm -f -- "$new"
        log "ERROR: could not write ${target} (disk full?); it was left unchanged."
        return 1
    fi
    if [ -e "$target" ]; then
        chown --reference="$target" "$new" 2>/dev/null || true
    fi
    sync -- "$new" 2>/dev/null || true
    if [ "$MARK_RESTART" -eq 1 ]; then
        mark_restart_pending || return 1
    fi
    if ! mv -fT -- "$new" "$target"; then
        # rename(2) fails on a bind-mounted file; an in-place write is the only
        # option. Keep the old content in $new so a failed write (disk full)
        # can be undone instead of leaving the target truncated.
        log "WARNING: could not replace ${target} atomically; writing it in place."
        local had_target=0
        if [ -e "$target" ]; then
            had_target=1
            if ! cat -- "$target" > "$new"; then
                rm -f -- "$new"
                log "ERROR: could not save a copy of ${target}; it was left unchanged."
                return 1
            fi
        fi
        if ! { cat -- "$src" > "$target" && chmod "$mode" "$target"; }; then
            [ "$had_target" -eq 0 ] || cat -- "$new" > "$target" || true
            rm -f -- "$new"
            log "ERROR: could not write ${target} in place; its previous content was put back."
            return 1
        fi
        rm -f -- "$new"
    fi
    WRITE_CHANGED=1
}

ensure_work_dir() {
    if [ -z "$WORK_DIR" ]; then
        WORK_DIR="$(mktemp -d "${TMP_BASE}/ntpd-rs-installer.XXXXXX")" \
            || die "Cannot create a work directory in ${TMP_BASE}."
        # Readable by apt's _apt sandbox user when installing a local .deb.
        chmod 755 "$WORK_DIR"
    fi
}

# iptables/ip6tables with the xtables lock wait. Without -w a rule change fails
# immediately whenever Firewalla is rebuilding its own rules.
ipt() {
    local tool="$1"
    shift
    "$tool" -w "$IPT_WAIT_SECONDS" "$@"
}

is_ipv4() {
    local octet
    local -a octets
    # No leading zeros: glibc's /etc/hosts parser (inet_pton) rejects them and
    # silently skips the line, so the pin would quietly become a DNS lookup.
    [[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$1"
    for octet in "${octets[@]}"; do
        [ "$((10#$octet))" -le 255 ] || return 1
    done
}

is_ipv6() {
    local a="$1" group n=0
    local -a groups
    [[ "$a" =~ ^[0-9A-Fa-f:]+$ && "$a" == *:*:* ]] || return 1
    [[ "$a" != *:::* ]] || return 1
    [[ "$a" != :* || "$a" == ::* ]] || return 1
    [[ "$a" != *: || "$a" == *:: ]] || return 1
    IFS=: read -r -a groups <<<"$a"
    for group in "${groups[@]}"; do
        [ -n "$group" ] || continue
        [ "${#group}" -le 4 ] || return 1
        n=$((n + 1))
    done
    if [[ "$a" == *::* ]]; then
        [[ "${a/::/}" != *::* ]] && [ "$n" -le 7 ]   # "::" at most once
    else
        [ "$n" -eq 8 ]
    fi
}

is_ip() { is_ipv4 "$1" || is_ipv6 "$1"; }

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
# Makes sure the named variable is an indexed array: an unset one becomes an
# empty array (so "${name[@]}" is safe under set -u); a plain string is refused,
# because a missing "( )" would otherwise silently turn into a single entry.
ensure_array_var() {
    local name="$1" decl
    if ! decl="$(declare -p "$name" 2>/dev/null)"; then
        declare -ga "$name=()"
        return 0
    fi
    [[ "$decl" == "declare -a"* ]] \
        || die "$name in $ENV_FILE must be an array: $name=( \"...\" \"...\" )"
}

# Parses an NTPD_RS_NTS_SERVERS entry, "hostname:ip" or just "hostname".
# Sets SERVER_HOST and SERVER_IP (empty when the entry has no pinned IP).
# Returns 1 if the entry is malformed.
parse_server_entry() {
    local entry="$1"
    SERVER_HOST="${entry%%:*}"
    SERVER_IP=""
    [[ "$entry" == *:* ]] && SERVER_IP="${entry#*:}"
    [[ "$SERVER_HOST" =~ $HOSTNAME_RE ]] || return 1
    if [[ "$entry" == *:* ]]; then
        # glibc silently skips a bad address in /etc/hosts, which would quietly
        # turn the pin into a DNS lookup; reject it here instead.
        is_ip "$SERVER_IP" || return 1
    fi
    return 0
}

# Parses an NTPD_RS_NTS_POOLS entry, "address[:count[:srv|nosrv]]".
# Sets POOL_ADDR, POOL_COUNT and POOL_SRV ("true"/"false", as written to
# ntp.toml). The address may end in "." (a fully qualified name, so the
# resolver never appends a search domain). Returns 1 if malformed.
parse_pool_entry() {
    local entry="$1" extra
    IFS=':' read -r POOL_ADDR POOL_COUNT POOL_SRV extra <<<"$entry"
    [ -z "$extra" ] || return 1
    : "${POOL_COUNT:=$DEFAULT_POOL_COUNT}"
    case "${POOL_SRV:-srv}" in
        srv)   POOL_SRV="true" ;;
        nosrv) POOL_SRV="false" ;;
        *)     return 1 ;;
    esac
    [[ "${POOL_ADDR%.}" =~ $HOSTNAME_RE ]] || return 1
    [[ "$POOL_COUNT" =~ ^[1-9][0-9]*$ ]] && [ "$POOL_COUNT" -le "$MAX_POOL_COUNT" ] || return 1
    return 0
}

# Parses an NTPD_RS_INTERCEPT_EXEMPT entry: a MAC address, an IPv4 or IPv6
# address, or an address with a /prefix length. Sets EXEMPT_KIND (mac, ipv4 or
# ipv6) and EXEMPT_VAL (lower case). Returns 1 if malformed. These values end
# up in iptables rules, so they are kept strictly shaped.
parse_exempt_entry() {
    local entry="${1,,}" addr len=""
    EXEMPT_KIND=""
    EXEMPT_VAL="$entry"
    if [[ "$entry" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
        EXEMPT_KIND="mac"
        return 0
    fi
    addr="${entry%%/*}"
    [[ "$entry" != */* ]] || len="${entry#*/}"
    if is_ipv4 "$addr"; then
        EXEMPT_KIND="ipv4"
        [ -z "$len" ] || { [[ "$len" =~ ^[0-9]{1,2}$ ]] && [ "$len" -le 32 ]; } || return 1
    elif is_ipv6 "$addr"; then
        EXEMPT_KIND="ipv6"
        [ -z "$len" ] || { [[ "$len" =~ ^[0-9]{1,3}$ ]] && [ "$len" -le 128 ]; } || return 1
    else
        return 1
    fi
    [[ "$entry" != */ ]] || return 1
}

# Number of time sources the env file configures (a pool counts as its count).
source_count() {
    local entry n="${#NTPD_RS_NTS_SERVERS[@]}"
    for entry in "${NTPD_RS_NTS_POOLS[@]}"; do
        parse_pool_entry "$entry"
        n=$((n + POOL_COUNT))
    done
    echo "$n"
}

# Human summary of what the env file configures, e.g. "6 NTS servers and 1 NTS pool".
sources_summary() {
    local s="${#NTPD_RS_NTS_SERVERS[@]}" p="${#NTPD_RS_NTS_POOLS[@]}" out=""
    [ "$s" -gt 0 ] && out="${s} NTS server$([ "$s" -eq 1 ] || echo s)"
    if [ "$p" -gt 0 ]; then
        [ -n "$out" ] && out="${out} and "
        out="${out}${p} NTS pool$([ "$p" -eq 1 ] || echo s)"
    fi
    printf '%s' "$out"
}

# Prints one "declare -g..." line per ENV_VARS variable that env file $1
# sets, then "#END". The file is sourced in a child shell, so nothing in it
# (an `exit`, `set +e`, `cd`, a variable that happens to share a name with one
# of this script's) can change how this script runs; only the listed
# variables come back. readonly/export/nameref attributes are dropped.
# shellcheck disable=SC2016  # expanded by the child shell
read_env_file() {
    bash -c '
        set -e
        source "$1" >/dev/null
        shift
        for v; do
            d="$(declare -p "$v" 2>/dev/null)" || continue
            f="${d#declare -}"
            f="${f%% *}"
            rest="${d#declare -"$f" }"
            f="${f//[-rxn]/}"
            printf "declare -g%s %s\n" "${f:+$f}" "$rest"
        done
        printf "#END\n"
    ' _ "$1" "${ENV_VARS[@]}"
}

# Loads ENV_VARS from env file $1 into this shell (see read_env_file). A file
# that fails to source, or stops early (`exit`), is an error whose message goes
# to the log, not only to the terminal.
import_env_file() {
    local file="$1" decls err line
    ensure_work_dir
    err="${WORK_DIR}/env.err"
    if ! decls="$(read_env_file "$file" 2>"$err")" || [[ "$decls" != *"#END" ]]; then
        while IFS= read -r line; do
            log "  ${line}"
        done < "$err"
        die "$file did not load cleanly (see above); it must only assign variables."
    fi
    unset "${ENV_VARS[@]}"
    eval "${decls%"#END"}"
}

load_env() {
    if [ ! -f "$ENV_FILE" ] && [ -f "$LEGACY_ENV_FILE" ]; then
        log "WARNING: using $LEGACY_ENV_FILE, which Firewalla deletes at reboot. Move it: sudo mv $LEGACY_ENV_FILE $ENV_FILE"
        ENV_FILE="$LEGACY_ENV_FILE"
    fi
    [ -f "$ENV_FILE" ] || die "$ENV_FILE not found. Download ntpd-rs.env from the repo to $ENV_FILE first."
    # Check (and later rewrite) the real file, not a symlink pointing at it.
    ENV_FILE="$(readlink -f -- "$ENV_FILE")"

    local owner perms
    owner="$(stat -c '%u' "$ENV_FILE")"
    perms="$(stat -c '%a' "$ENV_FILE")"
    [ "$owner" = "0" ] || die "$ENV_FILE is not owned by root. Refusing to source it."
    # It is sourced by a root script: group/world-writable would be a root escalation.
    if (( (8#$perms & 8#022) != 0 )); then
        die "$ENV_FILE is group/world-writable (mode $perms). Run: chmod 644 $ENV_FILE"
    fi
    # A file saved with Windows line endings puts a carriage return into every
    # value, which fails below with a confusing "malformed entry" message.
    if grep -q $'\r' "$ENV_FILE"; then
        die "$ENV_FILE has Windows (CRLF) line endings. Fix with: sudo sed -i 's/\\r\$//' $ENV_FILE"
    fi

    # The settings must come from one version of the file: an editor may save it
    # while it is being read. The hash is what record_applied_env records later.
    local try after
    for try in 1 2 3; do
        LOADED_ENV_SHA="$(sha256sum -- "$ENV_FILE" | cut -d' ' -f1)"
        import_env_file "$ENV_FILE"
        after="$(sha256sum -- "$ENV_FILE" | cut -d' ' -f1)"
        [ "$after" != "$LOADED_ENV_SHA" ] || break
        [ "$try" -lt 3 ] || die "$ENV_FILE keeps changing while it is being read. Try again once it is saved."
        sleep 1
    done

    # Both lists are optional on their own, but together need at least one source.
    ensure_array_var NTPD_RS_NTS_SERVERS
    ensure_array_var NTPD_RS_NTS_POOLS
    if [ "${#NTPD_RS_NTS_SERVERS[@]}" -eq 0 ] && [ "${#NTPD_RS_NTS_POOLS[@]}" -eq 0 ]; then
        die "No time sources in $ENV_FILE: NTPD_RS_NTS_SERVERS and NTPD_RS_NTS_POOLS are both empty."
    fi

    local entry
    local -A seen_hosts=() seen_pools=()
    for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
        parse_server_entry "$entry" \
            || die "Malformed NTPD_RS_NTS_SERVERS entry '$entry' (expected hostname:ip or hostname, with a valid IPv4/IPv6 address)."
        # Two entries for one name would pin conflicting addresses and count
        # the same server twice.
        [ -z "${seen_hosts[${SERVER_HOST,,}]:-}" ] \
            || die "NTPD_RS_NTS_SERVERS lists ${SERVER_HOST} more than once; keep one entry."
        seen_hosts[${SERVER_HOST,,}]=1
    done
    for entry in "${NTPD_RS_NTS_POOLS[@]}"; do
        parse_pool_entry "$entry" \
            || die "Malformed NTPD_RS_NTS_POOLS entry '$entry' (expected address[:count[:srv|nosrv]], count 1-${MAX_POOL_COUNT})."
        entry="${POOL_ADDR%.}"
        [ -z "${seen_pools[${entry,,}]:-}" ] \
            || die "NTPD_RS_NTS_POOLS lists ${POOL_ADDR%.} more than once; keep one entry."
        seen_pools[${entry,,}]=1
    done
    local count
    count="$(source_count)"
    if [ "$count" -lt "$MIN_AGREEING_SOURCES" ]; then
        log "WARNING: only ${count} time source(s) configured. ntpd-rs normally needs ${MIN_AGREEING_SOURCES} that agree; it is told to accept ${count}, so nothing protects this box and its LAN clients from a server with the wrong time."
    fi

    # Clients left out of the intercept (optional; unset means none).
    ensure_array_var NTPD_RS_INTERCEPT_EXEMPT
    for entry in "${NTPD_RS_INTERCEPT_EXEMPT[@]}"; do
        parse_exempt_entry "$entry" \
            || die "Malformed NTPD_RS_INTERCEPT_EXEMPT entry '$entry' (expected a MAC address aa:bb:cc:dd:ee:ff, an IPv4 or IPv6 address, or an address with /prefix length)."
        if [[ "$EXEMPT_VAL" == */0 ]]; then
            log "WARNING: NTPD_RS_INTERCEPT_EXEMPT entry '$entry' matches every ${EXEMPT_KIND} client: the ${EXEMPT_KIND} intercept is effectively off."
        fi
    done

    : "${NTPD_RS_OBSERVATION_PATH:=/run/ntpd-rs/observe}"
    [[ "$NTPD_RS_OBSERVATION_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]] \
        || die "NTPD_RS_OBSERVATION_PATH must be an absolute path (got '$NTPD_RS_OBSERVATION_PATH')."

    : "${NTPD_RS_VERSION:=}"
    : "${NTPD_RS_DEB_URL:=}"
    : "${NTPD_RS_DEB_SHA256:=}"
    : "${NTPD_RS_VERIFY_RESOLVER:=1.1.1.1}"
    # Unset (env files from before this option) and empty both mean "off".
    : "${NTPD_RS_IPV6_ULA_PREFIX:=off}"
    NTPD_RS_IPV6_ULA_PREFIX="${NTPD_RS_IPV6_ULA_PREFIX,,}"
    case "$NTPD_RS_IPV6_ULA_PREFIX" in
        off|auto) ;;
        *)
            [[ "$NTPD_RS_IPV6_ULA_PREFIX" =~ $ULA_PREFIX_RE ]] \
                || die "NTPD_RS_IPV6_ULA_PREFIX must be \"auto\", \"off\" or a ULA /48 written as three groups, e.g. fd12:3456:789a (got '$NTPD_RS_IPV6_ULA_PREFIX')."
            NTPD_RS_IPV6_ULA_PREFIX="$(canonical_ula_prefix "$NTPD_RS_IPV6_ULA_PREFIX")"
            ;;
    esac
    is_ip "$NTPD_RS_VERIFY_RESOLVER" \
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
    # Not a pipe into grep -q: under pipefail, grep exiting early can fail the
    # pipeline (SIGPIPE) and drop a LAN interface.
    grep -q ' inet ' <<<"$($IP -4 -o addr show dev "$1" 2>/dev/null || true)"
}

# Fixed IPv6 target addresses (NTPD_RS_IPV6_ULA_PREFIX). With only an
# ISP-delegated address on a LAN interface, a prefix change between runs
# leaves the IPv6 DNAT pointing at an address the box no longer has. With a
# prefix, LAN interface n gets <prefix>:<n>::123/128 -- only for ntpd-rs to
# listen on and the DNAT to target: noprefixroute adds no route, and clients
# never learn it (they keep sending to whatever server they use; the DNAT
# rewrites it). Re-added every run (addresses are lost at reboot and on
# Firewalla network restarts, both of which re-run this script). Addresses
# this script added but no longer wants are removed.
#   off            nothing is added (and earlier additions are removed)
#   auto           only for LAN interfaces that have an IPv6 address but no
#                  ULA of their own, with a prefix generated once and kept
#   fdXX:XXXX:XXXX that prefix, on every LAN interface
sync_static_ula() {
    local iface addr n line want mode="${NTPD_RS_IPV6_ULA_PREFIX:-off}" prefix=""
    local -a desired=() keep=()
    STATIC_ULA=()
    case "$mode" in
        off)  ;;
        auto) prefix="$(saved_ula_prefix)"
              prefix="$(auto_ula_prefix "$prefix")" || mode=off ;;
        *)    prefix="$mode" ;;
    esac
    # 1. Which addresses this run wants (no changes yet).
    if [ "$mode" != off ] && [ -n "$prefix" ]; then
        n=0
        for iface in "${LAN_IFACES[@]}"; do
            # Position in LAN_IFACES, counted before the auto check, so an
            # interface that doesn't need one doesn't move the others.
            n=$((n + 1))
            if [ "$mode" = auto ] && ! auto_needs_fixed_addr "$iface" "$prefix"; then
                continue
            fi
            desired+=("${iface} ${prefix}:$(printf '%x' "$n")::123")
        done
    fi
    # 2. Remove what earlier runs added and this one doesn't want. Before
    #    adding: a stale entry spelled differently (an older, non-canonical
    #    prefix) can be the same address, and deleting it after the add
    #    would remove the address just added.
    if [ -f "$STATIC_ULA_FILE" ]; then
        while read -r iface addr; do
            [ -n "$addr" ] || continue
            want=0
            for line in "${desired[@]}"; do
                [ "$line" != "${iface} ${addr}" ] || want=1
            done
            [ "$want" -eq 1 ] || $IP -6 addr del "${addr}/128" dev "$iface" 2>/dev/null || true
        done < "$STATIC_ULA_FILE"
    fi
    # 3. Add (or keep) the wanted ones. Recorded first: a run killed right after
    #    the add would leave an address --rollback knows nothing about.
    if [ "${#desired[@]}" -gt 0 ]; then
        save_static_ula "${desired[@]}"
    fi
    for line in "${desired[@]}"; do
        iface="${line%% *}"
        addr="${line#* }"
        if $IP -6 addr replace "${addr}/128" dev "$iface" noprefixroute nodad 2>/dev/null; then
            STATIC_ULA["$iface"]="$addr"
            keep+=("$line")
        else
            log "WARNING: could not add ${addr} to ${iface}; using its own IPv6 address instead."
        fi
    done
    if [ "${#keep[@]}" -eq 0 ]; then
        rm -f -- "$STATIC_ULA_FILE"
        return 0
    fi
    save_static_ula "${keep[@]}"
}

# Records "iface address" lines in STATIC_ULA_FILE. Best effort.
save_static_ula() {
    ensure_work_dir
    printf '%s\n' "$@" > "${WORK_DIR}/static-ula"
    write_if_changed "$STATIC_ULA_FILE" "${WORK_DIR}/static-ula" 644 \
        || log "WARNING: could not write ${STATIC_ULA_FILE}; --rollback will not know to remove $*."
}

# Prints ULA prefix $1 (already validated) the way `ip` prints addresses:
# lower case, no leading zeros in a group (fd00:0abc:0000 -> fd00:abc:0).
# Addresses built from it are compared with `ip` output, so a stored
# "0abc" would never match the "abc" that `ip` shows.
canonical_ula_prefix() {
    local g out="" 
    local -a groups
    IFS=: read -r -a groups <<<"${1,,}"
    for g in "${groups[@]}"; do
        g="${g#"${g%%[!0]*}"}"
        out="${out:+${out}:}${g:-0}"
    done
    printf '%s' "$out"
}

# Prints the prefix saved by "auto" mode, if there is a valid one.
saved_ula_prefix() {
    local p
    p="$(head -c 64 "$ULA_PREFIX_FILE" 2>/dev/null | tr -d '[:space:]' || true)"
    p="${p,,}"
    if [[ "$p" =~ $ULA_PREFIX_RE ]]; then
        canonical_ula_prefix "$p"
    fi
    return 0
}

# True if "auto" mode should give LAN interface $1 a fixed address: IPv6 is
# on and it has no ULA of its own (a ULA is stable already, and is what
# discover_network prefers). Addresses this script added -- under prefix $2,
# or listed in STATIC_ULA_FILE from an earlier prefix -- don't count.
# Before a prefix exists ($2 empty) the interface must also have a global
# address, so a box without IPv6 never gets one. Once it exists, a missing
# global address no longer matters: at boot this script often runs before
# DHCPv6 prefix delegation has finished, and dropping the fixed address then
# would leave IPv6 NTP unintercepted until the next run.
auto_needs_fixed_addr() {
    local iface="$1" prefix="$2" a ours="" has_global=0
    [ "$(cat "${SYS_IPV6_DIR}/${iface}/disable_ipv6" 2>/dev/null || echo 0)" != 1 ] || return 1
    ours="$(awk '{print " " tolower($2) " "}' "$STATIC_ULA_FILE" 2>/dev/null | tr -d '\n' || true)"
    while read -r a; do
        a="${a,,}"
        [ -n "$a" ] || continue
        [ -z "$prefix" ] || [[ "$a" != "${prefix}:"* ]] || continue
        [[ "$ours" != *" ${a} "* ]] || continue
        [[ "$a" =~ ^f[cd] ]] && return 1
        has_global=1
    done < <($IP -6 -o addr show dev "$iface" scope global -tentative -deprecated 2>/dev/null \
             | awk '{print $4}' | cut -d'/' -f1 || true)
    [ -n "$prefix" ] || [ "$has_global" -eq 1 ]
}

# Prints the prefix "auto" mode uses: $1 if it is set, otherwise -- only if
# some LAN interface needs a fixed address -- a new random ULA /48, saved
# under CONFIG_HOME so it survives reboots. Prints nothing if none is needed.
# Returns 1 (and prints nothing) if a new prefix couldn't be saved: using one
# that is forgotten again would change the address on every run.
auto_ula_prefix() {
    local prefix="$1" iface hex
    if [ -z "$prefix" ]; then
        for iface in "${LAN_IFACES[@]}"; do
            if auto_needs_fixed_addr "$iface" ""; then
                prefix="needed"
                break
            fi
        done
        [ -n "$prefix" ] || return 0
        hex="$(od -An -N5 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || true)"
        prefix="fd${hex:0:2}:${hex:2:4}:${hex:6:4}"
        if [[ "$prefix" =~ $ULA_PREFIX_RE ]]; then
            prefix="$(canonical_ula_prefix "$prefix")"
        else
            log "WARNING: could not generate an IPv6 ULA prefix; the IPv6 intercept uses the interface's own address."
            return 1
        fi
        ensure_work_dir
        printf '%s\n' "$prefix" > "${WORK_DIR}/ula-prefix"
        if ! write_if_changed "$ULA_PREFIX_FILE" "${WORK_DIR}/ula-prefix" 644; then
            log "WARNING: could not save ${ULA_PREFIX_FILE}; the IPv6 intercept uses the interface's own address."
            return 1
        fi
        log "Generated IPv6 ULA prefix ${prefix} (saved in ${ULA_PREFIX_FILE}) for the fixed IPv6 NTP address."
    fi
    printf '%s' "$prefix"
}

# --rollback: removes the fixed IPv6 addresses this script added.
remove_static_ula() {
    local iface addr rc=0
    [ -f "$STATIC_ULA_FILE" ] || return 0
    while read -r iface addr; do
        [ -n "$addr" ] || continue
        # `ip ... to` parses the address, so this works whatever spelling the
        # state file has (files from older versions may hold leading zeros).
        $IP -6 addr del "${addr}/128" dev "$iface" 2>/dev/null || true
        if [ -n "$($IP -6 addr show dev "$iface" to "${addr}/128" 2>/dev/null || true)" ]; then
            log "ERROR: could not remove ${addr} from ${iface}."
            rc=1
        fi
    done < "$STATIC_ULA_FILE"
    [ "$rc" -ne 0 ] || rm -f -- "$STATIC_ULA_FILE"
    return "$rc"
}

# Interfaces holding an IPv4 default route in routing table $1 ("main" or
# "all"), space-separated.
default_route_ifaces() {
    { $IP -4 route show default table "$1" 2>/dev/null || true; } \
        | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u | tr '\n' ' '
}

# Fills LAN_IFACES with the interfaces to serve: LAN bridges, else plain NICs.
find_lan_ifaces() {
    local wan_ifaces iface
    wan_ifaces="$(default_route_ifaces main)"

    LAN_IFACES=()
    for iface in $($IP -o link show type bridge 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1); do
        if ! is_excluded_iface "$iface" "$wan_ifaces" && has_ipv4 "$iface"; then
            LAN_IFACES+=("$iface")
        fi
    done
    if [ "${#LAN_IFACES[@]}" -eq 0 ]; then
        # Plain NICs are where a WAN hides: also count default routes from
        # Firewalla's policy tables (the main table may have none, e.g. while
        # the WAN is still coming up), so a WAN NIC is never served/intercepted.
        wan_ifaces="${wan_ifaces} $(default_route_ifaces all)"
        for iface in $($IP -o link show 2>/dev/null | awk -F': ' '$2 ~ /^(eth|en|wl)/ {print $2}' | cut -d'@' -f1); do
            if ! is_excluded_iface "$iface" "$wan_ifaces" && has_ipv4 "$iface"; then
                LAN_IFACES+=("$iface")
            fi
        done
    fi
}

# Populates LAN_IFACES, LAN_V4_ADDRS and LAN_V6_TARGET.
discover_network() {
    local iface addr v6 waited=0
    # Nothing runs the script again if this fails at boot, so don't give up on
    # a network that is still coming up.
    find_lan_ifaces
    while [ "${#LAN_IFACES[@]}" -eq 0 ] && [ "$waited" -lt "$LAN_WAIT_SECONDS" ]; do
        [ "$waited" -gt 0 ] || log "No LAN interface has an IPv4 address yet; waiting up to ${LAN_WAIT_SECONDS}s..."
        sleep 5
        waited=$((waited + 5))
        find_lan_ifaces
    done
    [ "${#LAN_IFACES[@]}" -gt 0 ] || die "No LAN interfaces detected. Cannot configure ntpd-rs."

    sync_static_ula

    LAN_V4_ADDRS=()
    LAN_V6_TARGET=()
    for iface in "${LAN_IFACES[@]}"; do
        while read -r addr; do
            [ -n "$addr" ] && LAN_V4_ADDRS+=("$addr")
        done < <($IP -4 -o addr show dev "$iface" | awk '{print $4}' | cut -d'/' -f1)

        # Our fixed address first, then any ULA (fc00::/7), then a delegated
        # global address (which changes with the ISP's prefix).
        if [ -n "${STATIC_ULA[$iface]:-}" ]; then
            LAN_V6_TARGET["$iface"]="${STATIC_ULA[$iface]}"
            continue
        fi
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
    if [ "${#to_purge[@]}" -eq 0 ]; then
        rm -f -- "$PURGE_MEMO_FILE"
        return 0
    fi

    # A purge that was skipped or failed before would only be skipped or fail
    # again, after another apt-get update (apt-get.sh runs one per call), on
    # every boot. Retry only once the installed versions change.
    local memo
    memo="$(for pkg in "${to_purge[@]}"; do
                printf '%s=%s\n' "$pkg" "$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
            done)"
    if [ -f "$PURGE_MEMO_FILE" ] && [ "$(cat "$PURGE_MEMO_FILE" 2>/dev/null)" = "$memo" ]; then
        log "Purge of ${to_purge[*]} was skipped or failed before; not retrying until those packages change (they stay masked and apt-pinned)."
        return 0
    fi

    # `apt-get purge -y` also removes every package that depends on these,
    # without asking. Simulate first and only purge if nothing else would go.
    local sim extra
    if ! sim="$(run_apt -nu -s purge "${to_purge[@]}" 2>&1)"; then
        # Not remembered: this can be transient (apt lock, network).
        log "WARNING: apt cannot plan purging ${to_purge[*]}; skipping it (the services stay masked and apt-pinned)."
        return 0
    fi
    extra="$(awk '$1 == "Purg" || $1 == "Remv" { sub(/:.*/, "", $2); print $2 }' <<<"$sim" \
        | grep -vxF -f <(printf '%s\n' "${to_purge[@]}") | sort -u | tr '\n' ' ' || true)"
    if [ -n "$extra" ]; then
        log "WARNING: purging ${to_purge[*]} would also remove: ${extra% }. Skipping the purge (the services stay masked and apt-pinned)."
        save_purge_memo "$memo"
        return 0
    fi

    log "Purging: ${to_purge[*]}..."
    # Judged by what dpkg reports afterwards. A non-zero exit with the package
    # gone means only the copy on the underlying disk failed (RAM-overlay
    # boxes); the package then returns at reboot and is simply purged again.
    run_apt -nu purge -y "${to_purge[@]}" || true
    local left=0
    for pkg in "${to_purge[@]}"; do
        if pkg_present "$pkg"; then
            log "WARNING: $pkg is still installed (its service stays masked and apt-pinned)."
            left=1
        else
            log "Purged $pkg."
        fi
    done
    if [ "$left" -eq 1 ]; then
        save_purge_memo "$memo"
    else
        rm -f -- "$PURGE_MEMO_FILE"
    fi
}

# Records the package=version list of a purge that was skipped or failed.
save_purge_memo() {
    ensure_work_dir
    if ! { printf '%s\n' "$1" > "${WORK_DIR}/purge-memo" \
           && write_if_changed "$PURGE_MEMO_FILE" "${WORK_DIR}/purge-memo" 644; }; then
        log "WARNING: could not write ${PURGE_MEMO_FILE}; the purge will be retried next run."
    fi
}

# True if a package's files are on disk (installed, or marked for removal but
# not yet removed). Packages with only leftover config files don't count.
pkg_present() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" installed" ]]
}

# apt-get.sh (Firewalla's, AGPL): runs `timeout 60 apt-get update` unless
# -nu (and exits 1 without installing if that fails), `dpkg --configure -a`,
# then `timeout 60 apt-get <args>` with the arguments unquoted; on RAM-overlay
# boxes it repeats that inside overlayroot-chroot (with /log bind-mounted)
# and exits non-zero if that copy fails. Output also goes to
# /home/pi/logs/apt-get.log.
#
# Every package change goes through Firewalla's apt-get.sh, never plain
# apt-get or dpkg: on boxes whose root is a RAM overlay, the wrapper also
# applies the change to the underlying disk (overlayroot-chroot), and it
# repairs an interrupted dpkg run (`dpkg --configure -a`) before each call.
# It finds out which kind of box this is from ${FIREWALLA_HOME}/platform, and
# `sudo` (this script re-runs itself with it) clears FIREWALLA_HOME -- without
# it, a package would land only in the overlay and vanish at reboot. Plain
# apt-get is never used as a fallback for the same reason. Read-only queries
# (dpkg-query, dpkg-deb, dpkg --print-architecture) don't need the wrapper.
run_apt() {
    if [ ! -x "$APT_GET_WRAPPER" ]; then
        log "ERROR: ${APT_GET_WRAPPER} not found; refusing to change packages with plain apt-get (changes would not survive a reboot)."
        return 1
    fi
    FIREWALLA_HOME="${FIREWALLA_HOME:-$FIREWALLA_HOME_DIR}" DEBIAN_FRONTEND=noninteractive \
        "$APT_GET_WRAPPER" "$@"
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
        head -n1 "$LEGACY_URL_FILE" | tr -d '[:space:]'
    elif [ -s "$LEGACY_ETC_URL_FILE" ]; then
        log "Using legacy $LEGACY_ETC_URL_FILE; set NTPD_RS_VERSION in $ENV_FILE instead."
        head -n1 "$LEGACY_ETC_URL_FILE" | tr -d '[:space:]'
    else
        official_package_url "$DEFAULT_NTPD_RS_VERSION"
    fi
}

validate_url() {
    [[ "$1" =~ ^https://[^[:space:]]+\.deb$ ]] || die "Package URL must be an https:// link to a .deb (got '$1')."
}

# Bounded in total time (a stalled transfer would otherwise hold the run lock
# forever) and https-only, redirects included.
download_file() {
    local url="$1" dest="$2"
    rm -f -- "$dest"
    if command -v curl &>/dev/null; then
        # --max-time alone starts over with every retry.
        timeout --foreground "$DOWNLOAD_MAX_TIME" curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 5 \
            --connect-timeout 15 --max-time "$DOWNLOAD_MAX_TIME" -o "$dest" "$url"
    elif command -v wget &>/dev/null; then
        timeout --foreground "$DOWNLOAD_MAX_TIME" wget -q --https-only --tries=3 --timeout=15 -O "$dest" "$url"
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
    # The control fields above sit at the start of the archive, so a truncated
    # download still passes them. Read the whole payload: without a SHA256 to
    # check (custom URL) this is the only thing that catches it.
    if ! dpkg-deb --fsys-tarfile "$deb" >/dev/null 2>&1; then
        log "ERROR: the downloaded package is incomplete or corrupt."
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

# Records which URL and version were installed, so later runs skip the download.
# Line 1: URL, line 2: package version.
record_installed() {
    local url="$1" version="$2"
    printf '%s\n%s\n' "$url" "$version" > "${WORK_DIR}/installed-url" \
        && write_if_changed "$INSTALLED_URL_FILE" "${WORK_DIR}/installed-url" 644
}

# Downloads, verifies and installs. Returns non-zero (never exits) on failure.
# Runs inside an `if`, where set -e is off, so every step is checked explicitly.
install_package() {
    local url="$1" deb attempt want_version rc
    local -a update_opt=()
    ensure_work_dir
    if [ -z "$DEB_DIR" ]; then
        DEB_DIR="$(mktemp -d "${DEB_BASE}/ntpd-rs-installer.XXXXXX")" \
            || { log "ERROR: cannot create a download directory in ${DEB_BASE}."; return 1; }
        # Readable by apt's _apt sandbox user.
        chmod 755 "$DEB_DIR" || return 1
    fi
    # Fixed name: apt-get.sh passes its arguments on unquoted, so a file name
    # taken from a custom URL could be split or glob-expanded there.
    deb="${DEB_DIR}/ntpd-rs.deb"

    log "Downloading ntpd-rs from: ${url}"
    download_file "$url" "$deb" || { log "ERROR: download failed."; return 1; }
    chmod 644 "$deb" || return 1
    verify_package "$deb" "$url" || return 1

    want_version="$(dpkg-deb -f "$deb" Version)" || return 1
    # An install cut off by power loss leaves dpkg half-done; apt-get.sh runs
    # `dpkg --configure -a` before each attempt, which repairs it.
    for attempt in 1 2 3; do
        log "Install attempt ${attempt}/3..."
        rc=0
        run_apt "${update_opt[@]}" -y -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}" \
            -o Dpkg::Options::=--force-confold --allow-downgrades install "$deb" || rc=$?
        if package_installed && [ "$(installed_version)" = "$want_version" ]; then
            if [ "$rc" -ne 0 ]; then
                # apt-get.sh fails after the live install when the copy on the
                # underlying disk (RAM-overlay boxes) fails, so this version
                # may not survive a reboot. Leave it unrecorded: the next run
                # installs it again.
                log "WARNING: ntpd-rs ${want_version} is running, but apt-get.sh exited ${rc} (see /home/pi/logs/apt-get.log); it may be gone after a reboot. The next run installs it again."
                return 0
            fi
            log "ntpd-rs ${want_version} installed."
            # Without the record the next run downloads and reinstalls again.
            record_installed "$url" "$want_version" \
                || log "WARNING: could not write ${INSTALLED_URL_FILE}; the next run will reinstall the package."
            return 0
        fi
        # apt-get.sh stops before installing when its `apt-get update` fails
        # (no WAN yet at boot, one broken repository). A local .deb doesn't
        # need fresh package lists, so retry without the update.
        update_opt=(-nu)
        [ "$attempt" -lt 3 ] && sleep 10
    done
    log "ERROR: failed to install ntpd-rs."
    return 1
}

# True if ntpd-rs 1.x is installed from $1 and is still the version that was
# installed from it (a package changed by hand since then is reinstalled).
installed_from_url() {
    local url="$1" current rec_url="" rec_version=""
    current="$(installed_version)"
    package_installed && [[ "$current" == 1.* ]] || return 1
    if [ -f "$INSTALLED_URL_FILE" ]; then
        { IFS= read -r rec_url; IFS= read -r rec_version; } < "$INSTALLED_URL_FILE" || true
    fi
    [ "$rec_url" = "$url" ] || return 1
    # Files written by older versions of this script hold only the URL.
    [ -z "$rec_version" ] || [ "$rec_version" = "$current" ]
}

ensure_package() {
    local url="$1"
    ensure_work_dir
    if installed_from_url "$url"; then
        log "ntpd-rs $(installed_version) already installed from the configured URL."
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
# Prints file $1 without our marked block(s). Returns 1 and prints nothing if
# the markers don't form clean BEGIN/END pairs (a BEGIN without an END, an END
# without a BEGIN, or nested BEGINs): guessing where such a block ends could
# delete unrelated lines, so the caller must leave the file alone.
strip_hosts_block() {
    awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '
        $0 == b { if (inblk) { bad = 1; exit } inblk = 1; next }
        $0 == e { if (!inblk) { bad = 1; exit } inblk = 0; next }
        inblk   { next }
                { out = out $0 ORS }
        END     { if (bad || inblk) exit 1; printf "%s", out }
    ' "$1"
}

HOSTS_MARKER_WARNING="has an unmatched '${HOSTS_BEGIN}' / '${HOSTS_END}' marker, so it was left unchanged. Remove the stray marker line by hand"

apply_hosts_block() {
    local tmp="${WORK_DIR}/hosts" base="${WORK_DIR}/hosts.base" entry
    if [ ! -f "$HOSTS_FILE" ]; then
        : > "$base"
    elif ! strip_hosts_block "$HOSTS_FILE" > "$base"; then
        log "WARNING: ${HOSTS_FILE} ${HOSTS_MARKER_WARNING}; until then the pinned addresses there are not updated."
        return 0
    fi
    {
        cat "$base"
        echo "$HOSTS_BEGIN"
        # Only servers with a pinned IP. Unpinned servers and pools are left to
        # DNS: pool members are discovered at run time and can't be pinned.
        for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
            parse_server_entry "$entry"
            [ -n "$SERVER_IP" ] || continue
            printf '%-16s %s\n' "$SERVER_IP" "$SERVER_HOST"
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
    local entry addr iface count
    echo "# ntpd-rs NTS configuration for Firewalla."
    echo "# Generated by ${SCRIPT_NAME} from ${ENV_FILE} -- edit that file, not this one."
    echo ""
    echo "[observability]"
    echo "observation-path = \"${NTPD_RS_OBSERVATION_PATH}\""
    echo ""
    # Only below the default: `ntp-ctl validate` refuses fewer sources than
    # that, so an env file that --validate accepted could not be applied, and
    # after the next reboot (no old ntp.toml) nothing would be set up at all.
    count="$(source_count)"
    if [ "$count" -lt "$MIN_AGREEING_SOURCES" ]; then
        echo "[synchronization]"
        echo "minimum-agreeing-sources = ${count}"
        echo ""
    fi
    for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
        parse_server_entry "$entry"
        echo "[[source]]"
        echo "mode = \"nts\""
        echo "address = \"${SERVER_HOST}\""
        echo ""
    done
    # Each pool counts as POOL_COUNT sources. With SRV resolution ntpd-rs looks
    # up _ntske._tcp.<address> and only accepts DNSSEC-validated answers.
    for entry in "${NTPD_RS_NTS_POOLS[@]}"; do
        parse_pool_entry "$entry"
        echo "[[source]]"
        echo "mode = \"nts-pool\""
        echo "enable-srv-resolution = ${POOL_SRV}"
        echo "address = \"${POOL_ADDR}\""
        echo "count = ${POOL_COUNT}"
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
    if [ -n "$ctl" ] && ! timeout "$NTP_CTL_TIMEOUT" "$ctl" validate --config "$tmp" >/dev/null 2>&1; then
        timeout "$NTP_CTL_TIMEOUT" "$ctl" validate --config "$tmp" >&2 || true
        if [ "${#NTPD_RS_NTS_POOLS[@]}" -gt 0 ]; then
            log "NOTE: NTS pools (mode \"nts-pool\" with SRV resolution) need ntpd-rs 1.8.0 or newer."
        fi
        die "Generated ntp.toml failed 'ntp-ctl validate'; leaving $NTPD_CONFIG unchanged."
    fi
    # Keep the running config so a new one that validates but won't start can
    # be backed out (see restore_previous_config).
    PREV_NTP_CONFIG=""
    if [ -f "$NTPD_CONFIG" ] && ! cmp -s "$tmp" "$NTPD_CONFIG"; then
        PREV_NTP_CONFIG="${WORK_DIR}/ntp.toml.prev"
        cp -- "$NTPD_CONFIG" "$PREV_NTP_CONFIG"
    fi
    write_if_changed "$NTPD_CONFIG" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Wrote $NTPD_CONFIG."
        CONFIG_CHANGED=1
    fi
}

apply_unit_override() {
    local dir="${SYSTEMD_DIR}/${NTPD_SERVICE}.service.d" tmp="${WORK_DIR}/override.conf" changed=0
    cat > "$tmp" <<EOF
[Unit]
Conflicts=chrony.service chronyd.service ntp.service ntpsec.service systemd-timesyncd.service

[Service]
RuntimeDirectory=ntpd-rs
# The upstream unit ships Restart=no; this script only runs at boot and on
# Firewalla service restarts, so let systemd recover crashes in between.
Restart=on-failure
RestartSec=10s
# LAN NTP is intercepted only while ntpd-rs runs: the chains are emptied
# whenever it stops (crash included) and reloaded from what the last run of
# ${CANONICAL_NAME} saved when it starts. "+" runs these as root whatever
# User= the upstream unit sets; "-" ignores failures (no saved rules yet, no
# IPv6 nat table).
ExecStartPost=-+${IPTABLES_RESTORE} -w ${IPT_WAIT_SECONDS} --noflush ${INTERCEPT_V4_FILE}
ExecStartPost=-+${IP6TABLES_RESTORE} -w ${IPT_WAIT_SECONDS} --noflush ${INTERCEPT_V6_FILE}
ExecStopPost=-+${IPTABLES} -w ${IPT_WAIT_SECONDS} -t nat -F ${NAT_CHAIN}
ExecStopPost=-+${IP6TABLES} -w ${IPT_WAIT_SECONDS} -t nat -F ${NAT_CHAIN}
EOF
    write_if_changed "${dir}/override.conf" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Updated ${dir}/override.conf."
        changed=1
    fi
    apply_sandbox "$dir"
    [ "$WRITE_CHANGED" -eq 0 ] || changed=1
    # Also catches a run that wrote the file but died before the reload: the
    # file is unchanged now, but systemd still runs the old unit definition.
    if [ "$changed" -eq 1 ] \
       || [ "$($SYSTEMCTL show -p NeedDaemonReload --value "${NTPD_SERVICE}.service" 2>/dev/null || true)" = "yes" ]; then
        [ "$MARK_RESTART" -eq 0 ] || mark_restart_pending
        $SYSTEMCTL daemon-reload
        CONFIG_CHANGED=1
    fi
}

# Prints the drop-in that limits what ntpd-rs can do. It answers packets from the
# whole LAN and from servers on the internet, so if a flaw in it is ever used,
# the intruder should find a process that can set the clock and little else. The
# upstream 1.x unit has none of this; the settings are those of upstream's own
# "strict" unit for 2.x, less the ones that depend on how it was built or
# configured: ProtectSystem=full instead of strict, as the observation path can
# be anywhere, and no system call list.
render_sandbox() {
    cat <<EOF
# Generated by ${CANONICAL_NAME}. To change a setting, put it in a drop-in of
# your own in this directory whose name sorts after this one (e.g. local.conf).
[Service]
NoNewPrivileges=yes
CapabilityBoundingSet=CAP_SYS_TIME CAP_NET_BIND_SERVICE
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectProc=invisible
ProtectControlGroups=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RemoveIPC=yes
RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_INET AF_INET6
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
SystemCallArchitectures=native
EOF
}

# Writes the sandbox drop-in to directory $1 and sets WRITE_CHANGED, unless
# ntpd-rs has failed to start with this very one before. Named to sort first, so
# the user's own drop-ins win.
apply_sandbox() {
    local file="$1/10-sandbox.conf" tmp="${WORK_DIR}/10-sandbox.conf"
    WRITE_CHANGED=0
    render_sandbox > "$tmp"
    if [ "$(cat "$SANDBOX_MEMO_FILE" 2>/dev/null || true)" = "$(sha256sum < "$tmp")" ]; then
        return 0
    fi
    write_if_changed "$file" "$tmp" 644
    if [ "$WRITE_CHANGED" -eq 1 ]; then
        log "Updated ${file} (limits what ntpd-rs can do)."
    fi
}

# After a failed start: takes the sandbox away and tries again, in case the
# kernel or systemd of this box can't do something in it. Time sync matters more
# than the sandbox. Returns 1 if that wasn't it; the drop-in is then put back.
start_without_sandbox() {
    local file="${SYSTEMD_DIR}/${NTPD_SERVICE}.service.d/10-sandbox.conf"
    [ -f "$file" ] || return 1
    mv -f -- "$file" "${WORK_DIR}/sandbox.removed" || return 1
    $SYSTEMCTL daemon-reload
    if $SYSTEMCTL restart "$NTPD_SERVICE"; then
        log "WARNING: ${NTPD_SERVICE} does not start with ${file} on this box, so it runs without. It is not tried again until this script changes it."
        sha256sum < "${WORK_DIR}/sandbox.removed" > "$SANDBOX_MEMO_FILE" 2>/dev/null \
            || log "WARNING: could not write ${SANDBOX_MEMO_FILE}; the next run tries the sandbox again."
        return 0
    fi
    mv -f -- "${WORK_DIR}/sandbox.removed" "$file" || true
    $SYSTEMCTL daemon-reload
    return 1
}

# ─────────────────── INTERCEPT RULES ──────────────────────
# All rules live in our own nat chain, rebuilt on every run, so interface or
# address changes never leave stale rules behind.
LEGACY_RULE_RE='^-A PREROUTING -i [^ ]+ -p udp -m udp --dport 123 -j REDIRECT --to-ports 123$'

remove_legacy_rules() {
    local tool="$1" line
    local -a args
    # Rules added by earlier versions of this script directly in PREROUTING.
    while read -r line; do
        read -r -a args <<< "${line/#-A /-D }"
        ipt "$tool" -t nat "${args[@]}" >/dev/null 2>&1 || true
    done < <(ipt "$tool" -t nat -S PREROUTING 2>/dev/null | grep -E "$LEGACY_RULE_RE" || true)
}

# Replaces the contents of our nat chain with the given rules (one rule spec
# per argument, without "-A CHAIN") in one iptables-restore transaction, so a
# failure or an interrupted run never leaves the chain half-built. "--noflush"
# keeps the rest of the table; the ":CHAIN" line creates or empties our chain.
# Falls back to flush + append where iptables-restore can't be used.
nat_payload() {
    local spec
    printf '*nat\n:%s - [0:0]\n' "$NAT_CHAIN"
    for spec in "$@"; do
        printf -- '-A %s %s\n' "$NAT_CHAIN" "$spec"
    done
    printf 'COMMIT\n'
}

fill_nat_chain() {
    local tool="$1" restore="$2" spec
    local -a args
    shift 2
    if [ -x "$restore" ] \
       && nat_payload "$@" | "$restore" -w "$IPT_WAIT_SECONDS" --noflush >/dev/null; then
        return 0
    fi
    log "NOTE: $(basename "$restore") unavailable or failed; rebuilding ${NAT_CHAIN} rule by rule."
    # Some iptables builds (Firewalla's included) echo the rule on stdout for
    # -C/-A/-N; discard it so it doesn't clutter the run output.
    ipt "$tool" -t nat -N "$NAT_CHAIN" >/dev/null 2>&1 || true
    ipt "$tool" -t nat -F "$NAT_CHAIN" >/dev/null
    for spec in "$@"; do
        read -r -a args <<<"$spec"
        ipt "$tool" -t nat -A "$NAT_CHAIN" "${args[@]}" >/dev/null
    done
}

# Fills the chain first (a jump to a missing chain is an error), then makes
# sure PREROUTING jumps to it exactly once.
install_nat_chain() {
    local tool="$1" restore="$2" saved="$3"
    shift 3
    remove_legacy_rules "$tool"
    fill_nat_chain "$tool" "$restore" "$@"
    ipt "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1 \
        || ipt "$tool" -t nat -A PREROUTING -j "$NAT_CHAIN" >/dev/null
    save_nat_payload "$saved" "$@"
}

# Saves the chain contents for the unit's ExecStartPost. Best effort: without
# the file, a crash-restart between runs leaves the intercept off (fail open)
# until the next run.
save_nat_payload() {
    local saved="$1" tmp
    shift
    ensure_work_dir
    tmp="${WORK_DIR}/$(basename -- "$saved")"
    if ! { nat_payload "$@" > "$tmp" && write_if_changed "$saved" "$tmp" 600; }; then
        log "WARNING: could not save ${saved}; after a crash ntpd-rs restarts without the intercept until the next run."
    fi
}

# Prints the RETURN rules that leave the NTPD_RS_INTERCEPT_EXEMPT clients out
# of the intercept, one rule spec per line, for address family $1 (ipv4 or
# ipv6) and iptables tool $2. They go first in the chain: a RETURN there
# sends the packet on, unchanged, to wherever the client addressed it. MAC
# entries need the xt_mac match; if the kernel lacks it they are skipped with
# a warning (those clients then stay intercepted, as before).
exempt_rule_specs() {
    local family="$1" tool="$2" entry mac_ok=-1
    for entry in "${NTPD_RS_INTERCEPT_EXEMPT[@]}"; do
        parse_exempt_entry "$entry"
        case "$EXEMPT_KIND" in
            mac)
                if [ "$mac_ok" -eq -1 ]; then
                    mac_ok=0
                    ! mac_match_supported "$tool" || mac_ok=1
                    [ "$mac_ok" -eq 1 ] || log "WARNING: $(basename "$tool") has no MAC match; MAC entries in NTPD_RS_INTERCEPT_EXEMPT are ignored for ${family} (use IP addresses instead)." >&2
                fi
                [ "$mac_ok" -eq 1 ] || continue
                printf -- '-p udp --dport 123 -m mac --mac-source %s -j RETURN\n' "$EXEMPT_VAL"
                ;;
            "$family")
                printf -- '-s %s -p udp --dport 123 -j RETURN\n' "$EXEMPT_VAL"
                ;;
        esac
    done
}

# True if iptables tool $1 can match on a source MAC address in the nat table.
mac_match_supported() {
    local tool="$1" chain="NTPD_RS_PROBE" rc=1
    ipt "$tool" -t nat -N "$chain" >/dev/null 2>&1 || ipt "$tool" -t nat -F "$chain" >/dev/null 2>&1 || true
    if ipt "$tool" -t nat -A "$chain" -p udp --dport 123 -m mac --mac-source 00:00:00:00:00:00 -j RETURN >/dev/null 2>&1; then
        rc=0
    fi
    ipt "$tool" -t nat -F "$chain" >/dev/null 2>&1 || true
    ipt "$tool" -t nat -X "$chain" >/dev/null 2>&1 || true
    return "$rc"
}

apply_intercept_rules() {
    local iface line
    local -a specs=() exempt=()
    for iface in "${LAN_IFACES[@]}"; do
        log "IPv4 intercept on ${iface} -> local ntpd-rs"
        specs+=("-i ${iface} -p udp --dport 123 -j REDIRECT --to-ports 123")
    done
    while read -r line; do
        [ -z "$line" ] || exempt+=("$line")
    done < <(exempt_rule_specs ipv4 "$IPTABLES")
    if [ "${#exempt[@]}" -gt 0 ]; then
        log "${#exempt[@]} IPv4 NTP intercept exemption(s) (NTPD_RS_INTERCEPT_EXEMPT)"
        specs=("${exempt[@]}" "${specs[@]}")
    fi
    install_nat_chain "$IPTABLES" "$IPTABLES_RESTORE" "$INTERCEPT_V4_FILE" "${specs[@]}"

    if ! ipt "$IP6TABLES" -t nat -S PREROUTING &>/dev/null; then
        log "WARNING: ip6tables nat table unavailable; IPv6 NTP is not intercepted."
        rm -f -- "$INTERCEPT_V6_FILE"
        return 0
    fi
    # IPv6 uses DNAT to the exact address ntpd-rs listens on: REDIRECT would
    # pick the interface's first address, which may not be one we bind.
    specs=()
    for iface in "${LAN_IFACES[@]}"; do
        [ -n "${LAN_V6_TARGET[$iface]:-}" ] || continue
        log "IPv6 intercept on ${iface} -> [${LAN_V6_TARGET[$iface]}]:123"
        specs+=("-i ${iface} -p udp --dport 123 -j DNAT --to-destination [${LAN_V6_TARGET[$iface]}]:123")
    done
    exempt=()
    if [ "${#specs[@]}" -gt 0 ]; then
        while read -r line; do
            [ -z "$line" ] || exempt+=("$line")
        done < <(exempt_rule_specs ipv6 "$IP6TABLES")
        if [ "${#exempt[@]}" -gt 0 ]; then
            log "${#exempt[@]} IPv6 NTP intercept exemption(s) (NTPD_RS_INTERCEPT_EXEMPT)"
            specs=("${exempt[@]}" "${specs[@]}")
        fi
    fi
    install_nat_chain "$IP6TABLES" "$IP6TABLES_RESTORE" "$INTERCEPT_V6_FILE" "${specs[@]}"
}

# Removes every intercept rule. Best effort; returns 1 if any rule is still
# there afterwards (so --rollback can say so instead of claiming success).
remove_intercept_rules() {
    local tool left=0
    # First, so a restart of ntpd-rs can't put the rules back.
    rm -f -- "$INTERCEPT_V4_FILE" "$INTERCEPT_V6_FILE" || left=1
    for tool in "$IPTABLES" "$IP6TABLES"; do
        ipt "$tool" -t nat -S PREROUTING &>/dev/null || continue   # no nat table (IPv6)
        remove_legacy_rules "$tool"
        # Bounded: a delete that keeps failing must not loop forever.
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            ipt "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1 || break
            ipt "$tool" -t nat -D PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1 || true
        done
        ipt "$tool" -t nat -F "$NAT_CHAIN" >/dev/null 2>&1 || true
        ipt "$tool" -t nat -X "$NAT_CHAIN" >/dev/null 2>&1 || true
        if ipt "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1 \
           || grep -qE "$LEGACY_RULE_RE" <<<"$(ipt "$tool" -t nat -S PREROUTING 2>/dev/null || true)"; then
            log "ERROR: $(basename "$tool") still has NTP intercept rules; remove them by hand: $(basename "$tool") -t nat -D PREROUTING -j ${NAT_CHAIN}"
            left=1
        fi
    done
    return "$left"
}

# ─────────────────── HEALTH ──────────────────────
current_stratum() {
    local ctl
    ctl="$(ntp_ctl_bin)"
    [ -n "$ctl" ] || return 0
    timeout "$NTP_CTL_TIMEOUT" "$ctl" --config "$NTPD_CONFIG" status 2>/dev/null \
        | awk '$1 == "Stratum:" {print $2; exit}' || true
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

# The counter file is read defensively: an empty or garbled file (a write cut
# off by power loss) counts as 0 instead of crashing the arithmetic under set -u.
restart_counter() {
    local value
    case "$1" in
        get)
            value="$(head -c 16 "$RESTART_COUNTER_FILE" 2>/dev/null | tr -d '[:space:]' || true)"
            [[ "$value" =~ ^[0-9]{1,6}$ ]] || value=0
            echo "$((10#$value))"
            ;;
        increment)
            ensure_work_dir
            echo $(( $(restart_counter get) + 1 )) > "${WORK_DIR}/restart_counter"
            write_if_changed "$RESTART_COUNTER_FILE" "${WORK_DIR}/restart_counter" 644
            ;;
        reset) rm -f "$RESTART_COUNTER_FILE" ;;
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
        timeout "$NTP_CTL_TIMEOUT" "$ctl" --config "$NTPD_CONFIG" status \
            || log "Unable to fetch status (the daemon may still be starting)."
    fi
}

# ─────────────────── NTS SERVER CHECK ──────────────────────
PROBE_REASON=""     # set by nts_ke_probe on failure
PROBE_DATE_FAIL=0   # set to 1 when a certificate was refused because of its dates
VERIFY_ACTIONS=()   # "replace|host|old_ip|new_ip" or "disable|host|ip|reason" (ip empty if unpinned)
VERIFY_USABLE=0     # servers/pools that work as-is or after an IP replacement
VERIFY_POOL_PROBLEMS=0  # failing pools; reported only, never edited by --fix
VERIFY_SKIPPED=0        # sources that could not be judged (no DNS answer, clock not set)

# NTS key exchange on ip:4460 with the hostname as SNI. Passes only if the
# certificate verifies for that hostname AND the server agrees to ntske/1 --
# a plain TLS endpoint (or the wrong host) is not enough. Sets PROBE_REASON.
# A probe that got no answer at all is tried once more: one lost packet must
# not get a working server commented out by --fix.
nts_ke_probe() {
    nts_ke_probe_once "$1" "$2" && return 0
    case "$PROBE_REASON" in
        "no response"*) nts_ke_probe_once "$1" "$2" ;;
        *) return 1 ;;
    esac
}

nts_ke_probe_once() {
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
        # 9: not yet valid, 10: expired.
        ! grep -qE 'Verify return code: (9|10) ' <<<"$out" || PROBE_DATE_FAIL=1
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

# True if ntpd-rs reports a synchronized clock.
clock_synced() {
    local stratum
    stratum="$(current_stratum)"
    [[ "$stratum" =~ ^[0-9]+$ ]] && [ "$stratum" -lt 16 ]
}

# True if the last probes failed on certificate dates while this box's own clock
# isn't known to be right: then the clock may be what is wrong (a boot with a
# dead RTC battery makes recently renewed certificates "not yet valid").
dates_unreliable() { [ "$PROBE_DATE_FAIL" -eq 1 ] && ! clock_synced; }

# Prints the answer section for name $1, record type $2 from resolver $3.
# Returns 2 unless the resolver really answered: a timeout, SERVFAIL or REFUSED
# says nothing about the name (dig exits 0 for the last two).
dig_answer() {
    local out
    out="$(dig +noall +comments +answer +time=3 +tries=2 "$1" "$2" "@$3" 2>/dev/null)" || return 2
    grep -qE 'status: (NOERROR|NXDOMAIN),' <<<"$out" || return 2
    grep -v '^;' <<<"$out" || true
}

# Current A/AAAA addresses for a name from NTPD_RS_VERIFY_RESOLVER (one per line).
# Asking a public resolver directly bypasses this box's DNS, which would just
# return the /etc/hosts pins.
# Returns 2 if a query got no usable answer (what the other one returned is
# still printed), so that is never mistaken for "name does not resolve".
resolve_host() {
    local host="$1" type out addr lost=0
    dns_usable || return 0
    for type in A AAAA; do
        out="$(dig_answer "$host" "$type" "$NTPD_RS_VERIFY_RESOLVER")" || lost=1
        # The answer also holds the CNAMEs on the way; keep the addresses only.
        while read -r addr; do
            is_ip "$addr" && printf '%s\n' "$addr"
        done < <(awk -v t="$type" '$4 == t { print $5 }' <<<"$out")
    done
    [ "$lost" -eq 0 ] || return 2
    return 0
}

# Fills array $1 with resolve_host $2. Returns 2 if the list may be incomplete.
resolve_into() {
    local -n _dest="$1"
    local out rc=0
    out="$(resolve_host "$2")" || rc=$?
    _dest=()
    [ -z "$out" ] || mapfile -t _dest <<<"$out"
    [ "$rc" -ne 2 ] || return 2
    return 0
}

have_dig() { command -v dig &>/dev/null; }

# dig is there and NTPD_RS_VERIFY_RESOLVER answers (see check_resolver).
dns_usable() { have_dig && [ "$DNS_OK" -eq 1 ]; }

# Without an answering resolver every name "fails to resolve"; that must not
# turn into dead servers.
check_resolver() {
    DNS_OK=1
    have_dig || return 0
    if ! dig +time=3 +tries=2 . NS "@${NTPD_RS_VERIFY_RESOLVER}" >/dev/null 2>&1; then
        DNS_OK=0
        log "WARNING: resolver ${NTPD_RS_VERIFY_RESOLVER} does not answer; names are not checked: unpinned servers and pools are skipped and no pinned IP is replaced."
    fi
}

# First nameserver in /etc/resolv.conf: the resolver ntpd-rs itself uses for
# SRV lookups (hickory reads resolv.conf). Empty if none can be found.
system_resolver() {
    local ns
    ns="$(awk '$1 == "nameserver" { print $2; exit }' /etc/resolv.conf 2>/dev/null || true)"
    ns="${ns%%%*}"   # drop an IPv6 zone index such as %eth0
    is_ip "$ns" && printf '%s' "$ns"
    return 0
}

# Target hostnames of the _ntske._tcp SRV records for a pool, one per line,
# from the given resolver. The SRV port is ignored, as ntpd-rs does (it always
# uses 4460 for SRV targets). Returns 2 if the resolver gave no usable answer.
srv_targets() {
    local name="$1" resolver="$2" out
    out="$(dig_answer "_ntske._tcp.${name}." SRV "$resolver")" || return 2
    awk '$4 == "SRV" && NF == 8 { sub(/\.$/, "", $8); print $8 }' <<<"$out" \
        | grep -E "$HOSTNAME_RE" | awk '!seen[$0]++' || true
}

# How a resolver answers the pool's SRV query with DNSSEC requested:
#   signed   -> SRV records with their RRSIG (what ntpd-rs needs)
#   unsigned -> SRV records but no RRSIG (stripped or unsigned zone)
#   none     -> no SRV records at all
srv_dnssec_status() {
    local name="$1" resolver="$2" out
    out="$(dig +noall +answer +dnssec +time=3 +tries=1 "_ntske._tcp.${name}." SRV "@${resolver}" 2>/dev/null || true)"
    if ! awk '$4 == "SRV" { f = 1 } END { exit !f }' <<<"$out"; then
        echo none
    elif awk '$4 == "RRSIG" && $5 == "SRV" { f = 1 } END { exit !f }' <<<"$out"; then
        echo signed
    else
        echo unsigned
    fi
}

# Reports a source that could not be judged. Not a problem, and never edited.
skip_source() {
    VERIFY_SKIPPED=$((VERIFY_SKIPPED + 1))
    log "  SKIP   $1 ($2)"
}

CLOCK_SKIP_REASON="this box's clock is not synchronized, so its certificate dates can't be judged"

pool_problem() {
    VERIFY_POOL_PROBLEMS=$((VERIFY_POOL_PROBLEMS + 1))
    log "  FAIL   $1 ($2)"
}

# Checks one NTPD_RS_NTS_POOLS entry. Pools are never edited by --fix, so a
# failure is only reported (VERIFY_POOL_PROBLEMS).
verify_pool() {
    parse_pool_entry "$1"
    local name="${POOL_ADDR%.}" label tgt ip ok=0 tried=0 ns status dnssec_note="" last_reason="" out dns_lost=0
    local -a targets=() ips
    PROBE_DATE_FAIL=0

    if [ "$POOL_SRV" = "false" ]; then
        label="pool ${name} (no SRV)"
        if ! dns_usable; then skip_source "$label" "needs dig and an answering resolver"; return 0; fi
        resolve_into ips "$name" || dns_lost=1
        if [ "${#ips[@]}" -eq 0 ] && [ "$dns_lost" -eq 0 ]; then
            pool_problem "$label" "name does not resolve"
            return 0
        fi
        for ip in "${ips[@]}"; do
            if nts_ke_probe "$ip" "$name"; then
                VERIFY_USABLE=$((VERIFY_USABLE + 1))
                log "  OK     ${label} ${ip}"
                return 0
            fi
        done
        if [ "$dns_lost" -eq 1 ]; then
            skip_source "$label" "DNS lookup failed"
        elif dates_unreliable; then
            skip_source "$label" "$CLOCK_SKIP_REASON"
        else
            pool_problem "$label" "${PROBE_REASON} at ${ips[*]}"
        fi
        return 0
    fi

    label="pool ${name} (SRV _ntske._tcp.${name})"
    if ! dns_usable; then skip_source "$label" "needs dig and an answering resolver"; return 0; fi
    if ! out="$(srv_targets "$name" "$NTPD_RS_VERIFY_RESOLVER")"; then
        skip_source "$label" "DNS lookup failed"
        return 0
    fi
    [ -z "$out" ] || mapfile -t targets <<<"$out"
    if [ "${#targets[@]}" -eq 0 ]; then
        pool_problem "$label" "no SRV records via ${NTPD_RS_VERIFY_RESOLVER}"
        return 0
    fi

    for tgt in "${targets[@]}"; do
        [ "$tried" -lt "$POOL_PROBE_LIMIT" ] || break
        tried=$((tried + 1))
        last_reason="${tgt}: does not resolve"
        resolve_into ips "$tgt" || last_reason="${tgt}: DNS lookup failed"
        for ip in "${ips[@]}"; do
            if nts_ke_probe "$ip" "$tgt"; then
                ok=$((ok + 1))
                last_reason=""
                break
            fi
            last_reason="${tgt}: ${PROBE_REASON}"
        done
    done

    # ntpd-rs only accepts the SRV answer if it validates with DNSSEC through
    # this box's own resolver; a resolver that strips signatures leaves the
    # pool with zero servers even though every target works.
    ns="$(system_resolver)"
    if [ -z "$ns" ]; then
        dnssec_note="no nameserver in /etc/resolv.conf to check DNSSEC against"
    else
        status="$(srv_dnssec_status "$name" "$ns")"
        case "$status" in
            unsigned) dnssec_note="this box's resolver ${ns} returns the SRV records without DNSSEC signatures; ntpd-rs rejects unsigned SRV answers and will find no pool servers" ;;
            none)     dnssec_note="this box's resolver ${ns} returns no SRV records for it" ;;
        esac
    fi

    if [ "$ok" -eq 0 ] && dates_unreliable; then
        skip_source "$label" "$CLOCK_SKIP_REASON"
    elif [ "$ok" -eq 0 ]; then
        pool_problem "$label" "none of the ${tried} SRV targets tested answered NTS-KE (last: ${last_reason})${dnssec_note:+; ${dnssec_note}}"
    elif [ -n "$dnssec_note" ]; then
        pool_problem "$label" "$dnssec_note"
    else
        VERIFY_USABLE=$((VERIFY_USABLE + 1))
        log "  OK     ${label}: ${#targets[@]} SRV targets, ${ok} of ${tried} tested answer NTS-KE, DNSSEC-signed via ${ns}"
    fi
}

CURRENT_ADDRESS=""   # set by find_current_address

# Sets CURRENT_ADDRESS to the first of the addresses $3... that serves NTS for
# host $1 and is of the same kind (IPv4 or IPv6) as $2, the pinned one. If none
# does it is empty and PROBE_REASON says why. One try each: the pinned IP works,
# so nothing is lost if an answer is.
find_current_address() {
    local host="$1" pinned="$2" addr
    shift 2
    CURRENT_ADDRESS=""
    PROBE_REASON="not the same kind of address (IPv4/IPv6)"
    for addr in "$@"; do
        if is_ipv4 "$pinned"; then is_ipv4 "$addr" || continue; else is_ipv6 "$addr" || continue; fi
        if nts_ke_probe_once "$addr" "$host"; then
            CURRENT_ADDRESS="$addr"
            return 0
        fi
    done
}

# Checks every server and pool. Fills VERIFY_ACTIONS / VERIFY_USABLE /
# VERIFY_POOL_PROBLEMS / VERIFY_MOVED. With VERIFY_REFRESH=1, a pinned IP that
# works but isn't in DNS any more is replaced as well.
# Returns 0 if all are fine, EXIT_SOURCES_NEED_FIX if any is stale, dead or a
# failing pool, 2 if the check can't run (openssl missing).
verify_sources() {
    local entry host ip addr found note pinned_reason total problems dns_lost
    local -a dns_ips
    VERIFY_ACTIONS=()
    VERIFY_USABLE=0
    VERIFY_POOL_PROBLEMS=0
    VERIFY_SKIPPED=0
    VERIFY_MOVED=0
    if ! command -v openssl &>/dev/null; then
        log "Cannot check NTS servers: openssl is not installed."
        return 2
    fi
    have_dig \
        || log "NOTE: dig not found; only pinned IPs are tested, stale IPs can't be replaced, and unpinned servers and pools are skipped."
    check_resolver

    log "Checking $(sources_summary) (DNS via ${NTPD_RS_VERIFY_RESOLVER}, NTS-KE on port ${NTS_KE_PORT})..."
    for entry in "${NTPD_RS_NTS_SERVERS[@]}"; do
        parse_server_entry "$entry"
        host="$SERVER_HOST"
        ip="$SERVER_IP"
        PROBE_DATE_FAIL=0
        # A failed lookup is "unknown", never "does not resolve".
        dns_lost=0
        resolve_into dns_ips "$host" || dns_lost=1

        # Unpinned: ntpd-rs uses whatever DNS returns, so test exactly that.
        if [ -z "$ip" ]; then
            if ! dns_usable; then
                skip_source "$host" "not pinned; needs dig and an answering resolver"
                continue
            fi
            found=""
            for addr in "${dns_ips[@]}"; do
                if nts_ke_probe "$addr" "$host"; then
                    found="$addr"
                    break
                fi
            done
            if [ -n "$found" ]; then
                VERIFY_USABLE=$((VERIFY_USABLE + 1))
                log "  OK     ${host} (not pinned; ${found} answers)"
            elif [ "$dns_lost" -eq 1 ]; then
                skip_source "$host" "not pinned; DNS lookup failed"
            elif dates_unreliable; then
                skip_source "$host" "$CLOCK_SKIP_REASON"
            else
                if [ "${#dns_ips[@]}" -eq 0 ]; then
                    pinned_reason="name does not resolve"
                else
                    pinned_reason="${PROBE_REASON} at ${dns_ips[*]}"
                fi
                VERIFY_ACTIONS+=("disable|${host}||${pinned_reason}")
                log "  DEAD   ${host} (not pinned; ${pinned_reason})"
            fi
            continue
        fi

        if nts_ke_probe "$ip" "$host"; then
            VERIFY_USABLE=$((VERIFY_USABLE + 1))
            note=""
            if [ "${#dns_ips[@]}" -gt 0 ] && [[ " ${dns_ips[*]} " != *" ${ip,,} "* ]]; then
                note=" (works; DNS now lists ${dns_ips[*]})"
                # Half an answer doesn't show that the address is gone.
                if [ "$dns_lost" -eq 0 ] && [ "$VERIFY_REFRESH" -eq 0 ]; then
                    VERIFY_MOVED=$((VERIFY_MOVED + 1))
                elif [ "$dns_lost" -eq 0 ]; then
                    find_current_address "$host" "$ip" "${dns_ips[@]}"
                    if [ -n "$CURRENT_ADDRESS" ]; then
                        VERIFY_ACTIONS+=("replace|${host}|${ip}|${CURRENT_ADDRESS}")
                        log "  MOVED  ${host} ${ip} -> ${CURRENT_ADDRESS} (the pinned IP still works, but DNS no longer lists it)"
                        continue
                    fi
                    note=" (works; stays pinned: DNS now lists ${dns_ips[*]}, but ${PROBE_REASON})"
                fi
            fi
            log "  OK     ${host} ${ip}${note}"
            continue
        fi

        pinned_reason="$PROBE_REASON"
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
        elif dates_unreliable; then
            skip_source "${host} ${ip}" "$CLOCK_SKIP_REASON"
        else
            if [ "${#dns_ips[@]}" -eq 0 ]; then
                # Only a real answer says the name is gone.
                if dns_usable && [ "$dns_lost" -eq 0 ]; then
                    pinned_reason="${pinned_reason}; name does not resolve"
                fi
            elif [ "${#dns_ips[@]}" -gt 1 ] || [ "${dns_ips[0]}" != "$ip" ]; then
                pinned_reason="${pinned_reason}; DNS addresses ${dns_ips[*]} fail too"
            fi
            VERIFY_ACTIONS+=("disable|${host}|${ip}|${pinned_reason}")
            log "  DEAD   ${host} ${ip} (${pinned_reason})"
        fi
    done

    for entry in "${NTPD_RS_NTS_POOLS[@]}"; do
        verify_pool "$entry"
    done

    if [ "$VERIFY_MOVED" -gt 0 ]; then
        log "${VERIFY_MOVED} pinned IP(s) work but are no longer in DNS (see above). '--verify-sources --refresh' tests the new ones and pins one only if it serves NTS; until then the old ones stay in use."
    fi
    total=$(( ${#NTPD_RS_NTS_SERVERS[@]} + ${#NTPD_RS_NTS_POOLS[@]} ))
    problems=$(( ${#VERIFY_ACTIONS[@]} + VERIFY_POOL_PROBLEMS ))
    if [ "$problems" -eq 0 ]; then
        if [ "$VERIFY_SKIPPED" -gt 0 ]; then
            log "No problems found, but ${VERIFY_SKIPPED} of ${total} sources could not be checked (SKIP above); try again later."
        else
            log "All checked sources are OK ($(sources_summary))."
        fi
        return 0
    fi
    log "${problems} of ${total} sources need attention; ${VERIFY_USABLE} usable."
    return "$EXIT_SOURCES_NEED_FIX"
}

# Prints the server and pool entries that env file $1 defines, one per line as
# "S<entry>" / "P<entry>", by sourcing it in a child shell the way load_env
# does. Fails if the file doesn't source cleanly.
env_file_entries() {
    # shellcheck disable=SC2016  # $1 and the arrays expand in the child shell
    bash -c '
        source "$1" >/dev/null 2>&1 || exit 1
        for e in ${NTPD_RS_NTS_SERVERS[@]+"${NTPD_RS_NTS_SERVERS[@]}"}; do printf "S%s\n" "$e"; done
        for e in ${NTPD_RS_NTS_POOLS[@]+"${NTPD_RS_NTS_POOLS[@]}"}; do printf "P%s\n" "$e"; done
    ' _ "$1"
}

# awk program for one --fix edit. Only looks inside the NTPD_RS_NTS_SERVERS=( )
# array (never pools, comments or other variables) and edits the first entry
# that is exactly TOK, delimited by quotes, spaces or parentheses.
#   replace: TOK becomes REPL.
#   disable: a line holding only that entry is commented out with NOTE
#            appended; an entry sharing its line with others (or with the
#            "NTPD_RS_NTS_SERVERS=(" / ")" parts) is cut out of the line and
#            recorded in a comment at its end, so the array still parses.
# Inputs come from the environment (not awk -v, which mangles backslashes).
# shellcheck disable=SC2016  # awk program, not shell
FIX_AWK='
function region_end(s, from,   i, c, q) {
    # First ")" or comment "#" outside quotes at/after from, else length+1.
    CLOSED = 0; q = ""
    for (i = from; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q != "") { if (c == q) q = ""; continue }
        if (c == "\"" || c == "\047") { q = c; continue }
        if (c == ")") { CLOSED = 1; return i }
        if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t(]/)) return i
    }
    return length(s) + 1
}
function find_tok(s, t, from, to,   off, i, a, b) {
    for (off = from; off < to; off = i + 1) {
        i = index(substr(s, off, to - off), t)
        if (!i) return 0
        i += off - 1
        if (i + length(t) > to) return 0
        a = (i > 1) ? substr(s, i - 1, 1) : ""
        b = substr(s, i + length(t), 1)
        if ((a == "" || a ~ /["\047 \t(]/) && (i + length(t) == to || b ~ /["\047 \t)]/)) return i
    }
    return 0
}
function edit(s, i,   qs, qe, q, before, after, rest) {
    if (KIND == "replace")
        return substr(s, 1, i - 1) REPL substr(s, i + length(TOK))
    qs = i; qe = i + length(TOK) - 1
    q = (i > 1) ? substr(s, i - 1, 1) : ""
    if ((q == "\"" || q == "\047") && substr(s, qe + 1, 1) == q) { qs--; qe++ }
    before = substr(s, 1, qs - 1); after = substr(s, qe + 1)
    rest = before after
    if (rest ~ /^[ \t]*$/ || rest ~ /^[ \t]*#/) {
        match(s, /^[ \t]*/)
        return substr(s, 1, RLENGTH) "# " substr(s, RLENGTH + 1) "  # " NOTE
    }
    if (after ~ /^[ \t]/) after = substr(after, 2)
    else if (before ~ /[ \t]$/) before = substr(before, 1, length(before) - 1)
    return before after "  # " substr(s, qs, qe - qs + 1) " " NOTE
}
BEGIN {
    TOK = ENVIRON["FIX_TOK"]; KIND = ENVIRON["FIX_KIND"]
    REPL = ENVIRON["FIX_REPL"]; NOTE = ENVIRON["FIX_NOTE"]
    opener = "^[ \t]*NTPD_RS_NTS_SERVERS[+]?=[(]"
}
{
    s = $0
    if (s ~ /^[ \t]*#/) { print; next }
    if (!inarr) {
        if (!match(s, opener)) { print; next }
        inarr = 1; start = RSTART + RLENGTH
    } else {
        start = 1
    }
    end = region_end(s, start)
    if (!done && (i = find_tok(s, TOK, start, end))) { s = edit(s, i); done = 1 }
    if (CLOSED) inarr = 0
    print s
}
'

# Copies ENV_FILE to ${ENV_FILE}.bak-YYYYMMDD-HHMMSS (-PID if that exists),
# then prunes old backups. Sets ENV_BACKUP to the new path; returns 1 (and
# leaves ENV_BACKUP empty) if the copy fails. The copy only gets its backup
# name once it is complete, so a truncated one can never be restored.
backup_env_file() {
    local tmp dest
    ENV_BACKUP=""
    dest="${ENV_FILE}.bak-$(date +%Y%m%d-%H%M%S)"
    [ ! -e "$dest" ] || dest="${dest}-$$"
    tmp="$(mktemp "$(dirname -- "$ENV_FILE")/.$(basename -- "$ENV_FILE").XXXXXX")" || return 1
    TMP_FILES+=("$tmp")
    if ! cp -p -- "$ENV_FILE" "$tmp" || ! cmp -s -- "$ENV_FILE" "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    sync -- "$tmp" 2>/dev/null || true
    if ! mv -fT -- "$tmp" "$dest"; then
        rm -f -- "$tmp"
        return 1
    fi
    ENV_BACKUP="$dest"
    prune_env_backups "$dest" || true
}

# Deletes all but the newest ENV_BACKUP_KEEP backups of ENV_FILE. Only regular
# files whose name is exactly the backup pattern are touched. The stamp in the
# name orders them (cp -p keeps the old content's mtime, so mtime can't).
# $1 (optional): the backup just made. It always stays: with the clock behind
# (a boot before the first sync) its stamp can be the oldest of all.
prune_env_backups() {
    local dir base re f n fresh="${1:-}" limit="$ENV_BACKUP_KEEP"
    local -a backups=()
    dir="$(dirname -- "$ENV_FILE")"
    base="$(basename -- "$ENV_FILE")"
    [ -d "$dir" ] || return 0
    [ -z "$fresh" ] || limit=$((limit - 1))
    re="^${base//./\\.}\\.bak-[0-9]{8}-[0-9]{6}(-[0-9]+)?\$"
    while IFS= read -r -d '' f; do
        [ "$f" != "$fresh" ] || continue
        [[ "${f##*/}" =~ $re ]] && backups+=("$f")
    done < <(find "$dir" -maxdepth 1 -type f -name "${base}.bak-*" -print0 | sort -z)
    n=$(( ${#backups[@]} - limit ))
    [ "$n" -gt 0 ] || return 0
    rm -f -- "${backups[@]:0:n}" || return 1
    log "Removed ${n} old backup(s) of ${ENV_FILE}; kept the newest ${ENV_BACKUP_KEEP}."
}

# Rewrites ENV_FILE from VERIFY_ACTIONS: stale IPs are replaced, dead entries
# are commented out with a dated reason. Only entries inside
# NTPD_RS_NTS_SERVERS=( ) are touched; the rest of the file -- including
# NTPD_RS_NTS_POOLS -- is left exactly as it was. The edited file is re-sourced
# and must define exactly the expected server and pool lists before it replaces
# ENV_FILE (atomically, after a backup); otherwise nothing is changed.
# Sets FIX_CHANGED (1 if ENV_FILE was rewritten) and FIX_RC
# (EXIT_SOURCES_NEED_FIX if some fix could not be applied).
apply_source_fixes() {
    local action kind host old new tmp backup today tok i e want got applied=0 missed=0
    local -a expected applied_actions=()
    FIX_CHANGED=0
    FIX_RC=0
    if [ "$VERIFY_USABLE" -eq 0 ]; then
        die "Every NTS source failed the check -- that looks like a network or DNS problem, not dead servers. ${ENV_FILE} was not changed."
    fi
    ensure_work_dir
    tmp="${WORK_DIR}/ntpd-rs.env.new"
    cp -- "$ENV_FILE" "$tmp"
    today="$(date +%F)"
    expected=("${NTPD_RS_NTS_SERVERS[@]}")

    for action in "${VERIFY_ACTIONS[@]}"; do
        IFS='|' read -r kind host old new <<<"$action"
        tok="$host"
        [ -n "$old" ] && tok="${host}:${old}"
        FIX_TOK="$tok" FIX_KIND="$kind" FIX_REPL="${host}:${new}" \
        FIX_NOTE="disabled ${today} by --verify-sources: ${new}" \
            awk "$FIX_AWK" "$tmp" > "${tmp}.next"
        if cmp -s -- "$tmp" "${tmp}.next"; then
            missed=$((missed + 1))
            log "  could not find \"${tok}\" in NTPD_RS_NTS_SERVERS in ${ENV_FILE}; change it by hand."
            continue
        fi
        mv -f -- "${tmp}.next" "$tmp"
        applied=$((applied + 1))
        applied_actions+=("$action")
        # Mirror the edit on the list the file must define afterwards.
        for i in "${!expected[@]}"; do
            [ "${expected[$i]}" = "$tok" ] || continue
            if [ "$kind" = "replace" ]; then
                expected[i]="${host}:${new}"
            else
                unset 'expected[i]'
            fi
            break
        done
    done

    if [ "$applied" -eq 0 ]; then
        log "No matching entries found to change in ${ENV_FILE}; edit it by hand."
        FIX_RC="$EXIT_SOURCES_NEED_FIX"
        return 0
    fi

    want="$(
        for e in "${expected[@]}"; do printf 'S%s\n' "$e"; done
        for e in "${NTPD_RS_NTS_POOLS[@]}"; do printf 'P%s\n' "$e"; done
    )"
    if ! got="$(env_file_entries "$tmp")" || [ "$got" != "$want" ]; then
        die "Editing ${ENV_FILE} did not produce the expected server list (unusual layout?); it was NOT changed. Apply the changes listed above by hand."
    fi

    # The lists are right; the rest (exemptions, settings) must be complete too.
    # An edit never adds or removes a line.
    if [ "$(grep -c '' "$tmp")" != "$(grep -c '' "$ENV_FILE")" ]; then
        die "Editing ${ENV_FILE} lost or added lines; it was NOT changed. Apply the changes listed above by hand."
    fi

    backup_env_file || die "Cannot back up ${ENV_FILE}; it was not changed."
    backup="$ENV_BACKUP"
    write_if_changed "$ENV_FILE" "$tmp" "$(stat -c '%a' "$ENV_FILE")"
    FIX_CHANGED=1
    log "Updated ${ENV_FILE} (backup: ${backup}):"
    for action in "${applied_actions[@]}"; do
        IFS='|' read -r kind host old new <<<"$action"
        if [ "$kind" = "replace" ]; then
            log "  replaced ${host} ${old} -> ${new}"
        else
            log "  commented out ${host} (${old:-not pinned})"
        fi
    done
    [ "$missed" -eq 0 ] || FIX_RC="$EXIT_SOURCES_NEED_FIX"
}

# ─────────────────── MODES ──────────────────────
# A config that passes `ntp-ctl validate` can still fail at start (an address
# it can't bind, say). Put the previous ntp.toml back so the box keeps a
# working time service; the next run tries the new config again.
# Falls back to the last config ntpd-rs started on when this run has no copy
# of its own: an earlier run that wrote the new config and died before the
# restart leaves the file looking unchanged now.
restore_previous_config() {
    local prev="$PREV_NTP_CONFIG"
    if [ -z "$prev" ] || [ ! -f "$prev" ]; then
        prev="$LAST_GOOD_CONFIG"
        if [ ! -f "$prev" ] || cmp -s -- "$prev" "$NTPD_CONFIG"; then
            return 0
        fi
    fi
    log "Restoring the previous ${NTPD_CONFIG}..."
    if write_if_changed "$NTPD_CONFIG" "$prev" 644 && $SYSTEMCTL restart "$NTPD_SERVICE"; then
        log "$NTPD_SERVICE is running on the previous configuration."
        rm -f "$PENDING_RESTART_FILE"
    else
        log "ERROR: $NTPD_SERVICE does not start on the previous configuration either."
    fi
}

# Shared by the default mode, --update-config and --verify-sources --fix.
apply_and_enforce() {
    ensure_work_dir
    FAIL_OPEN=1
    NTPD_SERVICE="$(find_ntpd_service_name)"
    log "Using systemd unit: ${NTPD_SERVICE}.service"

    # Config written by an earlier run that died before restarting ntpd-rs
    # looks unchanged now; the marker is what still triggers the restart.
    if [ -e "$PENDING_RESTART_FILE" ]; then
        log "An earlier run changed the configuration but did not restart ${NTPD_SERVICE}; restarting it now."
        CONFIG_CHANGED=1
    fi
    MARK_RESTART=1
    apply_hosts_block
    apply_ntp_config
    apply_unit_override
    MARK_RESTART=0

    $SYSTEMCTL unmask "$NTPD_SERVICE" 2>/dev/null || true
    $SYSTEMCTL is-enabled --quiet "$NTPD_SERVICE" 2>/dev/null || $SYSTEMCTL enable "$NTPD_SERVICE"

    if [ "$CONFIG_CHANGED" -eq 1 ] || ! $SYSTEMCTL is-active --quiet "$NTPD_SERVICE"; then
        log "Starting/restarting $NTPD_SERVICE..."
        if ! $SYSTEMCTL restart "$NTPD_SERVICE" && ! start_without_sandbox; then
            restore_previous_config
            die "$NTPD_SERVICE failed to start on the new configuration; intercept rules not changed. See 'journalctl -u $NTPD_SERVICE'."
        fi
        rm -f "$PENDING_RESTART_FILE"
    else
        run_health_check
    fi

    # Never point LAN NTP at a daemon that isn't running (restart budget used
    # up, a failed health restart): exit non-zero and let fail_open turn the
    # intercept off.
    $SYSTEMCTL is-active --quiet "$NTPD_SERVICE" \
        || die "$NTPD_SERVICE is not running; NTP intercept not enabled. See 'journalctl -u $NTPD_SERVICE'."
    write_if_changed "$LAST_GOOD_CONFIG" "$NTPD_CONFIG" 644 \
        || log "WARNING: could not save ${LAST_GOOD_CONFIG}."

    apply_intercept_rules
    record_applied_env
    rm -f "$LEGACY_IFACE_FILE" "$LEGACY_HEALTH_FILE" "$LEGACY_DEB_FILE"
}

# Remembers which env file this apply used (see APPLIED_ENV_FILE). Best effort.
# Not the hash of the file as it is now: an edit saved during the apply would
# be reported as applied although nothing has used it yet.
record_applied_env() {
    local sha="$LOADED_ENV_SHA"
    ensure_work_dir
    [ -n "$sha" ] || sha="$(sha256sum -- "$ENV_FILE" | cut -d' ' -f1)"
    printf '%s\n' "$sha" > "${WORK_DIR}/applied-env.sha256"
    write_if_changed "$APPLIED_ENV_FILE" "${WORK_DIR}/applied-env.sha256" 644 \
        || log "WARNING: could not record which env file was applied (${APPLIED_ENV_FILE})."
}

# Starts the record of an --install-env run; cleanup writes it however the run
# ends (refused, lock not free, installed, apply failed).
begin_install_record() {
    local src="$1" expect="$2" apply="$3"
    INSTALL_RECORD="$(printf '"started":%s,"pid":%s,"src":%s,"expect":%s,"apply":%s,"installed":false,"changed":false,"backup":null' \
        "$(date +%s)" "$$" "$(json_str "$src")" "$(json_str "$expect")" \
        "$([ "$apply" -eq 1 ] && echo true || echo false)")"
}

# Writes LAST_INSTALL_FILE from INSTALL_RECORD (the fields known so far, a
# JSON object body) plus the exit code $1 and the live env file's hash.
finish_install_record() {
    local rc="$1" sha=null tmp
    if [ -f "$ENV_FILE" ]; then
        sha="$(json_str "$(sha256sum -- "$ENV_FILE" | cut -d' ' -f1)")"
    fi
    mkdir -p -- "$STATE_DIR" 2>/dev/null || return 0
    tmp="${LAST_INSTALL_FILE}.tmp.$$"
    if printf '{"api":%s,%s,"finished":%s,"rc":%s,"env_sha256":%s}\n' \
        "$SCRIPT_API" "$INSTALL_RECORD" "$(date +%s)" "$rc" "$sha" > "$tmp" 2>/dev/null \
        && chmod 644 "$tmp" && mv -f -- "$tmp" "$LAST_INSTALL_FILE"; then
        :
    else
        rm -f -- "$tmp"
        log "WARNING: could not record the outcome in ${LAST_INSTALL_FILE}."
    fi
    INSTALL_RECORD=""
}

# Serializes runs. A run that waited while --rollback disabled this script
# (Firewalla can queue several) must not re-install everything afterwards.
acquire_lock() {
    local mode="$1"
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
        [ "$LOCK_WAIT_SECONDS" -gt 0 ] \
            || die "Another run of ${SCRIPT_NAME} is active; not waiting (--lock-wait 0). Try again later."
        log "Another run of ${SCRIPT_NAME} is active; waiting up to ${LOCK_WAIT_SECONDS}s..."
        flock -w "$LOCK_WAIT_SECONDS" 9 \
            || die "Another run of ${SCRIPT_NAME} is still active after ${LOCK_WAIT_SECONDS}s; giving up."
    fi
    if [ "$mode" != "rollback" ] && [ ! -e "$SCRIPT_PATH" ]; then
        log "${SCRIPT_PATH} was disabled or removed (e.g. by --rollback) while this run waited; exiting without changes."
        exit 0
    fi
}

# Removes what killed runs (power loss, OOM) left on persistent storage: the
# download directory with its .deb under DEB_BASE (Firewalla's /log is small)
# and half-written temp files next to our files in CONFIG_HOME. Call with the
# lock held: only its holder creates these.
remove_leftovers() {
    local f re
    while IFS= read -r -d '' f; do
        log "Removing ${f}, left by an interrupted run."
        rm -rf -- "$f" || true
    done < <(find "$DEB_BASE" -maxdepth 1 -type d -regextype posix-extended \
                 -regex '.*/ntpd-rs-installer\.[A-Za-z0-9]{6}' -print0 2>/dev/null)
    re='.*/\.(ntpd-rs\.env|ntpd-rs-installed-url|ntpd-rs-ipv6-ula-prefix)\.[A-Za-z0-9]{6}'
    find "$CONFIG_HOME" -maxdepth 1 -type f -regextype posix-extended -regex "$re" -delete 2>/dev/null || true
    find "${SCRIPT_PATH%/*}" -maxdepth 1 -type f -regextype posix-extended \
        -regex '.*/\.nts-update\.[A-Za-z0-9]{6}' -delete 2>/dev/null || true
}

# The slow, read-only parts of interactive runs (server checks, waiting for
# sync) don't need the lock, and holding it would stall boot-time runs.
release_lock() {
    flock -u 9 2>/dev/null || true
}

mode_enforce() {
    local cli_url="$1" url
    load_env
    # Boot runs also clear backups piled up before rotation existed.
    prune_env_backups || log "Could not prune old backups of ${ENV_FILE}."
    discover_network
    url="$(resolve_package_url "$cli_url")"
    validate_url "$url"
    # Arm fail-open before the package step: a half-done upgrade can stop
    # ntpd-rs while an intercept from an earlier run is still in place.
    FAIL_OPEN=1
    # Install, then start ntpd-rs, and only then mask the stock time services:
    # if the install or the first start fails on a fresh box, the stock
    # service keeps the time. The unit's Conflicts= stops them as ntpd-rs
    # starts, so they never compete for port 123.
    ensure_package "$url"
    apply_and_enforce
    neutralize_conflicts
    release_lock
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

# The check itself runs without the lock (it only reads); --fix takes the lock
# before it changes anything.
mode_verify_sources() {
    local fix="$1" rc=0
    load_env
    verify_sources || rc=$?
    case "$rc" in
        0) return 0 ;;
        2) exit 1 ;;
    esac
    local pool_note="Failing pools are never changed by --fix; edit NTPD_RS_NTS_POOLS in ${ENV_FILE} by hand."
    if [ "${#VERIFY_ACTIONS[@]}" -eq 0 ]; then
        # Only pool problems: there is nothing --fix could change.
        log "$pool_note"
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
    if [ "$fix" -eq 0 ]; then
        log "Nothing changed. Run with --verify-sources --fix to apply the server fixes."
        [ "$VERIFY_POOL_PROBLEMS" -eq 0 ] || log "$pool_note"
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
    acquire_lock verify
    apply_source_fixes
    if [ "$FIX_CHANGED" -eq 1 ]; then
        load_env
        if package_installed; then
            discover_network
            apply_and_enforce
            log "Applied the updated server list."
        else
            log "ntpd-rs is not installed yet; the new server list will be used by the next install run."
        fi
    fi
    [ "$VERIFY_POOL_PROBLEMS" -eq 0 ] || log "$pool_note"
    if [ "$FIX_RC" -ne 0 ] || [ "$VERIFY_POOL_PROBLEMS" -gt 0 ]; then
        exit "$EXIT_SOURCES_NEED_FIX"
    fi
}

mode_update_config() {
    load_env
    package_installed || die "ntpd-rs is not installed; run without --update-config first."
    discover_network
    apply_and_enforce
    log "Configuration applied."
}

# --rollback steps. Each returns non-zero on failure; mode_rollback runs all
# of them regardless (set -e is off inside a function called with ||).

# Renames this script's copies in post_main.d to *.disabled so Firewalla stops
# running them: the one with this script's name, the canonical name, and any
# other .sh there with exactly this script's content.
disable_hooks() {
    local f name found=0
    for f in "${POST_MAIN_DIR}"/*.sh; do
        [ -f "$f" ] || continue
        name="$(basename "$f")"
        if [ "$name" = "$SCRIPT_NAME" ] || [ "$name" = "$CANONICAL_NAME" ] || cmp -s "$f" "$SCRIPT_PATH"; then
            mv -f -- "$f" "${f}.disabled" || return 1
            log "Disabled hook: renamed ${f} to ${f}.disabled (rename back to re-enable)."
            found=1
        fi
    done
    [ "$found" -eq 1 ] || log "NOTE: no copy of this script in ${POST_MAIN_DIR}; nothing to disable there."
    return 0
}

# Stops ntpd-rs and removes only the drop-ins this script wrote, keeping any
# other drop-ins in the same directory.
stop_ntpd_service() {
    local svc dir ok=0
    for svc in ntpd-rs ntpd-rsd; do
        $SYSTEMCTL stop "${svc}.service" 2>/dev/null || true
        $SYSTEMCTL disable "${svc}.service" 2>/dev/null || true
        dir="${SYSTEMD_DIR}/${svc}.service.d"
        rm -f -- "${dir}/override.conf" "${dir}/10-sandbox.conf" || ok=1
        rmdir -- "$dir" 2>/dev/null || true   # only if now empty
        if $SYSTEMCTL is-active --quiet "${svc}.service" 2>/dev/null; then
            log "ERROR: ${svc}.service is still running."
            ok=1
        fi
    done
    return "$ok"
}

remove_hosts_block() {
    [ -f "$HOSTS_FILE" ] || return 0
    ensure_work_dir
    if ! strip_hosts_block "$HOSTS_FILE" > "${WORK_DIR}/hosts"; then
        log "WARNING: ${HOSTS_FILE} ${HOSTS_MARKER_WARNING}, then delete the block between the markers."
        return 1
    fi
    write_if_changed "$HOSTS_FILE" "${WORK_DIR}/hosts" 644
}

unmask_competing_services() {
    local svc
    rm -f -- "$APT_PIN_FILE" || return 1
    for svc in "${COMPETING_SERVICES[@]}"; do
        $SYSTEMCTL unmask "${svc}.service" 2>/dev/null || true
    done
    $SYSTEMCTL daemon-reload
}

restore_timesyncd() {
    # Ubuntu 22.04 (Firewalla's base) uses systemd-timesyncd. It is masked,
    # never purged, so this normally works without network access.
    if ! $SYSTEMCTL cat systemd-timesyncd.service &>/dev/null; then
        run_apt install -y systemd-timesyncd || log "WARNING: could not install systemd-timesyncd."
    fi
    if $SYSTEMCTL enable --now systemd-timesyncd.service 2>/dev/null; then
        log "systemd-timesyncd restored."
    else
        log "ERROR: could not start systemd-timesyncd. Time sync is NOT running; fix manually."
        return 1
    fi
}

mode_rollback() {
    log "===== ROLLBACK MODE ====="
    local step failed=()
    # Order matters: the hook goes first so a boot or Firewalla service restart
    # can't re-install mid-rollback, and the intercept rules go before ntpd-rs
    # stops so LAN NTP is never redirected to a daemon that isn't running.
    for step in disable_hooks remove_cron remove_intercept_rules stop_ntpd_service \
                remove_static_ula remove_hosts_block unmask_competing_services restore_timesyncd; do
        "$step" || failed+=("$step")
    done
    rm -f -- "$PENDING_RESTART_FILE" "$RESTART_COUNTER_FILE" "$APPLIED_ENV_FILE" "$SANDBOX_MEMO_FILE"
    if [ "${#failed[@]}" -gt 0 ]; then
        die "Rollback finished with errors in: ${failed[*]}. See the messages above."
    fi
    log "Removed NTP intercept rules, hosts pins and apt pin; ntpd-rs stopped."
    log "Rollback complete. ntpd-rs is still installed but stopped; see docs/CONFIGURATION.md to uninstall."
}

# ─────────────────── SCHEDULED CHECK & ALERTS ──────────────────────

# Reads the alert settings from the first file in NOTIFY_FILES that exists. It is
# parsed, never executed: pi can write it and this script runs as root. Returns
# 1 with NOTIFY_PROBLEM set if there are no usable settings.
load_notify() {
    local file="" f line key value
    NOTIFY_URL="" NOTIFY_KIND="ntfy" NOTIFY_TOKEN="" NOTIFY_NAME="" NOTIFY_PROBLEM=""
    for f in "${NOTIFY_FILES[@]}"; do
        [ ! -f "$f" ] || { file="$f"; break; }
    done
    if [ -z "$file" ]; then
        NOTIFY_PROBLEM="there is no ${NOTIFY_FILES[0]} with NOTIFY_URL=https://ntfy.sh/your-topic"
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] || continue
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then value="${BASH_REMATCH[1]}"; fi
        case "$key" in
            NOTIFY_URL)   NOTIFY_URL="$value" ;;
            NOTIFY_KIND)  NOTIFY_KIND="$value" ;;
            NOTIFY_TOKEN) NOTIFY_TOKEN="$value" ;;
            NOTIFY_NAME)  NOTIFY_NAME="$value" ;;
        esac
    done < "$file"
    if [[ ! "$NOTIFY_URL" =~ ^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]]; then
        NOTIFY_PROBLEM="NOTIFY_URL in ${file} must be an http(s) address such as https://ntfy.sh/your-topic"
    elif [ "$NOTIFY_KIND" != "ntfy" ] && [ "$NOTIFY_KIND" != "webhook" ]; then
        NOTIFY_PROBLEM="NOTIFY_KIND in ${file} must be ntfy or webhook"
    elif [[ ! "$NOTIFY_TOKEN" =~ ^[A-Za-z0-9._~+/=-]{0,512}$ ]]; then
        NOTIFY_PROBLEM="NOTIFY_TOKEN in ${file} has characters a token can't have"
    fi
    [ -z "$NOTIFY_PROBLEM" ]
}

# send_alert TITLE MESSAGE: "Firewalla: " goes in front of the title, with
# NOTIFY_NAME "Firewalla (name): ". Up to three tries. curl gets everything on stdin,
# since every user of the box can read a command line; its config file quotes
# strings like JSON does. Only the server is logged: whoever knows an ntfy topic
# can read it.
send_alert() {
    local title message="$2" body out code try server
    local -a headers=()
    if ! load_notify; then
        log "WARNING: no alert sent: ${NOTIFY_PROBLEM}."
        return 1
    fi
    # The name goes into a header. A bad one is left out: the alert matters more than its name.
    if [[ ! "$NOTIFY_NAME" =~ ^[A-Za-z0-9\ ._\'\(\)-]{0,32}$ ]]; then
        log "WARNING: NOTIFY_NAME can have up to 32 letters, digits, spaces and . _ ' ( ) - (left out)."
        NOTIFY_NAME=""
    fi
    title="Firewalla${NOTIFY_NAME:+ ($NOTIFY_NAME)}: $1"
    server="$(sed -E 's#^(https?://[^/]+).*#\1#' <<<"$NOTIFY_URL")"
    if [ "$NOTIFY_KIND" = "ntfy" ]; then
        headers=("Title: ${title}" "Tags: warning" "Content-Type: text/plain; charset=utf-8")
        body="$message"
    else
        headers=("Content-Type: application/json")
        body="{\"key\":\"nts_sources\",\"title\":$(json_str "$title"),\"message\":$(json_str "$message"),\"state\":\"firing\",\"source\":\"${CANONICAL_NAME}\"${NOTIFY_NAME:+,\"firewalla\":$(json_str "$NOTIFY_NAME")}}"
    fi
    [ -z "$NOTIFY_TOKEN" ] || headers+=("Authorization: Bearer ${NOTIFY_TOKEN}")
    for try in 1 2 3; do
        [ "$try" -eq 1 ] || sleep 5
        # -q: a ~/.curlrc must not make it follow redirects, which would take the token along.
        out="$({
            printf 'url = %s\n' "$(json_str "$NOTIFY_URL")"
            for code in "${headers[@]}"; do printf 'header = %s\n' "$(json_str "$code")"; done
            printf 'data-raw = %s\n' "$(json_str "$body")"
        } | curl -q -sSg --proto '=http,https' --connect-timeout 10 --max-time 20 -o /dev/null \
            -w '\nhttp_code=%{http_code}\n' -K - 2>&1 9>&-)" || true
        code="$(sed -n 's/^http_code=//p' <<<"$out")"
        case "$code" in
            2??) log "Alert sent to ${server}: ${title}"; return 0 ;;
            4??) [ "$code" = 408 ] || [ "$code" = 429 ] || break ;;
        esac
    done
    [ "${code:-000}" != "000" ] && code="HTTP ${code}" || code="$(sed -n '/^curl:/{p;q}' <<<"$out")"
    log "WARNING: could not send an alert to ${server}: ${code:-curl failed}"
    return 1
}

# The scheduled check: like --verify-sources, but it tells someone. What fails is
# tested again later first, so only lasting problems are reported.
mode_notify_check() {
    local rc=0 out found
    NOTIFY_FAILURE=1
    load_env
    ensure_work_dir
    out="${WORK_DIR}/check.log"
    verify_sources 2>"$out" || rc=$?
    cat "$out" >&2
    if [ "$rc" -eq "$EXIT_SOURCES_NEED_FIX" ]; then
        log "Checking again in $((NOTIFY_RECHECK_SECONDS / 60)) minutes before sending an alert."
        sleep "$NOTIFY_RECHECK_SECONDS"
        rc=0
        load_env    # it may have been edited meanwhile
        verify_sources 2>"$out" || rc=$?
        cat "$out" >&2
    fi
    case "$rc" in
        0) return 0 ;;
        2) LAST_ERROR="openssl is not installed."; exit 1 ;;
    esac
    found="$(sed -nE 's/^\[[^]]*\]   ((STALE|DEAD|FAIL) .*)$/\1/p' "$out" | tr -s ' ')"
    send_alert "time servers need attention" "${found}
${VERIFY_USABLE} of $(( ${#NTPD_RS_NTS_SERVERS[@]} + ${#NTPD_RS_NTS_POOLS[@]} )) still work. To fix: sudo ${SCRIPT_PATH} --verify-sources --fix" || true
    exit "$EXIT_SOURCES_NEED_FIX"
}

mode_test_notify() {
    load_notify || die "Alerts are off: ${NOTIFY_PROBLEM}."
    send_alert "test from ${CANONICAL_NAME}" "Alerts about the time servers work." \
        || die "The test alert could not be sent (see above)."
}

# cron_field_ok FIELD LO HI: a list of *, N or N-M, where * and N-M may have a
# /STEP. cron refuses a whole crontab for one bad line, and Firewalla merges
# user_crontab into its own jobs at boot, so nothing doubtful gets in.
cron_field_ok() {
    local item range step a b
    local -a items=()
    [[ "$1" =~ ^[0-9*/,-]+$ && "$1" != ,* && "$1" != *, && "$1" != *,,* ]] || return 1
    IFS=',' read -ra items <<<"$1"
    for item in "${items[@]}"; do
        [[ "$item" =~ ^(\*|[0-9]{1,2}(-[0-9]{1,2})?)(/([0-9]{1,2}))?$ ]] || return 1
        range="${BASH_REMATCH[1]}"
        step="${BASH_REMATCH[4]}"
        if [ -n "$step" ]; then
            [ "$((10#$step))" -gt 0 ] && [[ "$range" == "*" || "$range" == *-* ]] || return 1
        fi
        [ "$range" != "*" ] || continue
        a=$((10#${range%%-*})) b=$((10#${range#*-}))
        [ "$a" -ge "$2" ] && [ "$b" -le "$3" ] && [ "$a" -le "$b" ] || return 1
    done
}

cron_schedule_ok() {
    local -a f=()
    [[ "$1" != *$'\n'* ]] || return 1
    read -ra f <<<"$1"
    [ "${#f[@]}" -eq 5 ] && cron_field_ok "${f[0]}" 0 59 && cron_field_ok "${f[1]}" 0 23 \
        && cron_field_ok "${f[2]}" 1 31 && cron_field_ok "${f[3]}" 1 12 && cron_field_ok "${f[4]}" 0 7
}

# Copies stdin without this script's own entry. grep exit 1 only means that no
# line was left; anything else would cut the other jobs short.
filter_cron() {
    local rc=0
    grep -vF -- "$CRON_TAG" || rc=$?
    [ "$rc" -le 1 ]
}

# set_cron [LINE]: this script's entry becomes LINE (none if empty), in
# user_crontab, which survives reboots, and in pi's live crontab, so it counts
# at once. Everything else in both stays as it is, or they are left alone.
set_cron() {
    local line="${1:-}" new current rc=0
    if [ -n "$line" ] || grep -qF -- "$CRON_TAG" "$USER_CRONTAB" 2>/dev/null; then
        new="$(mktemp "${USER_CRONTAB%/*}/.user_crontab.XXXXXX")" || return 1
        TMP_FILES+=("$new")
        { [ ! -f "$USER_CRONTAB" ] || filter_cron < "$USER_CRONTAB"; } > "$new" \
            && { [ -z "$line" ] || printf '%s\n' "$line" >> "$new"; } \
            && chmod 644 "$new" && sync "$new" || return 1
        chown --reference="${USER_CRONTAB%/*}" "$new" 2>/dev/null || true
        mv -f -- "$new" "$USER_CRONTAB" || return 1
    fi
    # "no crontab" is an empty one. Any other failure must not be taken for that:
    # writing it back would wipe Firewalla's own jobs.
    ensure_work_dir
    current="${WORK_DIR}/crontab"
    crontab -u "$CRON_USER" -l > "$current" 2>"${current}.err" || rc=$?
    if [ "$rc" -ne 0 ] && ! grep -qi 'no crontab' "${current}.err"; then
        log "WARNING: could not read ${CRON_USER}'s crontab; the change takes effect after the next reboot."
        return 0
    fi
    [ -n "$line" ] || grep -qF -- "$CRON_TAG" "$current" || return 0
    if ! { filter_cron < "$current" && { [ -z "$line" ] || printf '%s\n' "$line"; }; } > "${current}.new" \
       || ! crontab -u "$CRON_USER" "${current}.new"; then
        log "WARNING: could not change ${CRON_USER}'s crontab; the change takes effect after the next reboot."
    fi
}

mode_install_cron() {
    local schedule="$1"
    cron_schedule_ok "$schedule" \
        || die "Not a valid schedule: \"${schedule}\" (minute hour day month weekday, in numbers, e.g. \"${CRON_SCHEDULE_DEFAULT}\"). Nothing was changed."
    [[ "$SCRIPT_PATH" =~ ^[A-Za-z0-9._/-]+$ ]] || die "Move the script to ${POST_MAIN_DIR} first (got ${SCRIPT_PATH})."
    set_cron "${schedule} sudo ${SCRIPT_PATH} --verify-sources --notify >/dev/null 2>&1 ${CRON_TAG}" \
        || die "Could not write ${USER_CRONTAB} (disk full?). It was left as it was."
    log "The time servers are checked at \"${schedule}\" (minute hour day month weekday). Saved in ${USER_CRONTAB}."
    load_notify || log "WARNING: no alerts yet: ${NOTIFY_PROBLEM}. Then try --test-notify."
}

remove_cron() {
    set_cron || { log "ERROR: could not write ${USER_CRONTAB}."; return 1; }
}

# ─────────────────── SELF-UPDATE ──────────────────────

# true if version $1 (such as 1.10.0) is higher than $2.
newer_version() {
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

github_api() {
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 15 --max-time 60 \
        -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/${PROJECT}/$1"
}

# git's checksum of a file, which GitHub's API gives for every file.
blob_id() {
    { printf 'blob %s\0' "$(stat -c '%s' "$1")"; cat -- "$1"; } | sha1sum | cut -d' ' -f1
}

# Replaces this script with its newest release (never what is on main). There is
# a complete script in its place at every moment, and Firewalla only runs *.sh
# in post_main.d, so neither the download nor the old version is ever started.
mode_self_update() {
    local json tag version sha new staged
    command -v curl &>/dev/null || die "curl is needed for --self-update."
    [ ! -e "${SCRIPT_PATH%/*}/.git" ] || die "${SCRIPT_PATH} is part of a git checkout; update it with git pull."
    json="$(github_api releases/latest)" || die "Could not ask GitHub for the newest release. Try again later."
    # GitHub sends the JSON on one line or on many, depending on who asks.
    [[ "$json" =~ \"tag_name\":\ *\"(v[0-9]{1,4}(\.[0-9]{1,4}){2})\" ]] \
        || die "GitHub's answer about the newest release has no version in it."
    tag="${BASH_REMATCH[1]}"
    version="${tag#v}"
    if ! newer_version "$version" "$SCRIPT_VERSION"; then
        log "This is ${SCRIPT_VERSION}; the newest release is ${version}. Nothing to do."
        return 0
    fi
    log "Updating from ${SCRIPT_VERSION} to ${version}. What is new: https://github.com/${PROJECT}/releases/tag/${tag}"
    json="$(github_api "contents/${CANONICAL_NAME}?ref=${tag}")" || die "Could not get the checksum of version ${version}. Try again later."
    if [[ "$json" =~ \"sha\":\ *\"([0-9a-f]{40})\" ]]; then sha="${BASH_REMATCH[1]}"; else sha=""; fi
    ensure_work_dir
    new="${WORK_DIR}/new-version"
    download_file "https://raw.githubusercontent.com/${PROJECT}/${tag}/${CANONICAL_NAME}" "$new" \
        || die "The download of version ${version} failed. Nothing was changed."
    [ -n "$sha" ] && [ "$(blob_id "$new")" = "$sha" ] \
        || die "The download of version ${version} does not match GitHub's checksum. Nothing was changed."
    if ! bash -n "$new" 2>/dev/null || ! grep -qE "^SCRIPT_VERSION=\"${version//./\\.}\"" "$new"; then
        die "Release ${version} does not contain a valid script. Nothing was changed."
    fi
    staged="$(mktemp "${SCRIPT_PATH%/*}/.nts-update.XXXXXX")" || die "Can't write to ${SCRIPT_PATH%/*}."
    TMP_FILES+=("$staged")
    # cp -p first, for the owner and mode of the old one.
    if ! { cp -p -- "$SCRIPT_PATH" "$staged" && cat -- "$new" > "$staged" && sync "$staged" \
           && cp -p -- "$SCRIPT_PATH" "${SCRIPT_PATH}.previous" && mv -f -- "$staged" "$SCRIPT_PATH"; }; then
        die "Could not replace ${SCRIPT_PATH} (disk full?). It was not changed."
    fi
    log "Updated ${SCRIPT_PATH} to ${version}. The old version is ${SCRIPT_PATH}.previous."
    log "To apply it now: sudo ${SCRIPT_PATH}. Otherwise Firewalla does that when it restarts its services."
}

# ─────────────────── MACHINE INTERFACE ──────────────────────
# --status --json, --validate --env FILE --json and --install-env FILE are for
# tools that manage this box over SSH (firewalla-nts-top). JSON goes to stdout,
# logs stay on stderr. --status and --validate change nothing and take no lock.
# They exit 0 whenever the JSON was written: read "ok" / "errors" in it.

# JSON string literal for $1. Only printable ASCII survives: the text comes from
# env files and command output, and one byte that is not valid UTF-8 would make
# the whole document unreadable.
json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\t'/\\t}"
    s="$(printf '%s' "$s" | tr -cd ' -~')"
    printf '"%s"' "$s"
}

# JSON array of strings from the arguments.
json_strs() {
    local item out="" sep=""
    for item in "$@"; do
        out+="${sep}$(json_str "$item")"
        sep=","
    done
    printf '[%s]' "$out"
}

# Prints "true" or "false" for whether the given command succeeds.
json_bool() {
    if "$@" >/dev/null 2>&1; then printf 'true'; else printf 'false'; fi
}

# The settings load_env accepted, as a JSON object. Call after load_env.
config_json() {
    local e sep="" j_servers="" j_pools="" j_exempt=""
    for e in "${NTPD_RS_NTS_SERVERS[@]}"; do
        parse_server_entry "$e"
        j_servers+="${sep}{\"entry\":$(json_str "$e"),\"host\":$(json_str "$SERVER_HOST"),\"ip\":$(json_str "$SERVER_IP")}"
        sep=","
    done
    sep=""
    for e in "${NTPD_RS_NTS_POOLS[@]}"; do
        parse_pool_entry "$e"
        j_pools+="${sep}{\"entry\":$(json_str "$e"),\"address\":$(json_str "$POOL_ADDR"),\"count\":${POOL_COUNT},\"srv\":${POOL_SRV}}"
        sep=","
    done
    sep=""
    for e in "${NTPD_RS_INTERCEPT_EXEMPT[@]}"; do
        parse_exempt_entry "$e"
        j_exempt+="${sep}{\"entry\":$(json_str "$e"),\"kind\":$(json_str "$EXEMPT_KIND")}"
        sep=","
    done
    printf '{"servers":[%s],"pools":[%s],"exempt":[%s],' "$j_servers" "$j_pools" "$j_exempt"
    printf '"observation_path":%s,"version":%s,"deb_url":%s,"deb_sha256":%s,"verify_resolver":%s,"ipv6_prefix":%s}' \
        "$(json_str "$NTPD_RS_OBSERVATION_PATH")" "$(json_str "$NTPD_RS_VERSION")" \
        "$(json_str "$NTPD_RS_DEB_URL")" "$(json_str "$NTPD_RS_DEB_SHA256")" \
        "$(json_str "$NTPD_RS_VERIFY_RESOLVER")" "$(json_str "$NTPD_RS_IPV6_ULA_PREFIX")"
}

# Sets ENV_CHECK_LOG (the file env_check's log lines go to). Call it in this
# shell, not inside $(...), before env_check or note_check_error.
init_check_log() {
    ensure_work_dir
    ENV_CHECK_LOG="${WORK_DIR}/env-check.log"
    : > "$ENV_CHECK_LOG"
}

# Runs the real load_env on env file $1 in a child shell: it exits on the first
# problem and must not change this shell's variables. On success prints the
# settings (config_json); the log lines go to $ENV_CHECK_LOG, one problem per
# "ERROR:" line, notes as "WARNING:".
env_check() {
    local file="$1"
    : > "$ENV_CHECK_LOG"
    (
        trap - EXIT
        LOG_FILE=/dev/null
        LEGACY_ENV_FILE=/nonexistent/ntpd-rs.env
        ENV_FILE="$file"
        load_env
        config_json
    ) 2>"$ENV_CHECK_LOG"
}

# "errors":[...],"warnings":[...] from $ENV_CHECK_LOG. Detail lines logged
# before an error (the child shell's own message) count as part of the errors.
check_messages_json() {
    local line errs=() warns=()
    while IFS= read -r line; do
        line="$(printf '%s' "$line" | sed -E 's/^\[[^]]*\] //')"
        case "$line" in
            "ERROR: "*)   errs+=("${line#ERROR: }") ;;
            "WARNING: "*) warns+=("${line#WARNING: }") ;;
            "  "*)        errs+=("${line#"${line%%[![:space:]]*}"}") ;;
        esac
    done < "$ENV_CHECK_LOG"
    printf '"errors":%s,"warnings":%s' "$(json_strs "${errs[@]}")" "$(json_strs "${warns[@]}")"
}

# Copies file $1 once into the work directory as a root-owned file, so what is
# validated (and later installed) cannot change underneath. Sets CANDIDATE, or
# CAND_ERR and returns 1.
stage_candidate() {
    local src="$1" cand size
    CANDIDATE=""
    CAND_ERR=""
    if [[ ! "$src" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        CAND_ERR="the path must be absolute and use only letters, digits and . _ / -"
        return 1
    fi
    if [ ! -f "$src" ] || [ -L "$src" ]; then
        CAND_ERR="${src} is not a regular file"
        return 1
    fi
    ensure_work_dir
    cand="$(mktemp "${WORK_DIR}/candidate.XXXXXX")" || { CAND_ERR="cannot create a temporary file"; return 1; }
    if ! head -c "$((MAX_ENV_BYTES + 1))" < "$src" > "$cand" 2>/dev/null; then
        CAND_ERR="cannot read ${src}"
        return 1
    fi
    size="$(stat -c '%s' -- "$cand")"
    if [ "$size" -gt "$MAX_ENV_BYTES" ]; then
        CAND_ERR="${src} is larger than ${MAX_ENV_BYTES} bytes"
        return 1
    fi
    chmod 644 "$cand"
    CANDIDATE="$cand"
}

# Records a failure that happened before env_check ran, so it shows up in the
# same "errors" list.
note_check_error() {
    printf '[-] ERROR: %s\n' "$1" > "$ENV_CHECK_LOG"
}

mode_validate() {
    local file="$1" cfg="" ok=false
    init_check_log
    if stage_candidate "$file"; then
        if cfg="$(env_check "$CANDIDATE")"; then
            ok=true
        else
            cfg=""
        fi
    else
        note_check_error "$CAND_ERR"
    fi
    if [ "$ok" = false ] && ! grep -q 'ERROR: ' "$ENV_CHECK_LOG"; then
        note_check_error "the env file could not be loaded"
    fi
    printf '{"api":%s,"ok":%s,%s,"config":%s}\n' \
        "$SCRIPT_API" "$ok" "$(check_messages_json)" "${cfg:-null}"
}

# State of one intercept chain as JSON; $1 is iptables or ip6tables.
chain_state_json() {
    local tool="$1" chain=false jump=false rules=0 packets=0
    if [ -x "$tool" ] && ipt "$tool" -t nat -S "$NAT_CHAIN" >/dev/null 2>&1; then
        chain=true
        rules="$(ipt "$tool" -t nat -S "$NAT_CHAIN" 2>/dev/null | grep -c -- "^-A ${NAT_CHAIN} " || true)"
        # Packets that were redirected (not the RETURN rules of exempt clients).
        packets="$(ipt "$tool" -t nat -L "$NAT_CHAIN" -v -n -x 2>/dev/null \
            | awk '$3 == "REDIRECT" || $3 == "DNAT" {n += $1} END {print n + 0}')"
        if ipt "$tool" -t nat -C PREROUTING -j "$NAT_CHAIN" >/dev/null 2>&1; then
            jump=true
        fi
    fi
    printf '{"chain":%s,"jump":%s,"rules":%s,"packets":%s}' "$chain" "$jump" "$rules" "$packets"
}

mode_status() {
    local svc env_path exists=false env_sha="" env_mtime=null cfg="" valid=false
    local applied="" pending=null active=false enabled=false age=0 installed=false s
    local -a competing=()
    init_check_log
    svc="$(find_ntpd_service_name)"
    NTPD_SERVICE="$svc"
    if package_installed; then installed=true; fi
    if $SYSTEMCTL is-active --quiet "$svc" 2>/dev/null; then
        active=true
        age="$(service_age_seconds)"
    fi
    if $SYSTEMCTL is-enabled --quiet "$svc" 2>/dev/null; then enabled=true; fi

    env_path="$ENV_FILE"
    if [ ! -f "$env_path" ] && [ -f "$LEGACY_ENV_FILE" ]; then env_path="$LEGACY_ENV_FILE"; fi
    if [ -f "$env_path" ]; then
        exists=true
        env_sha="$(sha256sum -- "$env_path" | cut -d' ' -f1)"
        env_mtime="$(stat -c '%Y' -- "$env_path")"
        if cfg="$(env_check "$env_path")"; then
            valid=true
        else
            cfg=""
            if ! grep -q 'ERROR: ' "$ENV_CHECK_LOG"; then note_check_error "the env file could not be loaded"; fi
        fi
    else
        note_check_error "${env_path} not found"
    fi

    if [ -f "$APPLIED_ENV_FILE" ]; then
        applied="$(head -c 64 -- "$APPLIED_ENV_FILE" | tr -d '[:space:]')"
        [[ "$applied" =~ ^[0-9a-f]{64}$ ]] || applied=""
    fi
    if [ -n "$applied" ] && [ -n "$env_sha" ]; then
        if [ "$applied" = "$env_sha" ]; then pending=false; else pending=true; fi
    fi
    for s in "${COMPETING_SERVICES[@]}"; do
        if $SYSTEMCTL is-active --quiet "$s" 2>/dev/null; then competing+=("$s"); fi
    done

    printf '{"api":%s,"now":%s,"script":%s,"script_version":%s,' "$SCRIPT_API" "$(date +%s)" \
        "$(json_str "$SCRIPT_PATH")" "$(json_str "$SCRIPT_VERSION")"
    printf '"package":{"installed":%s,"version":%s},' "$installed" "$(json_str "$(installed_version)")"
    printf '"daemon":{"kind":"ntpd-rs","unit":%s,"active":%s,"enabled":%s,"age_s":%s,"config":%s},' \
        "$(json_str "$svc")" "$active" "$enabled" "$age" "$(json_str "$NTPD_CONFIG")"
    printf '"env":{"path":%s,"legacy":%s,"exists":%s,"sha256":%s,"mtime":%s,"valid":%s,%s,"config":%s},' \
        "$(json_str "$env_path")" "$([ "$env_path" = "$LEGACY_ENV_FILE" ] && echo true || echo false)" \
        "$exists" "$([ -n "$env_sha" ] && json_str "$env_sha" || printf null)" \
        "$env_mtime" "$valid" "$(check_messages_json)" "${cfg:-null}"
    printf '"applied":{"env_sha256":%s,"pending":%s},' \
        "$([ -n "$applied" ] && json_str "$applied" || printf null)" "$pending"
    printf '"intercept":{"v4":%s,"v6":%s},' "$(chain_state_json "$IPTABLES")" "$(chain_state_json "$IP6TABLES")"
    printf '"hosts_block":%s,"competing_active":%s,"features":%s,"last_install":%s}\n' \
        "$(json_bool grep -qxF -- "$HOSTS_BEGIN" "$HOSTS_FILE")" "$(json_strs "${competing[@]}")" \
        "$(json_strs "${SCRIPT_FEATURES[@]}")" "$(last_install_json)"
}

# The saved outcome of the last --install-env as one JSON object, or null. Its
# content was written by this script, but it is checked before it is passed on.
last_install_json() {
    local doc
    [ -f "$LAST_INSTALL_FILE" ] || { printf null; return 0; }
    doc="$(head -c 4096 -- "$LAST_INSTALL_FILE" | tr -d '\n')"
    if [[ "$doc" =~ ^\{\"api\":[0-9]+,.*\}$ ]] && [[ "$doc" != *$'\r'* ]]; then
        printf '%s' "$doc"
    else
        printf null
    fi
}

# Validates $1, replaces the live env file with it if the live file still has
# the sha256 $2 ("none": there is none), keeping a backup; applies it when $3 is 1.
# The JSON line is printed before the apply, which can take a while and can fail
# (the new file then stays installed and --status reports it as not applied).
mode_install_env() {
    local src="$1" expect="$2" apply="$3" cand current backup="" changed=true mode line
    [ -n "$INSTALL_RECORD" ] || begin_install_record "$src" "$expect" "$apply"
    init_check_log
    stage_candidate "$src" || die "Cannot use ${src}: ${CAND_ERR}."
    cand="$CANDIDATE"
    if ! env_check "$cand" >/dev/null; then
        while IFS= read -r line; do
            line="$(printf '%s' "$line" | sed -E 's/^\[[^]]*\] //')"
            [ -z "$line" ] || log "  ${line}"
        done < "$ENV_CHECK_LOG"
        die "${src} is not a valid env file; ${ENV_FILE} was not changed."
    fi
    if [ -e "$ENV_FILE" ]; then
        [ -f "$ENV_FILE" ] || die "${ENV_FILE} is not a regular file."
        ENV_FILE="$(readlink -f -- "$ENV_FILE")"
        current="$(sha256sum -- "$ENV_FILE" | cut -d' ' -f1)"
    else
        if [ -f "$LEGACY_ENV_FILE" ]; then
            die "The env file is still at ${LEGACY_ENV_FILE}, which Firewalla deletes at reboot. Move it to ${ENV_FILE} first."
        fi
        current="none"
    fi
    [ "$current" = "$expect" ] \
        || die "${ENV_FILE} changed since it was read (now ${current}); nothing was changed. Reload it and try again."

    if [ "$current" != "none" ] && cmp -s -- "$cand" "$ENV_FILE"; then
        changed=false
        log "${ENV_FILE} already has this content; nothing to install."
    else
        mode=644
        if [ -f "$ENV_FILE" ]; then
            mode="$(stat -c '%a' -- "$ENV_FILE")"
            backup_env_file || die "Cannot back up ${ENV_FILE}; it was not changed."
            backup="$ENV_BACKUP"
        fi
        mkdir -p -- "$(dirname -- "$ENV_FILE")"
        write_if_changed "$ENV_FILE" "$cand" "$mode" || die "Could not write ${ENV_FILE}; it was left unchanged."
        log "Installed ${ENV_FILE}${backup:+ (backup: ${backup})}."
    fi
    local j_backup
    j_backup="$([ -n "$backup" ] && json_str "$backup" || printf null)"
    INSTALL_RECORD="${INSTALL_RECORD%%,\"installed\":false*},\"installed\":true,\"changed\":${changed},\"backup\":${j_backup}"
    printf '{"api":%s,"installed":true,"changed":%s,"backup":%s}\n' \
        "$SCRIPT_API" "$changed" "$j_backup" 2>/dev/null || true
    if [ "$apply" -eq 1 ]; then
        mode_update_config
    fi
}

main() {
    local mode="enforce" cli_url="" fix=0 arg json=0 apply=0 env_arg="" install_arg="" expect=""
    local lock_wait="" notify=0 schedule="$CRON_SCHEDULE_DEFAULT"
    set_mode() {
        [ "$mode" = "enforce" ] || die "Only one of --update-config, --verify-sources, --install-cron, --remove-cron, --test-notify, --self-update, --rollback, --status, --validate and --install-env may be given."
        mode="$1"
    }
    while [ "$#" -gt 0 ]; do
        arg="$1"
        shift
        case "$arg" in
            -h|--help)        usage; exit 0 ;;
            --version)        echo "${CANONICAL_NAME} ${SCRIPT_VERSION}"; exit 0 ;;
            --update-config)  set_mode update ;;
            --verify-sources) set_mode verify ;;
            --fix)            fix=1 ;;
            --refresh)        fix=1; VERIFY_REFRESH=1 ;;
            --notify)         notify=1 ;;
            --install-cron)
                set_mode install-cron
                # A value of this option never starts with a dash or a letter.
                if [ "$#" -gt 0 ] && [[ "$1" =~ ^[0-9*] ]]; then
                    schedule="$1"
                    shift
                fi
                ;;
            --remove-cron)    set_mode remove-cron ;;
            --test-notify)    set_mode test-notify ;;
            --self-update)    set_mode self-update ;;
            --rollback)       set_mode rollback ;;
            --status)         set_mode status ;;
            --validate)       set_mode validate ;;
            --install-env)
                set_mode install-env
                [ "$#" -gt 0 ] || die "--install-env needs a file."
                install_arg="$1"
                shift
                ;;
            --env)
                [ "$#" -gt 0 ] || die "--env needs a file."
                env_arg="$1"
                shift
                ;;
            --expect-sha)
                [ "$#" -gt 0 ] || die "--expect-sha needs a value."
                expect="$1"
                shift
                ;;
            --apply)          apply=1 ;;
            --json)           json=1 ;;
            --lock-wait)
                [ "$#" -gt 0 ] || die "--lock-wait needs a number of seconds."
                lock_wait="$1"
                shift
                ;;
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
        die "--fix and --refresh are only valid together with --verify-sources."
    fi
    if [ "$notify" -eq 1 ] && [ "${mode}${fix}" != "verify0" ]; then
        die "--notify is only valid with --verify-sources, without --fix or --refresh."
    fi
    if [ "$json" -eq 1 ] && [ "$mode" != "status" ] && [ "$mode" != "validate" ]; then
        die "--json is only valid with --status or --validate."
    fi
    if { [ "$mode" = "status" ] || [ "$mode" = "validate" ]; } && [ "$json" -eq 0 ]; then
        die "--${mode} needs --json."
    fi
    if [ -n "$env_arg" ] && [ "$mode" != "validate" ]; then
        die "--env is only valid with --validate."
    fi
    if [ "$mode" = "validate" ] && [ -z "$env_arg" ]; then
        die "--validate needs --env FILE."
    fi
    if { [ -n "$expect" ] || [ "$apply" -eq 1 ]; } && [ "$mode" != "install-env" ]; then
        die "--expect-sha and --apply are only valid with --install-env."
    fi
    if [ "$mode" = "install-env" ] && [[ ! "$expect" =~ ^([0-9a-f]{64}|none)$ ]]; then
        die "--install-env needs --expect-sha with the current file's sha256 (64 lower-case hex digits) or none."
    fi
    if [ -n "$lock_wait" ]; then
        [[ "$lock_wait" =~ ^[0-9]{1,4}$ ]] && [ "$lock_wait" -le 3600 ] \
            || die "--lock-wait needs whole seconds from 0 to 3600."
        case "${mode}${fix}" in    # --verify-sources takes the lock only to correct something
            status*|validate*|verify0|test-notify*) die "--lock-wait is only valid with modes that take the lock." ;;
        esac
        LOCK_WAIT_SECONDS="$((10#$lock_wait))"
    fi

    # Runs started without a terminal (cron-like hooks, tools over SSH) must not
    # die half way because their reader went away.
    protect_output
    trap cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -p "$LOG_DIR" "$STATE_DIR"

    # The read-only modes change nothing, so they take no lock and leave no log lines.
    case "$mode" in
        status)   mode_status; return 0 ;;
        validate) mode_validate "$env_arg"; return 0 ;;
    esac

    # Rotate under the lock: two runs rotating at once would replace .1 with
    # an almost empty log and lose the older history.
    [ "$mode" != "install-env" ] || begin_install_record "$install_arg" "$expect" "$apply"
    case "$mode" in
        verify|test-notify) ;;
        *) acquire_lock "$mode"; remove_leftovers; rotate_log ;;
    esac
    log "===== ntpd-rs enforcement (${mode}) started: ${SCRIPT_PATH}, interactive=${INTERACTIVE} ====="
    case "$mode" in
        enforce)     mode_enforce "$cli_url" ;;
        update)      mode_update_config ;;
        verify)      if [ "$notify" -eq 1 ]; then mode_notify_check; else mode_verify_sources "$fix"; fi ;;
        install-cron) mode_install_cron "$schedule" ;;
        remove-cron) remove_cron || exit 1; log "The scheduled check is off." ;;
        test-notify) mode_test_notify ;;
        self-update) mode_self_update ;;
        rollback)    mode_rollback ;;
        install-env) mode_install_env "$install_arg" "$expect" "$apply" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
