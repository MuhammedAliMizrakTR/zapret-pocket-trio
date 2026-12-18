#!/system/bin/sh
# ============================================================================
#  zapret Pocket Trio — watchdog.sh  (v75)
#
#  Background health supervision + network-change reaction.
#
#  Every tick it answers three questions, in this order (cheapest first):
#
#    1. "Is the engine still alive?"      nfqws/nfqws2 + dnscrypt-proxy PIDs.
#    2. "Is plain internet still up?"     connectivitycheck.gstatic.com/204.
#    3. "Is the bypass still working?"    TCP/TLS probes to sites blocked in TR
#                                         plus one UDP:53 probe through the
#                                         DNSCrypt redirect.
#
#  It also fingerprints the active network (route + addresses). A change (Wi-Fi
#  ↔ mobile data, new AP, VPN up/down) re-runs the full test after a short
#  settle delay, which is when most "internet broke after switching networks"
#  reports happen: the old conntrack entries and NFQUEUE rules no longer match,
#  so the payload has to be re-armed.
#
#  Recovery policy (all configurable, see ensure_default_config):
#    health-autorestart=1  restart the payload after N consecutive failures
#    auto-optimize=1       if restarts do not help, run the strategy autopilot
#    network-watch=1       react to network changes
#
#  The watchdog only ever restarts the *payload* (zapret + dnscrypt); it never
#  restarts or kills the supervisors (itself, guard.sh), which is what makes it
#  safe to run from inside the same process tree it protects.
#
#  Usage: watchdog.sh [run|once|status|stop|start]
# ============================================================================

MODPATH="${MODPATH:-/data/adb/modules/zapret}"
COMMON_FILE="${COMMON_FILE:-$MODPATH/common.sh}"
# shellcheck disable=SC1090
. "$COMMON_FILE"

CORE_DIR="${CORE_DIR:-$MODPATH/core}"

HEALTH_ENABLE_FILE="$CONFIG_DIR/health-monitor"
HEALTH_INTERVAL_FILE="$CONFIG_DIR/health-interval"
HEALTH_AUTORESTART_FILE="$CONFIG_DIR/health-autorestart"
HEALTH_THRESHOLD_FILE="$CONFIG_DIR/health-fail-threshold"
NETWORK_WATCH_FILE="$CONFIG_DIR/network-watch"
AUTO_OPTIMIZE_FILE="$CONFIG_DIR/auto-optimize"
TARGETS_FILE="${TARGETS_FILE:-$CONFIG_DIR/targets.txt}"
HEALTH_STATE="$STATE_DIR/health"
HEALTH_FAILS_FILE="$STATE_DIR/health-fails"
HEALTH_LAST_RESTART_FILE="$STATE_DIR/health-last-restart"
NET_FP_FILE="$STATE_DIR/network-fingerprint"
WATCHDOG_LOG="$RUN_DIR/watchdog.log"
SETTLE_SECONDS=8

watchdog_log() {
    _wl_ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    mkdir -p "$RUN_DIR" 2>/dev/null
    if [ -f "$WATCHDOG_LOG" ] && [ "$(wc -c < "$WATCHDOG_LOG" 2>/dev/null | tr -d ' ')" -gt 262144 ] 2>/dev/null; then
        mv -f "$WATCHDOG_LOG" "$WATCHDOG_LOG.old" 2>/dev/null
    fi
    printf '[%s] %s\n' "${_wl_ts:-?}" "$*" >> "$WATCHDOG_LOG" 2>/dev/null
    [ "${WATCHDOG_VERBOSE:-0}" = "1" ] && printf '%s\n' "$*"
    return 0
}

ensure_targets_file() {
    mkdir -p "$CONFIG_DIR" 2>/dev/null
    if [ ! -s "$TARGETS_FILE" ] && [ -f "$CORE_DIR/targets-tr.txt" ]; then
        cp -af "$CORE_DIR/targets-tr.txt" "$TARGETS_FILE" 2>/dev/null || true
    fi
}

