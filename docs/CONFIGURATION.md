# ntpd-rs NTS for Firewalla: configuration and reference

Everything beyond the quick start. [Back to the README](../README.md).

## Full disclaimer

> **I AM NOT AFFILIATED WITH FIREWALLA.** This is a **community contribution** and is **NOT supported** by Firewalla.
> 
> **USE AT YOUR OWN RISK.** Modifying your router always carries risks. I am not responsible if your device malfunctions. Know how to **reflash** your Firewalla and have a recovery drive ready **before** proceeding.
> 
> **NEVER RUN `APT UPGRADE`.** This script only installs `ntpd-rs` from its official pre-built `.deb` (checksum-verified); it does **not** upgrade system packages. Firewalla uses a custom Ubuntu OS; upgrading generic Ubuntu packages will probably **destabilize or brick** your box. The script uses Firewalla's safe `apt-get.sh` wrapper where possible and installs ntpd-rs in a contained manner.
> 
> **TESTED ON FIREWALLA GOLD PLUS** running **Ubuntu 22.04** (fresh image from Firewalla). It should work on other modern models, but is **not guaranteed** on older OS versions (18.04, 20.04).
> 
> **ntpd-rs 1.x ONLY.** Upstream ntpd-rs has been renamed **Statime**, and its 2.x releases use a completely different configuration format. This script installs **ntpd-rs 1.9.0** by default and refuses any 2.x package.
> 
> **PLEASE READ THIS ENTIRE PAGE** to understand what you're getting into **and how to revert** if needed.
> 
> **NTP INTERCEPT STILL APPLIES.** Clients on your LAN behind NTP intercept must still use **plain NTP** (not NTS) because only plain NTP is redirected to the Firewalla. If you have devices with NTS-capable clients (like Chrony with NTS enabled) behind NTP intercept on your LAN, they will fail to sync unless you either:
> 
> *   Reconfigure them to use plain NTP, **or**
> *   [Exempt them from the intercept](#letting-nts-clients-use-nts-ntpd_rs_intercept_exempt) (by MAC or IP address), so their NTS requests reach the internet directly while everything else stays intercepted, **or**
> *   Turn off interception entirely (see [Rollback](#rollback-emergency-revert)).
> 
> **Important:** Because this script applies its own firewall rules (`iptables`/`ip6tables`) every time it runs, the **"NTP Intercept" slider in the Firewalla App does not control it**. Even if you turn the slider **OFF**, the script re-applies interception at boot and whenever Firewalla restarts its services, by design.

* * *

## Why Replace the Default NTP?

Default NTP sends time data in **unencrypted, unauthenticated plain text**. Anyone on the path -- hacker, ISP, government -- can inspect or spoof your time responses (Man-in-the-Middle).

This project replaces the default time service with **ntpd-rs**, configured to use **NTS (Network Time Security)**.

### The Benefits

*   **Encryption & Authentication** -- ntpd-rs uses **TLS** (NTS key exchange) to verify the time server's identity and ensure the time has not been altered.
*   **The "Force Field" (Intercept)** -- Many IoT devices have hardcoded, insecure NTP servers. This script transparently intercepts **all** NTP traffic on your LAN (IPv4 and IPv6) and redirects it to your secure ntpd-rs instance -- devices never know.
*   **Robustness** -- The script runs from Firewalla's `post_main.d` hook directory, which Firewalla executes at boot and every time its services restart or reload. Each run re-applies the intercept rules, checks daemon health, and restarts the daemon if needed. Between runs, systemd restarts ntpd-rs automatically if it crashes.

* * *

## Installation

Place the script in Firewalla's `post_main.d` hook directory. This is the native way Firewalla runs custom scripts after boot.

    sudo mkdir -p /home/pi/.firewalla/config/post_main.d
    cd /home/pi/.firewalla/config/post_main.d
    # To a temp name first: a download cut short must not replace the script that runs at boot.
    sudo wget -O nts.new https://raw.githubusercontent.com/upmcplanetracker/ntpd-rs-nts-for-firewalla/main/install_and_enforce_ntpd-rs.sh \
      && sudo chmod +x nts.new && sudo mv nts.new install_and_enforce_ntpd-rs.sh

    # Only if there is none yet: this keeps your own server list when you update.
    [ -e ../ntpd-rs.env ] || { sudo wget -O ../ntpd-rs.env.new https://raw.githubusercontent.com/upmcplanetracker/ntpd-rs-nts-for-firewalla/main/ntpd-rs.env \
      && sudo chmod 644 ../ntpd-rs.env.new && sudo mv ../ntpd-rs.env.new ../ntpd-rs.env; }

    sudo ./install_and_enforce_ntpd-rs.sh

No package URL is needed: the script downloads the ntpd-rs release named by `NTPD_RS_VERSION` in `/home/pi/.firewalla/config/ntpd-rs.env` (1.9.0 by default) for your box's architecture (`amd64` on the Gold series, `arm64` on Purple / Gold SE), and checks it against the release's published `SHA256SUMS`. To install your own build instead, set `NTPD_RS_DEB_URL` (and `NTPD_RS_DEB_SHA256`) in the env file, or pass an `https://` URL on the command line for a one-off run.

The **`/home/pi/.firewalla/config/ntpd-rs.env`** file holds the editable NTS server list, observation socket path, and package settings -- see [Configuration](#configuration-ntpd-rsenv) below. The script will refuse to run if this file is missing, not owned by root, or group/world-writable, so grab it **before** running the installer.

> **Why not `/etc`?** Firewalla locks its base OS: changes outside `/home/pi` (including everything under `/etc`) are reverted at every reboot, and only packages installed through Firewalla's `apt-get.sh` persist. That's why the env file lives in `~/.firewalla/config`, and why the script regenerates `ntp.toml`, the `/etc/hosts` block, the apt pin and the service masks on every run.

The script will:

*   **Auto discover** your LAN interfaces: bridges with an IPv4 address (falling back to physical `eth*`/`en*`/`wl*` interfaces if there are none), excluding the WAN (the interface holding the default route), names containing `wan`, `ppp`, `tun`, `wg`, `vpn`, and container bridges (`docker*`, `br-*`, `virbr*`, `lxc*`, `cni*`, `podman*`).
*   **Auto detect** each LAN interface's IPv4 addresses and its IPv6 ULA (or, if none, global) address, and configure them as listen addresses in `/etc/ntpd-rs/ntp.toml`. The generated config is checked with `ntp-ctl validate` before it is installed.
*   **Install** `ntpd-rs` 1.x from the official pre-built `.deb`, checksum-verified (and checked to be complete). Downloads are https-only and capped at 5 minutes. If a later download fails (for example, the WAN isn't up yet at boot), the already-installed version is kept and enforcement continues.
*   **Use Firewalla's `apt-get.sh` for every package change** -- never plain `apt-get` or `dpkg`. On boxes whose root filesystem is a RAM overlay, the wrapper also applies the change to the underlying disk, so it survives a reboot; it also repairs an install that was cut off (power loss) by running `dpkg --configure -a` first. The script passes `FIREWALLA_HOME` to the wrapper itself, because `sudo` clears it and the wrapper needs it to detect the overlay. If the wrapper is missing, the script refuses to touch packages rather than fall back to plain `apt-get`.
*   **Mask & Lock** competing NTP services (`chrony`, `ntp`, `ntpdate`, `ntpsec`, `systemd-timesyncd`) via an apt preferences pin, once ntpd-rs is installed.
*   **Pin** the NTS server IPs in a marked block in `/etc/hosts` (read from `/home/pi/.firewalla/config/ntpd-rs.env`) so ntpd-rs can resolve hostnames without depending on local DNS early in boot.
*   **Apply** `iptables` and `ip6tables` redirect rules in a dedicated `NTPD_RS_INTERCEPT` nat chain, rebuilt on every run, so NTP traffic on all LAN interfaces reaches the local ntpd-rs.
*   **Add** a systemd override so ntpd-rs restarts automatically if it crashes (the upstream unit ships with `Restart=no`), and a [sandbox](#sandbox) that limits what it can do.
*   **Use** six working (as of December 2026) NTS servers, defined in `/home/pi/.firewalla/config/ntpd-rs.env`.

Every step is idempotent: re-running only rewrites files whose content changed, and only restarts ntpd-rs when its configuration changed or it isn't running. An interrupted run is safe too -- see [Interrupted Runs](#interrupted-runs--safe-writes).

When you run the script by hand, it also checks every NTS server in the env file (see [Checking Your NTS Servers](#checking-your-nts-servers---verify-sources)) and prints warnings for any that are stale or dead, without changing anything. It then waits (up to 2 minutes) for ntpd-rs to synchronize before printing `ntp-ctl status`, so you see real sources instead of an all-zero, stratum-16 snapshot. Boot-time runs from `post_main.d` don't wait.

* * *

## Configuration (`ntpd-rs.env`)

All editable settings live in **`/home/pi/.firewalla/config/ntpd-rs.env`**, not in the script itself. You never need to open `install_and_enforce_ntpd-rs.sh` to change servers.

The file is read in a separate shell and only the `NTPD_RS_*` settings below are taken from it, so nothing else in it can change how the script runs. It must only assign variables: a file that fails to load (a syntax error, a failing command, an `exit`) stops the run with the error in the log. Pinned IPv4 addresses must be written without leading zeros (`1.2.3.10`, not `1.2.3.010`): Linux ignores such a line in `/etc/hosts`, which would silently turn the pin into a DNS lookup.

    NTPD_RS_NTS_SERVERS=(
      "time.cloudflare.com:162.159.200.1"
      "ntppool1.time.nl:94.198.159.15"
      "ohio.time.system76.com:3.134.129.152"
      "time.cincura.net:85.163.168.227"
      "nts.teambelgium.net:62.235.216.66"
      "brazil.time.system76.com:18.228.202.30"
    )

    NTPD_RS_NTS_POOLS=(
    )

    NTPD_RS_OBSERVATION_PATH="/run/ntpd-rs/observe"

    NTPD_RS_VERSION="1.9.0"
    NTPD_RS_DEB_URL=""
    NTPD_RS_DEB_SHA256=""

*   Each server entry is `hostname:ip`. The hostname becomes the NTS source address in `ntp.toml`; the IP is pinned in `/etc/hosts` (see [Hosts File Fix](#hosts-file-fix)) so the handshake doesn't depend on local DNS being ready this early in boot.
*   A server entry can also be just `hostname`, with no IP. It is then **not** pinned and is resolved through normal DNS -- use this for names that hand out a different nearby server on each lookup (geo-DNS), such as `0.ke.sectime.org`, where pinning one address would defeat the point.
*   `NTPD_RS_NTS_POOLS` lists NTS pools -- see [NTS Pools](#nts-pools-experimental) below. It's optional and empty by default.
*   Add, remove, or edit entries as needed -- at least one server **or** pool is required, or the script exits with an error. Malformed entries are rejected, including pinned IPs that aren't valid IPv4/IPv6 addresses (e.g. `999.1.1.1`) and a hostname or pool listed twice.
*   `NTPD_RS_OBSERVATION_PATH` sets the `ntp-ctl` observation socket path (defaults to `/run/ntpd-rs/observe`; only change it if you have a specific reason to).
*   `NTPD_RS_VERIFY_RESOLVER` is the DNS server `--verify-sources` asks for each hostname's current address (default `1.1.1.1`).
*   `NTPD_RS_VERSION` picks the official ntpd-rs release (1.x only). `NTPD_RS_DEB_URL` overrides it with your own `https://` `.deb`; `NTPD_RS_DEB_SHA256` pins the exact package hash (needed to verify a custom URL). The file lists the v1.9.0 hashes for reference.
*   Keep this file owned by `root:root` and not group/world-writable (`chmod 644` or `600`), since it's sourced directly into a root-running script. The script refuses to run otherwise. If the path is a symlink, these checks apply to the file it points to.
*   Save it with Unix (LF) line endings. A file edited on Windows (CRLF) is refused with the `sed` command that fixes it.

After changing the server or pool lists or the observation path, apply it with:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --update-config

This regenerates the `/etc/hosts` pin block, `/etc/ntpd-rs/ntp.toml` and the intercept rules from the file, and restarts `ntpd-rs` only if something changed -- it does **not** touch the installed package, so it's safe to run as often as you like.

Package settings (`NTPD_RS_VERSION`, `NTPD_RS_DEB_URL`, `NTPD_RS_DEB_SHA256`) are applied by a normal run instead:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh

### Letting NTS clients use NTS (`NTPD_RS_INTERCEPT_EXEMPT`)

Many current systems (for example Ubuntu 25.10 and later with chrony or ntpd-rs using NTS) talk NTS to public servers by default. Behind the intercept their NTS packets are redirected to the Firewalla, which can't validate another server's cookies, so it refuses them (`NTS NAK` in `ntp-ctl status`) and those sources stay unusable while the device is on your LAN. The device still keeps time from any plain source it has, so this is mostly cosmetic, but you can fix it per device:

    NTPD_RS_INTERCEPT_EXEMPT=(
      "aa:bb:cc:dd:ee:ff"
      "192.168.1.50"
    )

| Entry | Use for |
|-------|---------|
| `aa:bb:cc:dd:ee:ff` | A MAC address. Best choice, especially for IPv6, because phones and laptops rotate their IPv6 privacy addresses. Applied to both IPv4 and IPv6. |
| `192.168.1.50` or `192.168.1.48/28` | An IPv4 address or range. |
| `fd12:3456:789a::5` or `2001:db8:1::/64` | An IPv6 address or range. |

Then run `--update-config`. Exempted devices' NTP traffic skips the redirect and goes to whichever server they chose (their NTS key exchange on TCP 4460 is never intercepted). Everything else stays intercepted. Notes:

*   Find a device's MAC with `ip neigh` on the Firewalla, or the Firewalla app. To see who is sending NTS traffic: `sudo tcpdump -ni br0 'udp dst port 123'` (packets of 200+ bytes are NTS; plain NTP is 48).
*   MAC entries need the iptables `mac` match. If the Firewalla's kernel lacks it, the script logs a warning and ignores MAC entries (use IP addresses instead).
*   A MAC entry only works for devices on the same network segment as the Firewalla. A device behind another router (or a mesh system in router mode) reaches the Firewalla with that router's MAC: exempt it by IP address, or put the mesh in access-point/bridge mode.
*   Keep the Firewalla app's own **NTP Intercept** slider off. Firewalla's built-in intercept runs before this script's rules, so with it on, exempted devices are still redirected.
*   An entry ending in `/0` exempts everyone of that address family; the script accepts it but logs a warning that the intercept is effectively off.
*   An exempted device is no longer forced onto your Firewalla's time: it will use whatever its own configuration says, including servers you may have wanted blocked.
*   The rules are saved with the rest of the intercept, so they follow ntpd-rs stopping and starting like the redirect itself.

### NTS Pools (experimental)

An NTS pool is a single entry that gives ntpd-rs several NTS servers, the way `pool.ntp.org` does for plain NTP. [sectime.org](https://sectime.org/) (run by the Trifecta Tech Foundation, the ntpd-rs developers) is an experimental NTS pool; read its [terms](https://sectime.org/terms) before using it. Each entry is `address[:count[:srv|nosrv]]`:

    NTPD_RS_NTS_POOLS=(
      "srv.sectime.org.:4"
    )

| Field | Meaning |
|-------|---------|
| `address` | The pool name. A trailing `.` is allowed and recommended for SRV pools: it's fully qualified, so the resolver never appends a local search domain. |
| `count` | How many servers to use from the pool, 1-16 (default `4`). Each counts as its own time source. |
| `srv` (default) | Find servers through DNS SRV records at `_ntske._tcp.<address>`. The pool name itself needs no A/AAAA record -- `srv.sectime.org` not resolving is expected. |
| `nosrv` | Connect to `<address>` itself as a pool key-exchange server instead. |

That entry becomes:

    [[source]]
    mode = "nts-pool"
    enable-srv-resolution = true
    address = "srv.sectime.org."
    count = 4

Things to know:

*   Needs ntpd-rs **1.8.0 or newer** (the default 1.9.0 is fine). On an older version `ntp-ctl validate` rejects the generated config and the script leaves the running config alone.
*   **DNSSEC is required.** ntpd-rs only accepts the SRV answer if it validates with DNSSEC, and it asks the resolver in the Firewalla's own `/etc/resolv.conf`. If that resolver strips DNSSEC signatures, the pool silently finds no servers. `--verify-sources` checks exactly this (see below).
*   Pool members are discovered at run time, so they are **never** pinned in `/etc/hosts`; pools depend on the Firewalla's DNS working. Keep a few pinned `NTPD_RS_NTS_SERVERS` alongside a pool so time sync doesn't hinge on DNS.
*   `--verify-sources --fix` never edits pool entries; fix them by hand.

> **Upgrading from an older version of this script?** Older env files don't have the package variables. That's fine: the script falls back to the URL saved in `ntpd-rs-url.conf` by earlier versions. If your env file is still at `/etc/ntpd-rs.env`, the script uses it with a warning -- move it to `~/.firewalla/config/ntpd-rs.env`, since `/etc` is wiped at reboot. Add `NTPD_RS_VERSION="1.9.0"` to your env file to switch to the new mechanism. Old intercept rules added directly to `PREROUTING` are cleaned up automatically on the first run.

* * *

## Checking Your NTS Servers (`--verify-sources`)

Public NTS servers move and disappear. To check the servers and pools in your env file:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --verify-sources

For each `hostname:ip` server entry the script:

1.  looks up the hostname's current addresses by asking `NTPD_RS_VERIFY_RESOLVER` directly (the Firewalla's own DNS would just return the `/etc/hosts` pins), and
2.  tests a real NTS key exchange on the pinned IP, port 4460: the TLS certificate must be valid **for that hostname**, and the server must agree to NTS-KE (`ntske/1`). An open port, a plain TLS server, or the wrong host doesn't pass. A ping wouldn't tell you any of this, since many NTS servers block ICMP.

Each server is reported as:

| Result | Meaning |
|--------|---------|
| `OK` | The pinned IP passes. If DNS no longer lists it, the current addresses are shown as a note. Nothing needs changing yet; see [`--refresh`](#refreshing-ips-that-still-work). |
| `STALE` | The pinned IP fails, but one of the hostname's current addresses passes. The fix replaces the IP. |
| `DEAD` | Neither the pinned IP nor any current address passes (or the name no longer resolves). The fix comments the line out. |

Unpinned `hostname` entries are tested on the addresses DNS currently returns: `OK` if any of them passes, otherwise `DEAD`.

Network hiccups are not mistaken for dead servers: a key exchange that gets no answer at all is tried a second time, and if `NTPD_RS_VERIFY_RESOLVER` doesn't answer (or a single lookup times out or comes back as `SERVFAIL` or `REFUSED`), names aren't judged -- unpinned servers and pools are reported as `SKIP` instead of `DEAD`, and a pinned server is never reported as "name does not resolve" on the strength of a lookup that got no usable reply. A certificate that is expired or not valid yet only counts against a server while ntpd-rs reports a synchronized clock; otherwise the Firewalla's own clock may be what is wrong, and the server is a `SKIP`. `--fix` never changes a skipped entry.

For each pool the script:

1.  looks up the `_ntske._tcp.<pool>` SRV records via `NTPD_RS_VERIFY_RESOLVER`,
2.  asks the Firewalla's **own** resolver (the first `nameserver` in `/etc/resolv.conf`, which is what ntpd-rs uses) for the same records with DNSSEC, and checks that they come back signed (with an `RRSIG`), and
3.  tests an NTS key exchange on up to 4 of the SRV targets, using each target's own name for the certificate check.

A pool is `OK` only if at least one target passes **and** the local answer is signed; otherwise it is reported as `FAIL` with the reason. `nosrv` pools are tested like an unpinned server. Pools are never changed by `--fix`.

Example:

    Checking 6 NTS servers and 1 NTS pool (DNS via 1.1.1.1, NTS-KE on port 4460)...
      OK     time.cloudflare.com 162.159.200.1
      STALE  ohio.time.system76.com 3.134.129.152 -> 3.134.200.200 (pinned IP: no response on 4460)
      DEAD   time.example.net 203.0.113.7 (TLS answers on 4460 but it is not NTS-KE)
      OK     pool srv.sectime.org (SRV _ntske._tcp.srv.sectime.org): 12 SRV targets, 4 of 4 tested answer NTS-KE, DNSSEC-signed via 127.0.0.1
    2 of 7 sources need attention; 6 usable.
    Nothing changed. Run with --verify-sources --fix to apply the server fixes.

On its own, `--verify-sources` changes nothing and exits with code `3` if anything needs attention (`0` if all are OK), so you can also use it from a script.

To apply the fixes:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --verify-sources --fix

This saves a backup next to the file (`ntpd-rs.env.bak-YYYYMMDD-HHMMSS`; only the newest 7 are kept, see `ENV_BACKUP_KEEP` at the top of the script), replaces stale IPs, and comments out dead servers with a dated reason (for example `# "time.example.net:203.0.113.7"  # disabled 2026-12-05 by --verify-sources: TLS answers on 4460 but it is not NTS-KE`). To bring a server back, remove the `# ` in front of its line. The new list is then applied like `--update-config`.

#### Refreshing IPs that still work

`--fix` leaves a pinned IP alone as long as it works. When DNS no longer lists it, the operator has probably moved the server, and the old address may stop one day. To pin the current address now:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --verify-sources --refresh

This does everything `--fix` does and also replaces such IPs, which show up as `MOVED`. The new IP is one that DNS lists, of the same kind (IPv4 or IPv6), and that passes the NTS check. If none does, the old one stays and the line says why, for example `no response on 4460`. The plain check doesn't test the new addresses, so it goes on listing such a server; you can leave it as it is until it fails. Some operators rotate which addresses DNS returns, so the same server can come up again another day. That does no harm, but each change restarts ntpd-rs.

Only entries inside `NTPD_RS_NTS_SERVERS=( ... )` are edited; pools, comments and everything else in the file stay exactly as they were. If a dead server shares its line with other entries (for example a one-line `NTPD_RS_NTS_SERVERS=("a:1.2.3.4" "b:5.6.7.8")`), only that entry is cut out and recorded in a comment at the end of the line, so the other servers keep working. Before the file is replaced, the edited copy is loaded the same way the script loads it and must list exactly the expected servers and pools; if it doesn't (an unusual layout, such as entries built from variables), the file is not touched and the script tells you to make the change by hand. The new file replaces the old one in a single step, so an interrupted `--fix` can't leave a half-written env file.

`--fix` exits with code `3` if any fix couldn't be applied (an entry it couldn't find) or a pool still fails, and `0` once everything it found has been fixed.

If **every** server and pool fails, `--fix` refuses to change anything: that almost always means the Firewalla's internet or DNS is down, not that all the servers died at once.

The check never runs at boot and never rewrites the file on its own; manual install runs only print warnings, and the [scheduled check](#a-monthly-check-with-an-alert) only sends an alert. The check itself doesn't block other runs of the script (it only reads); `--fix` waits for any other run to finish before it changes anything.

### A monthly check with an alert

ntpd-rs keeps going as long as three servers agree, so you don't notice when one after another disappears. This checks them on the 3rd of every month at 05:23 and tells you:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --install-cron

Alerts go to an [ntfy](https://ntfy.sh/) topic or a webhook. If you already use alerts in [firewalla-huge-blocklists](https://github.com/upmcplanetracker/firewalla-huge-blocklists), its `blocklists-notify.conf` is used and there is nothing to set up. Otherwise create `/home/pi/.firewalla/config/ntpd-rs-notify.conf` (`chmod 600`, an ntfy topic works like a password):

    NOTIFY_URL=https://ntfy.sh/your-topic

`NOTIFY_KIND=webhook` sends JSON instead, and `NOTIFY_TOKEN` is sent as `Authorization: Bearer ...`. With several Firewallas, `NOTIFY_NAME=Office` puts a name in the title (up to 32 letters, digits, spaces and `. _ ' ( ) -`): `Firewalla (Office): ...`. Try it with `--test-notify`.

*   A server that fails is tested again 30 minutes later. Only what fails both times is reported (`STALE`, `DEAD` or a pool that `FAIL`s), as well as a check that could not run at all.
*   It changes nothing. Fix it yourself with `--verify-sources --fix`.
*   Another time: `--install-cron "23 5 * * 1"` (every Monday; minute, hour, day, month, weekday, in numbers). `--remove-cron` turns it off, and so does `--rollback`.
*   The entry is in `/home/pi/.firewalla/config/user_crontab`, which survives reboots and Firewalla updates. Your other entries there stay as they are.
*   `--verify-sources --notify` runs the same check now.

* * *

## How to Verify

### 1\. Check Time Sources & Status

Run:

    sudo ntp-ctl status

Example output from a healthy system (abridged to two of the six sources):

    Synchronization status:
            Dispersion:     0.000137s
            Delay:          0.024822s
            Stratum:        2


    Sources:

    time.cloudflare.com:4460 162.159.200.1:123 [NTS] (1)
            Offset:                 +0.001761
            Uncertainty:            ±0.000346
            Delay:                  ±0.011394
            Poll interval:          64s
            Missing polls:          0
            Root dispersion:        0.000610s
            Root delay:             0.013428s
            NTS cookies:            8/8 available

    ntppool1.time.nl:4460 94.198.159.15:123 [NTS] (5)
            Offset:                 -0.000165
            Uncertainty:            ±0.000592
            Delay:                  ±0.108101
            Poll interval:          64s
            Missing polls:          0
            Root dispersion:        0.000015s
            Root delay:             0.000015s
            NTS cookies:            8/8 available


    Servers:

    192.168.1.1:123
            Ignored                 0
            Response send errors    0
            NTS NAK                 0
            Received                311
            Accepted                311
            Denied                  0
            Rate limited            0
            NTS Received            0
            NTS Accepted            0
            NTS Denied              0
            NTS Rate limited        0

If your LAN has IPv6, the `Servers:` block also lists the IPv6 listen address (e.g. `[fd12:3456:789a::1]:123`).

Look for:

*   **Offset** -- how far your clock is from that server (in seconds).
*   **Uncertainty** -- the estimated error margin.
*   **Missing polls** -- if a server isn't responding, this number climbs.
*   **NTS cookies** -- the NTS cookies on hand for that server; `8/8 available` means NTS is fully established and the server is reachable.

### 2\. Verify NTS Encryption

Look at the **NTS cookies** line for each source. A value of `8/8 available` indicates NTS is fully active. Even if cookies are lower but still present, NTS is working; the daemon manages the pool automatically.

You can also check the journal:

    sudo journalctl -u ntpd-rs --no-pager | grep -i "nts\|new source"

Successful connections show `new source` messages. Warnings like `error while attempting key exchange ... TimedOut` indicate a temporary handshake failure that the daemon will retry.

### 3\. Validate Configuration

    sudo ntp-ctl validate

If the syntax is correct, you'll see `Config looks good`.

### 4\. Confirm Firewall Rules

    sudo iptables -t nat -L NTPD_RS_INTERCEPT -v -n
    sudo ip6tables -t nat -L NTPD_RS_INTERCEPT -v -n

You should see a `REDIRECT` (IPv4) or `DNAT` (IPv6) rule for UDP port 123 on each LAN interface, with packet counters increasing as clients sync.

* * *

## Understanding `ntp-ctl status` Output

The output is split into **Synchronization status** (your clock's overall health), **Sources** (each upstream server) and **Servers** (the NTP service your Firewalla provides to the LAN).

### Synchronization Status

*   **Dispersion** -- How "spread out" the time measurements are. Lower is better; a few hundred microseconds or less is excellent.
*   **Delay** -- Round-trip network delay to the reference clock via the selected sources. A few tens of milliseconds is typical for an internet connection.
*   **Stratum** -- Distance from a reference clock (atomic clock, GPS). Stratum 2 means your Firewalla syncs directly from stratum-1 servers (which are attached to reference clocks) -- perfect for a home router. Stratum 16 means "not synchronized"; that's normal for the first minutes after ntpd-rs starts.

### Source Metrics

| Metric | Meaning |
|--------|---------|
| **Offset** | Difference between your clock and the server's clock. Small values (<1 ms) are good. |
| **Uncertainty** | The daemon's confidence interval. Smaller is better. |
| **Delay** | Measured network delay to that server. |
| **Poll interval** | How often the daemon queries the server (in seconds). It adapts automatically. |
| **Missing polls** | How many expected responses never arrived. A healthy server should show 0. |
| **Root dispersion / delay** | Cumulative error from the server to the reference clock. Small values indicate a well-synchronised server. |
| **NTS cookies** | Single-use NTS cookies on hand for that server. 8/8 = NTS fully established. Fewer cookies still mean NTS is active; the daemon re-runs the key exchange when it runs low. |

### Server Statistics (Local)

The `Servers:` block shows your local NTP server statistics -- i.e. how many client requests your Firewalla has handled.

*   **Received / Accepted** -- Total NTP requests received and successfully answered. They should be equal under normal conditions.
*   **Ignored / Denied / Rate limited** -- Requests dropped due to configuration, rate limits, or access rules. Zero is healthy.
*   **NTS NAK** -- NTS requests this server refused. Normally 0; a count that keeps growing means a LAN device is using NTS and its packets are being intercepted (see [Letting NTS clients use NTS](#letting-nts-clients-use-nts-ntpd_rs_intercept_exempt)).
*   **NTS Received / Accepted** -- If you had NTS clients connecting directly, these would show activity. In an intercept-only setup they remain 0.

* * *

## Troubleshooting FAQ

### Q: One of my servers shows many missing polls or low NTS cookies. What does that mean?

Missing polls and a drop in available cookies (e.g. `5/8` instead of `8/8`) usually indicate that the server is temporarily unreachable or the NTS key exchange is struggling. The daemon will keep retrying. If the problem persists, run `--verify-sources` to see whether the server has moved or stopped speaking NTS, and check DNS and network reachability.

**Example of a struggling server** (from a previous test configuration -- _not_ part of the default servers anymore):

    ptbtime1.ptb.de:4460 192.53.103.108:123 [NTS] (52)
            Offset:                 +0.000000
            Uncertainty:            ±2147483648.500000
            Delay:                  ±2147483648.500000
            Poll interval:          16s
            Missing polls:          8
            NTS cookies:            5/8 available

Here the server shows huge uncertainty, 8 missing polls, and only 5 cookies -- it is essentially unusable. The clock remains accurate because the other servers are fully functional.

### Q: What if a server doesn't appear in the list at all?

If a configured server never responds, ntpd-rs may simply not show it in the output (or list it with extremely high missing polls). That's fine -- the daemon will ignore it and rely on the healthy ones. Check the journal for `could not resolve` or `error while attempting key exchange` to see why it failed.

### Q: All servers show high missing polls or no NTS cookies. What's wrong?

This usually means ntpd-rs cannot resolve hostnames (DNS blocked) or cannot reach the internet on TCP 4460 (NTS key exchange) or UDP 123 (NTP). Steps:

1.  Check that ntpd-rs is running: `sudo systemctl status ntpd-rs`
2.  Look at the daemon log: `sudo journalctl -u ntpd-rs --no-pager | tail -40`
3.  Ensure the script added correct IPs to `/etc/hosts`: `sed -n '/# BEGIN NTPD-RS HOSTS/,/# END NTPD-RS HOSTS/p' /etc/hosts`
4.  Look at the installer log: `tail -50 /log/ntpd-rs-installer.log`
5.  Verify WAN outbound rules -- temporarily disable any NTP-related app rules to test.

### Q: How do I know if NTS encryption is actually working?

In the `ntp-ctl status` output, each source shows an **NTS cookies** line. `8/8 available` confirms active NTS. You can also grep the journal for `new source` messages. If you see `error while attempting key exchange`, that particular connection failed -- but others likely still work.

### Q: I changed the server list, but the new servers don't work.

*   Did you edit `/home/pi/.firewalla/config/ntpd-rs.env` (not the script)? That's the only place the server list lives -- see [Configuration](#configuration-ntpd-rsenv).
*   Did you use the `hostname:ip` (or `hostname`) format for each server entry, and `address[:count[:srv|nosrv]]` for pools?
*   After editing, apply the change: `sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --update-config`
*   Run `--verify-sources` to check that each server answers NTS on its pinned IP (see [Checking Your NTS Servers](#checking-your-nts-servers---verify-sources)).
*   Verify the server actually supports NTS. Check the community list at [https://github.com/jauderho/nts-servers](https://github.com/jauderho/nts-servers).

### Q: The script says ntpd-rs failed health checks and it stopped restarting it.

After three consecutive failed health checks (not running, or stuck at stratum 16 for more than 15 minutes), the script logs `CRITICAL` and stops restarting ntpd-rs, so it doesn't loop. If ntpd-rs isn't running at that point, the intercept is turned off until it is (see [Updates & Boot Persistence](#what-about-updates--boot-persistence)). Investigate with `sudo journalctl -u ntpd-rs`, fix the cause, then delete `/var/lib/ntpd-rs/restart_counter`. (An unreadable or empty counter file counts as 0.)

### Q: `NTS NAK` keeps growing in the server statistics.

A device on your LAN is sending NTS-protected NTP (typically chrony or ntpd-rs with NTS sources, the default on recent Ubuntu) and the intercept redirects it to this Firewalla, which refuses it. The device is not harmed: it uses its other sources. Find it with `sudo tcpdump -ni br0 'udp dst port 123'` (NTS packets are 200+ bytes, plain NTP is 48), then either switch it to plain NTP or [exempt it from the intercept](#letting-nts-clients-use-nts-ntpd_rs_intercept_exempt).

### Q: The log says ntpd-rs "failed to start on the new configuration".

A new `ntp.toml` passed `ntp-ctl validate` but ntpd-rs wouldn't start with it (for example, it couldn't bind one of the listen addresses). The script puts the previous `ntp.toml` back and restarts ntpd-rs on it, so time sync keeps running, and leaves the intercept rules as they were (if ntpd-rs won't run on the previous one either, the intercept is turned off). Check `sudo journalctl -u ntpd-rs` for the reason; the next run tries the new configuration again.

### Q: The log warns that `/etc/hosts` has an unmatched marker.

The `# BEGIN NTPD-RS HOSTS` / `# END NTPD-RS HOSTS` lines no longer form a pair (one was deleted or duplicated by hand). The script then leaves `/etc/hosts` alone rather than guess which lines belong to the block. Remove the stray marker line (and any old pins after it) with `sudo nano /etc/hosts`, then run `--update-config`. Firewalla also restores `/etc/hosts` at reboot.

### Q: The "NTP Intercept" slider in the Firewalla app shows OFF, but clients still can't use their own NTP servers.

That's expected. The script enforces interception independently via its own `iptables`/`ip6tables` rules every time it runs. The app slider only controls Firewalla's built-in intercept, not these rules. To turn interception off for good, use [Rollback](#rollback-emergency-revert) or [uninstall](#uninstall--revert-to-stock).

### Q: How can I temporarily disable interception for testing?

    sudo iptables -t nat -F NTPD_RS_INTERCEPT
    sudo ip6tables -t nat -F NTPD_RS_INTERCEPT

This empties only this script's chain. **Do not** flush the whole `PREROUTING` chain (`iptables -t nat -F PREROUTING`): Firewalla hooks its own NAT rules there, and flushing it can break port forwards and other Firewalla features until its services restart.

The rules come back on the next run of the script (reboot, Firewalla service restart, or `--update-config`).

* * *

## What About Updates & Boot Persistence?

The script lives in **/home/pi/.firewalla/config/post_main.d/**, Firewalla's native hook directory. Firewalla runs every `*.sh` file there at boot and again whenever its services restart or reload (for example after a Firewalla software update). This is more robust than cron or custom systemd services because:

*   It runs **after** Firewalla's main services are up.
*   It re-runs automatically when Firewalla reloads its stack, which can rebuild firewall rules.
*   It is **native to Firewalla** -- no custom boot units to maintain.
*   It **self-heals** on every invocation: re-applies the intercept rules, checks daemon health, and restarts ntpd-rs if needed.

The script does **not** run on a timer, apart from the [monthly check](#a-monthly-check-with-an-alert) if you turn it on. Between runs, the systemd override (`Restart=on-failure`) restarts ntpd-rs if it crashes.

LAN NTP is only redirected while ntpd-rs is actually running. The same override empties the intercept chain whenever ntpd-rs stops (a crash included) and reloads it from `/var/lib/ntpd-rs/intercept.v4` / `intercept.v6` (saved by the last run) when it starts again. A run that ends with ntpd-rs not running -- it won't start, the restart limit was reached, an upgrade failed halfway -- turns the intercept off and exits with an error, so LAN clients fall back to their own time servers instead of being sent to a dead daemon. On a fresh install that fails this way, `systemd-timesyncd` is started again so the Firewalla keeps its own time.

Firewalla can start the script several times in a row (for example during an update). Runs take turns: a run waits up to 15 minutes for the previous one to finish, then gives up and logs an error. A manual run stops blocking the others once the system changes are done, before it checks your servers and waits for sync. If `--rollback` disables the script while another run is waiting its turn, that run exits without changing anything.

To update this script itself:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --self-update
    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh

The first command replaces it with the newest release, if there is one: the download has to match GitHub's checksum for that release, be valid bash and carry the right version. The old version stays next to it as `install_and_enforce_ntpd-rs.sh.previous`. The second one applies it. Nothing updates by itself. (Versions before 2.4.1 don't have `--self-update`; use the commands under [Installation](#installation).)

To upgrade ntpd-rs, change `NTPD_RS_VERSION` in `/home/pi/.firewalla/config/ntpd-rs.env` (1.x only) and run the script once without arguments.

* * *

## Technical Details & Caveats

### Interrupted Runs & Safe Writes

Firewalla runs the script at boot and whenever its services restart, so a run can be cut off by a reboot, a power loss or a full disk. The script is written so that this never loses data or leaves time sync broken:

*   Every file it writes (`/etc/hosts`, `ntp.toml`, the systemd override, `ntpd-rs.env` during `--fix`, its own state files) is written to a temporary file next to it and then renamed into place, so it is either the old version or the new one, never half-written.
*   Before it changes a file ntpd-rs reads, it records that a restart is pending (`/var/lib/ntpd-rs/restart_pending`). If the run dies before restarting ntpd-rs, the next run sees the marker and restarts it, instead of finding the files "unchanged" and leaving ntpd-rs on the old configuration. The same goes for a systemd override that was written but never reloaded.
*   If ntpd-rs won't start on a new configuration, the previous `ntp.toml` is put back. When the run has no copy of its own (an earlier run wrote the file and died before the restart), the last configuration ntpd-rs started on is used (`/var/lib/ntpd-rs/ntp.toml.last-good`).
*   The intercept chain is replaced in one `iptables-restore --noflush` transaction, so it is never half-built. All `iptables` calls wait (up to 30 s) for the firewall lock that Firewalla holds while it rebuilds its own rules, instead of failing straight away.
*   Env file backups get their name only once the copy is complete, and the backup just made is never the one rotation deletes, even if the clock is still behind at boot.
*   The env file must not change while it is being read (the script retries, then stops), and the hash recorded as "applied" is that of the version it read. An edit you save during an apply shows up as pending in `--status`.
*   What a killed run left behind (the download directory in `/log`, temp files in `~/.firewalla/config`) is removed by the next run.
*   `ntp-ctl` calls and downloads have time limits, and those limits include retries, so a hung daemon or a stalled download can't keep a run (and the runs queued behind it) waiting forever.
*   If no LAN interface has an IPv4 address yet (a boot where the network is still coming up), the script waits for up to a minute instead of giving up until the next run.
*   The installer log (`/log/ntpd-rs-installer.log`) is moved to `ntpd-rs-installer.log.1` once it passes 1 MB, so it can't fill Firewalla's `/log` partition. Log times include the UTC offset, since ntpd-rs may step the clock during a run.

### Package Changes (`apt-get.sh`)

Every package change goes through Firewalla's own `/home/pi/firewalla/scripts/apt-get.sh` (its output is in `/home/pi/logs/apt-get.log`), never plain `apt-get` or `dpkg`. What the script relies on:

*   `apt-get.sh` runs `apt-get update` (capped at 60 s) before every call unless given `-nu`, and stops without installing if that fails. The first install attempt keeps the update; the retries skip it, since a local `.deb` doesn't need fresh package lists, so a boot without WAN yet or one broken repository doesn't block the install.
*   It kills each `apt-get` after 60 s, so the script waits at most 30 s for the dpkg lock and apt fails cleanly instead of being killed mid-install.
*   On boxes whose root filesystem is a RAM overlay, it repeats the install inside `overlayroot-chroot` so the package is still there after a reboot. That chroot sees `/log` but not `/tmp`, so the package is downloaded to `/log/ntpd-rs-installer.*` (removed at the end of the run). If `apt-get.sh` still fails while the new version is running, the script logs a warning and doesn't record the install, so the next run installs it again.
*   It passes its arguments to `apt-get` unquoted, so the downloaded file always gets the fixed name `ntpd-rs.deb`.

### Competing Services Neutralization

Once ntpd-rs is installed **and running**, the script stops and masks `chrony`, `ntp`, `ntpdate`, `ntpsec` and `systemd-timesyncd`, then purges whichever of `chrony`, `ntp`, `ntpdate` and `ntpsec` are actually installed, in a single `apt-get.sh` call (leftover config files are left alone). It first asks apt, through `apt-get.sh` (a dry run, `-s`), what that purge would remove; if it would also remove any other package (something that depends on one of them), the purge is skipped with a warning naming those packages. Masking is what keeps these services off; the purge is cleanup, so if a package won't purge the script just logs a warning. A purge that was skipped or failed is remembered (`/var/lib/ntpd-rs/purge-skipped`) and not retried -- along with the `apt-get update` that `apt-get.sh` runs first -- until those packages' versions change. It also places an apt preferences pin (`/etc/apt/preferences.d/block-ntp`) to block those packages from being reinstalled by future updates. `systemd-timesyncd` is only masked, never purged, so [Rollback](#rollback-emergency-revert) can restore it without network access.

### Sandbox

ntpd-rs answers packets from your whole LAN and from servers on the internet. The upstream 1.x service already runs as an unprivileged user; the script adds a second drop-in, `10-sandbox.conf`, so that a flaw in ntpd-rs would give an intruder a process that can set the clock and use port 123, but not gain privileges, write to `/usr`, `/boot` or `/etc`, see `/home` or other processes, load kernel modules or open raw sockets. The settings follow the hardened unit upstream ships with its 2.x beta.

*   Look at it with `systemd-analyze security ntpd-rs`.
*   To change a setting, put it in your own drop-in, e.g. `/etc/systemd/system/ntpd-rs.service.d/local.conf`; it is read later and wins. (`/etc` is reset at reboot on a Firewalla, so write it from a script in `post_main.d`.)
*   If ntpd-rs doesn't start with the sandbox on your box but does without, the script removes it, logs a warning and doesn't try the same one again (`/var/lib/ntpd-rs/sandbox-skipped`).

### Hosts File Fix

Firewalla's sandbox may block ntpd-rs (which runs as the unprivileged `ntpd-rs` user) from accessing local DNS early in boot. To bypass this, the script inserts a marked block in `/etc/hosts`, generated from the `hostname:ip` server entries in `/home/pi/.firewalla/config/ntpd-rs.env` (unpinned `hostname` entries and pools are left out):

    # BEGIN NTPD-RS HOSTS
    162.159.200.1    time.cloudflare.com
    94.198.159.15    ntppool1.time.nl
    3.134.129.152    ohio.time.system76.com
    85.163.168.227   time.cincura.net
    62.235.216.66    nts.teambelgium.net
    18.228.202.30    brazil.time.system76.com
    # END NTPD-RS HOSTS

Only the lines between the markers are ever replaced. If the markers don't form a clean pair (a `BEGIN` without an `END`, or the other way round), the script leaves the file alone and logs a warning rather than guess where the block ends -- see the [FAQ](#q-the-log-warns-that-etchosts-has-an-unmatched-marker).

Note that `/etc/hosts` is system-wide: if the Firewalla's DNS service reads it, LAN clients looking up these names may also get the pinned addresses.

### IPv6

If a LAN interface has an IPv6 ULA (`fc00::/7`) or global address, ntpd-rs listens on it and `ip6tables` DNATs that interface's NTP traffic to it. A ULA is preferred because it doesn't change when your ISP's delegated prefix does. If only a global address exists and the prefix changes, IPv6 NTP from that interface goes nowhere until the script runs again (boot or a Firewalla service restart).

To avoid that, the script can give the LAN interface a fixed address of its own, set with `NTPD_RS_IPV6_ULA_PREFIX` in the env file:

| Value | Meaning |
|-------|---------|
| `"auto"` (default in the shipped file) | For LAN interfaces without a private (`fc`/`fd`) IPv6 address of their own, where IPv6 isn't disabled. A random ULA /48 is generated once, the first time an interface has an ISP (global) IPv6 address, and kept in `/home/pi/.firewalla/config/ntpd-rs-ipv6-ula-prefix`. After that the address is added even while the ISP address is missing (for example at boot, before the ISP has delegated the prefix), so the IPv6 intercept is in place from the start. |
| `"off"` | Add nothing; use the interface's own IPv6 address, as before this option existed. Also what an env file without the variable does. |
| `"fd12:3456:789a"` | Your own ULA /48 (three groups starting with `fd`), used on every LAN interface. |

The script adds `<prefix>:1::123/128`, `<prefix>:2::123/128`, ... (in the order it found the interfaces) and uses those as the IPv6 targets. The addresses carry no route and are not advertised: clients never see them, the DNAT just has a target that never changes. They are re-added on every run, removed when an interface no longer needs one, and removed by `--rollback`.

**If it seems to cause trouble, turn it off:** set `NTPD_RS_IPV6_ULA_PREFIX="off"` in `/home/pi/.firewalla/config/ntpd-rs.env` and run `sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --update-config`. The added addresses are removed and IPv6 NTP is redirected to the interface's own address again. To see what it added: `ip -6 addr show | grep '::123/128'`. Interfaces without such an address get no IPv6 rule, so IPv6 NTP from them goes out unintercepted rather than being dropped.

### Why 6 Servers?

The NTP community often recommends at least **four to five** NTS servers for robust time keeping. However, many public NTS servers are run by individuals or small groups and can be less reliable than traditional NTP servers. After testing, we found **six** servers that were consistently reachable and delivered correct time (as of December 2026; `time.web-clock.ca` was dropped because its port 4460 no longer speaks NTS-KE). We included all six in the default configuration, but you are free to trim the list to five (or even fewer) by editing `/home/pi/.firewalla/config/ntpd-rs.env` and running `--update-config`. Keep at least **four**: ntpd-rs only sets the clock while three sources agree, so with exactly three, one that is down stops synchronization. With fewer than three configured (a pool counts as its count) the script lowers that requirement (`minimum-agreeing-sources`) to the number you have and prints a warning, because ntpd-rs would otherwise refuse the configuration; a single server with the wrong time is then believed. The chosen servers are:

*   **Cloudflare** -- Global anycast, highly reliable.
*   **TimeNL** -- Run by SIDN Labs (the operator of the `.nl` domain), stable European time.
*   **System76** (Ohio & Brazil) -- US and South American redundancy.
*   **Cincura.net, TeamBelgium** -- Community-maintained, geographically diverse.

**Limitation:** If any of these IPs change, `--verify-sources` reports them as `STALE`, and `--verify-sources --fix` updates them for you (see [Checking Your NTS Servers](#checking-your-nts-servers---verify-sources)).

### Auto Detection of Interfaces & IPs

The script automatically discovers your LAN bridges (or, if there are none, physical interfaces -- skipping any that holds a default route in any routing table, so a WAN is never served or intercepted) and their IPv4 and IPv6 addresses, and writes corresponding `[[server]]` stanzas into `ntp.toml`. No manual subnet configuration is needed.

### Customizing Your Time Servers

To add or remove servers or pools, edit **`/home/pi/.firewalla/config/ntpd-rs.env`** (see [Configuration](#configuration-ntpd-rsenv) above) -- not the script -- then run:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --update-config

This regenerates the `/etc/hosts` block, `ntp.toml` and the intercept rules from `/home/pi/.firewalla/config/ntpd-rs.env` and restarts ntpd-rs in seconds if anything changed. It does not re-download or reinstall the `ntpd-rs` package.

* * *

## Machine Interface (`--status`, `--validate`, `--install-env`)

For tools that manage the box over SSH, such as [firewalla-nts-top](https://github.com/upmcplanetracker/firewalla-nts-top). Output is JSON on stdout; log lines stay on stderr. You don't need any of this for normal use.

| Command | What it does |
|---------|--------------|
| `sudo SCRIPT --status --json` | Prints the state of the setup: package and service, the env file (path, sha256, whether it loads, errors and the parsed settings), whether the live env file is the one last applied, the intercept chains with their packet counts, the hosts block and any competing time service that is running. Changes nothing, takes no lock, writes no log line. |
| `sudo SCRIPT --validate --env FILE --json` | Runs the normal env-file checks on a copy of `FILE` and prints `{"ok": ..., "errors": [...], "warnings": [...], "config": {...}}`. `FILE` must be an absolute path to a regular file (not a symlink) of at most 256 KiB. Changes nothing. |
| `sudo SCRIPT --install-env FILE --expect-sha SHA [--apply]` | Validates `FILE`, then replaces `ntpd-rs.env` with it only if the live file still has the sha256 `SHA` (`none` if there is no live file). A backup `ntpd-rs.env.bak-YYYYMMDD-HHMMSS` is kept next to it, as with `--verify-sources --fix` (newest 7 kept). With `--apply` it then applies the file like `--update-config`. Prints `{"installed": true, "changed": ..., "backup": ...}` before the apply starts. |
| `--lock-wait SECONDS` | With any mode that changes something (`--verify-sources` only together with `--fix` or `--refresh`): wait at most this long (0-3600, `0` = not at all) for another run of the script instead of the default 15 minutes. |

`--status` and `--validate` exit 0 whenever they printed the JSON; read `ok` and `errors` in it. The `api` field is `1` and only changes when a JSON shape changes incompatibly. New keys are only added: `script_version` is the version of the script (since 2.3.4; also `--version`), `features` lists optional extras (`lock-wait`, `last-install`, `protect-output`, `self-update`), `env.legacy` is `true` when the file in use is the old one Firewalla deletes at reboot, and `last_install` is the saved outcome of the last `--install-env` (or `null`).

`--install-env` writes its outcome to `/var/lib/ntpd-rs/last-install.json` however it ends -- refused (also when it gave up waiting for another run), installed, or installed with a failed apply -- with `installed`, `changed`, `backup`, `apply`, `rc` and the live file's `env_sha256`. A tool that lost its connection can read it back through `--status`.

Runs started without a terminal (Firewalla's boot hook, a tool over SSH) keep going when whoever reads their output goes away; before, a dropped SSH session could stop a run between installing the env file and applying it. On a terminal, a hang-up still ends the run.

None of this is needed for normal use: the script works on its own exactly as described above.

A successful apply records the sha256 of the env file it used in `/var/lib/ntpd-rs/applied-env.sha256`. `--status` compares it with the live file (`applied.pending`), so a change that was saved but not applied yet is visible. `--rollback` removes the marker.

If the apply after `--install-env` fails, the new env file stays installed and ntpd-rs keeps running on the previous `ntp.toml` (see [the FAQ](#q-the-log-says-ntpd-rs-failed-to-start-on-the-new-configuration)). Go back with `--install-env BACKUP --expect-sha <current sha> --apply`, or fix the file and run `--update-config`.

* * *

## Rollback (Emergency Revert)

If time sync breaks and you need the stock behaviour back immediately:

    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --rollback

This, without needing internet access and in this order:

*   renames the script in `post_main.d` to `install_and_enforce_ntpd-rs.sh.disabled` (and any other copy of it there) so Firewalla stops running it, and removes the monthly check,
*   removes all NTP intercept rules (IPv4 and IPv6) and the saved copies that ntpd-rs reloads on start -- before ntpd-rs stops, so LAN clients are never redirected to a server that isn't running,
*   stops and disables ntpd-rs and removes the two systemd drop-ins this script added (other drop-ins in that directory are kept),
*   removes the `/etc/hosts` block and the apt pin, and unmasks the competing services,
*   re-enables and starts `systemd-timesyncd`.

Every step is attempted even if an earlier one fails. If any fails, the rollback ends with an error naming the steps that need a look; otherwise it reports success.

ntpd-rs stays installed. To turn everything back on, rename the script back to `.sh` and run it.

* * *

## Uninstall / Revert to Stock

To remove ntpd-rs completely, first run the rollback (it removes the rules, hosts block and apt pin, and restores `systemd-timesyncd`), then delete the package and the remaining files:

    # 1. Roll back (skip if you already did)
    sudo /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh --rollback

    # 2. Purge the package
    sudo FIREWALLA_HOME=/home/pi/firewalla /home/pi/firewalla/scripts/apt-get.sh purge -y ntpd-rs

    # 3. Delete the remaining files and directories
    #    (the rollback already removed the systemd drop-ins)
    sudo rm -rf /etc/ntpd-rs \
                /var/lib/ntpd-rs
    sudo rm -f /home/pi/.firewalla/config/ntpd-rs.env \
               /home/pi/.firewalla/config/ntpd-rs.env.bak-* \
               /home/pi/.firewalla/config/ntpd-rs-url.conf \
               /home/pi/.firewalla/config/ntpd-rs-installed-url \
               /home/pi/.firewalla/config/ntpd-rs-ipv6-ula-prefix \
               /home/pi/.firewalla/config/ntpd-rs-notify.conf \
               /etc/ntpd-rs.env \
               /etc/ntpd-rs-url.conf \
               /etc/ntpd-rs-interface.conf \
               /log/ntpd-rs-installer.log \
               /log/ntpd-rs-installer.log.1 \
               /log/ntpd-rs_latest.deb \
               /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh.disabled \
               /home/pi/.firewalla/config/post_main.d/install_and_enforce_ntpd-rs.sh.previous
    sudo systemctl daemon-reload

    # 4. Confirm stock time sync is running
    timedatectl status

No reboot is needed: the rollback removes the intercept rules immediately.

Note: this removes `/home/pi/.firewalla/config/ntpd-rs.env` (and the `--fix` backups next to it) along with everything else. If you've customized your server list and might reinstall later, back that file up first: `sudo cp /home/pi/.firewalla/config/ntpd-rs.env ~/ntpd-rs.env.bak`.

* * *

## Running the Tests

`tests/run-tests.sh` checks the parts of the script that touch files, packages and firewall rules -- `/etc/hosts` handling, safe writes, `--fix` edits, restart tracking, package checks, rollback hooks and the intercept chain -- against a scratch directory and stub commands. It needs root and changes the `nat` table, so run it in a throwaway container or VM, **not on the Firewalla**:

    sudo tests/run-tests.sh

GitHub Actions runs `shellcheck` and these tests on Ubuntu 22.04 (Firewalla's base) and 24.04 for every pull request. It also runs `tests/service-smoke.sh`, which installs the real ntpd-rs on an Ubuntu 22.04 VM and checks that it starts in its sandbox, answers clients and can still set the clock.

A separate workflow runs [Trivy](https://github.com/aquasecurity/trivy) on every pull request, every push to `main` and weekly, looking for committed secrets and vulnerable dependencies.

The `iptables` tests are skipped where the `nat` table isn't available.

* * *

## Final Notes

*   The script is designed to be low-risk and completely revertible: `--rollback` undoes every system change it makes, and the uninstall steps above remove every file it creates. It tracks its own health in `/var/lib/ntpd-rs` and logs to `/log/ntpd-rs-installer.log`.
*   The `post_main.d` hook ensures the script runs at boot and whenever Firewalla restarts its services, keeping your NTP interception and NTS encryption active.
