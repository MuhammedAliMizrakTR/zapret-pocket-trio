#!/system/bin/sh

MODPATH="/data/adb/modules/zapret"
. "$MODPATH/common.sh"

# Wait for boot to complete before doing anything
wait_for_boot_complete

# v76: seed anything a fresh/updated install may be missing (new config keys
# must exist before the CLI reads them) and drop transient markers a previous
# session may have left behind.
ensure_default_config >/dev/null 2>&1 || true
busy_clear
# A suspension reason describes the network at shutdown time; it says nothing
# about the network we just booted into, so it must not survive a reboot. The
# watchdog re-evaluates it within seconds.
pause_clear
# Same for the published health: it describes the session that ended with the
# shutdown. Better an empty card for ~20s than a stale "paused/unhealthy".
rm -f "$HEALTH_STATE" 2>/dev/null || true
# A hard shutdown can leave these behind; both block a clean first tick.
rm -rf "$STATE_DIR/watchdog.lock" 2>/dev/null || true

# The user may have turned the module off before shutting down. Respecting
# config/desired-state is what makes "stopped" survive a reboot instead of
# silently coming back on every boot.
if [ "$(desired_state)" = "stopped" ]; then
    exit 0
fi

# Kernel tweaks that improve DPI bypass reliability (write via /proc/sys so they
# work even where the sysctl binary is absent — e.g. toybox-only environments).
# tcp_timestamps MUST be 1: the upstream Flowseal strategies fool the DPI via the TCP
# timestamp option (--dpi-desync-fooling=ts). Windows ships timestamps ON, so Flowseal
# works on PC; Android ships them OFF. With timestamps=0 the `ts` fooling has no option
# to corrupt and silently fails (Cloudflare in particular), which is why an earlier port
# disabled them and swapped every strategy to md5sig. Keeping them ON restores parity
# with the PC and is harmless to md5sig strategies (md5sig does not depend on this knob).
write_sysctl_value net.ipv4.tcp_timestamps 1 || true
write_sysctl_value net.netfilter.nf_conntrack_tcp_be_liberal 1 || true
# (The broader network tuning — BBR, fq_codel, mtu_probing, buffers, conntrack_max —
# is applied with restore-on-stop by apply_optional_network_tweaks during start.)

# Force apps onto the module-controlled resolver: if Android Private DNS (DoT, port
# 853) is enabled, DNS goes encrypted straight to a system DoT server, bypassing our
# 53->dnscrypt redirect, so censored domains resolve uncloaked. Disable it at boot
# unless the user opted out (config/keep-private-dns = 1). (Idea from ZDT-D.)
if [ "$(cat "$MODPATH/config/keep-private-dns" 2>/dev/null || echo 0)" != "1" ]; then
    settings put global private_dns_mode off 2>/dev/null || true
fi

ensure_telegram_bypass_defaults

# ---------------------------------------------------------------------------
# v75: protection BEFORE anything else.
#
# The root manager is the thing that keeps the module alive: if Android's Doze /
# vendor cleaner / phantom-process killer takes it down during boot, nothing else
# on this list survives. So the guard runs first, synchronously, and only then do
# we hand over to the resident daemon (start_service -> start_module_extras).
# ---------------------------------------------------------------------------
if [ -f "$CORE_DIR/guard.sh" ] && [ "$(config_value "$GUARD_ENABLE_FILE" "1")" = "1" ]; then
    sh "$CORE_DIR/guard.sh" apply >/dev/null 2>&1 &
fi

# Start services via CLI (handles pidfile checks, firewall setup, etc.)
if [ -f "$MODPATH/system/bin/zapret" ]; then
    nohup sh "$MODPATH/system/bin/zapret" start >/dev/null 2>&1 &
fi

# Start Telegram bypass proxy after a delay (needs network up)
(sleep 15; start_tg_ws_proxy) &

# Give the stack a moment, then make sure both supervisors are resident even if
# the CLI start path was still busy (it re-checks pidfiles, so this is safe).
(
    sleep 25
    start_module_extras
) &

# Deferred one-shot optimisation requested from the onboarding screen. It waits
# for a settled network and runs in "quick" mode so it cannot stall the boot.
(
    sleep 90
    if [ "$(cat "$MODPATH/config/autopilot-on-boot" 2>/dev/null || echo 0)" = "1" ] \
        && [ -f "$CORE_DIR/autopilot.sh" ]; then
        rm -f "$MODPATH/config/autopilot-on-boot"
        pidfile_is_running "$AUTOPILOT_PID_FILE" || sh "$CORE_DIR/autopilot.sh" start --quick
    fi
) &
