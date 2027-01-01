#!/bin/bash
# =============================================================================
# tests/run-tests.sh -- offline tests for install_and_enforce_ntpd-rs.sh
#
# Sources the installer (which then only defines its functions) and exercises
# the parts that touch files, packages and firewall rules against a scratch
# directory, with stub commands where a real Firewalla is needed.
#
# Usage: sudo tests/run-tests.sh
# Needs root (load_env insists on a root-owned env file; the iptables tests
# change the nat table). The iptables tests are skipped if iptables can't be
# used; run them in a throwaway container or VM, not on the Firewalla itself.
# =============================================================================
# The tests set the installer's globals and replace some of its functions, so
# unused-variable/function warnings are expected; single-quoted eval is intended.
# shellcheck disable=SC2034,SC2329,SC2016
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${REPO_DIR}/install_and_enforce_ntpd-rs.sh"
PASS=0
FAIL=0
SKIP=0

# ─────────────────── HARNESS ──────────────────────
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/        /'; }
skip() { SKIP=$((SKIP + 1)); printf '  skip  %s\n' "$1"; }
check() {  # check "name" command...
    local name="$1"
    shift
    if "$@"; then ok "$name"; else bad "$name"; fi
}
check_fails() {  # check_fails "name" command...   (passes if the command fails)
    local name="$1"
    shift
    if ( "$@" ) >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi
}
check_eq() {  # check_eq "name" expected actual
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected: $2"$'\n'"actual:   $3"; fi
}

jqq() { jq -e "$@" >/dev/null; }   # quiet jq -e for check

# Each test runs in its own subshell with fresh paths, so die/exit can't end the run.
setup() {
    T="$(mktemp -d /tmp/ntpd-rs-tests.XXXXXX)"
    # shellcheck source=install_and_enforce_ntpd-rs.sh
    source "$SCRIPT"
    set +e
    # Sourced inside a function, the script's `declare -A` is local to setup().
    declare -gA LAN_V6_TARGET=() STATIC_ULA=()
    CONFIG_HOME="${T}/config"
    ENV_FILE="${CONFIG_HOME}/ntpd-rs.env"
    INSTALLED_URL_FILE="${CONFIG_HOME}/ntpd-rs-installed-url"
    POST_MAIN_DIR="${CONFIG_HOME}/post_main.d"
    HOSTS_FILE="${T}/etc/hosts"
    NTPD_CONFIG="${T}/etc/ntpd-rs/ntp.toml"
    SYSTEMD_DIR="${T}/etc/systemd/system"
    APT_PIN_FILE="${T}/etc/apt/preferences.d/block-ntp"
    STATE_DIR="${T}/state"
    RESTART_COUNTER_FILE="${STATE_DIR}/restart_counter"
    PENDING_RESTART_FILE="${STATE_DIR}/restart_pending"
    LAST_GOOD_CONFIG="${STATE_DIR}/ntp.toml.last-good"
    INTERCEPT_V4_FILE="${STATE_DIR}/intercept.v4"
    INTERCEPT_V6_FILE="${STATE_DIR}/intercept.v6"
    PURGE_MEMO_FILE="${STATE_DIR}/purge-skipped"
    SANDBOX_MEMO_FILE="${STATE_DIR}/sandbox-skipped"
    STATIC_ULA_FILE="${STATE_DIR}/static-ula"
    ULA_PREFIX_FILE="${CONFIG_HOME}/ntpd-rs-ipv6-ula-prefix"
    SYS_IPV6_DIR="${T}/sys-ipv6"
    APPLIED_ENV_FILE="${STATE_DIR}/applied-env.sha256"
    LAST_INSTALL_FILE="${STATE_DIR}/last-install.json"
    LEGACY_ENV_FILE="${T}/legacy/ntpd-rs.env"
    LOCK_FILE="${STATE_DIR}/installer.lock"
    LOG_DIR="${T}/log"
    LOG_FILE="${LOG_DIR}/test.log"
    TMP_BASE="$T"
    mkdir -p "$CONFIG_HOME" "$POST_MAIN_DIR" "${T}/etc" "$STATE_DIR" "$LOG_DIR"
    trap 'cleanup; rm -rf "$T"' EXIT
}

write_env() {  # write_env "<servers array body>" ["<pools array body>"]
    {
        printf 'NTPD_RS_NTS_SERVERS=(\n%s\n)\n' "$1"
        printf 'NTPD_RS_NTS_POOLS=(\n%s\n)\n' "${2:-}"
        printf 'NTPD_RS_VERSION="1.9.0"\n'
    } > "$ENV_FILE"
    chmod 644 "$ENV_FILE"
}

# ─────────────────── TESTS ──────────────────────
t_ip_validation() (
    setup
    local a
    for a in 1.2.3.4 255.255.255.255 0.0.0.0 ::1 :: 2001:db8::1 fd12:3456:789a::1 \
             2001:0db8:0000:0000:0000:ff00:0042:8329 fe80::; do
        check "is_ip accepts $a" is_ip "$a"
    done
    for a in 999.1.1.1 1.2.3 1.2.3.4.5 256.0.0.1 ::::: 1:::2 2001:db8::1::2 12345::1 \
             :1:2:3:4:5:6:7 1:2:3:4:5:6:7: 1:2:3:4:5:6:7 abc "" 1.2.3.010 01.2.3.4 1.2.3.00; do
        check_fails "is_ip rejects '$a'" is_ip "$a"
    done
)

t_hosts_block() (
    setup
    printf '127.0.0.1 localhost\n10.0.0.5 nas\n' > "$HOSTS_FILE"
    write_env '  "time.cloudflare.com:162.159.200.1"
  "geo.example.org"'
    load_env >/dev/null 2>&1
    ensure_work_dir
    apply_hosts_block 2>/dev/null
    check "pinned server written to hosts" grep -qE '^162\.159\.200\.1 +time\.cloudflare\.com$' "$HOSTS_FILE"
    check_fails "unpinned server not written" grep -q geo.example.org "$HOSTS_FILE"
    check "other hosts lines kept" grep -qx '10.0.0.5 nas' "$HOSTS_FILE"
    local before
    before="$(cat "$HOSTS_FILE")"
    apply_hosts_block 2>/dev/null
    check_eq "second run is a no-op" "$before" "$(cat "$HOSTS_FILE")"
    check_eq "exactly one BEGIN marker" 1 "$(grep -c "^${HOSTS_BEGIN}\$" "$HOSTS_FILE")"

    # Regression: an orphan BEGIN used to make the second run delete every
    # line between it and the newly appended END.
    printf '127.0.0.1 localhost\n%s\n1.1.1.1 stale\n10.0.0.5 nas\n10.0.0.6 printer\n' "$HOSTS_BEGIN" > "$HOSTS_FILE"
    before="$(cat "$HOSTS_FILE")"
    apply_hosts_block 2>/dev/null
    apply_hosts_block 2>/dev/null
    check_eq "orphan BEGIN: file left untouched over two runs" "$before" "$(cat "$HOSTS_FILE")"

    printf 'a\n%s\nb\n' "$HOSTS_END" > "${T}/h1"
    check_fails "END without BEGIN is rejected" strip_hosts_block "${T}/h1"
    printf '%s\nx\n%s\ny\n%s\n' "$HOSTS_BEGIN" "$HOSTS_BEGIN" "$HOSTS_END" > "${T}/h2"
    check_fails "nested BEGIN is rejected" strip_hosts_block "${T}/h2"
    printf 'a\n%s\nx\n%s\nb\n%s\ny\n%s\nc\n' "$HOSTS_BEGIN" "$HOSTS_END" "$HOSTS_BEGIN" "$HOSTS_END" > "${T}/h3"
    check_eq "two well-formed blocks are both removed" $'a\nb\nc' "$(strip_hosts_block "${T}/h3")"

    rm -f "$HOSTS_FILE"
    apply_hosts_block 2>/dev/null
    check "missing hosts file is created" grep -q time.cloudflare.com "$HOSTS_FILE"
)

t_write_if_changed() (
    setup
    local target="${T}/etc/target" real="${T}/real/file" ino_before
    printf 'old\n' > "$target"
    ino_before="$(stat -c %i "$target")"
    printf 'new\n' > "${T}/src"
    write_if_changed "$target" "${T}/src" 640
    check_eq "content replaced" new "$(cat "$target")"
    check_eq "mode applied" 640 "$(stat -c %a "$target")"
    check "replaced by rename (new inode)" [ "$(stat -c %i "$target")" != "$ino_before" ]
    check_eq "WRITE_CHANGED set" 1 "$WRITE_CHANGED"
    check_eq "no temp files left" "" "$(find "${T}/etc" -name '.target.*')"

    write_if_changed "$target" "${T}/src" 640
    check_eq "unchanged content: WRITE_CHANGED=0" 0 "$WRITE_CHANGED"

    mkdir -p "${T}/real"
    printf 'x\n' > "$real"
    ln -s "$real" "${T}/etc/link"
    write_if_changed "${T}/etc/link" "${T}/src" 644
    check "symlink kept" [ -L "${T}/etc/link" ]
    check_eq "symlink target updated" new "$(cat "$real")"

    # rename(2) failing (bind mount) and the in-place write failing too:
    # the old content must come back, not a truncated file.
    printf 'keep\n' > "$target"
    mv() { return 1; }
    chmod() { [ "$2" != "$(readlink -f "$target")" ] || return 1; command chmod "$@"; }
    check_fails "in-place fallback failure is reported" write_if_changed "$target" "${T}/src" 644
    check_eq "in-place fallback failure restores the old content" keep "$(cat "$target")"
    unset -f mv chmod
    printf 'new\n' > "$target"

    printf 'other\n' > "${T}/src2"
    check_fails "missing source returns failure" write_if_changed "$target" "${T}/does-not-exist" 644
    check_eq "target untouched after failure" new "$(cat "$target")"

    rm -f "$PENDING_RESTART_FILE"
    MARK_RESTART=1
    write_if_changed "$target" "${T}/src2" 644
    MARK_RESTART=0
    check "MARK_RESTART=1 records a pending restart" [ -e "$PENDING_RESTART_FILE" ]
)

t_load_env_inputs() (
    setup
    write_env '  "a.example.org:999.1.1.1"'
    check_fails "invalid pinned IPv4 is rejected" load_env
    write_env '  "a.example.org:1.1.1.1"
  "a.example.org:2.2.2.2"'
    check_fails "duplicate server hostname is rejected" load_env
    write_env '' '  "srv.sectime.org.:4"
  "srv.sectime.org:2"'
    check_fails "duplicate pool is rejected" load_env
    write_env '  "a.example.org:1.1.1.1"'
    sed -i 's/$/\r/' "$ENV_FILE"
    check_fails "CRLF env file is rejected" load_env
    write_env '  "a.example.org:2001:db8::1"'
    check "IPv6 pin accepted" eval '(load_env) 2>/dev/null'
    mv "$ENV_FILE" "${T}/real.env"
    ln -s "${T}/real.env" "$ENV_FILE"
    load_env 2>/dev/null
    check_eq "symlinked env file resolved to its target" "${T}/real.env" "$ENV_FILE"
    rm -f "$ENV_FILE"
    ENV_FILE="${CONFIG_HOME}/ntpd-rs.env"

    # The env file can't reach into the script: only ENV_VARS come back.
    write_env '  "a.example.org:1.1.1.1"'
    printf 'HOSTS_FILE=/tmp/evil\nset +e\nreadonly NTPD_RS_VERSION\n' >> "$ENV_FILE"
    local hosts_before="$HOSTS_FILE"
    load_env 2>/dev/null
    check_eq "script variables can't be overridden" "$hosts_before" "$HOSTS_FILE"
    check_eq "env value imported" "a.example.org:1.1.1.1" "${NTPD_RS_NTS_SERVERS[0]}"
    check "readonly in env file doesn't break a reload" eval '(load_env) 2>/dev/null'

    write_env '  "a.example.org:1.1.1.1"'
    printf 'exit 0\n' | cat - "$ENV_FILE" > "${T}/e" && cat "${T}/e" > "$ENV_FILE"
    check_fails "env file with exit is an error, not a silent stop" load_env

    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_VERSION="1.9.0\n' >> "$ENV_FILE"
    check_fails "syntax error is an error" load_env
    (load_env) 2>/dev/null
    check "source error is written to the log" grep -q 'did not load cleanly' "$LOG_FILE"
)

# Runs apply_source_fixes on the current env file and prints FIX_CHANGED/FIX_RC.
run_fix() {
    load_env 2>/dev/null
    VERIFY_USABLE=1
    VERIFY_ACTIONS=("$@")
    apply_source_fixes 2>/dev/null
}

