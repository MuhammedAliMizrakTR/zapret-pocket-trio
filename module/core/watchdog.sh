#!/system/bin/sh
# ============================================================================
#  zapret Pocket Trio — watchdog.sh  (v76)
#
#  Health supervision, network awareness and intentional suspension.
#
#  Two very different timescales live here:
#
#   * CRITICAL loop (every ~5s, essentially free): is the payload alive, is a
#     VPN up, are we on an open/captive Wi-Fi, did the transport just change?
#     This is what makes "VPN on -> zapret stops" feel instant and what makes
#     an unrequested death recover in one tick instead of one interval.
#
#   * HEALTH loop (every health-interval, default 90s): processes, resolver,
#     blocked-site probes. Deep (TLS to blocked sites) and fast (baseline
#     only) passes alternate so the radio is not hammered.
#
#  Three states decide what happens, and they are deliberately separate:
#
#     desired-state   what the USER wants (running/stopped). Never overridden.
#     pause           a CONDITION that suspends the payload (vpn / open-wifi /
#                     portal). Clears itself; the payload then comes back on
#                     its own, immediately.
#     health          the observed reality (alive? resolving? bypassing?).
#
#  Usage: watchdog.sh [run|once|status|stop|state]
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

CORE_DIR="${CORE_DIR:-$MODPATH/core}"

HEALTH_ENABLE_FILE="$CONFIG_DIR/health-monitor"
HEALTH_INTERVAL_FILE="$CONFIG_DIR/health-interval"
HEALTH_AUTORESTART_FILE="$CONFIG_DIR/health-autorestart"
HEALTH_THRESHOLD_FILE="$CONFIG_DIR/health-fail-threshold"
NETWORK_WATCH_FILE="$CONFIG_DIR/network-watch"
AUTO_OPTIMIZE_FILE="$CONFIG_DIR/auto-optimize"
PAUSE_VPN_FILE="$CONFIG_DIR/pause-vpn"
PAUSE_OPEN_WIFI_FILE="$CONFIG_DIR/pause-open-wifi"
PAUSE_PORTAL_FILE="$CONFIG_DIR/pause-captive-portal"
PAUSE_POLL_FILE="$CONFIG_DIR/pause-poll"
RECOVERY_POLL_FILE="$CONFIG_DIR/recovery-poll"
OPEN_WIFI_SSIDS_FILE="$CONFIG_DIR/open-wifi-ssids"
TARGETS_FILE="${TARGETS_FILE:-$CONFIG_DIR/targets.txt}"
HEALTH_STATE="$STATE_DIR/health"
HEALTH_FAILS_FILE="$STATE_DIR/health-fails"
HEALTH_LAST_RESTART_FILE="$STATE_DIR/health-last-restart"
NET_FP_FILE="$STATE_DIR/network-fingerprint"
PROBED_FP_FILE="$STATE_DIR/probed-fingerprint"
NET_KIND_FILE="$STATE_DIR/network-kind"
WATCHDOG_LOG="$RUN_DIR/watchdog.log"

CRITICAL_POLL=5
SETTLE_SECONDS=4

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

num_or() {
    case "$1" in ''|*[!0-9]*) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}

health_interval()  { num_or "$(config_value "$HEALTH_INTERVAL_FILE" "90")" 90; }
fail_threshold()   { num_or "$(config_value "$HEALTH_THRESHOLD_FILE" "2")" 2; }
pause_poll()       { num_or "$(config_value "$PAUSE_POLL_FILE" "5")" 5; }
recovery_poll()    { num_or "$(config_value "$RECOVERY_POLL_FILE" "10")" 10; }

# ---------------------------------------------------------------------------
# Network awareness (all cheap: no dumpsys in the critical path)
# ---------------------------------------------------------------------------

default_iface() {
    ip route show default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1
}

# wifi | mobile | vpn | ethernet | unknown
transport_kind() {
    _tk_dev="$(default_iface)"
    case "$_tk_dev" in
        tun*|tap*|ppp*|wg*|utun*|ipsec*) printf '%s\n' vpn; return 0 ;;
        wlan*|wifi*|swlan*)             printf '%s\n' wifi; return 0 ;;
        rmnet*|ccmni*|pdp*|wwan*|seth*) printf '%s\n' mobile; return 0 ;;
        eth*|usb*|rndis*)               printf '%s\n' ethernet; return 0 ;;
    esac
    # No default route yet (link coming up) — fall back to what exists.
    if ip link show up 2>/dev/null | grep -qE ': *(tun|tap|ppp|wg|utun)[0-9]'; then
        printf '%s\n' vpn
    elif ip link show up 2>/dev/null | grep -qE ': *(wlan|wifi)[0-9]'; then
        printf '%s\n' wifi
    elif grep -qE '^\s*(rmnet|ccmni|pdp|wwan)' /proc/net/dev 2>/dev/null; then
        printf '%s\n' mobile
    else
        printf '%s\n' unknown
    fi
}

# A VPN exists as soon as a tunnel interface is up — /proc/net/dev is the
# cheapest reliable source and it does not require a dumpsys round-trip.
vpn_active() {
    grep -qE '^[[:space:]]*(tun|tap|ppp|wg|utun|ipsec)[0-9]+' /proc/net/dev 2>/dev/null && return 0
    ip link show up 2>/dev/null | grep -qE ': *(tun|tap|ppp|wg|utun|ipsec)[0-9]' && return 0
    ip route show default 2>/dev/null | grep -qE 'dev (tun|tap|ppp|wg|utun)' && return 0
    return 1
}

