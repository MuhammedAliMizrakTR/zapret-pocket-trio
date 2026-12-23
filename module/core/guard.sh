#!/system/bin/sh
# ============================================================================
#  zapret Pocket Trio — guard.sh  (v75)
#
#  Battery / SGKILL / LMK protection for the module and for the root manager.
#
#  Why this exists: zapret "works for a while and then breaks the internet"
#  because the kernel LowMemoryKiller, Doze, or a vendor "app cleaner" kills
#  nfqws / nfqws2 / dnscrypt-proxy. The firewall rules stay behind, traffic
#  keeps being queued into a dead NFQUEUE and DNS is still DNAT-ed to a dead
#  resolver — which looks exactly like "no internet".
#
#  This daemon keeps three promises:
#    1. The root manager app (Magisk / KernelSU / SukiSU / ReSukiSU / APatch /
#       MMRL — auto-detected) is battery-whitelisted so Android (and the ROM's
#       own cleaner) cannot freeze or kill it while it maintains root.
#    2. The DPI engine and the DNS engine are exempt from Doze, from the
#       phantom-process killer and from the OOM killer (oom_score_adj -1000,
#       nice -20) — re-applied every tick, because a restarted process is born
#       with neutral priorities again.
#    3. Everything above is re-derived periodically: install a new root app,
#       update a ROM, reboot — the next tick picks it up.
#
#  Usage: guard.sh [run|once|apply|status|stop|detect]
# ============================================================================

# Resolve the module root from this script's own location when MODPATH is not
# given, so the file also works from an unpacked tree and not only from the
# installed path. MODPATH, when set (exported by the CLI), always wins.
if [ -z "${MODPATH:-}" ]; then
    _mp_probe="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
    if [ -n "$_mp_probe" ] && [ -f "$_mp_probe/common.sh" ]; then
        MODPATH="$_mp_probe"
    else
        MODPATH="/data/adb/modules/zapret"
    fi
fi
COMMON_FILE="${COMMON_FILE:-$MODPATH/common.sh}"
# shellcheck disable=SC1090
. "$COMMON_FILE"

GUARD_ENABLE_FILE="$CONFIG_DIR/guard"
GUARD_INTERVAL_FILE="$CONFIG_DIR/guard-interval"
GUARD_EXTRA_FILE="$CONFIG_DIR/guard-whitelist"
GUARD_PID_FILE="$RUN_DIR/guard.pid"
GUARD_LOG="$RUN_DIR/guard.log"
GUARD_STATE="$STATE_DIR/guard"
ROOT_MANAGER_FILE="$CONFIG_DIR/root-manager"

# Packages we know are a root manager / the root ecosystem. Detection is
# additionally fuzzy (see detect_root_managers) so forks and rebrands are found
# without shipping an update.
KNOWN_ROOT_MANAGERS="com.resukisu.resukisu com.sukisu.ultra com.rifsxd.ksunext me.weishu.kernelsu com.topjohnwu.magisk io.github.huskydg.magisk io.github.vvb2060.magisk me.bmax.apatch com.apatch com.dergoogler.mmrl"

# Apps that must never be frozen while the module needs them.
SUPPORT_PACKAGES="com.termux"

guard_log() {
    _gl_ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    mkdir -p "$RUN_DIR" 2>/dev/null
    # Keep the log bounded: rotate once it grows past ~256 KiB.
    if [ -f "$GUARD_LOG" ] && [ "$(wc -c < "$GUARD_LOG" 2>/dev/null | tr -d ' ')" -gt 262144 ] 2>/dev/null; then
        mv -f "$GUARD_LOG" "$GUARD_LOG.old" 2>/dev/null
    fi
    printf '[%s] %s\n' "${_gl_ts:-?}" "$*" >> "$GUARD_LOG" 2>/dev/null
    [ "${GUARD_VERBOSE:-0}" = "1" ] && printf '%s\n' "$*"
    return 0
}

