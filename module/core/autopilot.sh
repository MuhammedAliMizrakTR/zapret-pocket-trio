#!/system/bin/sh
# ============================================================================
#  zapret Pocket Trio — autopilot.sh  (v75)
#
#  "Find the optimal strategy for THIS network, by itself."
#
#  A strategy that wins on one ISP / one city / one week loses on the next.
#  Rather than asking the user to guess, the autopilot:
#
#    1. Picks a short candidate list — zapret2 (nfqws2) strategies first,
#       curated order, capped so the whole run stays bounded.
#    2. Drives the existing strategy tester (`zapret test`) with that list via
#       ZAPRET_TEST_STRATEGIES, so it reuses the proven probe/scoring path.
#    3. Applies the winner, records it in config/auto-selected and restarts the
#       payload so the result is live immediately.
#    4. If every stock strategy scores zero, it WRITES new strategies from a
#       ladder of desync primitives (custom-auto-*.sh) and tests those. This is
#       the "write a custom strategy" fallback — the user is warned that it
#       takes a while, because it does.
#
#  Progress is published in .service/state/autopilot so the WebUI can show a
#  live bar without holding a shell open.
#
#  Usage:
#    autopilot.sh start [--quick]     run detached, return immediately
#    autopilot.sh run   [--quick]     run in the foreground (used by `start`)
#    autopilot.sh status              show state + tail of the log
#    autopilot.sh stop                stop a running optimisation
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

AUTOPILOT_PID_FILE="$RUN_DIR/autopilot.pid"
AUTOPILOT_LOG="$RUN_DIR/autopilot.log"
AUTOPILOT_STATE="$STATE_DIR/autopilot"
AUTOPILOT_CANDIDATES="$STATE_DIR/autopilot-candidates.txt"
AUTOPILOT_RESULT_FILE="$STATE_DIR/autopilot-result.txt"
AUTOPILOT_MAX_FILE="$CONFIG_DIR/autopilot-max"
AUTO_SELECTED_FILE="$CONFIG_DIR/auto-selected"
AUTOPILOT_DONE_FILE="$CONFIG_DIR/autopilot-done"
AUTOPILOT_LAST_FILE="$CONFIG_DIR/autopilot-last"

# Curated zapret2 order: the strategies that empirically cover the widest range
# of DPI implementations. Everything else (including all legacy ZAPRET=1 files)
# is appended only if the cap allows it.
CURATED_Z2="general_z2 Default_z2 general_181_z2 ALT_z2 ALT10_z2 ALT6_z2 bystro292_1_z2 discordfake_z2 faketlsauto_z2 splitbadseq_z2 other1_z2 mrfloppy62_z2"

autopilot_log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >> "$AUTOPILOT_LOG" 2>/dev/null
    return 0
}

ap_state() {
    _as_state="$1"; shift
    mkdir -p "$STATE_DIR" 2>/dev/null
    {
        printf 'state=%s\n' "$_as_state"
        while [ $# -gt 0 ]; do
            printf '%s\n' "$1"
            shift
        done
        printf 'pid=%s\n' "${AUTOPILOT_PID:-0}"
    } > "$AUTOPILOT_STATE.tmp" 2>/dev/null && mv -f "$AUTOPILOT_STATE.tmp" "$AUTOPILOT_STATE" 2>/dev/null
    return 0
}

ap_max_candidates() {
    _amc="$(config_value "$AUTOPILOT_MAX_FILE" "14")"
    case "$_amc" in ''|*[!0-9]*) _amc=14 ;; esac
    [ "$_amc" -ge 2 ] || _amc=2
    [ "$_amc" -le 60 ] || _amc=60
    printf '%s\n' "$_amc"
}

# Candidate list: curated z2 first, then any other z2, then legacy as a last
# resort (only when there is no nfqws2 binary at all).
build_candidates() {
    _bc_quick="$1"
    _bc_max="$(ap_max_candidates)"
    [ "$_bc_quick" = "1" ] && _bc_max=6

    _bc_out=""
    for _bc_name in $CURATED_Z2; do
        [ -f "$STRATEGY_DIR/$_bc_name.sh" ] || continue
        _bc_out="$_bc_out$_bc_name
"
    done

    if [ -x "$ZAPRET_DIR/nfqws2" ]; then
        _bc_rest="$(grep -l '^ZAPRET=2' "$STRATEGY_DIR"/*.sh 2>/dev/null \
            | sed 's#.*/##;s#\.sh$##' || true)"
    else
        _bc_rest="$(ls "$STRATEGY_DIR"/*.sh 2>/dev/null | sed 's#.*/##;s#\.sh$##')"
    fi

    for _bc_name in $_bc_rest; do
        case "$_bc_name" in
            zapret|make-unkillable) continue ;;
            custom-auto-*) continue ;;
        esac
        printf '%s\n' "$_bc_out" | grep -Fxq "$_bc_name" && continue
        _bc_out="$_bc_out$_bc_name