wifi_ssid() {
    _ws_ssid="$(cmd wifi status 2>/dev/null | sed -n 's/.*SSID: *"\([^"]*\)".*/\1/p' | head -1)"
    [ -n "$_ws_ssid" ] || _ws_ssid="$(dumpsys wifi 2>/dev/null | sed -n 's/.*SSID: *"\([^"]*\)".*/\1/p' | head -1)"
    printf '%s\n' "$_ws_ssid"
}

# ---------------------------------------------------------------------------
# Wi-Fi security — by PROTOCOL, not by name
#
#   open        NONE            (no key management at all)
#   owe         Enhanced Open   (OWE — encrypted but no password, no login)
#   enterprise  WPA2/WPA3-Enterprise (EAP / 802.1X)
#   secured     PSK / SAE       (WPA/WPA2/WPA3-Personal)
#   unknown     the ROM would not tell us
#
# Open, Enhanced Open and Enterprise networks are the three cases where the
# stack has to step aside by default: they are either somebody else's network or
# they have their own authentication in front of the internet. Personal (PSK /
# SAE) networks are the normal case, so zapret stays on there.
#
# The classification is only ever a hint: config/wifi-keep always wins, and
# config/open-wifi-ssids forces a suspension regardless of the protocol (the
# reliable escape hatch on ROMs where the dump hides the key management).
# ---------------------------------------------------------------------------

# All key-management-ish lines of the CURRENT network's configuration block.
wifi_keymgmt_line() {
    _wk_ssid="$1"
    _wk_dump="$2"
    [ -n "$_wk_dump" ] || return 0
    printf '%s\n' "$_wk_dump" \
        | grep -m3 -A 40 -F "SSID: \"$_wk_ssid\"" 2>/dev/null \
        | grep -iE 'allowedKeyManagement|keymgmt|key_mgmt' 2>/dev/null \
        | head -1
}

# Scan-result capabilities of that SSID ("[WPA2-PSK-CCMP][ESS]", "[OWE]", …).
# Used when the configuration block does not carry a key-management line —
# which is the norm on Android 12+ for the connected network.
wifi_capabilities_line() {
    _wc_ssid="$1"
    _wc_dump="$2"
    [ -n "$_wc_dump" ] || return 0
    printf '%s\n' "$_wc_dump" \
        | grep -m1 -A 8 -F "SSID: \"$_wc_ssid\"" 2>/dev/null \
        | grep -im1 'capabilities' 2>/dev/null
}

# stdin: whatever the two helpers above produced -> one class on stdout.
# Word-boundary matches matter: "ALLOWEDKEYMANAGEMENT" contains "OWE" and
# "POWER" would too, so a naive substring test misclassifies every network.
wifi_classify() {
    _wc_all="$(tr '[:lower:]' '[:upper:]' | tr -s ' \t' ' ')"
    [ -n "$_wc_all" ] || { printf '%s\n' unknown; return 0; }

    # Order matters: OWE and Enterprise also carry WPA-ish tokens on some ROMs,
    # and WPA3-Enterprise transition mode can list SAE next to EAP.
    if printf '%s\n' "$_wc_all" | grep -qwE 'OWE' \
        || printf '%s\n' "$_wc_all" | grep -qE 'ENHANCED[ _]?OPEN'; then
        printf '%s\n' owe; return 0
    fi
    if printf '%s\n' "$_wc_all" | grep -qE 'ENTERPRISE|802[._]?1X|SUITE_B|RSN-EAP|WPA-EAP' \
        || printf '%s\n' "$_wc_all" | grep -qwE 'EAP'; then
        printf '%s\n' enterprise; return 0
    fi
    if printf '%s\n' "$_wc_all" | grep -qwE 'NONE'; then
        printf '%s\n' open; return 0
    fi
    if printf '%s\n' "$_wc_all" | grep -qE 'PSK|SAE|WPA|RSN'; then
        printf '%s\n' secured; return 0
    fi
    # Scan-result capabilities of an unsecured network are left with nothing but
    # [ESS]/[WPS]/[IBSS] — that is exactly what "no key management" looks like.
    case "$_wc_all" in
        *CAPABILITIES*) printf '%s\n' open; return 0 ;;
    esac
    printf '%s\n' unknown
}

# open | owe | enterprise | secured | unknown
wifi_security() {
    _wsec_ssid="$(wifi_ssid_cached)"
    if [ -z "$_wsec_ssid" ]; then
        printf '%s\n' unknown
        return 0
    fi

    # ONE dumpsys per verdict (the caller caches it for CACHE_TTL seconds), and
    # only the handful of lines around our SSID is kept: the full dump is
    # hundreds of KB and has no business sitting in a shell variable or on disk.
    _wsec_dump="$(dumpsys wifi 2>/dev/null | grep -m4 -A 10 -F "SSID: \"$_wsec_ssid\"" 2>/dev/null | head -44)"

    _wsec_km="$(wifi_keymgmt_line "$_wsec_ssid" "$_wsec_dump")"
    if [ -n "$_wsec_km" ]; then
        printf '%s\n' "$_wsec_km" | wifi_classify
        return 0
    fi

    _wsec_caps="$(wifi_capabilities_line "$_wsec_ssid" "$_wsec_dump")"
    if [ -n "$_wsec_caps" ]; then
        printf '%s\n' "$_wsec_caps" | wifi_classify
        return 0
    fi

    printf '%s\n' unknown
}

# Does the current SSID match one of the entries of a list file?
# $1 = file, $2 = ssid, case-insensitive substring, '#' comments, blank lines ok.
ssid_list_match() {
    _slm_file="$1"
    _slm_ssid="$2"
    [ -n "$_slm_ssid" ] || return 1
    [ -f "$_slm_file" ] || return 1
    _slm_lc="$(printf '%s' "$_slm_ssid" | tr '[:upper:]' '[:lower:]')"
    while IFS= read -r _slm_line || [ -n "$_slm_line" ]; do
        _slm_line="$(printf '%s' "$_slm_line" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "$_slm_line" ] || continue
        case "$_slm_line" in \#*) continue ;; esac
        _slm_pat="$(printf '%s' "$_slm_line" | tr '[:upper:]' '[:lower:]')"
        case "$_slm_lc" in
            *"$_slm_pat"*) return 0 ;;
        esac
    done < "$_slm_file"
    return 1
}

# Captive portal probe: Android itself asks for this URL and expects a bare 204.
# 0 = portal likely, 1 = clear, 2 = cannot tell (no network/tool).
captive_portal_probe() {
    [ -n "$NET_CURL" ] || return 2
    _cpa_code="$("$NET_CURL" -sS -m 6 -o /dev/null -w '%{http_code}' -- \
        "http://connectivitycheck.gstatic.com/generate_204" 2>/dev/null)"
    case "$_cpa_code" in
        ''|*[!0-9]*|000) return 2 ;;
        204) return 1 ;;
        511) return 0 ;;
        2*|3*|4*) return 0 ;;
        *) return 2 ;;
    esac
}

# The critical tick runs every few seconds; dumpsys wifi and HTTP probes are far
# too expensive for that. Both verdicts are cached for CACHE_TTL seconds and
# keyed by the network fingerprint.
CACHE_TTL=45

