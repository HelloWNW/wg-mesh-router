#!/usr/bin/env bash
set -euo pipefail

# ===========================================================================
# 3-slot WireGuard manager — state-machine edition
#
# Slot states: HEALTHY | DEGRADED | RECONNECTING | EXHAUSTED
#
# Health check is TWO-LAYER:
#   Layer 1 (LOCAL_CHECK_INTERVAL):  nc port-probe to singbox SOCKS5 port
#                                     → instant fail if singbox is down
#   Layer 2 (EXTERNAL_CHECK_INTERVAL): curl through SOCKS5 to external URL
#                                      → detects tunnel/routing failures
#
# Per-slot state files + per-slot locks → parallel checks, no cross-blocking.
# Reconnect worker runs in background; health loop skips RECONNECTING slots.
# Reconnect timeout prevents stuck flags.
#
# IMPORTANT: all counters use  x=$(( x + 1 ))  NOT  (( x++ ))  (set -e safe).
# ===========================================================================

MAIN_DIR="${MAIN_DIR:-/wireguard/main}"
SUB_DIR="${SUB_DIR:-/wireguard/sub}"
WG_ROOT="${WG_ROOT:-/wireguard}"
TRAFFIC_STATE="${TRAFFIC_STATE:-/wireguard/traffic_state.json}"
ROTATE_REQUEST_FILE="${ROTATE_REQUEST_FILE:-/wireguard/rotate.request}"

SLOTS="1 2 3"
SINGBOX_PREFIX="${SINGBOX_PREFIX:-singbox}"
SINGBOX_SUFFIX="${SINGBOX_SUFFIX:-}"

# --- timing ------------------------------------------------------------------
LOCAL_CHECK_INTERVAL="${LOCAL_CHECK_INTERVAL:-1}"       # nc probe interval (s)
EXTERNAL_CHECK_INTERVAL="${EXTERNAL_CHECK_INTERVAL:-10}" # curl probe interval (s)
LOCAL_FAILS_THRESHOLD="${LOCAL_FAILS_THRESHOLD:-2}"     # local fails → switch traffic
EXTERNAL_FAILS_THRESHOLD="${EXTERNAL_FAILS_THRESHOLD:-2}" # external fails → failover
RETRY_INTERVAL="${RETRY_INTERVAL:-40}"                  # post-restart settle wait (s)
RECONNECT_TIMEOUT="${RECONNECT_TIMEOUT:-120}"           # max reconnect duration (s)
COMMAND_POLL="${COMMAND_POLL:-2}"

# --- endpoints ---------------------------------------------------------------
CHECK_URL="${CHECK_URL:-https://ifconfig.me/ip}"
CHECK_TIMEOUT="${CHECK_TIMEOUT:-8}"

# --- container / discord -----------------------------------------------------
DISCORD_WEBHOOK="${DISCORD_WEBHOOK:-}"
HOSTNAME_LABEL="${HOSTNAME:-wg-mesh-router}"
ORDER_BIN="${ORDER_BIN:-/usr/local/bin/order.py}"
GEN_BIN="${GEN_BIN:-/usr/local/bin/gen_singbox_config.py}"
CONTROL_BIN="${CONTROL_BIN:-/usr/local/bin/control.py}"
CONTROL_PORT="${CONTROL_PORT:-9000}"

export MAIN_DIR SUB_DIR WG_ROOT TRAFFIC_STATE ROTATE_REQUEST_FILE CONTROL_PORT

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ---------------------------------------------------------------------------
# Per-slot path helpers
# ---------------------------------------------------------------------------
slot_dir()         { echo "$WG_ROOT/active-$1"; }
slot_conf()        { echo "$WG_ROOT/active-$1/active$1.conf"; }
slot_config_json() { echo "$WG_ROOT/active-$1/config.json"; }
slot_vpn_state()   { echo "$WG_ROOT/active-$1/vpn_state.json"; }
slot_fsm_state()   { echo "$WG_ROOT/active-$1/fsm_state.json"; }  # HEALTHY/DEGRADED/…
slot_lock()        { echo "/var/lock/wg-slot-$1.lock"; }
slot_container()   { echo "${SINGBOX_PREFIX}-$1${SINGBOX_SUFFIX}"; }
slot_port()        { echo "$(( 1080 + $1 ))"; }
slot_socks()       { echo "socks5h://$(slot_container "$1"):$(slot_port "$1")"; }