t_source_fixes() (
    setup
    local servers
    write_env '  "time.cloudflare.com:162.159.200.1"
  "ohio.time.system76.com:3.134.129.152"
  "dead.example.net:203.0.113.7"
  "geo.example.org"' '  "srv.sectime.org.:4"'
    run_fix "replace|ohio.time.system76.com|3.134.129.152|3.134.200.200" \
            "disable|dead.example.net|203.0.113.7|TLS answers on 4460 but it is not NTS-KE" \
            "disable|geo.example.org||name does not resolve"
    check_eq "multi-line: FIX_CHANGED" 1 "$FIX_CHANGED"
    check_eq "multi-line: FIX_RC" 0 "$FIX_RC"
    servers="$(env_file_entries "$ENV_FILE" | grep '^S' | tr '\n' ' ')"
    check_eq "multi-line: resulting servers" "Stime.cloudflare.com:162.159.200.1 Sohio.time.system76.com:3.134.200.200 " "$servers"
    check_eq "multi-line: pool untouched" "Psrv.sectime.org.:4" "$(env_file_entries "$ENV_FILE" | grep '^P')"
    check "multi-line: dead entry kept as a dated comment" \
        grep -qE '^ *# "dead\.example\.net:203\.0\.113\.7" +# disabled [0-9-]+ by --verify-sources: TLS answers' "$ENV_FILE"
    check "multi-line: backup written" eval 'compgen -G "${ENV_FILE}.bak-*" >/dev/null'

    # Regression: a one-line array used to get the whole line, including
    # "NTPD_RS_NTS_SERVERS=(", commented out, breaking every later run.
    printf 'NTPD_RS_NTS_SERVERS=("a.example.org:1.1.1.1" "b.example.org:2.2.2.2")\nNTPD_RS_NTS_POOLS=()\n' > "$ENV_FILE"
    run_fix "disable|a.example.org|1.1.1.1|no response on 4460"
    check_eq "one-line array: still sources, entry removed" "Sb.example.org:2.2.2.2" "$(env_file_entries "$ENV_FILE")"
    check "one-line array: removed entry recorded in a comment" grep -q '# "a.example.org:1.1.1.1" disabled' "$ENV_FILE"

    # The same name as a server and a pool: only the server may change.
    printf 'NTPD_RS_NTS_POOLS=(\n  "pool.example.org:2:nosrv"\n)\nNTPD_RS_NTS_SERVERS=(\n  "keep.example.org:1.1.1.1"\n  "pool.example.org"\n)\n' > "$ENV_FILE"
    run_fix "disable|pool.example.org||no response on 4460"
    check_eq "pool entry with the server's name untouched" "Ppool.example.org:2:nosrv" "$(env_file_entries "$ENV_FILE" | grep '^P')"
    check_eq "server entry disabled" "Skeep.example.org:1.1.1.1" "$(env_file_entries "$ENV_FILE" | grep '^S')"

    # Entry not written literally (built from a variable): nothing to edit.
    local before
    # shellcheck disable=SC2016  # $X must reach the file unexpanded
    printf 'X="c.example.org:3.3.3.3"\nNTPD_RS_NTS_SERVERS=(\n  "$X"\n  "d.example.org:4.4.4.4"\n)\n' > "$ENV_FILE"
    before="$(cat "$ENV_FILE")"
    run_fix "disable|c.example.org|3.3.3.3|no response on 4460"
    check_eq "unmatched entry: FIX_RC=3" 3 "$FIX_RC"
    check_eq "unmatched entry: FIX_CHANGED=0" 0 "$FIX_CHANGED"
    check_eq "unmatched entry: file unchanged" "$before" "$(cat "$ENV_FILE")"

    # Backslashes in a reason used to be eaten by awk -v.
    write_env '  "a.example.org:1.1.1.1"
  "b.example.org:2.2.2.2"'
    run_fix 'disable|a.example.org|1.1.1.1|odd \n reason'
    check "reason written verbatim" grep -qF 'odd \n reason' "$ENV_FILE"
)

t_restart_counter() (
    setup
    printf 'garbage' > "$RESTART_COUNTER_FILE"
    check_eq "garbled counter reads as 0" 0 "$(restart_counter get)"
    : > "$RESTART_COUNTER_FILE"
    check_eq "empty counter reads as 0" 0 "$(restart_counter get)"
    restart_counter increment
    restart_counter increment
    check_eq "increments" 2 "$(restart_counter get)"
)

t_installed_marker() (
    setup
    package_installed() { return 0; }
    installed_version() { echo "1.9.0"; }
    local url="https://example.org/ntpd-rs_1.9.0-1_amd64.deb"
    check_fails "no marker: not installed from URL" installed_from_url "$url"
    printf '%s\n' "$url" > "$INSTALLED_URL_FILE"
    check "old one-line marker still accepted" installed_from_url "$url"
    ensure_work_dir
    record_installed "$url" "1.9.0" 2>/dev/null
    check "two-line marker accepted" installed_from_url "$url"
    installed_version() { echo "1.8.0"; }
    check_fails "version changed by hand: reinstall" installed_from_url "$url"
)

t_verify_package() (
    setup
    ensure_work_dir
    local pkg="${T}/pkg" deb="${T}/ntpd-rs_1.9.0-1_amd64.deb"
    mkdir -p "${pkg}/DEBIAN" "${pkg}/usr/share/doc/ntpd-rs"
    printf 'Package: ntpd-rs\nVersion: 1.9.0-1\nArchitecture: all\nMaintainer: test <t@example.org>\nDescription: test\n' > "${pkg}/DEBIAN/control"
    head -c 200000 /dev/urandom > "${pkg}/usr/share/doc/ntpd-rs/blob"
    dpkg-deb -Zgzip --build "$pkg" "$deb" >/dev/null 2>&1 || { skip "dpkg-deb not usable"; return 0; }
    NTPD_RS_DEB_SHA256=""
    check "intact package passes (custom URL)" verify_package "$deb" "https://example.org/x.deb" 2>/dev/null
    truncate -s 100000 "$deb"
    check_fails "truncated package is rejected" verify_package "$deb" "https://example.org/x.deb"
)

t_purge_guard() (
    setup
    ensure_work_dir
    SYSTEMCTL=true
    pkg_present() { [ "$1" = "chrony" ]; }
    # Stub of Firewalla's apt-get.sh: answers the dry run (-s) from ${T}/sim,
    # records everything else.
    run_apt() {
        echo "$*" >> "${T}/apt-calls"
        case " $* " in *" -s "*) cat "${T}/sim" ;; esac
    }
    printf 'Purg chrony [4.2]\nRemv firewalla-thing [1.0]\n' > "${T}/sim"
    neutralize_conflicts 2>/dev/null
    check "dry run goes through the wrapper, without apt-get update" grep -qx -- '-nu -s purge chrony' "${T}/apt-calls"
    check_fails "purge skipped when it would remove another package" grep -q -- 'purge -y' "${T}/apt-calls"
    check "skipped purge is remembered" [ -s "$PURGE_MEMO_FILE" ]
    : > "${T}/apt-calls"
    neutralize_conflicts 2>/dev/null
    check_eq "remembered skip: no apt call (no apt-get update) next run" "" "$(cat "${T}/apt-calls")"

    rm -f "$PURGE_MEMO_FILE"
    printf 'Purg chrony:amd64 [4.2]\n' > "${T}/sim"
    neutralize_conflicts 2>/dev/null
    check "purge runs when only our packages go" grep -qx -- '-nu purge -y chrony' "${T}/apt-calls"
    check "failed purge (package still there) is remembered" [ -s "$PURGE_MEMO_FILE" ]
    pkg_present() { return 1; }
    neutralize_conflicts 2>/dev/null
    check "nothing left to purge clears the memo" [ ! -e "$PURGE_MEMO_FILE" ]
)

t_run_apt() (
    setup
    APT_GET_WRAPPER="${T}/apt-get.sh"
    unset FIREWALLA_HOME
    check_fails "no wrapper: refuses instead of using plain apt-get" run_apt install -y x
    printf '#!/bin/bash\necho "home=${FIREWALLA_HOME} args=$*"\n' > "$APT_GET_WRAPPER"
    chmod +x "$APT_GET_WRAPPER"
    check_eq "wrapper gets FIREWALLA_HOME although sudo cleared it" \
        "home=/home/pi/firewalla args=install -y x" "$(run_apt install -y x)"
)

# Package install through apt-get.sh: where the .deb lives, retries, exit codes.
t_install_package() (
    setup
    ensure_work_dir
    DEB_BASE="${T}/log"
    local url="https://example.org/ntpd-rs_1.9.0-1_amd64[x].deb" inst=""
    download_file() { printf 'deb\n' > "$2"; }
    verify_package() { return 0; }
    dpkg-deb() { echo "1.9.0-1"; }
    sleep() { :; }
    package_installed() { [ -n "$inst" ]; }
    installed_version() { echo "$inst"; }

    # Attempt 1: apt-get update fails, nothing installed. Attempt 2 (-nu) works.
    run_apt() {
        echo "$*" >> "${T}/apt-calls"
        case " $* " in *" -nu "*) inst="1.9.0-1"; return 0 ;; *) return 1 ;; esac
    }
    check "install succeeds after update failure" install_package "$url" 2>/dev/null
    check "first attempt keeps apt-get update" eval '! head -n1 "${T}/apt-calls" | grep -q -- "-nu"'
    check "retry skips apt-get update" eval 'sed -n 2p "${T}/apt-calls" | grep -q "^-nu "'
    check "package downloaded under DEB_BASE (visible in overlayroot-chroot)" \
        grep -q " ${T}/log/ntpd-rs-installer\.[A-Za-z0-9]*/ntpd-rs\.deb\$" "${T}/apt-calls"
    check_eq "every attempt waits for the lock less than apt-get.sh's 60 s kill" \
        "$(wc -l < "${T}/apt-calls")" "$(grep -c "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT} " "${T}/apt-calls")"
    check "success recorded" [ -s "$INSTALLED_URL_FILE" ]

    # Live install fine, on-disk copy failed: not recorded, so the next run retries.
    rm -f "$INSTALLED_URL_FILE"
    inst=""
    run_apt() { inst="1.9.0-1"; return 1; }
    check "running version accepted despite wrapper failure" install_package "$url" 2>/dev/null
    check "wrapper failure leaves the install unrecorded" [ ! -e "$INSTALLED_URL_FILE" ]
    cleanup 2>/dev/null
    check_eq "download directory removed on exit" "" "$(find "${T}/log" -name 'ntpd-rs-installer.*')"
)

t_hooks_and_lock() (
    setup
    SCRIPT_PATH="${T}/elsewhere/my-copy.sh"
    SCRIPT_NAME="my-copy.sh"
    mkdir -p "${T}/elsewhere"
    printf 'script body\n' > "$SCRIPT_PATH"
    printf 'old version\n' > "${POST_MAIN_DIR}/${CANONICAL_NAME}"
    cp "$SCRIPT_PATH" "${POST_MAIN_DIR}/renamed.sh"
    printf 'unrelated\n' > "${POST_MAIN_DIR}/other.sh"
    disable_hooks 2>/dev/null
    check "canonical name disabled" [ -e "${POST_MAIN_DIR}/${CANONICAL_NAME}.disabled" ]
    check "identical copy under another name disabled" [ -e "${POST_MAIN_DIR}/renamed.sh.disabled" ]
    check "unrelated hook left alone" [ -e "${POST_MAIN_DIR}/other.sh" ]

    rm -f "$SCRIPT_PATH"
    (acquire_lock enforce 2>/dev/null; echo "continued") > "${T}/out"
    check_eq "queued run exits when its script was disabled" "" "$(cat "${T}/out")"
    (acquire_lock rollback 2>/dev/null; echo "continued") > "${T}/out"
    check_eq "rollback still runs" "continued" "$(cat "${T}/out")"
)

# Stub systemctl: records calls; "restart" fails while ${T}/fail-restart exists.
make_systemctl_stub() {
    cat > "${T}/systemctl" <<EOF
#!/bin/bash
echo "\$*" >> "${T}/systemctl.calls"
case "\$1" in
    restart) [ ! -e "${T}/fail-restart" ] \\
        && { [ ! -e "${T}/fail-in-sandbox" ] || [ ! -e "${T}/etc/systemd/system/ntpd-rs.service.d/10-sandbox.conf" ]; } ;;
    is-active) [ -e "${T}/active" ] ;;
    show) echo no ;;
    cat) exit 1 ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "${T}/systemctl"
    SYSTEMCTL="${T}/systemctl"
}

t_restart_tracking() (
    setup
    make_systemctl_stub
    write_env '  "a.example.org:1.1.1.1"'
    load_env 2>/dev/null
    LAN_IFACES=(br0); LAN_V4_ADDRS=(192.168.1.1); LAN_V6_TARGET=()
    ntp_ctl_bin() { :; }
    apply_intercept_rules() { :; }
    touch "${T}/active"

    (apply_and_enforce >/dev/null 2>&1)
    check "first run restarts" grep -q '^restart' "${T}/systemctl.calls"
    check "marker cleared after a successful restart" [ ! -e "$PENDING_RESTART_FILE" ]

    # A run that wrote the config but died before the restart.
    : > "${T}/systemctl.calls"
    touch "$PENDING_RESTART_FILE"
    (apply_and_enforce >/dev/null 2>&1)
    check "pending marker forces the restart on the next run" grep -q '^restart' "${T}/systemctl.calls"

    : > "${T}/systemctl.calls"
    (apply_and_enforce >/dev/null 2>&1)
    check_fails "no change, no marker: no restart" grep -q "^restart" "${T}/systemctl.calls"

    # A new config that won't start: the previous one comes back.
    local good
    good="$(cat "$NTPD_CONFIG")"
    check "a config exists before the failing change" [ -n "$good" ]
    LAN_V4_ADDRS=(192.168.1.1 192.168.2.1)
    touch "${T}/fail-restart"
    check_fails "failed start exits non-zero" apply_and_enforce
    check_eq "previous ntp.toml restored after a failed start" "$good" "$(cat "$NTPD_CONFIG")"

    # An earlier run wrote a config and died before restarting: this run has
    # no copy of its own, so the last config ntpd-rs started on comes back.
    check_eq "last-good copy saved after a successful start" "$good" "$(cat "$LAST_GOOD_CONFIG")"
    printf '# half-applied\n' > "$NTPD_CONFIG"
    PREV_NTP_CONFIG=""
    NTPD_SERVICE=ntpd-rs
    rm -f "${T}/fail-restart"
    restore_previous_config 2>/dev/null
    check_eq "last-good config restored when the run has no copy" "$good" "$(cat "$NTPD_CONFIG")"

    check "drop-in stops the intercept with the daemon" \
        grep -q "^ExecStopPost=-+.* -t nat -F ${NAT_CHAIN}\$" "${SYSTEMD_DIR}/ntpd-rs.service.d/override.conf"
    check "drop-in reloads the saved intercept on start" \
        grep -q "^ExecStartPost=-+.*--noflush ${INTERCEPT_V4_FILE}\$" "${SYSTEMD_DIR}/ntpd-rs.service.d/override.conf"
)