cache_get() {
    _cg_name="$1"
    _cg_file="$STATE_DIR/cache-$_cg_name"
    [ -f "$_cg_file" ] || return 1
    _cg_line="$(cat "$_cg_file" 2>/dev/null)"
    _cg_fp="${_cg_line%%|*}"
    _cg_rest="${_cg_line#*|}"
    _cg_val="${_cg_rest%%|*}"
    _cg_ts="${_cg_rest#*|}"
    case "$_cg_ts" in ''|*[!0-9]*) return 1 ;; esac
    _cg_now="$(date +%s 2>/dev/null)"
    case "$_cg_now" in ''|*[!0-9]*) return 1 ;; esac
    [ $((_cg_now - _cg_ts)) -le "$CACHE_TTL" ] || return 1
    [ "$_cg_fp" = "$(network_fingerprint)" ] || return 1
    printf '%s\n' "$_cg_val"
    return 0
}

cache_put() {
    _cp_name="$1"
    _cp_val="$2"
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '%s|%s|%s\n' "$(network_fingerprint)" "$_cp_val" "$(date +%s 2>/dev/null)" \
        > "$STATE_DIR/cache-$_cp_name" 2>/dev/null
    return 0
}

# `cmd wifi status` is a binder round-trip; the critical tick must not pay for it
# every 5 seconds. Cached for 10s and keyed by the network fingerprint, so a
# network change is never served from the cache.
SSID_TTL=10

wifi_ssid_cached() {
    _wsc_cache="$STATE_DIR/cache-ssid"
    if [ -f "$_wsc_cache" ]; then
        _wsc_line="$(cat "$_wsc_cache" 2>/dev/null)"
        _wsc_fp="${_wsc_line%%|*}"
        _wsc_rest="${_wsc_line#*|}"
        _wsc_ssid="${_wsc_rest%%|*}"
        _wsc_ts="${_wsc_rest#*|}"
        _wsc_now="$(date +%s 2>/dev/null)"
        case "$_wsc_ts" in ''|*[!0-9]*) _wsc_now="" ;; esac
        if [ -n "$_wsc_now" ] && [ "$_wsc_fp" = "$(network_fingerprint)" ] \
            && [ $((_wsc_now - _wsc_ts)) -le "$SSID_TTL" ]; then
            printf '%s\n' "$_wsc_ssid"
            return 0
        fi
    fi
    _wsc_ssid="$(wifi_ssid)"
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '%s|%s|%s\n' "$(network_fingerprint)" "$_wsc_ssid" "$(date +%s 2>/dev/null)" \
        > "$_wsc_cache" 2>/dev/null
    printf '%s\n' "$_wsc_ssid"
}

wifi_security_cached() {
    _wsc_val="$(cache_get wifi-security)" && { printf '%s\n' "$_wsc_val"; return 0; }
    rm -f "$STATE_DIR/cache-ssid" 2>/dev/null || true
    _wsc_val="$(wifi_security)"
    cache_put wifi-security "$_wsc_val"
    printf '%s\n' "$_wsc_val"
}

# Portal detection is only interesting when the link is not delivering the
# internet: while everything works, probing it every tick is pure waste. The
# gate is only valid for the network the last *real* probe ran on, so joining a
# new Wi-Fi (or leaving one) always triggers a probe.
captive_portal_cached() {
    _cpc_prev_internet="$(grep -m1 '^internet=' "$HEALTH_STATE" 2>/dev/null | sed 's/^internet=//')"
    _cpc_prev_captive="$(grep -m1 '^captive=' "$HEALTH_STATE" 2>/dev/null | sed 's/^captive=//')"
    _cpc_probed_fp="$(cat "$PROBED_FP_FILE" 2>/dev/null)"
    if [ "$_cpc_prev_internet" = "ok" ] && [ "$_cpc_prev_captive" != "1" ] \
        && [ -n "$_cpc_probed_fp" ] && [ "$_cpc_probed_fp" = "$(network_fingerprint)" ]; then
        CAPTIVE_FLAG=0
        return 1
    fi
    _cpc_val="$(cache_get captive)" && {
        [ "$_cpc_val" = "1" ] && { CAPTIVE_FLAG=1; return 0; }
        CAPTIVE_FLAG=0
        return 1
    }
    captive_portal_probe
    case "$?" in
        0) CAPTIVE_FLAG=1; cache_put captive 1; return 0 ;;
        1) CAPTIVE_FLAG=0; cache_put captive 0; return 1 ;;
        *) CAPTIVE_FLAG=0; return 1 ;;
    esac
}

network_fingerprint() {
    {
        ip route show default 2>/dev/null
        ip -o -4 addr show up 2>/dev/null
        cat /proc/net/route 2>/dev/null
    } | tr -s ' ' | cksum 2>/dev/null | cut -d' ' -f1
}

# ---------------------------------------------------------------------------
# Process / resolver probes
# ---------------------------------------------------------------------------

proc_state() {
    sed -n 's/^State:[[:space:]]*\([A-Z]\).*/\1/p' "/proc/${1}/status" 2>/dev/null
}

proc_usable() {
    _pu_pid="$1"
    case "$_pu_pid" in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$_pu_pid" ] || return 1
    _pu_state="$(proc_state "$_pu_pid")"
    [ "$_pu_state" = "Z" ] && return 1
    return 0
}

# Is any UDP socket bound on the given port? (dnscrypt 'silently killed': the
# process is alive but no longer serving anything.)
socket_listens_udp() {
    _sl_port="$(printf '%04x' "$1" 2>/dev/null)"
    [ -n "$_sl_port" ] || return 1
    grep -qiE ":${_sl_port}[[:space:]]" /proc/net/udp /proc/net/udp6 2>/dev/null
}

# A real DNS query against the local resolver. Proves the answer is OURS
# (transaction id matches) — not just "some bytes came back".
# Returns 0 ok, 1 broken, 2 unsupported.
dns_probe() {
    command -v nc >/dev/null 2>&1 || return 2
    command -v od >/dev/null 2>&1 || return 2
    _dp_hex="$(
        printf '%b' '\022\064\001\000\000\001\000\000\000\000\000\000\007example\003com\000\000\001\000\001' \
            | nc -u -w 3 127.0.0.1 "$DNSCRYPT_PORT" 2>/dev/null \
            | od -An -tx1 -N4 2>/dev/null | tr -d ' \n'
    )"
    case "$_dp_hex" in
        1234*) return 0 ;;
        '') return 1 ;;
        *) return 1 ;;
    esac
}