health_interval() {
    _hi="$(config_value "$HEALTH_INTERVAL_FILE" "90")"
    case "$_hi" in ''|*[!0-9]*) _hi=90 ;; esac
    [ "$_hi" -ge 30 ] || _hi=30
    printf '%s\n' "$_hi"
}

fail_threshold() {
    _ft="$(config_value "$HEALTH_THRESHOLD_FILE" "2")"
    case "$_ft" in ''|*[!0-9]*) _ft=2 ;; esac
    [ "$_ft" -ge 1 ] || _ft=1
    printf '%s\n' "$_ft"
}

# ---------------------------------------------------------------------------
# Probes
# ---------------------------------------------------------------------------

# HTTP(S) probe. Prints "<code> <seconds>"; code 000 means "no answer".
http_probe() {
    _hp_url="$1"
    _hp_code="$("$HEALTH_CURL" -sS -m 8 -o /dev/null -w '%{http_code}' -- "$_hp_url" 2>/dev/null)"
    _hp_time="$("$HEALTH_CURL" -sS -m 1 -o /dev/null -w '%{time_total}' -- "$_hp_url" 2>/dev/null)"
    case "$_hp_code" in
        ''|*[!0-9]*) _hp_code=000 ;;
    esac
    printf '%s %s\n' "$_hp_code" "${_hp_time:-0}"
}

is_reachable_code() {
    case "$1" in
        000|''|5??) return 1 ;;
        *) return 0 ;;
    esac
}

# UDP:53 probe through the DNSCrypt DNAT (127.0.0.1:DNSCRYPT_PORT).
# Returns 0 = answered, 1 = no answer, 2 = probe not possible (no nc).
dns_udp_probe() {
    command -v nc >/dev/null 2>&1 || return 2
    # A minimal DNS query for example.com A (ID 0x1234, RD=1).
    _dup_resp="$(
        printf '%b' '\022\064\001\000\000\001\000\000\000\000\000\000\007example\003com\000\000\001\000\001' \
            | nc -u -w 3 127.0.0.1 "$DNSCRYPT_PORT" 2>/dev/null | wc -c | tr -d ' '
    )"
    case "${_dup_resp:-0}" in
        ''|*[!0-9]*) return 2 ;;
    esac
    [ "${_dup_resp:-0}" -ge 12 ]
}

# Network fingerprint: stable for one network, changes when the network changes.
network_fingerprint() {
    {
        ip route show default 2>/dev/null
        ip -o -4 addr show up 2>/dev/null
        cat /proc/net/route 2>/dev/null
    } | tr -s ' ' | cksum 2>/dev/null | cut -d' ' -f1
}

network_kind() {
    _nk_routes="$(ip route show default 2>/dev/null; cat /proc/net/route 2>/dev/null)"
    case "$_nk_routes" in
        *wlan*|*wifi*) printf '%s\n' wifi; return 0 ;;
        *rmnet*|*ccmni*|*pdp*|*wwan*) printf '%s\n' mobile; return 0 ;;
    esac
    printf '%s\n' unknown
}

network_interface_name() {
    ip route show default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1
}

# ---------------------------------------------------------------------------
# One health pass. Writes $HEALTH_STATE, prints "healthy" or "unhealthy".
# Never restarts anything — that is the loop's job.
# ---------------------------------------------------------------------------
CHECK_PROCS="fail"
CHECK_DNS="fail"
CHECK_TCP_OK=0
CHECK_TCP_TOTAL=0
CHECK_UDP="skip"
CHECK_TG="disabled"
CHECK_FAILED_HOSTS=""