pm_list_packages() {
    pm list packages 2>/dev/null | sed 's/^package://'
}

# Detect every installed root manager. Prints one package per line.
detect_root_managers() {
    _drm_all="$(pm_list_packages)"
    [ -n "$_drm_all" ] || return 0

    _drm_found=""
    for _drm_pkg in $KNOWN_ROOT_MANAGERS; do
        printf '%s\n' "$_drm_all" | grep -Fxq "$_drm_pkg" || continue
        _drm_found="$_drm_found $_drm_pkg"
    done

    # Fuzzy pass for forks/rebrands (e.g. com.<vendor>.kernelsu, *sukisu*).
    for _drm_pkg in $(printf '%s\n' "$_drm_all" | grep -iE 'kernelsu|sukisu|magisk|apatch|ksunext|mmrl'); do
        case " $_drm_found " in
            *" $_drm_pkg "*) continue ;;
        esac
        _drm_found="$_drm_found $_drm_pkg"
    done

    for _drm_pkg in $_drm_found; do
        printf '%s\n' "$_drm_pkg"
    done
}

# Battery / Doze / freeze exemptions for one package. Every call is best-effort:
# a missing command on this ROM is not an error worth waking the user for.
exempt_package() {
    _ep_pkg="$1"
    [ -n "$_ep_pkg" ] || return 1

    cmd deviceidle whitelist "+$_ep_pkg" >/dev/null 2>&1 \
        || dumpsys deviceidle whitelist "+$_ep_pkg" >/dev/null 2>&1 \
        || true

    # AppOps: allow background execution, wakelocks, foreground starts.
    for _ep_op in RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND WAKE_LOCK START_FOREGROUND; do
        cmd appops set "$_ep_pkg" "$_ep_op" allow >/dev/null 2>&1 || true
    done

    # Keep the standby bucket at "active" (never "rare"/"restricted") and clear
    # the "inactive" flag that Doze uses to deny jobs.
    am set-standby-bucket "$_ep_pkg" active >/dev/null 2>&1 || true
    am set-inactive "$_ep_pkg" false >/dev/null 2>&1 || true

    return 0
}

# Android 12+ kills "phantom" (orphaned) child processes of apps after a limit.
# nfqws/dnscrypt are spawned from a root shell, and vendor ROMs sometimes count
# the root manager's children against that budget. Disable the monitor.
disable_phantom_process_killer() {
    settings put global settings_enable_monitor_phantom_procs false >/dev/null 2>&1 || true
    if command -v device_config >/dev/null 2>&1; then
        device_config put activity_manager max_phantom_processes 2147483647 >/dev/null 2>&1 || true
    fi
    return 0
}

# Make one PID as unkillable as userspace allows.
harden_pid() {
    _hp_pid="$1"
    case "$_hp_pid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ -d "/proc/$_hp_pid" ] || return 1

    if [ -w "/proc/$_hp_pid/oom_score_adj" ]; then
        printf '%s\n' '-1000' > "/proc/$_hp_pid/oom_score_adj" 2>/dev/null || true
    elif [ -w "/proc/$_hp_pid/oom_adj" ]; then
        printf '%s\n' '-17' > "/proc/$_hp_pid/oom_adj" 2>/dev/null || true
    fi

    renice -n -20 -p "$_hp_pid" >/dev/null 2>&1 || true
    return 0
}

current_engine_bin_name() {
    _ceb_strategy="$(config_value "$CURRENT_STRATEGY_FILE" "general_z2")"
    _ceb_file="$STRATEGY_DIR/$_ceb_strategy.sh"
    _ceb_engine=1
    if [ -f "$_ceb_file" ]; then
        _ceb_e="$(grep -oE 'ZAPRET=[12]' "$_ceb_file" 2>/dev/null | tail -1 | sed 's/ZAPRET=//')"
        [ -n "$_ceb_e" ] && _ceb_engine="$_ceb_e"
    fi
    if [ "$_ceb_engine" = "2" ]; then
        printf '%s\n' nfqws2
    else
        printf '%s\n' nfqws
    fi
}