"
    done

    printf '%s' "$_bc_out" | grep -v '^[[:space:]]*$' | head -n "$_bc_max"
}

# ---------------------------------------------------------------------------
# Custom strategy ladder — used only when every stock strategy scores zero.
# Each variant is written as a real strategy file so it can be re-tested,
# inspected and even selected by hand later.
# ---------------------------------------------------------------------------
write_custom_strategies() {
    _wcs_dir="$STRATEGY_DIR"
    mkdir -p "$_wcs_dir" 2>/dev/null

    _wcs_fake="\$MODPATH/zapret/tls_clienthello_www_google_com.bin"
    _wcs_quic="\$MODPATH/zapret/quic_initial_www_google_com.bin"
    _wcs_syn="\$MODPATH/zapret/tls_clienthello_4.bin"

    _wcs_hl="--hostlist=\$MODPATH/list/list-general.txt --hostlist=\$MODPATH/list/list-general-user.txt --hostlist-exclude=\$MODPATH/list/list-exclude.txt --hostlist-exclude=\$MODPATH/list/list-exclude-user.txt --ipset-exclude=\$MODPATH/list/ipset-exclude.txt --ipset-exclude=\$MODPATH/list/ipset-exclude-user.txt"

    if [ -x "$ZAPRET_DIR/nfqws2" ]; then
        cat > "$_wcs_dir/custom-auto-1.sh" <<EOF
# custom-auto-1.sh — generated by autopilot (fake + multisplit, zapret2)
ZAPRET=2
config="--blob=fake_tls:@$_wcs_fake --filter-tcp=443 $_wcs_hl --payload=tls_client_hello --lua-desync=fake:blob=fake_tls:repeats=6:tcp_md5:ip_autottl=-2,3-20 --lua-desync=multisplit:pos=1 --new"
config="\$config --filter-udp=443 $_wcs_hl --payload=quic_initial --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=6 --new"
EOF
        cat > "$_wcs_dir/custom-auto-2.sh" <<EOF
# custom-auto-2.sh — generated by autopilot (split + seqovl, zapret2)
ZAPRET=2
config="--blob=ovl:@$_wcs_fake --filter-tcp=80,443 $_wcs_hl --payload=all --lua-desync=multisplit:pos=1:seqovl=568:seqovl_pattern=ovl --new"
config="\$config --filter-udp=443 $_wcs_hl --payload=quic_initial --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=6 --new"
EOF
        cat > "$_wcs_dir/custom-auto-3.sh" <<EOF
# custom-auto-3.sh — generated by autopilot (syndata + fake, zapret2)
ZAPRET=2
config="--blob=syn:@$_wcs_syn --blob=fake_tls:@$_wcs_fake --filter-tcp=443 $_wcs_hl --payload=all --lua-desync=syndata:blob=syn:ip_autottl=-1,3-20 --lua-desync=fake:blob=fake_tls:repeats=6:tcp_md5 --new"
config="\$config --filter-udp=443 $_wcs_hl --payload=quic_initial --lua-desync=fake:blob=0x00000000000000000000000000000000:repeats=8 --new"
EOF
        cat > "$_wcs_dir/custom-auto-4.sh" <<EOF
# custom-auto-4.sh — generated by autopilot (wide fake, zapret2)
ZAPRET=2
config="--blob=fake_tls:@$_wcs_fake --blob=fake_quic:@$_wcs_quic --filter-tcp=443 $_wcs_hl --payload=all --lua-desync=fake:blob=fake_tls:repeats=6:tcp_md5:ip_autottl=-1,3-20 --new"
config="\$config --filter-udp=443 $_wcs_hl --payload=quic_initial --lua-desync=fake:blob=fake_quic:repeats=6 --new"
EOF
    fi

    # Legacy ladder: last resort when nfqws2 is missing or its Lua desyncs are
    # filtered upstream (some ISPs drop the injected packets entirely).
    if [ -x "$ZAPRET_DIR/nfqws" ]; then
        cat > "$_wcs_dir/custom-auto-legacy-1.sh" <<EOF
# custom-auto-legacy-1.sh — generated by autopilot (legacy nfqws, fake+split2)
config="--filter-tcp=443 $_wcs_hl --dpi-desync=fake,split2 --dpi-desync-repeats=6 --dpi-desync-fooling=md5sig --dpi-desync-autottl=2 --dpi-desync-fake-tls=$_wcs_fake --new"
config="\$config --filter-udp=443 $_wcs_hl --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fake-quic=$_wcs_quic --new"
EOF
        cat > "$_wcs_dir/custom-auto-legacy-2.sh" <<EOF
# custom-auto-legacy-2.sh — generated by autopilot (legacy nfqws, disorder)
config="--filter-tcp=443 $_wcs_hl --dpi-desync=multidisorder --dpi-desync-split-pos=1,midsld --dpi-desync-fooling=md5sig --dpi-desync-repeats=6 --new"
config="\$config --filter-udp=443 $_wcs_hl --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-any-protocol=1 --dpi-desync-fake-quic=$_wcs_quic --new"
EOF
    fi

    ls "$_wcs_dir"/custom-auto-*.sh 2>/dev/null | sed 's#.*/##;s#\.sh$##'
}