# run_health_check [full|fast]
#
#   full — processes + internet baseline + blocked-site TCP probes + UDP.
#   fast — processes + internet baseline only.
#
# Blocked-site probes are five TLS handshakes, which is not something to repeat
# every couple of minutes on a phone: the loop runs a full pass every
# `health-deep-every` ticks (default 3) and on every network change, and keeps
# the last measured TCP result in between.
run_health_check() {
    _rhc_mode="${1:-full}"
    ensure_targets_file
    mkdir -p "$STATE_DIR" 2>/dev/null

    _rhc_prev_tcp="$(grep -m1 '^tcp=' "$HEALTH_STATE" 2>/dev/null | sed 's/^tcp=//')"
    _rhc_prev_failed="$(grep -m1 '^failed=' "$HEALTH_STATE" 2>/dev/null | sed 's/^failed=//')"
    _rhc_prev_tcp_time="$(grep -m1 '^tcp-time=' "$HEALTH_STATE" 2>/dev/null | sed 's/^tcp-time=//')"

    HEALTH_CURL="$(resolve_downloader 2>/dev/null)"
    if [ -z "$HEALTH_CURL" ]; then
        HEALTH_CURL="$(resolve_wget 2>/dev/null || true)"
    fi

    # 1. Processes
    _rhc_nfqws=0
    nfqws_is_running && _rhc_nfqws=1
    _rhc_dnscrypt=0
    dnscrypt_is_running && _rhc_dnscrypt=1
    if [ "$_rhc_nfqws" = "1" ] && [ "$_rhc_dnscrypt" = "1" ]; then
        CHECK_PROCS="ok"
    else
        CHECK_PROCS="fail"
    fi

    # Telegram bypass proxy (separate long-lived process, optional feature)
    if config_enabled "$TELEGRAM_BYPASS_FILE" "0"; then
        if tg_ws_proxy_running; then
            CHECK_TG="ok"
        else
            CHECK_TG="fail"
        fi
    fi

    # 2/3. Network probes
    if [ -n "$HEALTH_CURL" ]; then
        while IFS= read -r _rhc_line || [ -n "$_rhc_line" ]; do
            _rhc_line="$(printf '%s' "$_rhc_line" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            [ -n "$_rhc_line" ] || continue
            case "$_rhc_line" in \#*) continue ;; esac

            _rhc_type="${_rhc_line%%|*}"
            _rhc_rest="${_rhc_line#*|}"
            _rhc_host="${_rhc_rest%%|*}"
            _rhc_label="${_rhc_rest#*|}"
            [ "$_rhc_label" = "$_rhc_rest" ] && _rhc_label="$_rhc_host"

            case "$_rhc_type" in
                url|https)
                    if [ "$_rhc_type" = "https" ] && [ "$_rhc_mode" != "full" ]; then
                        continue
                    fi
                    if [ "$_rhc_type" = "url" ]; then
                        _rhc_url="$_rhc_host"
                    else
                        _rhc_url="https://$_rhc_host"
                    fi
                    _rhc_probe="$(http_probe "$_rhc_url")"
                    _rhc_code="${_rhc_probe%% *}"
                    if [ "$_rhc_type" = "url" ]; then
                        # Baseline: only "internet works at all" matters here.
                        if is_reachable_code "$_rhc_code"; then
                            CHECK_DNS="ok"
                        else
                            CHECK_DNS="fail"
                        fi
                    else
                        CHECK_TCP_TOTAL=$((CHECK_TCP_TOTAL + 1))
                        if is_reachable_code "$_rhc_code"; then
                            CHECK_TCP_OK=$((CHECK_TCP_OK + 1))
                        else
                            CHECK_FAILED_HOSTS="$CHECK_FAILED_HOSTS,$_rhc_label"
                        fi
                    fi
                    ;;
                udp-dns)
                    dns_udp_probe
                    case "$?" in
                        0) CHECK_UDP="ok" ;;
                        2) CHECK_UDP="skip" ;;
                        *) CHECK_UDP="fail" ;;
                    esac
                    ;;
            esac
        done < "$TARGETS_FILE"
    else
        # No curl/wget at all: fall back to pure-DNS reachability.
        if dns_udp_probe; then
            CHECK_DNS="ok"
            CHECK_UDP="ok"
        fi
    fi

    _rhc_status="healthy"
    if [ "$_rhc_mode" = "full" ]; then
        # Bypass is broken when the internet is up but every blocked target fails.
        if [ "$CHECK_DNS" = "ok" ] && [ "$CHECK_TCP_TOTAL" -gt 0 ] && [ "$CHECK_TCP_OK" -eq 0 ]; then
            _rhc_status="unhealthy"
        fi
        _rhc_tcp_field="$CHECK_TCP_OK/$CHECK_TCP_TOTAL"
        _rhc_tcp_time="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        CHECK_FAILED_HOSTS="$(printf '%s' "$CHECK_FAILED_HOSTS" | sed 's/^,//')"
        _rhc_failed_field="${CHECK_FAILED_HOSTS:-none}"
    else
        # Fast pass: carry the last measured TCP result forward.
        _rhc_tcp_field="${_rhc_prev_tcp:--}"
        _rhc_tcp_time="${_rhc_prev_tcp_time:--}"
        _rhc_failed_field="${_rhc_prev_failed:-none}"
        # ...but a *total* loss of internet is still a failure.
        if [ "$CHECK_DNS" = "fail" ]; then
            _rhc_status="unhealthy"
        fi
    fi
    # Engine or DNS proxy gone is always a failure.
    if [ "$CHECK_PROCS" = "fail" ]; then
        _rhc_status="unhealthy"
    fi

    {
        printf 'time=%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        printf 'status=%s\n' "$_rhc_status"
        printf 'procs=%s\n' "$CHECK_PROCS"
        printf 'internet=%s\n' "$CHECK_DNS"
        printf 'tcp=%s\n' "$_rhc_tcp_field"
        printf 'tcp-time=%s\n' "$_rhc_tcp_time"
        printf 'udp=%s\n' "$CHECK_UDP"
        printf 'mode=%s\n' "$_rhc_mode"
        printf 'failed=%s\n' "$_rhc_failed_field"
        printf 'tg-proxy=%s\n' "$CHECK_TG"
        printf 'network=%s\n' "$(network_kind)"
        printf 'iface=%s\n' "$(network_interface_name)"
        printf 'fingerprint=%s\n' "$(network_fingerprint)"
        printf 'fails=%s\n' "$(cat "$HEALTH_FAILS_FILE" 2>/dev/null || echo 0)"
        printf 'last-restart=%s\n' "$(_hrc_last_restart)"
        if [ -f "$STATE_DIR/health-action" ]; then
            printf 'action=%s\n' "$(cat "$STATE_DIR/health-action" 2>/dev/null)"
        else
            printf 'action=none\n'
        fi
        printf 'pid=%s\n' "${WATCHDOG_PID:-0}"
    } > "$HEALTH_STATE.tmp" 2>/dev/null && mv -f "$HEALTH_STATE.tmp" "$HEALTH_STATE" 2>/dev/null

    watchdog_log "check(${_rhc_mode}): status=$_rhc_status procs=$CHECK_PROCS internet=$CHECK_DNS tcp=$_rhc_tcp_field udp=$CHECK_UDP tg=$CHECK_TG net=$(network_kind)${_rhc_failed_field:+ failed=$_rhc_failed_field}"
    printf '%s\n' "$_rhc_status"
    [ "$_rhc_status" = "healthy" ]
}