http_probe() {
    _hp_url="$1"
    _hp_code="$("$HEALTH_CURL" -sS -m 8 -o /dev/null -w '%{http_code}' -- "$_hp_url" 2>/dev/null)"
    case "$_hp_code" in
        ''|*[!0-9]*) _hp_code=000 ;;
    esac
    printf '%s\n' "$_hp_code"
}

is_reachable_code() {
    case "$1" in
        000|''|5??) return 1 ;;
        *) return 0 ;;
    esac
}

nfqueue_rules_present() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 6 iptables $IPT_LOCK_WAIT -t mangle -S "$CHAIN_ZAPRET_POST" 2>/dev/null | grep -q -- '-j NFQUEUE'
        return $?
    fi
    iptables $IPT_LOCK_WAIT -t mangle -S "$CHAIN_ZAPRET_POST" 2>/dev/null | grep -q -- '-j NFQUEUE'
}

# ---------------------------------------------------------------------------
# Health pass
# ---------------------------------------------------------------------------

CHECK_PROCS="fail"
CHECK_NFQWS="fail"
CHECK_DNSCRYPT="fail"
CHECK_DNS="fail"
CHECK_INTERNET="fail"
CHECK_TCP_OK=0
CHECK_TCP_TOTAL=0
CHECK_UDP="skip"
CHECK_TG="disabled"
CHECK_FAILED_HOSTS=""
CHECK_MODE="full"
CHECK_STATUS="healthy"

run_health_check() {
    CHECK_MODE="${1:-full}"
    # Counters are globals so the state writer can see them; reset them per pass
    # or a long-lived daemon accumulates across checks.
    CHECK_TCP_OK=0
    CHECK_TCP_TOTAL=0
    CHECK_FAILED_HOSTS=""
    CHECK_UDP="skip"
    CHECK_DNS="fail"
    CHECK_INTERNET="fail"
    CHECK_TG="disabled"
    ensure_targets_file
    mkdir -p "$STATE_DIR" 2>/dev/null

    _rhc_prev_tcp="$(grep -m1 '^tcp=' "$HEALTH_STATE" 2>/dev/null | sed 's/^tcp=//')"
    _rhc_prev_failed="$(grep -m1 '^failed=' "$HEALTH_STATE" 2>/dev/null | sed 's/^failed=//')"
    _rhc_prev_tcp_time="$(grep -m1 '^tcp-time=' "$HEALTH_STATE" 2>/dev/null | sed 's/^tcp-time=//')"

    HEALTH_CURL="$(resolve_downloader 2>/dev/null)"
    [ -n "$HEALTH_CURL" ] || HEALTH_CURL="$(resolve_wget 2>/dev/null || true)"

    # --- 1. DPI engine -----------------------------------------------------
    CHECK_NFQWS="fail"
    if nfqws_is_running; then
        _rhc_engine_pid="$(pidfile_get "$NFQWS_PID_FILE" 2>/dev/null)"
        [ -n "$_rhc_engine_pid" ] || _rhc_engine_pid="$(pgrep -x nfqws 2>/dev/null | head -1)"
        [ -n "$_rhc_engine_pid" ] || _rhc_engine_pid="$(pgrep -x nfqws2 2>/dev/null | head -1)"
        if [ -z "$_rhc_engine_pid" ] || proc_usable "$_rhc_engine_pid"; then
            CHECK_NFQWS="ok"
        fi
        # Rules are what actually steer traffic; a live process with no
        # NFQUEUE rule is a silent failure. Only worth the xtables call on a
        # deep pass.
        if [ "$CHECK_NFQWS" = "ok" ] && [ "$CHECK_MODE" = "full" ]; then
            nfqueue_rules_present || CHECK_NFQWS="degraded"
        fi
    fi

    # --- 2. Resolver (dnscrypt-proxy "silent kill" detection) --------------
    # The DNS half has its own switch. When it is off, nothing about it may be
    # reported as a fault — and a leftover proxy (started before the switch was
    # flipped) is torn down so the 53 -> 5253 redirect cannot outlive it.
    CHECK_DNSCRYPT="fail"
    CHECK_DNS="fail"
    if dnscrypt_enabled; then
        if dnscrypt_is_running; then
            _rhc_dns_pid="$(pidfile_get "$DNSCRYPT_PID_FILE" 2>/dev/null)"
            [ -n "$_rhc_dns_pid" ] || _rhc_dns_pid="$(pgrep -x dnscrypt-proxy 2>/dev/null | head -1)"
            if [ -n "$_rhc_dns_pid" ] && proc_usable "$_rhc_dns_pid"; then
                CHECK_DNSCRYPT="ok"
                if ! socket_listens_udp "$DNSCRYPT_PORT"; then
                    # Alive but not serving: the classic silent kill.
                    CHECK_DNSCRYPT="silent"
                fi
            fi
        fi

        dns_probe
        case "$?" in
            0) CHECK_DNS="ok" ;;
            2) CHECK_DNS="skip" ;;
            *) CHECK_DNS="fail"; [ "$CHECK_DNSCRYPT" = "ok" ] && CHECK_DNSCRYPT="silent" ;;
        esac
    else
        CHECK_DNSCRYPT="disabled"
        # No redirect means the probe would be meaningless: the system resolver
        # answers, not ours.
        CHECK_DNS="skip"
        if dnscrypt_is_running || dnscrypt_supervisor_is_running; then
            watchdog_log "resolver switch is off but dnscrypt is still up — stopping it"
            stop_dnscrypt_half >/dev/null 2>&1
        fi
    fi

    if [ "$CHECK_NFQWS" = "ok" ] \
        && { [ "$CHECK_DNSCRYPT" = "ok" ] || [ "$CHECK_DNSCRYPT" = "disabled" ]; }; then
        CHECK_PROCS="ok"
    else
        CHECK_PROCS="fail"
    fi

    # --- 3. Telegram bypass proxy (optional) -------------------------------
    if config_enabled "$TELEGRAM_BYPASS_FILE" "0"; then
        if tg_ws_proxy_running; then CHECK_TG="ok"; else CHECK_TG="fail"; fi
    fi

    # --- 4. Network probes -------------------------------------------------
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
                    if [ "$_rhc_type" = "https" ] && [ "$CHECK_MODE" != "full" ]; then
                        continue
                    fi
                    if [ "$_rhc_type" = "url" ]; then
                        _rhc_url="$_rhc_host"
                    else
                        _rhc_url="https://$_rhc_host"
                    fi
                    _rhc_code="$(http_probe "$_rhc_url")"
                    if [ "$_rhc_type" = "url" ]; then
                        if is_reachable_code "$_rhc_code"; then
                            CHECK_INTERNET="ok"
                        else
                            CHECK_INTERNET="fail"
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
                    dns_probe
                    case "$?" in
                        0) CHECK_UDP="ok" ;;
                        2) CHECK_UDP="skip" ;;
                        *) CHECK_UDP="fail" ;;
                    esac
                    ;;
            esac
        done < "$TARGETS_FILE"
    else
        dns_probe
        case "$?" in
            0) CHECK_INTERNET="ok"; CHECK_UDP="ok" ;;
            2) CHECK_UDP="skip" ;;
            *) CHECK_UDP="fail" ;;
        esac
    fi

    # --- 5. Verdict --------------------------------------------------------
    CHECK_STATUS="healthy"
    if [ "$CHECK_MODE" = "full" ]; then
        _rhc_tcp_field="$CHECK_TCP_OK/$CHECK_TCP_TOTAL"
        _rhc_tcp_time="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        CHECK_FAILED_HOSTS="$(printf '%s' "$CHECK_FAILED_HOSTS" | sed 's/^,//')"
        _rhc_failed_field="${CHECK_FAILED_HOSTS:-none}"
        # Internet up but every blocked target down -> the bypass is broken.
        if [ "$CHECK_INTERNET" = "ok" ] && [ "$CHECK_TCP_TOTAL" -gt 0 ] && [ "$CHECK_TCP_OK" -eq 0 ]; then
            CHECK_STATUS="unhealthy"
        fi
    else
        _rhc_tcp_field="${_rhc_prev_tcp:--}"
        _rhc_tcp_time="${_rhc_prev_tcp_time:--}"
        _rhc_failed_field="${_rhc_prev_failed:-none}"
    fi

    case "$CHECK_NFQWS" in ok) ;; *) CHECK_STATUS="unhealthy" ;; esac
    case "$CHECK_DNSCRYPT" in ok|disabled) ;; *) CHECK_STATUS="unhealthy" ;; esac
    case "$CHECK_DNS" in
        ok|skip) ;;
        fail)
            # Resolver dead while the link is otherwise fine is a DNS-side failure.
            CHECK_STATUS="unhealthy"
            ;;
    esac

    HEALTH_RAN=1
    printf '%s\n' "$(network_fingerprint)" > "$PROBED_FP_FILE" 2>/dev/null
    write_health_state
    watchdog_log "check(${CHECK_MODE}): ${CHECK_STATUS} nfqws=${CHECK_NFQWS} dnscrypt=${CHECK_DNSCRYPT} dns=${CHECK_DNS} inet=${CHECK_INTERNET} tcp=${_rhc_tcp_field} udp=${CHECK_UDP} tg=${CHECK_TG} transport=$(transport_kind) vpn=$(vpn_active && echo 1 || echo 0) pause=$(pause_reason)"
    printf '%s\n' "$CHECK_STATUS"
    [ "$CHECK_STATUS" = "healthy" ]
}

