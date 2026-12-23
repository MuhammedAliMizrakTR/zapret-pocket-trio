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

## What's new in v81

| Area | What it does |
| --- | --- |
| **Offline release** | `tools/pack-offline.sh --binaries <dir-or-zip> --out zapret-pocket-offline.zip` builds a zip that carries the binaries, so the installer never downloads anything. The tool accepts a CI build or any binary-carrying module zip, maps the final names back to the ABI names, verifies that an engine exists, never copies `config/`, and stamps an `offline-bundle` marker into the package. |
| **The marker is respected** | When the installer sees `offline-bundle`, it skips the network path of v80 completely — a self-contained zip installs on a phone with no internet. |
| **Partial bundles are fine** | Only the engine (`nfqws` or `nfqws2`) is mandatory now. A bundle without `dnscrypt-proxy` installs with the DNS half switched off (`config/dnscrypt=0`, re-enable with `zapret setup dnscrypt 1`), and a bundle without `curl` installs with the download/speed-test extras disabled. |

## What's new in v80

| Area | What it does |
| --- | --- |
| **Binaries arrive by themselves** | If the device has no binaries (clean install of a code-only zip), the installer now downloads a **binary build** and takes only the binaries out of it (`nfqws`, `nfqws2`, `dnscrypt-proxy`, `curl`, `VpnHotspot.apk`). Nothing else from that archive is used. `curl` → `wget` → `busybox wget`, then `unzip` → `busybox unzip`, so it works before the module's own tools exist. The archive is unpacked in `$TMPDIR` and deleted afterwards. |
| **Under your control** | `zapret setup binary-source <url>` / `... default` picks the source (default: the upstream binary release this repo is forked from), `zapret setup fetch-binaries 0` disables downloading entirely. Files: `config/binary-source`, `config/fetch-binaries`. |
| **Still fail-safe** | A failed download (no network, dead URL, no unzip) changes nothing on the device and prints the same three manual ways as v79. |

## What's new in v79

| Area | What it does |
| --- | --- |
| **Binary adoption** | A code-only zip is useless on a device with no previous install, so the installer now looks for the binaries everywhere they can legitimately be: the installed module, `modules_update`, **every** `/data/adb/modules/*` (any module id), and `/sdcard/zapret-bins`, `/sdcard/Download/zapret-bins`, `/data/local/tmp/zapret-bins`. Both the final names (`nfqws`, `dnscrypt-proxy`, `curl`) and the ABI names (`nfqws-aarch64`, `nfqws2-aarch64`, `dnscrypt-proxy-arm64`, `curl-aarch64`) are accepted, and the VpnHotspot APK is adopted the same way. |
| **Early, honest failure** | The binary check runs before anything else, so a failed flash leaves the device untouched (no Private DNS change, no tether flag, no half-installed module) and the message lists the three ways that actually work. |

## What's new in v78

| Area | What it does |
| --- | --- |
| **KernelSU hot install** | When the manager supports it (`KSU_HAS_HOT_INSTALL`), the installer asks for a hot install: the module directory is swapped in before the installer exits, `hotinstall.sh` runs once, and the **engine, dnscrypt and the supervisors start right away** — WebUI, `action.sh` and `module.prop` are live in a few seconds. No reboot, no soft reboot. `config/hot-install` = `0` opts out. |
| **`zapret activate`** | Magisk and APatch have no hot install; they park the module in `modules_update/`. The new command does the boot-time merge *now*: copy the tree into `/data/adb/modules/zapret`, drop the `update` flag, `install --live`, then report the state. `--from DIR` activates any unpacked tree. |
| **Portable tree** | The CLI and the core scripts resolve the module root from their own location (an exported `MODPATH` still wins), so the module also runs from an unpacked zip or via `activate --from`. `activate` carries `config/`, the user lists and the dnscrypt overlays into the promoted tree first, exactly like the installer does. |
| **Honest installer output** | The installer no longer says "reboot"; it either reports the hot install or prints the one command to run. |

## What's new in v77