_hrc_last_restart() {
    _lr_raw="$(cat "$HEALTH_LAST_RESTART_FILE" 2>/dev/null)"
    [ -n "$_lr_raw" ] || { printf '%s\n' none; return 0; }
    printf '%s\n' "${_lr_raw#*|}"
}

set_health_action() {
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '%s\n' "$1" > "$STATE_DIR/health-action" 2>/dev/null
    return 0
}

record_restart() {
    mkdir -p "$STATE_DIR" 2>/dev/null
    # "<epoch>|<human readable>" — epoch makes the cooldown arithmetic portable
    # (toybox `date -d` cannot always parse a formatted timestamp back).
    printf '%s|%s\n' "$(date +%s 2>/dev/null)" "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
        > "$HEALTH_LAST_RESTART_FILE" 2>/dev/null
    return 0
}

restart_allowed() {
    [ "$(config_value "$HEALTH_AUTORESTART_FILE" "1")" = "1" ] || return 1
    _ra_raw="$(cat "$HEALTH_LAST_RESTART_FILE" 2>/dev/null)"
    [ -n "$_ra_raw" ] || return 0
    # Never restart the payload more than once a minute.
    _ra_then="${_ra_raw%%|*}"
    case "$_ra_then" in ''|*[!0-9]*) return 0 ;; esac
    _ra_now="$(date +%s 2>/dev/null)"
    case "$_ra_now" in ''|*[!0-9]*) return 0 ;; esac
    [ $((_ra_now - _ra_then)) -ge 60 ]
}