t_sandbox() (
    setup
    make_systemctl_stub
    write_env '  "a.example.org:1.1.1.1"'
    load_env 2>/dev/null
    LAN_IFACES=(br0); LAN_V4_ADDRS=(192.168.1.1); LAN_V6_TARGET=()
    ntp_ctl_bin() { :; }
    apply_intercept_rules() { :; }
    touch "${T}/active"
    local file="${SYSTEMD_DIR}/ntpd-rs.service.d/10-sandbox.conf" before

    (apply_and_enforce >/dev/null 2>&1)
    check "sandbox drop-in written" grep -qx 'CapabilityBoundingSet=CAP_SYS_TIME CAP_NET_BIND_SERVICE' "$file"
    check "box that starts with it: nothing remembered" [ ! -e "$SANDBOX_MEMO_FILE" ]

    # A box that already runs an older setup gets it on the next run.
    rm -f "$file"; : > "${T}/systemctl.calls"
    (apply_and_enforce >/dev/null 2>&1)
    check "added to an existing setup, with a reload and a restart" \
        eval '[ -e "$file" ] && grep -q "^daemon-reload" "${T}/systemctl.calls" && grep -q "^restart" "${T}/systemctl.calls"'

    # A broken config is not blamed on the sandbox.
    before="$(cat "$file")"
    LAN_V4_ADDRS=(192.168.1.1 192.168.2.1)
    touch "${T}/fail-restart"
    check_fails "a start that fails either way still fails" apply_and_enforce
    check_eq "and the sandbox is put back" "$before" "$(cat "$file" 2>/dev/null)"
    check "and not remembered as the cause" [ ! -e "$SANDBOX_MEMO_FILE" ]
    rm -f "${T}/fail-restart"

    # A box where ntpd-rs won't start in the sandbox: it runs without.
    touch "${T}/fail-in-sandbox"
    check "start that fails only in the sandbox: runs without it" eval '(apply_and_enforce) >"${T}/out" 2>&1'
    check "and says so" grep -q "runs without" "${T}/out"
    check "and the drop-in is gone" [ ! -e "$file" ]
    : > "${T}/systemctl.calls"
    (apply_and_enforce >/dev/null 2>&1)
    check_fails "the next run does not try it again" grep -q "^restart" "${T}/systemctl.calls"
    check "drop-in still gone" [ ! -e "$file" ]

    # A changed sandbox gets a new chance.
    printf 'other\n' > "$SANDBOX_MEMO_FILE"
    rm -f "${T}/fail-in-sandbox"
    (apply_and_enforce >/dev/null 2>&1)
    check "a different sandbox is tried" [ -e "$file" ]
)

# Stub of `ip -6 addr replace/del/show` keeping "iface addr" lines in ${T}/addrs.
make_ip_stub() {
    cat > "${T}/ip" <<EOF
#!/bin/bash
db="${T}/addrs"; touch "\$db"
[ "\$1" = "-6" ] || exit 0
oneline=0; [ "\$2" = "-o" ] && { oneline=1; shift; }
[ "\$2" = "addr" ] || exit 0
# Like the kernel: an address is the same whatever its spelling.
canon() { sed -E 's/(^|:)0+([0-9a-f])/\1\2/g'; }
[ "\$3" = show ] || set -- "\$1" "\$2" "\$3" "\$(printf '%s' "\$4" | canon)" "\${@:5}"
case "\$3" in
    replace) grep -qx "\$6 \$4" "\$db" || echo "\$6 \$4" >> "\$db" ;;
    del)     grep -vx "\$6 \$4" "\$db" > "\$db.n"; mv "\$db.n" "\$db" ;;
    show)    if [ "\$oneline" = 1 ]; then
                 awk -v i="\$5" '\$1 == i { print "1: " i " inet6 " \$2 " scope global" }' "\$db"
             else
                 awk -v i="\$5" '\$1 == i { print "    inet6 " \$2 " scope global" }' "\$db"
             fi ;;
esac
EOF
    chmod +x "${T}/ip"
    IP="${T}/ip"
}

t_static_ula() (
    setup
    make_ip_stub
    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_IPV6_ULA_PREFIX="FD12:3456:789a"\n' >> "$ENV_FILE"
    load_env 2>/dev/null
    LAN_IFACES=(br0 br1)
    sync_static_ula 2>/dev/null
    check_eq "one fixed address per LAN interface" $'br0 fd12:3456:789a:1::123/128\nbr1 fd12:3456:789a:2::123/128' "$(cat "${T}/addrs")"
    check_eq "fixed address is the IPv6 target" "fd12:3456:789a:2::123" "${STATIC_ULA[br1]}"
    sync_static_ula 2>/dev/null
    check_eq "re-run adds nothing twice" 2 "$(wc -l < "${T}/addrs")"

    LAN_IFACES=(br0)
    sync_static_ula 2>/dev/null
    check_eq "address on a no-longer-LAN interface removed" "br0 fd12:3456:789a:1::123/128" "$(cat "${T}/addrs")"
    check "rollback removes the addresses" remove_static_ula
    check_eq "no addresses left" "" "$(cat "${T}/addrs")"

    sync_static_ula 2>/dev/null
    NTPD_RS_IPV6_ULA_PREFIX=""
    sync_static_ula 2>/dev/null
    check_eq "option turned off: addresses removed" "" "$(cat "${T}/addrs")"
    check "option turned off: state file gone" [ ! -e "$STATIC_ULA_FILE" ]

    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_IPV6_ULA_PREFIX="2001:db8:1"\n' >> "$ENV_FILE"
    check_fails "non-ULA prefix rejected" load_env
)

t_ula_auto() (
    setup
    make_ip_stub
    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_IPV6_ULA_PREFIX="auto"\n' >> "$ENV_FILE"
    load_env 2>/dev/null
    check_eq "auto accepted" auto "$NTPD_RS_IPV6_ULA_PREFIX"
    LAN_IFACES=(br0 br1 br2 br3)
    {
        echo "br0 2600:4041:1d8:fa00::1/64"      # ISP address only: needs one
        echo "br1 fd00:aaaa:bbbb::1/64"           # has its own ULA: leave alone
                                                # br2: no global IPv6 at all (`scope global` skips link-local)
    } > "${T}/addrs"
    mkdir -p "${SYS_IPV6_DIR}/br3"
    echo "br3 2600:4041:1d8:fb00::1/64" >> "${T}/addrs"
    echo 1 > "${SYS_IPV6_DIR}/br3/disable_ipv6"  # IPv6 disabled: leave alone

    sync_static_ula 2>/dev/null
    local prefix
    prefix="$(cat "$ULA_PREFIX_FILE")"
    check "prefix generated and saved" eval '[[ "$prefix" =~ $ULA_PREFIX_RE ]]'
    check_eq "interface with just an ISP address gets one" "${prefix}:1::123" "${STATIC_ULA[br0]:-}"
    check_eq "interface with a ULA untouched" "" "${STATIC_ULA[br1]:-}"
    check_eq "once a prefix exists, no global address needed (DHCPv6-PD boot race)" "${prefix}:3::123" "${STATIC_ULA[br2]:-}"
    check_eq "interface with IPv6 disabled untouched" "" "${STATIC_ULA[br3]:-}"
    check_eq "two addresses added" 2 "$(grep -c '::123/128' "${T}/addrs")"

    # Second run: the prefix is kept, and our own address on br0 doesn't
    # count as "has a ULA" (which would remove it again).
    STATIC_ULA=()
    sync_static_ula 2>/dev/null
    check_eq "prefix stable across runs" "$prefix" "$(cat "$ULA_PREFIX_FILE")"
    check_eq "address kept on the second run" "${prefix}:1::123" "${STATIC_ULA[br0]:-}"
    check_eq "not added twice" 2 "$(grep -c '::123/128' "${T}/addrs")"

    # The interface later gets a ULA of its own: ours goes away.
    echo "br0 fd00:cccc:dddd::1/64" >> "${T}/addrs"
    STATIC_ULA=()
    sync_static_ula 2>/dev/null
    check_eq "own ULA appears: fixed address removed from that interface" 0 "$(grep -c '^br0 .*::123/128' "${T}/addrs")"
    check "prefix file kept for later" [ -s "$ULA_PREFIX_FILE" ]

    # "off" removes what auto added.
    grep -v 'fd00:cccc' "${T}/addrs" > "${T}/a2"; mv "${T}/a2" "${T}/addrs"
    STATIC_ULA=()
    sync_static_ula 2>/dev/null
    check_eq "back again" 1 "$(grep -c '^br0 .*::123/128' "${T}/addrs")"
    NTPD_RS_IPV6_ULA_PREFIX=off
    STATIC_ULA=()
    sync_static_ula 2>/dev/null
    check_eq "off: added address removed" 0 "$(grep -c '::123/128' "${T}/addrs")"
    check_eq "off: no fixed target" "" "${STATIC_ULA[br0]:-}"

    # A prefix that can't be saved is not used (it would change every run).
    NTPD_RS_IPV6_ULA_PREFIX=auto
    rm -f "$ULA_PREFIX_FILE"
    ULA_PREFIX_FILE="${T}/no/such/dir/prefix"
    write_if_changed() { WRITE_CHANGED=0; return 1; }
    STATIC_ULA=()
    sync_static_ula 2>/dev/null
    check_eq "unsaved prefix: nothing added" 0 "$(grep -c '::123/128' "${T}/addrs")"
)

# Prefixes are stored and compared the way `ip` prints them.
t_ula_canonical() (
    setup
    make_ip_stub
    check_eq "leading zeros stripped" "fd00:abc:0" "$(canonical_ula_prefix fd00:0ABC:0000)"
    check_eq "already canonical unchanged" "fd5c:8e2a:b719" "$(canonical_ula_prefix fd5c:8e2a:b719)"
    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_IPV6_ULA_PREFIX="fd00:0abc:0def"\n' >> "$ENV_FILE"
    load_env 2>/dev/null
    check_eq "explicit prefix canonicalized on load" "fd00:abc:def" "$NTPD_RS_IPV6_ULA_PREFIX"
    printf 'fd00:0abc:0def\n' > "$ULA_PREFIX_FILE"
    check_eq "saved auto prefix canonicalized" "fd00:abc:def" "$(saved_ula_prefix)"

    # Upgrade from a version that stored the non-canonical spelling: the
    # same address must survive the run (it used to be deleted right after
    # being re-added), and only one copy may exist.
    LAN_IFACES=(br0)
    NTPD_RS_IPV6_ULA_PREFIX="fd00:abc:def"
    echo "br0 fd00:abc:def:1::123/128" > "${T}/addrs"     # kernel spelling
    echo "br0 fd00:0abc:0def:1::123" > "$STATIC_ULA_FILE"  # old state file spelling
    sync_static_ula 2>/dev/null
    check_eq "address present after migrating run" "br0 fd00:abc:def:1::123/128" "$(cat "${T}/addrs")"
    check_eq "state file now canonical" "br0 fd00:abc:def:1::123" "$(cat "$STATIC_ULA_FILE")"

    # Our own address under an earlier prefix is not "the interface's own ULA".
    NTPD_RS_IPV6_ULA_PREFIX=auto
    rm -f "$ULA_PREFIX_FILE"
    echo "br0 2600:4041:1d8:fa00::1/64" >> "${T}/addrs"
    check "switching to auto: our old address doesn't block it" auto_needs_fixed_addr br0 ""
)

# --rollback finds the address however the state file spells it.
t_ula_rollback_spelling() (
    setup
    local calls="${T}/ip.calls"
    IP="${T}/ip"
    cat > "$IP" <<EOF
#!/bin/bash
echo "\$*" >> "$calls"
case "\$*" in
    "-6 addr del fd00:0abc:0def:1::123/128 dev br0") rm -f "${T}/present" ;;
    *" to fd00:0abc:0def:1::123/128") [ -e "${T}/present" ] && echo "    inet6 fd00:abc:def:1::123/128 scope global" ;;
esac
exit 0
EOF
    chmod +x "$IP"
    touch "${T}/present"
    echo "br0 fd00:0abc:0def:1::123" > "$STATIC_ULA_FILE"
    check "rollback succeeds with a non-canonical state file" remove_static_ula
    check "address deleted" [ ! -e "${T}/present" ]
    check "state file removed" [ ! -e "$STATIC_ULA_FILE" ]
)