# ---------------------------------------------------------------------------
# Test one candidate list. Writes parsed "<score> <name>" lines to
# $AUTOPILOT_RESULT_FILE, newest first.
# ---------------------------------------------------------------------------
run_test_pass() {
    _rtp_list_file="$1"
    _rtp_test_log="$STATE_DIR/autopilot-test.log"

    : > "$_rtp_test_log" 2>/dev/null
    _rtp_count="$(grep -c '.' "$_rtp_list_file" 2>/dev/null | tr -d ' ')"
    case "$_rtp_count" in ''|*[!0-9]*) _rtp_count=0 ;; esac
    [ "$_rtp_count" -gt 0 ] || _rtp_count=1
    ap_state "running" "phase=testing" "progress=0/$_rtp_count" "candidates=$_rtp_count" \
        "started=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"

    # Progress monitor: count "@@TESTING" markers while the tester runs.
    (
        _rtp_seen=0
        while [ "$_rtp_seen" -lt "$_rtp_count" ]; do
            sleep 10
            _rtp_seen="$(grep -c '^@@TESTING ' "$_rtp_test_log" 2>/dev/null | tr -d ' ')"
            case "$_rtp_seen" in ''|*[!0-9]*) _rtp_seen=0 ;; esac
            ap_state "running" "phase=testing" "progress=$_rtp_seen/$_rtp_count" \
                "candidates=$_rtp_count" \
                "eta=$(( (_rtp_count - _rtp_seen) * 60 ))s"
        done
    ) &
    _rtp_monitor=$!

    ZAPRET_TEST_STRATEGIES="$_rtp_list_file" \
        sh "$MODPATH/system/bin/zapret" test > "$_rtp_test_log" 2>&1
    _rtp_rc=$?

    kill "$_rtp_monitor" 2>/dev/null || true
    wait "$_rtp_monitor" 2>/dev/null || true

    parse_test_results "$_rtp_test_log" "$_rtp_rc"
}

# Turn the tester's "@@RESULT OK <httpOk> <httpTot> <t12Ok> <t12Tot> <t13Ok>
# <t13Tot> <name>" markers into "<score> <total> <name>" lines, best first.
# Kept separate from the run so it is testable without a device.
parse_test_results() {
    _ptr_log="$1"
    _ptr_rc="${2:-0}"

    mkdir -p "$STATE_DIR" 2>/dev/null
    : > "$AUTOPILOT_RESULT_FILE" 2>/dev/null
    grep '^@@RESULT OK ' "$_ptr_log" 2>/dev/null | while IFS=' ' read -r _tag _status _h1 _h2 _t1 _t2 _t3 _t4 _name; do
        [ -n "$_name" ] || continue
        case "$_h1$_t1$_t3" in *[!0-9]*) continue ;; esac
        _score=$(( ${_h1:-0} + ${_t1:-0} + ${_t3:-0} ))
        _total=$(( ${_h2:-0} + ${_t2:-0} + ${_t4:-0} ))
        printf '%s %s %s\n' "$_score" "$_total" "$_name"
    done | sort -rn > "$AUTOPILOT_RESULT_FILE"

    autopilot_log "test pass finished (rc=$_ptr_rc) — results:"
    while IFS= read -r _ptr_line || [ -n "$_ptr_line" ]; do
        [ -n "$_ptr_line" ] && autopilot_log "  $_ptr_line"
    done < "$AUTOPILOT_RESULT_FILE"

    [ -s "$AUTOPILOT_RESULT_FILE" ]
}