# ---------------------------------------------------------------------------
# Discord
# ---------------------------------------------------------------------------
send_discord() {
    local title="$1" msg="$2" color="${3:-3447003}"
    [[ -z "$DISCORD_WEBHOOK" ]] && { log "[Discord] webhook not set, skipping"; return 0; }
    local ts escaped json attempt=1
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    escaped=$(printf '%b' "$msg" | sed 's/\\/\\\\/g; s/"/\\"/g' \
              | awk '{printf "%s\\n",$0}' | sed 's/\\n$//')
    json="{\"embeds\":[{\"title\":\"${title}\",\"description\":\"${escaped}\",\"color\":${color},\"timestamp\":\"${ts}\",\"footer\":{\"text\":\"${HOSTNAME_LABEL}\"}}]}"
    while [[ $attempt -le 6 ]]; do
        curl -sf -X POST "$DISCORD_WEBHOOK" -H "Content-Type: application/json" \
             -d "$json" >/dev/null 2>&1 \
            && { log "[Discord] sent: ${title}"; return 0; }
        sleep 6; attempt=$(( attempt + 1 ))
    done
    log "[Discord] gave up: ${title}"
}

# ---------------------------------------------------------------------------
# JSON state helpers  (atomic write via tmp+mv)
# ---------------------------------------------------------------------------
read_json_val() {  # file key
    [[ -f "$1" ]] || { echo ""; return 0; }
    python3 -c "import json,sys;print(json.load(open('$1')).get('$2',''))" 2>/dev/null || echo ""
}
read_slot_val()    { read_json_val "$(slot_vpn_state "$1")" "$2"; }
read_traffic_val() { read_json_val "$TRAFFIC_STATE" "$1"; }
read_fsm()         { read_json_val "$(slot_fsm_state "$1")" "$2"; }  # key for slot

atomic_write() {  # path content
    local tmp; tmp="$1.tmp.$$"
    printf '%s\n' "$2" > "$tmp"
    mv "$tmp" "$1"
}

write_fsm() {  # slot state [reconnect_started_at]
    local n="$1" state="$2" rsa="${3:-}"
    local now; now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    [[ -z "$rsa" ]] && rsa=$(read_fsm "$n" reconnect_started_at)
    atomic_write "$(slot_fsm_state "$n")" \
        "{\"state\":\"${state}\",\"reconnect_started_at\":\"${rsa}\",\"updated\":\"${now}\"}"
}

write_slot_vpn_state() {  # slot name pool entry exit total
    atomic_write "$(slot_vpn_state "$1")" \
        "$(printf '{"slot":%s,"current_profile":"%s","pool":"%s","entry":"%s","exit":"%s","total_switches":%s,"last_switch":"%s"}' \
            "$1" "$2" "$3" "$4" "$5" "${6:-0}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')")"
}

# ---------------------------------------------------------------------------
# Traffic pointer
# ---------------------------------------------------------------------------
write_traffic_state() {  # slot
    local n="$1" ip gen
    ip=$(slot_ip "$n")
    gen=$(read_traffic_val generation); gen=$(( ${gen:-0} + 1 ))
    atomic_write "$TRAFFIC_STATE" \
        "$(printf '{"traffic_slot":%s,"target_ip":"%s","target_port":%s,"generation":%s,"last_switch":"%s"}' \
            "$n" "$ip" "$(slot_port "$n")" "$gen" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')")"
    log "[traffic] -> slot${n} (${ip}:$(slot_port "$n"), gen ${gen})"
}