| Area | What it does |
| --- | --- |
| **Wi-Fi by protocol, not by name** | The key-management class is read from the dump: **NONE** (open), **OWE / Enhanced Open** and **WPA2/WPA3-Enterprise (EAP / 802.1X)** suspend zapret + dnscrypt; **PSK / SAE** (personal) networks keep it on. Falls back to the scan-result `capabilities` line on Android 12+, where the connected network's key management is not printed. An undetectable network is left alone (conservative default). |
| **Two lists, both editable in the WebUI** | *Also suspend on these networks* (`config/open-wifi-ssids`) forces a suspension when the protocol cannot be read; *Never suspend on these networks* (`config/wifi-keep`) is the user's override and beats every protocol rule. Saved with one button; the change applies on the next tick. |
| **zapret / dnscrypt switches** | The two status rows are real switches: zapret starts/stops the service, dnscrypt toggles only the DNS half (its 53 → 5253 redirect is removed with it, DNS falls back to the system resolver, the DPI engine is untouched). A switched-off resolver is reported as `disabled`, never as a failure. |
| **Safe & fast switches** | One locked runner for every start/stop/restart: no double-tap races, the target state shows immediately (pulsing “Starting…/Stopping…”), a 300 ms poll confirms it, the 10 s background poll can no longer overwrite an in-flight change, and the full-screen overlay is gone so the state stays visible. |
| **Watchdog truthfulness** | The health file only says `healthy` when a measurement actually ran; otherwise the last real verdict (or `unknown`) is carried over, and an immediate restart is followed by a real health pass. |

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

**Wi-Fi rules** (`zapret setup pause-open-wifi|pause-wifi-enterprise 0|1`):

| Detection | Default | Config |
| --- | --- | --- |
| NONE (open) | suspend | `pause-open-wifi` |
| OWE / Enhanced Open | suspend | `pause-open-wifi` |
| WPA2/WPA3-Enterprise (EAP / 802.1X) | suspend | `pause-wifi-enterprise` |
| PSK / SAE (personal) | keep running | — |

Two plain-text lists refine that (both editable in the WebUI, under *Wi-Fi
networks*):

- `config/open-wifi-ssids` — force a suspension by name (case-insensitive
  substring, one per line, `#` comments). Useful when the ROM hides the key
  management.
- `config/wifi-keep` — never suspend on these networks; this beats both the
  protocol rules and the suspend list.

### Offline package (no download at install time)

```sh
tools/pack-offline.sh --binaries /path/to/binary-build.zip --out zapret-pocket-offline.zip
#   --abis aarch64,arm          limit the ABIs (default: all four)
#   --strict                    fail instead of warning when something is missing
```

The result is a normal module zip that also contains `zapret/nfqws-*`,
`zapret/nfqws2-*`, `dnscrypt/dnscrypt-proxy-*`, `curl-*` and the APK, plus an
`offline-bundle` marker. Install it anywhere — no network, no fetch, no reboot.

### If the flash says "Missing binaries"

Since v80 the installer first tries to download a binary build by itself and take
the binaries out of it, so this normally only happens without network:

```sh
su -c 'sh /data/adb/modules/zapret/system/bin/zapret setup binary-source default'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret setup fetch-binaries 1'
```

Manual alternatives (still supported):

The Android binaries are built by CI and are not part of the repository, so a
zip packed by hand contains the code only. Any of these makes it install:

```sh
# 1) copy the binaries from a working install (or a PC/Termux download)
su -c 'mkdir -p /sdcard/zapret-bins && cp -a /data/adb/modules/zapret/zapret /data/adb/modules/zapret/dnscrypt /data/adb/modules/zapret/curl* /sdcard/zapret-bins/'
# 2) or flash a binary build first, then this zip over it (binaries are adopted)
# 3) or enable Actions in the repository and use the zip the workflow publishes
```

The same binaries are accepted under their ABI names (`nfqws-aarch64`,
`dnscrypt-proxy-arm64`, `curl-aarch64`), and every module directory on the
device is searched, not just this one.

### Install / update without a reboot

```sh
# KernelSU / KernelSU-Next: nothing to do, the manager hot-installs the module.
# Magisk / APatch (or any manager without hot install):
su -c 'sh /data/adb/modules/zapret/system/bin/zapret activate'
# activate --from /sdcard/Download/unpacked   # from an unpacked tree
```

`activate` copies the staged tree into place (the same merge the boot does),
removes the `update` flag, starts the new version and prints the resulting
state. Nothing in the module needs a mounted `system/` at runtime: the engine,
the DNS proxy and the supervisors are started by scripts, and VpnHotspot is
installed with `pm install`, so no part of the module is waiting for a boot.

The DNS half has its own switch:

```sh
su -c 'sh /data/adb/modules/zapret/system/bin/zapret dnscrypt status'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret dnscrypt off'
su -c 'sh /data/adb/modules/zapret/system/bin/zapret dnscrypt on'
```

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
