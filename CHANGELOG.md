# Changelog

## v75 — bazı stabil bir taban

**Engine**
- zapret2 (`nfqws2` + Lua) is now the default engine; a fresh install starts on
  `general_z2`. Legacy (`ZAPRET=1`) strategies are still shipped but live behind
  the WebUI's "advanced" switch.
- One-time migration moves the old `general` default onto `general_z2`
  (`config/keep-legacy-engine=1` opts out).
- New `zapret engine 2|legacy` switches engines by picking the strategy twin.
- `zapret strategy <name>` is now non-interactive and restarts the payload, so a
  strategy change is live immediately.

**Battery / SGKILL protection (`core/guard.sh`)**
- Auto-detects the installed root manager (ReSukiSU, SukiSU, KernelSU, KernelSU
  Next, Magisk, Magisk Delta, APatch, MMRL — plus fuzzy matching for rebrands).
- Whitelists it for Doze/battery, keeps its standby bucket `active`, and clears
  the inactive flag, so Android and vendor cleaners cannot freeze it.
- Disables the Android 12+ phantom-process killer (the child-process limit that
  was quietly killing `nfqws`/`dnscrypt-proxy`).
- Re-applies `oom_score_adj=-1000` / `nice -20` to the engine, the DNS proxy and
  the supervisors every tick — a restarted process is born unprotected.

**Health monitor (`core/watchdog.sh`)**
- Processes → internet → blocked-site probes, cheapest first.
- TCP/TLS probes for sites blocked/throttled in Türkiye (`core/targets-tr.txt`,
  user-editable) plus a UDP:53 probe through the DNSCrypt redirect.
- Network fingerprint (route + addresses) triggers a full re-test after a short
  settle delay on Wi-Fi ↔ mobile changes.
- Self-heal: restarts only the payload (zapret + dnscrypt) after N consecutive
  failures, with a 60s cooldown, and hands over to the autopilot if restarts do
  not help.

**Strategy autopilot (`core/autopilot.sh`)**
- Curated zapret2 candidate list → the existing tester → winner applied and
  activated automatically.
- If nothing stock passes, it writes a ladder of new strategies
  (`custom-auto-*.sh`) and tests those.
- Progress is published in `.service/state/autopilot`.

**WebUI**
- Turkish / Russian / English, chosen from the system locale (`tr` → Turkish,
  `ru` → Russian, otherwise English) with an explicit override.
- New cards: protection, health, autopilot; new settings: engine, automation,
  advanced mode.
- First-run welcome screen offering the (slow) automatic optimisation.
- Author line updated; toasts, live autopilot progress, and one-call state reads.

**CLI**
- New: `info`, `version`, `lang`, `guard`, `watchdog`, `autopilot`, `health`,
  `engine 2|legacy`, `strategy <name>`.
- New `setup` keys: `guard`, `health-monitor`, `network-watch`,
  `auto-optimize`, `advanced-ui`, `language`.

## v74
- Previous release (zapret2 support, strategy tester, tg-ws-proxy).