t_ula_modes() (
    setup
    write_env '  "a.example.org:1.1.1.1"'
    check "unset behaves as off" eval 'load_env 2>/dev/null && [ "$NTPD_RS_IPV6_ULA_PREFIX" = off ]'
    printf 'NTPD_RS_IPV6_ULA_PREFIX=""\n' >> "$ENV_FILE"
    check "empty behaves as off" eval 'load_env 2>/dev/null && [ "$NTPD_RS_IPV6_ULA_PREFIX" = off ]'
    printf 'NTPD_RS_IPV6_ULA_PREFIX="AUTO"\n' >> "$ENV_FILE"
    check "AUTO accepted case-insensitively" eval 'load_env 2>/dev/null && [ "$NTPD_RS_IPV6_ULA_PREFIX" = auto ]'
    printf 'NTPD_RS_IPV6_ULA_PREFIX="maybe"\n' >> "$ENV_FILE"
    check_fails "unknown value rejected" load_env
)

# A daemon that isn't running must never get the LAN's NTP traffic.
t_fail_open() (
    setup
    make_systemctl_stub
    write_env '  "a.example.org:1.1.1.1"'
    load_env 2>/dev/null
    LAN_IFACES=(br0); LAN_V4_ADDRS=(192.168.1.1); LAN_V6_TARGET=()
    ntp_ctl_bin() { :; }
    apply_intercept_rules() { touch "${T}/intercept-on"; }
    intercept_off() { touch "${T}/intercept-off"; }
    rm -f "${T}/active"
    printf '9\n' > "$RESTART_COUNTER_FILE"   # restart budget used up

    (apply_and_enforce >/dev/null 2>&1)
    check "dead daemon: intercept not installed" [ ! -e "${T}/intercept-on" ]
    check_fails "dead daemon: run fails" apply_and_enforce
    (FAIL_OPEN=1; NTPD_SERVICE=ntpd-rs; false; cleanup >/dev/null 2>&1)
    check "failed run with dead daemon: intercept turned off" [ -e "${T}/intercept-off" ]
    check "fresh box: timesyncd started as a fallback" grep -q '^start systemd-timesyncd' "${T}/systemctl.calls"

    rm -f "${T}/intercept-off"
    touch "${T}/active"
    (FAIL_OPEN=1; NTPD_SERVICE=ntpd-rs; false; cleanup >/dev/null 2>&1)
    check "failed run with running daemon: intercept kept" [ ! -e "${T}/intercept-off" ]
    rm -f "${T}/active"
    (FAIL_OPEN=0; false; cleanup >/dev/null 2>&1)
    check "not armed (e.g. --verify-sources): intercept kept" [ ! -e "${T}/intercept-off" ]
)

# Resolver down or a lost packet must not look like dead servers.
t_verify_dns() (
    setup
    write_env '  "pinned.example.org:192.0.2.1"
  "unpinned.example.org"'
    load_env 2>/dev/null
    dig() { return 9; }            # no answer from the resolver
    nts_ke_probe_once() { PROBE_REASON="no response on 4460"; return 1; }
    verify_sources >/dev/null 2>&1
    check_eq "resolver down: only the pinned server is judged" 1 "${#VERIFY_ACTIONS[@]}"
    check_fails "resolver down: no 'does not resolve' claim" grep -q 'does not resolve' <<<"${VERIFY_ACTIONS[0]}"

    local calls=0
    nts_ke_probe_once() { calls=$((calls + 1)); PROBE_REASON="no response on 4460"; [ "$calls" -ge 2 ]; }
    check "timed-out probe is retried once" nts_ke_probe 192.0.2.1 pinned.example.org
    calls=0
    nts_ke_probe_once() { calls=$((calls + 1)); PROBE_REASON="connection refused on 4460"; return 1; }
    nts_ke_probe 192.0.2.1 pinned.example.org
    check_eq "refused probe is not retried" 1 "$calls"
)

t_intercept_exempt() (
    setup
    local a
    for a in aa:bb:cc:dd:ee:ff AA:BB:CC:DD:EE:FF 192.168.1.50 192.168.1.48/28 10.0.0.0/8 fd12:3456:789a::5 2001:db8:1::/64 ::1/128; do
        check "exempt entry accepted: $a" parse_exempt_entry "$a"
    done
    for a in aa:bb:cc:dd:ee 192.168.1.50/33 192.168.1.50/ 2001:db8::/129 192.168.1.50/x 999.1.1.1 host.example.org \
             "192.168.1.1;reboot" "" aa:bb:cc:dd:ee:gg 192.168.1.010; do
        check_fails "exempt entry rejected: '$a'" parse_exempt_entry "$a"
    done
    parse_exempt_entry AA:BB:CC:DD:EE:FF
    check_eq "MAC lower-cased" aa:bb:cc:dd:ee:ff "$EXEMPT_VAL"
    check_eq "MAC kind" mac "$EXEMPT_KIND"

    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_INTERCEPT_EXEMPT=("aa:bb:cc:dd:ee:ff" "192.168.1.50" "fd12:3456:789a::5")\n' >> "$ENV_FILE"
    check "valid list loads" eval '(load_env) 2>/dev/null'
    load_env 2>/dev/null
    mac_match_supported() { return 0; }
    check_eq "IPv4 rules: MAC and IPv4 entry, no IPv6 entry" \
        $'-p udp --dport 123 -m mac --mac-source aa:bb:cc:dd:ee:ff -j RETURN\n-s 192.168.1.50 -p udp --dport 123 -j RETURN' \
        "$(exempt_rule_specs ipv4 iptables 2>/dev/null)"
    check_eq "IPv6 rules: MAC and IPv6 entry, no IPv4 entry" \
        $'-p udp --dport 123 -m mac --mac-source aa:bb:cc:dd:ee:ff -j RETURN\n-s fd12:3456:789a::5 -p udp --dport 123 -j RETURN' \
        "$(exempt_rule_specs ipv6 ip6tables 2>/dev/null)"
    mac_match_supported() { return 1; }
    check_eq "no mac match in the kernel: MAC entries dropped, IPs kept" \
        "-s 192.168.1.50 -p udp --dport 123 -j RETURN" "$(exempt_rule_specs ipv4 iptables 2>/dev/null)"
    check "...and it says so" eval 'exempt_rule_specs ipv4 iptables 2>&1 >/dev/null | grep -q "no MAC match"'

    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_INTERCEPT_EXEMPT=("0.0.0.0/0")\n' >> "$ENV_FILE"
    (load_env) 2>/dev/null
    check "/0 exemption warns that the intercept is effectively off" grep -q 'effectively off' "$LOG_FILE"

    write_env '  "a.example.org:1.1.1.1"'
    printf 'NTPD_RS_INTERCEPT_EXEMPT=("not-an-address")\n' >> "$ENV_FILE"
    check_fails "bad entry stops the run" load_env
    write_env '  "a.example.org:1.1.1.1"'
    check "unset list means no exemptions" eval 'load_env 2>/dev/null && [ "${#NTPD_RS_INTERCEPT_EXEMPT[@]}" -eq 0 ]'

    # Real firewall: the exemption comes first in the chain, and a rebuilt
    # chain without it drops it again.
    if ! command -v iptables >/dev/null || ! iptables -w 5 -t nat -S PREROUTING >/dev/null 2>&1; then
        skip "exemption rules in the real nat table (iptables nat table not usable here)"
        return 0
    fi
    IPTABLES="$(command -v iptables)"
    IP6TABLES="$(command -v ip6tables)"
    IPTABLES_RESTORE="$(command -v iptables-restore)"
    IP6TABLES_RESTORE="$(command -v ip6tables-restore)"
    NAT_CHAIN="NTPD_RS_TEST"
    INTERCEPT_V4_FILE="${T}/intercept.v4"
    INTERCEPT_V6_FILE="${T}/intercept.v6"
    LAN_IFACES=(br0)
    LAN_V6_TARGET=()
    unset -f mac_match_supported
    printf 'NTPD_RS_INTERCEPT_EXEMPT=("192.168.1.50" "192.168.1.48/28")\n' >> "$ENV_FILE"
    load_env 2>/dev/null
    apply_intercept_rules >/dev/null 2>&1
    check_eq "exemption rules precede the redirect" "RETURN RETURN REDIRECT" \
        "$(iptables -t nat -S "$NAT_CHAIN" | grep -- '-A ' | sed -E 's/.*-j ([A-Z]+).*/\1/' | tr '\n' ' ' | sed 's/ $//')"
    check "exemption saved for the unit's ExecStartPost" grep -q -- '-s 192.168.1.50' "$INTERCEPT_V4_FILE"
    NTPD_RS_INTERCEPT_EXEMPT=()
    apply_intercept_rules >/dev/null 2>&1
    check_eq "removing the entries removes the rules" "REDIRECT" \
        "$(iptables -t nat -S "$NAT_CHAIN" | grep -- '-A ' | sed -E 's/.*-j ([A-Z]+).*/\1/' | tr '\n' ' ' | sed 's/ $//')"
    remove_intercept_rules 2>/dev/null
)

t_iptables() (
    setup
    if ! command -v iptables >/dev/null || ! iptables -w 5 -t nat -S PREROUTING >/dev/null 2>&1; then
        skip "iptables tests (iptables nat table not usable here)"
        return 0
    fi
    IPTABLES="$(command -v iptables)"
    IP6TABLES="$(command -v ip6tables)"
    IPTABLES_RESTORE="$(command -v iptables-restore)"
    IP6TABLES_RESTORE="$(command -v ip6tables-restore)"
    NAT_CHAIN="NTPD_RS_TEST"
    LAN_IFACES=(br0 br1)
    LAN_V6_TARGET=(["br0"]="fd00::1")

    apply_intercept_rules >/dev/null 2>&1
    apply_intercept_rules >/dev/null 2>&1
    check_eq "IPv4 chain holds one rule per LAN interface" 2 "$(iptables -t nat -S "$NAT_CHAIN" | grep -c -- '-A ')"
    check_eq "PREROUTING jumps to the chain exactly once" 1 "$(iptables -t nat -S PREROUTING | grep -c -- "-j ${NAT_CHAIN}\$")"
    if ip6tables -t nat -S PREROUTING >/dev/null 2>&1; then
        check_eq "IPv6 chain holds the DNAT rule" 1 "$(ip6tables -t nat -S "$NAT_CHAIN" | grep -c 'DNAT')"
    fi

    LAN_IFACES=(br0)
    IPTABLES_RESTORE="/nonexistent"   # fallback path
    apply_intercept_rules >/dev/null 2>&1
    check_eq "fallback rebuild replaces the rules" 1 "$(iptables -t nat -S "$NAT_CHAIN" | grep -c -- '-A ')"

    # Legacy rule from older versions of the script.
    iptables -t nat -A PREROUTING -i br9 -p udp -m udp --dport 123 -j REDIRECT --to-ports 123
    # What the unit's ExecStartPost/ExecStopPost do with the saved payload.
    INTERCEPT_V4_FILE="${T}/intercept.v4"
    IPTABLES_RESTORE="$(command -v iptables-restore)"
    apply_intercept_rules >/dev/null 2>&1
    check "payload saved for ExecStartPost" grep -q -- "-A ${NAT_CHAIN} -i br0" "$INTERCEPT_V4_FILE"
    iptables -w 5 -t nat -F "$NAT_CHAIN"
    iptables-restore -w 5 --noflush "$INTERCEPT_V4_FILE"
    check_eq "ExecStartPost restore brings the rules back" 1 "$(iptables -t nat -S "$NAT_CHAIN" | grep -c -- '-A ')"
    check_eq "restore doesn't add a second jump" 1 "$(iptables -t nat -S PREROUTING | grep -c -- "-j ${NAT_CHAIN}\$")"

    check "remove_intercept_rules reports success" eval 'remove_intercept_rules 2>/dev/null'
    check "saved payload removed" [ ! -e "$INTERCEPT_V4_FILE" ]
    check_fails "chain gone" iptables -t nat -S "$NAT_CHAIN"
    check_fails "legacy rule gone" eval 'iptables -t nat -S PREROUTING | grep -q br9'
)

t_rollback() (
    setup
    make_systemctl_stub
    run_apt() { :; }
    IPTABLES="$(command -v iptables || echo /nonexistent)"
    IP6TABLES="$(command -v ip6tables || echo /nonexistent)"
    NAT_CHAIN="NTPD_RS_TEST"
    if ! "$IPTABLES" -w 5 -t nat -S PREROUTING >/dev/null 2>&1; then
        remove_intercept_rules() { :; }   # no usable nat table here
    fi
    SCRIPT_PATH="${POST_MAIN_DIR}/${CANONICAL_NAME}"
    SCRIPT_NAME="$CANONICAL_NAME"
    printf 'script\n' > "$SCRIPT_PATH"
    mkdir -p "${SYSTEMD_DIR}/ntpd-rs.service.d" "$(dirname "$APT_PIN_FILE")"
    printf 'ours\n' > "${SYSTEMD_DIR}/ntpd-rs.service.d/override.conf"
    printf 'ours\n' > "${SYSTEMD_DIR}/ntpd-rs.service.d/10-sandbox.conf"
    printf 'users own\n' > "${SYSTEMD_DIR}/ntpd-rs.service.d/local.conf"
    printf 'pin\n' > "$APT_PIN_FILE"
    printf '127.0.0.1 localhost\n%s\n1.1.1.1 x\n%s\n' "$HOSTS_BEGIN" "$HOSTS_END" > "$HOSTS_FILE"
    touch "$PENDING_RESTART_FILE"

    check "rollback succeeds" eval '(mode_rollback) >/dev/null 2>&1'
    check "hook disabled" [ -e "${SCRIPT_PATH}.disabled" ]
    check "our override removed" [ ! -e "${SYSTEMD_DIR}/ntpd-rs.service.d/override.conf" ]
    check "our sandbox removed" [ ! -e "${SYSTEMD_DIR}/ntpd-rs.service.d/10-sandbox.conf" ]
    check "user's own drop-in kept" [ -e "${SYSTEMD_DIR}/ntpd-rs.service.d/local.conf" ]
    check "apt pin removed" [ ! -e "$APT_PIN_FILE" ]
    check_eq "hosts block removed" "127.0.0.1 localhost" "$(cat "$HOSTS_FILE")"
    check "pending-restart marker removed" [ ! -e "$PENDING_RESTART_FILE" ]
    check "timesyncd enabled" grep -q 'enable --now systemd-timesyncd' "${T}/systemctl.calls"

    # A failing step must not stop the others, and must fail the rollback.
    printf '%s\nunterminated\n' "$HOSTS_BEGIN" > "$HOSTS_FILE"
    printf 'pin\n' > "$APT_PIN_FILE"
    check_fails "rollback with a failing step exits non-zero" mode_rollback
    check "later steps still ran" [ ! -e "$APT_PIN_FILE" ]
)