switch_traffic() {  # slot reason
    local n="$1" reason="${2:-}"
    local prev; prev=$(read_traffic_val traffic_slot)
    write_traffic_state "$n"
    local ip; ip=$(slot_ip_exit "$n")
    send_discord "TRAFFIC : slot${prev:-?} -> slot${n}" \
        "Reason: ${reason}\nExit IP: ${ip}" 16776960
}

healthy_other_slot() {  # not_this -> slot number or ""
    local me="$1"
    for n in $SLOTS; do
        [[ "$n" == "$me" ]] && continue
        local st; st=$(read_fsm "$n" state)
        [[ "$st" == "HEALTHY" ]] && { echo "$n"; return 0; }
    done
    echo ""
}

# ---------------------------------------------------------------------------
# Docker / network helpers
# ---------------------------------------------------------------------------
slot_ip() {
    docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' \
        "$(slot_container "$1")" 2>/dev/null | head -1 || echo ""
}

# ---------------------------------------------------------------------------
# Health probes
# ---------------------------------------------------------------------------
# Layer 1: local port probe (fast, no external traffic)
slot_local_ok() {
    local host; host=$(slot_container "$1")
    local port; port=$(slot_port "$1")
    nc -z -w1 "$host" "$port" >/dev/null 2>&1
}

# Layer 2: external curl through SOCKS5
slot_external_ok() {
    curl -fsS -x "$(slot_socks "$1")" --max-time "$CHECK_TIMEOUT" \
         "$CHECK_URL" >/dev/null 2>&1
}

slot_ip_exit() {
    curl -fsS -x "$(slot_socks "$1")" --max-time "$CHECK_TIMEOUT" \
         "$CHECK_URL" 2>/dev/null || echo "unknown"
}

# ---------------------------------------------------------------------------
# Activation
# ---------------------------------------------------------------------------
activate_slot() {  # slot conf name pool
    local n="$1" conf="$2" name="$3" pool="$4"
    mkdir -p "$(slot_dir "$n")"
    log "[slot${n}:${name}] generating config (pool: ${pool})"
    if ! cp "$conf" "$(slot_conf "$n")"; then
        log "[slot${n}:${name}] FAILED writing conf (writable?)"; return 1
    fi
    if ! python3 "$GEN_BIN" "$conf" "$(slot_port "$n")" --out "$(slot_config_json "$n")"; then
        log "[slot${n}:${name}] FAILED generating sing-box config"; return 1
    fi
    docker restart "$(slot_container "$n")" >/dev/null 2>&1 \
        && log "[slot${n}:${name}] $(slot_container "$n") restarted" \
        || log "[slot${n}:${name}] docker restart failed"
    sleep "$RETRY_INTERVAL"
    return 0
}

# ---------------------------------------------------------------------------
# Exit exclusion helpers
# ---------------------------------------------------------------------------
other_slots_exits() {  # this_slot -> comma-separated exits of others
    local me="$1" out="" e
    for n in $SLOTS; do
        [[ "$n" == "$me" ]] && continue
        e=$(read_slot_val "$n" exit); [[ -n "$e" ]] && out="${out:+$out,}$e"
    done
    echo "$out"
}
all_slots_exits() {
    local out="" e
    for n in $SLOTS; do e=$(read_slot_val "$n" exit); [[ -n "$e" ]] && out="${out:+$out,}$e"; done
    echo "$out"
}