trigger_autopilot() {
    [ "$(config_value "$AUTO_OPTIMIZE_FILE" "1")" = "1" ] || return 0
    [ -f "$CORE_DIR/autopilot.sh" ] || return 0
    pidfile_is_running "$AUTOPILOT_PID_FILE" && return 0
    watchdog_log "restarts did not restore the bypass — handing over to autopilot"
    set_health_action "optimizing"
    spawn_detached "sh '$CORE_DIR/autopilot.sh' start --quick" >/dev/null 2>&1 || true
    return 0
}

# The Telegram proxy is optional and independent of the DPI payload: it can die
# on its own (Termux python updated, WebUI closed early) and nobody notices.
heal_tg_proxy() {
    config_enabled "$TELEGRAM_BYPASS_FILE" "0" || return 0
    tg_ws_proxy_running && return 0
    watchdog_log "tg-ws-proxy enabled but not running — restarting it"
    start_tg_ws_proxy >/dev/null 2>&1 || watchdog_log "tg-ws-proxy restart failed"
    return 0
}

# An optimisation run stops the payload on purpose (the tester restarts it
# afterwards). Judging health during that window would "self-heal" the test to
# death, so stand down until it finishes.
autopilot_owns_stack() {
    pidfile_is_running "$AUTOPILOT_PID_FILE" && return 0
    pgrep -f "$MODPATH/system/bin/zapret test" >/dev/null 2>&1 && return 0
    return 1
}

watchdog_once() {
    _wo_mode="${1:-full}"
    heal_tg_proxy
    if autopilot_owns_stack; then
        set_health_action "autopilot-active"
        watchdog_log "autopilot/test in progress — health verdict deferred"
        return 0
    fi
    _wo_status="$(run_health_check "$_wo_mode")"
    _wo_fails="$(cat "$HEALTH_FAILS_FILE" 2>/dev/null || echo 0)"
    case "$_wo_fails" in ''|*[!0-9]*) _wo_fails=0 ;; esac

    if [ "$_wo_status" = "healthy" ]; then
        printf '%s\n' "0" > "$HEALTH_FAILS_FILE" 2>/dev/null
        set_health_action "none"
        return 0
    fi

    _wo_fails=$((_wo_fails + 1))
    printf '%s\n' "$_wo_fails" > "$HEALTH_FAILS_FILE" 2>/dev/null

    if [ "$_wo_fails" -ge "$(fail_threshold)" ]; then
        if restart_allowed; then
            watchdog_log "unhealthy x$_wo_fails — restarting payload"
            set_health_action "restart"
            record_restart
            restart_payload >/dev/null 2>&1 || watchdog_log "payload restart failed"
            printf '%s\n' "0" > "$HEALTH_FAILS_FILE" 2>/dev/null
        elif [ "$_wo_fails" -ge $(( $(fail_threshold) * 3 )) ]; then
            trigger_autopilot
            printf '%s\n' "0" > "$HEALTH_FAILS_FILE" 2>/dev/null
        fi
    fi
    return 1
}