best_from_results() {
    _bfr_name=""
    _bfr_score=0
    while IFS=' ' read -r _bfr_s _bfr_t _bfr_n || [ -n "$_bfr_n" ]; do
        [ -n "$_bfr_n" ] || continue
        case "$_bfr_s" in ''|*[!0-9]*) continue ;; esac
        if [ "$_bfr_s" -gt "$_bfr_score" ]; then
            _bfr_score="$_bfr_s"
            _bfr_name="$_bfr_n"
        fi
    done < "$AUTOPILOT_RESULT_FILE"
    [ -n "$_bfr_name" ] || return 1
    printf '%s %s\n' "$_bfr_score" "$_bfr_name"
}

apply_strategy() {
    _aps_name="$1"
    printf '%s\n' "$_aps_name" > "$CURRENT_STRATEGY_FILE" 2>/dev/null
    printf '%s\n' "$_aps_name" > "$AUTO_SELECTED_FILE" 2>/dev/null
    printf '%s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" > "$AUTOPILOT_LAST_FILE" 2>/dev/null
    printf '%s\n' "1" > "$AUTOPILOT_DONE_FILE" 2>/dev/null
    autopilot_log "applied strategy: $_aps_name"
    # Only re-arm when the payload is actually supposed to be up. If the user
    # stopped the service (or a test left it down), do not resurrect it.
    if payload_running; then
        restart_payload >/dev/null 2>&1 || autopilot_log "payload restart after apply failed"
    else
        autopilot_log "payload is stopped — strategy saved, not started"
    fi
    return 0
}

autopilot_run() {
    _ar_quick=0
    for _ar_arg in "$@"; do
        case "$_ar_arg" in
            --quick|quick) _ar_quick=1 ;;
        esac
    done

    ensure_layout 2>/dev/null || true
    ensure_default_config 2>/dev/null || true
    mkdir -p "$STATE_DIR" 2>/dev/null

    if pidfile_is_running "$AUTOPILOT_PID_FILE" && [ "$(pidfile_get "$AUTOPILOT_PID_FILE" 2>/dev/null)" != "$$" ]; then
        echo "- Autopilot already running"
        return 0
    fi

    AUTOPILOT_PID=$$
    write_pidfile "$AUTOPILOT_PID_FILE" "$AUTOPILOT_PID"
    trap 'remove_pidfile "$AUTOPILOT_PID_FILE"; ap_state stopped; exit 0' INT TERM

    : > "$AUTOPILOT_LOG" 2>/dev/null
    autopilot_log "autopilot started (quick=$_ar_quick)"

    # Without an engine binary the tester cannot run; say so once instead of
    # burning minutes and then reporting a vague failure.
    if [ ! -x "$ZAPRET_DIR/nfqws" ] && [ ! -x "$ZAPRET_DIR/nfqws2" ]; then
        autopilot_log "no engine binary (nfqws / nfqws2) — cannot test"
        ap_state "failed" "phase=preflight" "message=no-engine-binary" \
            "finished=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        remove_pidfile "$AUTOPILOT_PID_FILE"
        return 1
    fi

    build_candidates "$_ar_quick" > "$AUTOPILOT_CANDIDATES"
    if [ ! -s "$AUTOPILOT_CANDIDATES" ]; then
        autopilot_log "no candidates found in $STRATEGY_DIR"
        ap_state "failed" "message=no-strategies" "finished=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
        remove_pidfile "$AUTOPILOT_PID_FILE"
        return 1
    fi

    autopilot_log "candidates: $(tr '\n' ' ' < "$AUTOPILOT_CANDIDATES")"

    if run_test_pass "$AUTOPILOT_CANDIDATES"; then
        _ar_best="$(best_from_results)"
        if [ -n "$_ar_best" ]; then
            _ar_score="${_ar_best%% *}"
            _ar_name="${_ar_best#* }"
            if [ "$_ar_score" -gt 0 ] 2>/dev/null; then
                autopilot_log "winner: $_ar_name (score $_ar_score)"
                ap_state "applying" "phase=apply" "best=$_ar_name" "score=$_ar_score" \
                    "finished=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
                apply_strategy "$_ar_name"
                ap_state "done" "phase=done" "best=$_ar_name" "score=$_ar_score" \
                    "message=stock-strategy-works" \
                    "finished=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
                remove_pidfile "$AUTOPILOT_PID_FILE"
                return 0
            fi
        fi
    fi

    # Nothing stock worked. Write and test a custom ladder.
    autopilot_log "no stock strategy passed — generating custom strategies"
    ap_state "running" "phase=custom" "message=generating-custom" \
        "started=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"

    write_custom_strategies > "$AUTOPILOT_CANDIDATES"
    if [ ! -s "$AUTOPILOT_CANDIDATES" ]; then
        autopilot_log "custom generator produced nothing"
        ap_state "failed" "phase=custom" "message=custom-generator-empty"
        remove_pidfile "$AUTOPILOT_PID_FILE"
        return 1
    fi

    if run_test_pass "$AUTOPILOT_CANDIDATES"; then
        _ar_best="$(best_from_results)"
        if [ -n "$_ar_best" ]; then
            _ar_score="${_ar_best%% *}"
            _ar_name="${_ar_best#* }"
            if [ "$_ar_score" -gt 0 ] 2>/dev/null; then
                autopilot_log "custom winner: $_ar_name (score $_ar_score)"
                apply_strategy "$_ar_name"
                ap_state "done" "phase=done" "best=$_ar_name" "score=$_ar_score" \
                    "message=custom-strategy-works" \
                    "finished=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
                remove_pidfile "$AUTOPILOT_PID_FILE"
                return 0
            fi
        fi
    fi

    autopilot_log "no strategy worked on this network — keeping the current one"
    ap_state "failed" "phase=done" "message=no-strategy-worked" \
        "current=$(config_value "$CURRENT_STRATEGY_FILE" "general_z2")" \
        "finished=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    remove_pidfile "$AUTOPILOT_PID_FILE"
    return 1
}