# ---------------------------------------------------------------------------
# connect_slot  (runs in background reconnect worker)
# Sets FSM to RECONNECTING before starting, HEALTHY on success, EXHAUSTED if all fail.
# ---------------------------------------------------------------------------
connect_slot() {  # slot reason
    local n="$1" reason="${2:-}"
    local now; now=$(date +%s)
    write_fsm "$n" RECONNECTING "$now"

    local pe px excl total
    pe=$(read_slot_val "$n" entry); px=$(read_slot_val "$n" exit)
    excl=$(other_slots_exits "$n")
    total=$(read_slot_val "$n" total_switches); total="${total:-0}"
    [[ -n "$reason" ]] && total=$(( total + 1 ))
    log "[slot${n}] connect_slot (reason: ${reason:-initial}, exclude: ${excl:-none})"

    local any=0
    while IFS=$'\t' read -r pool path name entry exit_; do
        [[ -z "${path:-}" ]] && continue
        any=1

        # Check reconnect timeout (another worker may have superseded us)
        local rsa elapsed
        rsa=$(read_fsm "$n" reconnect_started_at)
        elapsed=$(( $(date +%s) - ${rsa:-$now} ))
        if [[ "$elapsed" -gt "$RECONNECT_TIMEOUT" ]]; then
            log "[slot${n}] reconnect timed out after ${elapsed}s, aborting"
            write_fsm "$n" EXHAUSTED ""
            send_discord "SLOT${n} : ERROR" "Reconnect timed out after ${elapsed}s" 16711680
            return 1
        fi

        activate_slot "$n" "$path" "$name" "$pool" || continue
        if slot_external_ok "$n"; then
            local ip; ip=$(slot_ip_exit "$n")
            log "[slot${n}:${name}] CONNECTED (pool: ${pool}, exit IP: ${ip})"
            send_discord "SLOT${n} : CONNECTED" \
                "Profile: ${name}\nPool: ${pool}\nExit IP: ${ip}\nEntry: ${entry}" 65280
            write_slot_vpn_state "$n" "$name" "$pool" "$entry" "$exit_" "$total"
            write_fsm "$n" HEALTHY ""
            # if this slot was awaited as traffic target, refresh pointer IP
            local ts; ts=$(read_traffic_val traffic_slot)
            [[ "$ts" == "$n" ]] && write_traffic_state "$n"
            return 0
        fi
        log "[slot${n}:${name}] external check failed, next..."
    done < <(python3 "$ORDER_BIN" "$pe" "$px" "$excl")

    if [[ "$any" -eq 0 ]]; then
        log "[slot${n}] no conf files found"
    fi
    log "[slot${n}] all candidates exhausted"
    write_fsm "$n" EXHAUSTED ""
    send_discord "SLOT${n} : ERROR" \
        "All profiles exhausted\nExclude exits: ${excl:-none}" 16711680
    return 1
}

# ---------------------------------------------------------------------------
# reconnect_worker  (spawned from health loop; per-slot lock protects re-entry)
# ---------------------------------------------------------------------------
reconnect_worker() {  # slot reason
    local n="$1" reason="$2"
    local lockfile; lockfile=$(slot_lock "$n")
    exec 9>"$lockfile"
    if ! flock -n 9; then
        log "[slot${n}] reconnect already in progress, skipping"
        return 0
    fi
    connect_slot "$n" "$reason" || true
    flock -u 9
}

# ---------------------------------------------------------------------------
# Per-slot health check (called in parallel from health_loop)
# ---------------------------------------------------------------------------
# Counters stored in files (background subshell can't share bash arrays)
slot_fail_file()     { echo "/tmp/wg-fails-${1}.txt"; }
slot_ext_tick_file() { echo "/tmp/wg-ext-tick-${1}.txt"; }

inc_local_fails() {
    local n="$1" v
    v=$(cat "$(slot_fail_file "$n")" 2>/dev/null || echo 0)
    echo $(( v + 1 )) > "$(slot_fail_file "$n")"
    echo $(( v + 1 ))
}
reset_local_fails() { echo 0 > "$(slot_fail_file "$1")"; }
get_local_fails()   { cat "$(slot_fail_file "$1")" 2>/dev/null || echo 0; }

