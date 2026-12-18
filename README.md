> [!CAUTION]
> This notice is governed by the applicable law in the user’s jurisdiction. The author does not accept any responsibility for legal consequences arising from the use of this software in violation of local laws. See the [DISCLAIMER](https://github.com/sevcator/zapret-pocket/blob/main/DISCLAIMER) for details.

<p align="center">
  <img src="https://github.com/sevcator/zapret-pocket/blob/main/icon.png?raw=true"
       alt="zapret"
       width="128"
       height="128">
</p>

<h1 align="center">zapret Pocket Trio</h1>

<div align="center">
  A DPI-bypass module for rooted Android — <b>zapret2 first</b>, with a guard that keeps
  it alive, a watchdog that heals it, and an autopilot that finds the right strategy.
</div>

<div align="center">
  Fork of <a href="https://github.com/sevcator/zapret-pocket">sevcator/zapret-pocket</a> ·
  inspired by <a href="https://github.com/Flowseal/zapret-discord-youtube">zapret-discord-youtube</a>
</div>

<div align="center">
  <a href="https://t.me/sevcator/921">📢 Telegram Channel</a> |
  <a href="https://t.me/sevcator/909">💸 Donate</a>
</div>

## What's new in v76

| Area | What it does |
| --- | --- |
| **Network-aware suspension** | While a VPN/tunnel is up, on an open (NONE/OWE) Wi-Fi — or one of the names in `config/open-wifi-ssids` (default `ibbwifi`) — or behind a captive portal, zapret *and* dnscrypt are torn down (firewall included) so the network and the login page work. The instant the condition clears, the payload is back — usually in under 5 seconds. The WebUI shows one toast and a neutral *Paused* pill; a suspension is never reported as a fault. |
| **Intent vs. condition** | `config/desired-state` records what the user wants (`running`/`stopped`), `config/pause` records why the payload is deliberately down (`vpn`/`open-wifi`/`portal`). A crash is still recovered instantly, an intentional stop is never undone — and it now survives a reboot. |
| **Faster supervision** | A 5-second critical tick (liveness, VPN/Wi-Fi/portal, transport change) is separated from the 90-second health pass. An unrequested death is restarted immediately; only real failures go through the threshold path. Recovery is surgical: only the broken half (engine *or* resolver) is restarted. "Silent kills" of `dnscrypt-proxy` (no UDP socket on 5253, or a DNS answer that is not ours) are detected. |
| **Live install** | Installing or updating no longer needs a soft reboot: a short-lived waiter takes over as soon as the new files land — old runtime stopped, stale state dropped, new version started, `config/` preserved. |

Every v75 feature (zapret2 default, battery/SGKILL guard, self-healing watchdog,
strategy autopilot, tr/ru/en WebUI) is still there.

## What was new in v75

| Area | What it does |
| --- | --- |
| **Engine** | zapret2 (`nfqws2` + Lua) is the default with `general_z2`. Legacy (`ZAPRET=1`) strategies are still shipped, but they live behind the WebUI's *advanced* switch. |
| **Battery / SGKILL guard** | The installed root manager (ReSukiSU, SukiSU, KernelSU, KernelSU Next, Magisk, Magisk Delta, APatch, MMRL — detected automatically, rebrands included) is battery-whitelisted, kept in the `active` standby bucket and exempt from Doze. The Android 12+ phantom-process killer is disabled, and `nfqws2`/`dnscrypt-proxy` run with `oom_score_adj=-1000`, `nice -20`. |
| **Health monitor** | Background checks, cheapest first: processes → internet → blocked sites (TCP/TLS) → UDP:53 through DNSCrypt. Network changes (Wi-Fi ↔ mobile) trigger a re-test. On failure the payload is restarted automatically, with cooldown. |
| **Strategy autopilot** | Tries a curated zapret2 shortlist, applies the winner, and — if nothing works — writes and tests brand-new strategies. Long-running, resumable in the background. |
| **WebUI** | Turkish / Russian / English from the system locale, new protection/health/autopilot cards, engine switcher, onboarding screen, live progress, toasts. |

### Why the guard matters

`zapret` does not "break the internet" by itself. When Android's low-memory
killer, Doze, or a vendor cleaner kills `nfqws`, the iptables rules stay behind:
traffic keeps being queued to a dead NFQUEUE and DNS keeps being redirected to a
dead resolver. The symptom is *no connection at all*. The guard keeps the engine
and the DNS proxy alive; the watchdog notices when they are gone and re-arms the
stack.

## Usage (CLI)

```sh
su -c 'sh /data/adb/modules/zapret/system/bin/zapret status'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret info'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret health'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret guard status'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret autopilot quick'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret engine legacy'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret watchdog state'
```

Reachability targets are plain text in `config/targets.txt`
(`type|host|label`, `#` comments) and are preserved across module updates.

Suspension rules can be tuned without the WebUI (`zapret setup <key> 0|1`):

```sh
su -c 'sh /data/adb/modules/zapret/system/bin/zapret setup pause-vpn 0'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret setup pause-open-wifi 1'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret setup pause-captive-portal 1'
```

`config/open-wifi-ssids` lists the SSID fragments that count as open
(case-insensitive substring, one per line, `#` comments).

## Roadmap

- **Rootless mode** — an implementation plan exists (VpnService + local proxy
  instead of iptables/NFQUEUE); it is deliberately scheduled *after* the rooted
  path is stable.
- Per-network strategy memory (remember the winning strategy per SSID/carrier).
- Per-SSID suspension overrides on top of `config/open-wifi-ssids`.

## License
This project is licensed. See the [LICENSE](LICENSE) file for details.

## Contributing
Feel free to contribute to this project by submitting issues or pull requests.

## Repository rules
Tracked files inside `module/` must stay text-only. Android binaries are built in CI and injected only during packaging.
[Telegram Channel](https://t.me/sevcator/921)

[Repository](https://github.com/MuhammedAliMizrakTR/zapret-pocket-trio)

[Upstream](https://github.com/sevcator/zapret-pocket/)

[Report Issues](https://github.com/MuhammedAliMizrakTR/zapret-pocket-trio/issues)

[Donate](https://t.me/sevcator/909)

[Author](https://github.com/sevcator/)