# HEALTH_RAN tells write_health_state whether the CHECK_* globals describe a
# real measurement in this process. While the payload is suspended we still
# overwrite the file (to publish pause/desired/action), but the measured fields
# are carried over from the previous pass instead of being clobbered with
# stale defaults.
HEALTH_RAN=0

_prev_field() {
    grep -m1 "^$1=" "$HEALTH_STATE" 2>/dev/null | sed "s/^$1=//"
}

write_health_state() {
    mkdir -p "$STATE_DIR" 2>/dev/null
    if [ "$HEALTH_RAN" != "1" ]; then
        _pp_mode="$(_prev_field mode)"
        [ -n "$_pp_mode" ] && CHECK_MODE="$_pp_mode"
        CHECK_PROCS="$(_prev_field procs)"
        CHECK_NFQWS="$(_prev_field nfqws)"
        CHECK_DNSCRYPT="$(_prev_field dnscrypt)"
        CHECK_DNS="$(_prev_field dns)"
        CHECK_INTERNET="$(_prev_field internet)"
        _rhc_tcp_field="$(_prev_field tcp)"
        _rhc_tcp_time="$(_prev_field tcp-time)"
        CHECK_UDP="$(_prev_field udp)"
        _rhc_failed_field="$(_prev_field failed)"
        CHECK_TG="$(_prev_field tg-proxy)"
    fi
    if [ "$HEALTH_RAN" != "1" ]; then
        # critical_tick publishes "paused"/"stopped" itself; anything else here
        # means no measurement happened yet, and claiming "healthy" would be a
        # lie. Carry the last real verdict over, or admit we do not know.
        case "${CHECK_STATUS:-}" in
            paused|stopped) ;;
            *)
                _pp_status="$(_prev_field status)"
                CHECK_STATUS="${_pp_status:-unknown}"
                ;;
        esac
    fi
    [ -n "${CHECK_PROCS:-}" ] || CHECK_PROCS="unknown"
    [ -n "${_rhc_tcp_field:-}" ] || _rhc_tcp_field="0/0"
    [ -n "${_rhc_tcp_time:-}" ] || _rhc_tcp_time="-"
    [ -n "${_rhc_failed_field:-}" ] || _rhc_failed_field="none"
    _whs_transport="$(transport_kind)"
    {
        printf 'time=%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        printf 'status=%s\n' "${CHECK_STATUS:-unknown}"
        printf 'mode=%s\n' "${CHECK_MODE:-full}"
        printf 'procs=%s\n' "${CHECK_PROCS:-unknown}"
        printf 'nfqws=%s\n' "${CHECK_NFQWS:-unknown}"
        printf 'dnscrypt=%s\n' "${CHECK_DNSCRYPT:-unknown}"
        printf 'dns=%s\n' "${CHECK_DNS:-unknown}"
        printf 'internet=%s\n' "${CHECK_INTERNET:-unknown}"
        printf 'tcp=%s\n' "${_rhc_tcp_field:-0/0}"
        printf 'tcp-time=%s\n' "${_rhc_tcp_time:--}"
        printf 'udp=%s\n' "${CHECK_UDP:-skip}"
        printf 'failed=%s\n' "${_rhc_failed_field:-none}"
        printf 'tg-proxy=%s\n' "${CHECK_TG:-disabled}"
        printf 'transport=%s\n' "${_whs_transport:-unknown}"
        printf 'vpn=%s\n' "$(vpn_active && echo 1 || echo 0)"
        if [ "${_whs_transport:-}" = "wifi" ]; then
            printf 'wifi=%s\n' "$(wifi_security_cached)"
        else
            printf 'wifi=n/a\n'
        fi
        printf 'captive=%s\n' "${CAPTIVE_FLAG:-0}"
        printf 'pause=%s\n' "$(pause_reason)"
        printf 'pause-since=%s\n' "$(cat "$PAUSE_SINCE_FILE" 2>/dev/null || echo -)"
        printf 'desired=%s\n' "$(desired_state)"
        printf 'network=%s\n' "${_whs_transport:-unknown}"
        printf 'iface=%s\n' "$(default_iface)"
        printf 'fingerprint=%s\n' "$(network_fingerprint)"
        printf 'fails=%s\n' "$(cat "$HEALTH_FAILS_FILE" 2>/dev/null || echo 0)"
        printf 'last-restart=%s\n' "$(_hrc_last_restart)"
        printf 'action=%s\n' "$(cat "$STATE_DIR/health-action" 2>/dev/null || echo none)"
        printf 'pid=%s\n' "${WATCHDOG_PID:-0}"
    } > "$HEALTH_STATE.tmp" 2>/dev/null && mv -f "$HEALTH_STATE.tmp" "$HEALTH_STATE" 2>/dev/null
    return 0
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
    printf '%s|%s\n' "$(date +%s 2>/dev/null)" "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
        > "$HEALTH_LAST_RESTART_FILE" 2>/dev/null
    return 0
}