inc_ext_tick() {
    local n="$1" v
    v=$(cat "$(slot_ext_tick_file "$n")" 2>/dev/null || echo 0)
    echo $(( v + 1 )) > "$(slot_ext_tick_file "$1")"
    echo $(( v + 1 ))
}
reset_ext_tick() { echo 0 > "$(slot_ext_tick_file "$1")"; }
get_ext_tick()   { cat "$(slot_ext_tick_file "$1")" 2>/dev/null || echo 0; }

check_slot() {  # slot  (runs in background subshell)
    local n="$1"
    local state; state=$(read_fsm "$n" state)

    # Skip if reconnecting / exhausted
    if [[ "$state" == "RECONNECTING" ]]; then
        # Check for stuck reconnect (timeout guard)
        local rsa elapsed
        rsa=$(read_fsm "$n" reconnect_started_at)
        if [[ -n "$rsa" ]]; then
            elapsed=$(( $(date +%s) - rsa ))
            if [[ "$elapsed" -gt "$RECONNECT_TIMEOUT" ]]; then
                log "[slot${n}] reconnect hung (${elapsed}s) — forcing EXHAUSTED"
                write_fsm "$n" EXHAUSTED ""
                send_discord "SLOT${n} : WARNING" \
                    "Reconnect hung for ${elapsed}s\nForced to EXHAUSTED" 16776960
            fi
        fi
        return 0
    fi
    [[ "$state" == "EXHAUSTED" ]] && return 0

    # ----- Layer 1: local port probe -----
    if ! slot_local_ok "$n"; then
        local fails; fails=$(inc_local_fails "$n")
        log "[slot${n}] local probe failed (#${fails})"
        if [[ "$fails" -ge "$LOCAL_FAILS_THRESHOLD" ]]; then
            reset_local_fails "$n"
            reset_ext_tick "$n"
            write_fsm "$n" RECONNECTING "$(date +%s)"
            log "[slot${n}] local fails threshold reached → RECONNECTING"
            # Move traffic away immediately if this is the current slot
            local ts; ts=$(read_traffic_val traffic_slot)
            if [[ "$ts" == "$n" ]]; then
                local m; m=$(healthy_other_slot "$n")
                if [[ -n "$m" ]]; then
                    switch_traffic "$m" "slot${n} local probe failed"
                else
                    log "[slot${n}] no healthy alternate for traffic"
                    send_discord "SLOT${n} : WARNING" \
                        "Local probe failed, no healthy alternate slot" 16776960
                fi
            fi
            send_discord "SLOT${n} : FAILOVER" "Local probe consecutive failures" 16776960
            reconnect_worker "$n" "local probe failures" &
        fi
        return 0
    fi
    reset_local_fails "$n"

    # ----- Layer 2: external check (every EXTERNAL_CHECK_INTERVAL local ticks) -----
    local ext_ticks; ext_ticks=$(inc_ext_tick "$n")
    local ext_every; ext_every=$(( EXTERNAL_CHECK_INTERVAL / LOCAL_CHECK_INTERVAL ))
    [[ "$ext_every" -lt 1 ]] && ext_every=1
    if [[ $(( ext_ticks % ext_every )) -ne 0 ]]; then
        # Not time for external check yet; mark healthy if FSM was DEGRADED
        [[ "$state" == "DEGRADED" ]] && return 0
        [[ "$state" != "HEALTHY" ]] && write_fsm "$n" HEALTHY ""
        return 0
    fi

    if ! slot_external_ok "$n"; then
        write_fsm "$n" DEGRADED ""
        local ext_fail_file="/tmp/wg-ext-fails-${n}.txt"
        local ef; ef=$(cat "$ext_fail_file" 2>/dev/null || echo 0)
        ef=$(( ef + 1 ))
        echo "$ef" > "$ext_fail_file"
        log "[slot${n}] external check failed (#${ef})"
        if [[ "$ef" -ge "$EXTERNAL_FAILS_THRESHOLD" ]]; then
            echo 0 > "$ext_fail_file"
            reset_ext_tick "$n"
            write_fsm "$n" RECONNECTING "$(date +%s)"
            local ts; ts=$(read_traffic_val traffic_slot)
            if [[ "$ts" == "$n" ]]; then
                local m; m=$(healthy_other_slot "$n")
                if [[ -n "$m" ]]; then
                    switch_traffic "$m" "slot${n} external check failed"
                else
                    log "[slot${n}] no healthy alternate"
                    send_discord "SLOT${n} : WARNING" \
                        "External check failed, no healthy alternate slot" 16776960
                fi
            fi
            send_discord "SLOT${n} : FAILOVER" "External check consecutive failures" 16776960
            reconnect_worker "$n" "external check failures" &
        fi
    else
        rm -f "/tmp/wg-ext-fails-${n}.txt"
        if [[ "$state" != "HEALTHY" ]]; then
            write_fsm "$n" HEALTHY ""
            log "[slot${n}] back to HEALTHY"
        fi
    fi
}

