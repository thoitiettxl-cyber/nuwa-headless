#!/system/bin/sh
# Android mksh. Single-owner supervisor for Nuwa Android Headless Server Mode v2.
MOD=${0%/*}
RUN=/dev/nuwa-headless
CONF=$MOD/config.conf
LOG=$MOD/headless.log
CLOCK=/proc/uptime
WPA_BIN=/vendor/bin/hw/wpa_supplicant
WPA_CLI=/vendor/bin/wpa_cli
WPA_SOCK=/data/vendor/wifi/wpa/sockets
WPA_CONF=/data/vendor/wifi/wpa/nuwa_headless.conf
WIFI_XML=/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml
RT_TABLES=/data/misc/net/rt_tables
IW_BIN=/system/bin/iw
# Never stop vendor.qti.hardware.display.composer-service (onrestart restarts surfaceflinger),
# netd (onrestart restarts zygote), sensors-hal-multihal, thermal, or KGSL/GPU services.
STOP_SVCS="surfaceflinger audioserver cameraserver media mediaextractor mediametrics media.swcodec wifidisplayhalservice vendor.sensor-notifier"

umask 077
mkdir -p "$RUN" || exit 1
# mksh sets FD_CLOEXEC on extra descriptors; pass the open descriptor as stdin for Toybox flock.
exec 9>>"$RUN/owner"
flock -n 0 <&9 || exit 1
for pipe in commands reply; do
    [ -p "$RUN/$pipe" ] || mkfifo "$RUN/$pipe" || exit 1
done
exec 7<>"$RUN/commands"

now_mono() {
    typeset up= rest
    read -r up rest < "$CLOCK" 2>/dev/null
    [ -n "$up" ] || return 1
    now=${up%%.*}
}

log() {
    print -r -- "[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || print -r -- "$now")] $*" >> "$LOG"
    typeset lines
    lines=$(wc -l < "$LOG" 2>/dev/null)
    if [ -n "$lines" ] && (( lines > 500 )); then
        tail -n 300 "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"
    fi
}

# Validate configuration safely without sourcing untrusted shell expressions.
load_conf() {
    enabled=1
    boot_delay=90
    poll=30
    gw_fail_reconnect=2
    gw_fail_fallback=5
    max_fallbacks=3
    require_ds=1
    container_subnet=172.28.0.0/16
    wakelock=nuwa_headless
    [ -f "$CONF" ] || return 0
    typeset key val
    while IFS='=' read -r key val; do
        case $key in ''|'#'*) continue ;; esac
        case $key in
            ENABLED)
                case $val in 0|1) enabled=$val ;; esac ;;
            BOOT_DELAY_SEC)
                case $val in ''|*[!0-9]*) ;; *) (( val <= 3600 )) && boot_delay=$val ;; esac ;;
            POLL_SEC)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 5 && val <= 300 )) && poll=$val ;; esac ;;
            GW_FAIL_RECONNECT)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 1 && val <= 20 )) && gw_fail_reconnect=$val ;; esac ;;
            GW_FAIL_FALLBACK)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 2 && val <= 60 )) && gw_fail_fallback=$val ;; esac ;;
            MAX_FALLBACKS_PER_HOUR)
                case $val in ''|*[!0-9]*) ;; *) (( val >= 1 && val <= 20 )) && max_fallbacks=$val ;; esac ;;
            REQUIRE_DROIDSPACES)
                case $val in 0|1) require_ds=$val ;; esac ;;
            CONTAINER_SUBNET)
                case $val in [0-9]*.[0-9]*.[0-9]*.[0-9]*/[0-9]*) container_subnet=$val ;; esac ;;
            WAKELOCK_NAME)
                case $val in ''|*[!A-Za-z0-9_.-]*) ;; *) wakelock=$val ;; esac ;;
        esac
    done < "$CONF"
    (( gw_fail_fallback <= gw_fail_reconnect )) && gw_fail_fallback=$((gw_fail_reconnect + 1))
}

ack() {
    [ -n "$token" ] || return 0
    print -r -- "$token $1" 6<>"$RUN/reply" >&6
    token=
}