# Recovery may not run more often than once every 20s (half restarts) so a
# crash loop cannot turn into a fork bomb.
recovery_allowed() {
    [ "$(config_value "$HEALTH_AUTORESTART_FILE" "1")" = "1" ] || return 1
    _ra_raw="$(cat "$HEALTH_LAST_RESTART_FILE" 2>/dev/null)"
    [ -n "$_ra_raw" ] || return 0
    _ra_then="${_ra_raw%%|*}"
    case "$_ra_then" in ''|*[!0-9]*) return 0 ;; esac
    _ra_now="$(date +%s 2>/dev/null)"
    case "$_ra_now" in ''|*[!0-9]*) return 0 ;; esac
    [ $((_ra_now - _ra_then)) -ge 20 ]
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

# Recover only what is broken. Faster and far less disruptive than a full
# stack bounce, which is exactly what a "silently killed dnscrypt" needs.
recover_payload() {
    _rp_nfqws="$1"
    _rp_dnscrypt="$2"
    # A switched-off resolver is not a broken one: it must never trigger a
    # "restart the DNS half" decision.
    case "$_rp_dnscrypt" in
        ok|disabled) _rp_dnscrypt_ok=1 ;;
        *)           _rp_dnscrypt_ok=0 ;;
    esac

    if [ "$_rp_nfqws" != "ok" ] && [ "$_rp_dnscrypt_ok" = "1" ]; then
        set_health_action "restart-zapret"
        watchdog_log "recovery: DPI engine down/degraded — restarting zapret only"
        record_restart
        restart_zapret_half >/dev/null 2>&1
        return 0
    fi
    if [ "$_rp_nfqws" = "ok" ] && [ "$_rp_dnscrypt_ok" = "0" ] && [ "$_rp_dnscrypt" != "disabled" ]; then
        set_health_action "restart-dnscrypt"
        watchdog_log "recovery: resolver down/silent — restarting dnscrypt only"
        record_restart
        restart_dnscrypt_half >/dev/null 2>&1
        return 0
    fi
    set_health_action "restart"
    watchdog_log "recovery: both halves unhealthy — restarting payload"
    record_restart
    restart_payload >/dev/null 2>&1
    return 0
}

# ---------------------------------------------------------------------------
# Suspension
# ---------------------------------------------------------------------------

# Decide (from the current network) whether the payload must be suspended.
# Prints: vpn | open-wifi | enhanced-open | wifi-enterprise | portal | ""
#
# Precedence: VPN > explicit allow-list > explicit suspend-list > protocol.
# The two user lists beat the protocol rules on purpose — one so a wrongly
# detected network can be rescued without disabling the feature, the other so a
# network whose dump hides its key management can still be forced.
pause_target() {
    if vpn_active && [ "$(config_value "$PAUSE_VPN_FILE" "1")" = "1" ]; then
        printf '%s\n' vpn
        return 0
    fi

    if [ "$(transport_kind)" = "wifi" ]; then
        _pt_ssid="$(wifi_ssid_cached)"

        # "Keep zapret on here" — the user's explicit exception.
        if ssid_list_match "$WIFI_KEEP_FILE" "$_pt_ssid"; then
            CAPTIVE_FLAG=0
            printf '%s\n' ""
            return 0
        fi

        # "Always suspend here" — name based, works on every ROM.
        if ssid_list_match "$OPEN_WIFI_SSIDS_FILE" "$_pt_ssid"; then
            printf '%s\n' open-wifi
            return 0
        fi

        # Protocol based: NONE and Enhanced Open (OWE).
        if [ "$(config_value "$PAUSE_OPEN_WIFI_FILE" "1")" = "1" ]; then
            case "$(wifi_security_cached)" in
                open) printf '%s\n' open-wifi; return 0 ;;
                owe)  printf '%s\n' enhanced-open; return 0 ;;
            esac
        fi
        # Protocol based: WPA2/WPA3-Enterprise (EAP / 802.1X).
        if [ "$(config_value "$PAUSE_ENTERPRISE_FILE" "1")" = "1" ] \
            && [ "$(wifi_security_cached)" = "enterprise" ]; then
            printf '%s\n' wifi-enterprise
            return 0
        fi

        if [ "$(config_value "$PAUSE_PORTAL_FILE" "1")" = "1" ]; then
            NET_CURL="$HEALTH_CURL"
            [ -n "$NET_CURL" ] || NET_CURL="$(resolve_downloader 2>/dev/null)"
            if captive_portal_cached; then
                printf '%s\n' portal
                return 0
            fi
        fi
    fi
    CAPTIVE_FLAG=0
    printf '%s\n' ""
}