# ---------------------------------------------------------------------------
# health_loop  — parallel per-slot checks
# ---------------------------------------------------------------------------
health_loop() {
    # init counter files
    for n in $SLOTS; do
        reset_local_fails "$n"
        reset_ext_tick "$n"
        echo 0 > "/tmp/wg-ext-fails-${n}.txt"
    done
    log "[health] loop started (local every ${LOCAL_CHECK_INTERVAL}s, external every ${EXTERNAL_CHECK_INTERVAL}s)"
    while true; do
        sleep "$LOCAL_CHECK_INTERVAL"
        for n in $SLOTS; do
            check_slot "$n" &
        done
        wait
    done
}

# ---------------------------------------------------------------------------
# On-demand rotate
# ---------------------------------------------------------------------------
rotate_traffic() {  # reason
    local reason="${1:-on-demand}"
    local n; n=$(read_traffic_val traffic_slot); n="${n:-1}"
    local cur_name cur_pool cur_entry cur_exit excl total
    cur_name=$(read_slot_val "$n" current_profile); cur_name="${cur_name:-none}"
    cur_pool=$(read_slot_val "$n" pool); cur_pool="${cur_pool:-main}"
    cur_entry=$(read_slot_val "$n" entry)
    cur_exit=$(read_slot_val "$n" exit)
    excl=$(all_slots_exits)
    total=$(read_slot_val "$n" total_switches); total=$(( ${total:-0} + 1 ))
    log "[control] rotate slot${n} (cur_exit: ${cur_exit:-none}, exclude: ${excl:-none})"
    send_discord "SLOT${n} : ROTATE" \
        "Current: ${cur_name}\nReason: ${reason}" 10181046

    local backup; backup="$(slot_dir "$n")/.previous.conf"
    [[ -f "$(slot_conf "$n")" ]] && cp "$(slot_conf "$n")" "$backup" || true

    local tried=0
    while IFS=$'\t' read -r pool path name entry exit_; do
        [[ -z "${path:-}" ]] && continue
        tried=$(( tried + 1 ))
        activate_slot "$n" "$path" "$name" "$pool" || continue
        if slot_external_ok "$n"; then
            local ip; ip=$(slot_ip_exit "$n")
            log "[slot${n}:${name}] ROTATED (pool: ${pool}, exit IP: ${ip})"
            send_discord "SLOT${n} : ROTATED" \
                "Profile: ${name}\nPool: ${pool}\nExit IP: ${ip}" 65280
            write_slot_vpn_state "$n" "$name" "$pool" "$entry" "$exit_" "$total"
            write_fsm "$n" HEALTHY ""
            write_traffic_state "$n"
            rm -f "$backup"; return 0
        fi
        log "[slot${n}:${name}] failed, next..."
    done < <(python3 "$ORDER_BIN" "$cur_entry" "$cur_exit" "$excl")

    if [[ "$tried" -eq 0 ]]; then
        local m; m=$(healthy_other_slot "$n")
        if [[ -n "$m" ]]; then
            log "[control] no new exit; pointing traffic to slot${m}"
            switch_traffic "$m" "rotate: no new exit"
            rm -f "$backup"; return 0
        fi
        log "[control] no new exit and no healthy alternate; staying on slot${n}"
        send_discord "SLOT${n} : ROTATE SKIPPED" \
            "No new exit profile and no healthy alternate" 16776960
        rm -f "$backup"; return 0
    fi

    # Tried but failed → restore
    if [[ -f "$backup" ]]; then
        log "[control] restore previous profile for slot${n} (${cur_name})"
        cp "$backup" "$(slot_conf "$n")" || true
        python3 "$GEN_BIN" "$(slot_conf "$n")" "$(slot_port "$n")" \
            --out "$(slot_config_json "$n")" || true
        docker restart "$(slot_container "$n")" >/dev/null 2>&1 || true
        sleep "$RETRY_INTERVAL"
        if slot_external_ok "$n"; then
            write_slot_vpn_state "$n" "$cur_name" "$cur_pool" "$cur_entry" "$cur_exit" "$total"
            write_fsm "$n" HEALTHY ""
            write_traffic_state "$n"
            send_discord "SLOT${n} : ROTATE FALLBACK" \
                "Restored profile: ${cur_name}" 16776960
            rm -f "$backup"; return 0
        fi
    fi
    rm -f "$backup"
    local m; m=$(healthy_other_slot "$n")
    [[ -n "$m" ]] && switch_traffic "$m" "rotate: restore failed"
    return 0
}