# --status / --validate / --install-env (the interface firewalla-nts-top uses).
t_machine_interface() (
    setup
    command -v jq >/dev/null || { skip "machine interface tests (jq missing)"; return 0; }
    local out cand="${T}/cand.env" sha

    check_eq "json_str escapes quotes and backslashes" '"a\"b\\c"' "$(json_str 'a"b\c')"
    check_eq "json_str keeps newlines as text" '"a\nb"' "$(json_str $'a\nb')"
    check_eq "json_str drops control and non-ASCII bytes" '"ab"' "$(json_str $'a\x01\xc3\xa9b')"
    check_eq "json_strs of nothing" '[]' "$(json_strs)"
    check_eq "json_strs" '["a","b"]' "$(json_strs a b)"

    # --validate
    write_env '  "time.cloudflare.com:162.159.200.1"
  "geo.example.org"' '  "srv.sectime.org.:4"'
    cp "$ENV_FILE" "$cand"
    out="$(mode_validate "$cand" 2>/dev/null)"
    check "validate: output is JSON" jqq . <<<"$out"
    check_eq "validate: ok" true "$(jq -r .ok <<<"$out")"
    check_eq "validate: api" 1 "$(jq -r .api <<<"$out")"
    check_eq "validate: server entry" "time.cloudflare.com:162.159.200.1" "$(jq -r '.config.servers[0].entry' <<<"$out")"
    check_eq "validate: server ip" "162.159.200.1" "$(jq -r '.config.servers[0].ip' <<<"$out")"
    check_eq "validate: unpinned server has empty ip" "" "$(jq -r '.config.servers[1].ip' <<<"$out")"
    check_eq "validate: pool parsed" "srv.sectime.org." "$(jq -r '.config.pools[0].address' <<<"$out")"
    check_eq "validate: pool count" 4 "$(jq -r '.config.pools[0].count' <<<"$out")"
    check_eq "validate: pool srv" true "$(jq -r '.config.pools[0].srv' <<<"$out")"
    check_eq "validate: version" 1.9.0 "$(jq -r '.config.version' <<<"$out")"
    check_eq "validate: no errors" 0 "$(jq '.errors | length' <<<"$out")"
    check "validate: wrote no log file" [ ! -e "$LOG_FILE" ]

    write_env '  "bad host:1.2.3.4"'
    cp "$ENV_FILE" "$cand"
    out="$(mode_validate "$cand" 2>/dev/null)"
    check_eq "validate bad: not ok" false "$(jq -r .ok <<<"$out")"
    check "validate bad: error names the entry" jqq '.errors[0] | test("Malformed NTPD_RS_NTS_SERVERS entry")' <<<"$out"
    check_eq "validate bad: config is null" null "$(jq -c .config <<<"$out")"

    printf 'NTPD_RS_NTS_SERVERS=("a.example.org")\nexit 0\n' > "$cand"
    out="$(mode_validate "$cand" 2>/dev/null)"
    check_eq "validate: a file that exits early is refused" false "$(jq -r .ok <<<"$out")"

    printf 'NTPD_RS_NTS_SERVERS=("a.example.org")\n' > "$cand"
    printf 'NTPD_RS_INTERCEPT_EXEMPT=("0.0.0.0/0")\nNTPD_RS_NTS_SERVERS=("a.example.org" "b.example.org" "c.example.org")\n' > "$cand"
    out="$(mode_validate "$cand" 2>/dev/null)"
    check_eq "validate: warnings are reported" 1 "$(jq '.warnings | length' <<<"$out")"
    check_eq "validate: warning file still ok" true "$(jq -r .ok <<<"$out")"

    printf 'NTPD_RS_NTS_SERVERS=("a.example.org")\r\n' > "$cand"
    check_eq "validate: CRLF refused" false "$(jq -r .ok <<<"$(mode_validate "$cand" 2>/dev/null)")"

    ln -sf "$cand" "${T}/link.env"
    check_eq "validate: symlink refused" false "$(jq -r .ok <<<"$(mode_validate "${T}/link.env" 2>/dev/null)")"
    check_eq "validate: relative path refused" false "$(jq -r .ok <<<"$(mode_validate "cand.env" 2>/dev/null)")"
    check_eq "validate: missing file refused" false "$(jq -r .ok <<<"$(mode_validate "${T}/none.env" 2>/dev/null)")"
    check_eq "validate: odd characters in the path refused" false "$(jq -r .ok <<<"$(mode_validate "${T}/a b" 2>/dev/null)")"
    head -c $((MAX_ENV_BYTES + 10)) /dev/zero | tr '\0' '#' > "$cand"
    out="$(mode_validate "$cand" 2>/dev/null)"
    check_eq "validate: oversize refused" false "$(jq -r .ok <<<"$out")"
    check "validate: oversize says why" jqq '.errors[0] | test("larger than")' <<<"$out"

    # --status
    write_env '  "time.cloudflare.com:162.159.200.1"'
    sha="$(sha256sum "$ENV_FILE" | cut -d' ' -f1)"
    SYSTEMCTL=true
    IPTABLES=/nonexistent
    IP6TABLES=/nonexistent
    out="$(mode_status 2>/dev/null)"
    check "status: output is JSON" jqq . <<<"$out"
    check_eq "status: api" 1 "$(jq -r .api <<<"$out")"
    check_eq "status: env sha" "$sha" "$(jq -r .env.sha256 <<<"$out")"
    check_eq "status: env valid" true "$(jq -r .env.valid <<<"$out")"
    check_eq "status: env path" "$ENV_FILE" "$(jq -r .env.path <<<"$out")"
    check_eq "status: daemon kind" ntpd-rs "$(jq -r .daemon.kind <<<"$out")"
    check_eq "status: daemon active" true "$(jq -r .daemon.active <<<"$out")"
    check_eq "status: no applied marker" null "$(jq -c .applied.env_sha256 <<<"$out")"
    check_eq "status: pending unknown without marker" null "$(jq -c .applied.pending <<<"$out")"
    check_eq "status: chain missing" false "$(jq -r .intercept.v4.chain <<<"$out")"
    check_eq "status: hosts block absent" false "$(jq -r .hosts_block <<<"$out")"
    check_eq "status: competing services listed" '["ntp","ntpdate","systemd-timesyncd","ntp-systemd-netif","chrony","chronyd","ntpsec"]' "$(jq -c .competing_active <<<"$out")"
    check "status: wrote no log file" [ ! -e "$LOG_FILE" ]
    check_eq "status: env not legacy" false "$(jq -r .env.legacy <<<"$out")"
    check "status: lists its features" jqq '.features | index("lock-wait") and index("last-install")' <<<"$out"
    check_eq "status: script version" "$SCRIPT_VERSION" "$(jq -r .script_version <<<"$out")"
    check_eq "status: no last install yet" null "$(jq -c .last_install <<<"$out")"
    printf '{"api":1,"started":1,"rc":0}\n' > "$LAST_INSTALL_FILE"
    check_eq "status: last install passed on" 0 "$(jq -r .last_install.rc <<<"$(mode_status 2>/dev/null)")"
    printf 'garbage"}\n' > "$LAST_INSTALL_FILE"
    check_eq "status: damaged last install is null" null "$(jq -c .last_install <<<"$(mode_status 2>/dev/null)")"
    rm -f "$LAST_INSTALL_FILE"
    printf '%s\n' "$sha" > "$APPLIED_ENV_FILE"
    check_eq "status: applied marker matches" false "$(jq -r .applied.pending <<<"$(mode_status 2>/dev/null)")"
    printf '%s\n' "$(printf x | sha256sum | cut -d' ' -f1)" > "$APPLIED_ENV_FILE"
    check_eq "status: changed env is pending" true "$(jq -r .applied.pending <<<"$(mode_status 2>/dev/null)")"
    printf 'NTPD_RS_NTS_SERVERS=(\n' > "$ENV_FILE"
    out="$(mode_status 2>/dev/null)"
    check_eq "status: broken env reported, not fatal" false "$(jq -r .env.valid <<<"$out")"
    check "status: broken env has an error" jqq '.env.errors | length > 0' <<<"$out"
    mkdir -p "$(dirname "$LEGACY_ENV_FILE")"
    write_env '  "time.cloudflare.com:162.159.200.1"'
    mv "$ENV_FILE" "$LEGACY_ENV_FILE"
    check_eq "status: legacy env flagged" true "$(jq -r .env.legacy <<<"$(mode_status 2>/dev/null)")"
    rm -f "$LEGACY_ENV_FILE"
    out="$(mode_status 2>/dev/null)"
    check_eq "status: missing env" false "$(jq -r .env.exists <<<"$out")"
    check "status: missing env has an error" jqq '.env.errors[0] | test("not found")' <<<"$out"

    # record_applied_env
    write_env '  "time.cloudflare.com:162.159.200.1"'
    rm -f "$APPLIED_ENV_FILE"
    record_applied_env 2>/dev/null
    check_eq "record_applied_env writes the env hash" "$(sha256sum "$ENV_FILE" | cut -d' ' -f1)" "$(cat "$APPLIED_ENV_FILE")"
    check "rollback removes the marker" grep -q 'rm -f -- "\$PENDING_RESTART_FILE" "\$RESTART_COUNTER_FILE" "\$APPLIED_ENV_FILE"' "$SCRIPT"
)

t_install_env() (
    setup
    command -v jq >/dev/null || { skip "install-env tests (jq missing)"; return 0; }
    local out cand="${T}/new.env" sha before
    mode_update_config() { echo applied >> "${T}/applied.calls"; }

    write_env '  "time.cloudflare.com:162.159.200.1"'
    chmod 600 "$ENV_FILE"
    sha="$(sha256sum "$ENV_FILE" | cut -d' ' -f1)"
    before="$(cat "$ENV_FILE")"
    write_env '  "time.cloudflare.com:162.159.200.1"
  "ohio.time.system76.com:3.134.129.152"'
    cp "$ENV_FILE" "$cand"
    printf '%s\n' "$before" > "$ENV_FILE"
    chmod 600 "$ENV_FILE"

    check_fails "wrong sha refused" mode_install_env "$cand" "$(printf y | sha256sum | cut -d' ' -f1)" 0
    check_eq "wrong sha: live file untouched" "$before" "$(cat "$ENV_FILE")"
    check_fails "none refused while a live file exists" mode_install_env "$cand" none 0
    check_fails "relative path refused" mode_install_env new.env "$sha" 0
    ln -sf "$cand" "${T}/link.env"
    check_fails "symlink refused" mode_install_env "${T}/link.env" "$sha" 0
    printf 'NTPD_RS_NTS_SERVERS=("bad host")\n' > "${T}/bad.env"
    check_fails "invalid file refused" mode_install_env "${T}/bad.env" "$sha" 0
    check_eq "invalid: live file untouched" "$before" "$(cat "$ENV_FILE")"
    check_fails "no backup written by refusals" compgen -G "${CONFIG_HOME}/*.bak-*"

    out="$(mode_install_env "$cand" "$sha" 0 2>/dev/null)"
    check "install: JSON line" jqq . <<<"$out"
    check_eq "install: installed" true "$(jq -r .installed <<<"$out")"
    check_eq "install: changed" true "$(jq -r .changed <<<"$out")"
    check "install: backup file exists" [ -f "$(jq -r .backup <<<"$out")" ]
    check_eq "install: backup holds the old content" "$before" "$(cat "$(jq -r .backup <<<"$out")")"
    check "install: live file has the new content" cmp -s "$cand" "$ENV_FILE"
    check_eq "install: mode kept" 600 "$(stat -c %a "$ENV_FILE")"
    check "install: no apply without --apply" [ ! -e "${T}/applied.calls" ]
    check_eq "install: no temp files left" "" "$(find "$CONFIG_HOME" -maxdepth 1 -type f ! -name 'ntpd-rs.env*')"

    sha="$(sha256sum "$ENV_FILE" | cut -d' ' -f1)"
    out="$(mode_install_env "$cand" "$sha" 0 2>/dev/null)"
    check_eq "same content: not changed" false "$(jq -r .changed <<<"$out")"
    check_eq "same content: no backup" null "$(jq -c .backup <<<"$out")"

    out="$(mode_install_env "$cand" "$sha" 1 2>/dev/null)"
    check "--apply runs the update" [ -e "${T}/applied.calls" ]

    # The outcome is recorded however the run ends (cleanup runs on exit).
    rm -f "$LAST_INSTALL_FILE"
    sha="$(sha256sum "$ENV_FILE" | cut -d' ' -f1)"
    printf '# record test\n' >> "$cand"
    ( trap cleanup EXIT; mode_install_env "$cand" "$sha" 0 ) >/dev/null 2>&1
    check "record: written" jqq . "$LAST_INSTALL_FILE"
    check_eq "record: installed" true "$(jq -r .installed "$LAST_INSTALL_FILE")"
    check_eq "record: rc" 0 "$(jq -r .rc "$LAST_INSTALL_FILE")"
    check "record: backup named" jqq '.backup | test("bak-")' "$LAST_INSTALL_FILE"
    check_eq "record: live hash" "$(sha256sum "$ENV_FILE" | cut -d' ' -f1)" "$(jq -r .env_sha256 "$LAST_INSTALL_FILE")"
    ( trap cleanup EXIT; mode_install_env "$cand" "$(printf y | sha256sum | cut -d' ' -f1)" 0 ) >/dev/null 2>&1
    check_eq "record: refusal recorded as not installed" false "$(jq -r .installed "$LAST_INSTALL_FILE")"
    check_eq "record: refusal rc" 1 "$(jq -r .rc "$LAST_INSTALL_FILE")"
    mode_update_config() { die "apply failed"; }
    sha="$(sha256sum "$ENV_FILE" | cut -d' ' -f1)"
    printf '# apply fails\n' >> "$cand"
    ( trap cleanup EXIT; FAIL_OPEN=0; mode_install_env "$cand" "$sha" 1 ) >/dev/null 2>&1
    check_eq "record: failed apply keeps installed=true" true "$(jq -r .installed "$LAST_INSTALL_FILE")"
    check_eq "record: failed apply rc" 1 "$(jq -r .rc "$LAST_INSTALL_FILE")"
    check_eq "record: apply requested" true "$(jq -r .apply "$LAST_INSTALL_FILE")"
    mode_update_config() { echo applied >> "${T}/applied.calls"; }

    rm -f "$ENV_FILE"
    out="$(mode_install_env "$cand" none 0 2>/dev/null)"
    check_eq "fresh install: changed" true "$(jq -r .changed <<<"$out")"
    check_eq "fresh install: no backup" null "$(jq -c .backup <<<"$out")"
    check_eq "fresh install: mode 644" 644 "$(stat -c %a "$ENV_FILE")"
    rm -f "$ENV_FILE"
    mkdir -p "$(dirname "$LEGACY_ENV_FILE")"
    cp "$cand" "$LEGACY_ENV_FILE"
    check_fails "legacy env file blocks a fresh install" mode_install_env "$cand" none 0
)