# Only rewrite $RUN/status when state/fields change; update lightweight heartbeat every tick (0 forks).
publish() {
    now_mono || now=0
    print -r -- "$now" > "$RUN/heartbeat"
    typeset sig="$state|$reason|$wlan_cidr|$wlan_gw|$wlan_tbl_id|$ssid|$fail_count|$fallback_count|$wpa_pid|$ds_ok"
    if [ "$sig" != "$last_pub_sig" ]; then
        print -r -- "PID=$$
STATE=$state
REASON=$reason
UPDATED_MONO=$now
WLAN_CIDR=$wlan_cidr
WLAN_GW=$wlan_gw
WLAN_TABLE_ID=$wlan_tbl_id
WLAN_TABLE_NAME=$wlan_tbl_name
SSID=$ssid
WPA_PID=$wpa_pid
DS_OK=$ds_ok
FAIL_COUNT=$fail_count
FALLBACK_COUNT=$fallback_count" > "$RUN/status.tmp" && mv -f "$RUN/status.tmp" "$RUN/status"
        last_pub_sig=$sig
    fi
}

save_net_state() {
    print -r -- "ssid=$ssid
wlan_cidr=$wlan_cidr
wlan_ip=$wlan_ip
wlan_gw=$wlan_gw
wlan_net=$wlan_net
wlan_tbl_id=$wlan_tbl_id
wlan_tbl_name=$wlan_tbl_name" > "$RUN/net.state"
    chmod 600 "$RUN/net.state"
}

load_net_state() {
    [ -f "$RUN/net.state" ] || return 1
    typeset k v
    while IFS='=' read -r k v; do
        case $k in
            ssid) ssid=$v ;;
            wlan_cidr) wlan_cidr=$v ;;
            wlan_ip) wlan_ip=$v ;;
            wlan_gw) wlan_gw=$v ;;
            wlan_net) wlan_net=$v ;;
            wlan_tbl_id) wlan_tbl_id=$v ;;
            wlan_tbl_name) wlan_tbl_name=$v ;;
        esac
    done < "$RUN/net.state"
    return 0
}

# --- Pure-mksh zero-fork telemetry helpers ---

wakelock_held() {
    typeset wl=
    IFS= read -r wl < /sys/power/wake_lock 2>/dev/null
    case " $wl " in
        *" $wakelock "*) return 0 ;;
        *) return 1 ;;
    esac
}

iface_is_up() {
    typeset op=
    IFS= read -r op < "/sys/class/net/$1/operstate" 2>/dev/null
    [ "$op" = up ]
}

ip_forward_enabled() {
    typeset fwd=
    IFS= read -r fwd < /proc/sys/net/ipv4/ip_forward 2>/dev/null
    [ "$fwd" = 1 ]
}