# ---------------------------------------------------------------------------
# command_loop
# ---------------------------------------------------------------------------
command_loop() {
    log "[control] command watcher started (poll ${COMMAND_POLL}s)"
    while true; do
        if [[ -f "$ROTATE_REQUEST_FILE" ]]; then
            rm -f "$ROTATE_REQUEST_FILE"
            rotate_traffic "on-demand request" || log "[control] rotate error"
        fi
        sleep "$COMMAND_POLL"
    done
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
    for n in $SLOTS; do mkdir -p "$(slot_dir "$n")"; done
    rm -f "$ROTATE_REQUEST_FILE"
    local mc sc
    mc=$(find "$MAIN_DIR" -name '*.conf' 2>/dev/null | wc -l)
    sc=$(find "$SUB_DIR"  -name '*.conf' 2>/dev/null | wc -l)
    log "=== 3-slot WireGuard manager started === main:${mc} sub:${sc}"

    python3 "$CONTROL_BIN" &
    log "[control] HTTP server on :${CONTROL_PORT}"

    # Initial connect: slots 1→2→3 sequentially (distinct exits)
    local connected=""
    for n in $SLOTS; do
        write_fsm "$n" RECONNECTING "$(date +%s)"
        if connect_slot "$n" ""; then
            connected="${connected} ${n}"
        fi
    done

    # Point traffic at the lowest connected slot
    local first=""
    for n in $SLOTS; do
        if [[ " $connected " == *" $n "* ]]; then first="$n"; break; fi
    done
    if [[ -n "$first" ]]; then
        write_traffic_state "$first"
    else
        log "no slot connected at startup"
        send_discord "ERROR" "No slot connected at startup" 16711680
    fi

    local summary=""
    for n in $SLOTS; do
        local prof st
        prof=$(read_slot_val "$n" current_profile); prof="${prof:-none}"
        st=$(read_fsm "$n" state); st="${st:-UNKNOWN}"
        summary="${summary}Slot ${n}: ${prof} [${st}]\n"
    done
    send_discord "STARTED" "${summary}Traffic -> slot ${first:-none}" 3447003

    command_loop &
    health_loop
}

main "$@"