t_machine_args() (
    setup
    check_fails "--status needs --json" main --status
    check_fails "--validate needs --json" main --validate --env /x
    check_fails "--validate needs --env" main --validate --json
    check_fails "--env only with --validate" main --env /x --update-config
    check_fails "--json only with status/validate" main --json --update-config
    check_fails "--apply only with --install-env" main --apply --update-config
    check_fails "--install-env needs --expect-sha" main --install-env /x
    check_fails "--install-env rejects a short sha" main --install-env /x --expect-sha abc
    check_fails "--install-env rejects upper-case sha" main --install-env /x --expect-sha "$(printf '%064d' 0 | tr 0 A)"
    check_fails "only one mode" main --update-config --rollback
    check_fails "--status with another mode" main --status --json --rollback
    check_fails "--install-env needs a value" main --install-env
    check "usage lists the new modes" grep -q -e '--install-env FILE --expect-sha' "$SCRIPT"
    check_fails "--lock-wait needs a value" main --update-config --lock-wait
    check_fails "--lock-wait rejects text" main --update-config --lock-wait soon
    check_fails "--lock-wait rejects > 3600" main --update-config --lock-wait 3601
    check_fails "--lock-wait not with --status" main --status --json --lock-wait 5
    check_fails "--lock-wait not with --validate" main --validate --env /x --json --lock-wait 5
    check_fails "--lock-wait not with a plain --verify-sources" main --verify-sources --lock-wait 5
    check_eq "--lock-wait with --verify-sources --fix" "fix=1 wait=5" \
        "$( { mode_verify_sources() { echo "fix=$1 wait=$LOCK_WAIT_SECONDS"; }; protect_output() { :; }; main --verify-sources --fix --lock-wait 5; } 2>/dev/null )"
    check_eq "--version" "${CANONICAL_NAME} ${SCRIPT_VERSION}" "$(main --version)"
)

t_lock_wait() (
    setup
    SCRIPT_PATH="$SCRIPT"
    exec 8>"$LOCK_FILE"
    flock 8
    LOCK_WAIT_SECONDS=0
    local start
    start="$(date +%s)"
    check_fails "--lock-wait 0: busy lock fails at once" acquire_lock update
    check "--lock-wait 0: did not wait" [ $(( $(date +%s) - start )) -lt 3 ]
    LOCK_WAIT_SECONDS=1
    check_fails "--lock-wait 1: gives up after a second" acquire_lock update
    flock -u 8
    LOCK_WAIT_SECONDS=0
    check "--lock-wait 0: free lock is taken" acquire_lock update
)

t_protect_output() (
    setup
    local marker="${T}/finished"
    # Without a terminal, a reader that goes away must not end the run (set -e on).
    ( set -e; protect_output; sleep 0.3; log "after the reader left"; echo stdout-line
      printf 'x\n'; touch "$marker" ) 2>&1 | true
    sleep 0.5
    check "run finishes after its reader went away" [ -e "$marker" ]
    rm -f "$marker"
    ( set -e; sleep 0.3; echo stdout-line; touch "$marker" ) | true
    sleep 0.5
    check_fails "control: unprotected run dies on the closed pipe" [ -e "$marker" ]
    check_eq "output still arrives when someone reads it" "hello" "$( ( protect_output; echo hello ) | cat )"
    check "log still writes the log file" grep -q "after the reader left" "$LOG_FILE"
)

t_env_backup_rotation() (
    # Backups of the env file are capped at ENV_BACKUP_KEEP, newest kept, by name stamp.
    setup
    local i b
    write_env '  "time.cloudflare.com:162.159.200.1"'
    ENV_BACKUP_KEEP=3
    for i in 01 02 03 04 05; do
        printf 'old %s\n' "$i" > "${ENV_FILE}.bak-20261201-0000${i}"
        touch -d "2020-01-${i}" "${ENV_FILE}.bak-20261201-0000${i}"
    done
    # Reverse mtimes: ordering must come from the name, not the mtime (cp -p).
    touch -d 2030-01-01 "${ENV_FILE}.bak-20261201-000001"
    printf 'pid\n' > "${ENV_FILE}.bak-20261201-000005-42"
    : > "${ENV_FILE}.bak-notes"
    mkdir "${ENV_FILE}.bak-20261201-000000"
    : > "${CONFIG_HOME}/other.env.bak-20261201-000000"

    prune_env_backups >/dev/null 2>&1
    check_eq "prune: newest 3 kept" \
        "ntpd-rs.env.bak-20261201-000004 ntpd-rs.env.bak-20261201-000005 ntpd-rs.env.bak-20261201-000005-42" \
        "$(cd "$CONFIG_HOME" && find . -maxdepth 1 -type f -name 'ntpd-rs.env.bak-2*' -printf '%f\n' | sort | tr '\n' ' ' | sed 's/ $//')"
    check "prune: non-matching file left alone" [ -f "${ENV_FILE}.bak-notes" ]
    check "prune: directory left alone" [ -d "${ENV_FILE}.bak-20261201-000000" ]
    check "prune: other file's backup left alone" [ -f "${CONFIG_HOME}/other.env.bak-20261201-000000" ]

    backup_env_file >/dev/null 2>&1
    b="$ENV_BACKUP"
    check "backup: new file exists" [ -f "$b" ]
    check "backup: holds the env content" cmp -s "$ENV_FILE" "$b"
    check_eq "backup: count stays at the cap" 3 \
        "$(find "$CONFIG_HOME" -maxdepth 1 -type f -name 'ntpd-rs.env.bak-2*' | wc -l)"
    check_fails "backup: oldest removed" [ -e "${ENV_FILE}.bak-20261201-000004" ]

    ENV_BACKUP_KEEP=10
    prune_env_backups >/dev/null 2>&1
    check_eq "prune under cap: nothing removed" 3 \
        "$(find "$CONFIG_HOME" -maxdepth 1 -type f -name 'ntpd-rs.env.bak-2*' | wc -l)"
)

t_standalone() (
    # The script needs nothing from firewalla-nts-top: the new options are optional
    # and every default path behaves as before.
    setup
    check "no reference to nts-top code" bash -c "! grep -n 'ntstop' \"\$1\"" _ "$SCRIPT"
    check "help works without a tool" bash -c 'bash "$1" --help >/dev/null' _ "$SCRIPT"
    check_eq "default lock wait unchanged" 900 "$LOCK_WAIT_SECONDS"
)

# ─────────────────── SECOND BOUNDARY AUDIT (Dec 22 2026) ──────────────────────
t_env_changed_while_loading() (
    # An edit saved while an apply runs must not be recorded as applied.
    setup
    ensure_work_dir
    write_env '  "a.example.org:1.1.1.1"'
    local loaded
    loaded="$(sha256sum "$ENV_FILE" | cut -d' ' -f1)"
    load_env 2>/dev/null
    write_env '  "b.example.org:2.2.2.2"'
    record_applied_env 2>/dev/null
    check_eq "the hash recorded is of the file that was loaded" "$loaded" "$(cat "$APPLIED_ENV_FILE")"

    # Saved between being read and being hashed: refuse rather than guess.
    write_env '  "a.example.org:1.1.1.1"'
    eval "orig_$(declare -f read_env_file)"
    read_env_file() { orig_read_env_file "$@"; printf '# edited\n' >> "$1"; }
    check_fails "file changed while it was being read is an error" load_env
)

t_env_backup_integrity() (
    setup
    local i
    write_env '  "time.cloudflare.com:162.159.200.1"'
    ENV_BACKUP_KEEP=3
    for i in 1 2 3; do printf 'old\n' > "${ENV_FILE}.bak-2099010${i}-000000"; done
    backup_env_file 2>/dev/null
    check "clock behind every existing backup: the new backup is kept" cmp -s "$ENV_FILE" "${ENV_BACKUP:-/nonexistent}"
    check_eq "and the cap still holds" 3 "$(find "$CONFIG_HOME" -name 'ntpd-rs.env.bak-2*' | wc -l)"

    # Disk full half way through the copy.
    rm -f "${ENV_FILE}".bak-*
    cp() { head -c 10 "$ENV_FILE" > "${@: -1}"; return 1; }
    check_fails "failed backup is reported" backup_env_file
    unset -f cp
    check_eq "failed backup leaves no truncated file to restore from" "" "$(find "$CONFIG_HOME" -name 'ntpd-rs.env.bak-*')"
)

t_leftovers() (
    # Files of runs that were killed (power loss, OOM) are removed by the next run.
    setup
    DEB_BASE="${T}/log"
    mkdir -p "${DEB_BASE}/ntpd-rs-installer.AbC123" "${DEB_BASE}/ntpd-rs-installer.keepme-please"
    : > "${DEB_BASE}/ntpd-rs-installer.AbC123/ntpd-rs.deb"
    : > "${CONFIG_HOME}/.ntpd-rs.env.AbC123"
    : > "${CONFIG_HOME}/.ntpd-rs-installed-url.AbC123"
    : > "${CONFIG_HOME}/.other.AbC123"
    : > "${CONFIG_HOME}/.ntstop-stage.abc123"
    remove_leftovers 2>/dev/null
    check "download directory of a killed run removed" [ ! -e "${DEB_BASE}/ntpd-rs-installer.AbC123" ]
    check "temp env file of a killed run removed" [ ! -e "${CONFIG_HOME}/.ntpd-rs.env.AbC123" ]
    check "temp install record of a killed run removed" [ ! -e "${CONFIG_HOME}/.ntpd-rs-installed-url.AbC123" ]
    check "other names left alone" [ -e "${CONFIG_HOME}/.other.AbC123" ]
    check "another tool's stage file left alone" [ -e "${CONFIG_HOME}/.ntstop-stage.abc123" ]
    check "directory with another name shape left alone" [ -d "${DEB_BASE}/ntpd-rs-installer.keepme-please" ]
)

t_install_record_refused() (
    # A save that gives up on the lock must replace the record of the save before it: a tool that
    # lost its connection would otherwise read "succeeded" for a file that was never installed.
    setup
    write_env '  "a.example.org:1.1.1.1"'
    cp "$ENV_FILE" "${T}/cand"
    printf '{"api":1,"started":1,"pid":1,"src":"old","rc":0}\n' > "$LAST_INSTALL_FILE"
    exec 8>"$LOCK_FILE"
    flock 8
    ( trap cleanup EXIT
      LOCK_WAIT_SECONDS=0
      begin_install_record "${T}/cand" none 0
      acquire_lock install-env ) 2>/dev/null 8>&-
    check "refused for the lock: recorded" jqq '.rc != 0 and .installed == false and .src != "old"' "$LAST_INSTALL_FILE"
    check "main records before it waits for the lock" \
        eval '[ "$(declare -f main | grep -n "begin_install_record" | head -n1 | cut -d: -f1)" -lt "$(declare -f main | grep -n "acquire_lock" | head -n1 | cut -d: -f1)" ]'
)