# Apply the suspension state machine. Returns 0 when the payload is (or should
# stay) suspended.
apply_suspension() {
    _as_target="$1"
    _as_current="$(pause_reason)"

    if [ -n "$_as_target" ]; then
        if [ "$_as_current" != "$_as_target" ]; then
            pause_reason_set "$_as_target"
            watchdog_log "suspending payload: $_as_target (was ${_as_current:-none})"
        fi
        # A paused payload must not be running. If something started it (e.g. a
        # manual start), put it back down — the condition wins over the action.
        if payload_running; then
            watchdog_log "payload is running while suspended ($_as_target) — stopping it"
            stop_payload >/dev/null 2>&1
        fi
        return 0
    fi

    if [ "$_as_current" = "manual" ]; then
        # A manual pause is an intent, not a condition: only an explicit start
        # clears it (zapret start -> pause_clear).
        return 0
    fi

    if [ -n "$_as_current" ]; then
        pause_clear
        watchdog_log "condition cleared ($_as_current) — resuming payload"
        if [ "$(desired_state)" = "running" ]; then
            set_health_action "resume"
            start_payload
        fi
        return 1
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Supervisor loop
# ---------------------------------------------------------------------------

heal_tg_proxy() {
    config_enabled "$TELEGRAM_BYPASS_FILE" "0" || return 0
    tg_ws_proxy_running && return 0
    watchdog_log "tg-ws-proxy enabled but not running — restarting it"
    start_tg_ws_proxy >/dev/null 2>&1 || watchdog_log "tg-ws-proxy restart failed"
    return 0
}

autopilot_owns_stack() {
    pidfile_is_running "$AUTOPILOT_PID_FILE" && return 0
    pgrep -f "$MODPATH/system/bin/zapret test" >/dev/null 2>&1 && return 0
    return 1
}

# One critical tick: cheap only. Returns 0 if the caller may continue with the
# health logic, 1 if it must skip (suspended / user-stopped / autopilot).
critical_tick() {
    # A start/stop/restart from the UI is in flight: stay out of the way.
    if busy_active; then
        return 1
    fi
    _ct_target="$(pause_target)"
    apply_suspension "$_ct_target" && {
        # suspended: publish why, keep the last measured values
        CHECK_STATUS="paused"
        set_health_action "paused"
        write_health_state
        return 1
    }

    if [ "$(desired_state)" = "stopped" ]; then
        CHECK_STATUS="stopped"
        set_health_action "stopped"
        if payload_running; then
            watchdog_log "user stopped the service but the payload is up — honouring the intent"
            stop_payload >/dev/null 2>&1
        fi
        write_health_state
        return 1
    fi

    if autopilot_owns_stack; then
        set_health_action "autopilot-active"
        return 1
    fi

    # Unrequested death of the engine: bring it back at once ("hızla başlama").
    if ! payload_running; then
        if recovery_allowed; then
            watchdog_log "payload is down without a stop request — restarting immediately"
            set_health_action "auto-start"
            record_restart
            start_payload
            # Give the fresh stack a few seconds, then let the normal health pass
            # publish what really came up (and diagnose it if nothing did).
            sleep 3
            return 0
        fi
        write_health_state
        return 1
    fi
    return 0
}

# Consecutive recoveries that did not restore health. Reset by a healthy pass;
# at AUTOPILOT_AFTER_RESTARTS the watchdog stops restarting in a loop and hands
# the stack to autopilot instead (which searches for a working strategy).
AUTOPILOT_AFTER_RESTARTS=3
HEALTH_STREAK_FILE="$STATE_DIR/health-restarts"

watchdog_once() {
    _wo_mode="${1:-full}"
    heal_tg_proxy
    critical_tick || return 0
    run_health_check "$_wo_mode" >/dev/null

    _wo_fails="$(num_or "$(cat "$HEALTH_FAILS_FILE" 2>/dev/null)" 0)"
    _wo_streak="$(num_or "$(cat "$HEALTH_STREAK_FILE" 2>/dev/null)" 0)"

    if [ "$CHECK_STATUS" = "healthy" ]; then
        printf '0\n' > "$HEALTH_FAILS_FILE" 2>/dev/null
        printf '0\n' > "$HEALTH_STREAK_FILE" 2>/dev/null
        set_health_action "none"
        write_health_state
        return 0
    fi

    _wo_fails=$((_wo_fails + 1))
    printf '%s\n' "$_wo_fails" > "$HEALTH_FAILS_FILE" 2>/dev/null
    write_health_state

    if [ "$_wo_fails" -lt "$(fail_threshold)" ]; then
        return 1
    fi

    if [ "$CHECK_INTERNET" = "fail" ] && [ "$CHECK_NFQWS" = "ok" ] \
        && { [ "$CHECK_DNSCRYPT" = "ok" ] || [ "$CHECK_DNSCRYPT" = "disabled" ]; }; then
        # Everything we control is fine; the link itself is down. Restarting
        # the payload would only churn sockets for nothing.
        set_health_action "network-down"
        watchdog_log "internet unreachable but the stack is healthy — not restarting"
        return 1
    fi

    if [ "$_wo_streak" -ge "$AUTOPILOT_AFTER_RESTARTS" ]; then
        printf '0\n' > "$HEALTH_STREAK_FILE" 2>/dev/null
        printf '0\n' > "$HEALTH_FAILS_FILE" 2>/dev/null
        trigger_autopilot
        return 1
    fi

    if ! recovery_allowed; then
        watchdog_log "unhealthy but autorestart is disabled — leaving the payload alone"
        return 1
    fi

    recover_payload "$CHECK_NFQWS" "$CHECK_DNSCRYPT"
    printf '0\n' > "$HEALTH_FAILS_FILE" 2>/dev/null
    printf '%s\n' "$((_wo_streak + 1))" > "$HEALTH_STREAK_FILE" 2>/dev/null
    return 1
}

# Transport change (Wi-Fi <-> mobile): re-arm the stack so firewall rules and
# conntrack match the new path. Debounced through a short settle window so a
# flapping link does not turn into a restart loop.
handle_transport_change() {
    _htc_last="$(cat "$NET_KIND_FILE" 2>/dev/null)"
    _htc_now="$(transport_kind)"
    [ -n "$_htc_now" ] || return 0
    if [ -n "$_htc_last" ] && [ "$_htc_last" != "$_htc_now" ]; then
        watchdog_log "transport change: $_htc_last -> $_htc_now (settling ${SETTLE_SECONDS}s)"
        sleep "$SETTLE_SECONDS"
        _htc_after="$(transport_kind)"
        if [ "$_htc_after" != "$_htc_now" ]; then
            watchdog_log "transport changed again during settle ($_htc_after) — waiting for the next tick"
            printf '%s\n' "$_htc_after" > "$NET_KIND_FILE" 2>/dev/null
            return 0
        fi
        printf '%s\n' "$_htc_now" > "$NET_KIND_FILE" 2>/dev/null
        set_health_action "network-change"
        # A VPN coming up is handled by suspension, not by a restart.
        if [ "$_htc_now" != "vpn" ] && [ "$(desired_state)" = "running" ] && [ -z "$(pause_reason)" ]; then
            watchdog_log "re-arming payload for the new transport ($_htc_now)"
            restart_payload >/dev/null 2>&1 || true
        fi
        watchdog_once full >/dev/null 2>&1 || true
        return 0
    fi
    printf '%s\n' "$_htc_now" > "$NET_KIND_FILE" 2>/dev/null
    return 0
}

# Exactly one supervisor may run. The pidfile alone is not enough: two
# start_module_extras calls (boot does one at t=0 and another after 25s) can
# both find it missing and spawn a supervisor, and two watchdogs restarting the
# payload is a restart storm. mkdir(2) is atomic, so it is the lock.
SINGLETON_LOCK=""
acquire_singleton() {
    _as_lock="$STATE_DIR/watchdog.lock"
    mkdir -p "$STATE_DIR" 2>/dev/null
    if mkdir "$_as_lock" 2>/dev/null; then
        printf '%s\n' "$$" > "$_as_lock/pid" 2>/dev/null
        SINGLETON_LOCK="$_as_lock"
        return 0
    fi
    _as_old="$(cat "$_as_lock/pid" 2>/dev/null)"
    case "$_as_old" in
        ''|*[!0-9]*) : ;;
        *)
            if [ "$_as_old" != "$$" ] && kill -0 "$_as_old" 2>/dev/null; then
                watchdog_log "another watchdog is already running (pid $_as_old) — exiting"
                return 1
            fi
            ;;
    esac
    # Stale lock (previous run died hard).
    rm -rf "$_as_lock" 2>/dev/null
    if mkdir "$_as_lock" 2>/dev/null; then
        printf '%s\n' "$$" > "$_as_lock/pid" 2>/dev/null
        SINGLETON_LOCK="$_as_lock"
        return 0
    fi
    return 1
}