# All PIDs that belong to the module runtime.
module_pids() {
    _mp_engine="$(current_engine_bin_name)"
    {
        pgrep -f "$ZAPRET_DIR/zapret.sh" 2>/dev/null
        pgrep -f "$DNSCRYPT_DIR/dnscrypt.sh" 2>/dev/null
        pgrep -x "$_mp_engine" 2>/dev/null
        pgrep -x nfqws 2>/dev/null
        pgrep -x nfqws2 2>/dev/null
        pgrep -x dnscrypt-proxy 2>/dev/null
        pgrep -f "$TG_WS_PROXY_DIR/run.py" 2>/dev/null
    } | sort -u
}

harden_module_processes() {
    _hmp_count=0
    for _hmp_pid in $(module_pids); do
        harden_pid "$_hmp_pid" && _hmp_count=$((_hmp_count + 1))
    done
    # The supervisor that watches the stack must also survive.
    [ -n "${GUARD_PID:-}" ] && harden_pid "$GUARD_PID" && _hmp_count=$((_hmp_count + 1))
    if pidfile_is_running "$WATCHDOG_PID_FILE"; then
        harden_pid "$(pidfile_get "$WATCHDOG_PID_FILE" 2>/dev/null)" && _hmp_count=$((_hmp_count + 1))
    fi
    printf '%s\n' "$_hmp_count"
}

write_guard_state() {
    _wgs_state="$1"
    _wgs_managers="$2"
    _wgs_whitelisted="$3"
    _wgs_protected="$4"
    mkdir -p "$STATE_DIR" 2>/dev/null
    {
        printf 'time=%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        printf 'state=%s\n' "$_wgs_state"
        printf 'root-manager=%s\n' "$_wgs_managers"
        printf 'whitelisted=%s\n' "$_wgs_whitelisted"
        printf 'protected=%s\n' "$_wgs_protected"
        printf 'phantom-killer=off\n'
        printf 'pid=%s\n' "${GUARD_PID:-0}"
    } > "$GUARD_STATE.tmp" 2>/dev/null && mv -f "$GUARD_STATE.tmp" "$GUARD_STATE" 2>/dev/null
    return 0
}

# Full re-derivation: detect, exempt, harden. Called on start and every ~10th tick.
guard_apply() {
    ensure_layout 2>/dev/null || true

    _ga_managers="$(detect_root_managers | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    printf '%s\n' "$_ga_managers" > "$ROOT_MANAGER_FILE" 2>/dev/null || true

    _ga_whitelisted=""
    for _ga_pkg in $_ga_managers $SUPPORT_PACKAGES; do
        exempt_package "$_ga_pkg" && _ga_whitelisted="$_ga_whitelisted,$_ga_pkg"
    done

    # User-supplied extra packages (one per line, '#' comments allowed).
    if [ -f "$GUARD_EXTRA_FILE" ]; then
        while IFS= read -r _ga_line || [ -n "$_ga_line" ]; do
            _ga_line="$(printf '%s' "$_ga_line" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            [ -n "$_ga_line" ] || continue
            case "$_ga_line" in \#*) continue ;; esac
            exempt_package "$_ga_line" && _ga_whitelisted="$_ga_whitelisted,$_ga_line"
        done < "$GUARD_EXTRA_FILE"
    fi

    _ga_whitelisted="$(printf '%s' "$_ga_whitelisted" | sed 's/^,//')"

    disable_phantom_process_killer

    _ga_protected="$(harden_module_processes)"
    write_guard_state "active" "$_ga_managers" "$_ga_whitelisted" "$_ga_protected"

    guard_log "apply: root-manager=[${_ga_managers:-none}] whitelisted=[${_ga_whitelisted:-none}] protected=${_ga_protected:-0}"
    return 0
}