watchdog_run() {
    ensure_layout 2>/dev/null || true
    ensure_default_config 2>/dev/null || true

    printf '%s\n' "$$" > "$WATCHDOG_PID_FILE" 2>/dev/null
    WATCHDOG_PID=$$
    trap 'remove_pidfile "$WATCHDOG_PID_FILE"; exit 0' INT TERM

    watchdog_log "watchdog started (pid $$)"
    set_health_action "starting"

    # Give the payload time to come up before the first verdict.
    sleep 20
    wait_for_internet 2>/dev/null || true

    printf '%s\n' "$(network_fingerprint)" > "$NET_FP_FILE" 2>/dev/null
    watchdog_once full >/dev/null 2>&1 || true

    _wr_tick=0
    while :; do
        _wr_interval="$(health_interval)"
        sleep "$_wr_interval"
        _wr_tick=$((_wr_tick + 1))
        _wr_deep_every="$(config_value "$CONFIG_DIR/health-deep-every" "3")"
        case "$_wr_deep_every" in ''|*[!0-9]*) _wr_deep_every=3 ;; esac
        [ "$_wr_deep_every" -ge 1 ] || _wr_deep_every=1
        if [ $((_wr_tick % _wr_deep_every)) -eq 0 ]; then
            _wr_mode="full"
        else
            _wr_mode="fast"
        fi

        # Network changed under us? Re-arm after the link settles.
        if [ "$(config_value "$NETWORK_WATCH_FILE" "1")" = "1" ]; then
            _wr_fp="$(network_fingerprint)"
            _wr_prev="$(cat "$NET_FP_FILE" 2>/dev/null)"
            if [ -n "$_wr_fp" ] && [ "$_wr_fp" != "$_wr_prev" ]; then
                watchdog_log "network change detected ($_wr_prev -> $_wr_fp), waiting ${SETTLE_SECONDS}s"
                set_health_action "network-change"
                printf '%s\n' "$_wr_fp" > "$NET_FP_FILE" 2>/dev/null
                sleep "$SETTLE_SECONDS"
                wait_for_internet 2>/dev/null || true
                if ! watchdog_once full >/dev/null 2>&1; then
                    if restart_allowed; then
                        watchdog_log "bypass did not recover after network change — restarting payload"
                        set_health_action "restart"
                        record_restart
                        restart_payload >/dev/null 2>&1 || true
                        printf '%s\n' "0" > "$HEALTH_FAILS_FILE" 2>/dev/null
                    fi
                fi
                continue
            fi
        fi

        watchdog_once "$_wr_mode" >/dev/null 2>&1 || true
    done
}

watchdog_status() {
    echo "Health watchdog"
    if pidfile_is_running "$WATCHDOG_PID_FILE"; then
        echo "  Daemon: running (pid $(pidfile_get "$WATCHDOG_PID_FILE" 2>/dev/null))"
    else
        echo "  Daemon: stopped"
    fi
    if [ -f "$HEALTH_STATE" ]; then
        while IFS= read -r _wst_line || [ -n "$_wst_line" ]; do
            [ -n "$_wst_line" ] || continue
            printf '  %s\n' "$_wst_line"
        done < "$HEALTH_STATE"
    else
        echo "  No health data yet (run: watchdog.sh once)"
    fi
    echo "  Interval: $(health_interval)s   Autorestart: $(config_value "$HEALTH_AUTORESTART_FILE" "1")   Network watch: $(config_value "$NETWORK_WATCH_FILE" "1")"
    return 0
}

# Only act when executed directly (see guard.sh for the rationale).
case "$0" in
    *watchdog.sh) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

case "$1" in
    ""|run|start)
        ensure_default_config 2>/dev/null || true
        watchdog_run
        ;;
    once|check)
        ensure_default_config 2>/dev/null || true
        run_health_check
        ;;
    status)
        watchdog_status
        ;;
    stop)
        terminate_pidfile_gracefully "$WATCHDOG_PID_FILE"
        pkill -TERM -f "$MODPATH/core/watchdog.sh" >/dev/null 2>&1 || true
        set_health_action "stopped"
        echo "- Watchdog stopped"
        ;;
    *)
        echo "usage: watchdog.sh [run|once|status|stop]"
        exit 1
        ;;
esac