release_singleton() {
    [ -n "$SINGLETON_LOCK" ] && rm -rf "$SINGLETON_LOCK" 2>/dev/null
    return 0
}

watchdog_run() {
    ensure_layout 2>/dev/null || true
    ensure_default_config 2>/dev/null || true

    acquire_singleton || exit 0

    printf '%s\n' "$$" > "$WATCHDOG_PID_FILE" 2>/dev/null
    WATCHDOG_PID=$$
    trap 'remove_pidfile "$WATCHDOG_PID_FILE"; release_singleton; exit 0' INT TERM

    watchdog_log "watchdog started (pid $$)"
    set_health_action "starting"

    # Let the payload come up before the first verdict.
    sleep 15
    wait_for_internet 2>/dev/null || true

    printf '%s\n' "$(network_fingerprint)" > "$NET_FP_FILE" 2>/dev/null
    printf '%s\n' "$(transport_kind)" > "$NET_KIND_FILE" 2>/dev/null
    watchdog_once full >/dev/null 2>&1 || true

    _wr_tick=0
    _wr_last_check=0
    _wr_pass=0

    while :; do
        sleep "$CRITICAL_POLL"
        _wr_tick=$((_wr_tick + 1))

        heal_tg_proxy

        # 1. Network change reaction (also handles VPN transitions).
        handle_transport_change

        # 2. Cheap suspension / liveness tick.
        if ! critical_tick; then
            _wr_last_check=0
            continue
        fi

        # 3. Health pass on schedule: full every `health-deep-every` passes,
        #    fast in between.
        _wr_interval="$(health_interval)"
        _wr_ticks_between=$(( _wr_interval / CRITICAL_POLL ))
        [ "$_wr_ticks_between" -ge 1 ] || _wr_ticks_between=1
        if [ "$_wr_last_check" -eq 0 ] || [ $(( _wr_tick - _wr_last_check )) -ge "$_wr_ticks_between" ]; then
            _wr_deep_every="$(config_value "$CONFIG_DIR/health-deep-every" "3")"
            case "$_wr_deep_every" in ''|*[!0-9]*) _wr_deep_every=3 ;; esac
            [ "$_wr_deep_every" -ge 1 ] || _wr_deep_every=1
            _wr_pass=$(( _wr_pass + 1 ))
            if [ $(( _wr_pass % _wr_deep_every )) -eq 1 ]; then
                _wr_mode="full"
            else
                _wr_mode="fast"
            fi
            watchdog_once "$_wr_mode" >/dev/null 2>&1 || true
            _wr_last_check="$_wr_tick"
        fi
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
        # Full tick: honours suspension and the user's intent, then probes.
        ensure_default_config 2>/dev/null || true
        watchdog_once "${2:-full}"
        ;;
    status)
        watchdog_status
        ;;
    state)
        # Machine-readable one-liner for scripts: "<desired> <pause> <status>"
        printf '%s %s %s\n' "$(desired_state)" "$(pause_reason)" \
            "$(grep -m1 '^status=' "$HEALTH_STATE" 2>/dev/null | sed 's/^status=//')"
        ;;
    stop)
        terminate_pidfile_gracefully "$WATCHDOG_PID_FILE"
        rm -rf "$STATE_DIR/watchdog.lock" 2>/dev/null || true
        pkill -TERM -f "$MODPATH/core/watchdog.sh" >/dev/null 2>&1 || true
        set_health_action "stopped"
        echo "- Watchdog stopped"
        ;;
    *)
        echo "usage: watchdog.sh [run|once|status|state|stop]"
        exit 1
        ;;
esac