t_static_ula_interrupted() (
    # Killed between adding the address and recording it: --rollback must still know about it.
    setup
    ensure_work_dir
    LAN_IFACES=(br0)
    NTPD_RS_IPV6_ULA_PREFIX="fd12:3456:789a"
    IP=fake_ip
    fake_ip() { case "$*" in *"addr replace"*) cp "$STATIC_ULA_FILE" "${T}/at-add" 2>/dev/null; return 0 ;; esac; }
    sync_static_ula 2>/dev/null
    check "address is on record before it is added" grep -qx 'br0 fd12:3456:789a:1::123' "${T}/at-add"
)

t_fix_keeps_everything_else() (
    # --fix compares servers and pools; the rest of the file must be complete too.
    setup
    write_env '  "a.example.org:1.1.1.1"
  "b.example.org:2.2.2.2"'
    printf 'NTPD_RS_INTERCEPT_EXEMPT=(\n  "aa:bb:cc:dd:ee:ff"\n)\n' >> "$ENV_FILE"
    local before
    before="$(cat "$ENV_FILE")"
    awk() { command awk "$@" | grep -v 'aa:bb' ; }     # output cut short without an error
    ( run_fix "disable|a.example.org|1.1.1.1|no response" ) >/dev/null 2>&1
    unset -f awk
    check_eq "an edit that lost lines is not installed" "$before" "$(cat "$ENV_FILE")"
)

# A resolver that answers SERVFAIL or REFUSED (dig exits 0) has said nothing about the name.
t_verify_dns_status() (
    setup
    write_env '  "good.example.org"
  "servfail.example.org"
  "half.example.org"
  "gone.example.org"' '  "srvfail.example.org"
  "nosrv.example.org:2:nosrv"'
    load_env 2>/dev/null
    local before
    before="$(cat "$ENV_FILE")"
    # Output shapes of the real dig, for both "+short" and "+comments +answer" callers.
    dig() {
        local a name="" type="" short=0 status=NOERROR ans=""
        for a in "$@"; do
            case "$a" in
                +short) short=1 ;; +*|@*) ;;
                A|AAAA|SRV|NS) type="$a" ;; *) name="${a%.}" ;;
            esac
        done
        case "$name/$type" in
            good.example.org/A)       ans="192.0.2.1" ;;
            half.example.org/AAAA)    ans="2001:db8::1" ;;
            half.example.org/A|servfail.example.org/*|nosrv.example.org/*) status=SERVFAIL ;;
            _ntske._tcp.srvfail.example.org/*) status=REFUSED ;;
            gone.example.org/*)       status=NXDOMAIN ;;
        esac
        if [ "$short" -eq 1 ]; then [ -z "$ans" ] || echo "$ans"; return 0; fi
        printf ';; ->>HEADER<<- opcode: QUERY, status: %s, id: 1\n' "$status"
        [ -z "$ans" ] || printf '%s.\t300\tIN\t%s\t%s\n' "$name" "$type" "$ans"
    }
    nts_ke_probe_once() { PROBE_REASON="no response on 4460"; [ "$1" = 192.0.2.1 ]; }
    verify_sources >/dev/null 2>"${T}/log.txt"
    check_eq "only the name that is really gone is dead" "disable|gone.example.org||name does not resolve" "${VERIFY_ACTIONS[*]}"
    check_eq "a refused SRV lookup is not a pool problem" 0 "$VERIFY_POOL_PROBLEMS"
    check_eq "four sources reported as skipped" 4 "$(grep -c '  SKIP  ' "${T}/log.txt")"
    apply_source_fixes 2>/dev/null
    check "--fix keeps the servers it could not judge" \
        eval '[ "$(env_file_entries "$ENV_FILE" | grep -c -E "^S(good|servfail|half)")" -eq 3 ]'
    check "--fix still disables the dead one" eval '! grep -q gone.example.org <<<"$(env_file_entries "$ENV_FILE")"'
    check "(the file did change)" [ "$before" != "$(cat "$ENV_FILE")" ]
)

t_srv_parsing() (
    setup
    dig() {
        printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; OPT PSEUDOSECTION:\n'
        printf '_ntske._tcp.p.example.org. 60\tIN\tSRV\t10 5 4460 a.example.org.\n'
        printf '_ntske._tcp.p.example.org. 60\tIN\tSRV\t10 5 4460 b.example.org.\n'
        printf '_ntske._tcp.p.example.org. 60\tIN\tSRV\t20 5 4460 a.example.org.\n'
    }
    check_eq "SRV targets, once each" "a.example.org b.example.org" "$(srv_targets p.example.org 192.0.2.53 | paste -sd' ')"
    dig() {
        printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
        printf 'w.example.org.\t60\tIN\tCNAME\tx.example.net.\nx.example.net.\t60\tIN\tA\t192.0.2.9\n'
    }
    check_eq "CNAMEs on the way are not addresses" "192.0.2.9" "$(NTPD_RS_VERIFY_RESOLVER=192.0.2.53; resolve_host w.example.org | sort -u)"
)

# With the box's clock wrong, good certificates look expired or not yet valid.
t_refresh_pins() (
    setup
    write_env '  "stays.example.org:192.0.2.1"
  "moved.example.org:192.0.2.2"
  "untested.example.org:192.0.2.3"
  "v6.example.org:2001:DB8::6"
  "half.example.org:192.0.2.5"' '  "pool.example.org"'
    load_env 2>/dev/null
    verify_pool() { :; }
    check_resolver() { DNS_OK=1; }
    have_dig() { return 0; }
    resolve_host() {
        case "$1" in
            stays.*)    printf '192.0.2.1\n192.0.2.11\n' ;;
            moved.*)    printf '192.0.2.99\n192.0.2.22\n2001:db8::22\n' ;;
            untested.*) printf '192.0.2.98\n' ;;
            v6.*)       printf '192.0.2.6\n2001:db8::6\n' ;;
            half.*)     printf '2001:db8::5\n'; return 2 ;;   # the A lookup failed
        esac
    }
    # Every pinned IP works, and so do the new ones except .99 and .98.
    nts_ke_probe_once() {
        echo "$1" >>"${T}/probes"
        PROBE_REASON=""
        [[ "$1" == 192.0.2.9[89] ]] || return 0
        PROBE_REASON="no response on 4460"
        return 1
    }

    check "plain check: all fine" eval 'verify_sources >"${T}/out" 2>&1'
    check_eq "plain check: nothing to change" 0 "${#VERIFY_ACTIONS[@]}"
    check "plain check: says how to refresh" grep -q -- '^.*2 pinned IP(s) work but are no longer in DNS.*--refresh' "${T}/out"
    check "plain check: doesn't test the new addresses" eval '! grep -q "^192.0.2.9[89]" "${T}/probes"'

    VERIFY_REFRESH=1
    verify_sources >"${T}/out" 2>&1
    check_eq "refresh: only the moved server, to a listed IP that works" \
        "replace|moved.example.org|192.0.2.2|192.0.2.22" "${VERIFY_ACTIONS[*]}"
    check "refresh: a server whose listed IPs fail keeps its pin" \
        grep -qF 'untested.example.org 192.0.2.3 (works; stays pinned: DNS now lists 192.0.2.98, but no response on 4460)' "${T}/out"
    check_eq "refresh: an address that doesn't answer gets one try" 1 "$(grep -c '^192.0.2.98$' "${T}/probes")"
    apply_source_fixes >/dev/null 2>&1
    check "refresh: written to the env file" grep -qF '"moved.example.org:192.0.2.22"' "$ENV_FILE"
    check_eq "refresh: every other entry unchanged" 4 \
        "$(env_file_entries "$ENV_FILE" | grep -cxE 'S(stays.example.org:192.0.2.1|untested.example.org:192.0.2.3|v6.example.org:2001:DB8::6|half.example.org:192.0.2.5)')"
    load_env 2>/dev/null
    verify_sources >/dev/null 2>&1
    check_eq "refresh again: nothing left to do" 0 "${#VERIFY_ACTIONS[@]}"
)

t_verify_clock() (
    setup
    write_env '  "ok.example.org:192.0.2.1"
  "renewed.example.org:192.0.2.2"
  "other.example.org:192.0.2.3"'
    load_env 2>/dev/null
    dig() { return 9; }
    # What openssl s_client prints (codes 9 and 10 captured from a real handshake).
    mkdir -p "${T}/bin"
    cat > "${T}/bin/openssl" <<'EOF'
#!/bin/bash
case "$*" in
    *192.0.2.1:*) echo "ALPN protocol: ntske/1"; echo "Verify return code: 0 (ok)" ;;
    *192.0.2.2:*) echo "ALPN protocol: ntske/1"; echo "Verify return code: 9 (certificate is not yet valid)" ;;
    *)            echo "ALPN protocol: ntske/1"; echo "Verify return code: 62 (hostname mismatch)" ;;
esac
EOF
    chmod +x "${T}/bin/openssl"
    PATH="${T}/bin:$PATH"
    current_stratum() { echo 16; }
    verify_sources >/dev/null 2>&1
    check_eq "clock not synchronized: date failure is not judged, other failures are" \
        "disable|other.example.org|192.0.2.3|certificate not valid for other.example.org (hostname mismatch)" "${VERIFY_ACTIONS[*]}"
    current_stratum() { echo 2; }
    verify_sources >/dev/null 2>&1
    check_eq "clock synchronized: the certificate is what is wrong" 2 "${#VERIFY_ACTIONS[@]}"
)

# ntpd-rs never sets the clock with fewer sources than minimum-agreeing-sources (default 3).
t_few_sources() (
    setup
    LAN_IFACES=(br0); LAN_V4_ADDRS=(192.168.1.1); LAN_V6_TARGET=()
    write_env '  "a.example.org"
  "b.example.org"'
    load_env 2>"${T}/err"
    check "two sources: minimum lowered to two" grep -qx "minimum-agreeing-sources = 2" <<<"$(render_ntp_config)"
    check "two sources: warning" grep -q 'WARNING: only 2 time source' "${T}/err"
    write_env '  "a.example.org"' '  "p.example.org:2"'
    load_env 2>"${T}/err"
    check "a pool counts as its count: ntp.toml is as before" eval '! grep -q synchronization <<<"$(render_ntp_config)"'
    check "and no warning" eval '! grep -q WARNING "${T}/err"'
    write_env '  "A.example.org:192.0.2.1"
  "a.example.org:192.0.2.2"
  "c.example.org"'
    check_fails "same name in another case is a duplicate" load_env
)

t_lan_wait() (
    setup
    local tries=0
    sleep() { :; }
    sync_static_ula() { :; }
    IP=true
    find_lan_ifaces() { tries=$((tries + 1)); LAN_IFACES=(); [ "$tries" -lt 3 ] || LAN_IFACES=(br0); }
    discover_network 2>/dev/null
    check_eq "waits for a LAN interface that comes up late" "br0" "${LAN_IFACES[*]}"
    find_lan_ifaces() { LAN_IFACES=(); }
    check_fails "gives up in the end" discover_network
)

t_download_bound() (
    setup
    # A server that stalls: curl's own --max-time starts over with every retry.
    mkdir -p "${T}/bin"
    printf '#!/bin/bash\nsleep 20\n' > "${T}/bin/curl"
    chmod +x "${T}/bin/curl"
    PATH="${T}/bin:$PATH"
    DOWNLOAD_MAX_TIME=1
    local t0="$SECONDS"
    check_fails "stalled download fails" download_file https://example.org/x.deb "${T}/x.deb"
    check "within its time limit" [ $((SECONDS - t0)) -lt 10 ]
)

t_verify_leaves_log_alone() (
    # --verify-sources runs without the lock; rotating there could throw away the older log.
    setup
    LOG_MAX_BYTES=10
    printf 'older than ten bytes\n' > "$LOG_FILE"
    protect_output() { :; }
    mode_verify_sources() { :; }
    (main --verify-sources) >/dev/null 2>&1
    check "no rotation without the lock" [ ! -e "${LOG_FILE}.1" ]
)

# Stub curl: notes its config (stdin) in ${T}/sent and answers with the codes in ${T}/codes.
stub_notify_curl() {
    mkdir -p "${T}/bin"
    cat > "${T}/bin/curl" <<EOF
#!/bin/bash
cat >> "${T}/sent"
printf '%s\n' "\$*" >> "${T}/curl-args"
code="\$(head -n 1 "${T}/codes" 2>/dev/null)"
sed -i 1d "${T}/codes" 2>/dev/null
printf '\nhttp_code=%s\n' "\${code:-200}"
EOF
    chmod +x "${T}/bin/curl"
    PATH="${T}/bin:$PATH"
    sleep() { echo "$1" >> "${T}/slept"; }
    NOTIFY_FILES=("${CONFIG_HOME}/ntpd-rs-notify.conf" "${CONFIG_HOME}/blocklists-notify.conf")
}

t_alerts() (
    setup
    stub_notify_curl
    check_fails "no settings: nothing sent" send_alert title text
    check "no settings: curl not started" [ ! -e "${T}/sent" ]
    printf '# mine\nNOTIFY_URL = "https://ntfy.example/secret-topic"\nNOTIFY_COOLDOWN_HOURS=20\n' > "${NOTIFY_FILES[1]}"
    check "settings of huge-blocklists are used" send_alert "A title" $'one "two"\nthree'
    check "url, title and message sent" grep -qF 'url = "https://ntfy.example/secret-topic"' "${T}/sent"
    check "message quoted" grep -qF 'data-raw = "one \"two\"\nthree"' "${T}/sent"
    check_fails "the topic is not in the log" grep -rq secret-topic "$LOG_FILE"
    check_fails "nor on the command line" grep -q secret-topic "${T}/curl-args"
    printf 'NOTIFY_URL=https://hook.example/x\nNOTIFY_KIND=webhook\nNOTIFY_TOKEN=abc.def\n' > "${NOTIFY_FILES[0]}"
    : > "${T}/sent"
    printf '500\n200\n' > "${T}/codes"
    check "own settings come first; a server error is tried again" send_alert "t" "m"
    check_eq "two tries" 2 "$(grep -c '^url = "https://hook.example/x"' "${T}/sent")"
    check "webhook JSON" grep -qF '\"title\":\"Firewalla: t\",\"message\":\"m\"' "${T}/sent"
    check "token" grep -qF 'Authorization: Bearer abc.def' "${T}/sent"
    check_fails "no name set: none sent" grep -qF '"firewalla' "${T}/sent"
    echo 'NOTIFY_NAME="Mom'"'"'s (attic)"' >> "${NOTIFY_FILES[0]}"
    check "with a name" send_alert t m
    check "it is in the title" grep -qF "Firewalla (Mom's (attic)): t" "${T}/sent"
    check "and in the JSON" grep -qF '\"firewalla\":\"Mom' "${T}/sent"
    echo 'NOTIFY_NAME=a"b' >> "${NOTIFY_FILES[0]}"
    : > "${T}/sent"
    check "a bad name doesn't stop the alert" send_alert t m
    check "it is left out" grep -qF 'Firewalla: t' "${T}/sent"
    check "and the log says so" grep -qF 'NOTIFY_NAME can have' "$LOG_FILE"
    : > "${T}/sent"
    echo 403 > "${T}/codes"
    check_fails "a refusal is an error" send_alert t m
    check_eq "and not tried again" 1 "$(grep -c '^url' "${T}/sent")"
    check "the log says why" grep -q 'could not send an alert to https://hook.example: HTTP 403' "$LOG_FILE"
    # shellcheck disable=SC2016  # the point is that it is not expanded
    printf 'NOTIFY_URL=$(touch %s/evil)\n' "$T" > "${NOTIFY_FILES[0]}"
    check_fails "a bad URL is refused" send_alert t m
    check "and never executed" [ ! -e "${T}/evil" ]
)

t_scheduled_check() (
    setup
    stub_notify_curl
    write_env '  "a.example.org:192.0.2.1"
  "b.example.org:192.0.2.2"
  "c.example.org:192.0.2.3"'
    echo 'NOTIFY_URL=https://ntfy.example/t' > "${NOTIFY_FILES[0]}"
    check_resolver() { DNS_OK=1; }
    have_dig() { return 0; }
    resolve_host() { :; }
    nts_ke_probe_once() {
        PROBE_REASON="no response on 4460"
        ! grep -qxF "$1" "${T}/down" 2>/dev/null
    }
    (mode_notify_check) >/dev/null 2>&1
    check_eq "all fine: exit 0" 0 "$?"
    check "all fine: no alert" [ ! -e "${T}/sent" ]
    # Down at first, back at the second look.
    echo 192.0.2.2 > "${T}/down"
    (sleep() { rm "${T}/down"; }; mode_notify_check) >/dev/null 2>&1
    check_eq "a server that comes back: exit 0" 0 "$?"
    check "a server that comes back: no alert" [ ! -e "${T}/sent" ]
    echo 192.0.2.2 > "${T}/down"
    (mode_notify_check) >/dev/null 2>&1
    check_eq "a dead server: exit code" "$EXIT_SOURCES_NEED_FIX" "$?"
    check_eq "tested again after the wait" "$NOTIFY_RECHECK_SECONDS" "$(cat "${T}/slept")"
    check "alert names it" grep -qF 'data-raw = "DEAD b.example.org 192.0.2.2 (no response on 4460; name does not resolve)\n2 of 3 still work.' "${T}/sent"
    check_eq "one alert" 1 "$(grep -c '^url' "${T}/sent")"
    check "env file untouched" grep -q '"b.example.org:192.0.2.2"' "$ENV_FILE"
    # The check itself fails.
    : > "${T}/sent"
    echo 'NTPD_RS_NTS_SERVERS=("bad entry")' > "$ENV_FILE"
    (trap cleanup EXIT; mode_notify_check) >/dev/null 2>&1
    check "a check that can't run is reported" grep -q 'could not check the time servers' "${T}/sent"
    check "with the reason" grep -q "Malformed NTPD_RS_NTS_SERVERS entry" "${T}/sent"
)

t_schedule() (
    setup
    stub_notify_curl
    USER_CRONTAB="${CONFIG_HOME}/user_crontab"
    SCRIPT_PATH="${POST_MAIN_DIR}/install_and_enforce_ntpd-rs.sh"
    local s
    for s in "23 5 3 * *" "*/5 0-6/2 1,15 1-12 0-7" "0 0 * * 7"; do check "accepts $s" cron_schedule_ok "$s"; done
    for s in "" "* * * *" "60 0 * * *" "5 24 * * *" "1 1 0 * *" "1 1 1 13 *" "1 1 1 1 8" "1/5 * * * *" "a b c d e" \
             "1,,2 * * * *" "5-2 * * * *" "*/0 * * * *" $'1 1 1 1 1\n* * * * *' "1 1 1 1 1 rm"; do
        check_fails "refuses '$s'" cron_schedule_ok "$s"
    done
    cat > "${T}/bin/crontab" <<EOF