autopilot_status() {
    echo "Strategy autopilot"
    if pidfile_is_running "$AUTOPILOT_PID_FILE"; then
        echo "  State: running (pid $(pidfile_get "$AUTOPILOT_PID_FILE" 2>/dev/null))"
    else
        echo "  State: idle"
    fi
    if [ -f "$AUTOPILOT_STATE" ]; then
        while IFS= read -r _ast_line || [ -n "$_ast_line" ]; do
            [ -n "$_ast_line" ] || continue
            printf '  %s\n' "$_ast_line"
        done < "$AUTOPILOT_STATE"
    fi
    echo "  Current strategy: $(config_value "$CURRENT_STRATEGY_FILE" "general_z2")"
    echo "  Auto-selected: $(cat "$AUTO_SELECTED_FILE" 2>/dev/null || echo none)"
    if [ -f "$AUTOPILOT_LOG" ]; then
        echo "  Log tail ($AUTOPILOT_LOG):"
        tail -n 8 "$AUTOPILOT_LOG" 2>/dev/null | sed 's/^/    /'
    fi
    return 0
}

# Only act when executed directly (see guard.sh for the rationale).
case "$0" in
    *autopilot.sh) ;;
    *) return 0 2>/dev/null || exit 0 ;;
esac

case "$1" in
    start)
        shift
        ensure_default_config 2>/dev/null || true
        if pidfile_is_running "$AUTOPILOT_PID_FILE"; then
            echo "- Autopilot already running"
            exit 0
        fi
        spawn_detached "sh '$CORE_DIR/autopilot.sh' run $*" >/dev/null 2>&1 || true
        echo "- Autopilot started in background (this can take several minutes)"
        ;;
    run)
        shift
        autopilot_run "$@"
        ;;
    status)
        autopilot_status
        ;;
    stop)
        pkill -TERM -f "$CORE_DIR/autopilot.sh" >/dev/null 2>&1 || true
        pkill -TERM -f "$MODPATH/system/bin/zapret test" >/dev/null 2>&1 || true
        remove_pidfile "$AUTOPILOT_PID_FILE"
        ap_state "stopped" "message=stopped-by-user"
        echo "- Autopilot stopped"
        ;;
    *)
        echo "usage: autopilot.sh [start|run|status|stop] [--quick]"
        exit 1
        ;;
esac
