# Firewalla NTS: Encrypted Time & Transparent Intercept Using ntpd-rs

Secure your network time with authenticated **NTS (Network Time Security)** via [ntpd-rs](https://github.com/pendulum-project/ntpd-rs), and force every device on your LAN to use it with the script's own NTP intercept rules.

> Thanks to the [ntpd-rs](https://github.com/pendulum-project/ntpd-rs) developers (Trifecta Tech Foundation) for the NTS daemon this script installs and configures.

> [!WARNING]
> **AI-assisted code.** I relied heavily on Claude (Opus 5.5) to add features and iron out bugs in this script. It runs as root on your router, so read it before you run it, and know how to [roll back](docs/CONFIGURATION.md#rollback-emergency-revert).

> [!CAUTION]
> **Not affiliated with Firewalla, and not supported by them. Use at your own risk.**
>
> - Know how to **reflash** your Firewalla and have a recovery drive ready first.
> - **Never run `apt upgrade`** on a Firewalla. This script doesn't, and generic Ubuntu upgrades can brick the box.
> - Tested on a **Firewalla Gold Plus** (Ubuntu 22.04). Other modern models should work; older OS versions aren't guaranteed.
> - **ntpd-rs 1.x only.** 2.x (renamed Statime) uses a different config format and is refused.
> - **Interception stays on** even if the Firewalla app's "NTP Intercept" slider is off, and LAN clients behind it must use plain NTP, not NTS. It is switched off automatically whenever ntpd-rs isn't running, so clients are never sent to a dead server.
>
> Read the [full disclaimer](docs/CONFIGURATION.md#full-disclaimer) before installing.

## Quick start

Run on the Firewalla:

```bash
sudo mkdir -p /home/pi/.firewalla/config/post_main.d
cd /home/pi/.firewalla/config/post_main.d
# To a temp name first: a download cut short must not replace the script that runs at boot.
sudo wget -O nts.new https://raw.githubusercontent.com/upmcplanetracker/ntpd-rs-nts-for-firewalla/main/install_and_enforce_ntpd-rs.sh \
  && sudo chmod +x nts.new && sudo mv nts.new install_and_enforce_ntpd-rs.sh

# Only if there is none yet: this keeps your own server list when you update.
[ -e ../ntpd-rs.env ] || { sudo wget -O ../ntpd-rs.env.new https://raw.githubusercontent.com/upmcplanetracker/ntpd-rs-nts-for-firewalla/main/ntpd-rs.env \
  && sudo chmod 644 ../ntpd-rs.env.new && sudo mv ../ntpd-rs.env.new ../ntpd-rs.env; }

sudo ./install_and_enforce_ntpd-rs.sh
```

Then check it with `sudo ntp-ctl status`. Each source should show `[NTS]` and `NTS cookies: 8/8 available`. Edit the NTS server list in `/home/pi/.firewalla/config/ntpd-rs.env`, then apply it with `--update-config`.

To let specific devices keep using NTS through the intercept (laptops running chrony or ntpd-rs with NTS, Ubuntu 25.10+), list their MAC addresses in `NTPD_RS_INTERCEPT_EXEMPT` in the env file and run `--update-config`; see [the docs](docs/CONFIGURATION.md#letting-nts-clients-use-nts-ntpd_rs_intercept_exempt).

To be told when a time server is gone (checked once a month): `sudo ./install_and_enforce_ntpd-rs.sh --install-cron`, with [an ntfy topic for the alerts](docs/CONFIGURATION.md#a-monthly-check-with-an-alert). To update the script itself: `--self-update`.

To undo everything at once: `sudo ./install_and_enforce_ntpd-rs.sh --rollback`. If the fixed IPv6 address the script adds (`NTPD_RS_IPV6_ULA_PREFIX="auto"`) ever seems to cause trouble, set it to `"off"` in the env file and run `--update-config`; see [IPv6](docs/CONFIGURATION.md#ipv6).

## Documentation

Everything else is in **[docs/CONFIGURATION.md](docs/CONFIGURATION.md)**:

- [What the installer does](docs/CONFIGURATION.md#installation) and [why replace the default NTP](docs/CONFIGURATION.md#why-replace-the-default-ntp)
- [`ntpd-rs.env` settings](docs/CONFIGURATION.md#configuration-ntpd-rsenv), [NTS pools](docs/CONFIGURATION.md#nts-pools-experimental) and [letting NTS-using devices (chrony, Ubuntu 25.10+) skip the intercept](docs/CONFIGURATION.md#letting-nts-clients-use-nts-ntpd_rs_intercept_exempt)
- [Checking your NTS servers and updating their IPs (`--verify-sources`, `--fix`, `--refresh`)](docs/CONFIGURATION.md#checking-your-nts-servers---verify-sources)
- [How to verify it works](docs/CONFIGURATION.md#how-to-verify) and [reading `ntp-ctl status`](docs/CONFIGURATION.md#understanding-ntp-ctl-status-output)
- [Troubleshooting FAQ](docs/CONFIGURATION.md#troubleshooting-faq)
- [IPv6 and the optional fixed IPv6 address](docs/CONFIGURATION.md#ipv6)
- [Updates and boot persistence](docs/CONFIGURATION.md#what-about-updates--boot-persistence) and [technical details](docs/CONFIGURATION.md#technical-details--caveats)
- [JSON interface for other tools (`--status`, `--validate`, `--install-env`)](docs/CONFIGURATION.md#machine-interface---status---validate---install-env)
- [Rollback](docs/CONFIGURATION.md#rollback-emergency-revert) and [uninstall](docs/CONFIGURATION.md#uninstall--revert-to-stock)
- [Interrupted runs and safe writes](docs/CONFIGURATION.md#interrupted-runs--safe-writes) and [running the tests](docs/CONFIGURATION.md#running-the-tests)

## Related Firewalla repos

- [Dashboard and editor for this setup, in the terminal or browser](https://github.com/upmcplanetracker/firewalla-nts-top)
- [Configuring Unbound on Firewalla to use DNS-over-TLS](https://github.com/upmcplanetracker/firewalla-unbound-DoT-config)
- [Adding huge blocklists to Firewalla via Unbound](https://github.com/upmcplanetracker/firewalla-huge-blocklists) and a [dashboard of what they block](https://github.com/upmcplanetracker/firewalla-unbound-blocktop)
- [Modern-only SSH crypto on Firewalla](https://github.com/upmcplanetracker/firewalla-ssh-hardening)

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