#!/bin/bash
[ "\$1 \$2" = "-u pi" ] || exit 9
[ ! -e "${T}/cron-broken" ] || { echo "cannot read" >&2; exit 1; }
if [ "\$3" = -l ]; then
    [ -e "${T}/live" ] || { echo "no crontab for pi" >&2; exit 1; }
    cat "${T}/live"
else
    cp "\$3" "${T}/live"
fi
EOF
    chmod +x "${T}/bin/crontab"
    printf '0 1 * * * firewalla-job\n' > "${T}/live"
    printf '5 5 * * * /home/pi/other.sh' > "$USER_CRONTAB"   # no line break at the end
    mode_install_cron "$CRON_SCHEDULE_DEFAULT" >/dev/null 2>&1
    local want="23 5 3 * * sudo ${SCRIPT_PATH} --verify-sources --notify >/dev/null 2>&1 ${CRON_TAG}"
    check_eq "user_crontab: added, the rest kept" $'5 5 * * * /home/pi/other.sh\n'"$want" "$(cat "$USER_CRONTAB")"
    check_eq "live crontab: added, the rest kept" $'0 1 * * * firewalla-job\n'"$want" "$(cat "${T}/live")"
    mode_install_cron "1 2 3 * *" >/dev/null 2>&1
    check_eq "installed again: replaced" 1 "$(grep -c "$CRON_TAG" "$USER_CRONTAB")"
    check "with the new time" grep -q '^1 2 3 \* \* sudo' "${T}/live"
    check_fails "a bad schedule" mode_install_cron "61 * * * *"
    check "changes nothing" grep -q '^1 2 3 \* \* sudo' "$USER_CRONTAB"
    # A crontab that can't be read must not be taken for an empty one.
    touch "${T}/cron-broken"
    remove_cron >/dev/null 2>&1
    rm "${T}/cron-broken"
    check "unreadable crontab is left alone" grep -q firewalla-job "${T}/live"
    check_fails "but user_crontab is changed" grep -q "$CRON_TAG" "$USER_CRONTAB"
    remove_cron >/dev/null 2>&1
    check_eq "removed" "0 1 * * * firewalla-job" "$(cat "${T}/live")"
    check_eq "others kept" "5 5 * * * /home/pi/other.sh" "$(cat "$USER_CRONTAB")"
    rm "$USER_CRONTAB"
    remove_cron >/dev/null 2>&1
    check "nothing to remove: no new file" [ ! -e "$USER_CRONTAB" ]
)

t_self_update() (
    setup
    stub_notify_curl    # only has to exist: github_api and download_file are replaced below
    SCRIPT_PATH="${POST_MAIN_DIR}/install_and_enforce_ntpd-rs.sh"
    printf '#!/bin/bash\nSCRIPT_VERSION="%s"\n' "$SCRIPT_VERSION" > "$SCRIPT_PATH"
    chmod 750 "$SCRIPT_PATH"
    local before
    RELEASE="${T}/release"   # not a name that mode_self_update has as a local
    before="$(cat "$SCRIPT_PATH")"
    printf '#!/bin/bash\nSCRIPT_VERSION="99.0.1"\n' > "$RELEASE"
    check_eq "blob_id is git's checksum" "$(git hash-object "$RELEASE" 2>/dev/null || blob_id "$RELEASE")" "$(blob_id "$RELEASE")"
    github_api() {
        case "$1" in
            releases/latest) printf '{\n  "url": "x",\n  "tag_name": "%s",\n  "name": "n"\n}\n' "$TAG" ;;
            contents/*ref=v99.0.1) printf '{"name":"s","sha":"%s","size":1}' "$SHA" ;;
            *) return 1 ;;
        esac
    }
    download_file() { cp "$RELEASE" "$2"; }
    TAG="v${SCRIPT_VERSION}" SHA=""
    check "newest already: fine" eval '(mode_self_update) >/dev/null 2>&1'
    TAG=v1.0.0
    (mode_self_update) >/dev/null 2>&1
    check_eq "never goes back to an older one" "$before" "$(cat "$SCRIPT_PATH")"
    TAG=v99.0.1 SHA=0123456789012345678901234567890123456789
    refused() { grep -qF "$1" <<<"$( (mode_self_update) 2>&1)"; }
    check "wrong checksum" refused "does not match GitHub's checksum"
    check_eq "wrong checksum: unchanged" "$before" "$(cat "$SCRIPT_PATH")"
    SHA=""
    check "no checksum" refused "does not match GitHub's checksum"
    printf 'SCRIPT_VERSION="99.0.1"\nif\n' > "$RELEASE"
    SHA="$(blob_id "$RELEASE")"
    check "not valid bash" refused "does not contain a valid script"
    printf 'SCRIPT_VERSION="98.0.0"\n' > "$RELEASE"
    SHA="$(blob_id "$RELEASE")"
    check "another version than the release" refused "does not contain a valid script"
    check_eq "still unchanged" "$before" "$(cat "$SCRIPT_PATH")"
    printf '#!/bin/bash\nSCRIPT_VERSION="99.0.1"\n' > "$RELEASE"
    SHA="$(blob_id "$RELEASE")"
    (trap cleanup EXIT; mode_self_update) >/dev/null 2>&1
    check_eq "updated" "$(cat "$RELEASE")" "$(cat "$SCRIPT_PATH")"
    check_eq "mode kept" 750 "$(stat -c %a "$SCRIPT_PATH")"
    check_eq "old version kept" "$before" "$(cat "${SCRIPT_PATH}.previous")"
    check_eq "nothing else is left, and nothing else Firewalla would run" "install_and_enforce_ntpd-rs.sh install_and_enforce_ntpd-rs.sh.previous" \
        "$(cd "$POST_MAIN_DIR" && find . -type f -printf '%f\n' | sort | xargs)"
    mkdir "${POST_MAIN_DIR}/.git"
    check "not in a git checkout" refused "part of a git checkout"
    # 1.10 is newer than 1.9.
    check "newer_version" newer_version 1.10.0 1.9.9
    check_fails "newer_version: same" newer_version 1.9.0 1.9.0
)

t_new_arguments() (
    setup
    protect_output() { :; }
    mode_notify_check() { echo notify; }
    mode_install_cron() { echo "cron=$1"; }
    check_eq "--verify-sources --notify" notify "$( (main --verify-sources --notify) 2>/dev/null)"
    check_eq "--install-cron" "cron=${CRON_SCHEDULE_DEFAULT}" "$( (main --install-cron) 2>/dev/null)"
    check_eq "--install-cron with a schedule" "cron=1 2 * * 0" "$( (main --install-cron "1 2 * * 0") 2>/dev/null)"
    check_fails "--notify alone" main --notify
    check_fails "--notify with --fix" main --verify-sources --fix --notify
    check_fails "--self-update with another mode" main --self-update --rollback
)

# ─────────────────── MAIN ──────────────────────
if [ "${EUID}" -ne 0 ]; then
    echo "Run as root (sudo $0)." >&2
    exit 2
fi

# Tests run in subshells, so count their results from what they print.
for t in t_ip_validation t_hosts_block t_write_if_changed t_load_env_inputs t_source_fixes \
         t_restart_counter t_installed_marker t_verify_package t_purge_guard t_run_apt t_install_package \
         t_hooks_and_lock t_restart_tracking t_sandbox t_static_ula t_ula_auto t_ula_canonical t_ula_rollback_spelling t_ula_modes t_fail_open t_verify_dns t_intercept_exempt t_rollback t_machine_interface t_install_env t_env_backup_rotation t_machine_args t_lock_wait t_protect_output t_standalone \
         t_env_changed_while_loading t_env_backup_integrity t_leftovers t_install_record_refused \
         t_static_ula_interrupted t_fix_keeps_everything_else t_refresh_pins t_verify_dns_status t_srv_parsing t_verify_clock \
         t_few_sources t_lan_wait t_download_bound t_verify_leaves_log_alone \
         t_alerts t_scheduled_check t_schedule t_self_update t_new_arguments t_iptables; do
    echo "${t#t_}"
    out="$("$t" 2>&1)"
    [ -z "$out" ] || printf '%s\n' "$out"
    PASS=$((PASS + $(grep -c '^  ok ' <<<"$out")))
    FAIL=$((FAIL + $(grep -c '^  FAIL ' <<<"$out")))
    SKIP=$((SKIP + $(grep -c '^  skip ' <<<"$out")))
done

echo
echo "${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
[ "$FAIL" -eq 0 ]