proc_start_time() {
    typeset pid=$1 statline= after
    IFS= read -r statline < "/proc/$pid/stat" 2>/dev/null
    [ -n "$statline" ] || return 1
    after=${statline#*) }
    set -- $after
    # Field 22 of /proc/pid/stat is field 20 after "(comm) "
    [ -n "${20}" ] || return 1
    REPLY=${20}
}

# Verify owned standalone wpa_supplicant using PID + comm + starttime (0 forks, PID-reuse safe).
wpa_owned_alive() {
    [ -n "$wpa_pid" ] && [ -n "$wpa_start" ] || return 1
    typeset comm=
    IFS= read -r comm < "/proc/$wpa_pid/comm" 2>/dev/null
    [ "$comm" = wpa_supplicant ] || return 1
    proc_start_time "$wpa_pid" || return 1
    [ "$REPLY" = "$wpa_start" ]
}

save_wpa_owner() {
    if [ -n "$wpa_pid" ] && [ -n "$wpa_start" ]; then
        print -r -- "$wpa_pid $wpa_start" > "$RUN/wpa.owner"
    else
        rm -f "$RUN/wpa.owner"
    fi
}

load_wpa_owner() {
    wpa_pid= wpa_start=
    [ -f "$RUN/wpa.owner" ] && read -r wpa_pid wpa_start < "$RUN/wpa.owner" 2>/dev/null
    wpa_owned_alive || { wpa_pid=; wpa_start=; return 1; }
    return 0
}

find_owned_wpa_pid() {
    typeset p
    p=$(pgrep -f 'nuwa_headless[.]conf' 2>/dev/null | head -n 1)
    [ -n "$p" ] || return 1
    typeset comm
    IFS= read -r comm < "/proc/$p/comm" 2>/dev/null || return 1
    [ "$comm" = wpa_supplicant ] || return 1
    proc_start_time "$p" || return 1
    wpa_pid=$p
    wpa_start=$REPLY
    save_wpa_owner
    return 0
}

stop_owned_wpa() {
    if wpa_owned_alive || load_wpa_owner || find_owned_wpa_pid; then
        kill "$wpa_pid" 2>/dev/null
        typeset i=0
        while (( i < 5 )); do
            wpa_owned_alive || break
            sleep 1
            i=$((i + 1))
        done
        wpa_owned_alive && kill -9 "$wpa_pid" 2>/dev/null
    fi
    wpa_pid= wpa_start=
    save_wpa_owner
    rm -f "$WPA_SOCK/wlan0" 2>/dev/null
}

# --- Dynamic routing table & rule matching (P0.1) ---

resolve_wlan_table() {
    wlan_tbl_name=wlan0
    wlan_tbl_id=
    if [ -r "$RT_TABLES" ]; then
        typeset tid tname _rest
        while read -r tid tname _rest; do
            case $tid in ''|'#'*) continue ;; esac
            if [ "$tname" = wlan0 ]; then
                wlan_tbl_id=$tid
                break
            fi
        done < "$RT_TABLES"
    fi
    if [ -z "$wlan_tbl_id" ]; then
        wlan_tbl_id=$(ip route show table all 2>/dev/null | awk '/^default via .* dev wlan0 /{for(i=1;i<=NF;i++) if($i=="table"){print $(i+1); exit}}')
    fi
    [ -z "$wlan_tbl_id" ] && wlan_tbl_id=1026
}

rule_present() {
    ip rule show 2>/dev/null | grep -qE "from ${container_subnet} lookup (${wlan_tbl_name}|${wlan_tbl_id})([[:space:]]|$)"
}

ensure_routes() {
    [ -n "$wlan_cidr" ] && [ -n "$wlan_gw" ] && [ -n "$wlan_net" ] && [ -n "$wlan_ip" ] || return 1
    [ -n "$wlan_tbl_id" ] || resolve_wlan_table
    typeset changed=0

    if ! ip -4 -o addr show dev wlan0 2>/dev/null | grep -qF " $wlan_cidr "; then
        ip -4 addr replace "$wlan_cidr" dev wlan0 2>/dev/null
        changed=1
    fi
    if ! ip route show table "$wlan_tbl_id" 2>/dev/null | grep -q "^default via $wlan_gw dev wlan0"; then
        ip route replace "$wlan_net" dev wlan0 proto kernel scope link src "$wlan_ip" table "$wlan_tbl_id" 2>/dev/null
        ip route replace default via "$wlan_gw" dev wlan0 proto static table "$wlan_tbl_id" 2>/dev/null
        changed=1
    fi
    if ! ip route show table main 2>/dev/null | grep -q "^default via $wlan_gw dev wlan0"; then
        ip route replace "$wlan_net" dev wlan0 proto kernel scope link src "$wlan_ip" table main 2>/dev/null
        ip route replace default via "$wlan_gw" dev wlan0 proto static table main 2>/dev/null
        changed=1
    fi
    if ! rule_present; then
        ip rule add pref 6100 from "$container_subnet" lookup "$wlan_tbl_id" 2>/dev/null
        changed=1
    fi
    if ! ip_forward_enabled; then
        print -r -- 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
        changed=1
    fi
    # Verify actual post-condition
    rule_present || { log "WARN: container routing rule missing after repair (subnet=$container_subnet table=$wlan_tbl_id/$wlan_tbl_name)"; return 1; }
    ip -4 -o addr show dev wlan0 2>/dev/null | grep -qF " $wlan_cidr " || { log "WARN: wlan0 missing $wlan_cidr after repair"; return 1; }
    (( changed == 1 )) && log "Repaired missing network route/rule (cidr=$wlan_cidr gw=$wlan_gw table=$wlan_tbl_id/$wlan_tbl_name)"
    return 0
}