guard_stop() {
    # Never signal ourselves: this runs from our own INT/TERM trap, and a
    # kill -TERM $$ inside the handler would re-enter it.
    _gs_pid="$(pidfile_get "$GUARD_PID_FILE" 2>/dev/null)"
    if [ -n "$_gs_pid" ] && [ "$_gs_pid" != "$$" ]; then
        terminate_pidfile_gracefully "$GUARD_PID_FILE"
    fi
    for _gs_other in $(pgrep -f "$MODPATH/core/guard.sh" 2>/dev/null); do
        [ "$_gs_other" = "$$" ] && continue
        kill -TERM "$_gs_other" 2>/dev/null || true
    done
    remove_pidfile "$GUARD_PID_FILE"
    _gs_managers="$(cat "$ROOT_MANAGER_FILE" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    write_guard_state "stopped" "$_gs_managers" "" "0"
    return 0
}

guard_status() {
    ensure_layout 2>/dev/null || true
    echo "Guard (battery / SGKILL protection)"
    if pidfile_is_running "$GUARD_PID_FILE"; then
        echo "  Daemon: running (pid $(pidfile_get "$GUARD_PID_FILE" 2>/dev/null))"
    else
        echo "  Daemon: stopped"
    fi
    if [ -f "$GUARD_STATE" ]; then
        while IFS= read -r _gst_line || [ -n "$_gst_line" ]; do
            [ -n "$_gst_line" ] || continue
            printf '  %s\n' "$_gst_line"
        done < "$GUARD_STATE"
    fi
    echo "  Root managers installed:"
    _gs_list="$(detect_root_managers)"
    if [ -n "$_gs_list" ]; then
        printf '%s\n' "$_gs_list" | sed 's/^/    /'
    else
        echo "    (none detected)"
    fi
    echo "  Protected processes: $(harden_module_processes 2>/dev/null | tail -1)"
    echo "  Interval: $(config_value "$GUARD_INTERVAL_FILE" "60")s"
    return 0
}

guard_run() {
    ensure_layout 2>/dev/null || true
    ensure_default_config 2>/dev/null || true
    if pidfile_is_running "$GUARD_PID_FILE"; then
        echo "- Guard already running"
        return 0
    fi

    GUARD_PID=$$
    write_pidfile "$GUARD_PID_FILE" "$GUARD_PID"
    trap 'guard_stop; exit 0' INT TERM

    guard_log "guard started (pid $GUARD_PID)"
    guard_apply

    _gr_tick=0
    while :; do
        _gr_interval="$(config_value "$GUARD_INTERVAL_FILE" "60")"
        case "$_gr_interval" in ''|*[!0-9]*) _gr_interval=60 ;; esac
        [ "$_gr_interval" -ge 15 ] || _gr_interval=15
        sleep "$_gr_interval"

        _gr_tick=$((_gr_tick + 1))
        if [ "$_gr_tick" -ge 10 ]; then
            _gr_tick=0
            guard_apply
        else
            _gr_protected="$(harden_module_processes)"
            write_guard_state "active" \
                "$(cat "$ROOT_MANAGER_FILE" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')" \
                "$(grep -m1 '^whitelisted=' "$GUARD_STATE" 2>/dev/null | sed 's/^whitelisted=//')" \
                "$_gr_protected"
        fi
    done
}

# Only act when executed directly. Sourcing this file (a test harness, or the
# CLI one day) must not silently start a daemon.
case "$0" in
    *guard.sh) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

case "$1" in
    ""|run|start)
        guard_run
        ;;
    once|apply)
        ensure_layout 2>/dev/null || true
        guard_apply
        ;;
    detect|list)
        detect_root_managers
        ;;
    status)
        guard_status
        ;;
    stop)
        guard_stop
        echo "- Guard stopped"
        ;;
    *)
        echo "usage: guard.sh [run|once|detect|status|stop]"
        exit 1
        ;;
esac