ensure_wifi_low_latency() {
    [ -x "$IW_BIN" ] || return 0
    "$IW_BIN" dev wlan0 set power_save off >/dev/null 2>&1 || true
}

# --- Wi-Fi capture, standalone launch, and state transitions ---

capture_android_wifi() {
    ssid=$(sed -n 's/.*<string name="SSID">&quot;\(.*\)&quot;<\/string>.*/\1/p' "$WIFI_XML" | head -n 1)
    typeset psk
    psk=$(sed -n 's/.*<string name="PreSharedKey">&quot;\(.*\)&quot;<\/string>.*/\1/p' "$WIFI_XML" | head -n 1)
    if [ -z "$ssid" ] || [ -z "$psk" ]; then
        log "ERROR: Cannot parse SSID/PSK from $WIFI_XML"
        unset psk
        return 1
    fi
    wlan_cidr=$(ip -4 -o addr show dev wlan0 2>/dev/null | awk '{print $4; exit}')
    if [ -z "$wlan_cidr" ]; then
        log "ERROR: wlan0 has no IPv4 address"
        unset psk
        return 1
    fi
    wlan_ip=${wlan_cidr%/*}
    resolve_wlan_table
    wlan_gw=$(ip route show table "$wlan_tbl_id" 2>/dev/null | awk '/^default via /{print $3; exit}')
    [ -z "$wlan_gw" ] && wlan_gw=$(ip route show table main 2>/dev/null | awk '/^default via /{print $3; exit}')
    [ -z "$wlan_gw" ] && wlan_gw="${wlan_ip%.*}.1"
    wlan_net=$(ip route show table "$wlan_tbl_id" 2>/dev/null | awk '$1 ~ /\/[0-9]+$/ && $0 ~ /dev wlan0/ {print $1; exit}')
    [ -z "$wlan_net" ] && wlan_net="${wlan_ip%.*}.0/24"

    umask 077
    cat > "$WPA_CONF" <<EOF
ctrl_interface=$WPA_SOCK
update_config=0
eapol_version=1
ap_scan=1
fast_reauth=1
pmf=1
sae_pwe=2
disable_scan_offload=1
p2p_disabled=1
driver_param="no_rrm=1"
network={
    ssid="$ssid"
    psk="$psk"
    key_mgmt=WPA-PSK SAE
    scan_ssid=1
}
EOF
    unset psk
    chown wifi:wifi "$WPA_CONF"
    chmod 600 "$WPA_CONF"
    chcon u:object_r:wpa_data_file:s0 "$WPA_CONF" 2>/dev/null
    save_net_state
    return 0
}

stop_android_wpa_service() {
    setprop ctl.stop wpa_supplicant
    typeset i=0
    while (( i < 6 )); do
        [ "$(getprop init.svc.wpa_supplicant)" = stopped ] && return 0
        sleep 1
        i=$((i + 1))
    done
    return 0
}

start_standalone_wpa() {
    stop_owned_wpa
    stop_android_wpa_service
    ip link set wlan0 up 2>/dev/null
    "$WPA_BIN" -B -i wlan0 -D nl80211 -c "$WPA_CONF" 9>&- 7>&- || return 1
    sleep 1
    find_owned_wpa_pid || log "WARN: Could not record owned wpa_supplicant PID"
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 enable_network 0 >/dev/null 2>&1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 select_network 0 >/dev/null 2>&1
    timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 reassociate >/dev/null 2>&1

    typeset i=0
    while (( i < 25 )); do
        if iface_is_up wlan0; then
            break
        fi
        sleep 1
        i=$((i + 1))
    done
    ensure_wifi_low_latency
    ensure_routes
    sleep 2
    /system/bin/ping -c 2 -W 2 "$wlan_gw" >/dev/null 2>&1
}

restore_android() {
    typeset why=$1
    state=RESTORING reason=$why
    publish
    log "Restoring full Android services (reason=$why)..."
    stop_owned_wpa
    typeset s
    for s in $STOP_SVCS zygote; do
        setprop ctl.start "$s"
    done
    print -r -- "$wakelock" > /sys/power/wake_unlock 2>/dev/null
    state=ANDROID reason=$why fail_count=0
    publish
}

enter_headless() {
    state=PREFLIGHT reason=checking
    publish

    if [ "$require_ds" = 1 ]; then
        if ! iface_is_up ds-br0; then
            ds_ok=0
            log "Abort PREFLIGHT: Droidspaces bridge ds-br0 is not UP"
            state=ANDROID reason=droidspaces_not_ready
            publish
            return 1
        fi
        ds_ok=1
    fi

    if ! capture_android_wifi; then
        log "Abort PREFLIGHT: Wi-Fi capture failed"
        state=ANDROID reason=wifi_precheck_failed
        publish
        return 1
    fi
    if ! /system/bin/ping -c 1 -W 3 "$wlan_gw" >/dev/null 2>&1; then
        log "Abort PREFLIGHT: gateway $wlan_gw unreachable"
        state=ANDROID reason=gw_unreachable_precheck
        publish
        return 1
    fi

    print -r -- "$wakelock" > /sys/power/wake_lock 2>/dev/null
    if ! wakelock_held; then
        log "Abort PREFLIGHT: failed to acquire kernel wake_lock ($wakelock)"
        state=ANDROID reason=wakelock_failed
        publish
        return 1
    fi

    state=ENTERING reason=stopping_android
    publish
    log "Entering headless mode (SSID=$ssid IP=$wlan_cidr GW=$wlan_gw table=$wlan_tbl_id/$wlan_tbl_name)..."

    setprop ctl.stop zygote
    sleep 2
    stop_android_wpa_service
    typeset s
    for s in $STOP_SVCS; do
        setprop ctl.stop "$s"
    done
    sleep 2

    if start_standalone_wpa; then
        state=HEADLESS reason=stable fail_count=0
        log "HEADLESS ACTIVE: Wi-Fi connected ($wlan_cidr -> $wlan_gw, wpa_pid=$wpa_pid)"
        publish
        return 0
    else
        log "ERROR: Standalone Wi-Fi failed during ENTERING; rolling back to Android immediately."
        restore_android entry_wifi_failed
        return 1
    fi
}

adopt_existing_headless() {
    load_net_state || {
        wlan_cidr=$(ip -4 -o addr show dev wlan0 2>/dev/null | awk '{print $4; exit}')
        wlan_ip=${wlan_cidr%/*}
        resolve_wlan_table
        wlan_gw=$(ip route show table "$wlan_tbl_id" 2>/dev/null | awk '/^default via /{print $3; exit}')
        [ -z "$wlan_gw" ] && wlan_gw=$(ip route show table main 2>/dev/null | awk '/^default via /{print $3; exit}')
        wlan_net=$(ip route show table "$wlan_tbl_id" 2>/dev/null | awk '$1 ~ /\/[0-9]+$/ && $0 ~ /dev wlan0/ {print $1; exit}')
        [ -z "$wlan_net" ] && wlan_net="${wlan_ip%.*}.0/24"
        ssid=$(timeout 3 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 status 2>/dev/null | sed -n 's/^ssid=//p' | head -n 1)
        save_net_state
    }
    find_owned_wpa_pid || true
    # Ensure newly added P1 services (e.g. vendor.sensor-notifier) are also stopped on adoption
    typeset s
    for s in $STOP_SVCS; do
        [ "$(getprop "init.svc.$s")" = running ] && setprop ctl.stop "$s"
    done
    if ! wakelock_held; then
        print -r -- "$wakelock" > /sys/power/wake_lock 2>/dev/null
    fi
    ensure_wifi_low_latency
    ensure_routes || true
    iface_is_up ds-br0 && ds_ok=1 || ds_ok=0
    state=HEADLESS reason=adopted fail_count=0
    log "Adopted existing headless session (SSID=$ssid IP=$wlan_cidr GW=$wlan_gw table=$wlan_tbl_id/$wlan_tbl_name wpa_pid=$wpa_pid)"
    publish
}

check_and_recover_layers() {
    # Layer 1: Kernel wakelock (0 forks)
    if ! wakelock_held; then
        print -r -- "$wakelock" > /sys/power/wake_lock 2>/dev/null
        log "Re-acquired wake_lock $wakelock"
    fi

    # Layer 2: Droidspaces bridge & IP forwarding (0 forks when healthy)
    if iface_is_up ds-br0; then
        ds_ok=1
    else
        ds_ok=0
        log "WARN: Droidspaces bridge ds-br0 is not UP (container stopped?)"
    fi
    if ! ip_forward_enabled; then
        print -r -- 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
        log "Repaired /proc/sys/net/ipv4/ip_forward=1"
    fi

    # Layer 3: Owned standalone wpa_supplicant & wlan0 operstate (0 forks when healthy)
    if ! wpa_owned_alive; then
        state=RECOVERING reason=wpa_died
        publish
        log "WARN: Owned wpa_supplicant exited; restarting locally..."
        if start_standalone_wpa; then
            state=HEADLESS reason=wpa_restarted fail_count=0
            log "Recovered standalone wpa_supplicant locally (pid=$wpa_pid)"
            publish
            return 0
        fi
    fi

    # Layer 4: Gateway reachability (single fork: ping)
    if /system/bin/ping -c 1 -W 3 "$wlan_gw" >/dev/null 2>&1; then
        if (( fail_count > 0 )); then
            log "Gateway $wlan_gw recovered after $fail_count failed check(s)"
        fi
        fail_count=0
        state=HEADLESS
        if [ "$ds_ok" = 1 ]; then
            reason=stable
        else
            reason=stable_ds_down
        fi
        publish
        return 0
    fi

    # Gateway failed: diagnose and repair locally first before touching Android
    fail_count=$((fail_count + 1))
    state=DEGRADED reason="gw_fail_$fail_count"
    log "WARN: Gateway $wlan_gw unreachable (fail $fail_count/$gw_fail_fallback)"
    publish

    if (( fail_count >= gw_fail_reconnect && fail_count < gw_fail_fallback )); then
        state=RECOVERING reason="local_wifi_reconnect_$fail_count"
        publish
        log "Local recovery: verifying routes and triggering Wi-Fi reconnect..."
        ensure_routes || true
        if wpa_owned_alive; then
            timeout 4 "$WPA_CLI" -p "$WPA_SOCK" -i wlan0 reconnect >/dev/null 2>&1
            ensure_wifi_low_latency
        else
            start_standalone_wpa || true
        fi
        return 0
    fi

    if (( fail_count >= gw_fail_fallback )); then
        now_mono || now=0
        if (( now - fallback_window_start > 3600 )); then
            fallback_count=0
            fallback_window_start=$now
        fi
        fallback_count=$((fallback_count + 1))
        log "FALLBACK #$fallback_count: Gateway unreachable for $fail_count checks; restoring Android for Wi-Fi/DHCP recovery."
        restore_android watchdog_wifi_fallback

        # Wait up to 90s for Android to reconnect Wi-Fi (interruptible via FIFO)
        typeset waited=0 recovered=0 gw_now
        while (( waited < 90 )); do
            if read -r -t 5 token action <&7; then
                handle_command "$action"
            fi
            waited=$((waited + 5))
            resolve_wlan_table
            gw_now=$(ip route show table "$wlan_tbl_id" 2>/dev/null | awk '/^default via /{print $3; exit}')
            [ -z "$gw_now" ] && gw_now=$wlan_gw
            if [ -n "$gw_now" ] && /system/bin/ping -c 1 -W 2 "$gw_now" >/dev/null 2>&1; then
                recovered=1
                break
            fi
        done

        if [ "$recovered" = 0 ]; then
            log "Gateway still unreachable after 90s in Android mode (router down?); staying safely in Android mode."
            state=ANDROID reason=router_unreachable
            publish
            exit 0
        fi

        if (( fallback_count >= max_fallbacks )); then
            log "Circuit breaker: $fallback_count fallbacks in 1h (>= $max_fallbacks); staying safely in Android mode."
            state=ANDROID reason=circuit_breaker
            publish
            exit 0
        fi

        log "Android Wi-Fi recovered; waiting 20s before re-entering headless mode..."
        if read -r -t 20 token action <&7; then
            handle_command "$action"
        fi
        if ! enter_headless; then
            log "Re-entry to headless failed; staying safely in Android mode."
            exit 0
        fi
    fi
}

handle_command() {
    typeset act=$1
    case $act in
        off)
            ack ok
            restore_android manual_off
            log "Daemon exiting after manual off."
            exit 0
            ;;
        disable)
            ack ok
            restore_android manual_disable
            log "Daemon exiting after disable."
            exit 0
            ;;
        stop)
            ack ok
            restore_android daemon_stop
            log "Daemon stopped."
            exit 0
            ;;
        handoff)
            # Exit without restoring Android so a new daemon version can adopt the live headless session.
            log "Daemon handoff requested; preserving live headless session."
            ack ok
            exit 0
            ;;
        on)
            ack ok
            if [ "$state" != HEADLESS ]; then
                enter_headless || exit 1
            fi
            ;;
        refresh)
            last_pub_sig=
            ack ok
            ;;
        *)
            ack unknown_command
            ;;
    esac
}

# --- Main supervisor entrypoint ---

token=$1
mode_arg=${2:-now}
load_conf
now_mono || now=0
ssid= wlan_cidr= wlan_ip= wlan_gw= wlan_net= wlan_tbl_id= wlan_tbl_name=wlan0
wpa_pid= wpa_start=
ds_ok=1
fail_count=0
fallback_count=0
fallback_window_start=$now
state=ANDROID
reason=starting
last_pub_sig=

trap 'log "Daemon received signal; exiting without tearing down Wi-Fi"; exit 0' INT TERM

log "Supervisor v2 started pid=$$ mode=$mode_arg enabled=$enabled"
publish
# Acknowledge ctl.sh BEFORE boot grace or Wi-Fi handoff so SSH/CLI returns cleanly.
ack ok

if [ "$mode_arg" = boot ]; then
    if [ "$enabled" != 1 ]; then
        log "ENABLED=0 at boot; staying in Android mode and exiting."
        state=ANDROID reason=disabled_at_boot
        publish
        exit 0
    fi
    state=ANDROID reason="boot_grace_${boot_delay}s"
    log "Boot grace period: waiting ${boot_delay}s (interruptible via ctl.sh)..."
    publish
    if read -r -t "$boot_delay" token action <&7; then
        handle_command "$action"
    fi
    load_conf
    if [ "$enabled" != 1 ] || [ -e "$MOD/disable" ] || [ -e "$MOD/remove" ]; then
        log "Disabled during boot grace; staying in Android mode."
        state=ANDROID reason=disabled
        publish
        exit 0
    fi
fi

if [ "$(getprop init.svc.zygote)" = stopped ] && pgrep -f 'nuwa_headless[.]conf' >/dev/null 2>&1; then
    adopt_existing_headless
else
    enter_headless || exit 1
fi

# Event-driven watchdog loop (0 sleep child, 1 fork/tick when healthy)
while true; do
    if read -r -t "$poll" token action <&7; then
        handle_command "$action"
    fi
    load_conf
    if [ "$enabled" != 1 ] || [ -e "$MOD/disable" ] || [ -e "$MOD/remove" ]; then
        log "Disabled via config/module flag; restoring Android and exiting."
        restore_android disabled
        exit 0
    fi
    check_and_recover_layers
done
